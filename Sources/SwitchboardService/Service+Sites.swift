import Foundation
import SwitchboardCore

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
      let write = #"""
        s=${1%/*}
        for d in "${s%/*}" "$s" "$1"; do
          if [ -L "$d" ]; then
            printf '%s is a link, so sbd wrote no claude.sh\n' "$d" >&2
            exit 4
          fi
        done
        umask 077
        mkdir -p "$1" && rm -f "$1/claude.sh.new" && cat >"$1/claude.sh.new" && mv "$1/claude.sh.new" "$1/claude.sh"
        """#
      let r = try machine.run("/bin/sh", ["-c", write, "sb", dir], env: nil, input: Data(script.utf8), timeout: nil)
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
  private func snapshot(of id: String) -> Snapshot? {
    guard let key = entries[id]?.session.siteKey else { return mac.snapshot }
    // A box stays unread until its creation checked out the branch, so nothing starts claude or pastes before.
    guard boxCreations[id] == nil, let read = remoteSnapshots[key], let connection = read.connection,
      sites.site(key)?.facts?.epoch == connection, reconciledOn[key] == connection
    else { return nil }
    return read
  }

  /// Whether the session runs on a host that has no answered snapshot on the link's current connection.
  func isUnread(_ id: String) -> Bool { snapshot(of: id) == nil }

  /// Throws why sbd can't read the session's host when the session's claude state is unknown.
  func requireRead(_ id: String) throws {
    guard isUnread(id), let session = entries[id]?.session, let host = session.host else { return }
    if boxCreations[id] != nil, let box = session.box {
      throw HostUnread(hostName: host, why: "sbd is creating \(box.workspace)")
    }
    try site(of: id).requireReady()
    throw HostUnread(hostName: host, why: "it has not answered a read of its panes yet")
  }

  /// The session's pane, from the snapshot of the session's site.
  func paneRow(_ id: String, _ pane: Pane) -> PaneRow? { snapshot(of: id)?.panes[paneName(id, pane)] }

  /// The claude process in the session's Claude pane.
  func claudePid(_ id: String) -> Int? { snapshot(of: id)?.claudePids[id] }

  /// The processes at the session's site. The table is empty when the site has no snapshot.
  func processes(of id: String) -> ProcessTable { snapshot(of: id)?.processes ?? ProcessTable() }

  /// Sends SIGTERM to the session's claude through the session's site.
  func stopClaude(_ id: String, _ pid: Int) throws {
    guard let session = entries[id]?.session else { throw APIError("no session \(id)") }
    try site(for: session).stopClaude(
      pid, below: paneRow(id, .claude)?.pid ?? 0, program: program(for: session))
  }

  /// The site key of the session that owns the pane, or nil for a pane on this Mac.
  private func siteKey(ofPane name: String) -> SiteKey? {
    guard let dash = name.lastIndex(of: "-") else { return nil }
    return entries[String(name[..<dash])]?.session.siteKey
  }

  /// Marks a pane that sbd just started as alive until the next snapshot, so
  /// a second request can't start it again. A snapshot that began before
  /// this can no longer replace it.
  func markStarting(_ name: String) {
    if let key = siteKey(ofPane: name) {
      let clients = remoteSnapshots[key]?.panes[name]?.clients ?? 0
      remoteSnapshots[key]?.panes[name] = PaneRow(pid: 0, dead: false, clients: clients)
      remotePaneChanges[key] = nowMs()
      return
    }
    mac.snapshot.panes[name] = PaneRow(pid: 0, dead: false, clients: mac.snapshot.panes[name]?.clients ?? 0)
    mac.snapshot.taken = nowMs()
  }

  /// Drops a pane that sbd just killed. A snapshot that began before this can no longer show the pane again.
  func markKilled(_ name: String) {
    if let key = siteKey(ofPane: name) {
      remoteSnapshots[key]?.panes[name] = nil
      remotePaneChanges[key] = nowMs()
      return
    }
    mac.snapshot.panes[name] = nil
    mac.snapshot.taken = nowMs()
  }

  /// Forgets the session's claude process until the next snapshot finds the one that a launch starts.
  func forgetClaudePid(_ id: String) {
    if let key = entries[id]?.session.siteKey {
      remoteSnapshots[key]?.claudePids[id] = nil
    } else {
      mac.snapshot.claudePids[id] = nil
    }
  }

  /// Takes a newer snapshot, keeping what `markStarting` set since it was read. While the `hold-snapshot` gate of a
  /// test instance is closed, it takes none.
  func install(_ s: Snapshot?) {
    guard !gateIsClosed("hold-snapshot") else { return }
    if let s, s.taken >= mac.snapshot.taken { mac.snapshot = s }
  }

  /// Takes the site's answered snapshot unless sbd started or killed a pane there after the read began, or
  /// holds a snapshot that it read later. A nil snapshot means that a read got no answer: the site's sessions
  /// then read `.unknown`.
  func install(_ s: Snapshot?, onSite key: SiteKey) {
    guard let s else {
      remoteSnapshots[key] = nil
      return
    }
    guard s.taken >= remotePaneChanges[key] ?? 0, s.taken >= remoteSnapshots[key]?.taken ?? 0 else { return }
    remoteSnapshots[key] = s
  }

  // MARK: Hosts

  /// Connects the session's host, waits up to `Config.hostWaitSeconds` for its site to be ready, and then runs
  /// the reconcile unless it finished on this connection. It throws the reason when the host is still not ready
  /// or the reconcile did not finish, and does nothing for a session on this Mac. A hogli site whose box is not
  /// running throws the box's reason at once and does not start the box. It runs off the state queue.
  func awaitSite(_ site: any SessionSite) throws {
    if let remote = site as? RemoteSite {
      if let why = queue.sync(execute: { boxCreationRefusal(remote.key) }) {
        throw HostUnread(hostName: remote.config.name, why: why)
      }
      try awaitRemoteSite(remote)
    } else {
      try site.requireReady()
    }
  }

  /// `awaitSite` for a remote site, which the creation of a per-session box also calls. It runs off the state queue.
  func awaitRemoteSite(_ remote: RemoteSite) throws {
    if let hold = try boxHold(remote, starts: false) {
      throw HostUnread(hostName: remote.config.name, why: hold.refusal(host: remote.config.name, now: nowMs()))
    }
    try remote.awaitReady(seconds: config.hostWaitSeconds)
    // A site reconciled on this connection skips the site's queue, so a request never waits behind a spool cut.
    if let reconciles = sites.queue(remote.key),
      !queue.sync(execute: { isReconciled(remote.key, on: remote.facts?.epoch) })
    {
      try reconciles.sync { try reconcile(remote.key) }
    }
  }

  /// Whether a reconcile finished on the site's connection `connection`. It runs on the state queue.
  func isReconciled(_ key: SiteKey, on connection: Int?) -> Bool {
    connection != nil && reconciledOn[key] == connection
  }

  /// A fresh snapshot of the site, read off the state queue.
  func readSnapshot(onSite key: SiteKey) throws -> Snapshot {
    try remoteSite(key).readSnapshot(programs: [claudeProgram(onHost: key.host)])
  }

  /// Whether the session may have a running claude on record: claude reported a SessionStart with no end after
  /// it, or sbd launched claude and has seen neither its SessionStart nor its exit.
  func mayRunClaude(_ e: Entry) -> Bool {
    let launched = e.facts.lastLaunch.map { $0 > (e.facts.lastStart ?? 0) && $0 > (e.facts.lastExit ?? 0) } ?? false
    return e.facts.live || launched
  }

  /// Connects each host that a session needs and whose link is disconnected. It records `link_down` for the
  /// sessions of each host that sbd has not read on the link's current connection. For a connected host, it
  /// starts the reconcile when the connection has none, and otherwise reads the panes and processes when the
  /// host has a started session. Both run off the state queue, one at a time per host. `tick` and `load` call it.
  func superviseSites(now: Int64) {
    var atSites: [SiteKey: [Entry]] = [:]
    // A box that sbd deleted has no site, and its session's box event says why.
    for e in entries.values where e.session.box?.deletedAt == nil {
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
        site.openLink(reason: .work)
      }
      // One read of the status decides both, so the reason below is the one of the state that was judged.
      let read = status.state == .connected && isReconciled(key, on: status.connection)
      if !read {
        let waits =
          status.state == .connected ? "sbd has not read it since it connected" : "its link is \(status.state.rawValue)"
        recordLinkDown(
          sessions, host: key.host, link: status.state,
          error: status.lastFailure ?? site.setupError ?? waits)
      }
      guard status.state == .connected, !siteReads.contains(key), let reconciles = sites.queue(key) else { continue }
      if !read {
        // A failed setup waits for the next request or the next connection.
        guard site.setupError == nil, !reconcileFailedLately(key, now: now) else { continue }
        siteReads.insert(key)
        reconciles.async { [self] in
          try? reconcile(key)
          queue.async { [self] in siteReads.remove(key) }
        }
        continue
      }
      if let cutAt = spoolCutAt[key], now - cutAt >= Service.spoolCutIntervalMs, let facts = site.facts,
        facts.epoch == status.connection
      {
        spoolCutAt[key] = now
        siteReads.insert(key)
        reconciles.async { [self] in
          do { try reconcileSpool(key, site, facts, recording: false) } catch {
            logLine("host \(key.folder): \(error)")
          }
          queue.async { [self] in siteReads.remove(key) }
        }
        continue
      }
      guard sessions.contains(where: { $0.session.started }) else { continue }
      siteReads.insert(key)
      DispatchQueue.global().async { [self] in
        var snapshot: Snapshot?
        do {
          snapshot = try readSnapshot(onSite: key)
        } catch {
          if !(error is HostUnread) { logLine("host \(key.folder): \(error)") }
        }
        queue.async { [self] in
          siteReads.remove(key)
          install(snapshot, onSite: key)
        }
      }
    }
  }
}
