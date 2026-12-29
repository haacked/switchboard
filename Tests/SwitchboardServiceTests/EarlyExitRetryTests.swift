import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// claude can exit before it gets a waiting message. The tick then starts claude again for the message, and waits longer
/// after each such exit (#1146, #1175).
@Suite(.timeLimit(.minutes(1))) struct EarlyExitRetryTests {
  fileprivate static let message = "go on"

  /// A stopped session s1 with a waiting message. Its last claude launched at `launch` and never reported a
  /// SessionStart. `prompt` is that launch's own prompt.
  private func strand(
    launch: Int64 = nowMs() - 60_000, resumed: Bool = false, prompt: String? = nil
  ) throws -> SaveBench {
    let b = try SaveBench()
    try b.add(b.work())
    try b.service.queue.sync {
      // Only a resume can get a Code Mode refusal.
      if resumed { b.service.record("s1", "resumed", ["trigger": .string(LaunchTrigger.send.rawValue)]) }
      try b.service.queueMessage("s1", Self.message, by: .you)
      b.service.entries["s1"]?.facts.lastLaunch = launch
      b.service.entries["s1"]?.facts.lastLaunchPrompt = prompt
    }
    exit(b.service)
    return b
  }

  private func entry(_ service: Service) throws -> Service.Entry {
    try #require(service.queue.sync { service.entries["s1"] })
  }

  private func count(_ service: Service, _ kinds: String...) throws -> Int {
    try service.queue.sync { try service.store.events(session: "s1", kinds: kinds).count }
  }

  /// Ends the claude that the last launch started. It drops the pane, because the stub tmux can't restart a dead one.
  private func exit(_ service: Service) {
    service.queue.sync { service.mac.snapshot.panes[service.paneName("s1", .claude)] = nil }
  }

  /// Moves the last failure back by its delay, because the clock is global to the test process.
  private func endDelay(_ service: Service) {
    service.queue.sync {
      guard let delay = service.entries["s1"]?.relaunchFailure?.delayMs else { return }
      service.entries["s1"]?.relaunchFailure?.at -= delay
    }
  }

  // MARK: The tick

  /// The tick records `running` for a claude that sends no hook. It keeps the delay then, so the delay grows after
  /// that claude's exit too.
  @Test func theTickStartsClaudeAgainAfterEachEarlyExit() throws {
    let b = try strand()
    let service = b.service
    try withSleepingChild { child in
      let pid = Int(child.processIdentifier)
      for (launches, delay) in [(0, Int64(10_000)), (1, 20_000), (2, 40_000)] {
        try b.tick()
        #expect(try count(service, "started") == launches)
        #expect(try entry(service).relaunchFailure?.delayMs == delay)

        endDelay(service)
        try b.tick()
        try #require(
          try count(service, "started") == launches + 1, "sbd launched nothing after the delay of \(delay) ms")
        #expect(try entry(service).pending.map(\.text) == [Self.message])

        service.queue.sync {
          service.mac.snapshot.panes[service.paneName("s1", .claude)] = live(pid)
          service.mac.snapshot.claudePids["s1"] = pid
          service.entries["s1"]?.unreportedSince = nowMs() - Service.unreportedMs - 1
        }
        try b.tick()
        try #require(try count(service, "running") == launches + 1, "the tick never saw the claude run")
        #expect(try entry(service).relaunchFailure?.delayMs == delay)

        service.queue.sync {
          service.mac.snapshot.claudePids["s1"] = nil
          service.entries["s1"]?.facts.lastLaunch = nowMs() - 5_000
        }
        exit(service)
      }
    }
  }

  /// claude may have read the prompt of the launch that exited early.
  @Test func aRetryLeavesOutTheLaunchsOwnPrompt() throws {
    let b = try strand(prompt: "the launch's prompt")

    try b.tick()
    endDelay(b.service)
    try b.tick()

    let launches = try b.events("s1", ["started"])
    try #require(launches.count == 1)
    #expect(launches[0].data["prompt"]?.string == nil)
    #expect(try entry(b.service).pending.map(\.text) == [Self.message])
  }

  /// Loads a new service on a log that holds a launch, a message that waits, and then `later`.
  private func restart(_ b: SaveBench, later: [(String, JSON)] = []) throws -> Service {
    try b.add(b.work())
    let log: [(String, JSON)] =
      [
        ("started", ["trigger": .string(LaunchTrigger.send.rawValue)]),
        Self.queuedSent(Self.message),
      ] + later
    for (i, (kind, data)) in log.enumerated() {
      _ = try b.service.store.append(Event(session: "s1", t: nowMs() - 60_000 + Int64(i), kind: kind, data: data))
    }
    let service = try Service(home: b.home, sbPath: "/usr/bin/true")
    try onLargeStack { try service.load() }
    service.queue.sync {}
    return service
  }

  @Test func aRestartRetriesAMessageThatWaits() throws {
    let b = try SaveBench()
    let service = try restart(b)
    try #require(try entry(service).pending.map(\.text) == [Self.message])

    try service.tickKeepingPanes()
    #expect(try count(service, "started") == 1)
    endDelay(service)
    try service.tickKeepingPanes()

    #expect(try count(service, "started") == 2, "sbd never launched after the restart")
    #expect(try entry(service).pending.map(\.text) == [Self.message])
  }

  /// claude may have the message already.
  @Test func aRestartDoesNotRetryAMessageWhosePasteStarted() throws {
    let b = try SaveBench()
    let service = try restart(b, later: [("pasting", ["text": .string(Self.message)])])

    for _ in 0..<3 {
      try service.tickKeepingPanes()
      endDelay(service)
    }

    #expect(try count(service, "started") == 1)
    #expect(try entry(service).pending.isEmpty)
    #expect(try count(service, "delivery_unknown") == 1)
  }

  fileprivate static func queuedSent(_ text: String) -> (String, JSON) {
    ("sent", ["text": .string(text), "delivery": .string(Delivery.queued.rawValue), "by": "you"])
  }

  /// claude's exit at a startup screen that the user has to act on.
  enum ScreenExit: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case trust = "the trust dialog"
    case servers = "the servers dialog"
    case unread = "a screen that sbd can't read"

    /// What sbd stores for the exit.
    var events: [(String, JSON)] {
      switch self {
      case .trust: [("trust_closed", [:])]
      case .servers: [("servers_closed", [:])]
      case .unread: [(SessionFacts.startupScreenEvent, ["known": false]), ("exited", [:])]
      }
    }

    /// Runs on the state queue.
    func record(_ service: Service) {
      for (kind, data) in events { service.record("s1", kind, data) }
    }
  }

  /// When the user sent a second message to a claude that exited at a startup screen.
  enum LaterSend: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case none = "no later message"
    case afterTheExit = "a message after sbd recorded the exit at the screen"
    case afterTheStop = "a message between a stop of claude and the record of its exit at the screen"

    func log(_ exit: ScreenExit) -> [(String, JSON)] {
      switch self {
      case .none: exit.events
      case .afterTheExit: exit.events + [EarlyExitRetryTests.queuedSent("new")]
      case .afterTheStop:
        exit.events.dropLast() + [("stopped", [:]), EarlyExitRetryTests.queuedSent("new")] + exit.events.suffix(1)
      }
    }
  }

  /// The log alone tells a message that waited at the screen from one that the user sent after claude's end.
  @Test(arguments: ScreenExit.allCases, LaterSend.allCases)
  func aRestartRetriesOnlyAMessageSentAfterAnExitAtAStartupScreen(_ exit: ScreenExit, _ send: LaterSend) throws {
    let b = try SaveBench()
    let service = try restart(b, later: send.log(exit))
    let sentLater = send != .none

    try service.tickKeepingPanes()
    endDelay(service)
    try service.tickKeepingPanes()

    #expect(try count(service, "started") == (sentLater ? 2 : 1))
    #expect(try entry(service).pending.map(\.text) == [Self.message] + (sentLater ? ["new"] : []))
  }

  /// The start of s2 stays queued, so each new start of s1 queues behind it.
  @Test func aQueuedStartThatFailsWaitsForItsDelay() throws {
    let b = try strand()
    try b.add(b.work("s2"))
    try writeStub("\(b.home.path)/tmux-stub", "echo down >&2; exit 1")
    try onQueue(b.service) {
      b.service.liveCap = 1
      b.service.entries["s1"]?.resumeLaunch = .wait
      b.service.queueStart("s1", trigger: .wait)
      b.service.queueStart("s2", trigger: .wait)
      b.service.runQueuedStarts(now: nowMs())
    }
    try #require(try entry(b.service).queuedSince == nil)
    try #require(b.service.queue.sync { b.service.entries["s2"]?.queuedSince } != nil)
    let failure = try #require(try entry(b.service).relaunchFailure)
    let due = failure.at + failure.delayMs

    try onQueue(b.service) { b.service.relaunchIfDue("s1", now: due - 1) }
    #expect(try count(b.service, "start-queued") == 1, "sbd queued the start again before its delay ended")

    try onQueue(b.service) { b.service.relaunchIfDue("s1", now: due) }
    #expect(try count(b.service, "start-queued") == 2)
  }

  /// A start of s1 that the live cap queued and that tmux then refuses.
  enum FailedQueuedStart: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case sendAfterEarlyExit = "a send after an exit before SessionStart"
    case sendAfterTrustExit = "a send after an exit at the trust dialog"
    case sendAfterServersExit = "a send after an exit at the servers dialog"
    case sendAfterScreenExit = "a send after an exit at a startup screen that sbd can't read"
    case sendBeforeTheTickSawTheScreenExit = "a send after such an exit that no tick has recorded"
    case sendBeforeTheTrustCardOpened = "a send after an exit at the trust dialog, before sbd recorded the dialog"
    case sendBeforeTheServersCardOpened = "a send after an exit at the servers dialog, before sbd recorded the dialog"
    case sendAfterStart = "a send after a claude that had started"
    case urgentSend = "a send whose start ran before sbd queued its message"
    case keptTrigger = "a message whose retry already has a trigger"
    case codeModeRetry = "a Code Mode retry with no message"
    case open = "an open with no message"

    /// The trigger of the launch that the tick makes once the delay ends, or nil when the tick starts nothing.
    var retried: LaunchTrigger? {
      switch self {
      case .sendAfterEarlyExit, .sendAfterTrustExit, .sendAfterServersExit, .sendAfterScreenExit,
        .sendBeforeTheTickSawTheScreenExit, .sendBeforeTheTrustCardOpened, .sendBeforeTheServersCardOpened,
        .sendAfterStart, .urgentSend:
        .pending
      case .keptTrigger: .merge
      case .codeModeRetry: .send
      case .open: nil
      }
    }

    /// Runs on the state queue. `tick` is when the tick that runs the queued starts began.
    func run(_ service: Service, tick: Int64) throws {
      let launch = service.entries["s1"]?.facts.lastLaunch
      func sendBehindS2() throws {
        // The queued start of s2 leaves no room, so the start of s1 queues.
        service.queueStart("s2", trigger: .wait)
        _ = try service.deliver("s1", "new", by: .you, trigger: .send)
      }
      switch self {
      case .sendAfterEarlyExit:
        try sendBehindS2()
      case .sendAfterTrustExit:
        ScreenExit.trust.record(service)
        try sendBehindS2()
      case .sendAfterServersExit:
        ScreenExit.servers.record(service)
        try sendBehindS2()
      case .sendAfterScreenExit:
        ScreenExit.unread.record(service)
        try sendBehindS2()
      case .sendBeforeTheTickSawTheScreenExit:
        service.record("s1", SessionFacts.startupScreenEvent, ["known": false])
        try sendBehindS2()
      case .sendBeforeTheTrustCardOpened, .sendBeforeTheServersCardOpened:
        try sendBehindS2()
        // The tick captured the screen before claude exited, and applies the capture after the send.
        let dialog = self == .sendBeforeTheTrustCardOpened ? "trust_dialog" : "servers_dialog"
        service.record("s1", dialog, ["launch": .number(Double(launch ?? 0))])
        let card = try #require(service.entries["s1"]?.facts.startupDialogCard)
        service.closeStartupDialog(card)
      case .sendAfterStart:
        service.entries["s1"]?.facts.lastStart = launch
        try sendBehindS2()
      case .urgentSend:
        service.entries["s1"]?.facts.lastStart = launch
        service.entries["s1"]?.pending = []
        // The start of a session that the user opened runs at once, inside `deliver`.
        service.queueStart("s2", trigger: .wait)
        service.entries["s1"]?.jumpedAt = tick
        _ = try service.deliver("s1", "new", by: .you, trigger: .send)
        return
      case .keptTrigger:
        service.entries["s1"]?.resumeLaunch = .merge
        service.queueStart("s1", trigger: .wait)
      case .codeModeRetry:
        service.record(
          "s1", "code_mode_refused", ["cause": "off", "launch": .number(Double(launch ?? 0)), "retry": true])
        service.entries["s1"]?.pending = []
        service.queueStart("s1", trigger: .send)
      case .open:
        service.entries["s1"]?.pending = []
        service.queueStart("s1", trigger: .open)
      }
      service.runQueuedStarts(now: tick)
    }
  }

  @Test(arguments: FailedQueuedStart.allCases)
  func aQueuedStartThatFailsWaitsItsWholeDelay(_ start: FailedQueuedStart) throws {
    let b = try strand(resumed: start == .codeModeRetry)
    try b.add(b.work("s2"))
    try writeStub("\(b.home.path)/tmux-stub", "echo down >&2; exit 1")
    let began = nowMs()

    // An earlier start of the same tick took longer than the first delay.
    try onQueue(b.service) { try start.run(b.service, tick: began - 2 * Service.relaunchRetryMs) }

    let first = try #require(try entry(b.service).relaunchFailure, "the failed start left no delay")
    #expect(first.at >= began, "the delay began before the start failed")
    // The tick that supervises the stopped session runs later than the failed start.
    note(b.service, at: first.at + 1_000)
    let e = try entry(b.service)
    let failure = try #require(e.relaunchFailure)
    #expect(e.queuedSince == nil)
    #expect(failure.at == first.at)
    #expect(failure.error == first.error)
    #expect(Service.relaunchTrigger(e, now: failure.at + failure.delayMs - 1) == nil)
    #expect(Service.relaunchTrigger(e, now: failure.at + failure.delayMs) == start.retried)

    guard start.retried != nil else { return }
    try onQueue(b.service) { b.service.relaunchIfDue("s1", now: failure.at + failure.delayMs) }
    #expect(try entry(b.service).relaunchFailure?.delayMs == 2 * Service.relaunchRetryMs)
  }

  /// A claude that sbd stopped at a dialog's card, on a host that answers no read when the message arrives. The send
  /// can't close the card then, so the tick closes it after the `sent` event.
  @Test(arguments: [ScreenExit.trust, .servers], [false, true])
  func aCardThatClosesAfterTheSendHoldsOnlyAMessageSentBeforeTheStop(_ exit: ScreenExit, sentFirst: Bool) throws {
    let b = try strand()
    try onQueue(b.service) {
      let service = b.service
      service.entries["s1"]?.pending = []
      let launch = Double(service.entries["s1"]?.facts.lastLaunch ?? 0)
      service.record("s1", exit == .trust ? "trust_dialog" : "servers_dialog", ["launch": .number(launch)])
      if sentFirst { try service.queueMessage("s1", "new", by: .you) }
      service.record("s1", "stopped", ["reason": "test"])
      if !sentFirst { try service.queueMessage("s1", "new", by: .you) }
      service.closeStartupDialog(try #require(service.entries["s1"]?.facts.startupDialogCard))
    }

    note(b.service, at: nowMs())

    #expect(try isNoted(b.service) == !sentFirst)
  }

  /// What `settleExitedLaunch` finds when a send or a start calls it.
  enum Settled: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case stoppedWithNoEnd = "a stopped claude whose end sbd has not recorded"
    case stoppedWithAnEnd = "a stopped claude whose end sbd recorded"
    case neverLaunched = "a session that sbd never launched"
    case running = "a claude that runs"

    var ends: Int {
      switch self {
      case .stoppedWithNoEnd: 1
      case .stoppedWithAnEnd, .neverLaunched, .running: 0
      }
    }
  }

  /// The exit then comes before the `sent` event of the message that the caller queues.
  @Test(arguments: Settled.allCases)
  func aSendRecordsTheEndOfAStoppedClaudeOnce(_ settled: Settled) throws {
    let b = try strand()
    try withSleepingChild { child in
      let pid = Int(child.processIdentifier)
      b.service.queue.sync {
        let service = b.service
        switch settled {
        case .stoppedWithNoEnd: break
        case .stoppedWithAnEnd: service.record("s1", "exited")
        case .neverLaunched: service.entries["s1"]?.facts.lastLaunch = nil
        case .running:
          service.mac.snapshot.panes[service.paneName("s1", .claude)] = live(pid)
          service.mac.snapshot.claudePids["s1"] = pid
        }
        for _ in 0..<2 { service.settleExitedLaunch("s1") }
      }
    }

    #expect(try count(b.service, SessionFacts.launchEndedEvent) == settled.ends)
    #expect(try count(b.service, "exited") == (settled == .stoppedWithAnEnd ? 1 : 0))
  }

  /// The tick reads the dead pane after it supervises the session, so the retry must wait for that read. No tick reads
  /// the pane of a launch older than the window, so the retry reads that one itself.
  @Test(arguments: [Int64(6_000), CodeModeRefusal.windowMs + 1_000])
  func aFinalCodeModeRefusalThatTheTickHasNotReadStopsTheRetry(_ age: Int64) throws {
    let b = try strand(launch: nowMs() - age, resumed: true)
    try writeStub("\(b.home.path)/tmux-stub", DeadPane.capture(DeadPane.finalRefusal))

    for _ in 0..<3 {
      try b.tick()
      endDelay(b.service)
    }

    #expect(try entry(b.service).facts.codeModeRefusal == .managed)
    #expect(try count(b.service, "started", "resumed") == 1)
    #expect(try entry(b.service).relaunchFailure == nil)
  }

  // MARK: noteEarlyExit

  private func note(_ service: Service, at now: Int64) {
    service.queue.sync { service.noteEarlyExit("s1", now: now) }
  }

  private func isNoted(_ service: Service) throws -> Bool {
    let e = try entry(service)
    return e.relaunchFailure != nil || e.resumeLaunch != nil
  }

  @Test func eachEarlyExitDoublesTheDelayUpToFiveMinutes() throws {
    var now = nowMs()
    let b = try strand(launch: now)
    var delays: [Int64] = []

    for launches in 1...7 {
      now += 5_000
      note(b.service, at: now)
      let failure = try #require(try entry(b.service).relaunchFailure)
      #expect(failure.at == now)
      delays.append(failure.delayMs / 1000)

      now += failure.delayMs
      try onQueue(b.service) { [now] in b.service.relaunchIfDue("s1", now: now - 1) }
      #expect(try count(b.service, "started") == launches - 1)
      try onQueue(b.service) { [now] in b.service.relaunchIfDue("s1", now: now) }
      #expect(try count(b.service, "started") == launches)

      exit(b.service)
      b.service.queue.sync { [now] in b.service.entries["s1"]?.facts.lastLaunch = now }
    }

    #expect(delays == [10, 20, 40, 80, 160, 300, 300])
  }

  /// A start failed, and then another start ran a claude that exited early. `back` is how far the clock went back
  /// between the two.
  @Test(arguments: [Int64(0), 3_600_000])
  func aFailureFromBeforeTheLaunchDoesNotStandForItsEarlyExit(back: Int64) throws {
    let b = try strand()
    let failed = nowMs()
    let launch = failed + 1_000 - back
    b.service.queue.sync {
      b.service.noteFailedRelaunch("s1", APIError("down"), now: failed)
      b.service.entries["s1"]?.facts.lastLaunch = launch
    }

    note(b.service, at: launch + 5_000)

    let failure = try #require(try entry(b.service).relaunchFailure)
    #expect(failure.at == launch + 5_000)
    #expect(failure.error != "down")
  }

  @Test func aSecondTickBeforeTheRetryLeavesTheDelayAsItWas() throws {
    let b = try strand()
    let now = nowMs()
    note(b.service, at: now)

    note(b.service, at: now + 1_000)

    let failure = try #require(try entry(b.service).relaunchFailure)
    #expect(failure.at == now)
    #expect(failure.delayMs == Service.relaunchRetryMs)
  }

  /// A retry that something else asked for keeps its trigger and gets no delay.
  @Test func aRetryThatIsAlreadyDueKeepsItsTrigger() throws {
    let b = try strand()
    b.service.queue.sync { b.service.entries["s1"]?.resumeLaunch = .merge }

    note(b.service, at: nowMs())

    let e = try entry(b.service)
    #expect(e.resumeLaunch == .merge)
    #expect(e.relaunchFailure == nil)
  }

  /// The delay stays until claude gets the message, because claude can still exit before that.
  @Test func aSessionStartEndsTheRetriesAndKeepsTheDelay() throws {
    let b = try strand()
    let service = b.service
    let now = nowMs()
    note(service, at: now)
    try onQueue(service) { service.relaunchIfDue("s1", now: now + Service.relaunchRetryMs) }
    try #require(try count(service, "started") == 1)
    try withSleepingChild { child in
      let pid = Int(child.processIdentifier)
      service.queue.sync {
        service.mac.snapshot.panes[service.paneName("s1", .claude)] = live(pid)
        service.mac.snapshot.claudePids["s1"] = pid
      }
      try reportStart(service)

      #expect(try entry(service).resumeLaunch == nil)
      for _ in 0..<2 { try service.tickKeepingPanes() }

      let e = try entry(service)
      #expect(e.resumeLaunch == nil)
      #expect(e.relaunchFailure?.delayMs == Service.relaunchRetryMs)
      #expect(try count(service, "started") == 1)
    }
  }

  // MARK: An exit after SessionStart

  /// How far a claude gets before it exits without the waiting message.
  enum LateExit: String, Sendable, CustomTestStringConvertible {
    case afterStart = "after its SessionStart"
    case duringPaste = "while sbd pastes the message, so tmux refuses the paste"
    case afterSecondStart = "after a second SessionStart that came while the message waited for its paste"
    case beforeStart = "before its SessionStart"

    var reportsStart: Bool { self != .beforeStart }
  }

  private func reportStart(_ service: Service) throws {
    let start: JSON = ["hook_event_name": "SessionStart", "session_id": "c-s1", "source": "resume"]
    _ = try onQueue(service) { try service.hook(["session": "s1", "payload": start])?.answer }
  }

  /// Runs the claude of the last launch until it exits. The launch then counts as 5 s old.
  private func run(_ service: Service, until end: LateExit) throws {
    service.queue.sync {
      let launch = nowMs() - 5_000
      service.entries["s1"]?.facts.lastLaunch = launch
      // The SessionStart of an earlier claude is newer than this launch, and it would count as this claude's.
      if !end.reportsStart { service.entries["s1"]?.facts.lastStart = launch - 1 }
    }
    if end.reportsStart { try reportStart(service) }
    switch end {
    case .afterStart, .beforeStart: break
    case .duringPaste:
      try onQueue(service) {
        // The hook's read of the panes finds none, so the pane is set in the block that needs it.
        service.mac.snapshot.panes[service.paneName("s1", .claude)] = live(4242)
        let message = try #require(service.entries["s1"]?.pending.first)
        service.entries["s1"]?.pending.removeFirst()
        _ = try #require(service.startPaste("s1", message))
        service.noteFailedPaste("s1", message)
      }
    case .afterSecondStart:
      let message = try onQueue(service) {
        let message = try #require(service.entries["s1"]?.pending.first)
        service.entries["s1"]?.pending.removeFirst()
        service.entries["s1"]?.pastesOpen += 1
        return message
      }
      try reportStart(service)
      exit(service)
      try onQueue(service) {
        #expect(service.startPaste("s1", message) == nil)
        service.entries["s1"]?.pastesOpen -= 1
      }
    }
    exit(service)
    #expect(try entry(service).facts.startedSinceLaunch == end.reportsStart)
  }

  /// A session whose claude started and then exited while the message waited. The next tick starts claude at once.
  private func strandStarted() throws -> SaveBench {
    let b = try strand()
    b.service.queue.sync { b.service.entries["s1"]?.facts.lastStart = nowMs() - 50_000 }
    try b.tick()
    try #require(try count(b.service, "started", "resumed") == 1, "sbd didn't start claude at once")
    return b
  }

  @Test(
    arguments: [
      [.afterStart], [.duringPaste], [.afterSecondStart], [.beforeStart, .afterStart], [.afterStart, .beforeStart],
    ] as [[LateExit]])
  func eachExitWithoutTheMessageDoublesTheDelay(_ exits: [LateExit]) throws {
    let b = try strandStarted()
    let service = b.service

    for (i, delay) in [Int64(10_000), 20_000, 40_000, 80_000, 160_000, 300_000, 300_000].enumerated() {
      let end = exits[i % exits.count]
      try run(service, until: end)
      try b.tick()
      #expect(try entry(service).resumeLaunch == (end.reportsStart ? nil : .pending))
      let failure = try #require(try entry(service).relaunchFailure, "exit \(i + 1) set no delay")
      #expect(failure.delayMs == delay)
      try b.tick()
      #expect(try entry(service).relaunchFailure?.at == failure.at)
      #expect(try count(service, "started", "resumed") == i + 1, "sbd started claude before the delay ended")

      endDelay(service)
      try b.tick()
      try #require(try count(service, "started", "resumed") == i + 2)
      #expect(try entry(service).pending.map(\.text) == [Self.message])
    }
  }

  /// A claude that got its message works, so its exit is no failed start.
  @Test func aDeliveredMessageEndsTheDelay() throws {
    let b = try strandStarted()
    let service = b.service
    try run(service, until: .afterStart)
    try b.tick()
    endDelay(service)
    try b.tick()
    try #require(try count(service, "started", "resumed") == 2)
    try writeStub("\(b.home.path)/tmux-stub", "exit 0")
    try reportStart(service)
    try onQueue(service) {
      service.mac.snapshot.panes[service.paneName("s1", .claude)] = live(4242)
      let message = try #require(service.entries["s1"]?.pending.first)
      service.entries["s1"]?.pending.removeFirst()
      try service.queueMessage("s1", "next", by: .you)
      _ = try #require(service.startPaste("s1", message))
      service.notePasted("s1", message, pastedAt: nowMs())
      #expect(service.entries["s1"]?.relaunchFailure == nil)
      service.entries["s1"]?.facts.lastLaunch = nowMs() - 5_000
    }
    exit(service)

    try b.tick()

    #expect(try entry(service).relaunchFailure == nil)
    #expect(try count(service, "started", "resumed") == 3, "sbd didn't start claude at once for the next message")
  }

  /// tmux can return from a paste after that claude exited and sbd started the next one for another message.
  @Test func aPasteIntoAnEarlierClaudeKeepsTheDelayOfTheNextOne() throws {
    let b = try strandStarted()
    let service = b.service
    try reportStart(service)
    let message = try onQueue(service) {
      service.mac.snapshot.panes[service.paneName("s1", .claude)] = live(4242)
      let message = try #require(service.entries["s1"]?.pending.first)
      service.entries["s1"]?.pending.removeFirst()
      service.entries["s1"]?.pastesOpen += 1
      _ = try #require(service.startPaste("s1", message))
      try service.queueMessage("s1", "next", by: .you)
      service.entries["s1"]?.facts.lastLaunch = nowMs() - 5_000
      return message
    }
    exit(service)
    try b.tick()
    endDelay(service)
    try b.tick()
    try #require(try count(service, "started", "resumed") == 2)
    service.queue.sync { service.entries["s1"]?.facts.lastLaunch = nowMs() - 5_000 }
    try reportStart(service)

    service.queue.sync {
      service.notePasted("s1", message, pastedAt: nowMs())
      service.entries["s1"]?.pastesOpen -= 1
    }
    exit(service)
    for _ in 0..<2 { try b.tick() }

    #expect(try entry(service).relaunchFailure?.delayMs == 2 * Service.relaunchRetryMs)
    #expect(try count(service, "started", "resumed") == 2, "sbd started claude before the delay ended")
    #expect(try entry(service).pending.map(\.text) == ["next"])
  }

  /// The user can open the session before tmux returns from the paste into the claude that exited.
  @Test func aLatePasteOfTheOnlyMessageEndsTheDelay() throws {
    let b = try strandStarted()
    let service = b.service
    try run(service, until: .afterStart)
    try b.tick()
    endDelay(service)
    try b.tick()
    try #require(try count(service, "started", "resumed") == 2)
    let message = try onQueue(service) {
      service.mac.snapshot.panes[service.paneName("s1", .claude)] = live(4242)
      let message = try #require(service.entries["s1"]?.pending.first)
      service.entries["s1"]?.pending.removeFirst()
      service.entries["s1"]?.pastesOpen += 1
      _ = try #require(service.startPaste("s1", message))
      return message
    }
    exit(service)
    try onQueue(service) { try service.launch("s1", prompt: nil, trigger: .open) }
    try reportStart(service)
    try #require(try entry(service).relaunchFailure != nil)

    service.queue.sync { service.notePasted("s1", message, pastedAt: nowMs()) }

    #expect(try entry(service).relaunchFailure == nil)
  }

  @Test(arguments: [(Int64(4_999), false), (5_000, true)])
  func anExitCountsFiveSecondsAfterTheLaunch(_ row: (age: Int64, noted: Bool)) throws {
    let launch = nowMs()
    let b = try strand(launch: launch)

    note(b.service, at: launch + row.age)

    #expect(try isNoted(b.service) == row.noted)
  }

  /// What the dead pane of a resume holds when the tick supervises the session, and whether a tick still reads it.
  enum DeadPane: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case unreadInWindow = "a final refusal that a later tick reads"
    case finalPastWindow = "a final refusal that no tick reads"
    case fixablePastWindow = "a refusal that Code Mode can fix and that no tick reads"
    case plainPastWindow = "no refusal, in a pane that no tick reads"
    case unreadablePastWindow = "a pane that no tick reads and tmux can't capture"
    case captureFailedInWindow = "a pane that the tick could not capture"

    static let finalRefusal =
      "This session was started in Code Mode (experimental), which your organization's settings don't allow, "
      + "so it can't be resumed."
    static let fixableRefusal = "This session was started in Code Mode (experimental). Turn it on to resume it."

    /// A tmux whose `capture-pane` prints `screen` above the line that tmux writes when claude exits.
    static func capture(_ screen: String) -> String {
      """
      case "$*" in *capture-pane*) cat <<'END'
      \(screen)

      \(Service.stoppedPaneMessage)
      END
      esac
      """
    }

    var tmux: String {
      switch self {
      case .unreadInWindow, .finalPastWindow: Self.capture(Self.finalRefusal)
      case .fixablePastWindow: Self.capture(Self.fixableRefusal)
      case .plainPastWindow, .captureFailedInWindow: Self.capture("claude: command not found")
      case .unreadablePastWindow: "case \"$*\" in *capture-pane*) echo down >&2; exit 1;; esac"
      }
    }

    /// The age of the launch when the tick supervises the session.
    var age: Int64 {
      switch self {
      case .unreadInWindow, .captureFailedInWindow: 6_000
      default: CodeModeRefusal.windowMs
      }
    }

    var noted: Bool {
      switch self {
      case .plainPastWindow, .unreadablePastWindow, .captureFailedInWindow: true
      case .unreadInWindow, .finalPastWindow, .fixablePastWindow: false
      }
    }

    var refusal: CodeModeRefusal? { self == .finalPastWindow ? .managed : nil }
    var retry: LaunchTrigger? { self == .fixablePastWindow ? .send : nil }
  }

  /// A capture that fails counts as a read of that launch, so the exit counts and the retry is one launch.
  @Test(arguments: DeadPane.allCases)
  func anEarlyExitOfAResumeCountsOnceSbdReadItsDeadPane(_ pane: DeadPane) throws {
    let launch = nowMs()
    let b = try strand(launch: launch, resumed: true)
    try writeStub("\(b.home.path)/tmux-stub", pane.tmux)
    if pane == .captureFailedInWindow {
      b.service.queue.sync { b.service.noteDeadScreen("s1", launch: launch, .failure(APIError("down"))) }
    }

    note(b.service, at: launch + pane.age)

    let e = try entry(b.service)
    #expect(try isNoted(b.service) == pane.noted)
    #expect(e.facts.codeModeRefusal == pane.refusal)
    #expect(e.facts.codeModeRetry == pane.retry)
  }

  /// What keeps an exit from counting as an early exit. Each case breaks one condition.
  enum Hold: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case trust = "claude exited at the trust dialog"
    case servers = "claude exited at the servers dialog"
    case account = "claude exited at the account dialog"
    case unreadScreen = "claude exited at a startup screen that sbd can't read"
    case unreadScreenOpen = "sbd has not recorded claude's exit at a startup screen that it can't read"
    case refused = "claude refused the resume, and Code Mode can't fix that"
    case refusedOnce = "claude refused the resume, and Code Mode can fix that"
    case unread = "sbd has not read the dead pane of a resume"
    case paused = "the session is paused"
    case pausePending = "the session pauses when its turn ends"
    case reclaimed = "the session is reclaimed"
    case queued = "the start waits for the live cap"
    case emptyQueue = "no message waits"
    case started = "claude reported its SessionStart"
    case pasteFailed = "the paste of the message failed, so the agent may have it"
    case pasteFailureNotStored = "the paste of the message failed, and the store refused the event"
    case pasteFailedBeforeAnother = "the paste of the message failed, and that of another message succeeded"
    case pasteFailedBeforeACopy = "the paste of the message failed, and that of a copy succeeded"
    case pasteFailedAcrossLaunch = "a paste that began before the launch failed during it"
    case pasteUnknown = "sbd can't tell whether the paste of a copy arrived"
    case pasteRuns = "a paste still runs"

    /// The trigger of the launch that is due without an early exit.
    var due: LaunchTrigger? {
      switch self {
      case .refusedOnce: .send
      case .started: .pending
      default: nil
      }
    }

    /// Runs on the state queue.
    func prepare(_ service: Service, launch: Int64) {
      func refuse(_ cause: CodeModeRefusal, retry: Bool) {
        service.record(
          "s1", "code_mode_refused",
          ["cause": .string(cause.rawValue), "launch": .number(Double(launch)), "retry": .bool(retry)])
      }
      func log(_ kinds: String..., text: String = EarlyExitRetryTests.message) {
        for kind in kinds { service.record("s1", kind, ["text": .string(text)]) }
      }
      switch self {
      case .trust: ScreenExit.trust.record(service)
      case .servers: ScreenExit.servers.record(service)
      case .account: service.record("s1", "account_closed")
      case .unreadScreen: ScreenExit.unread.record(service)
      case .unreadScreenOpen: service.record("s1", SessionFacts.startupScreenEvent, ["known": false])
      case .refused: refuse(.managed, retry: false)
      case .refusedOnce: refuse(.off, retry: true)
      case .unread: break
      case .paused: service.entries["s1"]?.session.pause = Pause(by: .you, since: 1)
      case .pausePending:
        service.entries["s1"]?.session.atTurnEnd = Box(.pause(Pause(by: .you, since: 1), requested: 1))
      case .reclaimed:
        service.entries["s1"]?.session.reclaim = Box(
          Reclaim(state: .reclaimed, at: 1, repository: "acme/widgets", paths: ["build"]))
      case .queued: service.entries["s1"]?.queuedSince = launch
      case .emptyQueue: service.entries["s1"]?.pending = []
      case .started: service.entries["s1"]?.facts.lastStart = launch + 1
      case .pasteFailed: log("pasting", "requeued")
      case .pasteFailureNotStored: log("pasting")
      case .pasteFailedBeforeAnother:
        log("pasting", "requeued")
        log("pasting", "delivered", text: "other")
      case .pasteFailedBeforeACopy: log("pasting", "requeued", "pasting", "delivered")
      case .pasteFailedAcrossLaunch: log("requeued")
      case .pasteUnknown: log("pasting", "delivery_unknown")
      case .pasteRuns: service.entries["s1"]?.pastesOpen = 1
      }
    }
  }

  @Test(arguments: Hold.allCases)
  func anExitThatIsNotEarlyAddsNoRetryAndNoDelay(_ hold: Hold) throws {
    let launch = nowMs() - 60_000
    let b = try strand(launch: launch, resumed: [.unread, .refused, .refusedOnce].contains(hold))
    let before = try count(b.service, "started", "resumed")
    b.service.queue.sync { hold.prepare(b.service, launch: launch) }

    note(b.service, at: launch + 5_000)

    #expect(try !isNoted(b.service))
    try onQueue(b.service) { b.service.relaunchIfDue("s1", now: launch + 5_000) }
    let launches = try b.events("s1", ["started", "resumed"]).dropFirst(before)
    #expect(launches.map { $0.data["trigger"]?.string } == (hold.due.map { [$0.rawValue] } ?? []))
  }

  /// The log can't show then that no paste began.
  @Test func aLogThatSbdCannotReadStopsTheRetry() throws {
    let launch = nowMs() - 60_000
    let b = try strand(launch: launch)
    try changeSchema(b.home, "ALTER TABLE events RENAME COLUMN data TO payload")

    note(b.service, at: launch + 5_000)

    #expect(try !isNoted(b.service))
  }

  /// `back` is how far the clock went back between the paste and the launch.
  @Test(arguments: [Int64(0), 3_600_000])
  func aPasteDuringAnEarlierLaunchDoesNotStopTheRetry(back: Int64) throws {
    let b = try strand()
    let launch = nowMs() - back
    b.service.queue.sync {
      for kind in ["pasting", "requeued"] { b.service.record("s1", kind, ["text": .string(Self.message)]) }
      b.service.record("s1", "started")
      b.service.entries["s1"]?.facts.lastLaunch = launch
    }

    note(b.service, at: launch + 5_000)

    #expect(try isNoted(b.service))
  }

  /// A start can run claude and still report an error, which keeps the trigger. A resume of a paused session sets its
  /// trigger while the old agent still runs, so a paste into that agent must keep it.
  @Test(arguments: [LaunchTrigger.pending, .resume])
  func aPasteDropsOnlyTheTriggerOfTheTick(_ trigger: LaunchTrigger) throws {
    let b = try strand()
    b.service.showLivePane("s1")
    try onQueue(b.service) {
      b.service.entries["s1"]?.resumeLaunch = trigger
      let message = try #require(b.service.entries["s1"]?.pending.first)
      b.service.entries["s1"]?.pending = []
      _ = try #require(b.service.startPaste("s1", message))
      b.service.noteFailedPaste("s1", message)
    }

    note(b.service, at: nowMs())

    let e = try entry(b.service)
    #expect(e.resumeLaunch == (trigger == .pending ? nil : trigger))
    #expect(e.relaunchFailure == nil)
    #expect(e.pending.map(\.text) == [Self.message])
  }

  /// A paste that was due while claude ran can start after sbd read that claude stopped. tmux would refuse it.
  @Test func aPasteIntoAStoppedPaneDoesNotStopTheRetry() throws {
    let b = try strand()
    let started = b.service.queue.sync { () -> Bool? in
      guard let message = b.service.entries["s1"]?.pending.removeFirst() else { return nil }
      return b.service.startPaste("s1", message) != nil
    }

    #expect(started == false)
    #expect(try count(b.service, "pasting", "requeued") == 0)
    #expect(try entry(b.service).pending.map(\.text) == [Self.message])
    note(b.service, at: nowMs())
    #expect(try isNoted(b.service))
  }

  /// What holds a paste that `deliverPending` let start.
  enum PasteHold: String, CaseIterable, Sendable {
    case stoppedPane, pause, removal
  }

  /// A send that the store rolled back leaves a message without its `sent` event. A hold of the paste must not put that
  /// message in the queue, where the tick would start the agent for it.
  @Test(arguments: PasteHold.allCases, [true, false])
  func aHeldPasteKeepsOnlyAMessageWhoseSentEventTheLogHolds(_ hold: PasteHold, stored: Bool) throws {
    let b = try strand()
    let started = try onQueue(b.service) { () -> Bool in
      b.service.entries["s1"]?.pending = []
      switch hold {
      case .stoppedPane: break
      case .pause: b.service.entries["s1"]?.session.pause = Pause(by: .you, since: 1)
      case .removal:
        b.service.entries["s1"]?.session.removal = Removal(
          requested: 1, notBefore: 1, worktree: false, branch: false, remoteBranch: false, resolve: [], prompts: nil)
      }
      if hold != .stoppedPane { b.service.mac.snapshot.panes[b.service.paneName("s1", .claude)] = live(4242) }
      let sent =
        stored
        ? try b.service.recordSent("s1", "next", .pasted, by: .you, from: nil)
        : Event(session: "s1", t: 1, kind: "sent", data: ["text": "next"])
      return b.service.startPaste("s1", Service.QueuedMessage(text: "next", sent: sent)) != nil
    }

    #expect(!started)
    #expect(try count(b.service, "pasting", "requeued") == 0)
    #expect(try entry(b.service).pending.map(\.text) == (stored ? ["next"] : []))
  }

  /// The paste worker finds no prompt box in the dead pane and holds the message before `startPaste` runs.
  @Test(arguments: [true, false])
  func aPasteWithNoPromptBoxKeepsOnlyAMessageWhoseSentEventTheLogHolds(stored: Bool) throws {
    let b = try strand()
    try onQueue(b.service) {
      b.service.entries["s1"]?.pending = []
      let sent =
        stored
        ? try b.service.recordSent("s1", "next", .pasted, by: .you, from: nil)
        : Event(session: "s1", t: 1, kind: "sent", data: ["text": "next"])
      b.service.paste("s1", Service.QueuedMessage(text: "next", sent: sent))
    }

    b.service.pasteQueue.sync {}
    #expect(try entry(b.service).pending.map(\.text) == (stored ? ["next"] : []))
    #expect(try entry(b.service).heldText == (stored ? "next" : nil))
    #expect(try count(b.service, "pasting", "requeued") == 0)
  }

  /// The agent dies in the middle of a turn, or at its prompt before a first turn. A send before the tick records the
  /// exit ahead of the message and of the next agent's start, so that agent takes over no turn (#1205).
  @Test(arguments: [Agent.claude, .codex], [true, false])
  func aSendRightAfterACrashEndsTheOldTurn(_ agent: Agent, _ inTurn: Bool) throws {
    let b = try SaveBench()
    var session = b.work()
    session.agent = agent
    if agent == .codex {
      // A folder with this name counts as a Codex account without an entry in `codexHomes`.
      session.claudeConfigDir = "\(b.home.path)/.codex"
      try FileManager.default.createDirectory(atPath: "\(b.home.path)/.codex", withIntermediateDirectories: true)
    }
    try b.add(session)
    b.service.queue.sync {
      b.service.record("s1", "started")
      b.service.record("s1", inTurn ? "SessionStart" : "running")
      if inTurn { b.service.record("s1", "UserPromptSubmit", ["prompt": "go"]) }
      b.service.entries["s1"]?.facts.lastLaunch = nowMs() - 60_000
    }
    try #require(try entry(b.service).facts.turnRunning == inTurn)

    let launches = try b.launches()

    let response = b.service.handleOnLargeStack(Request(op: "send", args: ["session": "s1", "text": "next"]))

    try #require(response.ok, "\(response.error ?? "")")
    #expect(try b.launches() == launches + 1)
    #expect(try b.events("s1", ["exited", "sent", "started"]).map(\.kind) == ["started", "exited", "sent", "started"])
    let facts = try entry(b.service).facts
    #expect(!facts.turnRunning)
    #expect(!facts.live)
    #expect(try entry(b.service).pending.isEmpty)
  }

  /// The paste began before the launch, and the store refuses the event of its failure.
  @Test func aFailedPasteThatTheStoreRefusesStopsTheRetry() throws {
    let b = try strand()
    try onQueue(b.service) {
      let message = try #require(b.service.entries["s1"]?.pending.first)
      b.service.entries["s1"]?.pending = []
      b.service.record("s1", "pasting", ["text": .string(Self.message)])
      b.service.record("s1", "started")
      b.service.entries["s1"]?.facts.lastLaunch = nowMs() - 60_000
      try changeSchema(
        b.home,
        "CREATE TRIGGER refuse_requeued BEFORE INSERT ON events WHEN NEW.kind = 'requeued' "
          + "BEGIN SELECT RAISE(ABORT, 'refused by the test'); END")
      b.service.noteFailedPaste("s1", message)
    }
    try #require(try count(b.service, "requeued") == 0)

    note(b.service, at: nowMs())

    #expect(try !isNoted(b.service))
  }

  /// No tick reads this launch's pane, so the exit counts only once the host answers the read.
  @Test func aHostThatDoesNotAnswerTheReadDoesNotCountTheExit() throws {
    let launch = nowMs() - CodeModeRefusal.windowMs - 60_000
    let b = try strand(launch: launch, resumed: true)
    b.service.queue.sync {
      b.service.entries["s1"]?.session.host = "mini"
      b.service.noteDeadScreen("s1", launch: launch, .failure(HostUnread(hostName: "mini", why: "the link dropped")))
    }

    note(b.service, at: launch + CodeModeRefusal.windowMs)
    #expect(try !isNoted(b.service))

    b.service.queue.sync { b.service.noteDeadScreen("s1", launch: launch, .success("claude: command not found")) }
    note(b.service, at: launch + CodeModeRefusal.windowMs)
    #expect(try isNoted(b.service))
  }
}
