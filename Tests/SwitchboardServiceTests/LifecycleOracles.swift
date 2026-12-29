import Foundation

@testable import SwitchboardCore
@testable import SwitchboardService

/// A message that carries a token, and what its sender heard.
struct SimMessage {
  enum Reply {
    case accepted, refused
    /// sbd died before it answered.
    case unknown
    /// The message of a wait or a pause. sbd accepts it when it stores the `sent` event, when it closes the wait, or
    /// when the resume that sends the pause's message says so.
    case deferred
  }
  let token: String
  let session: String
  var reply: Reply
  /// When its sender began to ask.
  let began = Clock.now()
  /// When its sender heard that sbd accepted it.
  private(set) var acceptedAt: Int64?

  mutating func accept(at t: Int64) {
    reply = .accepted
    acceptedAt = t
  }
}

/// What the user's own requests say about a pause.
enum SimPause { case yes, no, unknown }

struct LifecycleViolation: Equatable, Hashable, CustomStringConvertible, Sendable {
  enum Property: String, Sendable, CaseIterable {
    case lost = "an accepted message is lost"
    case twice = "a message was received twice"
    case stuck = "nothing will start claude for a queued message"
    case restart = "a restart changes the state"
  }
  let property: Property
  let session: String
  /// Nil when the violation is about the session.
  let token: String?
  let detail: String

  var description: String { "\(session) \(token ?? "") \(property.rawValue): \(detail)" }

  static func same(_ a: LifecycleViolation, _ b: LifecycleViolation) -> Bool {
    a.property == b.property && a.session == b.session && a.token == b.token
  }
}

/// What in the world, and not in sbd, keeps a queued message from starting claude.
enum LifecycleExcuse: String, CaseIterable, Sendable {
  /// `Session.messageHold`: a pause holds the queue.
  case paused
  /// docs/sessions.md: sbd never pastes over a draft, a dialog, or a menu.
  case screen
  /// Claudes that only the user can move fill the live cap, so the start waits for a slot.
  case fullCap
  /// `SessionFacts.startupExitHoldsLaunch`: claude ended at a screen that only the user clears.
  case startupExit
  /// docs/waits-and-notes.md, line 9: "It leaves the start to you when claude exited at the trust, MCP servers, or
  /// account dialog". sbd read the trust dialog, and claude ended before the next check, a second after sbd first read
  /// the prompt box. So sbd can't know that claude got past the dialog.
  case trustExit
  /// `Service.superviseSites`: "A failed setup waits for the next request or the next connection." So a message that
  /// the user sends to the host later ends the excuse, unless the setup that its request tried failed too.
  case hostSetup
  /// `Service.noteEarlyExit`: a paste began in the latest launch, and claude ended before its SessionStart.
  case paste

  /// `message` is the queued message's text, and `newest` is when the session's newest message was sent. `showsPause`
  /// says whether sbd tells the user that the session is paused. It can only take the excuse of a pause away.
  /// `exitedAtTrust` does the same for an exit at the trust dialog, by the rule of `LifecycleRun.tellsTrustExit`.
  /// `reportedUnreadable` says that sbd reported a screen that it can't read for the last launch, and read none since.
  /// `setupFailed` says that the setup of the session's host failed and that the session shows why. `waiting` holds the
  /// tokens that sbd still queues or left to the user.
  static func of(
    _ message: String, pause: SimPause, showsPause: Bool, exitedAtTrust: Bool = false, reportedUnreadable: Bool = false,
    setupFailed: Bool = false, history: SimHistory, live: SimClaude?, newest: Int64, capIsStuck: Bool,
    waiting: Set<String>
  ) -> LifecycleExcuse? {
    if pause != .no, showsPause { return .paused }
    if setupFailed { return .hostSetup }
    if let live {
      // sbd waits for an empty box. The text of a message that sbd took for delivered is no reason to wait.
      let left = MessageToken.all(in: live.box)
      let holds =
        live.screen != .box || live.box.contains(LifecycleRun.draft) || live.box.contains(message)
        || (!left.isEmpty && waiting.isSuperset(of: left))
      return holds ? .screen : nil
    }
    if capIsStuck { return .fullCap }
    guard let last = history.launches.last, last.ended != nil, !last.reported else { return nil }
    // Until sbd reads the end, no message counts as sent after it.
    if let seen = last.endSeen, newest > seen { return nil }
    // docs/waits-and-notes.md, line 9: "or at a startup screen that sbd had reported as one it can't read". A blank
    // screen after that report changes nothing.
    if last.endScreen == .trust || last.endScreen == .unknown || (reportedUnreadable && last.endScreen == .blank) {
      return .startupExit
    }
    if last.trustRead, last.ended! - (last.boxRead ?? .max) <= 1000, exitedAtTrust { return .trustExit }
    return last.pasteBegan ? .paste : nil
  }
}

extension LifecycleRun {
  /// Ends every run the same way, whatever its seed, and returns one violation for each property and token.
  func finish() -> [LifecycleViolation] {
    world.faults.stop()
    // Most queues are empty once the run settles, so the replay is also compared here.
    var found: [LifecycleViolation] = []
    let add = { [self] (violations: [LifecycleViolation]) in
      for v in violations where !found.contains(where: { LifecycleViolation.same($0, v) }) {
        found.append(v)
        // The ending goes on and can repair what caused the violation.
        evidence[v] = LifecycleEvidence(self)
      }
    }
    add(sessions.flatMap { checkReplay($0, settled: false) })
    settle()
    add(check())
    restart()
    settle()
    add(check())
    return found
  }

  /// Ends the faults, lets every claude work as it should, and moves time on until nothing changes. A trust dialog
  /// and a screen that sbd can't read stay, because only the user clears them.
  func settle() {
    world.faults.stop()
    world.link.restore()
    world.nextScreen = [:]
    for id in sessions {
      deliverHooks(of: id)
      guard let claude = world.claude(id) else { continue }
      if claude.screen == .blank { claude.screen = .box }
      claude.box = claude.box.replacingOccurrences(of: Self.draft, with: "")
    }
    world.pace = ClaudePace()
    defer { world.pace = nil }
    let ticked = ticksByItself
    ticksByItself = false
    defer { ticksByItself = ticked }
    // sbd stops an idle claude that keeps the live cap full after 900 seconds. That is its longest delay.
    let longestDelay = 900.0
    var quiet = 0.0
    var stride = 1.0
    for _ in 0..<60 where sim.harnessErrors.isEmpty {
      let before = signature()
      tick()
      advance(seconds: stride)
      tick()
      quiet = signature() == before ? quiet + stride : 0
      stride = min(stride * 2, 310)
      if quiet > longestDelay + 2 * stride { return }
    }
    if sim.harnessErrors.isEmpty { sim.fail("the run did not settle: \(signature())") }
  }

  private func signature() -> [String] {
    sessions.map { id in
      let history = world.history[id] ?? SimHistory()
      let claude = world.claude(id)
      let state = claude.map { "\($0.screen) \($0.reported) \($0.inTurn) \($0.entered) \($0.box)" } ?? "none"
      return "\(id) launches \(history.launches.count) received \(history.received.count) claude \(state) "
        + "queue \(queued(id))"
    } + ["host connected \(world.link.isUp) read \(hostIsRead) unsettled \(unsettled)"]
  }

  /// The sessions with a paste whose outcome sbd still has to find out.
  private var unsettled: [String] {
    guard let service else { return [] }
    return service.queue.sync {
      sessions.filter { service.unsettled[$0] != nil || service.entries[$0]?.awaitsPasteOutcome == true }
    }
  }

  /// The texts of the messages that sbd holds for the session.
  func queued(_ id: String) -> [String] {
    guard let service else { return [] }
    return service.queue.sync { service.entries[id]?.pending.map(\.text) ?? [] }
  }

  func check() -> [LifecycleViolation] {
    if service == nil { sim.fail("no sbd runs at the check") }
    guard sim.harnessErrors.isEmpty else { return [] }
    return sessions.flatMap { id in checkMessages(id) + checkQueue(id) + checkReplay(id, settled: true) }
  }

  private func checkMessages(_ id: String) -> [LifecycleViolation] {
    let history = world.history[id] ?? SimHistory()
    let log = events(id)
    let accepted = accepted(log)
    let given = leftToTheUser(log)
    let queued = Set(self.queued(id).flatMap(MessageToken.all))
    let claude = world.claude(id)
    let unsubmitted = Set(claude?.unsubmitted ?? [])
    let held = Set(claude?.awaitsTheUser ?? [])
    let stoppedForPause = self.stoppedForPause(log)
    return messages.values.filter { $0.session == id }.sorted { $0.token < $1.token }.flatMap {
      m -> [LifecycleViolation] in
      let times = history.received.count { $0 == m.token }
      let edited = world.hosted.contains(id) ? history.receivedEdited.count { $0 == m.token } : 0
      // docs/sessions.md, on a session on a host: "If you change the text before you press Enter, `sbd` pastes the
      // original message too."
      let waitsAgain = queued.contains(m.token) || unsubmitted.contains(m.token)
      if edited > 0, times - edited + (waitsAgain ? 1 : 0) <= 1 {
        count("text that the user changed")
        return []
      }
      if times > 1 {
        return [LifecycleViolation(property: .twice, session: id, token: m.token, detail: "received \(times) times")]
      }
      if times == 1, waitsAgain {
        return [LifecycleViolation(property: .twice, session: id, token: m.token, detail: "received, and sent again")]
      }
      guard accepted(m), times == 0, !queued.contains(m.token), !held.contains(m.token), !given.contains(m.token) else {
        return []
      }
      if doneKeepsWait(of: m) {
        count("wait that a done session keeps")
        return []
      }
      // No doc covers a user who clears the box between sbd's paste and its Enter. sbd can't see that clear.
      if history.cleared.contains(m.token) {
        count("text that the user cleared before its Enter")
        return []
      }
      if let launch = history.unreadPrompt(m.token, stoppedForPause: stoppedForPause) {
        if documentedLosses.insert(m.token).inserted {
          count("documented loss at \(launch.endScreen.map(\.rawValue) ?? "no screen")")
        }
        return []
      }
      let last = history.launches.lastIndex { $0.unsubmitted.contains(m.token) }
      return [
        LifecycleViolation(
          property: .lost, session: id, token: m.token,
          detail: (unsubmitted.contains(m.token)
            ? "claude has it and never submits it"
            : last.map {
              "claude \($0 + 1) had it and \(history.launches[$0].stopped ? "was stopped" : "ended") "
                + (history.launches[$0].reported ? "before it submitted it" : "before its SessionStart")
            } ?? "no claude had it") + shown(id))
      ]
    }
  }

  /// The pids of the claudes that a pause stopped while sbd could read their screens. docs/sessions.md says of the
  /// others "a pause that stops claude there doesn't hold that prompt for the resume", also when sbd has not read the
  /// screen again since it reported it.
  private func stoppedForPause(_ log: [Event]) -> Set<Int> {
    var isUnread = false
    var pids: Set<Int> = []
    for event in log {
      switch event.kind {
      case "started", "resumed": isUnread = false
      case "startup_screen": isUnread = event.data["known"]?.bool == false
      case "stopped" where event.data["reason"]?.string == "paused" && !isUnread:
        if let pid = event.data["pid"]?.int { pids.insert(pid) }
      default: break
      }
    }
    return pids
  }

  /// Tells whether sbd accepted a message. The doc comment of `Service.resolve` says that sbd "Sends the message of a
  /// `resume` wait, then removes the wait", so a wait that is closed owes its message too.
  private func accepted(_ log: [Event]) -> (SimMessage) -> Bool {
    let owed = Set(
      log.filter { $0.kind == "sent" || $0.kind == "wait-resolved" }.flatMap { MessageToken.all(in: $0.data.text) })
    return { $0.reply == .accepted || ($0.reply == .deferred && owed.contains($0.token)) }
  }

  /// Whether the message's wait is still open in a session that is done. The doc comment of `Service.waitHolders` says
  /// "A session marked done keeps its waits, and they don't resume it." A start of the wait that failed can leave a
  /// `sent` event.
  private func doneKeepsWait(of message: SimMessage) -> Bool {
    guard let service else { return false }
    return service.queue.sync {
      guard let session = service.entries[message.session]?.session, session.done else { return false }
      return session.waits?.contains { $0.note == message.token } == true
    }
  }

  /// The tokens of the messages that sbd left to the user. docs/sessions.md allows that only after a restart, and only
  /// for a message whose paste had started without an outcome in the log. On a host, "If `sbd` restarts before the
  /// host's first answer", it also comes only from a paste without an outcome.
  private func leftToTheUser(_ log: [Event]) -> Set<String> {
    var pasting: [String: Int64] = [:]
    var left: Set<String> = []
    for event in log {
      for token in MessageToken.all(in: event.data.text) {
        if event.kind == "pasting" { pasting[token] = event.t }
        if event.kind == "requeued" || event.kind == "delivered" { pasting[token] = nil }
        guard event.kind == "delivery_unknown", let began = pasting[token] else { continue }
        if restartTimes.contains(where: { began <= $0 && $0 <= event.t }) { left.insert(token) }
      }
    }
    return left
  }

  /// What the user sees of the session, for the report only.
  private func shown(_ id: String) -> String {
    guard let summary = self.summary(id) else { return "" }
    return "; shown as \(summary.state.rawValue): \(summary.reason)"
  }

  private func summary(_ id: String) -> SessionSummary? {
    service.map { service in service.queue.sync { service.summary(id) } }
  }

  /// Whether the setup of the session's host failed, the session says so, and no request has asked for the host since.
  private func setupFailed(_ id: String) -> Bool {
    guard world.hosted.contains(id), let error = service?.sites.site(LifecycleWorld.hostKey)?.setupError
    else { return false }
    let isAsked = messages.values.contains {
      $0.reply == .accepted && world.hosted.contains($0.session) && $0.began > world.link.setupTried
    }
    return !isAsked && summary(id)?.reason == error
  }

  private func checkQueue(_ id: String) -> [LifecycleViolation] {
    let queued = self.queued(id)
    guard !queued.isEmpty else { return [] }
    let site = world.computer(of: id)
    let blocked = site.claudes.count { $0.screen != .box }
    let newest = newestSend(id, queued: queued)
    let waiting = leftToTheUser(events(id)).union(queued.flatMap(MessageToken.all))
    return queued.flatMap { text -> [LifecycleViolation] in
      let excuse = LifecycleExcuse.of(
        text, pause: paused[id] ?? .no, showsPause: showsPause(id),
        exitedAtTrust: exitedAtTrust(id), reportedUnreadable: reportedUnreadable(id), setupFailed: setupFailed(id),
        history: world.history[id] ?? SimHistory(), live: world.claude(id),
        newest: newest, capIsStuck: liveCap.map { blocked >= $0 } ?? false,
        waiting: waiting)
      count("queue \(excuse?.rawValue ?? "stuck")")
      guard excuse == nil else { return [] }
      let detail =
        world.claude(id).map {
          $0.box.isEmpty ? "claude's prompt box is empty" : "sbd left other text in the prompt box"
        }
        ?? "no claude runs"
      return [
        LifecycleViolation(
          property: .stuck, session: id, token: MessageToken.all(in: text).first, detail: detail + shown(id))
      ]
    }
  }

  private func showsPause(_ id: String) -> Bool {
    guard let service else { return false }
    return service.queue.sync { service.entries[id]?.session.pause != nil }
  }

  private func exitedAtTrust(_ id: String) -> Bool {
    guard let service, let summary = summary(id) else { return false }
    let isKnown = service.queue.sync { service.entries[id]?.facts.exitedAtTrust == true }
    return Self.tellsTrustExit(state: summary.state, reason: summary.reason, isKnown: isKnown)
  }

  /// An open session has to show the exit, because a message that waits without a reason is stuck. A session marked done
  /// shows only that.
  static func tellsTrustExit(state: AttentionState, reason: String, isKnown: Bool) -> Bool {
    isKnown && (state == .done || reason.hasPrefix("claude exited at the folder trust prompt"))
  }

  private func reportedUnreadable(_ id: String) -> Bool {
    let last = events(id).last { ["started", "resumed", "startup_screen"].contains($0.kind) }
    return last?.kind == "startup_screen" && last?.data["known"]?.bool == false
  }

  /// When the session's newest message was sent. A repeat of an earlier message doesn't count, because it doesn't end
  /// the hold of `SessionFacts.startupExitHoldsLaunch`. A message that sbd accepted or queued and whose `sent` event is
  /// missing counts too, so a lost event excuses nothing. The prompt of a launch came before the last claude's end,
  /// and a resume that starts claude with one records no `sent` event.
  func newestSend(_ id: String, queued: [String]) -> Int64 {
    var seen: Set<String> = []
    var times: [Int64] = []
    for event in events(id) where event.kind == "sent" {
      let tokens = MessageToken.all(in: event.data.text)
      let isNew = tokens.isEmpty ? event.data["resends"] == nil : !seen.isSuperset(of: tokens)
      seen.formUnion(tokens)
      if isNew { times.append(event.t) }
    }
    seen.formUnion((world.history[id]?.launches ?? []).flatMap(\.prompt))
    times += messages.values.filter { $0.session == id && !seen.contains($0.token) }.compactMap(\.acceptedAt)
    if !seen.isSuperset(of: queued.flatMap(MessageToken.all)) { times.append(.max) }
    return times.max() ?? 0
  }

  /// Compares sbd's state with the replay of its log. A refused write leaves an event only in memory on purpose, so
  /// after one only the outcomes count.
  private func checkReplay(_ id: String, settled: Bool) -> [LifecycleViolation] {
    guard world.faults.refused.isEmpty, let service else { return [] }
    do {
      return try service.queue.sync {
        guard let live = service.entries[id], let stored = try service.store.sessions().first(where: { $0.id == id })
        else { return [LifecycleViolation(property: .restart, session: id, token: nil, detail: "the session is gone")] }
        // The log of a paste that has not ended has no outcome yet.
        guard live.pastesOpen == 0 else {
          return settled
            ? [LifecycleViolation(property: .restart, session: id, token: nil, detail: "a paste never ends")] : []
        }
        count("replay")
        if !live.pending.isEmpty { count("replay with a queue") }
        if live.session.waits?.isEmpty == false { count("replay with a wait") }
        if live.session.pause != nil { count("replay with a pause") }
        if live.session.pause == nil, paused[id] ?? .no != .no {
          count("no pause where the user's requests left \(paused[id]!), pending \(live.session.pendingPause != nil)")
        }
        // A paste without an outcome has no event, so the replay lists its message apart from the queue.
        let open = live.pending.filter(\.awaitsPasteOutcome).map(\.text) + (service.unsettled[id] ?? []).map(\.text)
        let waiting = live.pending.filter { !$0.awaitsPasteOutcome }
        let replay = SessionReplay.replaying(try service.store.events(session: id), session: stored)
        let differences = [
          settled && !open.isEmpty ? "\(LifecycleViolation.openPaste) \(open)" : nil,
          Self.difference(
            "queue", waiting.map { "\($0.sent?.id ?? 0) \($0.text)" },
            replay.pending.map { "\($0.sent ?? 0) \($0.text)" }),
          Self.difference("messages of an open paste", open, replay.uncertain.map(\.text)),
          Self.difference("waits", live.session.waits?.map(\.id) ?? [], stored.waits?.map(\.id) ?? []),
          Self.difference("pause", live.session.pause, stored.pause),
          Self.difference("done", live.session.done, stored.done),
        ].compactMap { $0 }
        return differences.map { LifecycleViolation(property: .restart, session: id, token: nil, detail: $0) }
      }
    } catch {
      sim.fail("can't replay \(id): \(error)")
      return []
    }
  }

  private func count(_ what: String) { tally[what, default: 0] += 1 }

  private static func difference<T: Equatable>(_ name: String, _ live: T, _ replayed: T) -> String? {
    live == replayed ? nil : "\(name): \(live) live, \(replayed) replayed"
  }
}

/// Why a violation happened, in words that stay the same when steps that it doesn't need go away.
struct CausalPattern: Hashable, Sendable, CustomStringConvertible {
  var property: LifecycleViolation.Property
  /// What the check found, without names and numbers.
  var finding: String
  /// The last events of the message in the world and in sbd's log, oldest first.
  var last: [String]
  /// What the faults did, each once.
  var effects: Set<String>

  var description: String {
    "\(property.rawValue): \(finding); after \(last.joined(separator: ", ")); "
      + (effects.isEmpty ? "no fault" : effects.sorted().joined(separator: " + "))
  }

  /// Whether `other` shows the same failure with the same causes or fewer.
  func covers(_ other: CausalPattern) -> Bool {
    property == other.property && finding == other.finding && last == other.last
      && effects.isSuperset(of: other.effects)
  }
}

extension LifecycleRun {
  func pattern(_ v: LifecycleViolation) -> CausalPattern {
    let finding = v.detail.prefix { !":;[".contains($0) }.split(separator: " ").filter { Int($0) == nil }
    let token = v.token ?? MessageToken.all(in: v.detail).first
    return CausalPattern(
      property: v.property, finding: finding.joined(separator: " "),
      last: Array((token.map { life(of: $0, in: v.session) } ?? []).suffix(3)), effects: Set(world.faults.effects))
  }

  /// What the world and sbd did with the message, by time. claude's own hooks are left out, because the world already
  /// says what claude did.
  private func life(of token: String, in session: String) -> [String] {
    let world = (world.history[session]?.trace ?? []).filter { $0.line.contains(token) }
      .map { ($0.t, String($0.line.prefix { $0 != " " })) }
    let log = events(session).filter { $0.kind.first?.isLowercase == true && $0.data.text.contains(token) }
      .map { ($0.t, $0.kind) }
    return (world + log).enumerated().sorted { ($0.element.0, $0.offset) < ($1.element.0, $1.offset) }
      .map(\.element.1)
  }

  /// How far the plan's steps got, before the ending helps every message along. The keys name the place of the
  /// session.
  func reach(of plan: LifecyclePlan) -> [String: Int] {
    var reach: [String: Int] = [:]
    for id in sessions {
      let place = world.hosted.contains(id) ? "host" : "local"
      let history = world.history[id] ?? SimHistory()
      let sent = Set(events(id).filter { $0.kind == "sent" }.flatMap { MessageToken.all(in: $0.data.text) })
      let mine = messages.values.filter { $0.session == id }
      let accepted = mine.filter(accepted(events(id)))
      let waits = plan.steps.filter { step in
        if case .waitUntil = step.action { return "s\(step.session)" == id }
        return false
      }
      let counts = [
        "accepted": accepted.count, "received": accepted.count { history.received.contains($0.token) },
        "launches": history.launches.count, "pastes": history.launches.map(\.pasted.count).reduce(0, +),
        "restarts with a queue": restartsWithQueue[id] ?? 0, "waits": waits.count,
        "waits that fired": waits.count { sent.contains(MessageToken.text($0.token)) },
      ]
      for (name, count) in counts { reach["\(place) \(name)", default: 0] += count }
    }
    for step in plan.steps {
      guard let kind = step.fault?.kind else { continue }
      let place = plan.hosted.contains(step.session) ? "host" : "local"
      reach["\(place) \(kind.rawValue) drawn", default: 0] += 1
      if world.faults.struck.contains(step.token) { reach["\(place) \(kind.rawValue) fired", default: 0] += 1 }
    }
    return reach
  }
}

/// What one plan led to.
struct LifecycleOutcome: Sendable {
  var plan: LifecyclePlan
  var violations: [LifecycleViolation]
  /// The pattern of each violation.
  var patterns: [CausalPattern]
  var evidence: [LifecycleEvidence]
  var harnessErrors: [String]
  var refused: [String]
  /// What the faults did.
  var effects: [String]
  /// The commands to the host whose answer a fault took.
  var missed: [String]
  var restarts: Int
  var documentedLosses: Int
  /// How often the checks met each state and each excuse.
  var tally: [String: Int]
  var reach: [String: Int]
  var traces: [[String]]

  var failures: [LifecycleFailure] {
    violations.indices.map {
      LifecycleFailure(
        plan: plan, violation: violations[$0], pattern: patterns[$0], known: evidence[$0].known(violations[$0]))
    }
  }

  /// The plan, what failed, and what happened, for a person to read.
  var report: String {
    ([plan.description] + failures.map { "VIOLATION \($0.violation)\n\($0.verdict)" }
      + harnessErrors.map { "HARNESS \($0)" }
      + ["what the faults did: \(effects)", "documented losses: \(documentedLosses)"]
      + traces.enumerated().map { i, lines in "s\(i + 1):\n    " + lines.joined(separator: "\n    ") })
      .joined(separator: "\n")
  }

  static func of(_ plan: LifecyclePlan) throws -> LifecycleOutcome {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim, sessions: plan.sessions, hosted: plan.hosted, liveCap: plan.liveCap)
      defer { run.close() }
      run.world.pace = plan.pace
      run.ticksByItself = plan.pace != nil
      run.perform(plan.steps)
      let reach = run.reach(of: plan)
      let violations = run.finish()
      return LifecycleOutcome(
        plan: plan, violations: violations, patterns: violations.map(run.pattern),
        evidence: violations.map { run.evidence[$0]! }, harnessErrors: sim.harnessErrors,
        refused: run.world.faults.refused, effects: run.world.faults.effects,
        missed: run.world.faults.missed,
        restarts: run.restarts, documentedLosses: run.documentedLosses.count, tally: run.tally,
        reach: reach, traces: run.sessions.map(run.trace))
    }
  }
}
