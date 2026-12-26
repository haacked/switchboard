import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// claude can exit before its SessionStart while a message waits. The tick then starts claude again for the message,
/// and waits longer after each such exit (#1146).
@Suite(.timeLimit(.minutes(1))) struct EarlyExitRetryTests {
  private static let message = "go on"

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

  /// sbd records `running` for a claude that sends no hook, and the delay grows after its exit too.
  @Test func theTickStartsClaudeAgainAfterEachEarlyExit() throws {
    let b = try strand()

    for (launches, delay) in [(0, Int64(10_000)), (1, 20_000), (2, 40_000)] {
      try b.tick()
      #expect(try count(b.service, "started") == launches)
      #expect(try entry(b.service).relaunchFailure?.delayMs == delay)

      endDelay(b.service)
      try b.tick()
      try #require(
        try count(b.service, "started") == launches + 1, "sbd launched nothing after the delay of \(delay) ms")
      #expect(try entry(b.service).pending.map(\.text) == [Self.message])

      b.service.queue.sync {
        b.service.record("s1", "running")
        b.service.entries["s1"]?.facts.lastLaunch = nowMs() - 5_000
      }
      exit(b.service)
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
  private func restart(_ b: SaveBench, later: [String] = []) throws -> Service {
    try b.add(b.work())
    let text: JSON = .string(Self.message)
    let log: [(String, JSON)] =
      [
        ("started", ["trigger": .string(LaunchTrigger.send.rawValue)]),
        ("sent", ["text": text, "delivery": .string(Delivery.queued.rawValue), "by": "you"]),
      ] + later.map { ($0, ["text": text]) }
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
    let service = try restart(b, later: ["pasting"])

    for _ in 0..<3 {
      try service.tickKeepingPanes()
      endDelay(service)
    }

    #expect(try count(service, "started") == 1)
    #expect(try entry(service).pending.isEmpty)
    #expect(try count(service, "delivery_unknown") == 1)
  }

  /// The start of s2 stays queued, so each new start of s1 queues behind it.
  @Test func aQueuedStartThatFailsWaitsForItsDelay() throws {
    let b = try strand()
    try b.add(b.work("s2"))
    try writeStub("\(b.home.path)/tmux-stub", "echo down >&2; exit 1")
    let now = nowMs()
    try onQueue(b.service) {
      b.service.liveCap = 1
      b.service.entries["s1"]?.resumeLaunch = .wait
      b.service.queueStart("s1", trigger: .wait)
      b.service.queueStart("s2", trigger: .wait)
      b.service.runQueuedStarts(now: now)
    }
    try #require(try entry(b.service).queuedSince == nil)
    try #require(b.service.queue.sync { b.service.entries["s2"]?.queuedSince } != nil)

    try onQueue(b.service) { b.service.relaunchIfDue("s1", now: now + Service.relaunchRetryMs - 1) }
    #expect(try count(b.service, "start-queued") == 1, "sbd queued the start again before its delay ended")

    try onQueue(b.service) { b.service.relaunchIfDue("s1", now: now + Service.relaunchRetryMs) }
    #expect(try count(b.service, "start-queued") == 2)
  }

  /// The tick reads the dead pane after it supervises the session, so the retry must wait for that read.
  @Test func aFinalCodeModeRefusalThatTheTickHasNotReadStopsTheRetry() throws {
    let b = try strand(launch: nowMs() - 6_000, resumed: true)
    try writeStub(
      "\(b.home.path)/tmux-stub",
      """
      case "$*" in *capture-pane*) cat <<'END'
      This session was started in Code Mode (experimental), which your organization's settings don't allow, so it can't be resumed.

      \(Service.stoppedPaneMessage)
      END
      esac
      """)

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

  @Test func aSessionStartEndsTheRetries() throws {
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
      let start: JSON = ["hook_event_name": "SessionStart", "session_id": "c-s1", "source": "startup"]
      _ = try onQueue(service) { try service.hook(["session": "s1", "payload": start])?.answer }

      #expect(try !isNoted(service))
      for _ in 0..<2 { try service.tickKeepingPanes() }

      #expect(try !isNoted(service))
      #expect(try count(service, "started") == 1)
    }
  }

  @Test(arguments: [(Int64(4_999), false), (5_000, true)])
  func anExitCountsFiveSecondsAfterTheLaunch(_ row: (age: Int64, noted: Bool)) throws {
    let launch = nowMs()
    let b = try strand(launch: launch)

    note(b.service, at: launch + row.age)

    #expect(try isNoted(b.service) == row.noted)
  }

  /// No tick reads the pane of a launch this old, so the retry must not wait for the read.
  @Test func aPaneThatNoTickWillReadDoesNotHoldTheRetry() throws {
    let launch = nowMs()
    let b = try strand(launch: launch, resumed: true)

    note(b.service, at: launch + CodeModeRefusal.windowMs)

    #expect(try isNoted(b.service))
  }

  /// What keeps an exit from counting as an early exit. Each case breaks one condition.
  enum Hold: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case trust = "claude exited at the trust dialog"
    case servers = "claude exited at the servers dialog"
    case account = "claude exited at the account dialog"
    case refused = "claude refused the resume, and Code Mode can't fix that"
    case refusedOnce = "claude refused the resume, and Code Mode can fix that"
    case unread = "sbd has not read the dead pane of a resume"
    case paused = "the session is paused"
    case pausePending = "the session pauses when its turn ends"
    case reclaimed = "the session is reclaimed"
    case queued = "the start waits for the live cap"
    case emptyQueue = "no message waits"
    case started = "claude reported its SessionStart"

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
      switch self {
      case .trust: service.record("s1", "trust_closed")
      case .servers: service.record("s1", "servers_closed")
      case .account: service.record("s1", "account_closed")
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
}
