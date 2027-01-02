import Foundation
import SwitchboardCore

/// Where the creation of one per-session box stands. It lives in memory. `load` rebuilds it for each box session
/// whose claude never started, and the box record keeps the time of the next attempt.
struct BoxCreation {
  /// The creation job runs, or a removal reads `coder list` for the box.
  var running = false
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
    if args.base?.isEmpty == false {
      throw APIError("a session on \(name) starts a new branch at its box's HEAD, so it takes no --base")
    }
    let repositories = Self.repositories(typedAs: args.path, in: host.repos)
    guard !repositories.isEmpty else {
      let folders = Set(host.repos.values).sorted().joined(separator: ", ")
      throw APIError(
        "a session on \(name) runs in a folder that its repos in \(home.config) name as typed, and \(args.path) is none of: \(folders)"
      )
    }
    if args.account?.isEmpty == false { throw Self.noAccount(on: name) }
    try queue.sync { try refuseGroup(of: probeSession(parent: args.parent, group: args.group), onHost: name) }
    try refuseReservedName(args.name ?? branch)
    try requireBranchName(branch)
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
    let twin = BoxLabel.twin(label: label, owner: owner, region: region)
    if read.workspace(twin) != nil {
      throw APIError(
        "\(twin) already has the label \(label), so hogli would use it instead of creating \(workspace). Use another branch name"
      )
    }
    return BoxRecord(workspace: workspace, repositories: repositories)
  }

  /// Refuses a workspace that the record of another session holds. It runs on the state queue.
  func refuseTakenBox(_ workspace: String) throws {
    if let other = entries.values.first(where: { $0.session.box?.workspace == workspace }) {
      throw APIError("\(workspace) is the box of \(mention(other.session.id)). Name another branch")
    }
  }

  /// The refusal of `rm --worktree`, `rm --done --worktree`, and `cleanup` for a session on a per-session box, or nil
  /// for any other session. sbd can't show that a box holds no work that a delete would lose (#637), and `coder
  /// delete` takes a name that another workspace can take after sbd's check, so it never deletes a box, even one
  /// whose creation failed. It runs on the state queue.
  func boxDeleteRefusal(_ id: String) -> APIError? {
    guard let session = entries[id]?.session, let box = session.box else { return nil }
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

  /// Changes the session's box record and saves the session. The record holds what the box did and when sbd tries
  /// again, so memory keeps the change when the save fails. It runs on the state queue.
  func updateBox(_ id: String, _ change: (inout BoxRecord) -> Void) throws {
    guard var box = entries[id]?.session.box?.value else { return }
    change(&box)
    try update(id, keepUnsaved: true) { $0.box = Box(box) }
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

  /// Adds the site of the session's box to the registry, with the host's config, the box's workspace, and the id that
  /// sbd recorded for it, and returns it. It returns nil for a session without a box, or whose host config.json no
  /// longer lists with the perSession layout. With `listening`, it starts the site's listener, which
  /// `HostServer.start` starts for the sites that `load` adds. It runs on the state queue.
  @discardableResult
  func registerBoxSite(_ session: Session, listening: Bool) -> RemoteSite? {
    guard let key = session.siteKey, case .box = key, let box = session.box,
      var host = config.hosts[key.host], host.layout == .perSession
    else { return nil }
    host.workspace = box.workspace
    let site = sites.add(key: key, config: host, destination: "coder.\(box.workspace)")
    site.boxId = box.id
    if listening { HostServer.serve(service: self, key: key, site: site) }
    return site
  }

  /// Ends the creation of a forgotten session's box and removes the box's site, with all that sbd keeps for the
  /// site and the site's rows in the host-event tables. A request or a job that still uses the site keeps it until
  /// `endSiteUse`, so a removal can still remove the session's files on the box through it. The box stays. It runs
  /// on the state queue.
  func forgetBox(_ session: Session) {
    boxCreations[session.id] = nil
    guard session.box != nil, let key = session.siteKey else { return }
    if (siteStates[key]?.uses ?? 0) > 0 {
      siteStates[key]?.forgotten = true
    } else {
      unregisterBoxSite(key)
    }
    logFailure("can't forget the host events of \(key.folder)") { try store.forgetHostSite(key.folder) }
  }

  /// Removes the site of a box from the registry, with all that sbd keeps for the site. It keeps the site's rows in
  /// the host-event tables. It runs on the state queue.
  func unregisterBoxSite(_ key: SiteKey) {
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

  /// Registers the site of each session's box, and resumes each creation that had not finished. A retry keeps the
  /// time that the record holds, and a creation that stopped stays stopped. A ready box gets back the start schedule
  /// that its record holds, and a start that gave up stays given up. Each session on a hogli site whose box was
  /// starting or waited to retry gets back the start that it queued. `load` calls it.
  func resumeBoxSessions() {
    let now = nowMs()
    var firstStarts: [Session] = []
    for e in entries.values {
      if e.session.box != nil { registerBoxSite(e.session, listening: false) }
      requeueHeldStart(e)
      guard let box = e.session.box?.value else { continue }
      let fact = e.facts.box?.value
      if e.session.started, let key = e.session.siteKey {
        var start = BoxStart()
        start.failures = box.failures
        start.firstFailureAt = box.firstFailureAt
        start.retryAt = box.retryAt
        start.error = fact?.error
        start.gaveUp = fact?.state == .failed
        // `sb open` asks as the user for a per-session box.
        if entries[e.session.id]?.queuedSince != nil { start.asked = .user }
        siteStates[key, default: SiteState()].boxStart = start
      }
      guard !e.session.started else { continue }
      let ended = fact?.state == .failed
      boxCreations[e.session.id] = BoxCreation(ended: ended)
      // The queued start lives in memory, so it is queued again below. A pause or a reclaim dropped it before the
      // restart.
      if !ended, e.session.startHold == nil, e.session.pendingPause == nil { firstStarts.append(e.session) }
    }
    // The starts keep their order. Each gets a time that no earlier start of its session had, because that time names
    // the start that text held in the app waits for.
    firstStarts.sort { ($0.created, $0.id) < ($1.created, $1.id) }
    for (i, session) in firstStarts.enumerated() {
      entries[session.id]?.queuedSince = now - Int64(firstStarts.count - i)
      entries[session.id]?.queuedTrigger = .create
    }
  }

  /// Queues the start of a started session again when its hogli box was starting or waited to retry while no message
  /// was pending and no claude was on record. Only a queued start, such as an open's, starts the box for such a
  /// session, and the queue lives in memory. It runs on the state queue.
  private func requeueHeldStart(_ e: Entry) {
    guard e.session.started, e.queuedSince == nil, e.pending.isEmpty, !mayRunClaude(e),
      let state = e.facts.box?.value.state, state == .starting || state == .retrying,
      e.session.siteKey.flatMap(sites.site)?.config.kind == .hogli
    else { return }
    entries[e.session.id]?.queuedSince = nowMs()
    entries[e.session.id]?.queuedTrigger = .open
  }

  /// Starts the creation of the session's box again after it stopped, with a new hour of retries. `sb open` calls
  /// it, so the user can try again after fixing what stopped it. It runs on the state queue.
  func restartBoxCreation(_ id: String) {
    guard boxCreations[id]?.ended == true, boxCreations[id]?.running == false else { return }
    boxCreations[id] = BoxCreation()
    logFailure("can't save the box record of \(id)") {
      try updateBox(id) {
        $0.failures = 0
        $0.firstFailureAt = nil
        $0.retryAt = nil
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
      if let stopped = box.ran ? startRanBox(id, site) : createBox(id, box.value) { return stopped }
      do {
        try prepareBox(id, site)
        return .ready
      } catch {
        return .unprepared(oneLine("\(error)", max: 300))
      }
    }
  }

  /// Creates the session's box with hogli. Each attempt first reads `coder list` and keeps a workspace that the read
  /// lists, because sbd never takes over or deletes a box. The record takes the workspace's id only when hogli's
  /// output shows that this run created the workspace and the read before the run listed no workspace with that id,
  /// so a workspace that existed before and took the name is never taken for the box. A failed run that left the
  /// workspace keeps it, and one that left none tries again. It returns nil once `coder list` shows the box running
  /// with an agent, and the attempt's end otherwise. It runs off the state queue.
  private func createBox(_ id: String, _ box: BoxRecord) -> BoxCreationOutcome? {
    let workspace = box.workspace
    func kept(_ reason: String) -> BoxCreationOutcome { .kept(KeptBox.line(workspace, session: id, because: reason)) }
    let before = readCoderList()
    guard let earlier = before.workspaces else { return .failed(before.error ?? "coder list failed") }
    if earlier.contains(where: { $0.name == workspace }) {
      return kept("sbd can't show that it created \(workspace) for this session.")
    }
    let argv: [String]
    do {
      argv = try HogliStart.argv(workspace: workspace, owner: try coderUserName(), create: true)
    } catch {
      return .failed(oneLine("\(error)", max: 200))
    }
    let run = Result { try boxTools.start(argv) }
    // Only coder list shows that the box runs, never hogli's exit status alone.
    let after = readCoderList()
    let failure: String
    switch run {
    case .failure(let error): failure = oneLine("\(error)", max: 200)
    case .success(let r): failure = Self.hogliFailure(r, workspace, after: after)
    }
    guard let listed = after.workspace(workspace) else { return .failed(failure) }
    let created = (try? run.get()).map { HogliStart.created(workspace, output: $0.stdout) } ?? false
    guard created, !earlier.contains(where: { $0.id == listed.id }) else {
      return kept("sbd can't show that hogli created the \(workspace) that coder list shows.")
    }
    let ran = listed.status == "running" && !listed.agents.isEmpty
    queue.sync {
      guard entries[id] != nil else { return }
      logFailure("can't save the box record of \(id)") {
        try updateBox(id) {
          $0.id = listed.id
          $0.ran = ran
        }
      }
      if let key = entries[id]?.session.siteKey { sites.site(key)?.boxId = listed.id }
    }
    return ran ? nil : kept("Its creation failed: \(failure)")
  }

  /// Opens the box's link and sets the box up, checks that origin is on github.com for each repository that the
  /// session was started for, and checks out the session's branch there: the local branch when it exists,
  /// else the branch that origin holds, else a new branch at the box's HEAD. A branch that origin holds tracks it. It
  /// asks origin for the branch itself, and adds the branch to origin's fetch refspec when the clone's refspec leaves
  /// it out, because git tracks only a branch that a refspec maps. It then saves the folder's path, ends the creation
  /// and its schedule, makes the shell pane, and runs the queued starts. Each step can run again after a failure, and
  /// a branch that an earlier attempt switched to still gets its upstream. It runs off the state queue.
  private func prepareBox(_ id: String, _ site: RemoteSite) throws {
    try awaitRemoteSite(site)
    guard let session = queue.sync(execute: { entries[id]?.session }), let branch = session.branch else {
      throw APIError("sbd has no session \(id) with a branch")
    }
    let cwd = try site.expand(session.cwd)
    try requireOrigin(of: session, at: cwd, on: site)
    let gitPath = try site.git()
    try site.confirmed("the checkout of \(branch)") { machine in
      func git(_ args: [String]) throws -> CommandResult {
        try machine.run(gitPath, ["-C", cwd] + args, env: nil, input: nil, timeout: TimedMachine.worktreeChangeSeconds)
      }
      func run(_ args: [String]) throws {
        let r = try git(args)
        guard r.status == 0 else { throw APIError("git \(args.joined(separator: " ")) in \(cwd): \(r.problem)") }
      }
      try run(["fetch", "origin"])
      // ls-remote exits 2 when origin has no such branch.
      let remote = try git(["ls-remote", "--exit-code", "--heads", "origin", "refs/heads/\(branch)"])
      guard remote.status == 0 || remote.status == 2 else {
        throw APIError("git ls-remote origin \(branch) in \(cwd): \(remote.problem)")
      }
      let onOrigin = remote.status == 0
      let tracking = "refs/remotes/origin/\(branch)"
      if onOrigin, try git(["rev-parse", "--verify", "--quiet", tracking]).status != 0 {
        try run(["remote", "set-branches", "--add", "origin", branch])
        try run(["fetch", "origin"])
      }
      let current = try git(["branch", "--show-current"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      if current != branch {
        if try git(["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"]).status == 0 {
          try run(["switch", branch])
        } else if onOrigin {
          try run(["switch", "--no-track", "-c", branch, tracking])
        } else {
          try run(["switch", "-c", branch])
        }
      }
      // git writes the upstream after the switch, so an attempt can end between the two.
      if onOrigin,
        try git(["rev-parse", "--verify", "--quiet", "--symbolic-full-name", "\(branch)@{upstream}"]).status != 0
      {
        try run(["branch", "--set-upstream-to=\(tracking)", branch])
      }
    }
    try queue.sync {
      guard entries[id] != nil else { return }
      try update(id) {
        $0.cwd = cwd
        // The schedule of the box's later starts begins without the creation's failures.
        if var box = $0.box?.value {
          box.failures = 0
          box.firstFailureAt = nil
          box.retryAt = nil
          $0.box = Box(box)
        }
      }
      boxCreations[id] = nil
      // An attempt records `box starting`, and only `link_up` clears it. A reconcile that ran before this attempt
      // recorded none.
      if entries[id]?.facts.box != nil, siteStates[site.key]?.reconciledOn == site.link.status.connection {
        record(id, "link_up", ["host": .string(site.key.host)])
      }
      if entries[id]?.session.shellClosed != true {
        logFailure("can't open the shell pane of \(id)") {
          try site.terminals().create(paneName(id, .shell), cwd: cwd, env: newPaneEnv(id))
        }
      }
      runQueuedStarts(now: nowMs())
    }
  }

  /// The repositories to which `repos` gives `folder`, as typed.
  private static func repositories(typedAs folder: String, in repos: [String: String]) -> [String] {
    repos.filter { $0.value == folder }.keys.sorted()
  }

  /// Checks that origin of the session's checkout at `cwd` is on github.com for each repository in the session's box
  /// record, because the checkout fetches the branch from origin. For a record without repositories, the host's `repos`
  /// name them, and it refuses a folder that the `repos` no longer name. It runs off the state queue.
  private func requireOrigin(of session: Session, at cwd: String, on site: RemoteSite) throws {
    let host = site.key.host
    let folder = session.cwd
    let repositories =
      session.box?.repositories ?? Self.repositories(typedAs: folder, in: config.hosts[host]?.repos ?? [:])
    guard !repositories.isEmpty else {
      throw APIError(
        "the repos of \(host) in \(home.config) no longer name \(folder), so sbd can't tell which repository the "
          + "checkout must hold")
    }
    let origin = (try? gitOutput(cwd, ["config", "--get", "remote.origin.url"], at: site))
      .flatMap(Followup.repository(remote:))?.lowercased()
    for repository in repositories where origin != repository.lowercased() {
      throw APIError("\(cwd) on \(site.config.workspace ?? host) has no origin on github.com for \(repository)")
    }
  }

  /// Starts the box of a creation that saw it run when Coder lists it as stopped since, so the link, setup, and
  /// checkout can run again. It returns nil when the box runs or reads in a state that hogli doesn't start, and the
  /// attempt's end otherwise. A refusal ends the creation. Its line gives no delete command for the workspace, because
  /// sbd can't show that the workspace with the box's name is the session's. It runs off the state queue.
  private func startRanBox(_ id: String, _ site: RemoteSite) -> BoxCreationOutcome? {
    guard let workspace = site.config.workspace else { return nil }
    switch runBoxStart(site, workspace) {
    case .running, .skipped: return nil
    case .failed(let error): return .failed(error)
    case .refused(let error): return .kept("Run `sb rm \(id)` to remove the session. \(error).")
    }
  }

  /// Ends an attempt on the state queue. A failed creation counts in the record and retries on the schedule of
  /// `BoxStartSchedule`. When the schedule gives up, the session needs the user. A kept workspace stops the creation.
  /// A box that ran and failed a later step tries that step again.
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

  /// Reads `coder list` off the state queue, then stops the creation and records the failure. A workspace that the
  /// last attempt left stays, and the line says how to remove it. It runs on the state queue.
  private func giveUpBoxCreation(_ id: String, _ workspace: String, error: String) {
    DispatchQueue.global().async { [self] in
      let read = readCoderList()
      queue.async { [self] in
        guard var ending = boxCreations[id] else { return }
        ending.running = false
        endBoxCreation(id, &ending)
        boxCreations[id] = ending
        var line = error
        if read.workspaces == nil {
          let why = read.error ?? "coder list failed"
          line = KeptBox.line(workspace, session: id, because: "sbd can't tell whether \(workspace) exists: \(why).")
        } else if read.workspace(workspace) != nil {
          line = KeptBox.line(workspace, session: id, because: "Its creation failed: \(error)")
        }
        record(id, "box", BoxFact(workspace: workspace, state: .failed, error: line).data)
      }
    }
  }

  /// Stops the creation and closes the box's link, so a box that ran can stop. It runs on the state queue.
  private func endBoxCreation(_ id: String, _ creation: inout BoxCreation) {
    creation.ended = true
    if let key = entries[id]?.session.siteKey { sites.site(key)?.link.disconnect() }
  }

  // MARK: Removal

  /// What `removeBox` leaves to `removeAtSite`.
  enum BoxRemoval {
    /// sbd removed the session without its box's site, and released these files.
    case removed(ReleasedFiles)
    /// The removal goes on at the session's site. `kept` is the line that says that sbd kept the box, or nil when the
    /// session has no box.
    case continues(kept: String?)
  }

  /// The box's part of `removeAtSite`. A removal of the worktree refuses every box session as `boxDeleteRefusal`
  /// says. A box whose creation has not finished goes through `removeUnfinishedBox`, and a ready box that Coder no
  /// longer has through `removeGoneBox`. It runs off the state queue.
  func removeBox(
    _ entry: RemovalSubject, resolving: Set<String>, for runner: RemovalRunner, worktree: Bool
  ) throws -> BoxRemoval {
    guard let box = entry.session.box else { return .continues(kept: nil) }
    if worktree, let refusal = queue.sync(execute: { boxDeleteRefusal(entry.session.id) }) { throw refusal }
    if let released = try removeUnfinishedBox(entry, resolving: resolving, for: runner) { return .removed(released) }
    if let released = try removeGoneBox(entry, resolving: resolving, for: runner) { return .removed(released) }
    return .continues(kept: KeptBox.removed(box.workspace))
  }

  /// `rm` and the removal job for a session whose box creation has not finished, as the plan's D14 says. It refuses
  /// while the creation job runs. Otherwise it forgets the session, which deletes nothing on a box, and says that it
  /// kept the workspace unless a fresh `coder list` lists none. The job stores that line as a removal notice. It
  /// returns nil for a session whose box is ready. It runs off the state queue.
  func removeUnfinishedBox(
    _ entry: RemovalSubject, resolving: Set<String>, for runner: RemovalRunner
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
    let read = readCoderList()
    if read.workspaces == nil {
      let why = read.error ?? "coder list failed"
      released.box = "sbd can't tell whether \(workspace) exists: \(why). \(KeptBox.removed(workspace))"
    } else if let listed = read.workspace(workspace) {
      // A workspace with another id is not one that sbd can show it created, so the line gives no delete command.
      let other = session.box?.id.map { $0 != listed.id } ?? false
      released.box =
        other
        ? "coder list shows \(workspace) with an id other than the one sbd recorded, so sbd removed the session and "
          + "left that workspace alone." : KeptBox.removed(workspace)
    }
    try queue.sync {
      guard entries[id]?.session.cwd == session.cwd, entries[id]?.session.started == false else {
        throw APIError("\(session.mention) changed while it was being removed")
      }
      try forgetSession(id, resolving: removalResolving(id, resolving, for: runner))
      storeRemovalNotice(session, runner == .job ? released.box : nil)
      try detachPlans { $0.session == id }
    }
    forgotten = true
    return released
  }

  /// `rm` of a session whose ready box Coder no longer has. A fresh `coder list` that lists no workspace with the id
  /// that sbd recorded shows that no claude, pane, or file of the session is left on a box, so sbd forgets the session
  /// without reaching the box. `coder list` lists only the workspaces of Coder's login, so the login must be the user
  /// whose name the box's workspace holds. It returns nil, and the removal goes on at the box's site, while the box's
  /// link is connected, when the login is another user or can't be read, when the list fails, and when it lists the
  /// id under any name. The job stores the line as a removal notice. It runs off the state queue.
  func removeGoneBox(
    _ entry: RemovalSubject, resolving: Set<String>, for runner: RemovalRunner
  ) throws -> ReleasedFiles? {
    let session = entry.session
    guard let box = session.box, let recorded = box.id, let key = session.siteKey,
      sites.site(key)?.link.status.state != .connected, loginNamesBox(session),
      let listed = readCoderList().workspaces, !listed.contains(where: { $0.id == recorded })
    else { return nil }
    var released = ReleasedFiles(worktree: false)
    released.box = "coder list no longer lists \(box.workspace), so sbd removed the session without reaching its box."
    try queue.sync {
      guard entries[session.id]?.session.cwd == session.cwd, !starting.contains(session.id),
        !merging.contains(session.id)
      else {
        throw APIError("\(session.mention) changed while it was being removed")
      }
      try forgetSession(session.id, resolving: removalResolving(session.id, resolving, for: runner))
      storeRemovalNotice(session, runner == .job ? released.box : nil)
      try detachPlans { $0.session == session.id }
    }
    return released
  }

  /// Whether the user of Coder's login, read now, is the owner whose name the session's box workspace holds, for the
  /// host's region. It runs off the state queue.
  private func loginNamesBox(_ session: Session) -> Bool {
    guard let box = session.box, let branch = session.branch, let host = session.host, let me = try? boxTools.me()
    else { return false }
    let region = config.hosts[host]?.region ?? "us-east-1"
    guard let label = try? BoxLabel.derive(branch: branch, owner: me, region: region) else { return false }
    return BoxLabel.workspace(label: label, owner: me, region: region) == box.workspace
  }
}
