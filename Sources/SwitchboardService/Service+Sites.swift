import Foundation
import SwitchboardCore

/// What sbd holds in memory for one remote site, in `Service.siteStates`. A site without an entry reads as one whose
/// fields all hold their defaults. The removal of a box's site removes its entry.
struct SiteState {
  /// A hogli site's starts of its box: hogli in flight, an ask for the link, and the retry schedule.
  var boxStart = BoxStart()
  /// The requests and jobs that use the site now. A hogli site's link stays open while any does.
  var uses: Int?
  /// sbd forgot the session of this box's site while a request or a job used the site. The last `endSiteUse`
  /// removes the site.
  var forgotten = false
  /// When the site was last in use, as `closeIdleLinks` counts use.
  var activeAt: Int64?
  /// A hogli site's idle link waits for a fresh read of its panes before it closes.
  var idleRead = false
  /// The last answered snapshot. A session reads it only on the connection that answered it.
  var snapshot: Service.Snapshot?
  /// When sbd last started or killed a pane at the site, or got no answer to a queued start there. An older snapshot
  /// can't replace the site's.
  var paneChangedAt: Int64?
  /// The last start of claude that sbd could not send, because another command held the host's shell or the link
  /// dropped.
  var unsentStart: Service.StartRetry?
  /// The site's reconcile or snapshot read runs off the state queue.
  var reading = false
  /// The connection on which a reconcile finished. A session at the site reads `.unknown` on any other connection.
  var reconciledOn: Int?
  /// The connection on which the last reconcile failed, and when. The tick waits `reconcileRetryMs` before it tries
  /// again on that connection.
  var reconcileFailure: (connection: Int, at: Int64)?
  /// Set once a reconcile of this sbd read the site's spool: the lowest id whose line may still be in the
  /// spool, or nil when no line may be. The shim spools every hook, so each id that sbd records after the
  /// read lowers it.
  var spoolFloor: HostEventID??
  /// Set while a reconcile reads the spool: the lowest id recorded since the read began, or nil when sbd recorded
  /// none. The read may not hold the lines of these ids.
  var spoolReadFloor: HostEventID??
  /// Set while a reconcile records the lines of the site's spool, one block of the state queue for each event. The
  /// site's live hooks then wait in their sessions' buffers, so that none of them goes ahead of a line with a lower
  /// id. The recorder applies them.
  var recordsSpool = false
  /// When the spool was last cut, by the reconcile or the tick.
  var spoolCutAt: Int64?
}

/// Each session's site, and the reads and writes of a site's snapshot. They run on the state queue.
extension Service {
  /// The site that the session runs at: this Mac, or the remote site of its key. A session whose key has no site
  /// in the registry gets a site that answers nothing, never this Mac.
  func site(for session: Session) -> any SessionSite {
    guard let key = session.siteKey else { return mac }
    return sites.site(key)
      ?? UnlistedSite(hostName: key.host, why: "\(home.config) lists no host of that name that sbd can connect to")
  }

  /// The site of the session with the id. It throws when sbd has no such session.
  func site(of id: String) throws -> any SessionSite {
    guard let session = entries[id]?.session else { throw APIError("no session \(id)") }
    return site(for: session)
  }

  /// Makes the launcher folder `$1`. It exits 4, and makes nothing, when `.sb`, `.sb/sessions`, or the launcher folder
  /// is a link.
  private static let launcherFolderScript = #"""
    s=${1%/*}
    for d in "${s%/*}" "$s" "$1"; do
      if [ -L "$d" ]; then
        printf '%s is a link, so sbd wrote nothing there\n' "$d" >&2
        exit 4
      fi
    done
    umask 077
    mkdir -p "$1" || exit 1

    """#

  /// Writes stdin to `claude.sh` in the launcher folder `$1`, as `writeLauncher` says.
  static let launcherScript =
    launcherFolderScript + #"""
      rm -f "$1/claude.sh.new" && cat >"$1/claude.sh.new" && mv "$1/claude.sh.new" "$1/claude.sh"
      """#

  /// Makes the folder `$2` in the launcher folder `$1`. It exits 3 when something of that name exists.
  private static let claimScript =
    launcherFolderScript + #"""
      mkdir "$1/$2" && exit 0
      [ -e "$1/$2" ] && exit 3
      exit 1
      """#

  /// Makes the session's `RemoteSite.firstPromptFolder` on its host, so that a `claude.sh` that gives claude the first
  /// prompt exits when the host runs it late. Returns false when the folder exists, because claude may then have had
  /// the prompt. It throws when the host can't make the folder or gives no answer.
  func claimFirstPrompt(_ id: String, at site: any SessionSite) throws -> Bool {
    let dir = try site.sessionFolder(id)
    return try site.confirmed("the creation of \(dir)/\(RemoteSite.firstPromptFolder)") { machine in
      let r = try machine.run(
        "/bin/sh", ["-c", Self.claimScript, "sb", dir, RemoteSite.firstPromptFolder], env: nil, input: nil,
        timeout: nil)
      if r.status == 3 { return false }
      guard r.status == 0 else { throw APIError("can't make \(dir)/\(RemoteSite.firstPromptFolder): \(r.problem)") }
      return true
    }
  }

  /// Writes the session's `claude.sh` in its launcher folder at the site. For a site that names a host, the
  /// write runs on the host, and nothing is written on this Mac. There it refuses, and writes nothing, when
  /// `.sb`, `.sb/sessions`, or the launcher folder is a link.
  func writeLauncher(_ script: String, for id: String, at site: any SessionSite) throws {
    let dir = try site.sessionFolder(id)
    guard site.hostName != nil else {
      try site.machine.createFolder(dir)
      try script.write(toFile: "\(dir)/claude.sh", atomically: true, encoding: .utf8)
      return
    }
    try site.confirmed("the write of claude.sh") { machine in
      let r = try machine.run(
        "/bin/sh", ["-c", Self.launcherScript, "sb", dir], env: nil, input: Data(script.utf8), timeout: nil)
      guard r.status == 0 else { throw APIError("can't write \(dir)/claude.sh: \(r.problem)") }
    }
  }

  /// The last word of the claude command, which names claude's process on this Mac.
  var claudeProgram: String { (config.claude as NSString).lastPathComponent }

  /// The claude command at the session's site.
  func claudeCommand(for session: Session) -> String {
    guard let host = session.host else { return config.claude }
    return claudeCommand(onHost: host)
  }

  /// The host's `claude` key, or `claude`.
  func claudeCommand(onHost host: String) -> String { config.hosts[host]?.claude ?? "claude" }

  /// The last word of the host's claude command.
  private func claudeProgram(onHost host: String) -> String {
    (claudeCommand(onHost: host) as NSString).lastPathComponent
  }

  /// `~/.claude` on the session's host, with `~` resolved there. It throws `HostUnread` while the host's site is
  /// not ready.
  func hostClaudeFolder(_ session: Session) throws -> String { "\(try site(for: session).userHome())/.claude" }

  /// The snapshot of the session's site. It is nil for a session on a host unless the host answered a read on
  /// the link's current connection and the reconcile finished on that connection.
  func snapshot(of id: String) -> Snapshot? {
    guard let key = entries[id]?.session.siteKey else { return mac.snapshot }
    // A box stays unread until its creation checked out the branch, so nothing starts claude or pastes before.
    return creationOwns(key) ? nil : currentSnapshot(onSite: key)
  }

  /// The site's snapshot when the host answered it on the link's current connection and the reconcile finished on that
  /// connection.
  private func currentSnapshot(onSite key: SiteKey) -> Snapshot? {
    guard let read = siteStates[key]?.snapshot, let connection = read.connection,
      sites.site(key)?.facts?.epoch == connection, siteStates[key]?.reconciledOn == connection
    else { return nil }
    return read
  }

  /// When the read of the session's snapshot began, or nil when the session's site has no snapshot.
  func snapshotReadAt(_ id: String) -> Int64? { snapshot(of: id)?.readAt }

  /// Whether the session runs on a host that has no answered snapshot on the link's current connection.
  func isUnread(_ id: String) -> Bool { snapshot(of: id) == nil }

  /// Whether sbd prepares the session's host and ends that work without another request. It creates the session's
  /// box, or hogli runs to start the host's box, or the link is connected, setup has not failed on the connection,
  /// and no reconcile has finished on it. The tick runs that reconcile until one finishes, as `superviseSites`
  /// decides. A failed setup waits for the next request, so it does not count. It runs on the state queue.
  func preparesHost(of id: String) -> Bool {
    guard let key = entries[id]?.session.siteKey else { return false }
    if case .box = key, let creation = boxCreations[id] { return !creation.ended }
    guard let site = sites.site(key) else { return false }
    let status = site.link.status
    guard status.state == .connected else { return siteStates[key]?.boxStart.running == true }
    return site.setupError == nil && !isReconciled(key, on: status.connection)
  }

  /// Throws why sbd can't read the session's host when the session's claude state is unknown.
  func requireRead(_ id: String) throws {
    guard isUnread(id), let session = entries[id]?.session, let host = session.host else { return }
    if let key = session.siteKey, let why = boxCreationRefusal(key) { throw HostUnread(hostName: host, why: why) }
    try site(of: id).requireReady()
    throw HostUnread(hostName: host, why: "it has not answered a read of its panes yet")
  }

  /// Where the session's claude is, for a caller that has run `requireRead` and `requireFolder`. The host can become
  /// unread during the check of the folder, and this then throws `HostUnread`. Setup runs off the state queue, so a
  /// second look at the host could find it read again.
  func claudeStateAfterFolderCheck(_ id: String) throws -> ClaudeState {
    let state = claudeState(id)
    if state == .unknown, let host = entries[id]?.session.host {
      throw HostUnread(hostName: host, why: "sbd lost its read of the host after the check of the folder of \(id)")
    }
    return state
  }

  /// The session's pane, from the snapshot of the session's site.
  func paneRow(_ id: String, _ pane: Pane) -> PaneRow? { snapshot(of: id)?.panes[paneName(id, pane)] }

  /// The claude process in the session's Claude pane.
  func claudePid(_ id: String) -> Int? { snapshot(of: id)?.claudePids[id] }

  /// The processes at the session's site and when their read began, or nil when the site has no snapshot.
  func processRead(of id: String) -> (began: Int64, processes: ProcessTable)? {
    snapshot(of: id).map { ($0.readAt, $0.processes) }
  }

  /// The background jobs of a session on a host that the host's last read proves, or nil when it proves none. The read
  /// must have begun after `jobsUnreadSince`. A matched claude gives its count while claude may run and no turn runs.
  /// A dead or missing pane gives 0. So does a live pane whose process has no child, because a child can be a claude
  /// that sbd does not match.
  private func provenHostJobs(_ id: String) -> Int? {
    guard entries[id]?.session.host != nil, let read = snapshot(of: id),
      read.readAt > entries[id]?.jobsUnreadSince ?? 0
    else { return nil }
    guard let pane = read.panes[paneName(id, .claude)], !pane.dead else { return 0 }
    if let pid = read.claudePids[id] {
      let counts = mayRunClaude(id) && entries[id]?.facts.turnRunning == false
      return counts ? backgroundJobs(pid, in: read.processes) : nil
    }
    // A launch marks the pane alive with pid 0, which no read lists.
    let alone = read.processes.row(pane.pid) != nil && read.processes.children(of: pane.pid).isEmpty
    return alone ? 0 : nil
  }

  /// Records the jobs that the last read of the session's host proves, and ends the wait for a read. It does nothing
  /// for a session on this Mac.
  func countHostJobs(_ id: String) {
    guard let jobs = provenHostJobs(id) else { return }
    recordJobs(id, jobs)
    entries[id]?.jobsUnreadSince = nil
  }

  /// The processes at the session's site. The table is empty when the site has no snapshot.
  func processes(of id: String) -> ProcessTable { snapshot(of: id)?.processes ?? ProcessTable() }

  /// Sends SIGTERM to the session's claude through the session's site, which calls `beforeSignal` just before it
  /// sends the signal.
  func stopClaude(_ id: String, _ pid: Int, beforeSignal: () -> Void = {}) throws {
    guard let session = entries[id]?.session else { throw APIError("no session \(id)") }
    try site(for: session).stopClaude(
      pid, below: paneRow(id, .claude)?.pid ?? 0, program: program(for: session), beforeSignal: beforeSignal)
  }

  /// The site key of the session that owns the pane, or nil for a pane on this Mac.
  private func siteKey(ofPane name: String) -> SiteKey? {
    guard let dash = name.lastIndex(of: "-") else { return nil }
    return entries[String(name[..<dash])]?.session.siteKey
  }

  /// Marks a pane that sbd just started as alive until the next snapshot, so
  /// a second request can't start it again. A snapshot that began before
  /// this can no longer replace it.
  func markStarting(_ name: String) { markPane(name, dead: false) }

  /// Keeps each read of the session's host that began before now from showing the claude that just reported its start
  /// as stopped. Something other than sbd can have started that claude, so no `markStarting` preceded it. It does
  /// nothing for a session on this Mac.
  func noteStartOnHost(_ id: String) {
    guard let key = entries[id]?.session.siteKey else { return }
    entries[id]?.startReportedAt = nowMs()
    siteStates[key]?.snapshot?.showStarted(id)
  }

  /// Marks a pane that `createIdle` just made as dead until the next snapshot, so that a start uses the pane. A
  /// snapshot that began before this can no longer replace it.
  func markIdle(_ name: String) { markPane(name, dead: true) }

  private func markPane(_ name: String, dead: Bool) {
    if let key = siteKey(ofPane: name) {
      let clients = siteStates[key]?.snapshot?.panes[name]?.clients ?? 0
      siteStates[key]?.snapshot?.panes[name] = PaneRow(pid: 0, dead: dead, clients: clients)
      siteStates[key, default: SiteState()].paneChangedAt = nowMs()
      return
    }
    mac.snapshot.panes[name] = PaneRow(pid: 0, dead: dead, clients: mac.snapshot.panes[name]?.clients ?? 0)
    mac.snapshot.taken = nowMs()
  }

  /// Drops a pane that sbd just killed. A snapshot that began before this can no longer show the pane again.
  func markKilled(_ name: String) {
    if let key = siteKey(ofPane: name) {
      siteStates[key]?.snapshot?.panes[name] = nil
      siteStates[key, default: SiteState()].paneChangedAt = nowMs()
      return
    }
    mac.snapshot.panes[name] = nil
    mac.snapshot.taken = nowMs()
  }

  /// Forgets the session's claude process until the next snapshot finds the one that a launch starts.
  func forgetClaudePid(_ id: String) {
    if let key = entries[id]?.session.siteKey {
      siteStates[key]?.snapshot?.claudePids[id] = nil
    } else {
      mac.snapshot.claudePids[id] = nil
    }
  }

  /// Takes a newer snapshot, keeping what `markStarting` set since it was read. While the `hold-snapshot` gate of a
  /// test instance is closed, it takes none.
  func install(_ s: Snapshot?) {
    guard !gateIsClosed("hold-snapshot") else { return }
    guard let s, s.taken >= mac.snapshot.taken else { return }
    mac.snapshot = s
    noteSeenRunning(s, onSite: nil)
  }

  /// Takes the site's answered snapshot unless sbd started or killed a pane there after the read began, or
  /// holds a snapshot that it read later. When the read began before a session's last SessionStart arrived, the taken
  /// snapshot shows that session's dead or missing Claude pane as alive. A nil snapshot means that a read got no
  /// answer: the site's sessions then read `.unknown`. `deliverPending` gives up while they do and leaves no timer, so
  /// the snapshot that ends that starts it again.
  func install(_ s: Snapshot?, onSite key: SiteKey) {
    guard var s else {
      siteStates[key]?.snapshot = nil
      return
    }
    guard s.taken >= siteStates[key]?.paneChangedAt ?? 0, s.taken >= siteStates[key]?.snapshot?.taken ?? 0 else {
      // A read that sbd doesn't keep still shows which claudes ran when it began.
      for id in sessionsShownRunning(s, onSite: key) { noteSeenAfterUnreadSend(id, readAt: s.taken) }
      return
    }
    for id in entries.keys
    where entries[id]?.session.siteKey == key && s.taken < entries[id]?.startReportedAt ?? 0 {
      s.showStarted(id)
    }
    let wasUnread = currentSnapshot(onSite: key) == nil
    siteStates[key, default: SiteState()].snapshot = s
    noteSeenRunning(s, onSite: key)
    if wasUnread, currentSnapshot(onSite: key) != nil { deliverPending(onSite: key) }
  }

  /// Drops what sbd knows about the site's panes after a start there got no answer, because claude may run. No start
  /// runs until a read that begins after this.
  func forgetPanes(onSite key: SiteKey) {
    install(nil, onSite: key)
    siteStates[key, default: SiteState()].paneChangedAt = nowMs()
  }

  /// Notes the read's time for each session of the site whose claude it shows, and saves that its conversation started.
  /// `Snapshot.taken` can't say that later, because `markStarting` and `markKilled` move it without a read. It also
  /// records that claude still ran after a message that sbd stored while the host was unread.
  func noteSeenRunning(_ s: Snapshot, onSite key: SiteKey?) {
    for id in sessionsShownRunning(s, onSite: key) {
      entries[id]?.seenRunning = s.taken
      // The answer to the start and claude's SessionStart can both be lost.
      let lost = entries[id]?.unansweredStart.flatMap { $0.unsent ? nil : $0.at }
      noteStarted(id, at: lost ?? s.taken)
      noteSeenAfterUnreadSend(id, readAt: s.taken)
    }
  }

  /// The sessions of the site whose claude the read shows running.
  private func sessionsShownRunning(_ s: Snapshot, onSite key: SiteKey?) -> [String] {
    s.claudePids.keys.filter { entries[$0]?.session.siteKey == key && s.panes[paneName($0, .claude)]?.dead == false }
  }

  /// Records `launch_seen` for a read that began at `readAt` and shows the session's claude running, when the read
  /// began after each message that this run of sbd stored while it couldn't read the host. A read of this run began
  /// after every message that an earlier run stored.
  private func noteSeenAfterUnreadSend(_ id: String, readAt: Int64) {
    guard entries[id]?.facts.launchEnd == .sentUnread, readAt > entries[id]?.unreadSendAt ?? 0 else { return }
    // `record` would fold an event that the store refused, and a replay of the log would then decide differently.
    // The mark stays without the event, so the next read records it.
    do { try recordStored(id, SessionFacts.launchSeenEvent) } catch {
      logLine("can't store \(SessionFacts.launchSeenEvent) for \(id): \(error)")
    }
  }

  // MARK: Hosts

  /// Connects the session's host, waits up to `Config.hostWaitSeconds` for its site to be ready, and then runs
  /// the reconcile unless it finished on this connection. It throws the reason when the host is still not ready
  /// or the reconcile did not finish, and does nothing for a session on this Mac. A hogli site whose box is not
  /// running throws the box's reason at once and does not start the box. Once `limit` passed, it starts no
  /// reconcile. It runs off the state queue.
  func awaitSite(_ site: any SessionSite, within limit: HostReadLimit? = nil) throws {
    if let remote = site as? RemoteSite {
      if let why = queue.sync(execute: { boxCreationRefusal(remote.key) }) {
        throw HostUnread(hostName: remote.config.name, why: why)
      }
      try awaitRemoteSite(remote, within: limit)
    } else {
      try site.requireReady()
    }
  }

  /// `awaitSite` for a remote site, which the creation of a per-session box also calls. Once `limit` passed, it leaves
  /// the reconcile to the tick, which waits `reconcileRetryMs` after a failure. It runs off the state queue.
  func awaitRemoteSite(_ remote: RemoteSite, within limit: HostReadLimit? = nil) throws {
    if let hold = try boxHold(remote, starts: false) {
      let session: String? = if case .box(_, let id) = remote.key { id } else { nil }
      throw HostUnread(
        hostName: remote.config.name, why: hold.refusal(host: remote.config.name, now: nowMs(), session: session))
    }
    try remote.awaitReady(seconds: config.hostWaitSeconds)
    // A site reconciled on this connection skips the site's queue, so a request never waits behind a spool cut.
    if let reconciles = sites.queue(remote.key),
      !queue.sync(execute: { isReconciled(remote.key, on: remote.facts?.epoch) })
    {
      try reconciles.sync {
        try limit?.requireTime()
        try reconcile(remote.key)
      }
    }
  }

  /// Whether a reconcile finished on the site's connection `connection`. It runs on the state queue.
  func isReconciled(_ key: SiteKey, on connection: Int?) -> Bool {
    connection != nil && siteStates[key]?.reconciledOn == connection
  }

  /// A fresh snapshot of the site, read off the state queue.
  func readSnapshot(onSite key: SiteKey) throws -> Snapshot {
    try remoteSite(key).readSnapshot(programs: [claudeProgram(onHost: key.host)])
  }

  /// Whether the session may have a running claude on record: claude reported a SessionStart with no end after
  /// it, or sbd launched claude and has seen neither its SessionStart nor its exit. The SessionEnd of `/clear` or
  /// `/resume` is no end.
  func mayRunClaude(_ e: Entry) -> Bool {
    let launched = e.facts.lastLaunch.map { $0 > (e.facts.lastStart ?? 0) && $0 > (e.facts.lastExit ?? 0) } ?? false
    return e.facts.claudeRuns || launched
  }

  /// `mayRunClaude` of the session `id`, or false when sbd has no such session.
  func mayRunClaude(_ id: String) -> Bool { entries[id].map(mayRunClaude) ?? false }

  /// Connects each host that a session needs and whose link is disconnected. It records `link_down` for the
  /// sessions of each host that sbd has not read on the link's current connection. For a connected host, it
  /// starts the reconcile when the connection has none, and otherwise reads the panes and processes when the
  /// host has a started session or one that `startNeedsRead` names. Both run off the state queue, one at a time per
  /// host. `tick` and `load` call it.
  func superviseSites(now: Int64) {
    var atSites: [SiteKey: [Entry]] = [:]
    for e in entries.values {
      if let key = e.session.siteKey { atSites[key, default: []].append(e) }
    }
    let known = sites.all
    for (key, sessions) in atSites where known[key] == nil {
      recordLinkDown(sessions, host: key.host, link: nil, error: "\(home.config) lists no host of that name")
    }
    for (key, site) in known {
      let sessions = atSites[key] ?? []
      let status = site.link.status
      if status.state == .disconnected, !creationEnded(key),
        sessions.contains(where: { mayRunClaude($0) || !$0.pending.isEmpty })
      {
        site.openLink()
      }
      // One read of the status decides both, so the reason below is the one of the state that was judged.
      let read = status.state == .connected && isReconciled(key, on: status.connection)
      // A `link_down` in the middle of the spool would move the times of the lines behind it to now, and would keep the
      // state that the lines before it gave.
      if !read, siteStates[key]?.recordsSpool != true {
        let waits =
          status.state == .connected ? "sbd has not read it since it connected" : "its link is \(status.state.rawValue)"
        recordLinkDown(
          sessions, host: key.host, link: status.state,
          error: status.lastFailure ?? site.setupError ?? waits)
      }
      guard status.state == .connected, siteStates[key]?.reading != true, let reconciles = sites.queue(key) else {
        continue
      }
      if !read {
        // A failed setup waits for the next request or the next connection.
        guard site.setupError == nil, !reconcileFailedLately(key, now: now) else { continue }
        siteStates[key, default: SiteState()].reading = true
        work.async(on: reconciles) { [self] in
          try? reconcile(key)
          work.async(on: queue) { [self] in siteStates[key]?.reading = false }
        }
        continue
      }
      if let cutAt = siteStates[key]?.spoolCutAt, now - cutAt >= Service.spoolCutIntervalMs, let facts = site.facts,
        facts.epoch == status.connection
      {
        siteStates[key, default: SiteState()].spoolCutAt = now
        siteStates[key, default: SiteState()].reading = true
        work.async(on: reconciles) { [self] in
          do { try reconcileSpool(key, site, facts, recording: false) } catch {
            logLine("host \(key.folder): \(error)")
          }
          work.async(on: queue) { [self] in siteStates[key]?.reading = false }
        }
        continue
      }
      // The commands of a box's creation run on the same shell, and no session can start there until it ends.
      guard !creationOwns(key), sessions.contains(where: { $0.session.started || startNeedsRead($0) }) else {
        continue
      }
      siteStates[key, default: SiteState()].reading = true
      work.async(on: .global()) { [self] in
        var snapshot: Snapshot?
        do {
          snapshot = try readSnapshot(onSite: key)
        } catch {
          if !(error is HostUnread) { logLine("host \(key.folder): \(error)") }
        }
        work.async(on: queue) { [self, snapshot] in
          siteStates[key]?.reading = false
          install(snapshot, onSite: key)
        }
      }
    }
  }
}
