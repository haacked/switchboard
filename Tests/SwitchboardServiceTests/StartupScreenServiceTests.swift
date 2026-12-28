import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// What sbd does with each check of a launch's screen before claude's first hook (#954). The facts and the checks use
/// times that the test sets, so no test waits.
@Suite(.timeLimit(.minutes(1))) struct StartupScreenServiceTests {
  static let launch: Int64 = 1_000
  /// The first check, after the tick marked claude as running.
  static let first: Int64 = 20_000
  static let limit = Service.startupScreenMs

  /// One thing that happens on the state queue, at a time after `first`.
  enum Step: Sendable {
    case check(Int64, ClaudeScreen.StartupReading, launch: Int64 = StartupScreenServiceTests.launch)
    /// An event that claude or sbd recorded.
    case event(Int64, String, [String: JSON] = [:])
  }

  /// Adds a session whose claude started at `launch` and sent no hook, and folds the events into its facts.
  static func addSession(_ service: Service, _ events: [Event] = []) throws {
    try service.addLive("s1", name: "t")
    service.queue.sync {
      for e in [event("started", launch, ["prompt": "hello"]), event("running", launch + 10_000)] + events {
        service.entries["s1"]?.facts.apply(e)
      }
    }
  }

  static func run(_ service: Service, _ steps: [Step]) {
    service.queue.sync {
      for step in steps {
        switch step {
        case .check(let t, let reading, let launch):
          service.noteStartupScreen("s1", reading, launch: launch, now: first + t, captured: first + t)
        case .event(let t, let kind, let data):
          service.entries["s1"]?.facts.apply(event(kind, first + t, data))
        }
      }
    }
  }

  static func screenEvents(_ service: Service) throws -> [Event] {
    try service.queue.sync { try service.store.events(session: "s1", kinds: ["startup_screen"]) }
  }

  /// The `known` of each `startup_screen` event that the steps recorded on a new session.
  static func known(after steps: [Step]) throws -> [Bool?] {
    var known: [Bool?] = []
    try withService { service, _ in
      try addSession(service)
      run(service, steps)
      known = try screenEvents(service).map { $0.data["known"]?.bool }
    }
    return known
  }

  // MARK: The threshold

  @Test func anUnknownScreenForLessThanTheLimitRecordsNothing() throws {
    #expect(try Self.known(after: [.check(0, .unknown), .check(Self.limit - 1, .unknown)]) == [])
  }

  @Test func anUnknownScreenForTheLimitIsRecordedOnce() throws {
    let steps: [Step] = [
      .check(0, .unknown), .check(Self.limit, .unknown), .check(Self.limit + 2_000, .unknown),
      .check(3 * Self.limit, .unknown),
    ]

    #expect(try Self.known(after: steps) == [false])
  }

  // MARK: A blank screen

  @Test func aBlankScreenNeverRecords() throws {
    let steps: [Step] = [.check(0, .blank), .check(Self.limit, .blank), .check(3 * Self.limit, .blank)]

    #expect(try Self.known(after: steps) == [])
  }

  @Test func aBlankScreenDoesNotStartTheCount() throws {
    let steps: [Step] = [.check(0, .blank), .check(Self.limit, .unknown), .check(2 * Self.limit - 1, .unknown)]

    #expect(try Self.known(after: steps) == [])
    #expect(try Self.known(after: steps + [.check(2 * Self.limit, .unknown)]) == [false])
  }

  @Test func aBlankScreenDoesNotEndTheCount() throws {
    let steps: [Step] = [.check(0, .unknown), .check(10_000, .blank), .check(Self.limit, .unknown)]

    #expect(try Self.known(after: steps) == [false])
  }

  @Test func aBlankScreenAtTheLimitRecordsNothing() throws {
    #expect(try Self.known(after: [.check(0, .unknown), .check(Self.limit, .blank)]) == [])
  }

  @Test func aBlankScreenAfterTheRecordDoesNotSayThatSbdCanReadIt() throws {
    let steps: [Step] = [.check(0, .unknown), .check(Self.limit, .unknown), .check(Self.limit + 2_000, .blank)]

    #expect(try Self.known(after: steps) == [false])
  }

  // MARK: A known screen

  @Test func aKnownScreenNeverRecords() throws {
    let steps: [Step] = [.check(0, .known), .check(Self.limit, .known), .check(3 * Self.limit, .known)]

    #expect(try Self.known(after: steps) == [])
  }

  @Test func aKnownScreenStartsTheCountAgain() throws {
    let steps: [Step] = [
      .check(0, .unknown), .check(10_000, .known), .check(12_000, .unknown), .check(11_999 + Self.limit, .unknown),
    ]

    #expect(try Self.known(after: steps) == [])
    #expect(try Self.known(after: steps + [.check(12_000 + Self.limit, .unknown)]) == [false])
  }

  @Test func aKnownScreenAfterTheRecordIsRecordedOnce() throws {
    let steps: [Step] = [
      .check(0, .unknown), .check(Self.limit, .unknown), .check(Self.limit + 2_000, .known),
      .check(Self.limit + 4_000, .known),
    ]

    #expect(try Self.known(after: steps) == [false, true])
  }

  // MARK: Hooks, launches, and cards

  @Test(arguments: ["SessionStart", "UserPromptSubmit", "SessionEnd"])
  func checksAfterAHookAreIgnored(_ hook: String) throws {
    let steps: [Step] = [
      .check(0, .unknown), .event(1_000, hook), .check(Self.limit, .unknown), .check(3 * Self.limit, .unknown),
    ]

    #expect(try Self.known(after: steps) == [])
  }

  /// Claude can end between the capture of its screen and the check.
  @Test(arguments: ["exited", "stopped"])
  func aCheckAfterClaudeEndedRecordsNothing(_ ending: String) throws {
    let steps: [Step] = [.check(0, .unknown), .event(10_000, ending), .check(Self.limit, .unknown)]

    #expect(try Self.known(after: steps) == [])
  }

  @Test func aNewLaunchStartsTheCountAgain() throws {
    let relaunch = Self.first + 10_000
    let steps: [Step] = [
      .check(0, .unknown), .event(10_000, "resumed", ["prompt": "again"]), .event(11_000, "running"),
      .check(12_000, .unknown, launch: relaunch), .check(11_999 + Self.limit, .unknown, launch: relaunch),
    ]

    #expect(try Self.known(after: steps) == [])
    #expect(try Self.known(after: steps + [.check(12_000 + Self.limit, .unknown, launch: relaunch)]) == [false])
  }

  @Test func checksOfAnEarlierLaunchsScreenAreIgnored() throws {
    let steps: [Step] = [
      .event(0, "resumed"), .event(1_000, "running"), .check(2_000, .unknown), .check(2_000 + 2 * Self.limit, .unknown),
    ]

    #expect(try Self.known(after: steps) == [])
  }

  @Test func aKnownScreenOfAnEarlierLaunchDoesNotSayThatSbdCanReadThisOne() throws {
    let steps: [Step] = [
      .check(0, .unknown), .check(Self.limit, .unknown), .check(Self.limit + 2_000, .known, launch: Self.launch - 1),
    ]

    #expect(try Self.known(after: steps) == [false])
  }

  @Test(arguments: ["trust_dialog", "servers_dialog"])
  func anOpenStartupCardStopsTheRecord(_ dialog: String) throws {
    let data: [String: JSON] = ["launch": .number(Double(Self.launch)), "prompt": "hello", "folder": "/w/repo"]
    let steps: [Step] = [
      .event(0, dialog, data), .check(1_000, .unknown), .check(1_000 + Self.limit, .unknown),
      .check(3 * Self.limit, .unknown),
    ]

    #expect(try Self.known(after: steps) == [])
  }

  // MARK: Stops before the record

  /// The steps, a time after `first`, and whether the stop rules leave claude running then.
  static let stopHolds: [(steps: [Step], at: Int64, held: Bool)] = [
    ([], 0, false),
    ([.check(0, .known)], 1_000, false),
    ([.check(0, .blank)], 1_000, false),
    ([.check(0, .unknown)], 0, true),
    ([.check(0, .unknown)], limit - 1, true),
    // The tick that records the screen decides its stops first.
    ([.check(0, .unknown), .check(limit - 1_000, .unknown)], limit, true),
    ([.check(0, .unknown)], 2 * limit - 1, true),
    ([.check(0, .unknown)], 2 * limit, false),
    ([.check(0, .unknown), .check(10_000, .blank)], limit, true),
    ([.check(0, .unknown), .check(10_000, .known)], 11_000, false),
    ([.check(0, .unknown), .check(10_000, .known), .check(12_000, .unknown)], 13_000, true),
    ([.check(0, .unknown), .event(1_000, "SessionStart")], 2_000, false),
    ([.check(0, .unknown), .event(1_000, "resumed", ["prompt": "again"]), .event(2_000, "running")], 3_000, false),
    ([.check(0, .unknown, launch: launch - 1)], 1_000, false),
  ]

  @Test(arguments: stopHolds.indices)
  func theStopRulesLeaveClaudeRunningWhileSbdCountsAnUnknownScreen(_ row: Int) throws {
    let (steps, at, held) = Self.stopHolds[row]
    try withService { service, _ in
      try Self.addSession(service)
      Self.run(service, steps)

      let pending = service.queue.sync {
        service.stopInput(service.entries["s1"]!, jobs: 0, now: Self.first + at).startupScreenPending
      }

      #expect(pending == held)
    }
  }

  // MARK: A restart of sbd

  /// A restarted sbd reads the facts from the log and has no count.
  @Test(arguments: [ClaudeScreen.StartupReading.unknown, .blank, .known])
  func afterARestartOnlyAKnownScreenAddsAnEvent(_ reading: ClaudeScreen.StartupReading) throws {
    let expected: [Bool?] = reading == .known ? [false, true] : [false]
    try withService { service, _ in
      try Self.addSession(service)
      Self.run(service, [.check(0, .unknown), .check(Self.limit, .unknown)])
      try Self.addSession(service, try Self.screenEvents(service))

      Self.run(service, [.check(2 * Self.limit, reading), .check(4 * Self.limit, reading)])

      #expect(try Self.screenEvents(service).map { $0.data["known"]?.bool } == expected)
    }
  }

  // MARK: Reading the pane

  static let dialog = """
    ────────────────────────────────────────
     Try the new renderer?

     ❯ Try it
       Not now
     ? for details
    """

  /// A tmux whose panes all show a dialog that sbd has no reader for.
  static let tmux = tmux(dialog, rows: dialog)

  /// A tmux whose joined capture of any pane prints `screen`. Its capture of the pane's rows prints `rows` between the
  /// cursor lines that `screenAndCursor` parses, or fails without `rows`. It logs each capture to a file beside itself
  /// as its last act, 20 ms after its start. With `ending`, the capture of the rows first ends that process and waits
  /// until its parent reaps it.
  static func tmux(_ screen: String, rows: String?, dead: Bool = false, ending pid: Int? = nil) -> String {
    let cursor = "echo 'cursor 1 0 1 1 paste1 %1 pid7 dead\(dead ? 1 : 0) mode0 off0 x0 own1'"
    let end =
      pid.map { "kill -9 \($0); for _ in $(seq 500); do kill -0 \($0) 2>/dev/null || break; sleep 0.01; done; " } ?? ""
    let rows = rows.map { "\(end)sleep 0.02; \(cursor); cat <<'END'\n\($0)\nEND\n\(cursor)" } ?? "exit 1"
    return """
      case "$*" in
      *display-message*capture-pane*) \(rows) ;;
      *capture-pane*) sleep 0.02; cat <<'END'
      \(screen)
      END
      ;;
      *) exit 0 ;;
      esac
      echo capture >>"$0.captures"
      """
  }

  /// Runs `body` with a service whose claude sent no hook and shows that dialog, and with the path of its tmux stub.
  /// `prepare` runs on the state queue first.
  private func withClaudeAtTheDialog(
    _ prepare: @escaping @Sendable (Service) throws -> Void = { _ in }, _ body: (Service, String) throws -> Void
  ) throws {
    let b = try SaveBench()
    try b.add(b.work())
    let stub = "\(b.home.path)/tmux-stub"
    try writeStub(stub, Self.tmux)
    let service = b.service
    try withSleepingChild { child in
      let pid = Int(child.processIdentifier)
      try onQueue(service) {
        service.record("s1", "started", ["prompt": "hello"])
        service.record("s1", "running")
        service.mac.snapshot.panes[service.paneName("s1", .claude)] = live(pid)
        service.mac.snapshot.claudePids["s1"] = pid
        try prepare(service)
      }
      try body(service, stub)
    }
  }

  /// Runs the check of the startup screens with a snapshot whose read began at `readAt`.
  private static func check(_ service: Service, readAt: Int64 = nowMs()) {
    service.queue.sync { service.mac.snapshot.readAt = readAt }
    service.noteStartupDialogs()
  }

  /// Runs the check of the startup screens on that claude at the start of the limit, and then one check with each
  /// tmux of `later`, from the end of the limit on. `known` holds what each later check left, and `captured` tells
  /// whether tmux captured a pane.
  private func checks(
    then later: [String] = [tmux], _ prepare: @escaping @Sendable (Service) throws -> Void = { _ in }
  ) throws -> (known: [[Bool?]], captured: Bool) {
    var known: [[Bool?]] = []
    var captured = false
    try withClaudeAtTheDialog(prepare) { service, stub in
      Self.check(service)
      service.queue.sync { service.entries["s1"]?.unreadStartup?.since -= Self.limit }
      for tmux in later {
        try writeStub(stub, tmux)
        Self.check(service)
        known.append(try Self.screenEvents(service).map { $0.data["known"]?.bool })
      }
      captured = FileManager.default.fileExists(atPath: "\(stub).captures")
    }
    return (known, captured)
  }

  /// Claude can end after the read of the snapshot that shows it running. The other checks of the tick and the
  /// captures end long after the limit here, but the count ends when that read began.
  @Test(arguments: [(limit - 1, [Bool]()), (limit, [false])])
  func theCountEndsWhenTheReadOfTheSnapshotBegan(_ age: Int64, expected: [Bool]) throws {
    try withClaudeAtTheDialog { service, _ in
      Self.check(service)
      let since = nowMs() - 10 * Self.limit
      service.queue.sync { service.entries["s1"]?.unreadStartup?.since = since }

      Self.check(service, readAt: since + age)

      let known = try Self.screenEvents(service).map { $0.data["known"]?.bool }
      #expect(known == expected)
    }
  }

  /// A snapshot that no read made shows no time at which claude ran.
  @Test func aSnapshotWithoutAReadEndsNoCount() throws {
    try withClaudeAtTheDialog { service, _ in
      Self.check(service)
      service.queue.sync { service.entries["s1"]?.unreadStartup?.since -= 10 * Self.limit }

      Self.check(service, readAt: 0)

      let events = try Self.screenEvents(service)
      #expect(events.isEmpty)
    }
  }

  /// The screen can be blank until just before its capture, which can come long after the check starts. The stub
  /// writes its log at the end of each capture, and the capture of the rows is the last one.
  @Test func theCountStartsAfterTheCapture() throws {
    try withClaudeAtTheDialog { service, stub in
      Self.check(service)

      let since = try #require(service.queue.sync { service.entries["s1"]?.unreadStartup?.since })
      let attributes = try FileManager.default.attributesOfItem(atPath: "\(stub).captures")
      let captured = try #require(attributes[.modificationDate] as? Date)
      #expect(since >= Int64(captured.timeIntervalSince1970 * 1000))
    }
  }

  /// The tick applies a change of MCP servers before it checks the screens.
  @Test(arguments: [(Int64(0), false), (limit, false), (2 * limit, true)])
  func aChangeOfMCPServersDoesNotStopClaudeWhileSbdCountsAnUnknownScreen(_ age: Int64, stops: Bool) throws {
    try withClaudeAtTheDialog { service, _ in
      let phase = service.queue.sync {
        let now = nowMs()
        let launch = service.entries["s1"]?.facts.lastLaunch
        service.entries["s1"]?.unreadStartup = (launch, now - age)
        service.entries["s1"]?.mcpRelaunch = .pending
        service.applyMCPChanges(now: now)
        return service.entries["s1"]?.mcpRelaunch
      }

      #expect(phase == (stops ? .stopping : .pending))
    }
  }

  @Test func sbdReadsThePaneOfAClaudeThatSentNoHook() throws {
    let result = try checks()

    #expect(result.known == [[false]])
    #expect(result.captured)
  }

  @Test func aFailedCaptureNeitherRecordsNorEndsTheCount() throws {
    #expect(try checks(then: ["echo down >&2; exit 1", Self.tmux]).known == [[], [false]])
  }

  @Test func aFailedCaptureOfTheRowsNeitherRecordsNorEndsTheCount() throws {
    #expect(try checks(then: [Self.tmux(Self.dialog, rows: nil), Self.tmux]).known == [[], [false]])
  }

  /// Claude can exit between the two captures, and tmux keeps the pane.
  @Test func theRowsOfADeadPaneNeitherRecordNorEndTheCount() throws {
    let dead = Self.tmux(Self.dialog, rows: Self.dialog, dead: true)

    #expect(try checks(then: [dead, Self.tmux]).known == [[], [false]])
  }

  /// The pane runs a login shell, which can print after claude exits. tmux then still shows a live pane.
  @Test func theRowsOfAShellWhoseClaudeEndedNeitherRecordNorEndTheCount() throws {
    try withClaudeAtTheDialog { service, stub in
      Self.check(service)
      let running = service.queue.sync { service.mac.snapshot.claudePids["s1"] }
      try withSleepingChild { ending in
        let pid = Int(ending.processIdentifier)
        service.queue.sync {
          service.entries["s1"]?.unreadStartup?.since -= Self.limit
          service.mac.snapshot.claudePids["s1"] = pid
        }
        try writeStub(stub, Self.tmux(Self.dialog, rows: Self.dialog, ending: pid))
        Self.check(service)
        #expect(!Processes.exists(pid))
      }
      let whileEnded = try Self.screenEvents(service).map { $0.data["known"]?.bool }
      service.queue.sync { service.mac.snapshot.claudePids["s1"] = running }
      try writeStub(stub, Self.tmux)
      Self.check(service)
      let whileRunning = try Self.screenEvents(service).map { $0.data["known"]?.bool }

      #expect(whileEnded == [])
      #expect(whileRunning == [false])
    }
  }

  /// The card ends the count, so an unknown screen that follows the dialog starts its own.
  @Test(arguments: ["trust-355-plain", "servers-358-three"])
  func aFailedCaptureOfTheRowsStillOpensTheCardOfADialogAndEndsTheCount(_ fixture: String) throws {
    try withClaudeAtTheDialog { service, stub in
      Self.check(service)
      try #require(service.queue.sync { service.entries["s1"]?.unreadStartup != nil })
      try writeStub(stub, Self.tmux(try screenFixture(fixture), rows: nil))

      Self.check(service)

      let (hasCard, counts) = service.queue.sync {
        (service.entries["s1"]?.facts.startupDialogCard != nil, service.entries["s1"]?.unreadStartup != nil)
      }
      #expect(hasCard)
      #expect(!counts)
    }
  }

  /// `capture-pane -J` can put a box's top rule on the box's first row. A known screen ends the count, so the check
  /// after it records nothing.
  @Test func aBoxThatTheJoinedCaptureDamagesIsKnownByItsRows() throws {
    let rows = "─ fix-cache ─\n❯\u{A0}\n─────────────"
    let damaged = Self.tmux(rows.replacingOccurrences(of: "─\n❯", with: "─❯"), rows: rows)

    #expect(try checks(then: [damaged, Self.tmux]).known == [[], []])
  }

  /// An unknown dialog can follow a known one.
  @Test(arguments: ["trust_dialog", "servers_dialog"])
  func sbdReadsThePaneAfterAStartupCardWasAnswered(_ dialog: String) throws {
    let result = try checks { service in
      let launch = try #require(service.entries["s1"]?.facts.lastLaunch)
      service.record("s1", dialog, ["launch": .number(Double(launch)), "prompt": "hello", "folder": "/w/repo"])
      let card = try #require(service.entries["s1"]?.facts.startupDialogCard)
      service.record("s1", "answered", ["card": .number(Double(card.id)), "behavior": "allow"])
      try #require(service.entries["s1"]?.facts.startupDialogCard == nil)
    }

    #expect(result.known == [[false]])
  }

  // MARK: A dialog that the terminal answered (#1192)

  static let cardDialogs = ["trust-355-plain", "servers-358-three"]

  static func fixture(_ name: String) throws -> String {
    let screen = try screenFixture(name)
    return tmux(screen, rows: screen)
  }

  /// Opens the card of the dialog in `fixture`, checks each screen in turn, and passes the service, its tmux stub, and
  /// whether the card was open after each check.
  private func withCard(
    _ fixture: String, then screens: [String], _ body: (Service, String, [Bool]) throws -> Void
  ) throws {
    try withClaudeAtTheDialog { service, stub in
      try writeStub(stub, try Self.fixture(fixture))
      Self.check(service)
      let card = try #require(service.queue.sync { service.entries["s1"]?.facts.startupDialogCard })
      let open = try screens.map { tmux in
        try writeStub(stub, tmux)
        Self.check(service)
        return service.queue.sync { service.entries["s1"]?.facts.startupDialogCard?.id == card.id }
      }
      try body(service, stub, open)
    }
  }

  static func pending(_ service: Service) -> [String] {
    service.queue.sync { service.entries["s1"]?.pending.map(\.text) ?? [] }
  }

  /// Ends claude and closes the launch as the tick does.
  static func exitClaude(_ service: Service) {
    service.queue.sync {
      service.mac.snapshot.panes[service.paneName("s1", .claude)] = nil
      service.mac.snapshot.claudePids["s1"] = nil
      service.settleExitedLaunch("s1")
    }
  }

  @Test(arguments: cardDialogs)
  func theSecondCheckWithoutTheDialogClosesItsCardAndCountsTheNextScreen(_ fixture: String) throws {
    try withCard(fixture, then: [Self.tmux, Self.tmux]) { service, _, open in
      #expect(open == [true, false])
      service.queue.sync {
        let e = service.entries["s1"]!
        #expect(e.unreadStartup != nil)
        #expect(service.startupScreenPending(e, now: nowMs()))
        #expect(!e.facts.startupExitHoldsLaunch)
        #expect(e.facts.launchEnd == nil)
      }
      service.queue.sync { service.entries["s1"]?.unreadStartup?.since -= Self.limit }
      Self.check(service)
      let known = try Self.screenEvents(service).map { $0.data["known"]?.bool }
      #expect(known == [false])
    }
  }

  @Test(arguments: cardDialogs)
  func anExitAtTheNextScreenDoesNotQueueThePromptAgain(_ fixture: String) throws {
    try withCard(fixture, then: [Self.tmux, Self.tmux]) { service, _, _ in
      Self.exitClaude(service)
      #expect(Self.pending(service) == [])
    }
  }

  @Test(arguments: cardDialogs)
  func anExitAtTheDialogQueuesThePrompt(_ fixture: String) throws {
    try withCard(fixture, then: [Self.tmux]) { service, _, _ in
      Self.exitClaude(service)
      #expect(Self.pending(service) == ["hello"])
    }
  }

  /// A terminal that attaches can redraw the dialog.
  @Test(arguments: cardDialogs)
  func aCheckThatShowsTheDialogStartsTheCountAgain(_ fixture: String) throws {
    let dialog = try Self.fixture(fixture)
    try withCard(fixture, then: [Self.tmux, dialog, Self.tmux, Self.tmux]) { service, _, open in
      #expect(open == [true, true, true, false])
      let opened = try service.queue.sync {
        try service.store.events(session: "s1", kinds: ["trust_dialog", "servers_dialog"])
      }
      #expect(opened.count == 1)
    }
  }

  /// None of these shows that a running claude got past the dialog.
  @Test(arguments: cardDialogs)
  func aCheckWithoutAScreenOfARunningClaudeIsNoCheck(_ fixture: String) throws {
    let none = [
      Self.tmux("", rows: ""), Self.tmux(Self.dialog, rows: nil),
      Self.tmux(Self.dialog, rows: Self.dialog, dead: true), "echo down >&2; exit 1",
    ]
    try withCard(fixture, then: none + none + [Self.tmux] + none + [Self.tmux]) { _, _, open in
      #expect(open == Array(repeating: true, count: 13) + [false])
    }
  }

  @Test(arguments: cardDialogs)
  func aDialogThatShowsAgainOpensACardAgain(_ fixture: String) throws {
    try withCard(fixture, then: [Self.tmux, Self.tmux]) { service, stub, _ in
      try writeStub(stub, try Self.fixture(fixture))
      Self.check(service)
      let card = service.queue.sync { service.entries["s1"]?.facts.startupDialogCard }
      #expect(card?.input["prompt"] == "hello")
    }
  }

  /// The relaunch carries no prompt, so a stop at the screen would lose the launch's prompt.
  @Test func aChangeOfMCPServersDoesNotStopClaudeAtTheScreen() throws {
    let b = try SaveBench()
    try b.add(b.work())
    let service = b.service
    try withSleepingChild { child in
      let pid = Int(child.processIdentifier)
      func relaunchPhase(known: Bool) -> Service.MCPRelaunch? {
        service.queue.sync {
          service.record("s1", "startup_screen", ["known": .bool(known)])
          service.entries["s1"]?.mcpRelaunch = .pending
          service.applyMCPChanges(now: nowMs())
          return service.entries["s1"]?.mcpRelaunch
        }
      }
      service.queue.sync {
        service.record("s1", "started", ["prompt": "hello"])
        service.record("s1", "running")
        service.mac.snapshot.panes[service.paneName("s1", .claude)] = live(pid)
        service.mac.snapshot.claudePids["s1"] = pid
      }

      #expect(relaunchPhase(known: false) == .pending)
      #expect(relaunchPhase(known: true) == .stopping)
    }
  }

  @Test func sbdDoesNotReadThePaneAfterAHook() throws {
    let result = try checks { $0.record("s1", "SessionStart", ["source": "startup"]) }

    #expect(result.known == [[]])
    #expect(!result.captured)
  }

  @Test func sbdDoesNotReadThePaneOfACodexSession() throws {
    let result = try checks { $0.entries["s1"]?.session.agent = .codex }

    #expect(result.known == [[]])
    #expect(!result.captured)
  }
}
