import Foundation
import SwitchboardCore

extension Service {
  /// The cap of the site that `host` names: this Mac's cap for nil, and for a host its `liveCap` key, else
  /// config.json's `liveCap`. `sb live --set` changes only this Mac's.
  func liveCap(onHost host: String?) -> Int? {
    guard let host else { return liveCap }
    return config.hosts[host]?.liveCap ?? config.liveCap
  }

  /// The sessions at the site that `host` names whose claude runs or is starting. A session whose host sbd
  /// can't read holds its slot while its claude may run there.
  func liveEntries(onHost host: String?) -> [Entry] {
    entries.values.filter { e in
      guard e.session.host == host else { return false }
      switch claudeState(e.session.id) {
      case .stopped: return false
      case .unknown: return e.facts.unread != nil || mayRunClaude(e)
      case .running, .starting: return true
      }
    }
  }

  func liveCount(onHost host: String?) -> Int { liveEntries(onHost: host).count }

  /// Whether a launch at the site would start claude now instead of queueing. A launch waits behind any queued
  /// start of its site, so the live plan's order decides which start takes the site's next free slot.
  func hasRoom(onHost host: String?) -> Bool {
    !entries.values.contains { $0.queuedSince != nil && $0.session.host == host }
      && liveCap(onHost: host).map { liveCount(onHost: host) < $0 } ?? true
  }

  /// The reason of a queued start, with its place among the site's queued starts.
  func queuedReason(_ id: String, onHost host: String?) -> String {
    let site = host.map { " on \($0)" } ?? ""
    let place = queuedOrder(onHost: host).firstIndex(of: id).map { ", \(Service.ordinal($0 + 1)) in line" } ?? ""
    return "queued: \(LiveStatus.count(liveCount(onHost: host), of: liveCap(onHost: host))) live\(site)\(place)"
  }

  static func ordinal(_ n: Int) -> String {
    let suffix = (11...13).contains(n % 100) ? "th" : ["th", "st", "nd", "rd"][n % 10 < 4 ? n % 10 : 0]
    return "\(n)\(suffix)"
  }

  /// Whether a message waits to start the session's next turn: it waits for a start that the live cap queued, or
  /// for the paste after that start ran. A built-in command such as `/compact` starts no turn. A claude that hangs
  /// before it takes the message stops counting after `launchPromptWindowMs`, so the session does not hide.
  func messageStartsTurn(_ e: Entry, now: Int64) -> Bool {
    func turnMessage() -> Bool { e.pending.contains { !SlashCommand.isBuiltIn(prompt: $0.text) } }
    if e.queuedSince != nil { return turnMessage() }
    guard e.startedFromQueue != nil, let launch = e.facts.lastLaunch, now - launch < SessionFacts.launchPromptWindowMs,
      (e.facts.lastExit ?? 0) < launch
    else { return false }
    return e.inFlight?.startsTurn == true || turnMessage()
  }

  /// The session, when its folder exists and passes `requireStartRepositories`, its claude is stopped, it isn't
  /// paused or reclaimed, it doesn't pause when its turn ends, no `rm` is removing it, the removal job doesn't hold
  /// it, no resume in its folder is unfinished, and the account that its pane would set is no Codex folder. Every
  /// start of claude calls it, so a start that misses the pause check of its own still refuses.
  /// It also returns the `codexProject` of a local Codex session.
  func requireStartable(_ id: String) throws -> (session: Session, codexProject: String?) {
    guard let session = entries[id]?.session else { throw APIError("no session \(id)") }
    if let refusal = beingDeletedRefusal(id) { throw refusal }
    if let blocker = Pause.blocker(session) {
      throw APIError("\(id) is \(session.pause?.line ?? blocker). Resume it with: sb resume \(id)")
    }
    if session.pendingPause != nil {
      throw APIError("\(mention(id)) pauses itself when its turn ends. Cancel that with: sb resume \(id)")
    }
    if session.reclaim != nil {
      throw APIError(
        "\(mention(id)) is reclaimed, so its files come back before claude starts. Restore it with: sb restore \(id)")
    }
    if let refusal = reclaimedFolderRefusal(session) { throw refusal }
    try requireRead(id)
    try requireFolder(session)
    // Only `HostUnread` makes a queued start keep its place.
    guard try claudeStateAfterFolderCheck(id) == .stopped else { throw APIError("\(id) is already running") }
    try requireResumedFolder(session)
    try requireStartRepositories(session)
    let check = launchCheck(id)
    if let refusal = check.refusal { throw APIError("\(mention(id)) can't start: \(refusal)") }
    return (session, check.codexProject)
  }

  /// Starts claude when the live cap of the session's site has room.
  /// Otherwise the start queues, and its prompt becomes a queued message, so
  /// that a restart of sbd keeps it. A start that the user opened or that
  /// `livePriority` ranks runs the live plan at once, so it stops an idle
  /// session and starts now. Other starts wait for the tick to find a free slot.
  /// `author` is who wrote the prompt, which the queued message's `sent` event records.
  /// With `launchTakesPrompt` false, claude starts without the prompt and gets it as a queued message. When that start
  /// fails, this throws and queues nothing.
  /// `beforeQueueing` runs just before the live cap queues the start. When it throws, this throws and queues nothing.
  func launch(
    _ id: String, prompt: String?, by author: MessageAuthor = .you, from: String? = nil, trigger: LaunchTrigger,
    beforeQueueing: () throws -> Void = {}
  ) throws {
    if prompt != nil, author == .claude { try refuseOnOperatorChat(id, Self.operatorChatSendRefusal) }
    if entries[id]?.session.reclaim != nil {
      if let prompt, !prompt.isEmpty {
        try requireTakesMessage(id)
        try queueMessage(id, prompt, by: author, from: from)
      }
      holdForRestore(id, trigger: trigger)
      return
    }
    // A prompt that the dead pane's launch never delivered goes ahead of this launch's prompt.
    settleExitedLaunch(id)
    // A launch that the user's own request makes fails when the store can't keep the fresh conversation that the
    // user asked for. Any other launch reaches `startClaude`, which drops the request instead.
    if trigger.userCaused, claudeState(id) == .stopped { try applyRequestedResetBeforeLaunch(id) }
    let host = entries[id]?.session.host
    if hasRoom(onHost: host) {
      let queuesPrompt = prompt?.isEmpty == false && !launchTakesPrompt(id, trigger: trigger)
      try startClaude(id, prompt: queuesPrompt ? nil : prompt, by: author, from: from, trigger: trigger)
      if queuesPrompt, let prompt { try queueMessage(id, prompt, by: author, from: from) }
      return
    }
    _ = try requireStartable(id)
    try beforeQueueing()
    queueStart(id, trigger: trigger)
    if let prompt, !prompt.isEmpty { try queueMessage(id, prompt, by: author, from: from) }
    // The user's message starts a stopped Operator chat ahead of the queued starts, as opening a session does.
    if prompt != nil, author == .you, entries[id]?.session.kind == .operatorChat { entries[id]?.jumpedAt = nowMs() }
    if entries[id].flatMap(liveStart)?.urgent == true { runQueuedStarts(now: nowMs()) }
  }

  /// Queues a start of the session's claude behind its site's other starts.
  func queueStart(_ id: String, trigger: LaunchTrigger) {
    let host = entries[id]?.session.host
    if entries[id]?.queuedSince == nil {
      entries[id]?.queuedSince = nowMs()
      entries[id]?.queuedTrigger = trigger
      var data: [String: JSON] = ["live": .number(Double(liveCount(onHost: host)))]
      if let cap = liveCap(onHost: host) { data["cap"] = .number(Double(cap)) }
      record(id, "start-queued", .object(data))
    } else if trigger.userCaused, entries[id]?.queuedTrigger?.userCaused == false {
      // The user now waits on the queued start, so the activity log records the user's trigger.
      entries[id]?.queuedTrigger = trigger
    }
  }

  /// Drops the start that the live cap queued for the session.
  func dropQueuedStart(_ id: String) {
    entries[id]?.queuedSince = nil
    entries[id]?.queuedTrigger = nil
    entries[id]?.jumpedAt = nil
    entries[id]?.unansweredStart = nil
  }

  /// Whether the tick starts no claude at the session's site yet, because sbd lately could not send a start there on
  /// this connection. Each try can hold the state queue until its command's deadline, so one try stands for every
  /// session of the site. A later request of the user to start the session now ends the wait.
  func siteHoldsStarts(_ e: Entry, now: Int64) -> Bool {
    waits(e, after: e.session.siteKey.flatMap { siteStates[$0]?.unsentStart }, now: now)
  }

  /// Runs a host check that comes before the session's start, and calls `noteUnsentStart` when it was not sent. Every
  /// start runs these checks, so the next one would wait for the same busy shell.
  func notingUnsentStart<T>(_ id: String, _ check: () throws -> T) throws -> T {
    do { return try check() } catch {
      if (error as? HostUnread)?.unsent == true { noteUnsentStart(id) }
      throw error
    }
  }

  /// Starts the wait of `siteHoldsStarts` after a start or a host check before it was not sent, unless the request's own
  /// limit refused it.
  func noteUnsentStart(_ id: String) {
    guard !HostReadLimit.requestPassed, let e = entries[id], let key = e.session.siteKey else { return }
    siteStates[key, default: SiteState()].unsentStart = StartRetry(
      at: nowMs(), connection: linkConnection(e), delayMs: Self.relaunchRetryMs, unsent: true)
  }

  /// Whether `siteHoldsStarts` holds a start that sbd makes on its own. A start for a client's request is never held.
  func holdsOwnStart(_ id: String, trigger: LaunchTrigger, now: Int64) -> Bool {
    HostReadLimit.request?.isOwn != false && !trigger.userCaused
      && entries[id].map { siteHoldsStarts($0, now: now) } == true
  }

  /// Whether the queued start waits before its next try, because of `siteHoldsStarts` or because the last one on this
  /// connection was not sent or got no answer.
  private func waitsToRetry(_ e: Entry, now: Int64) -> Bool {
    siteHoldsStarts(e, now: now) || waits(e, after: e.unansweredStart, now: now)
  }

  /// Whether the delay after `last` still holds the session's start. A later request of the user to start the session
  /// now ends it, and so does a new connection.
  private func waits(_ e: Entry, after last: StartRetry?, now: Int64) -> Bool {
    guard let last, now - last.at < last.delayMs, (e.jumpedAt ?? 0) <= last.at else { return false }
    return last.connection == linkConnection(e)
  }

  func linkConnection(_ e: Entry) -> Int? {
    e.session.siteKey.flatMap { sites.site($0)?.link.status.connection }
  }

  /// Whether sbd has to read the site before the session's claude can start. Without a read, every start is refused.
  /// A pane that is alive without a claude can come from a start whose answer got lost. Claude reports no exit before
  /// its SessionStart, so only a read shows that this pane exited. A queued start and a waiting message also need a read
  /// while claude runs.
  func startNeedsRead(_ e: Entry) -> Bool {
    switch claudeState(e.session.id) {
    case .unknown, .starting: true
    case .running: e.queuedSince != nil || e.resumeLaunch != nil || !e.pending.isEmpty
    case .stopped: false
    }
  }

  /// Runs each site's live plan: it starts the queued starts that have a slot
  /// and stops the idle sessions that make room for the rest. The tick calls
  /// it after it reads the processes.
  func runQueuedStarts(now: Int64) {
    // An open queues its start while sbd can't read claude's state. A start whose answer got lost keeps its place. A
    // claude that the read then finds running needs no start, so its queued start gives up its place before the plan
    // counts it.
    for (id, e) in entries where e.queuedSince != nil {
      if case .running = claudeState(id) { dropQueuedStart(id) }
    }
    let hosts = Set(entries.values.filter { $0.queuedSince != nil }.map(\.session.host))
    for host in hosts.sorted(by: { ($0 ?? "") < ($1 ?? "") }) {
      let plan = livePlan(onHost: host, now: now)
      let cap = liveCap(onHost: host).map { " of \($0)" } ?? ""
      let reason = "the live cap\(cap)\(host.map { " on \($0)" } ?? "") needs the slot"
      for id in plan.stops { try? stop(id, reason: reason) }
      for id in plan.starts {
        // An earlier start of this call can leave the site unread or held. At an unread site, a try of this start
        // would send no command and still make the start wait before its next try. At a held site, a try could block
        // the state queue until its command's deadline.
        if isUnread(id) || entries[id].map({ siteHoldsStarts($0, now: now) }) == true { continue }
        // No launch ran this for a start that queued while sbd couldn't read the host.
        settleExitedLaunch(id)
        let since = entries[id]?.queuedSince
        let trigger = entries[id]?.queuedTrigger ?? .pending
        let jumped = entries[id]?.jumpedAt
        let unanswered = entries[id]?.unansweredStart
        dropQueuedStart(id)
        do {
          try startClaude(id, prompt: nil, trigger: trigger)
          entries[id]?.startedFromQueue = since
        } catch  where error is HostUnread || error is GitUnanswered {
          // Claude may run, or the host or its git may answer later, so the start keeps its place.
          let unread = error as? HostUnread
          entries[id]?.queuedSince = since
          entries[id]?.queuedTrigger = trigger
          entries[id]?.jumpedAt = jumped
          entries[id]?.unansweredStart = unanswered
          if unread?.unsent == true, HostReadLimit.requestPassed {
            // The request's own limit refused the start, so the next tick tries this host's starts.
            logLine("can't start queued \(id) in this request: \(error)")
            break
          }
          let connection = entries[id].flatMap(linkConnection)
          let again = unanswered.flatMap { $0.connection == connection ? $0.delayMs * 2 : nil }
          entries[id]?.unansweredStart = StartRetry(
            at: nowMs(), connection: connection, delayMs: min(again ?? Self.relaunchRetryMs, Self.relaunchRetryMaxMs),
            // Only a check before the start throws `GitUnanswered`, so no claude runs then.
            unsent: unread?.unsent ?? true)
          logLine("can't start queued \(id) yet: \(error)")
        } catch {
          logLine("can't start queued \(id): \(error)")
          // The delay begins now, because `now` is from before the starts that this call ran.
          noteFailedRelaunch(id, error, now: nowMs())
        }
      }
    }
  }

  /// What the live cap of the site does with its queued starts now. A start on
  /// a host that sbd can't read would fail and lose its place, so the plan
  /// leaves it out until the reconcile.
  func livePlan(onHost host: String?, now: Int64) -> LivePlan {
    LivePlan.make(
      cap: liveCap(onHost: host) ?? .max,
      live: liveEntries(onHost: host).map { LivePlan.Process(session: $0.session.id, exiting: $0.facts.exiting) },
      queued: plannedStarts(onHost: host, now: now), candidates: stoppable(onHost: host, now: now),
      mcpStarting: mcpStarting(now: now), names: entries.mapValues(\.session.name))
  }

  /// The queued starts of the site that the live plan can run. A session whose pane is starting already holds a slot,
  /// so its start waits until a read shows its claude running or stopped. A start that got no answer waits out its
  /// delay.
  private func plannedStarts(onHost host: String?, now: Int64) -> [LivePlan.Start] {
    entries.values.filter {
      $0.session.host == host && claudeState($0.session.id) == .stopped && !isRemovingFiles($0.session.id)
        && $0.session.startHold == nil && !waitsToRetry($0, now: now)
        && $0.session.removal?.holdsSession != true
    }.compactMap(liveStart)
  }

  /// The site's queued starts in the order in which they get a slot. A start on a host that sbd can't read, or whose
  /// pane is starting, or that waits to try again, isn't in the plan. It waits after the others. `planned` is the live plan's order when the
  /// caller has it.
  func queuedOrder(onHost host: String?, planned: [String]? = nil) -> [String] {
    let planned = planned ?? LivePlan.order(plannedStarts(onHost: host, now: nowMs())).map(\.session)
    let inPlan = Set(planned)
    let rest = entries.values.filter {
      $0.queuedSince != nil && $0.session.host == host && !inPlan.contains($0.session.id)
    }.sorted { ($0.queuedSince!, $0.session.id) < ($1.queuedSince!, $1.session.id) }.map(\.session.id)
    return planned + rest
  }

  /// The session's queued start, as the live plan sees it.
  func liveStart(_ e: Entry) -> LivePlan.Start? {
    e.queuedSince.map { LivePlan.Start(session: e.session.id, since: $0, rank: liveRank(e) ?? 0, jumped: e.jumpedAt) }
  }

  var livePriority: LivePriority { LivePriority(entries: config.livePriority) }

  /// The session's `livePriority` rank, or nil while sbd hasn't read its
  /// repository. A session that isn't work in a repository ranks 0.
  func liveRank(_ e: Entry) -> Int? {
    let priority = livePriority
    guard !priority.entries.isEmpty, e.session.kind == .work else { return 0 }
    let checkout = checkout(e.session)
    // `repository` starts the lookup that `repositoryRead` waits for, so it runs first.
    let name = checkout.flatMap { repository($0, of: e.session) }
    guard repositoryRead(e.session, checkout: checkout) else { return nil }
    return priority.rank(of: name)
  }

  /// The `livePriority` entry that ranks the session, or nil.
  func livePriorityEntry(_ e: Entry) -> String? {
    let priority = livePriority
    guard !priority.entries.isEmpty, e.session.kind == .work else { return nil }
    return priority.entry(of: repository(of: e.session))
  }

  /// The sessions of the site that sbd may stop to free a slot, in the order to stop them. A session whose
  /// host sbd can't read has no `.running` state, so it is never one of them.
  private func stoppable(onHost host: String?, now: Int64) -> [String] {
    let lastOpened = entries.values.filter { $0.lastOpened > 0 }
      .max { ($0.lastOpened, $0.session.id) < ($1.lastOpened, $1.session.id) }?.session.id
    let running = entries.values.compactMap { e -> StopPolicy.Claude? in
      guard e.session.host == host, case .running(let pid) = claudeState(e.session.id) else { return nil }
      var c = stopInput(e, jobs: jobCount(e.session.id, pid), now: now)
      c.rank = liveRank(e)
      c.lastViewed = e.lastViewed
      c.openedLast = e.session.id == lastOpened
      return c
    }
    return stopPolicy.capOrder(running, now: now)
  }

  /// Records that the user opened the session now, and starts a stopped one
  /// ahead of every queued start. It moves `lastOpened` to this session before
  /// it launches, so the session opened before it loses its protection, and
  /// this launch may stop it to make room. It refuses a session that can't
  /// start before it records anything. A paused or reclaimed session only records the view, and so does one that
  /// pauses when its turn ends.
  /// On a hogli site whose link is not connected, sbd can't read claude's state, so the start queues until the box
  /// runs and the reconcile reads the site. On a per-session box, the open starts a stopped box whatever the host's
  /// `autoStart` says, and starts a box creation that stopped again.
  /// With `keepsQueue`, an open of a session whose start is already queued changes nothing, so the start keeps its
  /// place and the live plan stops no other session for it.
  func openSession(_ id: String, keepsQueue: Bool = false) throws {
    if keepsQueue, entries[id]?.queuedSince != nil { return }
    // A reclaimed session restores only when something asks for claude, because a restore can take minutes.
    let startHeld = entries[id].map { $0.session.startHold != nil || $0.session.pendingPause != nil } == true
    let stopped = claudeState(id) == .stopped && !startHeld
    let held = claudeState(id) == .unknown && !startHeld && boxHoldsStart(id)
    if stopped { _ = try requireStartable(id) }
    if held, let refusal = beingDeletedRefusal(id) { throw refusal }
    let now = nowMs()
    entries[id]?.lastViewed = now
    entries[id]?.lastOpened = now
    guard stopped || held else { return }
    entries[id]?.jumpedAt = now
    if held {
      if let key = entries[id]?.session.siteKey, case .box = key {
        userAsksForBox(key)
        restartBoxCreation(id)
      }
      queueStart(id, trigger: .open)
    } else {
      try launch(id, prompt: nil, trigger: .open)
    }
  }

  /// Why the live plan leaves out the queued start.
  private func unplannedReason(_ e: Entry, now: Int64) -> String {
    switch claudeState(e.session.id) {
    case .starting: "its claude is starting"
    case .stopped where waitsToRetry(e, now: now):
      "the last start on its host was not sent or got no answer, so sbd tries again later"
    default: "sbd can't read its host yet"
    }
  }

  /// Sets the cap when the request names `cap`, removes it when the request says `unlimited`, and returns the
  /// status. A new cap is saved in config.json and holds at once.
  func liveRequest(_ args: JSON) throws -> JSON {
    if args["unlimited"]?.bool == true {
      guard args["cap"] == nil else { throw APIError("give either a cap or unlimited, not both") }
      try saveSetting("liveCap", .null)
      liveCap = nil
      logLine("the live cap is off")
    } else if let value = args["cap"] {
      guard let cap = value.int, cap >= 1 else { throw APIError("the live cap is a whole number of at least 1") }
      try saveSetting("liveCap", .number(Double(cap)))
      liveCap = cap
      logLine("the live cap is \(cap)")
    }
    let now = nowMs()
    func live(_ host: String?) -> [LiveStatus.LiveSession] {
      liveEntries(onHost: host).map { e in
        var s = LiveStatus.LiveSession(
          session: e.session.id, name: e.session.name, pid: claudePid(e.session.id),
          state: evaluate(e.session, e.facts, now: now).state)
        s.priority = livePriorityEntry(e)
        if e.facts.exiting { s.stopping = true }
        return s
      }.sorted { ($0.name, $0.session) < ($1.name, $1.session) }
    }
    func queued(_ host: String?) -> [LiveStatus.QueuedStart] {
      let plan = livePlan(onHost: host, now: now)
      return queuedOrder(onHost: host, planned: plan.order).map { id in
        let e = entries[id]!
        var s = LiveStatus.QueuedStart(session: id, name: e.session.name, since: e.queuedSince!)
        s.priority = livePriorityEntry(e)
        s.reason = plan.waits[id] ?? unplannedReason(e, now: now)
        return s
      }
    }
    var status = LiveStatus(cap: liveCap, live: live(nil), queued: queued(nil))
    status.priority = livePriority.entries
    let hosts = Set(entries.values.compactMap(\.session.host)).sorted()
    if !hosts.isEmpty {
      status.hosts = hosts.map {
        HostLive(host: $0, cap: liveCap(onHost: $0), live: live($0), queued: queued($0))
      }
    }
    return try JSON(encoding: status)
  }

}
