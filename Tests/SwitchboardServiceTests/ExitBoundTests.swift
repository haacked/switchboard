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

  /// Installs a read of the panes at `site`, or on this Mac, that shows `row` as the session's Claude pane.
  private func read(
    _ service: Service, at taken: Int64, row: PaneRow? = live(4242), claude: Int? = 4242, onSite site: SiteKey? = nil
  ) {
    service.queue.sync {
      var s = Service.Snapshot()
      s.taken = taken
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

  private func isLive(_ service: Service) -> Bool? { service.queue.sync { service.entries[id]?.facts.live } }

  // MARK: The bound of an exit

  @Test func anExitIsBoundByTheLastReadThatShowedClaudeRunning() throws {
    let (b, _) = try liveSession()
    let taken = nowMs() - 3_000
    read(b.service, at: taken - 1_000)
    read(b.service, at: taken)

    record(b.service, "exited")

    #expect(bound(b.service) == taken)
  }

  /// Each of these sets the snapshot's time to now without a read, and a bound from there would lose text.
  @Test(arguments: [false, true])
  func aPaneThatSbdChangesForAnotherSessionDoesNotMoveTheBound(kills: Bool) throws {
    let (b, _) = try liveSession()
    try b.add(b.work("s2"))
    let taken = nowMs() - 3_000
    read(b.service, at: taken)
    b.service.queue.sync {
      let pane = b.service.paneName("s2", .claude)
      if kills { b.service.markKilled(pane) } else { b.service.markStarting(pane) }
    }

    record(b.service, "exited")

    #expect(bound(b.service) == taken)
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
    let taken = nowMs() - 3_000
    read(b.service, at: taken)
    read(b.service, at: taken + 1_000, row: shown.value.row, claude: shown.value.claude)

    record(b.service, "exited")

    #expect(bound(b.service) == taken)
  }

  /// `install` drops a read that began before the current one.
  @Test func aReadThatSbdDropsDoesNotMoveTheBound() throws {
    let (b, _) = try liveSession()
    let taken = nowMs() - 3_000
    read(b.service, at: taken)
    read(b.service, at: taken - 1_000)

    record(b.service, "exited")

    #expect(bound(b.service) == taken)
  }

  @Test func anExitThatNoReadPrecededIsBoundByTheLaunch() throws {
    let (b, launch) = try liveSession()

    record(b.service, "exited")

    #expect(bound(b.service) == launch)
  }

  /// The read showed the claude of an earlier launch.
  @Test func aReadFromBeforeTheLaunchGivesWayToTheLaunch() throws {
    let (b, launch) = try liveSession()
    read(b.service, at: launch - 1_000)

    record(b.service, "exited")

    #expect(bound(b.service) == launch)
  }

  /// The app sends no keys to the pane before the SessionStart. A crash, a relaunch, and the death of the new claude
  /// can fit between two lists, and the app must still learn when the first claude ended.
  @Test func anExitBeforeTheSessionStartKeepsTheBoundOfTheClaudeBefore() throws {
    let (b, launch) = try liveSession()
    record(b.service, "exited")
    usleep(5_000)
    record(b.service, "resumed", ["prompt": "go"])

    record(b.service, "exited")

    #expect(bound(b.service) == launch)
  }

  @Test func anExitWithNeitherAReadNorALaunchHasNoBound() throws {
    let b = try SaveBench()
    try b.add(b.work())
    record(b.service, "SessionStart", ["source": "startup"])

    record(b.service, "exited")

    #expect(isLive(b.service) == false)
    #expect(bound(b.service) == nil)
  }

  /// The tick finds the crash itself.
  @Test func theTickBoundsTheExitThatItFinds() throws {
    let (b, _) = try liveSession()
    let taken = nowMs() - 3_000
    read(b.service, at: taken)
    read(b.service, at: taken + 1_000, row: nil, claude: nil)

    try b.tick()

    #expect(isLive(b.service) == false)
    #expect(bound(b.service) == taken)
  }

  @Test func aReadOfAHostBoundsTheExitOfItsSession() throws {
    try withHostSession { service in
      let taken = nowMs() - 3_000
      read(service, at: taken, onSite: .host("mini"))

      record(service, "exited")

      #expect(bound(service) == taken)
    }
  }

  // MARK: The bound of a reported end

  /// Which time bounds a reported end.
  enum Bound: String, Sendable {
    /// The event's own time.
    case event
    /// The start of the last read that showed claude running.
    case read
    case launch
  }

  /// An end of a claude on this Mac that sbd was told of. `read` is the start of the last read that showed claude
  /// running, in ms after the launch.
  struct ToldEnd: Sendable, CustomTestStringConvertible {
    var kind: String
    var read: Int64?
    var bound: Bound

    var testDescription: String { "\(kind), read \(read.map { "\($0) ms after the launch" } ?? "never"): \(bound)" }
  }

  /// claude reads no keys once it runs its SessionEnd hook. sbd records `stopped` only once the signal's
  /// command returned, which takes a while on a host, and the user can type into the dying claude's pane until then.
  static let toldEnds = [
    ToldEnd(kind: "SessionEnd", read: 30_000, bound: .event),
    ToldEnd(kind: "SessionEnd", read: nil, bound: .event),
    ToldEnd(kind: "stopped", read: 30_000, bound: .read),
    ToldEnd(kind: "stopped", read: -1_000, bound: .launch),
    ToldEnd(kind: "stopped", read: nil, bound: .launch),
  ]

  @Test(arguments: toldEnds)
  func anEndThatSbdWasToldOfIsBoundByATimeAtWhichClaudeRan(_ told: ToldEnd) throws {
    let (b, launch) = try liveSession()
    if let read = told.read { self.read(b.service, at: launch + read) }

    let end = record(b.service, told.kind, ["reason": "other"])

    try #require(end.t > launch + 30_000)
    switch told.bound {
    case .event: #expect(bound(b.service) == end.t)
    case .read: #expect(bound(b.service) == launch + (told.read ?? 0))
    case .launch: #expect(bound(b.service) == launch)
    }
  }

  /// sbd knows no earlier time at which claude ran.
  @Test func aStopWithNeitherAReadNorALaunchIsBoundByItsOwnTime() throws {
    let b = try SaveBench()
    try b.add(b.work())
    record(b.service, "SessionStart", ["source": "startup"])

    let stop = record(b.service, "stopped")

    #expect(bound(b.service) == stop.t)
  }

  /// The stopped claude still sends its SessionEnd.
  @Test func theSessionEndAfterAStopKeepsTheBoundOfTheStop() throws {
    let (b, launch) = try liveSession()
    record(b.service, "stopped")
    usleep(5_000)

    record(b.service, "SessionEnd", ["reason": "other"])

    #expect(bound(b.service) == launch)
  }

  /// The hook of a host can arrive once sbd has already started the next claude.
  @Test func aSessionEndAfterTheRelaunchKeepsTheBoundOfTheStop() throws {
    let (b, launch) = try liveSession()
    record(b.service, "stopped")
    usleep(5_000)
    record(b.service, "resumed")

    record(b.service, "SessionEnd", ["reason": "other"])

    #expect(bound(b.service) == launch)
  }

  /// The user can type into the dead claude's pane while the hook waits for the state queue.
  @Test func aSessionEndThatWaitedForSbdIsBoundByTheTimeItArrived() throws {
    let (b, _) = try liveSession()
    let service = b.service
    let payload: JSON = ["hook_event_name": "SessionEnd", "session_id": "u-s1", "reason": "other"]
    let busy = DispatchSemaphore(value: 0)
    let free = DispatchSemaphore(value: 0)
    service.queue.async {
      busy.signal()
      free.wait()
    }
    busy.wait()
    let sent = nowMs()
    let done = DispatchGroup()
    DispatchQueue.global().async(group: done) {
      _ = try? service.handleHook(["session": .string(id), "payload": payload], caller: .inProcess, hookGone: { false })
    }
    usleep(400_000)
    free.signal()
    done.wait()

    let end = try #require(try b.events(id, ["SessionEnd"]).first)
    try #require(end.t >= sent + 400)
    let shown = try #require(bound(service))
    #expect(shown >= sent)
    #expect(shown < end.t)
  }

  /// A SessionEnd hook of a host. The times are in ms before now.
  struct HostEnd: Sendable, CustomTestStringConvertible {
    var name: String
    /// When the hook ran, by the host's clock. A negative time is after now.
    var hook: Int64
    /// The start of the last read of the host that showed claude running.
    var read: Int64?
    /// Whether sbd stored an event for the session after the hook ran and before the hook arrived.
    var laterEvent = false

    var testDescription: String { name }
  }

  /// `applyHostEvent` moves a hook to the time of the session's last event, which can be after the user typed into
  /// the dead claude's pane. A bound from the read before the hook would put the `/exit` that the user typed on a card.
  static let hostEnds = [
    HostEnd(name: "a later event, and a read before the hook", hook: 3_000, read: 5_000, laterEvent: true),
    HostEnd(name: "a later event, and no read", hook: 3_000, read: nil, laterEvent: true),
    HostEnd(name: "a read before the hook", hook: 3_000, read: 5_000),
    HostEnd(name: "a read after the hook", hook: 3_000, read: 1_000),
    HostEnd(name: "a host whose clock is ahead", hook: -60_000, read: 5_000),
  ]

  @Test(arguments: hostEnds)
  func theSessionEndOfAHostIsBoundByTheTimeOfItsHook(_ end: HostEnd) throws {
    try withHostSession { service in
      let now = nowMs()
      if let read = end.read { self.read(service, at: now - read, onSite: .host("mini")) }
      if end.laterEvent { record(service, "renamed") }
      let digits = String((now - end.hook) * 1_000_000)
      let hook = try #require(
        HostEventID("\(String(repeating: "0", count: 20 - digits.count))\(digits)-77-a1b2"))
      let payload: JSON = ["hook_event_name": "SessionEnd", "session_id": "u-s1", "reason": "other"]

      let applied = try #require(try service.queue.sync { try service.applyHostEvent(id, hook, payload) })

      if end.laterEvent { try #require(applied.event.t >= now) }
      #expect(bound(service) == (end.hook < 0 ? applied.event.t : now - end.hook))
    }
  }

  /// sbd records the stop of a host's claude only after ssh answers.
  @Test func theStopOfAHostsClaudeIsBoundByTheLastReadThatShowedIt() throws {
    try withHostSession { service in
      let taken = nowMs() - 3_000
      read(service, at: taken, onSite: .host("mini"))

      record(service, "stopped")

      #expect(bound(service) == taken)
    }
  }

  /// claude keeps running across both.
  @Test(arguments: ["clear", "resume"], [false, true])
  func aSessionEndThatKeepsClaudeChangesNothing(_ reason: String, afterACrash: Bool) throws {
    let (b, launch) = try liveSession()
    if afterACrash {
      record(b.service, "exited")
      usleep(5_000)
      record(b.service, "resumed")
      record(b.service, "SessionStart", ["source": "resume"])
    }

    record(b.service, "SessionEnd", ["reason": .string(reason)])

    #expect(bound(b.service) == (afterACrash ? launch : nil))
  }

  // MARK: An end between the two hooks of a conversation change

  /// How a claude ends after the SessionEnd of `/clear` or `/resume` and before the SessionStart that follows.
  enum Ender: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case tick, launch, stopped, sessionEnd
  }

  /// That SessionEnd ends `facts.live`, and the app still has the keys that it sent while its list said live.
  @Test(arguments: ["clear", "resume"], Ender.allCases)
  func aClaudeThatEndsBetweenTheHooksOfAConversationChangeGetsABound(_ reason: String, _ ender: Ender) throws {
    let (b, _) = try liveSession()
    let taken = nowMs() - 3_000
    read(b.service, at: taken)
    read(b.service, at: taken + 1_000, row: nil, claude: nil)
    record(b.service, "SessionEnd", ["reason": .string(reason)])
    try #require(isLive(b.service) == false)
    try #require(bound(b.service) == nil)

    var expected = taken
    switch ender {
    case .tick: try b.tick()
    case .launch: try onQueue(b.service) { b.service.settleExitedLaunch(id) }
    case .stopped: record(b.service, "stopped")
    case .sessionEnd: expected = record(b.service, "SessionEnd", ["reason": "other"]).t
    }

    let found = [.tick, .launch].contains(ender)
    #expect(try b.events(id, ["exited"]).count == (found ? 1 : 0))
    #expect(bound(b.service) == expected)

    try b.tick()
    #expect(try b.events(id, ["exited"]).count == (found ? 1 : 0))
    #expect(bound(b.service) == expected)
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
    let taken = nowMs() - 3_000
    read(b.service, at: taken)

    record(b.service, "exited")

    #expect(bound(b.service) == taken)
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
    let first = nowMs() - 3_000
    read(b.service, at: first)
    record(b.service, "exited")
    record(b.service, "resumed")
    record(b.service, "SessionStart", ["source": "resume"])
    #expect(bound(b.service) == first)

    let second = nowMs() + 1_000
    read(b.service, at: second)
    #expect(bound(b.service) == first)
    record(b.service, "exited")

    #expect(bound(b.service) == second)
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
      var s = Session(id: id, name: id, cwd: "/srv/repo", claudeSessionId: "u-s1", created: 5)
      s.host = "mini"
      s.started = true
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
  enum Finder: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case tick, launch, send
  }

  /// The live cap of 0 queues each start, so the prompt can't leave the queue.
  @Test(arguments: Finder.allCases)
  func thePromptOfAnOpenDialogGoesBackOnceAndBeforeTheExit(_ finder: Finder) throws {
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
