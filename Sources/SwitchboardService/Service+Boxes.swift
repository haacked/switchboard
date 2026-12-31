import Foundation
import SwitchboardCore

/// A hogli site's starts of its box. A shared host's lives in memory, so a restart of sbd starts a new hour of
/// retries. A per-session box's schedule is also saved in its box record, and `resumeBoxSessions` reads it back.
struct BoxStart {
  /// hogli runs for the box.
  var running = false
  /// A request that wants the link while no session waits on the site. `user`, from `sb host connect` or from
  /// `sb open` of a session on a per-session box, starts a stopped box whatever the host's `autoStart` says and
  /// lasts until the link connects or the retries run out.
  /// `work` lasts one decision, or to the end of the start that the decision began. `sb host disconnect` and an
  /// idle close drop either one.
  var asked: RemoteSite.LinkReason?
  var failures = 0
  var firstFailureAt: Int64?
  var retryAt: Int64?
  /// The last failure, on one line.
  var error: String?
  /// The retries ran out, or the workspace is not one that sbd starts. Only a user's ask starts the box again.
  var gaveUp = false

  /// Forgets the failures, so the box's next stop starts a new hour of retries.
  mutating func resetSchedule() {
    failures = 0
    firstFailureAt = nil
    retryAt = nil
    error = nil
    gaveUp = false
  }
}

/// The devbox of each shared hogli host. sbd reads the box's state from `coder list` on this Mac and starts a stopped
/// box with `hogli devbox:start`. A hogli site's link connects only while a fresh read shows the box running, so ssh
/// never starts a box. The state here runs on the state queue, and coder and hogli run off it.
extension Service {
  /// The sites whose box sbd reads and starts. A box whose creation has not finished is the creation's.
  private var hogliSites: [SiteKey: RemoteSite] {
    sites.all.filter { $0.value.config.kind == .hogli && !creationOwns($0.key) }
  }

  /// Whether a message waits for the session or its start is queued. Only these sessions start the box.
  private func startsBox(_ e: Entry) -> Bool { !e.pending.isEmpty || e.queuedSince != nil }

  /// Whether the session waits on its site: its claude may run, or it starts the box.
  private func waitsOnSite(_ e: Entry) -> Bool { mayRunClaude(e) || startsBox(e) }

  private func waiting(at key: SiteKey) -> [Entry] {
    entries.values.filter { $0.session.siteKey == key && waitsOnSite($0) }
  }

  private func isWaitedOn(_ key: SiteKey) -> Bool {
    entries.values.contains { $0.session.siteKey == key && waitsOnSite($0) }
  }

  /// Reads `coder list` in the background when sbd holds no read, or when the last one is `CoderList.freshMs` old
  /// and a hogli site wants its box: a session waits on it, a request asked for it, its link is not disconnected, or
  /// hogli runs for it. It also reads when a per-session box that the last read shows running waits for its link and
  /// that read is too old for the link to connect on. Then it decides each hogli site's box. The tick calls it.
  func superviseBoxes(now: Int64) {
    let boxes = hogliSites
    guard !boxes.isEmpty else { return }
    let stale =
      !coderList.isFresh(now: now)
      && boxes.contains { key, site in
        siteStates[key]?.boxStart.running == true || siteStates[key]?.boxStart.asked != nil
          || site.link.status.state != .disconnected
          || isWaitedOn(key)
      }
    let boxWaits =
      !coderList.isFresh(now: now, forBox: true)
      && boxes.contains { key, site in
        guard site.isBox, let workspace = site.config.workspace,
          coderList.read?.workspace(workspace)?.status == "running"
        else { return false }
        let state = site.link.status.state
        return state != .connected && state != .connecting
          && (siteStates[key]?.boxStart.asked != nil || isWaitedOn(key))
      }
    if coderList.read == nil || stale || boxWaits { refreshCoderList() }
    for (key, site) in boxes { superviseBox(key, site, now: now) }
  }

  /// Runs one background read of `coder list` and then decides each hogli site's box with it.
  private func refreshCoderList() {
    guard coderList.claim() else { return }
    DispatchQueue.global().async { [self] in
      readCoderList()
      coderList.release()
      queue.async { [self] in
        for (key, site) in hogliSites { superviseBox(key, site, now: nowMs()) }
      }
    }
  }

  /// Runs `coder list` and keeps the read. It runs off the state queue.
  @discardableResult
  func readCoderList() -> CoderList.Read {
    var read = CoderList.Read(at: nowMs())
    do {
      read.workspaces = try boxTools.list()
    } catch {
      read.error = oneLine("\(error)", max: 300)
    }
    read.ended = nowMs()
    coderList.keep(read)
    return read
  }

  /// Decides the box of a hogli site whose link is not connected and that a session or a request wants, records a
  /// `box` event on each session that waits on the site and holds another fact, and returns the fact. A box that a
  /// fresh read shows running gets its link opened, and the fact is nil. The fact is also nil while nothing wants
  /// the link, and while no read can say what the box does.
  @discardableResult
  func superviseBox(_ key: SiteKey, _ site: RemoteSite, now: Int64) -> BoxFact? {
    guard let workspace = site.config.workspace, !creationOwns(key) else { return nil }
    var start = siteStates[key]?.boxStart ?? BoxStart()
    defer {
      siteStates[key, default: SiteState()].boxStart = start
      saveBoxSchedule(key, start)
    }
    let listed = coderList.read?.workspace(workspace)
    var state = site.link.status.state
    // ssh reached a per-session box by its name. A read that lists the name with another id can't show that the
    // connection reached the box that sbd created, so the link closes.
    if state == .connected || state == .connecting, let listed, !site.isOwn(listed) {
      site.link.disconnect()
      state = .disconnected
    }
    let up = state == .connected || state == .connecting
    if up || (listed.map { $0.status == "running" && site.isOwn($0) } ?? false) { start.resetSchedule() }
    if up {
      start.asked = nil
      return nil
    }
    let waiting = waiting(at: key)
    guard start.asked != nil || !waiting.isEmpty else { return nil }
    let starts = start.asked != nil || waiting.contains(where: startsBox)
    let fact = boxFact(key, site, workspace, &start, starts: starts, now: now)
    // A work ask lasts while the box starts or waits to retry, while it reads running in a read too old to connect
    // on, and while no read can say what it does, so the link opens once a fresh read shows the box running. A
    // request that sbd refused while the box started tells the user to run it again once the link connects.
    let status = coderList.status(of: workspace)
    let waits =
      fact.map { $0.state == .starting || $0.state == .retrying } ?? [nil, "running", "unread"].contains(status)
    if start.asked == .work, !start.running, !waits { start.asked = nil }
    if let fact {
      for e in waiting.sorted(by: { $0.session.id < $1.session.id }) where e.facts.box?.value != fact {
        record(e.session.id, "box", fact.data)
      }
    }
    return fact
  }

  /// What keeps the box from its link, per the read that `coderList` holds. It opens the link of a running box. With
  /// `starts`, it also begins the start of a stopped one.
  private func boxFact(
    _ key: SiteKey, _ site: RemoteSite, _ workspace: String, _ start: inout BoxStart, starts: Bool, now: Int64
  ) -> BoxFact? {
    func fact(_ state: BoxFact.State, error: String? = nil, retryAt: Int64? = nil) -> BoxFact {
      BoxFact(workspace: workspace, state: state, error: error, retryAt: retryAt)
    }
    if start.running { return fact(.starting) }
    guard let status = coderList.status(of: workspace) else { return nil }
    if let listed = coderList.read?.workspace(workspace), !site.isOwn(listed) {
      start.asked = nil
      let replaced = Self.replacedWorkspace(workspace)
      return fact(.failed, error: start.error == replaced ? replaced : Self.otherWorkspace(workspace))
    }
    switch status {
    case "running":
      // A stale read waits for the next one, because the box may have stopped since.
      guard site.mayConnect else { return nil }
      // An unreachable link retries on `pollLink`'s backoff.
      if site.link.status.state == .disconnected || start.asked == .user { site.openLink() }
      start.asked = nil
      return nil
    case _ where CoderList.startable.contains(status):
      if start.gaveUp {
        start.asked = nil
        return fact(.failed, error: start.error)
      }
      if let retryAt = start.retryAt, now < retryAt { return fact(.retrying, error: start.error, retryAt: retryAt) }
      guard site.config.autoStart || start.asked == .user else { return fact(.stopped) }
      guard starts else { return fact(.stopped, error: BoxFact.unasked) }
      // A user's ask lasts until the link connects or the retries run out, so its failed start retries.
      start.running = true
      start.retryAt = nil
      DispatchQueue.global().async { [self] in
        let outcome = runBoxStart(site, workspace)
        queue.async { [self] in finishBoxStart(key, site, outcome) }
      }
      return fact(.starting)
    case "starting", "pending":
      return fact(.starting)
    case "stopping", "canceling", "unread":
      return nil
    default:
      // A shared host's box that is gone or going is never created again here.
      start.asked = nil
      return BoxFact.gone(workspace, status: status)
    }
  }

  enum BoxStartOutcome {
    /// A read after hogli shows the box running.
    case running
    /// A fresh read shows the box in a state that hogli does not start, so the start did not run.
    case skipped
    /// hogli or the read after it failed, with the reason.
    case failed(String)
    /// The workspace is not one that sbd starts.
    case refused(String)
  }

  /// The error of a per-session box whose name `coder list` shows with another id than the one sbd recorded.
  static func otherWorkspace(_ workspace: String) -> String {
    "coder list shows \(workspace) with an id other than the one sbd recorded, so sbd neither starts it nor connects to it"
  }

  /// The error of a per-session box whose start made hogli create a new workspace with the box's name.
  static func replacedWorkspace(_ workspace: String) -> String {
    "hogli created a new \(workspace), because Coder no longer listed the box that sbd recorded. sbd neither starts "
      + "it nor connects to it. Delete it with \(CoderWorkspace.deleteCommand(workspace)) once you no longer need it"
  }

  /// Reads `coder list`, runs hogli when the box is one that it starts, and reads `coder list` again. Only the
  /// last read shows that the box runs, never hogli's exit status alone. It refuses a per-session box's workspace
  /// whose id is not the one that sbd recorded, before hogli and after it. hogli creates a workspace that its own read
  /// of Coder lacks, so a box that went between sbd's read and hogli's leaves a new workspace. It runs off the state
  /// queue.
  func runBoxStart(_ site: RemoteSite, _ workspace: String) -> BoxStartOutcome {
    guard let listed = readCoderList().workspace(workspace) else { return .skipped }
    guard site.isOwn(listed) else { return .refused(Self.otherWorkspace(workspace)) }
    if listed.status == "running" { return .running }
    guard CoderList.startable.contains(listed.status) else { return .skipped }
    let argv: [String]
    do {
      argv = try HogliStart.argv(workspace: workspace, owner: listed.owner, create: false)
    } catch {
      return .refused("\(error)")
    }
    let ran: CommandResult
    do {
      ran = try boxTools.start(argv)
    } catch {
      return .failed(oneLine("\(error)", max: 200))
    }
    let after = readCoderList()
    if let listed = after.workspace(workspace), !site.isOwn(listed) {
      let created = HogliStart.created(workspace, output: ran.stdout)
      return .refused(created ? Self.replacedWorkspace(workspace) : Self.otherWorkspace(workspace))
    }
    if ran.status == 0, !ran.timedOut, after.workspace(workspace)?.status == "running" { return .running }
    return .failed(Self.hogliFailure(ran, workspace, after: after))
  }

  /// Why a run of hogli left the workspace not running, on one line: hogli's last line or its exit status when it
  /// failed, and what `after`, the read after it, shows when it exited 0.
  static func hogliFailure(_ ran: CommandResult, _ workspace: String, after: CoderList.Read) -> String {
    guard ran.status == 0, !ran.timedOut else {
      let line = HogliStart.lastLine(ran.stdout + "\n" + ran.stderr) ?? "hogli exited with status \(ran.status)"
      return oneLine(line, max: 200)
    }
    let shown = after.error ?? "coder list shows \(workspace) as \(after.workspace(workspace)?.status ?? "absent")"
    return oneLine("hogli exited 0, but \(shown)", max: 200)
  }

  /// Ends a start on the state queue: it opens the link of a box that runs, or counts the failure and sets the next
  /// start on the schedule of `BoxStartSchedule`.
  private func finishBoxStart(_ key: SiteKey, _ site: RemoteSite, _ outcome: BoxStartOutcome) {
    var start = siteStates[key]?.boxStart ?? BoxStart()
    start.running = false
    let now = nowMs()
    switch outcome {
    case .running:
      // The ask decides whether the link opens. `sb host disconnect` during the start dropped it.
      start = BoxStart(asked: start.asked)
    case .skipped:
      break
    case .refused(let text):
      start.gaveUp = true
      start.error = text
    case .failed(let text):
      let after = BoxStartSchedule.afterFailure(
        failures: start.failures, firstFailureAt: start.firstFailureAt, now: now)
      start.failures = after.failures
      start.firstFailureAt = after.firstFailureAt
      start.error = text
      start.retryAt = after.retryAt
      start.gaveUp = start.retryAt == nil
      logLine("host \(key.folder): its box didn't start: \(text)")
    }
    siteStates[key, default: SiteState()].boxStart = start
    superviseBox(key, site, now: now)
  }

  /// For a hogli site whose link is not connected, reads `coder list` unless a fresh read is held and returns the fact
  /// that keeps the box from its link. With `starts`, it also asks for the link, which starts a stopped box. It throws
  /// `HostUnread` when no fact holds and the link still may not connect, such as while `coder list` fails. Nil means
  /// the link may connect. It runs off the state queue.
  func boxHold(_ site: RemoteSite, starts: Bool) throws -> BoxFact? {
    guard site.config.kind == .hogli, let workspace = site.config.workspace, site.link.status.state != .connected
    else { return nil }
    if !coderList.isFresh(now: nowMs(), forBox: site.isBox) { readCoderList() }
    let fact = queue.sync { () -> BoxFact? in
      guard starts else {
        var start = siteStates[site.key]?.boxStart ?? BoxStart()
        return boxFact(site.key, site, workspace, &start, starts: false, now: nowMs())
      }
      if siteStates[site.key]?.boxStart.asked != .user {
        siteStates[site.key, default: SiteState()].boxStart.asked = .work
      }
      return superviseBox(site.key, site, now: nowMs())
    }
    if fact == nil, !site.mayConnect {
      throw HostUnread(hostName: site.config.name, why: coderList.read?.error ?? "\(workspace) is not running")
    }
    return fact
  }

  /// `sb host connect` for a hogli host, off the state queue. It reads `coder list` and refuses a box that sbd
  /// can't start: a read that failed, a workspace that the read lacks or shows as deleting or deleted, and one that is
  /// not the user's hogli devbox.
  /// It then resets the retry schedule and asks for the link, which starts a stopped box whatever `autoStart` says.
  func askForBox(_ site: RemoteSite) throws {
    guard let workspace = site.config.workspace else { return }
    let read = readCoderList()
    if let error = read.error { throw APIError("sbd can't tell whether \(workspace) runs: \(error)") }
    func refuse(_ fact: BoxFact) -> APIError { APIError(fact.reason(host: site.config.name, now: nowMs())) }
    guard let listed = read.workspace(workspace) else { throw refuse(.gone(workspace, status: "absent")) }
    if listed.status == "deleting" || listed.status == "deleted" {
      throw refuse(.gone(workspace, status: listed.status))
    }
    if CoderList.startable.contains(listed.status) {
      do {
        _ = try HogliStart.argv(workspace: workspace, owner: listed.owner, create: false)
      } catch {
        throw refuse(BoxFact(workspace: workspace, state: .failed, error: "\(error)"))
      }
    }
    queue.sync {
      userAsksForBox(site.key)
      superviseBox(site.key, site, now: nowMs())
    }
  }

  /// Saves a per-session box's start schedule in its session's record when it changed, so a restart of sbd keeps the
  /// retry time and the hour of retries. It runs on the state queue.
  private func saveBoxSchedule(_ key: SiteKey, _ start: BoxStart) {
    guard case .box(_, let id) = key, let box = entries[id]?.session.box?.value,
      (box.failures, box.firstFailureAt, box.retryAt) != (start.failures, start.firstFailureAt, start.retryAt)
    else { return }
    logFailure("can't save the box record of \(id)") {
      try updateBox(id) {
        $0.failures = start.failures
        $0.firstFailureAt = start.firstFailureAt
        $0.retryAt = start.retryAt
      }
    }
  }

  /// Resets the site's retry schedule and asks for the link as the user, which starts a stopped box whatever
  /// `autoStart` says. It runs on the state queue.
  func userAsksForBox(_ key: SiteKey) {
    siteStates[key, default: SiteState()].boxStart = BoxStart(
      running: siteStates[key]?.boxStart.running ?? false, asked: .user)
  }

  /// The box's error that `sb host ls` shows: why `coder list` failed, else why the last start failed.
  func boxError(_ key: SiteKey) -> String? {
    coderList.read?.error ?? siteStates[key]?.boxStart.error
  }

  /// Waits for the site of a new session, or of the checks before one. On a hogli site whose box is not running, it
  /// refuses at once, and a start that it begins goes on.
  func awaitSiteToStart(_ site: any SessionSite) throws {
    if let remote = site as? RemoteSite, let hold = try boxHold(remote, starts: true) {
      let host = remote.config.name
      if hold.state == .starting {
        throw APIError(
          "\(hold.workspace) is starting. Run the command again once `sb host ls` shows \(host) connected")
      }
      throw APIError(hold.reason(host: host, now: nowMs()))
    }
    try awaitSite(site)
  }

  /// Whether the session's site is a hogli site whose link is not connected, so an open of the session queues its
  /// start until the box runs. It runs on the state queue.
  func boxHoldsStart(_ id: String) -> Bool {
    guard let site = entries[id]?.session.siteKey.flatMap(sites.site) else { return false }
    return site.config.kind == .hogli && site.link.status.state != .connected
  }
}

// MARK: Idle close

/// A hogli site's link closes once nothing has used the site for the host's `linkIdleSeconds`, so Coder can stop
/// the box. Use is a claude that may run, a session that starts or waits to start, a pending message, a tmux client
/// on the box, and a request or a job between `beginSiteUse` and `endSiteUse`. sbd's own reads are not use.
extension Service {
  /// Counts a request or a job as a use of the site until `endSiteUse`. It returns the key to pass there, or nil
  /// for this Mac. It runs off the state queue.
  func beginSiteUse(_ site: any SessionSite) -> SiteKey? {
    guard let key = (site as? RemoteSite)?.key else { return nil }
    queue.sync {
      siteStates[key, default: SiteState()].uses = (siteStates[key]?.uses ?? 0) + 1
      siteStates[key, default: SiteState()].activeAt = nowMs()
    }
    return key
  }

  /// Runs `body` as a use of the site, between `beginSiteUse` and `endSiteUse`. It runs off the state queue.
  func withSiteUse<T>(_ site: any SessionSite, _ body: () throws -> T) rethrows -> T {
    let use = beginSiteUse(site)
    defer { endSiteUse(use) }
    return try body()
  }

  /// Ends a use that `beginSiteUse` began. The idle time starts again from now. It runs off the state queue.
  func endSiteUse(_ key: SiteKey?) {
    guard let key else { return }
    queue.sync {
      // A removal can take a box's site out of the registry while a request still uses it.
      guard sites.site(key) != nil else {
        siteStates[key]?.uses = nil
        siteStates[key]?.activeAt = nil
        return
      }
      siteStates[key, default: SiteState()].uses = (siteStates[key]?.uses ?? 1) - 1
      siteStates[key, default: SiteState()].activeAt = nowMs()
      if siteStates[key]?.uses == 0, siteStates[key]?.forgotten == true { unregisterBoxSite(key) }
    }
  }

  /// Closes the link of each hogli site that has been idle for its `linkIdleSeconds`. A fresh read of the site's
  /// panes decides first, because the tick's last read may predate a tmux client. The tick calls it.
  func closeIdleLinks(now: Int64) {
    for (key, site) in sites.all where site.config.kind == .hogli && siteStates[key]?.idleRead != true {
      guard let connection = idleConnection(key, site, now: now) else { continue }
      siteStates[key, default: SiteState()].idleRead = true
      DispatchQueue.global().async { [self] in
        // After setup ran on the connection, a failed read leaves a client unknown, and a later tick reads again.
        // Before it ran, sbd's tmux server and its clients can still run from an earlier connection, so only the
        // host's answer that the server has no client shows no work.
        let read: Snapshot?
        let unread: Bool
        do {
          read = try readSnapshot(onSite: key)
          unread = false
        } catch {
          read = nil
          unread = site.facts != nil || (try? site.showsNoTmuxClient()) != true
        }
        queue.async { [self] in
          siteStates[key]?.idleRead = false
          if let read { install(read, onSite: key) }
          guard !unread, idleConnection(key, site, now: nowMs()) == connection, !(read.map(Self.showsWork) ?? false)
          else { return }
          siteStates[key]?.boxStart.asked = nil
          site.link.disconnect()
          logLine("host \(key.folder): closed the idle link")
        }
      }
    }
  }

  /// The connection of the site's link when nothing has used the site for its `linkIdleSeconds`, else nil. It
  /// restarts the idle time while the site is in use. It runs on the state queue.
  private func idleConnection(_ key: SiteKey, _ site: RemoteSite, now: Int64) -> Int? {
    let status = site.link.status
    guard status.state == .connected else { return nil }
    if siteIsInUse(key) {
      siteStates[key, default: SiteState()].activeAt = now
      return nil
    }
    // A read that shows a client or a claude shows use at the time it was taken, not now. So a read from before a
    // client left does not restart the idle time after it left.
    if let read = siteStates[key]?.snapshot, Self.showsWork(read) {
      siteStates[key, default: SiteState()].activeAt = max(siteStates[key]?.activeAt ?? read.taken, read.taken)
    }
    let since = max(status.since, siteStates[key]?.activeAt ?? status.since)
    // A linkIdleSeconds too large for milliseconds in an Int64 never passes.
    let limit = Int64(site.config.linkIdleSeconds).multipliedReportingOverflow(by: 1000)
    return !limit.overflow && now - since >= limit.partialValue ? status.connection : nil
  }

  private func siteIsInUse(_ key: SiteKey) -> Bool {
    (siteStates[key]?.uses ?? 0) > 0
      || entries.values.contains {
        $0.session.siteKey == key && (waitsOnSite($0) || starting.contains($0.session.id))
      }
  }

  /// Whether the read shows a tmux client attached to a pane or a claude running in one.
  private static func showsWork(_ read: Snapshot) -> Bool {
    !read.claudePids.isEmpty || read.panes.values.contains { $0.clients > 0 }
  }
}
