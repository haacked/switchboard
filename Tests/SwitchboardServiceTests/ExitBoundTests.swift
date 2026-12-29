import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let id = "s1"

/// What sbd records when claude ends without a hook, and the time from which the Claude pane can have dropped the
/// user's keys (#1144).
@Suite(.timeLimit(.minutes(1))) struct ExitBoundTests {
  // MARK: Fixtures

  /// A session whose claude launched a minute ago and reported SessionStart. sbd has read no panes yet.
  private func liveSession() throws -> (bench: SaveBench, launch: Int64) {
    let b = try SaveBench()
    try b.add(b.work())
    let launch = nowMs() - 60_000
    b.service.queue.sync {
      b.service.record(id, "started")
      b.service.entries[id]?.facts.lastLaunch = launch
      b.service.record(id, "SessionStart", ["source": "startup"])
    }
    return (b, launch)
  }

  /// A session on the host mini whose conversation claude already started.
  private func hostSession() -> Session {
    var s = Session(id: id, name: id, cwd: "/srv/repo", claudeSessionId: "u-s1", created: 5)
    s.host = "mini"
    s.started = true
    return s
  }

  /// Installs a read of the panes at `site`, or on this Mac, that shows `row` as the session's Claude pane.
  private func read(
    _ service: Service, at taken: Int64, row: PaneRow? = live(4242), claude: Int? = 4242, onSite site: SiteKey? = nil,
    connection: Int? = nil
  ) {
    service.queue.sync {
      var s = Service.Snapshot()
      s.taken = taken
      s.connection = connection
      s.panes[service.paneName(id, .claude)] = row
      s.claudePids[id] = claude
      if let site { service.install(s, onSite: site) } else { service.install(s) }
    }
  }

  @discardableResult
  private func record(_ service: Service, _ kind: String, _ data: JSON = [:]) -> Event {
    service.queue.sync { service.record(id, kind, data) }
  }

  /// What the session's summary shows.
  private func bound(_ service: Service) -> Int64? { service.queue.sync { service.summary(id).keysLostSince } }

  private func endId(_ service: Service) -> UUID? {
    service.queue.sync { service.summary(id).keysLostEnd }
  }

  private func isLive(_ service: Service) -> Bool? { service.queue.sync { service.entries[id]?.facts.live } }

  private func turnRunning(_ service: Service) -> Bool? {
    service.queue.sync { service.entries[id]?.facts.turnRunning }
  }

  /// Where the session's claude runs.
  enum Place: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case mac, host

    var site: SiteKey? { self == .host ? .host("mini") : nil }
  }

  /// Runs `body` with a session whose claude launched a minute ago and reported SessionStart. sbd has read no panes yet,
  /// and it has no link to the host.
  private func withSession(_ place: Place, _ body: (Service, _ launch: Int64) throws -> Void) throws {
    switch place {
    case .mac:
      let (b, launch) = try liveSession()
      try body(b.service, launch)
    case .host:
      try withHostSession { service in
        let launch = nowMs() - 60_000
        service.queue.sync { service.entries[id]?.facts.lastLaunch = launch }
        try body(service, launch)
      }
    }
  }

  private func sessionEnd(_ reason: String?) -> JSON {
    var payload: [String: JSON] = ["hook_event_name": "SessionEnd", "session_id": "u-s1"]
    if let reason { payload["reason"] = .string(reason) }
    return .object(payload)
  }

  /// Records a SessionEnd as sbd does for a hook from `place`. `clock` is when the hook ran by the host's clock.
  private func end(_ service: Service, _ reason: String?, from place: Place, clock: Int64? = nil) throws {
    switch place {
    case .mac: record(service, "SessionEnd", reason.map { ["reason": .string($0)] } ?? [:])
    case .host:
      let hook = try hostEvent(at: clock ?? nowMs())
      let payload = sessionEnd(reason)
      _ = try #require(try service.queue.sync { try service.applyHostEvent(id, hook, payload) })
    }
  }

  /// The id of a hook that ran at `ms` by the host's clock.
  private func hostEvent(at ms: Int64) throws -> HostEventID {
    let digits = String(ms * 1_000_000)
    return try #require(HostEventID("\(String(repeating: "0", count: 20 - digits.count))\(digits)-77-a1b2"))
  }

  private static let margin = Service.shutdownMs

  // MARK: The bound of an end that sbd did not cause

  /// What records the end of the claude.
  enum Finder: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case tick, launch, exited, sessionEnd
  }

  /// A read can show a claude that already runs its shutdown and reads no keys, so the bound is `shutdownMs` before
  /// the last read that showed it.
  @Test(arguments: Finder.allCases)
  func anEndIsBoundByTheLastSightingLessTheShutdown(_ finder: Finder) throws {
    let (b, _) = try liveSession()
    let taken = nowMs() - 10_000
    read(b.service, at: taken - 1_000)
    read(b.service, at: taken)
    read(b.service, at: taken + 1_000, row: nil, claude: nil)

    switch finder {
    case .tick: try b.tick()
    case .launch: try onQueue(b.service) { b.service.settleExitedLaunch(id) }
    case .exited: record(b.service, "exited")
    case .sessionEnd: record(b.service, "SessionEnd", ["reason": "other"])
    }

    #expect(isLive(b.service) == false)
    #expect(bound(b.service) == taken - Self.margin)
  }

  @Test(arguments: ["exited", "SessionEnd"])
  func anEndOnAHostIsBoundByTheLastSightingOfTheHost(_ kind: String) throws {
    try withHostSession { service in
      let taken = nowMs() - 10_000
      read(service, at: taken, onSite: .host("mini"))

      if kind == "exited" { record(service, kind) } else { try end(service, "other", from: .host) }

      #expect(bound(service) == taken - Self.margin)
    }
  }

  /// The last read that showed claude running, and the bound, in ms after the launch.
  struct Sighting: Sendable, CustomTestStringConvertible {
    var read: Int64?
    var bound: Int64

    var testDescription: String { read.map { "read \($0) ms after the launch" } ?? "no read" }
  }

  /// The keys before the launch went to the claude before, or to no claude.
  static let sightings = [
    Sighting(read: 30_000, bound: 27_000),
    Sighting(read: 3_001, bound: 1),
    Sighting(read: 3_000, bound: 0),
    Sighting(read: 1_000, bound: 0),
    Sighting(read: -1_000, bound: 0),
    Sighting(read: nil, bound: 0),
  ]

  @Test(arguments: ["exited", "SessionEnd"], sightings)
  func theBoundIsNeverBeforeTheLaunch(_ kind: String, _ seen: Sighting) throws {
    let (b, launch) = try liveSession()
    if let read = seen.read {
      self.read(b.service, at: launch + read)
      try #require(b.service.queue.sync { b.service.entries[id]?.seenRunning } == launch + read)
    }

    record(b.service, kind, kind == "SessionEnd" ? ["reason": "other"] : [:])

    #expect(bound(b.service) == launch + seen.bound)
  }

  /// Each of these sets the snapshot's time to now without a read, and a bound from there would lose text.
  @Test(arguments: [false, true])
  func aPaneThatSbdChangesForAnotherSessionDoesNotMoveTheBound(kills: Bool) throws {
    let (b, _) = try liveSession()
    try b.add(b.work("s2"))
    let taken = nowMs() - 10_000
    read(b.service, at: taken)
    b.service.queue.sync {
      let pane = b.service.paneName("s2", .claude)
      if kills { b.service.markKilled(pane) } else { b.service.markStarting(pane) }
    }

    record(b.service, "exited")

    #expect(bound(b.service) == taken - Self.margin)
  }

  /// tmux keeps a dead pane, and a pane that still loads its shell runs no claude.
  static let withoutClaude: [Named<(row: PaneRow?, claude: Int?)>] = [
    Named("no pane", (nil, nil)),
    Named("a dead pane", (PaneRow(pid: 0, dead: true, clients: 0), nil)),
    Named("a dead pane beside a claude", (PaneRow(pid: 0, dead: true, clients: 0), 4242)),
    Named("a pane without claude", (live(4242), nil)),
  ]

  @Test(arguments: withoutClaude)
  func aReadThatShowsNoRunningClaudeDoesNotMoveTheBound(_ shown: Named<(row: PaneRow?, claude: Int?)>) throws {
    let (b, _) = try liveSession()
    let taken = nowMs() - 10_000
    read(b.service, at: taken)
    read(b.service, at: taken + 1_000, row: shown.value.row, claude: shown.value.claude)

    record(b.service, "exited")

    #expect(bound(b.service) == taken - Self.margin)
  }

  /// `install` drops a read that began before the current one.
  @Test func aReadThatSbdDropsDoesNotMoveTheBound() throws {
    let (b, _) = try liveSession()
    let taken = nowMs() - 10_000
    read(b.service, at: taken)
    read(b.service, at: taken - 1_000)

    record(b.service, "exited")

    #expect(bound(b.service) == taken - Self.margin)
  }

  /// A read of another site says nothing about the session's claude.
  @Test func aReadOfAnotherSiteDoesNotMoveTheBound() throws {
    try withHostSession { service in
      let taken = nowMs() - 10_000
      read(service, at: taken, onSite: .host("mini"))
      read(service, at: taken + 1_000)

      record(service, "exited")

      #expect(bound(service) == taken - Self.margin)
    }
  }

  @Test func anExitWithNeitherAReadNorALaunchHasNoBound() throws {
    let b = try SaveBench()
    try b.add(b.work())
    record(b.service, "SessionStart", ["source": "startup"])

    record(b.service, "exited")

    #expect(isLive(b.service) == false)
    #expect(bound(b.service) == nil)
  }

  /// The app still needs the bound of the end before, which it may not have read.
  @Test func anExitWithNeitherAReadNorALaunchKeepsTheBoundBefore() throws {
    let b = try SaveBench()
    try b.add(b.work())
    record(b.service, "SessionStart", ["source": "startup"])
    let stop = record(b.service, "stopped")
    record(b.service, "SessionStart", ["source": "resume"])

    record(b.service, "exited")

    #expect(isLive(b.service) == false)
    #expect(bound(b.service) == stop.t)
  }

  /// claude stopped reading keys, the user typed, and sbd then read the processes while claude still shut down.
  @Test(arguments: Place.allCases)
  func textTypedBeforeAReadOfAClaudeThatShutsDownIsAfterTheBound(_ place: Place) throws {
    try withSession(place) { service, _ in
      let stoppedReading = nowMs() - 10_000
      let typed = stoppedReading + 50
      read(service, at: stoppedReading + 700, onSite: place.site)

      try end(service, "other", from: place, clock: stoppedReading)

      let shown = try #require(bound(service))
      #expect(shown == stoppedReading + 700 - Self.margin)
      #expect(shown <= typed)
    }
  }

  /// A SessionEnd whose time says nothing about when claude stopped reading keys. `clock` is in ms before now, and a
  /// negative one is after now.
  struct HostEnd: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var clock: Int64
    /// Whether sbd stored an event for the session after the hook ran and before the hook arrived.
    var laterEvent = false
  }

  @Test(arguments: [
    HostEnd(testDescription: "a host whose clock is a minute ahead", clock: -60_000),
    HostEnd(testDescription: "a host whose clock is a minute behind", clock: 60_000),
    HostEnd(testDescription: "a hook that arrives 9 s late", clock: 9_000),
    HostEnd(testDescription: "a hook from before the last read", clock: 20_000),
    HostEnd(testDescription: "a later stored event", clock: 9_000, laterEvent: true),
  ])
  func theTimeOfAHostsSessionEndDoesNotMoveTheBound(_ hook: HostEnd) throws {
    try withSession(.host) { service, _ in
      let now = nowMs()
      let taken = now - 10_000
      read(service, at: taken, onSite: .host("mini"))
      if hook.laterEvent { record(service, "renamed") }

      try end(service, "other", from: .host, clock: now - hook.clock)

      #expect(isLive(service) == false)
      #expect(bound(service) == taken - Self.margin)
    }
  }

  /// Who sent the SessionEnd to sbd's socket.
  enum HookSender: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case process, goneProcess, noPid, inProcess
  }

  /// sbd can't tell when a hook ran from a sender whose pid it didn't get or whose process is gone.
  @Test(arguments: HookSender.allCases)
  func theSenderOfASessionEndDoesNotMoveTheBound(_ sender: HookSender) throws {
    let (b, _) = try liveSession()
    let service = b.service
    let conversation = try #require(service.queue.sync { service.entries[id]?.session.claudeSessionId })
    let payload: JSON = ["hook_event_name": "SessionEnd", "session_id": .string(conversation), "reason": "other"]
    let taken = nowMs() - 10_000
    read(service, at: taken)
    let caller: Caller
    switch sender {
    case .process: caller = .client(pid: Int(ProcessInfo.processInfo.processIdentifier))
    case .goneProcess:
      let gone = Process()
      gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
      try gone.run()
      gone.waitUntilExit()
      caller = .client(pid: Int(gone.processIdentifier))
    case .noPid: caller = .client(pid: nil)
    case .inProcess: caller = .inProcess
    }

    let answer = try service.handleHook(
      ["session": .string(id), "payload": payload], caller: caller, hookGone: { false })

    try #require(answer.ok, "\(answer.error ?? "")")
    #expect(isLive(service) == false)
    #expect(bound(service) == taken - Self.margin)
  }

  // MARK: An end that the user asked for in claude

  /// A SessionEnd by its reason. Claude Code can add reasons, and only the two that the user asks for set no bound.
  struct Reason: Sendable, CustomTestStringConvertible {
    var text: String?
    var onPurpose = false

    var testDescription: String { text ?? "no reason" }
  }

  static let reasons = [
    Reason(text: "prompt_input_exit", onPurpose: true),
    Reason(text: "logout", onPurpose: true),
    Reason(text: "other"),
    Reason(text: "bypass_permissions_disabled"),
    Reason(text: "a_reason_from_a_later_claude"),
    Reason(text: nil),
  ]

  /// The user typed nothing for a claude that they ended, and the `/exit` itself must not show on a card. The bound
  /// of a crash before stays for an app that has not read it.
  /// Where the claude runs, and whether an earlier claude of the session crashed.
  struct Before: Sendable, CustomTestStringConvertible {
    var place: Place
    var afterACrash: Bool

    var testDescription: String { "\(place)\(afterACrash ? ", after a crash" : "")" }

    static let all = Place.allCases.flatMap { place in [false, true].map { Before(place: place, afterACrash: $0) } }
  }

  @Test(arguments: reasons, Before.all)
  func onlyAnEndThatTheUserAskedForSetsNoBound(_ reason: Reason, _ before: Before) throws {
    let (place, afterACrash) = (before.place, before.afterACrash)
    try withSession(place) { service, launch in
      if afterACrash {
        record(service, "exited")
        record(service, "SessionStart", ["source": "resume"])
        try #require(bound(service) == launch)
      }
      let taken = nowMs() - 10_000
      read(service, at: taken, onSite: place.site)

      // The host's clock is a minute ahead.
      try end(service, reason.text, from: place, clock: nowMs() + 60_000)

      #expect(isLive(service) == false)
      let before: Int64? = afterACrash ? launch : nil
      #expect(bound(service) == (reason.onPurpose ? before : taken - Self.margin))
    }
  }

  /// A subagent's SessionEnd sets no bound, whatever its reason.
  @Test(arguments: ["prompt_input_exit", "other"])
  func theSessionEndOfASubagentSetsNoBound(_ reason: String) throws {
    let (b, _) = try liveSession()
    read(b.service, at: nowMs() - 10_000)

    record(b.service, "SessionEnd", ["reason": .string(reason), "agent_id": "a1"])

    #expect(bound(b.service) == nil)
  }

  // MARK: A dead pane that sbd reads while a host's hook waits for its turn

  /// A session on the connected host mini whose claude reported SessionStart. sbd read the host's panes at `seen`,
  /// and `readDeadPane` installs a read that began now and shows the Claude pane dead. Each hook of the host waits a
  /// minute for its turn. `prior` is the bound of an earlier crash.
  private func withDeadPaneOnAHost(
    _ body: (Service, _ seen: Int64, _ prior: Int64, _ readDeadPane: () throws -> Void) throws -> Void
  ) throws {
    // sbd reads a host's panes only on a connection whose reconcile finished, so this host is connected.
    try withDeadPaneTmux("") { _, service, _ in
      let mini = SiteKey.host("mini")
      let s = hostSession()
      try service.store.save(s)
      let epoch = try #require(service.sites.site(mini)).prepare().epoch
      let prior: Int64 = 42
      service.queue.sync {
        service.entries[id] = Service.Entry(session: s)
        service.entries[id]?.facts.apply(event("SessionStart", 1_000, ["source": "startup"]))
        service.entries[id]?.keysLostSince = prior
        service.hostEventWindowMs = 60_000
      }
      let seen = nowMs() - 10_000
      read(service, at: seen, onSite: mini, connection: epoch)
      service.queue.sync { service.siteStates[mini]?.reconciledOn = epoch }
      try body(service, seen, prior) {
        read(service, at: nowMs(), row: nil, claude: nil, onSite: mini, connection: epoch)
        try #require(service.queue.sync { service.claudeState(id) } == .stopped)
      }
    }
  }

  /// A hook that arrives on the host's socket and waits for its turn.
  private func arrive(_ service: Service, _ payload: JSON, at ms: Int64) throws {
    let hook = try hostEvent(at: ms)
    let answer = try service.handleHostHook(
      ["session": .string(id), "payload": payload, "id": .string(hook.description)], from: .host("mini"),
      hookGone: { false })
    try #require(answer.ok, "\(answer.error ?? "")")
    try #require(service.queue.sync { service.hostEvents[id]?.order.holds(hook) } == true)
  }

  /// Applies the session's waiting events, lowest id first, as sbd's timer does once their window passed.
  private func releaseWaiting(_ service: Service) throws {
    try onQueue(service) {
      guard var buffer = service.hostEvents[id] else { return }
      let due = buffer.flush()
      service.hostEvents[id] = buffer
      for (each, payload) in due { _ = try service.applyHostEvent(id, each, payload) }
    }
  }

  private func hostKinds(_ service: Service) throws -> [String] {
    try service.queue.sync {
      try service.store.events(session: id, kinds: ["exited", "SessionEnd", "Stop", "UserPromptSubmit"])
        .map(\.kind)
    }
  }

  /// Who reads the dead pane.
  enum DeadPaneFinder: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case tick, launch

    func find(_ service: Service) throws {
      try onQueue(service) {
        switch self {
        case .tick: service.noteExit(id, now: nowMs())
        case .launch: service.settleExitedLaunch(id)
        }
      }
    }
  }

  /// The hook that waits when sbd reads the dead pane.
  struct Waiting: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var payload: JSON
    var onPurpose = false
  }

  static let waiting = [
    Waiting(
      testDescription: "/exit",
      payload: ["hook_event_name": "SessionEnd", "session_id": "u-s1", "reason": "prompt_input_exit"], onPurpose: true),
    Waiting(
      testDescription: "/logout", payload: ["hook_event_name": "SessionEnd", "session_id": "u-s1", "reason": "logout"],
      onPurpose: true),
    Waiting(
      testDescription: "a crash", payload: ["hook_event_name": "SessionEnd", "session_id": "u-s1", "reason": "other"]),
    Waiting(
      testDescription: "the /exit of a subagent",
      payload: [
        "hook_event_name": "SessionEnd", "session_id": "u-s1", "reason": "prompt_input_exit", "agent_id": "a1",
      ]),
    Waiting(
      testDescription: "/clear", payload: ["hook_event_name": "SessionEnd", "session_id": "u-s1", "reason": "clear"]),
    Waiting(testDescription: "a Stop", payload: ["hook_event_name": "Stop", "session_id": "u-s1"]),
  ]

  /// sbd holds a host's hook for `hostEventWindowMs`, so that an earlier hook can still go first. The `exited` that
  /// sbd records in that time must not put the `/exit` that the user typed on a card.
  @Test(arguments: waiting, DeadPaneFinder.allCases)
  func aDeadPaneReadWhileAHookWaitsIsBoundUnlessTheUserEndedClaude(_ hook: Waiting, _ finder: DeadPaneFinder) throws {
    try withDeadPaneOnAHost { service, seen, prior, readDeadPane in
      try arrive(service, hook.payload, at: seen + 500)
      try #require(isLive(service) == true)
      try readDeadPane()

      try finder.find(service)

      let expected = hook.onPurpose ? prior : seen - Self.margin
      #expect(try hostKinds(service) == ["exited"])
      #expect(isLive(service) == false)
      #expect(bound(service) == expected)

      try releaseWaiting(service)

      #expect(try hostKinds(service) == ["exited", try #require(hook.payload["hook_event_name"]?.string)])
      #expect(isLive(service) == false)
      #expect(bound(service) == expected)
    }
  }

  /// The app sends keys to the dead pane again once a late SessionStart makes the session live, until the next read. No
  /// read shows claude between these ends, so all have the same bound.
  @Test(arguments: DeadPaneFinder.allCases)
  func eachExitAfterALateSessionStartGetsItsOwnId(_ finder: DeadPaneFinder) throws {
    try withDeadPaneOnAHost { service, seen, _, readDeadPane in
      try readDeadPane()
      try finder.find(service)
      var ends = [try #require(endId(service))]
      for i in 1...2 {
        try arrive(
          service, ["hook_event_name": "SessionStart", "session_id": "u-s1", "source": "compact"],
          at: seen + 500 + Int64(i))
        try releaseWaiting(service)
        try #require(isLive(service) == true)
        try readDeadPane()
        try finder.find(service)
        ends.append(try #require(endId(service)))
        #expect(isLive(service) == false)
        #expect(bound(service) == seen - Self.margin)
      }

      #expect(Set(ends).count == 3)
    }
  }

  @Test func anEndOnPurposeKeepsTheId() throws {
    let (b, _) = try liveSession()
    record(b.service, "exited")
    let first = try #require(endId(b.service))

    record(b.service, "SessionStart", ["source": "startup"])
    record(b.service, "SessionEnd", ["reason": "prompt_input_exit"])

    #expect(endId(b.service) == first)
  }

  /// A new id with the old bound would put text from before this claude on the card.
  @Test func anEndAtNoKnownTimeKeepsTheId() throws {
    let (b, _) = try liveSession()
    record(b.service, "exited")
    let first = try #require(endId(b.service))
    record(b.service, "SessionStart", ["source": "startup"])
    b.service.queue.sync {
      b.service.entries[id]?.facts.lastLaunch = nil
      b.service.entries[id]?.seenRunning = nil
    }

    record(b.service, "exited")

    #expect(isLive(b.service) == false)
    #expect(endId(b.service) == first)
  }

  /// The user can run claude in the host's Shell pane, and its hooks name the session too.
  @Test(arguments: DeadPaneFinder.allCases)
  func aDeadPaneLeavesALaterTurnOfTheShellPaneAlone(_ finder: DeadPaneFinder) throws {
    try withDeadPaneOnAHost { service, seen, _, readDeadPane in
      try arrive(
        service, ["hook_event_name": "SubagentStop", "session_id": "u-s1", "agent_id": "a1"], at: seen + 500)
      try readDeadPane()
      try finder.find(service)
      try releaseWaiting(service)
      record(service, "PreToolUse", ["tool_name": "Read", "tool_use_id": "t1"])

      try finder.find(service)

      #expect(turnRunning(service) == true)
      #expect(service.queue.sync { service.entries[id]?.facts.openCalls["t1"] } != nil)
      #expect(try hostKinds(service) == ["exited"])
    }
  }

  /// The dead pane releases no waiting hook, so a hook with a lower id that is still on its way keeps its turn.
  @Test(arguments: DeadPaneFinder.allCases)
  func aHookThatArrivesAfterTheDeadPaneIsAppliedInTheOrderOfItsId(_ finder: DeadPaneFinder) throws {
    try withDeadPaneOnAHost { service, seen, _, readDeadPane in
      try arrive(service, ["hook_event_name": "Stop", "session_id": "u-s1"], at: seen + 600)
      try readDeadPane()

      try finder.find(service)
      try arrive(
        service, ["hook_event_name": "UserPromptSubmit", "session_id": "u-s1", "prompt": "go"], at: seen + 500)
      try releaseWaiting(service)

      #expect(try hostKinds(service) == ["exited", "UserPromptSubmit", "Stop"])
      #expect(turnRunning(service) == false)
      #expect(isLive(service) == false)
      #expect(bound(service) == seen - Self.margin)
    }
  }

  // MARK: The bound of a stop

  /// A stop of a claude on this Mac. The times are in ms after the launch.
  struct ToldStop: Sendable, CustomTestStringConvertible {
    /// The start of the last read that showed claude running.
    var read: Int64?
    var bound: Int64

    var testDescription: String { read.map { "read \($0) ms after the launch" } ?? "no read" }
  }

  /// sbd sends the signal itself, so a read before it shows a claude that still read keys. sbd records `stopped` only
  /// once the signal's command returned, which takes a while on a host, and the user can type into the dying claude's
  /// pane until then.
  @Test(arguments: [
    ToldStop(read: 30_000, bound: 30_000), ToldStop(read: 1_000, bound: 1_000), ToldStop(read: -1_000, bound: 0),
    ToldStop(read: nil, bound: 0),
  ])
  func aStopIsBoundByTheLastTimeAtWhichClaudeRan(_ told: ToldStop) throws {
    let (b, launch) = try liveSession()
    if let read = told.read { self.read(b.service, at: launch + read) }

    record(b.service, "stopped")

    #expect(bound(b.service) == launch + told.bound)
  }

  /// sbd knows no earlier time at which claude ran.
  @Test func aStopWithNeitherAReadNorALaunchIsBoundByItsOwnTime() throws {
    let b = try SaveBench()
    try b.add(b.work())
    record(b.service, "SessionStart", ["source": "startup"])

    let stop = record(b.service, "stopped")

    #expect(bound(b.service) == stop.t)
  }

  /// A step of the clock can leave a read with a later time than the stop.
  @Test func aStopIsNeverBoundAfterItsOwnTime() throws {
    let (b, _) = try liveSession()
    read(b.service, at: nowMs() + 60_000)

    let stop = record(b.service, "stopped")

    #expect(bound(b.service) == stop.t)
  }

  /// sbd stopped the claude itself, so the `/exit` that waits ended nothing.
  @Test func aStopWhileTheHookOfAnExitWaitsIsBoundAsAnyOtherStop() throws {
    try withDeadPaneOnAHost { service, seen, _, _ in
      try arrive(service, sessionEnd("prompt_input_exit"), at: seen + 500)

      record(service, "stopped")

      #expect(isLive(service) == false)
      #expect(bound(service) == seen)
    }
  }

  /// sbd records the stop of a host's claude only after ssh answers.
  @Test func theStopOfAHostsClaudeIsBoundByTheLastReadThatShowedIt() throws {
    try withHostSession { service in
      let taken = nowMs() - 10_000
      read(service, at: taken, onSite: .host("mini"))

      record(service, "stopped")

      #expect(bound(service) == taken)
    }
  }

  // MARK: Only the first end of a claude counts

  /// The stopped claude still sends its SessionEnd. The hook of a host can arrive once sbd has already started the
  /// next claude.
  @Test(arguments: Place.allCases, [false, true])
  func theSessionEndAfterAStopKeepsTheBoundOfTheStop(_ place: Place, relaunched: Bool) throws {
    try withSession(place) { service, _ in
      let taken = nowMs() - 10_000
      read(service, at: taken, onSite: place.site)
      record(service, "stopped")
      if relaunched { record(service, "resumed") }

      try end(service, "other", from: place)

      #expect(bound(service) == taken)
    }
  }

  /// The app sends no keys to the pane before the SessionStart. A crash, a relaunch, and the death of the new claude
  /// can fit between two lists, and the app must still learn when the first claude ended.
  @Test func anExitBeforeTheSessionStartKeepsTheBoundOfTheClaudeBefore() throws {
    let (b, _) = try liveSession()
    let taken = nowMs() - 10_000
    read(b.service, at: taken)
    record(b.service, "exited")
    record(b.service, "resumed", ["prompt": "go"])

    record(b.service, "exited")

    #expect(bound(b.service) == taken - Self.margin)
  }

  /// Accepted: sbd can't tell the late hook of the claude before from the hook of the claude that runs. It ends
  /// `live`, and the bound moves to the last sighting of the new claude.
  @Test func aLateSessionEndOfTheClaudeBeforeMovesTheBoundOnceTheNextClaudeReported() throws {
    try withSession(.host) { service, _ in
      let now = nowMs()
      read(service, at: now - 10_000, onSite: .host("mini"))
      record(service, "exited")
      service.queue.sync {
        service.entries[id]?.facts.apply(event("resumed", now - 5_000))
        service.entries[id]?.facts.apply(event("SessionStart", now - 4_000, ["source": "resume"]))
      }
      read(service, at: now - 1_000, onSite: .host("mini"))

      try end(service, "other", from: .host, clock: now - 9_000)

      #expect(isLive(service) == false)
      #expect(bound(service) == now - 4_000)
    }
  }

  /// claude keeps running across both.
  @Test(arguments: ["clear", "resume"], [false, true])
  func aSessionEndThatKeepsClaudeChangesNothing(_ reason: String, afterACrash: Bool) throws {
    let (b, launch) = try liveSession()
    if afterACrash {
      record(b.service, "exited")
      record(b.service, "resumed")
      record(b.service, "SessionStart", ["source": "resume"])
    }
    read(b.service, at: nowMs() + 10_000)

    record(b.service, "SessionEnd", ["reason": .string(reason)])

    #expect(bound(b.service) == (afterACrash ? launch : nil))
  }

  // MARK: An end between the two hooks of a conversation change

  /// How a claude ends after the SessionEnd of `/clear` or `/resume` and before the SessionStart that follows.
  enum Ender: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case tick, launch, stopped, sessionEnd, onPurpose
  }

  /// That SessionEnd ends `facts.live`, and the app still has the keys that it sent while its list said live.
  @Test(arguments: ["clear", "resume"], Ender.allCases)
  func aClaudeThatEndsBetweenTheHooksOfAConversationChangeIsBoundAsAnyOther(_ reason: String, _ ender: Ender) throws {
    let (b, _) = try liveSession()
    let taken = nowMs() - 10_000
    read(b.service, at: taken)
    read(b.service, at: taken + 1_000, row: nil, claude: nil)
    record(b.service, "SessionEnd", ["reason": .string(reason)])
    try #require(isLive(b.service) == false)
    try #require(bound(b.service) == nil)

    var expected: Int64? = taken - Self.margin
    switch ender {
    case .tick: try b.tick()
    case .launch: try onQueue(b.service) { b.service.settleExitedLaunch(id) }
    case .stopped:
      record(b.service, "stopped")
      expected = taken
    case .sessionEnd: record(b.service, "SessionEnd", ["reason": "other"])
    case .onPurpose:
      record(b.service, "SessionEnd", ["reason": "prompt_input_exit"])
      expected = nil
    }

    let found = [.tick, .launch].contains(ender)
    #expect(try b.events(id, ["exited"]).count == (found ? 1 : 0))
    #expect(bound(b.service) == expected)

    try b.tick()
    #expect(try b.events(id, ["exited"]).count == (found ? 1 : 0))
    #expect(bound(b.service) == expected)
  }

  /// What the session's claude last did.
  struct Ran: Sendable, CustomTestStringConvertible {
    var testDescription: String
    /// The events after the SessionStart, as kinds and SessionEnd reasons.
    var then: [String]
    var mayRun: Bool
  }

  /// sbd opens a host's link, and so finds a crash there, only for a session whose claude may run. The SessionEnd of
  /// `/clear` or `/resume` ends `facts.live`, and claude runs on.
  @Test(
    arguments: [
      Ran(testDescription: "live", then: [], mayRun: true),
      Ran(testDescription: "between the hooks of /clear", then: ["clear"], mayRun: true),
      Ran(testDescription: "between the hooks of /resume", then: ["resume"], mayRun: true),
      Ran(testDescription: "after /clear", then: ["clear", "SessionStart"], mayRun: true),
      Ran(testDescription: "ended", then: ["other"], mayRun: false),
      Ran(testDescription: "ended between the hooks of /clear", then: ["clear", "exited"], mayRun: false),
    ], [false, true])
  func aClaudeBetweenTheHooksOfAConversationChangeMayRun(_ ran: Ran, restarted: Bool) throws {
    let (b, _) = try liveSession()
    for kind in ran.then {
      switch kind {
      case "SessionStart": record(b.service, kind, ["source": "clear"])
      case "exited": record(b.service, kind)
      default: record(b.service, "SessionEnd", ["reason": .string(kind)])
      }
    }
    if restarted { try b.service.reload(id) }

    let entry = try #require(b.service.queue.sync { b.service.entries[id] })

    #expect(b.service.mayRunClaude(entry) == ran.mayRun)
  }

  /// sbd rebuilds the facts from the event log when it starts.
  @Test(arguments: ["clear", "resume"])
  func aRestartBetweenTheHooksOfAConversationChangeKeepsTheExit(_ reason: String) throws {
    let (b, _) = try liveSession()
    let taken = nowMs() - 10_000
    read(b.service, at: taken)
    read(b.service, at: taken + 1_000, row: nil, claude: nil)
    record(b.service, "SessionEnd", ["reason": .string(reason)])
    try b.service.reload(id)
    try #require(isLive(b.service) == false)

    try b.tick()

    // The restart forgot the read, and the read at its start showed no claude.
    #expect(try b.events(id, ["exited"]).count == 1)
    #expect(bound(b.service) == (try #require(try b.events(id, ["started"]).first).t))
  }

  /// The hook of a host can arrive after its claude ended, and that claude's end already has its bound.
  @Test(arguments: ["clear", "resume"])
  func aConversationChangeOfAClaudeThatEndedSetsNoBoundLater(_ reason: String) throws {
    let (b, launch) = try liveSession()
    record(b.service, "exited")
    record(b.service, "SessionEnd", ["reason": .string(reason)])
    read(b.service, at: nowMs())
    read(b.service, at: nowMs() + 1_000, row: nil, claude: nil)

    try b.tick()
    record(b.service, "stopped")

    #expect(try b.events(id, ["exited"]).count == 1)
    #expect(bound(b.service) == launch)
  }

  @Test(arguments: ["clear", "resume"])
  func aCrashAfterTheConversationChangeIsBoundAsAnyOther(_ reason: String) throws {
    let (b, _) = try liveSession()
    record(b.service, "SessionEnd", ["reason": .string(reason)])
    record(b.service, "SessionStart", ["source": .string(reason)])
    let taken = nowMs() - 10_000
    read(b.service, at: taken)

    record(b.service, "exited")

    #expect(bound(b.service) == taken - Self.margin)
  }

  // MARK: When the bound changes

  @Test func theBoundStaysWhileClaudeStaysStopped() throws {
    let (b, launch) = try liveSession()
    record(b.service, "exited")

    var shown: [Int64?] = []
    for _ in 0..<3 {
      try b.tick()
      shown.append(bound(b.service))
    }

    #expect(shown == [launch, launch, launch])
  }

  @Test func aRelaunchKeepsTheBoundAndASecondCrashGivesANewOne() throws {
    let (b, _) = try liveSession()
    let first = nowMs() - 10_000
    read(b.service, at: first)
    record(b.service, "exited")
    record(b.service, "resumed")
    record(b.service, "SessionStart", ["source": "resume"])
    #expect(bound(b.service) == first - Self.margin)

    let second = nowMs() + 10_000
    read(b.service, at: second)
    #expect(bound(b.service) == first - Self.margin)
    record(b.service, "exited")

    #expect(bound(b.service) == second - Self.margin)
  }

  // MARK: Which claude counts as ended

  /// The claude process that the read shows in the live pane.
  static let present: [Named<Int?>] = [Named("starting", nil), Named("running", 4242)]

  @Test(arguments: present)
  func anOpenOfAClaudeThatIsThereRecordsNoExit(_ claude: Named<Int?>) throws {
    let (b, _) = try liveSession()
    read(b.service, at: nowMs(), claude: claude.value)
    let state = b.service.queue.sync { b.service.claudeState(id) }
    let expected = claude.value.map(Service.ClaudeState.running) ?? .starting
    try #require(state == expected)

    try onQueue(b.service) {
      try b.service.openSession(id)
      b.service.settleExitedLaunch(id)
    }

    #expect(try b.events(id, ["exited"]).isEmpty)
    #expect(isLive(b.service) == true)
    #expect(bound(b.service) == nil)
  }

  /// The link's state changes off the state queue, so a drop can land at any point of a read of claude's state (#1203).
  /// A single drop can miss a wrong answer, so the test drops the link several times.
  @Test func aLinkThatDropsWhileSbdReadsClaudesStateNeverShowsTheClaudeAsGone() throws {
    let mini = SiteKey.host("mini")
    try withReadyService { _, service, _ in
      let link = try #require(service.sites.link(mini))
      let site = try #require(service.sites.site(mini))
      service.queue.sync { service.entries[id] = Service.Entry(session: hostSession()) }
      for _ in 0..<5 {
        link.connect()
        try #require(waitUntil(seconds: 10) { link.status.state == .connected }, "\(link.status)")
        let epoch = try site.prepare().epoch
        read(service, at: nowMs(), onSite: mini, connection: epoch)
        try service.queue.sync {
          service.siteStates[mini]?.reconciledOn = epoch
          let running = Service.ClaudeState.running(4242)
          try #require(service.claudeState(id) == running)
          DispatchQueue.global().async { link.disconnect() }
          let deadline = Date().addingTimeInterval(10)
          var state = running
          while state == running, Date() < deadline { state = service.claudeState(id) }
          #expect(state == .unknown)
        }
      }
    }
  }

  /// The claude can still run on a host that sbd hasn't read, also when its start is queued.
  @Test func anOpenAndAQueuedStartOnAnUnreadHostRecordNoExit() throws {
    try withHostSession { service in
      try #require(service.queue.sync { service.claudeState(id) } == .unknown)

      try onQueue(service) {
        try service.openSession(id)
        service.settleExitedLaunch(id)
        service.queueStart(id, trigger: .open)
        service.runQueuedStarts(now: nowMs())
      }

      let exits = try service.queue.sync { try service.store.events(session: id, kinds: ["exited"]) }
      #expect(exits.isEmpty)
      let summary = service.queue.sync { service.summary(id) }
      #expect(summary.live)
      #expect(summary.queued == true)
      #expect(summary.keysLostSince == nil)
    }
  }

  /// A session on the host mini whose claude reported SessionStart. sbd has not read the host.
  private func withHostSession(_ body: (Service) throws -> Void) throws {
    try withHostService { service, _ in
      let s = hostSession()
      try service.store.save(s)
      service.queue.sync {
        service.entries[id] = Service.Entry(session: s)
        service.entries[id]?.facts.apply(event("SessionStart", 1_000, ["source": "startup"]))
      }
      try body(service)
    }
  }

  // MARK: The exit comes before the launch

  /// A start that queued while its host was unread never went through `settleExitedLaunch`.
  @Test func aQueuedStartRecordsTheExitOfTheOldClaudeFirst() throws {
    let (b, launch) = try liveSession()
    let mark = try #require(try b.events().last).id
    b.service.queue.sync { b.service.queueStart(id, trigger: .open) }
    try #require(isLive(b.service) == true)

    try onQueue(b.service) {
      b.service.runQueuedStarts(now: nowMs())
    }

    let kinds = try b.events(id, ["exited", "started", "resumed"]).filter { $0.id > mark }.map(\.kind)
    #expect(kinds == ["exited", "started"])
    #expect(isLive(b.service) == false)
    #expect(bound(b.service) == launch)
  }

  /// Who finds that claude exited at its account dialog.
  enum DialogFinder: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case tick, launch, send
  }

  /// The live cap of 0 queues each start, so the prompt can't leave the queue.
  @Test(arguments: DialogFinder.allCases)
  func thePromptOfAnOpenDialogGoesBackOnceAndBeforeTheExit(_ finder: DialogFinder) throws {
    let b = try SaveBench()
    try b.add(b.work())
    try b.service.queue.sync {
      b.service.liveCap = 0
      let sent = try recordResume(b.service, with: LaunchPromptRequeueTests.prompt)
      b.service.record(id, "SessionStart", ["source": "resume"])
      let launch = try #require(b.service.entries[id]?.facts.lastLaunch)
      _ = try LaunchPromptRequeueTests.recordAccountDialog(b.service, sent, launch: launch)
    }

    switch finder {
    case .tick: try b.tick()
    case .launch: try onQueue(b.service) { try b.service.launch(id, prompt: nil, trigger: .open) }
    case .send: try onQueue(b.service) { _ = try b.service.deliver(id, "next", by: .you, trigger: .send) }
    }

    // The first check shows what the finder left. A later tick would record a missing exit itself.
    for tickedAgain in [false, true] {
      if tickedAgain { try b.tick() }
      #expect(try b.events(id, ["account_closed", "exited"]).map(\.kind) == ["account_closed", "exited"])
      let pending = b.service.queue.sync { b.service.entries[id]?.pending.map(\.text) }
      #expect(pending == [LaunchPromptRequeueTests.prompt] + (finder == .send ? ["next"] : []))
    }
  }

  // MARK: A request finds the exit as a tick does

  /// A request to a session whose claude crashed.
  enum LateRequest: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case send, resume, choice
  }

  /// What a request left behind: the events since the crash and the messages that wait.
  private struct Outcome: Equatable {
    var kinds: [String]
    var pending: [String]
    var queued: Bool
    var live: Bool
  }

  private func outcome(_ request: LateRequest, tickFirst: Bool, full: Bool) throws -> Outcome {
    let b = try SaveBench()
    var s = b.work()
    if request == .resume { s.pause = Pause(by: .you, since: 1) }
    try b.add(s)
    let start = nowMs() - 60_000
    b.service.queue.sync {
      if full { b.service.liveCap = 0 }
      var turn = [event("SessionStart", start, ["source": "startup"])]
      // Without a card, a finished turn would start a call that writes its summary.
      if request == .choice {
        turn += [event("UserPromptSubmit", start + 1_000, ["prompt": "go"]), stop(2, start + 2_000, "Pushed.")]
      }
      for e in turn { b.service.entries[id]?.facts.apply(e) }
    }
    let item = try request == .choice ? card(b.service) : nil
    let mark = try b.events().last?.id ?? 0

    if tickFirst { try b.tick() }
    switch request {
    case .send:
      let sent = AnsweredSummaryCardServiceTests.send(b.service, "go on", [:])
      try #require(sent.ok, "\(sent.error ?? "")")
    case .resume:
      try onQueue(b.service) {
        try b.service.unpause(id, outcome: nil, message: "go on", trigger: .resume, by: .you, from: nil)
      }
    case .choice:
      let chosen = try AnsweredSummaryCardServiceTests.choose(b.service, try #require(item))
      try #require(chosen.ok, "\(chosen.error ?? "")")
    }

    // The tick can note a skipped summary earlier than a request does.
    let kinds = try b.events().filter { $0.id > mark && $0.kind != "triage" }.map(\.kind)
    return b.service.queue.sync {
      let e = b.service.entries[id]
      return Outcome(
        kinds: kinds, pending: e?.pending.map(\.text) ?? [], queued: e?.queuedSince != nil,
        live: e?.facts.live == true)
    }
  }

  private func card(_ service: Service) throws -> TriageItem {
    let set = service.handleOnLargeStack(
      Request(
        op: "summary-set", args: ["session": .string(id), "card": AnsweredSummaryCardServiceTests.card(.ownOption)]))
    try #require(set.ok, "\(set.error ?? "")")
    return try service.shownItem(id)
  }

  @Test(arguments: LateRequest.allCases, [false, true])
  func aRequestLeavesTheSameEventsAndQueueWithOrWithoutATickBeforeIt(_ request: LateRequest, full: Bool) throws {
    var ticked = try outcome(request, tickFirst: true, full: full)
    var direct = try outcome(request, tickFirst: false, full: full)

    try #require(ticked.kinds.first == "exited", "\(ticked.kinds)")
    #expect(direct.kinds.filter { $0 == "exited" }.count == 1)
    #expect(direct.queued == full)
    if request == .resume {
      // A resume ends the pause before it looks at claude, so `unpaused` comes before `exited` only without the tick.
      ticked.kinds.sort()
      direct.kinds.sort()
    }
    #expect(direct == ticked)
  }
}
