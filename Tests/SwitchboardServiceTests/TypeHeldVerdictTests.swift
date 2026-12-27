import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// `Service.heldVerdict`, which decides from sbd's state whether `type-held` may type into a session's Claude pane.
/// Each test starts from a session that is ready and changes one condition.
@Suite struct TypeHeldVerdictTests {
  static let launch: Int64 = 10 * 60_000
  static let start = launch + 1
  static let now = launch + 60_000
  static let pid = 4242

  enum Outcome { case ready, wait, queued, refused }

  /// One condition, and the change that makes it hold for the session `s1`. The change runs on the state queue.
  typealias Condition = Named<@Sendable (Service) -> Void>

  /// Runs `change` on a ready session, and returns the verdict and the reason of a refusal.
  static func verdict(
    launch asked: Int64? = nil, continues: Bool = false, fromQueue: Int64? = nil, at time: Int64 = now,
    _ change: (Service) -> Void = { _ in }
  ) throws -> (outcome: Outcome, reason: String?) {
    var result: (Outcome, String?) = (.ready, nil)
    try withService { service, _ in
      result = service.queue.sync {
        addReadySession(service)
        change(service)
        return read(
          service.heldVerdict("s1", launch: asked, continues: continues, fromQueue: fromQueue, now: time))
      }
    }
    return result
  }

  /// Adds the session `s1`, whose idle claude shows an empty prompt box. It runs on the state queue.
  static func addReadySession(_ service: Service) {
    var entry = Service.Entry(session: makeSession("s1", name: "t"))
    entry.facts.apply(Event(id: 1, session: "s1", t: launch, kind: "resumed", data: ["trigger": "open"]))
    entry.facts.apply(Event(id: 2, session: "s1", t: start, kind: "SessionStart", data: ["source": "resume"]))
    service.entries["s1"] = entry
    showClaude(service)
  }

  static func read(_ verdict: Service.HeldVerdict) -> (Outcome, String?) {
    switch verdict {
    case .ready: (.ready, nil)
    case .wait: (.wait, nil)
    case .queued: (.queued, nil)
    case .refused(let reason): (.refused, reason)
    }
  }

  static func showClaude(_ service: Service) {
    service.mac.snapshot.panes[service.paneName("s1", .claude)] = live(pid)
    service.mac.snapshot.claudePids["s1"] = pid
  }

  // MARK: Ready

  @Test func anIdleSessionIsReady() throws {
    #expect(try Self.verdict().outcome == .ready)
  }

  @Test func theLaunchThatTheTextWasHeldForIsReady() throws {
    #expect(try Self.verdict(launch: Self.launch).outcome == .ready)
  }

  /// These cards show only in the app, so claude's prompt box still takes the text.
  @Test(arguments: [Named("a send card", facts([sendPending()]).cards), Named("an MCP card", [mcpCard()])])
  func aCardWithoutATerminalDialogIsReady(_ cards: Named<[Card]>) throws {
    try #require(!cards.value.isEmpty && cards.value.allSatisfy { !$0.kind.hasTerminalDialog })

    #expect(try Self.verdict { $0.entries["s1"]?.facts.cards = cards.value }.outcome == .ready)
  }

  /// A session that stops on a question defers its card, and the dialog leaves the terminal.
  @Test func aDeferredQuestionCardIsReady() throws {
    var question = fruitCard()
    question.deferred = true
    let cards = [question]

    let verdict = try Self.verdict { $0.entries["s1"]?.facts.cards = cards }

    #expect(verdict.outcome == .ready)
  }

  // MARK: Refused

  private static let call = ToolCall(tool: "Bash", summary: "ls", since: start)

  private static func card(_ name: String, _ card: Card) -> Condition {
    Condition(name) { $0.entries["s1"]?.facts.cards = [card] }
  }

  private static let paused = Condition("a pause") {
    $0.entries["s1"]?.session.pause = Pause(by: .you, since: start)
  }
  private static let stopped = Condition("no Claude pane") {
    $0.mac.snapshot.panes = [:]
    $0.mac.snapshot.claudePids = [:]
  }
  private static let deleted = Condition("a queued removal") {
    $0.entries["s1"]?.session.removal = Removal(
      requested: start, notBefore: start, worktree: false, branch: false, remoteBranch: false, resolve: [])
  }
  /// Only `startHold` covers a reclaim.
  private static let reclaimed = Condition("a reclaim") {
    $0.entries["s1"]?.session.reclaim = Box(
      Reclaim(state: .reclaimed, at: start, repository: "acme/widgets", paths: []))
  }
  private static let capped = Condition("a start that waits for the live cap") { $0.entries["s1"]?.queuedSince = start }
  private static let turn = Condition("a turn that runs") { $0.entries["s1"]?.facts.turnRunning = true }
  private static let permission = Condition("an open permission") { $0.entries["s1"]?.facts.openPermission = call }

  static let refusals: [Condition] = [
    Condition("a Codex session") { $0.entries["s1"]?.session.agent = .codex },
    deleted,
    Condition("an rm that runs") { $0.removing.insert("s1") },
    Condition("a done that removes the worktree") { $0.doneWorktreeHeld.insert("s1") },
    paused,
    // Only `messageHold` covers a pause that waits for the end of the turn.
    Condition("a pause at the end of the turn") {
      let pause = Pause(by: .claude, reason: "wait for Alex", since: start)
      $0.entries["s1"]?.session.atTurnEnd = Box(.pause(pause, requested: start))
    },
    reclaimed, stopped,
    Condition("a dead Claude pane") {
      $0.mac.snapshot.panes[$0.paneName("s1", .claude)] = PaneRow(pid: pid, dead: true, clients: 0)
    },
    turn,
    permission,
    Condition("an open question") {
      $0.entries["s1"]?.facts.openQuestion = ToolCall(tool: "AskUserQuestion", summary: "Which?", since: start)
    },
    card("a permission card", bashCard("ls")),
    card("a question card", fruitCard()),
    card(
      "a trust card",
      Card(trustDialog: Event(id: 7, session: "s1", t: start, kind: "trust_dialog", data: ["folder": "/w"]))),
    card(
      "a new MCP servers card",
      Card(
        serversDialog: Event(
          id: 7, session: "s1", t: start, kind: "servers_dialog", data: ["count": 1, "servers": ["solo"]]))),
  ]

  @Test(arguments: refusals)
  func theVerdictRefuses(_ condition: Condition) throws {
    let verdict = try Self.verdict(condition.value)

    #expect(verdict.outcome == .refused)
    #expect(verdict.reason?.isEmpty == false)
  }

  /// An earlier launch and a later one both mean that the claude in the pane is not the one that the user saw.
  @Test(arguments: [launch - 1, launch + 1, 0])
  func anotherLaunchIsRefused(_ asked: Int64) throws {
    #expect(try Self.verdict(launch: asked).outcome == .refused)
  }

  @Test func aLaunchIsRefusedForASessionThatNeverLaunched() throws {
    let verdict = try Self.verdict(launch: Self.launch) { $0.entries["s1"]?.facts.lastLaunch = nil }

    #expect(verdict.outcome == .refused)
  }

  // MARK: The launch in the list of sessions

  /// The app compares this launch with the one in the reply of `type-held`, so both must name the last start. The
  /// summary goes through JSON, as it does on its way to the app.
  @Test func theSummaryNamesTheLastLaunch() throws {
    try withService { service, _ in
      service.queue.sync { service.entries["s1"] = Service.Entry(session: makeSession("s1", name: "t")) }
      func launch(after event: Event? = nil) throws -> Int64? {
        let summary = service.queue.sync {
          if let event { service.entries["s1"]?.facts.apply(event) }
          return service.summary("s1")
        }
        return try JSONCoding.convert(summary, to: SessionSummary.self).launch
      }
      let launches = [
        try launch(),
        try launch(after: event("started", Self.launch)),
        try launch(after: event("SessionStart", Self.start)),
        try launch(after: event("SessionEnd", Self.start + 1)),
        try launch(after: event("resumed", Self.now)),
      ]

      #expect(launches == [nil, Self.launch, Self.launch, Self.launch, Self.now])
    }
  }

  // MARK: Wait

  private static let starting = Condition("a login shell that loads") { $0.mac.snapshot.claudePids = [:] }
  private static let pending = Condition("a queued message") {
    $0.entries["s1"]?.pending = [Service.QueuedMessage(text: "next", sent: nil)]
  }
  private static let noStart = Condition("no SessionStart in this launch") {
    $0.entries["s1"]?.facts.lastLaunch = start + 1
  }

  static let waits: [Condition] = [
    starting, pending, noStart,
    Condition("a message in flight") { $0.entries["s1"]?.inFlight = Service.InFlight(now - 1_000) },
  ]

  @Test(arguments: waits)
  func theVerdictWaits(_ condition: Condition) throws {
    #expect(try Self.verdict(condition.value).outcome == .wait)
  }

  /// A message that arrived after the first part of the held text waits for the prompt box to empty, so the rest of
  /// the text must not wait for the message. Every other reason still holds for the rest.
  @Test(arguments: waits + refusals + [capped])
  func theRestOfHeldTextWaitsOnlyForNoQueuedMessage(_ condition: Condition) throws {
    let first = try Self.verdict(launch: Self.launch, condition.value)
    let rest = try Self.verdict(launch: Self.launch, continues: true, condition.value)

    if condition.testDescription == Self.pending.testDescription {
      #expect(first.outcome == .wait)
      #expect(rest.outcome == .ready)
    } else {
      #expect(rest.outcome == first.outcome)
      #expect(rest.reason == first.reason)
    }
  }

  @Test func theVerdictWaitsUntilThePromptSettles() throws {
    let settled = Self.start + Int64(Config().pasteSettleSeconds * 1000)

    #expect(try Self.verdict(at: settled - 1).outcome == .wait)
    #expect(try Self.verdict(at: settled).outcome == .ready)
  }

  @Test(.timeLimit(.minutes(1)))
  func aSessionWhoseHostDidNotAnswerWaits() throws {
    try withHostService { service, _ in
      let outcome = service.queue.sync { () -> Outcome in
        var session = makeSession("s1", name: "t")
        session.host = "mini"
        var entry = Service.Entry(session: session)
        entry.facts.apply(Event(id: 1, session: "s1", t: Self.launch, kind: "resumed"))
        entry.facts.apply(Event(id: 2, session: "s1", t: Self.start, kind: "SessionStart", data: ["source": "resume"]))
        service.entries["s1"] = entry
        return Self.read(service.heldVerdict("s1", launch: nil, now: Self.now)).0
      }

      #expect(outcome == .wait)
    }
  }

  // MARK: A queued start

  /// A start that waits for the live cap has no claude yet.
  private static func queueStart(_ service: Service) {
    stopped.value(service)
    capped.value(service)
  }

  @Test(arguments: [nil, start])
  func aQueuedStartIsNoRefusalForTextThatNamesNoLaunch(fromQueue: Int64?) throws {
    #expect(try Self.verdict(fromQueue: fromQueue, Self.queueStart).outcome == .queued)
  }

  /// A launch or a pane ties the text to a claude that is gone.
  @Test(arguments: [(launch, false), (launch, true), (nil, true)] as [(Int64?, Bool)])
  func aQueuedStartRefusesTextThatIsTiedToAnEarlierClaude(_ asked: Int64?, continues: Bool) throws {
    let verdict = try Self.verdict(launch: asked, continues: continues, Self.queueStart)

    #expect(verdict.outcome == .refused)
    #expect(verdict.reason?.isEmpty == false)
  }

  @Test(arguments: [paused, deleted, reclaimed])
  func aRefusalComesBeforeAQueuedStart(_ refusal: Condition) throws {
    let expected = try #require(try Self.verdict(refusal.value).reason)

    let both = try Self.verdict {
      Self.queueStart($0)
      refusal.value($0)
    }

    #expect(both.outcome == .refused)
    #expect(both.reason == expected)
  }

  /// The start that the text waited for can run, stop, and queue again before the app asks.
  @Test func anotherQueuedStartRefusesTheText() throws {
    let verdict = try Self.verdict(fromQueue: Self.start - 1, Self.queueStart)

    #expect(verdict.outcome == .refused)
    #expect(verdict.reason == Self.otherStart)
  }

  private static let otherStart = "claude's start is not the one that your text waited for"

  /// The user typed for the claude that the queued start runs. Another start since then can be anyone's, also one that
  /// an earlier queued start ran.
  @Test(arguments: [nil, start - 1, start + 1])
  func onlyTheLaunchFromTheQueueTakesTextThatWaitedInIt(other: Int64?) throws {
    let queued = try Self.verdict(fromQueue: Self.start) { $0.entries["s1"]?.startedFromQueue = Self.start }
    let refused = try Self.verdict(fromQueue: Self.start) { $0.entries["s1"]?.startedFromQueue = other }

    #expect(queued.outcome == .ready)
    #expect(refused.outcome == .refused)
    #expect(refused.reason == Self.otherStart)
  }

  @Test(arguments: [start, nil])
  func textThatWaitedInTheQueueWaitsOnlyForTheClaudeFromIt(startedFromQueue: Int64?) throws {
    let verdict = try Self.verdict(fromQueue: Self.start) {
      Self.starting.value($0)
      $0.entries["s1"]?.startedFromQueue = startedFromQueue
    }

    #expect(verdict.outcome == (startedFromQueue == nil ? .refused : .wait))
  }

  /// A stop also clears `startedFromQueue`, so the user must read about the stop.
  @Test func aStoppedClaudeGivesItsOwnReasonToTextThatWaitedInTheQueue() throws {
    let expected = try #require(try Self.verdict(Self.stopped.value).reason)

    #expect(try Self.verdict(fromQueue: Self.start, Self.stopped.value).reason == expected)
  }

  // MARK: An open that keeps the queue

  @Test func anOpenThatKeepsTheQueueChangesNothingOfAQueuedStart() throws {
    try withService { service, _ in
      let entry = try service.queue.sync { () -> Service.Entry in
        Self.addReadySession(service)
        Self.queueStart(service)
        service.entries["s1"]?.queuedTrigger = .pending
        service.entries["s1"]?.lastOpened = 11
        service.entries["s1"]?.lastViewed = 12
        try service.openSession("s1", keepsQueue: true)
        return try #require(service.entries["s1"])
      }

      #expect(entry.queuedSince == Self.start)
      #expect(entry.queuedTrigger == .pending)
      #expect(entry.jumpedAt == nil)
      #expect(entry.lastOpened == 11)
      #expect(entry.lastViewed == 12)
    }
  }

  @Test(arguments: [true, false])
  func anOpenOfASessionThatIsNotQueuedRecordsTheView(keepsQueue: Bool) throws {
    try withService { service, _ in
      let entry = try service.queue.sync { () -> Service.Entry in
        Self.addReadySession(service)
        try service.openSession("s1", keepsQueue: keepsQueue)
        return try #require(service.entries["s1"])
      }

      #expect(entry.lastOpened > 0)
      #expect(entry.lastViewed == entry.lastOpened)
      #expect(entry.jumpedAt == nil)
    }
  }

  // MARK: A box's first start after a restart

  static let created: Int64 = 77

  /// What the session of a per-session box holds when sbd starts again, and whether sbd queues its first start.
  static let restarts: [Named<(change: @Sendable (inout Service.Entry) -> Void, queued: Bool)>] = [
    Named("a first launch that has not run", ({ _ in }, true)),
    Named("a pause", ({ $0.session.pause = Pause(by: .you, since: start) }, false)),
    Named(
      "a pause at the end of the turn",
      (
        {
          $0.session.atTurnEnd = Box(
            .pause(Pause(by: .claude, reason: "wait for Alex", since: start), requested: start))
        },
        false
      )),
    Named(
      "a reclaim",
      (
        { $0.session.reclaim = Box(Reclaim(state: .reclaimed, at: start, repository: "acme/widgets", paths: [])) },
        false
      )),
    Named("a first launch that ran", ({ $0.session.started = true }, false)),
    Named(
      "a creation that ended",
      ({ $0.facts.box = Box(BoxFact(workspace: "devbox-tester-s1", state: .failed)) }, false)),
  ]

  /// A session with a per-session box whose first claude has not started. It runs on the state queue.
  static func addBoxSession(_ service: Service, _ id: String, created: Int64 = created) {
    var session = makeSession(id, name: id)
    session.created = created
    session.box = Box(BoxRecord(workspace: "devbox-tester-\(id)"))
    service.entries[id] = Service.Entry(session: session)
  }

  /// A pause or a reclaim dropped the queued start before the restart.
  @Test(arguments: restarts)
  func aRestartQueuesABoxsFirstStartOnlyForASessionThatMayStart(
    _ row: Named<(change: @Sendable (inout Service.Entry) -> Void, queued: Bool)>
  ) throws {
    try withService { service, _ in
      let entry = try service.queue.sync { () -> Service.Entry in
        Self.addBoxSession(service, "s1")
        var entry = try #require(service.entries["s1"])
        row.value.change(&entry)
        service.entries["s1"] = entry
        service.resumeBoxSessions()
        return try #require(service.entries["s1"])
      }

      #expect((entry.queuedSince != nil) == row.value.queued)
      #expect(entry.queuedTrigger == (row.value.queued ? .create : nil))
    }
  }

  /// The time of a queued start names it. A start that a resume queued after a pause must not get the name of the
  /// start that the pause dropped, and the starts keep the order in which their sessions were created.
  @Test func eachRestartNamesTheFirstStartsAnewAndKeepsTheirOrder() throws {
    try withService { service, _ in
      let ids = ["s3", "s1", "s2", "s4"]
      let names = try service.queue.sync { () -> [[Int64]] in
        for (id, created) in zip(ids, [10, 20, 30, 30] as [Int64]) { Self.addBoxSession(service, id, created: created) }
        return try (0..<2).map { _ in
          service.resumeBoxSessions()
          let names = try ids.map { try #require(service.entries[$0]?.queuedSince) }
          usleep(20_000)
          return names
        }
      }

      for round in names { #expect(round == round.sorted() && Set(round).count == ids.count) }
      #expect(Set(names[0]).isDisjoint(with: names[1]))
      #expect(try #require(names[0].first) > Self.created)
    }
  }

  // MARK: The account dialog

  /// The verdict for a session that sbd moved to another account and resumed, after sbd noted `screens`.
  static func movedVerdict(after screens: [String]) throws -> (outcome: Outcome, reason: String?) {
    var result: (Outcome, String?) = (.ready, nil)
    try withService { service, _ in
      let launch = try AccountDialogServiceTests.movedAndResumed(service)
      result = service.queue.sync {
        showClaude(service)
        for screen in screens { service.noteAccountDialog("s1", launch: launch, screen: screen) }
        return read(service.heldVerdict("s1", launch: launch, now: nowMs() + 60_000))
      }
    }
    return result
  }

  /// sbd has not yet seen claude past the dialog. A refusal here would lose the first text of every moved session.
  @Test func aMovedLaunchWithoutACardWaits() throws {
    #expect(try Self.movedVerdict(after: []).outcome == .wait)
  }

  @Test func aMovedLaunchWithAnAccountCardIsRefused() throws {
    #expect(try Self.movedVerdict(after: [AccountDialogServiceTests.dialogScreen()]).outcome == .refused)
  }

  @Test func aMovedLaunchPastTheDialogIsReady() throws {
    let prompt = AccountDialogServiceTests.promptScreen

    #expect(try Self.movedVerdict(after: [prompt, prompt]).outcome == .ready)
  }

  // MARK: The order

  static let refusedBeforeWait: [(Condition, Condition)] = [
    (deleted, starting), (paused, pending), (turn, noStart), (permission, pending),
  ]

  @Test(arguments: refusedBeforeWait)
  func aRefusalComesBeforeAWait(_ refusal: Condition, _ wait: Condition) throws {
    try #require(try Self.verdict(wait.value).outcome == .wait)

    let both = try Self.verdict {
      refusal.value($0)
      wait.value($0)
    }

    #expect(both.outcome == .refused)
  }

  /// A new launch that is still starting must refuse text that was held for the old one.
  @Test func anotherLaunchIsRefusedWhileClaudeStarts() throws {
    #expect(try Self.verdict(launch: Self.launch - 1, Self.starting.value).outcome == .refused)
  }

  static let firstReasons: [(Condition, Condition)] = [(deleted, paused), (paused, stopped), (stopped, permission)]

  /// A pause also stops claude, so the user must read about the pause.
  @Test(arguments: firstReasons)
  func theFirstReasonWins(_ first: Condition, _ second: Condition) throws {
    let expected = try #require(try Self.verdict(first.value).reason)
    try #require(try Self.verdict(second.value).reason != expected)

    let both = try Self.verdict {
      second.value($0)
      first.value($0)
    }

    #expect(both.reason == expected)
  }

  // MARK: Held text that the prompt box has not shown

  /// What a message's paste finds: the held text that `type-held` left unseen, the launch that claude runs in, and the
  /// time since the paste of the held text.
  struct Unseen: CustomTestStringConvertible, Sendable {
    var testDescription: String
    var pastedIn: Int64? = TypeHeldVerdictTests.launch
    var age: Int64 = 1_000
    /// The payload fields of a `UserPromptSubmit` hook that arrives after the paste, or nil for no hook.
    var prompt: [String: JSON]?
    var waits: Bool
  }

  /// A message's paste ends with Enter. It must wait while the box can hold held text that claude has not drawn. What
  /// the message's own read of the screen shows does not count, because another pane can show a draft.
  @Test(arguments: [
    Unseen(testDescription: "no held text", pastedIn: nil, waits: false),
    Unseen(testDescription: "unseen text", waits: true),
    Unseen(testDescription: "an earlier launch got the text", pastedIn: launch - 1, waits: false),
    // A scheduled prompt has the same fields as one from the box, so no prompt ends the wait.
    Unseen(testDescription: "claude got a prompt", prompt: [:], waits: true),
    Unseen(testDescription: "a subagent got a prompt", prompt: ["agent_id": "a1"], waits: true),
    Unseen(
      testDescription: "a background task's result arrived", prompt: ["prompt": "<task-notification>done"], waits: true),
    Unseen(
      testDescription: "an idle notice arrived", prompt: ["prompt": "[Cross-session idle notice] s2"], waits: true),
    Unseen(testDescription: "just under the longest wait", age: Service.unseenHeldMs - 1, waits: true),
    Unseen(testDescription: "the longest wait", age: Service.unseenHeldMs, waits: false),
  ])
  func aMessageWaitsForHeldTextThatTheBoxHasNotShown(_ row: Unseen) throws {
    try withService { service, _ in
      var entry = Service.Entry(session: makeSession("s1", name: "t"))
      entry.facts.apply(Event(id: 1, session: "s1", t: Self.launch, kind: "resumed", data: ["trigger": "open"]))
      entry.unseenHeldText = row.pastedIn.map { Service.UnseenHeldText(launch: $0, since: Self.now) }
      service.queue.sync { service.entries["s1"] = entry }
      if var fields = row.prompt {
        fields["hook_event_name"] = "UserPromptSubmit"
        fields["prompt"] = fields["prompt"] ?? "go"
        let payload = JSON.object(fields)
        _ = try service.queue.sync { try service.hook(["session": "s1", "payload": payload]) }
      }

      let (waits, again) = service.queue.sync {
        let first = service.awaitsHeldText("s1", now: Self.now + row.age)
        // A wait that ended stays ended.
        return (first, service.awaitsHeldText("s1", now: Self.now + 1_000))
      }

      #expect(waits == row.waits)
      #expect(again == row.waits)
    }
  }
}
