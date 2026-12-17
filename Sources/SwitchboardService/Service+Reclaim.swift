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

  /// config.json's `reclaim` section, as `currentConfig` reads it, so an edit applies without a restart of sbd.
  var reclaimSettings: ReclaimSettings { currentConfig?.reclaim ?? config.reclaim }

  /// The text of a Claude pane that a pause or a reclaim keeps from starting claude, or nil when nothing holds it.
  static func heldPaneMessage(_ session: Session) -> String? {
    if let pause = session.pause { return pausedPaneMessage(pause) }
    return session.reclaim == nil ? nil : reclaimedPaneMessage
  }

  /// The `reclaim` request. With `list`, it lists the work sessions on this Mac with their gate's verdict. With
  /// `dryRun`, it runs every check of the gate, lists each one, and deletes nothing. It runs off the state queue.
  func reclaimRequest(_ args: JSON) throws -> JSON {
    if args["list"]?.bool == true { return try reclaimList(args) }
    let id = try queue.sync { try lookup(args) }
    let plan = try planReclaim(id)
    let dryRun = args["dryRun"]?.bool == true
    if !dryRun {
      if let refusal = plan.refusal { throw APIError(refusal) }
      try reclaim(id, plan)
    }
    // After a reclaim the paths are in the trash, so only a dry run can measure them.
    return reclaimJSON(plan, dryRun: dryRun, estimate: dryRun && !plan.deletes.isEmpty ? estimatedBytes(plan) : nil)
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
    if entries[id]?.restoreLaunch == nil { entries[id]?.restoreLaunch = .resume }
    if skip {
      restoreQueue.removeAll { $0 == id }
      completeRestore(id, skipped: true)
      return ["session": .string(id), "restored": true, "skipped": true]
    }
    if reclaim.state == .failed { try update(id) { $0.reclaim?.state = .reclaimed } }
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
    let settings = reclaimSettings
    plan.repository = githubRepository(session.cwd, at: mac)
    let repo = plan.repository.flatMap { settings.repo($0) }
    let restoreRefusal: String? =
      if let repository = plan.repository {
        repo?.restore == nil
          ? "config.json names no restore command for \(repository) in reclaim.repos, so sbd couldn't put the deleted files back. Add one, then reclaim again."
          : nil
      } else {
        "\(session.cwd) has no GitHub remote, so config.json can't name a restore command for it in reclaim.repos."
      }
    plan.checks.append(("restore command", restoreRefusal))
    let keep = settings.keep + (repo?.keep ?? [])
    let rebuildable = Set(repo?.rebuildable ?? [])
    if !atTop {
      plan.checks.append(("rebuildable files", "sbd lists the ignored files only at the top folder of a checkout."))
    } else {
      do {
        for path in try readStatus(session.cwd, listingIgnored: true, at: mac).ignored {
          switch IgnoredPath.classify(path, keep: keep, rebuildable: rebuildable) {
          case .keep: plan.keeps.append(path)
          case .rebuildable: plan.deletes.append(path)
          case .unknown: plan.leaves.append(path)
          }
        }
        plan.checks.append(
          (
            "rebuildable files",
            plan.deletes.isEmpty
              ? "\(session.cwd) has no rebuildable ignored files, so a reclaim would free nothing." : nil
          ))
      } catch {
        plan.checks.append(("rebuildable files", "sbd can't list the ignored files of \(session.cwd): \(error)"))
      }
    }
    do {
      plan.checks.append(("folder users", try folderUseRefusal(session)?.description))
    } catch {
      plan.checks.append(("folder users", "sbd can't list the processes that use \(session.cwd): \(error)"))
    }
    return plan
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

  /// The refusal that names the processes that use the session's folder, or nil when none does. The session's own
  /// shell pane counts as no use while it runs no command. It runs off the state queue.
  func folderUseRefusal(_ session: Session) throws -> APIError? {
    let (table, idleShell) = queue.sync { () -> (ProcessTable, Int?) in
      let table = processes(of: session.id)
      guard let row = paneRow(session.id, .shell), !row.dead else { return (table, nil) }
      return (table, table.children(of: row.pid).allSatisfy(\.isZombie) ? row.pid : nil)
    }
    let users = try mac.folderUsers(session.cwd).filter { $0.pid != idleShell }
    guard !users.isEmpty else { return nil }
    let named = users.map { "\($0.pid) (\(table.command(of: $0.pid) ?? "?"), \($0.use.rawValue) \($0.path))" }
    return APIError(
      "Processes use \(session.cwd): \(named.joined(separator: ", ")). Stop them, then reclaim \(session.mention) again."
    )
  }

  // MARK: Reclaiming

  /// Records the reclaim, checks the folder's users again, and moves the paths to the trash. A failed check clears
  /// the record and throws. It runs off the state queue.
  private func reclaim(_ id: String, _ plan: ReclaimPlan) throws {
    let session = plan.session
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
      try update(id) {
        $0.reclaim = Reclaim(state: .reclaiming, at: nowMs(), repository: repository, paths: plan.deletes)
      }
    }
    // A process that started after the gate and before the record would lose files that it uses.
    do {
      if let refusal = try folderUseRefusal(session) { throw refusal }
    } catch {
      queue.sync { _ = logFailure("can't clear the reclaim of \(id)") { try update(id) { $0.reclaim = nil } } }
      throw error
    }
    moveReclaimed(id, cwd: session.cwd, paths: plan.deletes)
  }

  /// Moves each path that is still in `cwd` to the trash with a rename, records the reclaim as done, and deletes
  /// the trash's copies on `trashQueue`. A path whose folder resolves outside `cwd` stays. A path on another volume
  /// than the trash is deleted where it is, on `trashQueue`, and the reclaim is done only after those deletes. Once
  /// the deletes end, the reclaim records how much free space the volume gained. It runs off the state queue. A
  /// restart of sbd during a reclaim calls it again.
  func moveReclaimed(_ id: String, cwd: String, paths: [String]) {
    let before = freeBytes(cwd)
    let sameVolume = linkStatus(cwd).map(trashShares(volumeOf:)) ?? false
    var otherVolume: [String] = []
    for path in paths {
      let source = ReclaimPlan.absolute(path, in: cwd)
      guard linkStatus(source) != nil else { continue }
      guard Self.resolves(parentOf: source, inside: cwd) else {
        logLine("won't reclaim \(source) of \(id): its folder resolves outside \(cwd)")
        continue
      }
      guard sameVolume else {
        otherVolume.append(source)
        continue
      }
      let target = "\(home.trash)/reclaim-\(id)-\(UUID().uuidString)"
      let failure = rename(source, to: target)
      if failure == 0 {
        purge(target)
      } else {
        logLine("can't move \(source) of \(id) to the trash: \(UnixSocket.errnoText(failure))")
      }
    }
    // A restore writes where the in-place deletes run, so the reclaim stays `reclaiming` until they end.
    if otherVolume.isEmpty { queue.sync { finishReclaimMoves(id, count: paths.count) } }
    trashQueue.async { [self] in
      for path in otherVolume {
        logFailure("can't delete \(path) of the reclaim of \(id)") { try FileManager.default.removeItem(atPath: path) }
      }
      if !otherVolume.isEmpty { queue.async { [self] in finishReclaimMoves(id, count: paths.count) } }
      guard let before, let after = freeBytes(cwd) else { return }
      queue.async { [self] in
        guard entries[id]?.session.reclaim != nil else { return }
        logFailure("can't record the space the reclaim of \(id) freed") {
          try update(id) { $0.reclaim?.freedBytes = max(0, after - before) }
        }
      }
    }
  }

  /// Records the reclaim as done once its paths are gone, and starts the restore that something asked for while the
  /// paths moved. It runs on the state queue.
  private func finishReclaimMoves(_ id: String, count: Int) {
    guard entries[id]?.session.reclaim?.state == .reclaiming else { return }
    // Only a restart during the moves reads the paths, so the record drops them.
    _ = logFailure("can't record the reclaim of \(id)") {
      try update(id) {
        $0.reclaim?.state = .reclaimed
        $0.reclaim?.paths = []
      }
    }
    record(id, "reclaimed", ["paths": .number(Double(count))])
    if let session = entries[id]?.session, let held = Self.heldPaneMessage(session) { setClaudeDeadMessage(id, held) }
    if entries[id]?.pending.isEmpty == false || entries[id]?.restoreLaunch != nil { beginRestore(id) }
  }

  /// Whether the folder that holds `path` resolves to `root` or a folder inside it, so a symlinked folder on the way
  /// can't make a rename take a path outside the worktree.
  static func resolves(parentOf path: String, inside root: String) -> Bool {
    guard let resolved = realPath((path as NSString).deletingLastPathComponent), let top = realPath(root) else {
      return false
    }
    return resolved == top || resolved.hasPrefix(top.hasSuffix("/") ? top : top + "/")
  }

  /// The bytes free to this user on the volume of `path`, or nil when `statfs` fails.
  func freeBytes(_ path: String) -> Int64? {
    var fs = statfs()
    guard statfs(path, &fs) == 0 else { return nil }
    return Int64(fs.f_bavail) * Int64(fs.f_bsize)
  }

  // MARK: Restoring

  /// Starts the restore of a reclaimed session that something asked to start, and remembers the launch that the
  /// restore's end makes. It runs on the state queue.
  func holdForRestore(_ id: String, trigger: LaunchTrigger) {
    if entries[id]?.restoreLaunch == nil { entries[id]?.restoreLaunch = trigger }
    beginRestore(id)
  }

  /// Queues the restore of a reclaimed session and starts it when a slot is free. It changes nothing while the
  /// reclaim still moves its files, because the move's end starts the restore. A restore that runs stays as it is. A
  /// failed restore waits for `sb restore`. It runs on the state queue.
  func beginRestore(_ id: String) {
    guard entries[id]?.session.reclaim?.state == .reclaimed else { return }
    guard
      logFailure(
        "can't record the restore of \(id)",
        {
          try update(id) {
            $0.reclaim?.state = .restoring
            $0.reclaim?.endRestoreRun()
            $0.reclaim?.failure = nil
          }
        })
    else { return }
    if !restoreQueue.contains(id) { restoreQueue.append(id) }
    startQueuedRestores()
  }

  /// Starts the queued restores while fewer than `maxConcurrentRestores` run. It runs on the state queue.
  func startQueuedRestores() {
    let slots = reclaimSettings.maxConcurrentRestores
    while restoresInFlight.count < slots, !restoreQueue.isEmpty {
      startRestore(restoreQueue.removeFirst())
    }
  }

  /// Runs the repo's restore command with the login shell in the session's folder, as a script schedule runs, and
  /// writes its output to `restore.log` in the session's reclaimed folder. It runs on the state queue.
  private func startRestore(_ id: String) {
    guard let session = entries[id]?.session, let reclaim = session.reclaim, reclaim.state == .restoring else {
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
    guard
      logFailure(
        "can't record the start of the restore of \(id)",
        {
          try update(id) { $0.reclaim?.restoreSince = nowMs() }
        })
    else { return }
    record(id, "restoring", ["log": .string(log)])
    restoresInFlight.insert(id)
    scheduleRunQueue.async { [self] in
      let result = Result {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return try DetachedRun.run(
          executable: argv[0], arguments: Array(argv.dropFirst()), env: env, folder: cwd, log: log,
          timeout: timeout,
          onStart: { pid in
            // Without its start time, a recorded pid could later name another program.
            guard let start = Processes.startTime(of: Int(pid)) else { return }
            _ = queue.sync {
              logFailure("can't record the pid of the restore of \(id)") {
                try update(id) {
                  $0.reclaim?.restorePid = Int(pid)
                  $0.reclaim?.restoreStart = start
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
    defer { startQueuedRestores() }
    guard entries[id]?.session.reclaim?.state == .restoring else { return }
    switch result {
    case .failure(let error):
      failRestore(id, "\(error)")
    case .success(let run) where run.reason == .timedOut:
      failRestore(id, Self.restoreFailure("timed out after \(Int(timeout)) s", tail: run.tail))
    case .success(let run) where run.exit != 0:
      failRestore(id, Self.restoreFailure(run.exit.map { "exited with status \($0)" } ?? "ended", tail: run.tail))
    case .success:
      completeRestore(id, skipped: false)
    }
  }

  /// The failure line: how the command ended, and its last line of output.
  static func restoreFailure(_ ending: String, tail: String?) -> String {
    [ending, tail].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: ": ")
  }

  /// Records a failed restore. The session's messages keep waiting. It runs on the state queue.
  func failRestore(_ id: String, _ failure: String) {
    logFailure("can't record the failed restore of \(id)") {
      try update(id) {
        $0.reclaim?.state = .failed
        $0.reclaim?.failure = failure
        $0.reclaim?.endRestoreRun()
      }
    }
    record(id, "restore-failed", ["error": .string(failure)])
  }

  /// Ends the reclaim and starts claude when something asked for it while the reclaim held it. It runs on the state
  /// queue.
  func completeRestore(_ id: String, skipped: Bool) {
    guard logFailure("can't end the reclaim of \(id)", { try update(id) { $0.reclaim = nil } }) else { return }
    record(id, "restored", skipped ? ["skipped": true] : [:])
    setClaudeDeadMessage(id, entries[id].flatMap { Self.heldPaneMessage($0.session) } ?? Self.stoppedPaneMessage)
    let trigger = entries[id]?.restoreLaunch
    entries[id]?.restoreLaunch = nil
    guard trigger != nil || entries[id]?.pending.isEmpty == false, claudeState(id) == .stopped else { return }
    logFailure("can't start claude in \(id) after its restore") {
      try launch(id, prompt: nil, trigger: trigger ?? .pending)
    }
  }

  /// Finishes the moves of each reclaim that a restart stopped and queues each restore that waited for a slot. It
  /// fails each restore that ran and stops that restore's orphaned processes. `load` calls it on the state queue.
  func recoverReclaims() {
    var markers: [String: Session] = [:]
    var leaders: [(pid: Int, start: Int64, session: Session)] = []
    for e in entries.values.sorted(by: { $0.session.id < $1.session.id }) {
      guard let reclaim = e.session.reclaim else { continue }
      let id = e.session.id
      switch reclaim.state {
      case .reclaiming:
        let cwd = e.session.cwd
        DispatchQueue.global().async { [self] in moveReclaimed(id, cwd: cwd, paths: reclaim.paths) }
      case .restoring where reclaim.waitsForSlot:
        restoreQueue.append(id)
      case .restoring:
        // The marker finds a restore that started before sbd recorded its pid.
        markers["\(Self.restoreMarker)=\(id)"] = e.session
        if let pid = reclaim.restorePid, let start = reclaim.restoreStart { leaders.append((pid, start, e.session)) }
        failRestore(id, "sbd restarted during the restore")
      case .reclaimed, .failed:
        break
      }
    }
    startQueuedRestores()
    guard !markers.isEmpty else { return }
    scheduleRunQueue.async { [self] in
      stopOrphanedRuns(markers)
      stopRestoreGroups(leaders)
    }
  }

  /// Stops each restore's process group by the leader's pid that the record holds. The kernel hides the environment
  /// of a program that ships with macOS, such as the login shell that runs the restore, so `stopOrphanedRuns` can't
  /// find it by its marker. A member that started before the leader is another program that reused a pid, and it
  /// stays. A leader's pid that now names a process with another start time means the group is gone, so nothing
  /// stops. It runs off the state queue.
  private func stopRestoreGroups(_ leaders: [(pid: Int, start: Int64, session: Session)]) {
    let table = ProcessTable.readLocal()
    for leader in leaders {
      // A start of 0 means sbd couldn't read it, so the start can't tell the restore's processes from others.
      if leader.start == 0 { continue }
      // The kernel gives a group's id to a new process only after the group is gone.
      if let holder = table.row(leader.pid), holder.startTime != leader.start { continue }
      var members: [Int: Int64] = [:]
      for row in table.all where row.pgid == leader.pid && row.startTime >= leader.start {
        members[row.pid] = row.startTime
      }
      if table.row(leader.pid)?.startTime == leader.start { members[leader.pid] = leader.start }
      guard !members.isEmpty else { continue }
      logFailure("can't stop the orphaned restore of \(leader.session.id)") {
        try stopLeftovers(members, of: leader.session, at: site(for: leader.session))
      }
    }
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

  /// The disk use of the paths that the plan deletes, as `du` counts it, or nil when `du` fails. Clones and hard
  /// links make it an upper bound on what a delete frees. It runs off the state queue.
  func estimatedBytes(_ plan: ReclaimPlan) -> Int64? {
    let paths = plan.deletes.map { ReclaimPlan.absolute($0, in: plan.session.cwd) }
    guard let result = try? mac.machine.run("/usr/bin/du", ["-skP"] + paths, env: nil, input: nil, timeout: 300)
    else { return nil }
    let kilobytes = result.stdout.split(separator: "\n").compactMap {
      $0.split(separator: "\t").first.flatMap { Int64($0) }
    }
    return kilobytes.isEmpty ? nil : kilobytes.reduce(0, +) * 1024
  }

  private func reclaimJSON(_ plan: ReclaimPlan, dryRun: Bool, estimate: Int64?) -> JSON {
    let checks: [JSON] = plan.checks.map { check in
      var row: [String: JSON] = ["check": .string(check.name), "ok": .bool(check.refusal == nil)]
      if let refusal = check.refusal { row["refusal"] = .string(refusal) }
      return .object(row)
    }
    return [
      "session": .string(plan.session.id), "cwd": .string(plan.session.cwd),
      "repository": plan.repository.map(JSON.string) ?? .null, "dryRun": .bool(dryRun), "checks": .array(checks),
      "deletes": .array(plan.deletes.map(JSON.string)), "keeps": .array(plan.keeps.map(JSON.string)),
      "leaves": .array(plan.leaves.map(JSON.string)), "estimatedBytes": estimate.map { .number(Double($0)) } ?? .null,
    ]
  }
}
