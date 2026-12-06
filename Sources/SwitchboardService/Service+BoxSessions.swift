import Foundation
import SwitchboardCore

/// Where the creation of one per-session box stands. It lives in memory. `load` rebuilds it for each box session
/// whose claude never started, and the box record keeps the time of the next attempt.
struct BoxCreation {
  /// The creation job runs, or a removal runs the failed-creation delete.
  var running = false
  /// hogli runs for the box.
  var hogli = false
  /// The creation stopped, and the session needs the user.
  var ended = false
  /// When the box's link, setup, or checkout first failed after the box ran.
  var firstUnpreparedAt: Int64?
}

/// A box per session on a perSession host. `sb new` and `sb spawn` save the session with a box record and a queued
/// start, and return. A job then creates the workspace with hogli, opens the box's own link, sets the box up, and
/// checks out the session's branch, and the queued start runs claude. Until the checkout, the session reads as unread,
/// so nothing starts claude or pastes into it.
extension Service {
  /// How long a box that ran waits before its link, setup, and checkout run again after one of them failed. Those
  /// steps stop after `BoxStartSchedule.giveUpMs`.
  static let boxPrepareRetryMs: Int64 = 60_000

  // MARK: Starting a session

  /// The box record of a new session on its own box of the perSession host `name`. It refuses a request without a
  /// branch, with a worktree, or with a folder that the host's `repos` don't name as typed. It refuses a workspace that
  /// `coder list` already lists, because sbd never takes over a box that it didn't create. It also refuses when
  /// `coder list` lists the other region's workspace with the same label, because hogli would start that one. The
  /// session's start returns once the session is saved, and the creation job makes the box. It runs off the state
  /// queue.
  func newBoxRecord(_ args: NewSession, onHost name: String) throws -> BoxRecord {
    let host = try hostConfig(name)
    guard let branch = args.branch, !branch.isEmpty else {
      throw APIError("a session on \(name) needs --branch, because its box takes its label from the branch")
    }
    if args.worktree == true {
      throw APIError("a session on \(name) runs in its own box's checkout, not in a worktree")
    }
    guard host.repos.values.contains(args.path) else {
      let folders = Set(host.repos.values).sorted().joined(separator: ", ")
      throw APIError(
        "a session on \(name) runs in a folder that its repos in \(home.config) name as typed, and \(args.path) is none of: \(folders)"
      )
    }
    if args.account?.isEmpty == false { throw Self.noAccount(on: name) }
    try queue.sync { try refuseGroup(of: probeSession(parent: args.parent, group: args.group), onHost: name) }
    try refuseReservedName(args.name ?? branch)
    let format = try mac.machine.run(mac.git(), ["check-ref-format", "--branch", branch])
    guard format.status == 0 else { throw APIError("\(branch) is not a name that git takes for a branch") }
    let owner = try coderUserName()
    let region = host.region ?? "us-east-1"
    let label = try BoxLabel.derive(branch: branch, owner: owner, region: region)
    let workspace = BoxLabel.workspace(label: label, owner: owner, region: region)
    let read = readCoderList()
    guard read.workspaces != nil else {
      throw APIError("sbd can't tell whether \(workspace) exists: \(read.error ?? "coder list failed")")
    }
    if read.workspace(workspace) != nil {
      throw APIError("\(workspace) already exists, and sbd didn't create it for this session")
    }
    let twinRegion = region == "eu-central-1" ? "us-east-1" : "eu-central-1"
    let twin = BoxLabel.workspace(label: label, owner: owner, region: twinRegion)
    if read.workspace(twin) != nil {
      throw APIError(
        "\(twin) already has the label \(label), so hogli would use it instead of creating \(workspace). Use another branch name"
      )
    }
    return BoxRecord(workspace: workspace)
  }

  /// Refuses a workspace that the record of another session holds. It runs on the state queue.
  func refuseTakenBox(_ workspace: String) throws {
    if let other = entries.values.first(where: { $0.session.box?.workspace == workspace }) {
      throw APIError("\(workspace) is the box of \(mention(other.session.id)). Name another branch")
    }
  }

  /// The refusal of `rm --worktree`, `rm --done --worktree`, and `cleanup` for a session whose box is ready, or nil
  /// for any other session. sbd can't yet show that a box holds no work that a delete would lose, so it never deletes
  /// a box that ran (#637). A box whose creation hasn't finished goes through `removeUnfinishedBox`, which keeps the
  /// failed-creation delete. It runs on the state queue.
  func boxDeleteRefusal(_ id: String) -> APIError? {
    guard let session = entries[id]?.session, let box = session.box, box.deletedAt == nil, boxCreations[id] == nil
    else { return nil }
    let workspace = box.workspace
    return APIError(
      "sbd doesn't delete per-session boxes, so it kept \(session.mention) and its box \(workspace). Run `sb rm \(id)` "
        + "to remove the session and keep the box, and \(CoderWorkspace.deleteCommand(workspace)) to delete the box "
        + "once it holds nothing you need.")
  }

  /// Whether config.json gives the host the perSession layout. It throws as `hostConfig` does.
  func isPerSession(_ host: String) throws -> Bool { try hostConfig(host).layout == .perSession }

  /// The folder that the perSession host's `repos` name for `repository`, an owner/name key. The box doesn't exist
  /// yet, so the folder is the value as typed.
  func boxCheckout(_ repository: String, onHost name: String) throws -> String {
    let repos = try hostConfig(name).repos
    guard Followup.isRepository(repository), let folder = Self.configuredCheckout(repository, in: repos) else {
      let keys = repos.keys.sorted().joined(separator: ", ")
      throw APIError(
        "a session on \(name) starts in a repo that its repos in \(home.config) name as owner/name, and \(repository) is none of: \(keys)"
      )
    }
    return folder
  }

  /// Changes the session's box record and saves the session. It runs on the state queue.
  func updateBox(_ id: String, _ change: (inout BoxRecord) -> Void) throws {
    guard var box = entries[id]?.session.box?.value else { return }
    change(&box)
    try update(id) { $0.box = Box(box) }
  }

  /// The user name of Coder's login, which sbd reads once per run. It runs off the state queue.
  func coderUserName() throws -> String {
    if let known = queue.sync(execute: { coderUser }) { return known }
    let name = try boxTools.me()
    queue.sync { coderUser = name }
    return name
  }

  /// Registers the new session's box site, queues the session's start with the prompt, and records that its box is
  /// starting. The next tick starts the creation job. It runs on the state queue.
  func beginBoxCreation(_ id: String, prompt: String?) throws {
    guard let session = entries[id]?.session, let box = session.box else { return }
    registerBoxSite(session, listening: true)
    boxCreations[id] = BoxCreation()
    record(id, "box", BoxFact(workspace: box.workspace, state: .starting).data)
    queueStart(id, trigger: .create)
    if let prompt, !prompt.isEmpty { try queueMessage(id, prompt, by: .you) }
    startBoxCreationJob(id)
  }

  // MARK: The box's site

  /// Adds the site of the session's box to the registry, with the host's config and the box's workspace, and
  /// returns it. It returns nil for a session without a box, with a box that sbd deleted, or whose host config.json
  /// no longer lists with the perSession layout. With `listening`, it starts the site's listener, which
  /// `HostServer.start` starts for the sites that `load` adds. It runs on the state queue.
  @discardableResult
  func registerBoxSite(_ session: Session, listening: Bool) -> RemoteSite? {
    guard let key = session.siteKey, case .box = key, let box = session.box, box.deletedAt == nil,
      var host = config.hosts[key.host], host.layout == .perSession
    else { return nil }
    host.workspace = box.workspace
    let site = sites.add(key: key, config: host, destination: "coder.\(box.workspace)")
    if listening { HostServer.serve(service: self, key: key, site: site) }
    return site
  }

  /// Ends the creation of a forgotten session's box and removes the box's site, with all that sbd keeps for the
  /// site and the site's rows in the host-event tables. The box stays. It runs on the state queue.
  func forgetBox(_ session: Session) {
    boxCreations[session.id] = nil
    guard session.box != nil, let key = session.siteKey else { return }
    unregisterBoxSite(key)
    logFailure("can't forget the host events of \(key.folder)") { try store.forgetHostSite(key.folder) }
  }

  /// Removes the site of a box from the registry, with all that sbd keeps for the site. It keeps the site's rows in
  /// the host-event tables. A creation that gives up keeps its session. A restart that registers that session's site
  /// again needs the rows to skip the spool's lines that sbd recorded. It runs on the state queue.
  private func unregisterBoxSite(_ key: SiteKey) {
    sites.remove(key)
    siteStates[key] = nil
    rmdir("\(home.hostsFolder)/\(key.folder)")
  }

  /// Whether the creation of a per-session box owns the site, so the start and the idle close of a ready box leave it
  /// alone. It runs on the state queue.
  func creationOwns(_ key: SiteKey) -> Bool {
    guard case .box(_, let id) = key else { return false }
    return boxCreations[id] != nil
  }

  /// Why a request can't use the site while the creation of its box owns it, or nil. It runs on the state queue.
  func boxCreationRefusal(_ key: SiteKey) -> String? {
    guard case .box(_, let id) = key, let creation = boxCreations[id], let box = entries[id]?.session.box else {
      return nil
    }
    return creation.ended
      ? "the creation of \(box.workspace) stopped. `sb get \(id)` says why" : "sbd is creating \(box.workspace)"
  }

  /// Registers the site of each session's box that sbd did not delete, and resumes each creation that had not
  /// finished. A retry keeps the time that the record holds, and a creation that stopped stays stopped. `load`
  /// calls it.
  func resumeBoxSessions() {
    for e in entries.values where e.session.box != nil {
      registerBoxSite(e.session, listening: false)
      guard !e.session.started else { continue }
      let ended = e.facts.box?.value.state == .failed
      boxCreations[e.session.id] = BoxCreation(ended: ended)
      // The queued start lives in memory, so it is queued again here.
      if !ended {
        entries[e.session.id]?.queuedSince = e.session.created
        entries[e.session.id]?.queuedTrigger = .create
      }
    }
  }

  /// Whether the creation of the session's box at the site stopped, so nothing opens the box's link again. It runs on
  /// the state queue.
  func creationEnded(_ key: SiteKey) -> Bool {
    guard case .box(_, let id) = key else { return false }
    return boxCreations[id]?.ended == true
  }

  // MARK: The creation job

  /// What one attempt of the creation job ended with.
  enum BoxCreationOutcome {
    /// The branch is checked out in the box, and the queued start may run.
    case ready
    /// The creation failed with the line, and `BoxStartSchedule` decides the next attempt.
    case failed(String)
    /// sbd kept a workspace that it can't show never ran, with the line for the user.
    case kept(String)
    /// The box ran, and its link, its setup, or the checkout failed with the reason.
    case unprepared(String)
  }

  /// Starts each attempt whose time came. The tick calls it.
  func superviseBoxCreations(now: Int64) {
    for (id, creation) in boxCreations where !creation.running && !creation.ended {
      if entries[id]?.session.box?.retryAt ?? now <= now { startBoxCreationJob(id) }
    }
  }

  /// Starts one attempt, which runs off the state queue. It runs on the state queue.
  private func startBoxCreationJob(_ id: String) {
    guard let box = entries[id]?.session.box else { return }
    boxCreations[id]?.running = true
    if box.retryAt != nil {
      logFailure("can't save the box record of \(id)") { try updateBox(id) { $0.retryAt = nil } }
    }
    let starting = BoxFact(workspace: box.workspace, state: .starting)
    if entries[id]?.facts.box?.value != starting { record(id, "box", starting.data) }
    DispatchQueue.global().async { [self] in
      let outcome = runBoxCreation(id)
      queue.async { [self] in finishBoxCreation(id, outcome) }
    }
  }

  /// One attempt: it creates the box unless sbd saw it run, then opens its link, sets it up, and checks out the
  /// branch. It runs off the state queue.
  private func runBoxCreation(_ id: String) -> BoxCreationOutcome {
    guard let session = queue.sync(execute: { entries[id]?.session }), let key = session.siteKey,
      let box = session.box
    else { return .unprepared("sbd has no session \(id)") }
    guard let site = sites.site(key) else {
      return .unprepared("\(home.config) lists no host \(key.host) with the perSession layout")
    }
    return withSiteUse(site) {
      if !box.ran, let stopped = createBox(id, box.value) { return stopped }
      do {
        try prepareBox(id, site)
        return .ready
      } catch {
        return .unprepared(oneLine("\(error)", max: 300))
      }
    }
  }

  /// Creates the session's box with hogli. The first attempt reads `coder list` and keeps a workspace that the read
  /// lists. Each later attempt deletes the workspace that the last one left through `deleteFailedBox`, so the box
  /// starts again from build 1. The record takes the workspace's id only when hogli's output shows that this run
  /// created the workspace, so sbd never deletes a workspace that someone else created after its read. Without that
  /// line, a listed workspace is kept. It returns nil once `coder list` shows the box running with an agent, and the
  /// attempt's end otherwise. It runs off the state queue.
  private func createBox(_ id: String, _ box: BoxRecord) -> BoxCreationOutcome? {
    let workspace = box.workspace
    if box.id == nil, box.failures == 0 {
      let read = readCoderList()
      guard let listed = read.workspaces else { return .failed(read.error ?? "coder list failed") }
      if let refusal = FailedBoxDelete.refusal(record: box, listed: listed, hogliRunning: false) {
        return .kept(FailedBoxDelete.kept(workspace, because: refusal))
      }
    } else if case .kept(let line) = deleteFailedBox(id) {
      return .kept(line)
    }
    let argv: [String]
    do {
      argv = try HogliStart.argv(workspace: workspace, owner: try coderUserName(), create: true)
    } catch {
      return .failed(oneLine("\(error)", max: 200))
    }
    queue.sync { boxCreations[id]?.hogli = true }
    let run = Result { try boxTools.start(argv) }
    queue.sync { boxCreations[id]?.hogli = false }
    // Only coder list shows that the box runs, never hogli's exit status alone.
    let after = readCoderList()
    let created = (try? run.get()).map { HogliStart.created(workspace, output: $0.stdout) } ?? false
    if !created, let listed = after.workspaces,
      let refusal = FailedBoxDelete.refusal(record: box, listed: listed, hogliRunning: false)
    {
      return .kept(FailedBoxDelete.kept(workspace, because: refusal))
    }
    var ran = false
    if created, let listed = after.workspace(workspace) {
      ran = listed.status == "running" && !listed.agents.isEmpty
      queue.sync {
        guard entries[id] != nil else { return }
        logFailure("can't save the box record of \(id)") {
          try updateBox(id) {
            $0.id = listed.id
            $0.ran = ran
          }
        }
      }
    }
    if ran { return nil }
    switch run {
    case .failure(let error):
      return .failed(oneLine("\(error)", max: 200))
    case .success(let r):
      return .failed(Self.hogliFailure(r, workspace, after: after))
    }
  }

  /// Opens the box's link and sets the box up, fetches, and checks out the session's branch in its folder: the local
  /// branch when it exists, else `origin/<branch>`, else a new branch at the box's HEAD. It then saves the folder's
  /// path, ends the creation, makes the shell pane, and runs the queued starts. Each step can run again after a
  /// failure. It runs off the state queue.
  private func prepareBox(_ id: String, _ site: RemoteSite) throws {
    try awaitRemoteSite(site)
    guard let session = queue.sync(execute: { entries[id]?.session }), let branch = session.branch else {
      throw APIError("sbd has no session \(id) with a branch")
    }
    let cwd = try site.expand(session.cwd)
    let gitPath = try site.git()
    try site.confirmed("the checkout of \(branch)") { machine in
      func git(_ args: [String]) throws -> CommandResult {
        try machine.run(gitPath, ["-C", cwd] + args, env: nil, input: nil, timeout: TimedMachine.worktreeChangeSeconds)
      }
      let fetch = try git(["fetch", "origin"])
      guard fetch.status == 0 else { throw APIError("git fetch origin in \(cwd): \(fetch.problem)") }
      let current = try git(["branch", "--show-current"])
      guard current.stdout.trimmingCharacters(in: .whitespacesAndNewlines) != branch else { return }
      let switched: CommandResult
      if try git(["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"]).status == 0 {
        switched = try git(["switch", branch])
      } else if try git(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(branch)"]).status == 0 {
        switched = try git(["switch", "--track", "origin/\(branch)"])
      } else {
        switched = try git(["switch", "-c", branch])
      }
      guard switched.status == 0 else { throw APIError("git switch \(branch) in \(cwd): \(switched.problem)") }
    }
    try queue.sync {
      guard entries[id] != nil else { return }
      try update(id) { $0.cwd = cwd }
      boxCreations[id] = nil
      if entries[id]?.session.shellClosed != true {
        logFailure("can't open the shell pane of \(id)") {
          try site.terminals().create(paneName(id, .shell), cwd: cwd, env: newPaneEnv(id))
        }
      }
      runQueuedStarts(now: nowMs())
    }
  }

  /// Ends an attempt on the state queue. A failed creation counts in the record and retries on the schedule of
  /// `BoxStartSchedule`. When the schedule gives up, the failed-creation delete runs and the session needs the user.
  /// A kept workspace stops the creation. A box that ran and failed a later step tries that step again.
  private func finishBoxCreation(_ id: String, _ outcome: BoxCreationOutcome) {
    guard var creation = boxCreations[id], let box = entries[id]?.session.box else { return }
    creation.running = false
    let now = nowMs()
    func recordBox(_ state: BoxFact.State, _ error: String, retryAt: Int64? = nil) {
      record(id, "box", BoxFact(workspace: box.workspace, state: state, error: error, retryAt: retryAt).data)
    }
    func retry(
      at next: Int64, _ error: String, failures: Int = box.failures, firstFailureAt: Int64? = box.firstFailureAt
    ) {
      logFailure("can't save the box record of \(id)") {
        try updateBox(id) {
          $0.failures = failures
          $0.firstFailureAt = firstFailureAt
          $0.retryAt = next
        }
      }
      recordBox(.retrying, error, retryAt: next)
    }
    switch outcome {
    case .ready:
      return
    case .unprepared(let error):
      logLine("\(id): \(box.workspace) is not ready: \(error)")
      let first = creation.firstUnpreparedAt ?? now
      creation.firstUnpreparedAt = first
      if now - first < BoxStartSchedule.giveUpMs {
        retry(at: now + Self.boxPrepareRetryMs, error)
      } else {
        endBoxCreation(id, &creation)
        recordBox(.failed, error)
      }
    case .kept(let line):
      logLine("\(id): \(line)")
      endBoxCreation(id, &creation)
      recordBox(.failed, line)
    case .failed(let error):
      logLine("\(id): \(box.workspace) didn't start: \(error)")
      let after = BoxStartSchedule.afterFailure(failures: box.failures, firstFailureAt: box.firstFailureAt, now: now)
      if let next = after.retryAt {
        retry(at: next, error, failures: after.failures, firstFailureAt: after.firstFailureAt)
      } else {
        logFailure("can't save the box record of \(id)") {
          try updateBox(id) {
            $0.failures = after.failures
            $0.firstFailureAt = after.firstFailureAt
          }
        }
        creation.running = true
        giveUpBoxCreation(id, box.workspace, error: error)
      }
    }
    boxCreations[id] = creation
  }

  /// Runs the failed-creation delete off the state queue, then stops the creation and records the failure. A
  /// workspace that the delete kept stays registered, and the line says why. It runs on the state queue.
  private func giveUpBoxCreation(_ id: String, _ workspace: String, error: String) {
    DispatchQueue.global().async { [self] in
      let removal = deleteFailedBox(id)
      queue.async { [self] in
        guard var ending = boxCreations[id] else { return }
        ending.running = false
        endBoxCreation(id, &ending)
        boxCreations[id] = ending
        func recordFailed(_ line: String) {
          record(id, "box", BoxFact(workspace: workspace, state: .failed, error: line).data)
        }
        if case .kept(let line) = removal {
          recordFailed(line)
        } else {
          logFailure("can't save the box record of \(id)") { try updateBox(id) { $0.deletedAt = nowMs() } }
          if let key = entries[id]?.session.siteKey { unregisterBoxSite(key) }
          recordFailed(error)
        }
      }
    }
  }

  /// Stops the creation and closes the box's link, so a box that ran can stop. It runs on the state queue.
  private func endBoxCreation(_ id: String, _ creation: inout BoxCreation) {
    creation.ended = true
    if let key = entries[id]?.session.siteKey { sites.site(key)?.link.disconnect() }
  }

  // MARK: The failed-creation delete

  /// What `deleteFailedBox` did with the workspace.
  enum FailedBoxRemoval {
    case deleted
    /// `coder list` no longer lists the workspace.
    case gone
    /// sbd kept the workspace, with the line for the user.
    case kept(String)
  }

  /// Deletes the workspace that a failed creation of the session's box left, when `FailedBoxDelete` allows it on a
  /// fresh `coder list`. A list that fails or can't be read keeps the workspace. Once the workspace is gone, it
  /// clears the record's id. The retry, the give-up, and `rm` all call it. It runs off the state queue.
  func deleteFailedBox(_ id: String) -> FailedBoxRemoval {
    let held = queue.sync { entries[id]?.session.box.map { (box: $0.value, hogli: boxCreations[id]?.hogli == true) } }
    guard let box = held?.box else { return .gone }
    let workspace = box.workspace
    let read = readCoderList()
    guard let listed = read.workspaces else {
      return .kept(FailedBoxDelete.kept(workspace, because: read.error ?? "coder list failed"))
    }
    if let refusal = FailedBoxDelete.refusal(record: box, listed: listed, hogliRunning: held?.hogli == true) {
      return .kept(FailedBoxDelete.kept(workspace, because: refusal))
    }
    var removal = FailedBoxRemoval.gone
    if read.workspace(workspace) != nil {
      do {
        try boxTools.delete(workspace)
      } catch {
        return .kept(FailedBoxDelete.kept(workspace, because: oneLine("\(error)", max: 300)))
      }
      logLine("\(id): deleted \(workspace), whose creation failed")
      removal = .deleted
    }
    queue.sync {
      guard entries[id]?.session.box?.id != nil else { return }
      logFailure("can't save the box record of \(id)") { try updateBox(id) { $0.id = nil } }
    }
    return removal
  }

  /// What `removeBox` leaves to `removeAtSite`.
  enum BoxRemoval {
    /// `removeUnfinishedBox` removed the session, and released these files.
    case removed(ReleasedFiles)
    /// The removal goes on at the session's site. `kept` is the line that says that sbd kept the box, or nil when the
    /// session has no box or sbd deleted it.
    case continues(kept: String?)
  }

  /// The box's part of `removeAtSite`. A box whose creation has not finished goes through `removeUnfinishedBox`,
  /// and a removal of the worktree refuses a ready box as `boxDeleteRefusal` says. It runs off the state queue.
  func removeBox(
    _ entry: RemovalSubject, resolving: Set<String>, for runner: RemovalRunner, worktree: Bool
  ) throws -> BoxRemoval {
    guard let box = entry.session.box else { return .continues(kept: nil) }
    if let released = try removeUnfinishedBox(entry, resolving: resolving, for: runner, worktree: worktree) {
      return .removed(released)
    }
    if worktree, let refusal = queue.sync(execute: { boxDeleteRefusal(entry.session.id) }) { throw refusal }
    guard box.deletedAt == nil else { return .continues(kept: nil) }
    let workspace = box.workspace
    return .continues(
      kept: "Kept \(workspace). Delete it with \(CoderWorkspace.deleteCommand(workspace)) once you no longer need it.")
  }

  /// `rm` and the removal job for a session whose box creation has not finished, as the plan's D14 says. It refuses
  /// while the creation job runs. Otherwise it runs `deleteFailedBox` and forgets the session, which deletes nothing
  /// on a box. A removal of the worktree refuses when the delete keeps the workspace, because it asked for the box's
  /// files to go. It returns nil for a session whose box is ready. It runs off the state queue.
  func removeUnfinishedBox(
    _ entry: RemovalSubject, resolving: Set<String>, for runner: RemovalRunner, worktree: Bool
  ) throws -> ReleasedFiles? {
    let session = entry.session
    let id = session.id
    let claimed = try queue.sync { () -> Bool in
      guard let creation = boxCreations[id] else { return false }
      if creation.running { throw APIError("\(session.mention) can't be removed while its box is being created") }
      boxCreations[id]?.running = true
      return true
    }
    guard claimed, let workspace = session.box?.workspace else { return nil }
    var forgotten = false
    defer { if !forgotten { queue.sync { boxCreations[id]?.running = false } } }
    var released = ReleasedFiles(worktree: false)
    // A workspace that sbd deleted when the creation gave up needs no second delete.
    switch session.box?.deletedAt != nil ? .gone : deleteFailedBox(id) {
    case .kept(let line):
      if worktree { throw APIError(line) }
      released.box = line
    case .deleted:
      released.box = "Deleted \(workspace), whose creation failed."
    case .gone:
      break
    }
    try queue.sync {
      guard entries[id]?.session.cwd == session.cwd, entries[id]?.session.started == false else {
        throw APIError("\(session.mention) changed while it was being removed")
      }
      try forgetSession(id, resolving: removalResolving(id, resolving, for: runner))
      try detachPlans { $0.session == id }
    }
    forgotten = true
    return released
  }
}
