import Foundation
import SwitchboardCore
import os

/// What a reclaim of one session deletes, keeps, and leaves, as the gate found it.
struct ReclaimPlan {
  var session: Session
  /// When the gate read the session's state, in ms since the epoch.
  var checkedAt: Int64
  var repository: String?
  /// The ignored paths that a tool makes again, as git listed them.
  var deletes: [String] = []
  var keeps: [String] = []
  /// The ignored paths that are neither kept nor rebuildable, which the reclaim leaves in place.
  var leaves: [String] = []
  /// Each check of the gate, in order, with why it failed or nil when it passed.
  var checks: [(name: String, refusal: String?)] = []

  /// The first check that failed, or nil when the session can be reclaimed.
  var refusal: String? { Self.refusal(of: checks) }

  static func refusal(of checks: [(name: String, refusal: String?)]) -> String? {
    checks.lazy.compactMap(\.refusal).first
  }

  /// The absolute path of `path`, which git listed relative to `cwd`, without the slash that marks a folder, so a
  /// symlink names the link itself.
  static func absolute(_ path: String, in cwd: String) -> String {
    "\(cwd)/\(path.hasSuffix("/") ? String(path.dropLast()) : path)"
  }
}

extension Service {
  /// The environment variable that marks a restore's processes, so a restart of sbd can stop the orphans.
  static let restoreMarker = "SB_RESTORE_RUN"

  static let reclaimedPaneMessage =
    "Switchboard deleted this session's rebuildable files to free disk space. Send a message, or run `sb restore`, to restore them and start claude."

  /// config.json's `reclaim` section, as `currentConfig` reads it, so an edit applies without a restart of sbd. A
  /// config.json that doesn't decode gives the section that sbd started with. Only a restore reads it. The gate reads
  /// `currentConfig` itself, because the section that sbd started with may lack a keep rule that the user added since.
  var reclaimSettings: ReclaimSettings { currentConfig?.reclaim ?? config.reclaim }

  /// Changes the session's reclaim record. `keepUnsaved` is `update`'s. It runs on the state queue.
  func updateReclaim(_ id: String, keepUnsaved: Bool = false, _ change: (inout Reclaim?) -> Void) throws {
    try update(id, keepUnsaved: keepUnsaved) {
      var reclaim = $0.reclaim?.value
      change(&reclaim)
      $0.reclaim = reclaim.map(Box.init)
    }
  }

  /// The text of a Claude pane that a pause, a pause at the turn's end, or a reclaim keeps from starting claude, or
  /// nil when nothing holds it.
  static func heldPaneMessage(_ session: Session) -> String? {
    if let pause = session.pause ?? session.pendingPause { return pausedPaneMessage(pause) }
    return session.reclaim == nil ? nil : reclaimedPaneMessage
  }

  /// Sets the text of the session's dead Claude pane to what holds claude now, or to the stopped text.
  func refreshClaudeDeadMessage(_ id: String) {
    setClaudeDeadMessage(id, entries[id].flatMap { Self.heldPaneMessage($0.session) } ?? Self.stoppedPaneMessage)
  }

  /// The `reclaim` request. With `list`, it lists the work sessions on this Mac with their gate's verdict. With
  /// `dryRun`, it runs every check of the gate, lists each one, and deletes nothing. It runs off the state queue.
  func reclaimRequest(_ args: JSON) throws -> JSON {
    if args["list"]?.bool == true { return try reclaimList(args) }
    let id = try queue.sync { try lookup(args) }
    var plan = try planReclaim(id)
    var pending: [String] = []
    let dryRun = args["dryRun"]?.bool == true
    if !dryRun {
      if let refusal = plan.refusal { throw APIError(refusal) }
      let taken = try reclaim(id, &plan)
      plan.deletes = taken.moved
      pending = taken.pending
    }
    // After a reclaim the paths are in the trash, so only a dry run can measure them.
    return reclaimJSON(
      plan, dryRun: dryRun, pending: pending, estimate: dryRun && !plan.deletes.isEmpty ? estimatedBytes(plan) : nil)
  }

  /// The `restore` request. It starts the restore of a reclaimed session, or with `skipCommand` ends the reclaim
  /// without the restore command. Either way claude starts once the files are back. It runs on the state queue.
  func restoreRequest(_ args: JSON) throws -> JSON {
    let id = try lookup(args)
    guard let session = entries[id]?.session, let reclaim = session.reclaim else {
      throw APIError("\(mention(id)) isn't reclaimed")
    }
    // The pause would refuse the launch at the restore's end, so claude would stay stopped.
    if session.pause != nil {
      throw APIError("\(mention(id)) is paused. Resume it with: sb resume \(id), which restores its files first.")
    }
    if session.pendingPause != nil {
      throw APIError("\(mention(id)) pauses itself when its turn ends. Cancel that with: sb resume \(id)")
    }
    if let refusal = recreatingRefusal(id) { throw refusal }
    let skip = args["skipCommand"]?.bool == true
    switch reclaim.state {
    case .reclaiming:
      throw APIError("sbd is still deleting the rebuildable files of \(mention(id)). Restore it once that ends.")
    case .restoring:
      throw APIError(
        skip
          ? "\(mention(id))'s restore runs. Wait for it to end, or for it to fail, before you skip it."
          : "\(mention(id)) is already restoring")
    case .reclaimed, .failed:
      break
    }
    if skip {
      restoreQueue.removeAll { $0 == id }
      try skipRestore(id)
      return ["session": .string(id), "restored": true, "skipped": true]
    }
    try updateReclaim(id) {
      if $0?.launch == nil { $0?.launch = .resume }
      if $0?.state == .failed { $0?.state = .reclaimed }
    }
    beginRestore(id)
    return ["session": .string(id), "restoring": true]
  }

  // MARK: The gate

  /// Runs every check of the gate for the session and returns them with what a reclaim would delete, keep, and
  /// leave. A check that needs the folder, such as the read of the ignored paths, fails when the folder is missing.
  /// With `every` false, it skips the checks that read the folder once a check of the session's state fails. It runs
  /// off the state queue.
  func planReclaim(_ id: String, every: Bool = true) throws -> ReclaimPlan {
    let unchecked = try queue.sync { () -> Session in
      guard let session = entries[id]?.session else { throw APIError("no session \(id)") }
      return session
    }
    let fresh = try freshSnapshot(of: unchecked)
    var plan = try queue.sync { () -> ReclaimPlan in
      install(fresh, of: unchecked)
      guard let e = entries[id] else { throw APIError("no session \(id)") }
      return ReclaimPlan(session: e.session, checkedAt: nowMs(), checks: reclaimChecks(e))
    }
    let session = plan.session
    guard session.kind == .work, session.host == nil, folderExists(session.cwd), every || plan.refusal == nil else {
      return plan
    }
    addFolderChecks(to: &plan)
    return plan
  }

  /// Adds the gate's checks that read the session's folder, with what a reclaim would delete, keep, and leave. It
  /// runs off the state queue.
  func addFolderChecks(to plan: inout ReclaimPlan) {
    let session = plan.session
    // git lists ignored paths from the repository's root. The reclaim joins them onto the session's folder.
    let top = try? gitOutput(session.cwd, ["rev-parse", "--show-toplevel"], at: mac)
    let atTop = top.flatMap { try? mac.samePath($0, session.cwd) } == true
    plan.checks.append(
      (
        "worktree root",
        atTop
          ? nil
          : "\(session.cwd) isn't the top folder of its git checkout, so git's paths don't name files in it. Only a session that runs at the checkout's top folder can be reclaimed."
      ))
    let settings = currentConfig?.reclaim
    let settingsRefusal: String? =
      if let settings {
        settings.unread.isEmpty
          ? nil
          : "sbd can't read \(settings.unread.joined(separator: ", ")) in \(home.config), so it can't tell which files a reclaim must keep. Fix it, then reclaim again."
      } else {
        "sbd can't read \(home.config), so it can't tell which files a reclaim must keep. Fix it, then reclaim again."
      }
    plan.checks.append(("settings", settingsRefusal))
    if let settings, settingsRefusal == nil {
      // The session's repository is its origin remote's, so a fork reads its own entry and not its upstream's.
      plan.repository = (try? gitOutput(session.cwd, ["remote", "get-url", "origin"], at: mac))
        .flatMap(GitHub.repo(remoteURL:))
      let repo = plan.repository.flatMap { settings.repo($0) }
      let restoreRefusal: String? =
        if let repository = plan.repository {
          repo?.restore == nil
            ? "config.json names no restore command for \(repository) in reclaim.repos, so sbd couldn't put the deleted files back. Add one, then reclaim again."
            : nil
        } else {
          "\(session.cwd) has no origin remote on GitHub, so config.json can't name a restore command for it in reclaim.repos."
        }
      plan.checks.append(("restore command", restoreRefusal))
      if atTop {
        let rules = settings.rules(for: plan.repository)
        addPaths(to: &plan, keep: rules.keep, rebuildable: rules.rebuildable)
      }
    }
    let waitsForGit = plan.refusal == nil
    do {
      let refusal = try folderUseRefusal(&plan, waitsForGit: waitsForGit)
      plan.checks.append(("folder users", refusal?.description))
    } catch {
      plan.checks.append(("folder users", "sbd can't list the processes that use \(session.cwd): \(error)"))
    }
  }

  /// Sorts the folder's ignored paths into the plan and adds the `rebuildable files` check. A rebuildable path that
  /// holds a git checkout with work of its own is kept.
  private func addPaths(to plan: inout ReclaimPlan, keep: [String], rebuildable: Set<String>) {
    let cwd = plan.session.cwd
    do {
      var candidates: [String] = []
      for path in try readStatus(cwd, listingIgnored: true, at: mac).ignored {
        switch IgnoredPath.classify(path, keep: keep, rebuildable: rebuildable) {
        case .keep: plan.keeps.append(path)
        case .rebuildable: candidates.append(path)
        case .unknown: plan.leaves.append(path)
        }
      }
      let held = try pathsHoldingWork(candidates, in: cwd)
      plan.deletes = candidates.filter { !held.contains($0) }
      plan.keeps += candidates.filter(held.contains)
      let none =
        held.isEmpty
        ? "\(cwd) has no rebuildable ignored files, so a reclaim would free nothing."
        : "Each rebuildable ignored path of \(cwd) holds a git repository that may have changes or commits that no remote has, so a reclaim would free nothing."
      plan.checks.append(("rebuildable files", plan.deletes.isEmpty ? none : nil))
    } catch {
      plan.checks.append(("rebuildable files", "sbd can't list the ignored files of \(cwd): \(error)"))
    }
  }

  /// The paths of `paths` that hold a git checkout that sbd can't show to be a clone that nobody worked in. git lists a
  /// wholly ignored folder as one path, so the session's own status doesn't show a checkout inside it, such as a
  /// dependency under SwiftPM's `.build/checkouts`. A bare repository under a path keeps the path too. It throws when it
  /// can't search a path. It runs off the state queue.
  func pathsHoldingWork(_ paths: [String], in cwd: String) throws -> Set<String> {
    var held: Set<String> = []
    for path in paths {
      let folder = ReclaimPlan.absolute(path, in: cwd)
      let found = try FolderSearch(folder)
      if let unreadable = found.unreadable {
        let entry = unreadable.path.isEmpty ? path : "\(path)/\(unreadable.path)"
        throw APIError("sbd can't read \(entry) in \(cwd): \(unreadable.problem)")
      }
      // Nothing here shows that a remote has the commits of a bare repository, so it stays.
      let holds =
        !found.bareRepositories.isEmpty
        || found.gitEntries.contains { entry in
          let checkout = ("\(folder)/\(entry)" as NSString).deletingLastPathComponent
          return (try? requireUntouchedCheckout(checkout, movedFrom: cwd, to: cwd, trustsRemoteRefs: true)) == nil
        }
      if holds { held.insert(path) }
    }
    return held
  }

  /// The gate's checks of the session's state, each with why it failed or nil. It runs on the state queue, after
  /// `install` of a fresh snapshot, because it reads claude's state and the session's runs.
  func reclaimChecks(_ e: Entry) -> [(name: String, refusal: String?)] {
    let id = e.session.id
    let m = mention(id)
    func check(_ name: String, _ fails: Bool, _ refusal: @autoclosure () -> String) -> (String, String?) {
      (name, fails ? refusal() : nil)
    }
    return [
      check("work session", e.session.kind != .work, "only a work session can be reclaimed"),
      check("this Mac", e.session.host != nil, "\(m) runs on a host, and only a session on this Mac can be reclaimed"),
      check(
        "folder", e.session.cwd.isEmpty || !folderExists(e.session.cwd),
        "\(m)'s folder \(e.session.cwd) is missing"),
      check("not reclaimed", e.session.reclaim != nil, "\(m) is already reclaimed"),
      (
        "not shared",
        sessionInFolder(of: e.session).map {
          "\(mention($0.id)) also runs in \($0.cwd), and its claude would start without the deleted files. Reclaim \(m) once no other session runs in its folder."
        }
      ),
      ("not being deleted", beingDeletedRefusal(id)?.description),
      check("not queued", e.queuedSince != nil, "\(m) is queued to start. Reclaim it once it runs and stops."),
      check(
        "no turn", e.facts.turnRunning || messageWaiting(e, now: nowMs()),
        "\(m) has a turn or a message on its way. Reclaim it once that ends."),
      check("claude stopped", claudeState(id) != .stopped, "claude is running in \(m). Stop it, then reclaim again."),
      ("no open card", PromptGuard.openCard(e.facts).map { "\(m) has \($0). Answer it first." }),
      check(
        "no schedule run", runsInFlight.values.contains { $0.session == id },
        "a schedule of \(m) runs in its folder. Reclaim it once the run ends."),
    ]
  }

  /// The refusal that names the processes that use the plan's folder, or nil when a look finds none. The session's own
  /// shell pane counts as no use while it runs no command. sbd's own git commands run in the folder too, such as the
  /// read of each worktree's HEAD at sbd's start. With `waitsForGit`, while only those use it, this looks again for up
  /// to `gitTimeoutSeconds`. A path can gain work during the wait. So after a wait it removes from the plan's `deletes`
  /// each path that a reclaim must now keep, and looks once more. It runs off the state queue.
  private func folderUseRefusal(_ plan: inout ReclaimPlan, waitsForGit: Bool = true) throws -> APIError? {
    let session = plan.session
    let deadline = Date().addingTimeInterval(waitsForGit ? config.gitTimeoutSeconds : 0)
    var waited = false
    var idle = queue.sync { idleShell(session.id) }
    while true {
      let users = try mac.folderUsers(session.cwd).filter { $0.pid != idle }
      if users.isEmpty {
        guard waited else { return nil }
        if let refusal = dropPathsToKeep(from: &plan) { return refusal }
        waited = false
        // The shell can start a command during the wait, and only a new snapshot shows one that it ran with `exec`.
        let fresh = buildSnapshot()
        idle = fresh.flatMap { fresh in
          queue.sync {
            install(fresh)
            return idleShell(session.id)
          }
        }
        continue
      }
      let table = mac.processes()
      let git = Self.ownGit(in: table)
      // A process that exited after `folderUsers` listed it has no command, or is a zombie until its parent reaps it.
      let onlyGit = users.allSatisfy { user in
        guard let command = table.command(of: user.pid), command != "<defunct>" else { return true }
        return git.contains(user.pid)
      }
      if onlyGit, Date() < deadline {
        waited = true
        Thread.sleep(forTimeInterval: 0.25)
        continue
      }
      let named = users.map { "\($0.pid) (\(table.command(of: $0.pid) ?? "?"), \($0.use.rawValue) \($0.path))" }
      return APIError(
        "Processes use \(session.cwd): \(named.joined(separator: ", ")). Stop them, then reclaim \(session.mention) again."
      )
    }
  }

  /// Removes from the plan's `deletes` each path that a new read of the folder would not delete. It returns a refusal
  /// when the read fails or leaves nothing to delete.
  private func dropPathsToKeep(from plan: inout ReclaimPlan) -> APIError? {
    guard let settings = currentConfig?.reclaim, settings.unread.isEmpty else {
      return APIError("sbd can't read \(home.config) again, so it can't tell which files a reclaim must keep.")
    }
    let rules = settings.rules(for: plan.repository)
    var fresh = ReclaimPlan(session: plan.session, checkedAt: nowMs())
    addPaths(to: &fresh, keep: rules.keep, rebuildable: rules.rebuildable)
    if let refusal = fresh.refusal { return APIError(refusal) }
    let deletes = plan.deletes.filter(Set(fresh.deletes).contains)
    guard !deletes.isEmpty else {
      return APIError("The ignored files of \(plan.session.cwd) changed while sbd checked them. Reclaim it again.")
    }
    plan.deletes = deletes
    plan.keeps = fresh.keeps
    plan.leaves = fresh.leaves
    return nil
  }

  /// The git commands that this process started, and every process below them.
  private static func ownGit(in table: ProcessTable) -> Set<Int> {
    let commands = table.children(of: Int(getpid())).map(\.pid).filter { pid in
      table.command(of: pid).map { runs($0, program: "git") } ?? false
    }
    return table.descendants(of: commands)
  }

  /// The pid of the session's shell pane while it runs no command, as `isIdleShell` decides, or nil. It runs on the
  /// state queue, after `install` of a fresh snapshot.
  func idleShell(_ id: String) -> Int? {
    guard let row = paneRow(id, .shell), !row.dead else { return nil }
    let shells = Self.loginShellNames(
      listed: (try? String(contentsOfFile: "/etc/shells", encoding: .utf8)) ?? "", configured: mac.terminals().shell)
    let table = processes(of: id)
    let idle = Self.isIdleShell(
      command: table.command(of: row.pid), liveChildren: table.children(of: row.pid).filter { !$0.isZombie }.count,
      shells: shells)
    return idle ? row.pid : nil
  }

  /// Whether a shell pane's process is the login shell that tmux started, with no command running. tmux starts the
  /// pane's shell with a dash before its name and no arguments. A command that the user ran with `exec` keeps the
  /// pane's pid and has no child, and its command line differs. `shells` holds the names that count as a shell.
  static func isIdleShell(command: String?, liveChildren: Int, shells: Set<String>) -> Bool {
    guard liveChildren == 0, let command, command.hasPrefix("-") else { return false }
    return shells.contains(String(command.dropFirst()))
  }

  /// The names of the shells that a pane can run as its login shell: each shell that `listed`, the text of
  /// `/etc/shells`, names, and `configured`, the shell that sbd starts panes with now. A pane keeps the shell that
  /// config.json named when the pane started, so `configured` alone would refuse every pane from before a change.
  static func loginShellNames(listed: String, configured: String) -> Set<String> {
    let paths = listed.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { $0.hasPrefix("/") }
    return Set((paths + [configured]).map { ($0 as NSString).lastPathComponent }.filter { !$0.isEmpty })
  }

  // MARK: Reclaiming

  /// Records the reclaim, checks the folder's users again, and moves the paths to the trash. A failed check clears
  /// the record and throws, and so does a reclaim that could move no path. It updates `plan` when that check finds
  /// that a path must stay. It returns the paths that it moved, and the paths that wait for their delete on another
  /// volume than the trash. It runs off the state queue.
  private func reclaim(_ id: String, _ plan: inout ReclaimPlan) throws -> (moved: [String], pending: [String]) {
    let (session, deletes) = (plan.session, plan.deletes)
    try queue.sync {
      guard let e = entries[id], e.session.cwd == session.cwd else {
        throw APIError("\(session.mention) changed while sbd checked it")
      }
      if let refusal = ReclaimPlan.refusal(of: reclaimChecks(e)) { throw APIError(refusal) }
      // The snapshot may not show a claude that a message launched while the gate read the folder.
      if (e.facts.lastLaunch ?? 0) >= plan.checkedAt {
        throw APIError("claude started in \(session.mention) while sbd checked it. Reclaim it once it stops.")
      }
      guard let repository = plan.repository else { throw APIError("\(session.mention) has no GitHub remote") }
      try updateReclaim(id) {
        $0 = Reclaim(state: .reclaiming, at: nowMs(), repository: repository, paths: deletes)
      }
    }
    // A process that started after the gate and before the record would lose files that it uses.
    do {
      if let refusal = try folderUseRefusal(&plan) { throw refusal }
    } catch {
      queue.sync {
        _ = logFailure("can't clear the reclaim of \(id)") {
          try updateReclaim(id, keepUnsaved: true) { $0 = nil }
        }
      }
      throw error
    }
    let taken = moveReclaimed(id, cwd: session.cwd, paths: plan.deletes)
    guard !taken.moved.isEmpty || !taken.pending.isEmpty else {
      throw APIError(
        "sbd could move none of the rebuildable paths of \(session.mention) to the trash, so it reclaimed nothing. \(home.log) names each failure."
      )
    }
    return taken
  }

  /// Moves each path that is still in `cwd` to the trash with a rename, records the reclaim as done, and deletes
  /// the trash's copies on `trashQueue`. A path whose folder resolves outside `cwd` stays. A path on another volume
  /// than the trash is deleted where it is, on `trashQueue`, and the reclaim is done only after those deletes. Once
  /// the deletes end, the reclaim records how much free space the volume gained. It returns the paths that it
  /// moved, and the paths that wait for a delete in place, which can still fail. A reclaim that moved and deleted no
  /// path ends with no record, unless `resumed` says that a run of sbd before this one may have moved some. It runs
  /// off the state queue.
  @discardableResult
  func moveReclaimed(
    _ id: String, cwd: String, paths: [String], resumed: Bool = false
  ) -> (moved: [String], pending: [String]) {
    let sameVolume = linkStatus(cwd).map(trashShares(volumeOf:)) ?? false
    var taken: [String] = []
    var pending: [String] = []
    var trashed: [String] = []
    var inPlace: [String] = []
    for path in paths {
      let source = ReclaimPlan.absolute(path, in: cwd)
      guard linkStatus(source) != nil else { continue }
      guard Self.resolves(parentOf: source, inside: cwd) else {
        logLine("won't reclaim \(source) of \(id): its folder resolves outside \(cwd)")
        continue
      }
      guard sameVolume else {
        inPlace.append(source)
        pending.append(path)
        continue
      }
      let target = "\(home.trash)/reclaim-\(id)-\(UUID().uuidString)"
      let failure = rename(source, to: target)
      if failure == 0 {
        trashed.append(target)
        taken.append(path)
      } else {
        logLine("can't move \(source) of \(id) to the trash: \(UnixSocket.errnoText(failure))")
      }
    }
    // A restore writes where the in-place deletes run, so the reclaim stays `reclaiming` until they end.
    if inPlace.isEmpty { queue.sync { finishReclaimMoves(id, count: trashed.count, resumed: resumed) } }
    trashQueue.async { [self, trashed, inPlace] in
      // The queue runs one delete at a time, so no other reclaim's delete falls between the two samples.
      let before = freeBytes(cwd)
      for target in trashed {
        logFailure("can't delete \(target) from the trash") { try FileManager.default.removeItem(atPath: target) }
      }
      let results = inPlace.map { Self.deleteInPlace($0, inside: cwd) }
      let deleted = results.filter { $0 == .deleted }.count
      // A delete that failed can have removed part of a folder, so the session still needs its restore.
      let someGone = resumed || results.contains(.failed)
      if !inPlace.isEmpty { queue.async { [self] in finishReclaimMoves(id, count: deleted, resumed: someGone) } }
      guard let before, let after = freeBytes(cwd) else { return }
      queue.async { [self] in
        guard entries[id]?.session.reclaim != nil else { return }
        logFailure("can't record the space the reclaim of \(id) freed") {
          try updateReclaim(id) { $0?.freedBytes = max(0, after - before) }
        }
      }
    }
    return (taken, pending)
  }

  enum InPlaceDelete { case deleted, refused, failed }

  /// Deletes the file or folder at `path`. It deletes a symlink, not what the symlink names. It refuses a path whose
  /// folder resolves outside `root` now, because a folder above the path can have become a symlink since the reclaim
  /// checked it. A delete that fails can have removed part of a folder.
  static func deleteInPlace(_ path: String, inside root: String) -> InPlaceDelete {
    guard resolves(parentOf: path, inside: root) else {
      logLine("won't delete \(path): its folder resolves outside \(root)")
      return .refused
    }
    let deleted = logFailure("can't delete \(path) of a reclaim") {
      try FileManager.default.removeItem(atPath: path)
    }
    return deleted ? .deleted : .failed
  }

  /// Records the reclaim as done once `count` of its paths are gone, and starts the restore that something asked
  /// for while the paths moved. With no path gone, it ends the reclaim with no record, unless `resumed` says that
  /// some files may be gone all the same. It runs on the state queue.
  private func finishReclaimMoves(_ id: String, count: Int, resumed: Bool) {
    guard let reclaim = entries[id]?.session.reclaim, reclaim.state == .reclaiming else { return }
    guard count > 0 || resumed else {
      logLine("the reclaim of \(id) moved no path, so it ends with nothing to restore")
      logFailure("can't end the reclaim of \(id)") { try updateReclaim(id, keepUnsaved: true) { $0 = nil } }
      refreshClaudeDeadMessage(id)
      logFailure("can't start claude in \(id) after its reclaim") { try launchHeld(id, reclaim.launch) }
      return
    }
    // Only a restart during the moves reads the paths, so the record drops them.
    _ = logFailure("can't record the reclaim of \(id)") {
      try updateReclaim(id, keepUnsaved: true) {
        $0?.state = .reclaimed
        $0?.paths = []
      }
    }
    record(id, "reclaimed", ["paths": .number(Double(count))])
    refreshClaudeDeadMessage(id)
    restoreIfAsked(id)
  }

  /// Whether `folder` is `root` or a folder inside it. A reclaim deletes ignored paths anywhere below its session's
  /// folder. The paths match as text, or with their symlinks resolved on this Mac. Names that are gone match in any
  /// letter case, because sbd can't read how the volume spells them. Tests pass `resolve` to change a folder between
  /// two lookups.
  static func folder(
    _ folder: String, isAtOrInside root: String,
    resolve: (String) -> (real: String, gone: [String]) = { resolved($0) }
  ) -> Bool {
    guard !folder.isEmpty, !root.isEmpty else { return false }
    if isPath(folder, atOrBelow: root) { return true }
    var inner = resolve(folder)
    var outer = resolve(root)
    // git can make the folder between the two lookups. The answers then describe two states of the disk.
    for _ in 0..<5 {
      let again = resolve(folder)
      if again == inner { break }
      inner = again
      outer = resolve(root)
    }
    // The whole paths still match when the folder appeared and went away again between the lookups.
    let whole = { (split: (real: String, gone: [String])) in
      split.gone.reduce(split.real) { ($0 as NSString).appendingPathComponent($1) }
    }
    if isPath(whole(inner), atOrBelow: whole(outer)) { return true }
    guard !outer.gone.isEmpty else { return false }
    // A folder inside one that is gone has the same deepest folder that exists.
    return inner.real == outer.real && inner.gone.count >= outer.gone.count
      && zip(inner.gone, outer.gone).allSatisfy { $0.caseInsensitiveCompare($1) == .orderedSame }
  }

  /// The deepest folder of the path that exists on this Mac, with every symlink resolved, and the names below it that
  /// are gone. A symlink whose target is gone counts as the target's path.
  static func resolved(_ path: String) -> (real: String, gone: [String]) {
    guard path.hasPrefix("/") else { return (path, []) }
    var rest = path
    var gone: [String] = []
    var links = 0
    while true {
      if let real = realPath(rest) { return (real, gone) }
      guard rest != "/" else { return (path, []) }
      let parent = (rest as NSString).deletingLastPathComponent
      // The kernel follows at most 32 symlinks in one path.
      if links < 32, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: rest) {
        links += 1
        rest = target.hasPrefix("/") ? target : (parent as NSString).appendingPathComponent(target)
      } else {
        let name = (rest as NSString).lastPathComponent
        if name != "." { gone.insert(name, at: 0) }
        rest = parent
      }
    }
  }

  /// Another session whose folder is the session's folder or a folder inside it, at the session's site. It runs on
  /// the state queue.
  func sessionInFolder(of session: Session) -> Session? {
    entries.values.first {
      $0.session.id != session.id && $0.session.siteKey == session.siteKey
        && Self.folder($0.session.cwd, isAtOrInside: session.cwd)
    }?.session
  }

  /// The refusal for a session whose folder is a reclaimed session's folder or a folder inside it, or nil. Only the
  /// reclaimed session's starts wait for the restore, so claude would start here without the deleted files. It runs
  /// on the state queue.
  func reclaimedFolderRefusal(_ session: Session) -> APIError? {
    reclaimedFolderRefusal(folder: session.cwd, site: session.siteKey, except: session.id)
  }

  func reclaimedFolderRefusal(folder: String, site: SiteKey?, except id: String? = nil) -> APIError? {
    guard
      let holder = entries.values.first(where: {
        $0.session.id != id && $0.session.reclaim != nil && $0.session.siteKey == site
          && Self.folder(folder, isAtOrInside: $0.session.cwd)
      })?.session
    else { return nil }
    return APIError(
      "\(mention(holder.id)) freed the disk space of \(holder.cwd), so its rebuildable files are gone. Restore them first with: sb restore \(holder.id)"
    )
  }

  /// The refusal for a new session's start in a folder on this Mac that a reclaim emptied, that `resume` is
  /// recreating, that sbd set aside, or whose resume is unfinished, or nil. `existing` says that the folder was there
  /// before the request. It runs on the state queue.
  func startRefusal(folder: String, existing: Bool = false) -> APIError? {
    reclaimedFolderRefusal(folder: folder, site: nil) ?? recreatingRefusal(folder: folder)
      ?? doneWorktreeRefusal(folder: folder) ?? unfinishedResumeRefusal(folder: folder, existing: existing)
  }

  /// Throws `startRefusal`, or that the folder is gone. The removal of a Done session's worktree can finish while a
  /// request waits, so each request that puts a session in a folder calls it right before it stores the session.
  func requireStartFolder(_ folder: String, existing: Bool = false) throws {
    if let refusal = startRefusal(folder: folder, existing: existing) { throw refusal }
    guard mac.machine.isFolder(folder) else { throw APIError("no folder \(folder)") }
  }

  /// Starts the restore of a reclaimed session that holds a message or a recorded request to start claude. It runs
  /// on the state queue.
  func restoreIfAsked(_ id: String) {
    guard let e = entries[id], let reclaim = e.session.reclaim else { return }
    if !e.pending.isEmpty || reclaim.launch != nil { beginRestore(id) }
  }

  /// Whether the folder that holds `path` resolves to `root` or a folder inside it, so a symlinked folder on the way
  /// can't make a rename take a path outside the worktree.
  static func resolves(parentOf path: String, inside root: String) -> Bool {
    guard let resolved = realPath((path as NSString).deletingLastPathComponent), let top = realPath(root) else {
      return false
    }
    return isPath(resolved, atOrBelow: top)
  }

  /// The bytes free to this user on the volume of `path`, or nil when `statfs` fails.
  func freeBytes(_ path: String) -> Int64? {
    #if os(Linux)
      var fs = statvfs()
      guard statvfs(path, &fs) == 0 else { return nil }
      return Int64(fs.f_bavail) * Int64(fs.f_frsize)
    #else
      var fs = statfs()
      guard statfs(path, &fs) == 0 else { return nil }
      return Int64(fs.f_bavail) * Int64(fs.f_bsize)
    #endif
  }

  // MARK: Restoring

  /// Starts the restore of a reclaimed session that something asked to start, and remembers the launch that the
  /// restore's end makes. It runs on the state queue.
  func holdForRestore(_ id: String, trigger: LaunchTrigger) {
    if let reclaim = entries[id]?.session.reclaim, reclaim.launch == nil {
      logFailure("can't record the start that \(id) waits for") { try updateReclaim(id) { $0?.launch = trigger } }
    }
    beginRestore(id)
  }

  /// Queues the restore of a reclaimed session and starts it when a slot is free. It changes nothing while the
  /// reclaim still moves its files, because the move's end starts the restore. A restore that runs stays as it is. A
  /// failed restore waits for `sb restore`. A paused session's restore waits for the resume, because the pause would
  /// refuse the launch at the restore's end. So does the restore of a session that pauses when its turn ends. It runs
  /// on the state queue.
  func beginRestore(_ id: String) {
    guard let session = entries[id]?.session, session.reclaim?.state == .reclaimed, session.pause == nil,
      session.pendingPause == nil
    else { return }
    guard
      logFailure(
        "can't record the restore of \(id)",
        {
          try updateReclaim(id) {
            $0?.state = .restoring
            $0?.endRestoreRun()
            $0?.failure = nil
          }
        })
    else { return }
    if !restoreQueue.contains(id) { restoreQueue.append(id) }
    startQueuedRestores()
  }

  /// Starts the queued restores while fewer than `maxConcurrentRestores` run. A restore keeps its place in the queue
  /// while `resume` recreates its folder, because the command would run in a half-made folder. `endRecreate` calls
  /// this again. It runs on the state queue.
  func startQueuedRestores() {
    let slots = reclaimSettings.maxConcurrentRestores
    while restoresInFlight.count < slots, let next = restoreQueue.firstIndex(where: { recreatingRefusal($0) == nil }) {
      startRestore(restoreQueue.remove(at: next))
    }
  }

  /// Runs the repo's restore command with the login shell in the session's folder, as a script schedule runs, and
  /// writes its output to `restore.log` in the session's reclaimed folder. It runs on the state queue.
  private func startRestore(_ id: String) {
    guard let session = entries[id]?.session, let reclaim = session.reclaim, reclaim.state == .restoring else {
      return
    }
    // The pause would refuse the launch at the restore's end. The record keeps the request, so the resume restores.
    if session.pause != nil || session.pendingPause != nil {
      logFailure("can't put the restore of paused \(id) off") {
        try updateReclaim(id, keepUnsaved: true) { $0?.state = .reclaimed }
      }
      return
    }
    let settings = reclaimSettings
    guard let command = settings.repo(reclaim.repository)?.restore else {
      return failRestore(id, "config.json no longer names a restore command for \(reclaim.repository)")
    }
    let folder = home.reclaimedFolder(id)
    let log = "\(folder)/restore.log"
    let cwd = session.cwd
    var env = headlessEnv(session: id, account: nil)
    env["SB_SESSION_ID"] = id
    env[Self.restoreMarker] = id
    let argv = ScheduleRun.scriptArguments(
      command: command, shell: env["SHELL"], fallback: config.shell ?? TerminalHost.loginShell())
    let timeout = settings.restoreTimeoutSeconds
    do {
      try updateReclaim(id) { $0?.restoreSince = nowMs() }
    } catch {
      return failRestore(id, "sbd couldn't record that the restore runs: \(error)")
    }
    record(id, "restoring", ["log": .string(log)])
    restoresInFlight.insert(id)
    scheduleRunQueue.async { [self, env] in
      let result = Result {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return try DetachedRun.run(
          executable: argv[0], arguments: Array(argv.dropFirst()), env: env, folder: cwd, log: log,
          timeout: timeout, cancelled: { cancelledRestores.withLock { $0.contains(id) } },
          onStart: { pid in
            // Without its start time, a recorded pid could later name another program.
            guard let start = Processes.startTime(of: Int(pid)) else { return }
            _ = queue.sync {
              logFailure("can't record the pid of the restore of \(id)") {
                try updateReclaim(id) {
                  $0?.restorePid = Int(pid)
                  $0?.restoreStart = start
                }
              }
            }
          })
      }
      queue.async { [self] in finishRestore(id, result, timeout: timeout) }
    }
  }

  /// Ends the reclaim after a restore that exited 0, and records the failure otherwise. It runs on the state queue.
  private func finishRestore(_ id: String, _ result: Result<DetachedRun.Result, Error>, timeout: Double) {
    restoresInFlight.remove(id)
    cancelledRestores.withLock { _ = $0.remove(id) }
    defer { startQueuedRestores() }
    guard entries[id]?.session.reclaim?.state == .restoring else { return }
    switch result {
    case .failure(let error):
      failRestore(id, "\(error)")
    case .success(let run) where run.reason == .cancelled:
      failRestore(id, "sbd stopped the restore, because the session's folder was being removed")
    case .success(let run) where run.reason == .timedOut:
      failRestore(id, Self.restoreFailure("timed out after \(Int(timeout)) s", tail: run.tail))
    case .success(let run) where run.exit != 0:
      failRestore(id, Self.restoreFailure(run.exit.map { "exited with status \($0)" } ?? "ended", tail: run.tail))
    case .success:
      completeRestore(id)
    }
  }

  /// Stops the session's restore that runs, as `cancelRuns` stops a schedule's run. It runs on the state queue.
  func cancelRestore(of id: String) {
    // An orphan has no run that reads the cancel. The restart's recovery stops it.
    guard restoresInFlight.contains(id), !orphanedRestores.contains(id) else { return }
    cancelledRestores.withLock { _ = $0.insert(id) }
  }

  /// The refusal while sbd still stops the restore that ran when sbd last exited, or nil. That restore writes into
  /// the session's folder, and no cancel reaches it. It runs on the state queue.
  func orphanedRestoreRefusal(_ id: String) -> APIError? {
    guard orphanedRestores.contains(id) else { return nil }
    return APIError(
      "sbd is still stopping the restore of \(mention(id)) that ran when sbd restarted. Try again in a few seconds.")
  }

  /// The failure line: how the command ended, and its last line of output.
  static func restoreFailure(_ ending: String, tail: String?) -> String {
    [ending, tail].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: ": ")
  }

  /// Records a failed restore. The session's messages keep waiting. It runs on the state queue.
  func failRestore(_ id: String, _ failure: String) {
    logFailure("can't record the failed restore of \(id)") {
      try updateReclaim(id, keepUnsaved: true) {
        $0?.state = .failed
        $0?.failure = failure
        $0?.endRestoreRun()
      }
    }
    record(id, "restore-failed", ["error": .string(failure)])
  }

  /// Ends the reclaim after a restore that exited 0, records `restored`, and starts claude when a held message or a
  /// recorded request asks for it. It logs a failed launch. It runs on the state queue.
  func completeRestore(_ id: String) {
    guard let reclaim = entries[id]?.session.reclaim?.value else { return }
    logFailure("can't end the reclaim of \(id)") { try updateReclaim(id, keepUnsaved: true) { $0 = nil } }
    refreshClaudeDeadMessage(id)
    record(id, "restored")
    logFailure("can't start claude in \(id) after its restore") { try launchHeld(id, reclaim.launch) }
  }

  /// Ends the reclaim without a restore and starts claude, because the user asked for the start. A launch that fails
  /// puts the reclaim record back and throws. It records `restored` only after the launch. It runs on the state queue.
  private func skipRestore(_ id: String) throws {
    guard let reclaim = entries[id]?.session.reclaim?.value else { return }
    try updateReclaim(id) { $0 = nil }
    refreshClaudeDeadMessage(id)
    do {
      try launchHeld(id, reclaim.launch ?? .resume)
    } catch {
      logFailure("can't put the reclaim of \(id) back") { try updateReclaim(id, keepUnsaved: true) { $0 = reclaim } }
      refreshClaudeDeadMessage(id)
      throw error
    }
    record(id, "restored", ["skipped": true])
  }

  /// Starts the session's stopped claude when `trigger` or a held message asks for it. It runs on the state queue.
  private func launchHeld(_ id: String, _ trigger: LaunchTrigger?) throws {
    guard trigger != nil || entries[id]?.pending.isEmpty == false, claudeState(id) == .stopped else { return }
    try launch(id, prompt: nil, trigger: trigger ?? .pending)
  }

  /// Finishes the moves of each reclaim that a restart stopped and queues each restore that waited for a slot. It
  /// starts the restore that a reclaimed session's held message asked for. It stops the orphaned processes of each
  /// restore that ran, and then fails that restore. `load` calls it on the state queue.
  func recoverReclaims() {
    var markers: [String: Session] = [:]
    var leaders: [(pid: Int, start: Int64, session: Session)] = []
    var asked: [String] = []
    for e in entries.values.sorted(by: { $0.session.id < $1.session.id }) {
      guard let reclaim = e.session.reclaim else { continue }
      let id = e.session.id
      switch reclaim.state {
      case .reclaiming:
        let session = e.session
        DispatchQueue.global().async { [self] in resumeReclaim(session, saved: reclaim.paths) }
      case .restoring where reclaim.waitsForSlot:
        restoreQueue.append(id)
      case .restoring:
        // The marker finds a restore that started before sbd recorded its pid.
        markers["\(Self.restoreMarker)=\(id)"] = e.session
        if let pid = reclaim.restorePid, let start = reclaim.restoreStart { leaders.append((pid, start, e.session)) }
        // The orphan holds its slot until sbd has stopped it.
        restoresInFlight.insert(id)
        orphanedRestores.insert(id)
      case .reclaimed:
        asked.append(id)
      case .failed:
        break
      }
    }
    asked.forEach(restoreIfAsked)
    startQueuedRestores()
    guard !markers.isEmpty else { return }
    scheduleRunQueue.async { [self, markers, leaders] in
      stopOrphanedRuns(markers)
      stopRestoreGroups(leaders)
      // The record names the restore's process until here, so a restart before the stop ends finds the orphan again.
      queue.async { [self] in
        for session in markers.values {
          restoresInFlight.remove(session.id)
          orphanedRestores.remove(session.id)
          cancelledRestores.withLock { _ = $0.remove(session.id) }
          guard entries[session.id]?.session.reclaim?.state == .restoring else { continue }
          failRestore(session.id, "sbd restarted during the restore")
        }
        startQueuedRestores()
      }
    }
  }

  /// Finishes the moves of a reclaim that a restart stopped. The folder can have changed while sbd was down, so it
  /// moves only the saved paths that the gate's read of the folder would delete now, and none when a check of the
  /// folder fails. It runs off the state queue.
  func resumeReclaim(_ session: Session, saved: [String]) {
    // Without a snapshot, the session's own idle shell counts as a user of the folder. The read at sbd's start can fail.
    if let fresh = buildSnapshot() { queue.sync { install(fresh) } }
    var plan = ReclaimPlan(session: session, checkedAt: nowMs())
    addFolderChecks(to: &plan)
    let deletes = Set(plan.deletes)
    if let refusal = plan.refusal, saved.contains(where: deletes.contains) {
      logLine("won't finish the moves of the reclaim of \(session.id): \(refusal)")
    }
    let paths = plan.refusal == nil ? saved.filter(deletes.contains) : []
    moveReclaimed(session.id, cwd: session.cwd, paths: paths, resumed: true)
  }

  /// Stops each restore's process group by the leader's pid that the record holds. The kernel hides the environment
  /// of a program that ships with macOS, such as the login shell that runs the restore, so `stopOrphanedRuns` can't
  /// find it by its marker. It runs off the state queue.
  private func stopRestoreGroups(_ leaders: [(pid: Int, start: Int64, session: Session)]) {
    let table = ProcessTable.readLocal()
    for leader in leaders {
      let members = Self.restoreGroup(pid: leader.pid, start: leader.start, in: table)
      guard !members.isEmpty else { continue }
      logFailure("can't stop the orphaned restore of \(leader.session.id)") {
        try stopLeftovers(members, of: leader.session, at: site(for: leader.session))
      }
    }
  }

  /// The pid and start time of each process in the group that the restore's first process leads, or none when that
  /// process no longer runs. The kernel gives a group's id to a new process once the group is gone, so without the
  /// leader nothing shows that a group with this id is the restore's. A member that started before the leader is
  /// another program, and it stays.
  static func restoreGroup(pid: Int, start: Int64, in table: ProcessTable) -> [Int: Int64] {
    guard table.row(pid)?.startTime == start else { return [:] }
    var members = [pid: start]
    for row in table.all where row.pgid == pid && row.startTime >= start { members[row.pid] = row.startTime }
    return members
  }

  // MARK: Listing and estimates

  /// The work sessions on this Mac, or those of the request's `project`, each with its reclaim or the gate's
  /// verdict and an estimate of what a reclaim frees. It runs off the state queue.
  private func reclaimList(_ args: JSON) throws -> JSON {
    let ids: [String] = try queue.sync {
      var project: String?
      if let key = args["project"] { project = try lookupGroup(["group": key]) }
      let sessions: [Session] = entries.values.map(\.session).filter { s in
        s.kind == .work && s.host == nil && !s.cwd.isEmpty && (project == nil || s.group == project)
      }
      return sessions.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map(\.id)
    }
    // Each row runs git, lsof, and du in its folder, so the rows run at once to fit within the client's timeout.
    let rows = OSAllocatedUnfairLock(initialState: [JSON?](repeating: nil, count: ids.count))
    DispatchQueue.concurrentPerform(iterations: ids.count) { i in
      let row = reclaimListRow(ids[i])
      rows.withLock { $0[i] = row }
    }
    return ["sessions": .array(rows.withLock { $0.compactMap { $0 } })]
  }

  private func reclaimListRow(_ id: String) -> JSON? {
    guard let session = queue.sync(execute: { entries[id]?.session }) else { return nil }
    var row: [String: JSON] = ["session": .string(id), "name": .string(session.name), "cwd": .string(session.cwd)]
    if let reclaim = session.reclaim {
      row["reclaim"] = (try? JSON(encoding: reclaim)) ?? .null
      return .object(row)
    }
    do {
      let plan = try planReclaim(id, every: false)
      if let refusal = plan.refusal {
        row["refusal"] = .string(refusal)
      } else {
        row["estimatedBytes"] = estimatedBytes(plan).map { .number(Double($0)) } ?? .null
        row["deletes"] = .number(Double(plan.deletes.count))
      }
    } catch {
      row["refusal"] = .string("\(error)")
    }
    return .object(row)
  }

  /// The disk use of the paths that the plan deletes, as `du` counts it, or nil when `du` fails or can't read all of
  /// a path. Clones and hard links make it an upper bound on what a delete frees. It runs off the state queue.
  func estimatedBytes(_ plan: ReclaimPlan) -> Int64? {
    let paths = plan.deletes.map { ReclaimPlan.absolute($0, in: plan.session.cwd) }
    guard let result = try? mac.machine.run("/usr/bin/du", ["-skP"] + paths, env: nil, input: nil, timeout: 300),
      result.status == 0, !result.timedOut
    else { return nil }
    let kilobytes = result.stdout.split(separator: "\n").compactMap {
      $0.split(separator: "\t").first.flatMap { Int64($0) }
    }
    // `du` prints one size for each path. Fewer sizes would make the sum less than what the reclaim deletes.
    return kilobytes.count == paths.count ? kilobytes.reduce(0, +) * 1024 : nil
  }

  /// `pending` holds the paths that wait for their delete on another volume than the trash. The reply doesn't count
  /// them as deleted, because that delete can still fail.
  private func reclaimJSON(_ plan: ReclaimPlan, dryRun: Bool, pending: [String], estimate: Int64?) -> JSON {
    let checks: [JSON] = plan.checks.map { check in
      var row: [String: JSON] = ["check": .string(check.name), "ok": .bool(check.refusal == nil)]
      if let refusal = check.refusal { row["refusal"] = .string(refusal) }
      return .object(row)
    }
    return [
      "session": .string(plan.session.id), "cwd": .string(plan.session.cwd),
      "repository": plan.repository.map(JSON.string) ?? .null, "dryRun": .bool(dryRun), "checks": .array(checks),
      "deletes": .array(plan.deletes.map(JSON.string)), "pending": .array(pending.map(JSON.string)),
      "keeps": .array(plan.keeps.map(JSON.string)),
      "leaves": .array(plan.leaves.map(JSON.string)), "estimatedBytes": estimate.map { .number(Double($0)) } ?? .null,
    ]
  }
}
