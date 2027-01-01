import AppKit
import SwiftUI
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

/// The Operator chat, `oc`, as sbd lists it. Its state, read state, and liveness come from the arguments. It has no
/// triage item, cards, or open prompt.
private func operatorChatItem(
  state: AttentionState = .waiting, replies: Int = 1, unread: Int = 0, live: Bool = true
) -> SessionSummary {
  var s = needsItem("oc", manager: true, state: state)
  s.kind = .operatorChat
  s.name = Manager.operatorChatName
  s.triage = nil
  s.live = live
  s.lastActivity = 10
  s.activity = ChatActivity(replies: replies, unread: unread, lastMessageAt: 10)
  return s
}

/// The Operator chat with a card of `kind` open, and the item that sbd builds from it.
private func operatorChatWaitingOn(_ kind: Card.Kind, state: AttentionState = .needsYou) throws -> SessionSummary {
  try carded(operatorChatItem(state: state), kind: kind)
}

/// Every kind of card that can wait on the user.
private let everyCardKind: [Card.Kind] = [.permission, .question, .trust, .send, .mcp, .script, .localStart]

/// Shapes of an Operator chat that is idle or new. A row that read `state` would show Needs you for several of them.
private let idleOrNewShapes: [Named<SessionSummary>] = {
  var idleAfterQuestion = operatorChatItem(state: .needsYou)
  idleAfterQuestion.triage = TriageItem(title: "Pick one", kind: .decision, summary: "", source: .summary)
  var neverStarted = operatorChatItem(state: .notStarted, replies: 0, live: false)
  neverStarted.lastActivity = 0
  var olderSbd = operatorChatItem(state: .needsYou, replies: 0)
  olderSbd.activity = nil
  return [
    Named("idle after a reply that asked a question", idleAfterQuestion),
    Named("idle after a reply, in Needs you", operatorChatItem(state: .needsYou)),
    Named("waiting", operatorChatItem(state: .waiting)),
    Named("done", operatorChatItem(state: .done)),
    Named("not live", operatorChatItem(state: .needsYou, live: false)),
    Named("new, with no replies", operatorChatItem(state: .needsYou, replies: 0)),
    Named("new, never started", neverStarted),
    Named("from an sbd without read state", olderSbd),
  ]
}()

// MARK: - The row's marks

/// The marks of the sidebar's Operator row: a progress mark during a turn, the orange mark while a card waits on the
/// user, and a blue dot while a reply is unread. The row never shows Needs you because the chat is idle or new.
@Suite struct OperatorRowMarksTests {
  @Test func beforeTheSessionExistsTheRowShowsNoMark() {
    let marks = OperatorRowMarks(nil)

    #expect(marks.trailing == nil)
    #expect(!marks.unreadDot)
  }

  @Test func duringATurnTheRowShowsTheProgressMark() {
    let marks = OperatorRowMarks(operatorChatItem(state: .working))

    #expect(marks.trailing == .working)
  }

  @Test func duringATurnWithNothingUnreadTheRowShowsNoDot() {
    #expect(!OperatorRowMarks(operatorChatItem(state: .working)).unreadDot)
  }

  @Test(arguments: everyCardKind)
  func whileACardWaitsTheRowShowsTheOrangeMark(_ kind: Card.Kind) throws {
    let marks = OperatorRowMarks(try operatorChatWaitingOn(kind))

    #expect(marks.trailing?.needsMeReason != nil, "\(String(describing: marks.trailing))")
  }

  /// A card that waits during a turn still stops the task on the user, so the orange mark wins over progress.
  @Test func aCardThatWaitsDuringATurnShowsTheOrangeMark() throws {
    let marks = OperatorRowMarks(try operatorChatWaitingOn(.question, state: .working))

    #expect(marks.trailing?.needsMeReason != nil, "\(String(describing: marks.trailing))")
  }

  @Test func anUnreadReplyShowsTheBlueDot() {
    #expect(OperatorRowMarks(operatorChatItem(state: .waiting, replies: 2, unread: 1)).unreadDot)
  }

  @Test func anUnreadReplyShowsNoTrailingMarkWhileNoTurnRuns() {
    #expect(OperatorRowMarks(operatorChatItem(state: .waiting, replies: 2, unread: 1)).trailing == nil)
  }

  @Test func anUnreadReplyDuringATurnShowsTheDotAndTheProgressMark() {
    let marks = OperatorRowMarks(operatorChatItem(state: .working, replies: 2, unread: 1))

    #expect(marks.unreadDot)
    #expect(marks.trailing == .working)
  }

  @Test func aReadReplyShowsNoDot() {
    #expect(!OperatorRowMarks(operatorChatItem(state: .waiting, replies: 3, unread: 0)).unreadDot)
  }

  @Test(arguments: idleOrNewShapes)
  func anIdleOrNewChatShowsNoNeedsYouMark(_ shape: Named<SessionSummary>) {
    let marks = OperatorRowMarks(shape.value)

    #expect(marks.trailing?.needsMeReason == nil, "\(String(describing: marks.trailing))")
  }

  @Test(arguments: idleOrNewShapes)
  func anIdleOrNewChatWithNothingUnreadShowsNoMarkAtAll(_ shape: Named<SessionSummary>) {
    let marks = OperatorRowMarks(shape.value)

    #expect(marks.trailing == nil, "\(String(describing: marks.trailing))")
    #expect(!marks.unreadDot)
  }
}

// MARK: - The filters never hide the row

/// The Operator row reads the chat from every listed session, so neither filter nor the sidebar's search field
/// hides it. The Conversations section keeps leaving it out.
@MainActor
@Suite struct OperatorRowFilterTests {
  static let list = BoardModelGroupFilterTests.list + [operatorChatItem()]

  func model(_ groupFilter: GroupFilter = GroupFilter(), org: OrgFilter = OrgFilter()) -> BoardModel {
    let model = orgFilterModel(org, groupFilter: groupFilter)
    model.apply(.success(Self.list), followups: BoardModelGroupFilterTests.followups)
    model.applyGroups(BoardModelGroupFilterTests.groups)
    return model
  }

  @Test(arguments: everyGroupShape)
  func theGroupFilterNeverHidesTheOperatorChat(_ shape: GroupShape) {
    #expect(model(shape.filter).operatorChatSession?.id == "oc")
  }

  @Test func theOrgFilterNeverHidesTheOperatorChat() {
    #expect(model(org: posthogOnly).operatorChatSession?.id == "oc")
  }

  @Test func bothFiltersTogetherNeverHideTheOperatorChat() {
    #expect(model(GroupFilter(keys: ["g3"]), org: OrgFilter(keys: ["nobody"])).operatorChatSession?.id == "oc")
  }

  @Test func aSearchThatMatchesNoSessionLeavesTheOperatorChat() {
    let model = model()

    model.sidebarQuery = "no session has this name"

    #expect(model.operatorChatSession?.id == "oc")
  }

  /// A card that waits while the filters hide every other session still reaches the row's mark.
  @Test func underAFilterTheRowStillShowsAWaitingCard() throws {
    let model = orgFilterModel(OrgFilter(keys: ["nobody"]), groupFilter: GroupFilter(keys: ["g3"]))
    model.apply(.success(BoardModelGroupFilterTests.list + [try operatorChatWaitingOn(.question)]), followups: nil)
    model.applyGroups(BoardModelGroupFilterTests.groups)

    #expect(OperatorRowMarks(model.operatorChatSession).trailing?.needsMeReason != nil)
  }

  @Test func beforeSbdCreatesTheChatThereIsNoSession() {
    #expect(appliedModel(BoardModelGroupFilterTests.list).operatorChatSession == nil)
  }

  @Test func theOperatorChatIsNotOneOfTheSidebarConversations() {
    #expect(!model().sidebarConversations.contains { $0.id == "oc" })
  }
}

// MARK: - The offer row

/// Ways that sbd's `OperatorChat.clearBlocker` refuses a clear.
enum ClearBlockShape: CaseIterable, Sendable, CustomTestStringConvertible {
  case turn, subagent, job, messageOnItsWay, card

  var testDescription: String { "\(self)" }

  /// The blocker that sbd names for this shape.
  func blocker() throws -> String {
    var facts = SessionFacts()
    switch self {
    case .turn: facts.turnRunning = true
    case .subagent: facts.subagents = ["agent-1"]
    case .job: facts.jobs = 1
    case .messageOnItsWay: break
    case .card: facts.cards = [try cardFixture(1, session: "oc", kind: .question)]
    }
    return try #require(OperatorChat.clearBlocker(facts, messageOnItsWay: self == .messageOnItsWay))
  }
}

/// The Operator chat with `hint` as its end hint and `blocker` as sbd's reason that a clear can't run now.
private func operatorChat(state: AttentionState = .waiting, hint: EndHint? = nil, blocker: String? = nil)
  -> SessionSummary
{
  var s = operatorChatItem(state: state)
  s.endHint = hint
  s.clearBlocker = blocker
  return s
}

/// New Task, in the offer row and in the chat's header. It is disabled, with sbd's blocker as its help text, while a
/// clear is blocked. The header shows New Task during a turn, when sbd sends no end hint, so its state comes from
/// the session alone.
@MainActor
@Suite struct OperatorNewTaskTests {
  @Test func withNothingBlockingAClearNewTaskIsEnabled() {
    #expect(!OperatorNewTask(operatorChat()).disabled)
  }

  @Test(arguments: ClearBlockShape.allCases)
  func aBlockedClearDisablesNewTask(_ shape: ClearBlockShape) throws {
    #expect(OperatorNewTask(operatorChat(blocker: try shape.blocker())).disabled)
  }

  @Test(arguments: ClearBlockShape.allCases)
  func aBlockedClearNamesTheBlockerInNewTasksHelp(_ shape: ClearBlockShape) throws {
    let blocker = try shape.blocker()

    let newTask = OperatorNewTask(operatorChat(blocker: blocker))

    #expect(newTask.help.contains(blocker), "\(newTask.help)")
  }

  /// During a turn sbd sends no end hint, so only the header shows New Task, and the turn blocks it.
  @Test func duringATurnWithNoEndHintNewTaskIsDisabled() throws {
    let s = operatorChat(state: .working, hint: nil, blocker: try ClearBlockShape.turn.blocker())

    #expect(OperatorNewTask(s).disabled)
  }

  @Test func newTaskSendsOperatorClearAsTheUser() async {
    let sent = await firstRequest { $0.startNewOperatorTask() }

    #expect(sent.op == "operator-clear")
    #expect(sent.args["caller"] == nil)
  }
}

/// The row above the message field when a task ends: the end hint's text, with New Task and Keep as Conversation.
@Suite struct OperatorOfferTests {
  static let taskHint = EndHint.evaluate(
    .task(TaskDone(t: 5, summary: "Started poller-fixed-order", sessions: [TaskSession(id: "s1", name: "poller")])),
    inTurnOrJob: false, messageOnItsWay: false, needsMe: false, contextTokens: nil, threshold: 0, dismissed: nil)
  static let contextHint = EndHint.evaluate(
    .task(nil), inTurnOrJob: false, messageOnItsWay: false, needsMe: false, contextTokens: 120_000,
    threshold: 100_000, dismissed: nil)

  @Test func withoutAnEndHintThereIsNoOffer() {
    #expect(OperatorOffer(operatorChat(hint: nil)) == nil)
  }

  @Test func theOfferShowsTheTaskHintsText() throws {
    let offer = try #require(OperatorOffer(operatorChat(hint: Self.taskHint)))

    #expect(offer.text == "Started poller-fixed-order. Type a follow-up, or start a new task.")
    #expect(offer.taskKey == EndHint.taskKey(5))
  }

  /// A context hint offers only New Task, because no finished task exists for Keep as Conversation to carry.
  @Test func theOfferShowsTheContextHintsText() throws {
    let hint = try #require(Self.contextHint)

    let offer = try #require(OperatorOffer(operatorChat(hint: hint)))

    #expect(offer.text == hint.text)
    #expect(offer.taskKey == nil)
  }

  /// The summary comes first, so the conversation takes its name from it.
  @Test func theConversationPromptStartsWithTheSummaryAndLinksTheSessions() {
    let task = OperatorTask(
      t: 1, summary: "Fixed the poller", sessions: [OperatorTask.Started(id: "s1", name: "poller", state: nil)])

    let prompt = OperatorOffer.conversationPrompt(task)

    #expect(prompt.hasPrefix("Fixed the poller\n"))
    #expect(prompt.hasSuffix("\n- " + SessionLink.markdown(name: "poller", id: "s1")))
  }

  @Test func theConversationPromptOfATaskWithNoSessionsListsNone() {
    let prompt = OperatorOffer.conversationPrompt(OperatorTask(t: 1, summary: "Answered a question", sessions: []))

    #expect(prompt.hasSuffix("\n- none"))
  }
}

/// The loaded answer of `operator-tasks` when the offer of the task that ended at 5 shows. The view reads the answer
/// after the summary, and a failed read keeps the answer before it.
enum KeptTaskShape: CaseIterable {
  case nothingLoaded, offeredTaskFirst, offeredTaskNotFirst, onlyEarlierTasks

  static func task(_ t: Int64) -> OperatorTask {
    OperatorTask(t: t, summary: "Task \(t)", sessions: [OperatorTask.Started(id: "s\(t)", name: "n\(t)", state: nil)])
  }

  var loaded: [OperatorTask] {
    switch self {
    case .nothingLoaded: []
    case .offeredTaskFirst: [Self.task(5), Self.task(3)]
    case .offeredTaskNotFirst: [Self.task(7), Self.task(5)]
    case .onlyEarlierTasks: [Self.task(3), Self.task(2)]
    }
  }

  /// The time of the task that Keep as Conversation carries, or nil when the row offers no Keep as Conversation.
  var kept: Int64? {
    switch self {
    case .nothingLoaded, .onlyEarlierTasks: nil
    case .offeredTaskFirst, .offeredTaskNotFirst: 5
    }
  }
}

/// Keep as Conversation starts a Manager conversation that carries the task that the offer names. The model reads
/// the offer from the chat's summary and the task from the loaded answer of `operator-tasks`.
@MainActor @Suite struct OperatorKeepAsConversationTests {
  static func model(hint: EndHint?, _ shape: KeptTaskShape) -> BoardModel {
    let model = appliedModel([operatorChat(hint: hint)])
    model.operatorTasks = shape.loaded
    return model
  }

  @Test(arguments: KeptTaskShape.allCases)
  func aTaskOfferKeepsOnlyTheTaskThatItNames(_ shape: KeptTaskShape) {
    let model = Self.model(hint: OperatorOfferTests.taskHint, shape)

    #expect(model.operatorTaskToKeep?.t == shape.kept)
  }

  @Test(arguments: KeptTaskShape.allCases)
  func keepSendsTheNamedTaskOrNothing(_ shape: KeptTaskShape) async {
    let model = Self.model(hint: OperatorOfferTests.taskHint, shape)

    let sent = await firstSent(model) {
      model.keepOperatorTaskAsConversation(shown: OperatorOfferTests.taskHint?.key)
    }

    if let kept = shape.kept {
      #expect(sent.op == "manager")
      #expect(sent.args["new"] == true)
      #expect(sent.args["text"]?.string == OperatorOffer.conversationPrompt(KeptTaskShape.task(kept)))
    } else {
      #expect(sent.op == "stop")
    }
  }

  @Test(arguments: [OperatorOfferTests.contextHint, nil], KeptTaskShape.allCases)
  func anOfferThatNamesNoTaskKeepsNothing(_ hint: EndHint?, _ shape: KeptTaskShape) async {
    let model = Self.model(hint: hint, shape)

    let sent = await firstSent(model) { model.keepOperatorTaskAsConversation(shown: hint?.key) }

    #expect(model.operatorTaskToKeep == nil)
    #expect(sent.op == "stop")
  }

  /// The hint can go from one task to the next in one refresh, and the row redraws after it.
  @Test(arguments: ["task:7", "context:1", nil])
  func aClickOnARowThatShowsAnotherHintKeepsNothing(_ shown: String?) async {
    let model = Self.model(hint: OperatorOfferTests.taskHint, .offeredTaskNotFirst)

    let sent = await firstSent(model) { model.keepOperatorTaskAsConversation(shown: shown) }

    #expect(sent.op == "stop")
  }
}

/// The store can hold more than one Operator chat, and sbd answers `operator-tasks` and `operator-clear` only for
/// the oldest. Only that chat's view shows the Operator's controls, so no control acts from another chat's view.
@MainActor @Suite struct OperatorControlsTests {
  /// The kept chat `oc` and a newer Operator chat `oc2` whose hint names a task.
  static func chats() -> (kept: SessionSummary, other: SessionSummary) {
    var kept = operatorChat()
    kept.created = 1
    var other = operatorChat(hint: OperatorOfferTests.taskHint)
    other.id = "oc2"
    other.created = 2
    return (kept, other)
  }

  @Test func theKeptChatsViewShowsTheControls() {
    let (kept, other) = Self.chats()

    #expect(appliedModel([other, kept]).showsOperatorControls(kept))
  }

  /// The controls are the strip and the header's New Task and ?, so this view has no New Task to click.
  @Test func anotherOperatorChatsViewShowsNoControls() {
    let (kept, other) = Self.chats()

    #expect(!appliedModel([other, kept]).showsOperatorControls(other))
  }

  @Test(arguments: [SessionKind.manager, .chat, .work])
  func noOtherKindOfSessionShowsTheControls(_ kind: SessionKind) {
    var s = needsItem("s1")
    s.kind = kind

    #expect(!appliedModel([operatorChat(), s]).showsOperatorControls(s))
  }

  /// The labels of the header's Operator controls, as the hosted header of `shown` exposes them.
  static func headerControls(
    of shown: SessionSummary, among sessions: [SessionSummary], placement: SessionHeader.Placement = .session
  ) -> [String] {
    let model = appliedModel(sessions)
    let header = SessionHeader(session: shown, placement: placement).environmentObject(model).inlineLinks(model)
    return HostedView(header.frame(width: 1024)).elements.map(\.label)
      .filter { ["New Task", "Show the Operator's help"].contains($0) }.sorted()
  }

  @Test func theKeptChatsHeaderHoldsNewTaskAndHelp() {
    let (kept, other) = Self.chats()

    #expect(Self.headerControls(of: kept, among: [other, kept]) == ["New Task", "Show the Operator's help"])
  }

  /// The controls act on the terminal, so the Inbox shows them only beside it.
  @Test func theInboxShowsTheControlsAboveTheTerminalAndNotAboveACard() {
    let (kept, other) = Self.chats()

    #expect(
      Self.headerControls(of: kept, among: [other, kept], placement: .inboxTerminal)
        == ["New Task", "Show the Operator's help"])
    #expect(Self.headerControls(of: kept, among: [other, kept], placement: .inboxCard) == [])
  }

  @Test func anotherOperatorChatsHeaderHoldsNeitherControl() {
    let (kept, other) = Self.chats()

    #expect(Self.headerControls(of: other, among: [other, kept]) == [])
  }

  /// The labels of the offer's New Task in the hosted strips of `shown`.
  static func offerControls(of shown: SessionSummary, among sessions: [SessionSummary]) -> [String] {
    let model = appliedModel(sessions)
    // `HostedView` records an issue for a view with no elements, and a session can have no strip.
    let strips = VStack {
      Text("Strips")
      SessionStrips(session: shown)
    }
    return HostedView(strips.environmentObject(model).frame(width: 1024)).elements.map(\.label)
      .filter { $0 == "New Task" }
  }

  @Test func theKeptChatsStripsHoldTheOffer() {
    let other = Self.chats().other
    var kept = Self.chats().kept
    kept.endHint = other.endHint

    #expect(Self.offerControls(of: kept, among: [other, kept]) == ["New Task"])
  }

  @Test func anotherOperatorChatsStripsHoldNoOffer() {
    let (kept, other) = Self.chats()

    #expect(Self.offerControls(of: other, among: [other, kept]) == [])
  }

  @Test func theOnlyOperatorChatShowsTheControls() {
    let chat = operatorChat()

    #expect(appliedModel([chat]).showsOperatorControls(chat))
  }
}

/// The chat's strip keeps `operator-tasks` loaded while it is on screen: it reads again while the offer names a task
/// that the answer lacks, and at most one read is outstanding.
@MainActor @Suite struct OperatorTasksLoadTests {
  static let retry = Duration.milliseconds(20)

  /// A model that lists `chat` with nothing selected, as the Inbox's terminal shows it. Its `operator-tasks` reads
  /// fail `failures` times and then answer the task that ended at 5. The counter counts the reads.
  static func model(_ chat: SessionSummary, failures: Int) throws -> (BoardModel, Counter) {
    let model = appliedModel([chat])
    let reads = Counter()
    let answer = try JSON(encoding: KeptTaskShape.offeredTaskFirst.loaded)
    model.send = { op, _ in
      guard op == "operator-tasks" else { return .null }
      if reads.increment() <= failures { throw CancellationError() }
      return answer
    }
    return (model, reads)
  }

  @Test(arguments: [0, 1, 3])
  func aTaskOfferIsReadForUntilItsTaskLoads(failures: Int) async throws {
    let (model, reads) = try Self.model(operatorChat(hint: OperatorOfferTests.taskHint), failures: failures)

    await model.keepOperatorTasksLoaded(retry: Self.retry)

    #expect(model.operatorTaskToKeep?.t == 5)
    #expect(reads.value == failures + 1)
  }

  @Test(arguments: [OperatorOfferTests.contextHint, nil])
  func anOfferThatNamesNoTaskIsReadForOnce(_ hint: EndHint?) async throws {
    let (model, reads) = try Self.model(operatorChat(hint: hint), failures: 0)

    await model.keepOperatorTasksLoaded(retry: Self.retry)
    await pause()

    #expect(reads.value == 1)
  }

  /// SwiftUI cancels the strip's task when the chat changes or the strip leaves the screen.
  @Test func theReadsStopWhenTheStripGoesAway() async throws {
    let (model, reads) = try Self.model(operatorChat(hint: OperatorOfferTests.taskHint), failures: .max)

    let strip = Task { await model.keepOperatorTasksLoaded(retry: Self.retry) }
    await settle { reads.value >= 2 }
    #expect(reads.value >= 2)
    strip.cancel()
    await strip.value
    await settle { !model.operatorTasksRead.running }
    let stopped = reads.value
    await pause()

    #expect(reads.value == stopped)
  }

  /// A refresh sends nothing by itself, whatever is selected.
  @Test func aRefreshReadsNothing() async throws {
    let chat = operatorChat(hint: OperatorOfferTests.taskHint)
    let (model, reads) = try Self.model(chat, failures: 0)
    model.selection = chat.id

    for _ in 0..<2 { model.apply(.success([chat]), followups: nil) }
    await pause()

    #expect(reads.value == 0)
  }

  /// sbd can have answered the outstanding read before the change that a later call is for, so one more read
  /// follows it, however many calls came.
  @Test(arguments: [1, 3])
  func callsDuringAReadStartOneMoreReadWhenItAnswers(calls: Int) async throws {
    let model = appliedModel([operatorChat()])
    let reads = Counter()
    let release = DispatchSemaphore(value: 0)
    model.send = { op, _ in
      guard op == "operator-tasks" else { return .null }
      reads.increment()
      release.wait()
      return .array([])
    }

    model.loadOperatorTasks()
    await settle { reads.value == 1 }
    for _ in 0..<calls { model.loadOperatorTasks() }
    for _ in 0..<(calls + 1) { release.signal() }
    await settle { reads.value == 2 && !model.operatorTasksRead.running }
    await pause()

    #expect(reads.value == 2)
  }
}

// MARK: - The help message

/// The message that the chat view shows while the current task has no messages. The app holds its text, so it costs
/// no tokens and shows before the session exists.
@Suite struct OperatorHelpTests {
  @Test func thePurposeIsTheSpecsSentences() {
    #expect(
      OperatorHelp.purpose
        == "I manage Switchboard for you. "
        + "Ask me to start sessions, check on them, follow them through, or explain how Switchboard is set up. "
        + "I don't write code myself: I start a session that does.")
  }

  @Test func theExamplesAreTheSpecsEightInOrder() {
    #expect(
      OperatorHelp.examples.map(\.text) == [
        "Start a session to fix the flaky poller test in switchboard",
        "Start three sessions, one for each open issue labeled bug in haacked/switchboard",
        "What needs me right now?",
        "Tell poller-fixed-order to also update the docs",
        "Merge it when it's ready, then remove its worktree",
        "What's my live cap, and which repos merge without asking?",
        "Make a project named Billing and move these sessions into it",
        "Every morning at 9, tell me which PRs are waiting on review",
      ])
  }

  @Test func eachExampleHasTheKindOfRequestItShows() {
    #expect(
      OperatorHelp.examples.map(\.kind) == [
        .startSessions, .startSessions, .state, .messageSession, .followThrough, .settings, .projects, .schedules,
      ])
  }

  /// The spec names seven kinds of request, and the examples show each of them.
  @Test func theExamplesCoverEveryKindOfRequest() {
    #expect(Set(OperatorHelp.examples.map(\.kind)) == Set(OperatorHelp.Kind.allCases))
    #expect(OperatorHelp.Kind.allCases.count == 7)
  }

  /// Words in the Operator's guide that show it handles a kind of request. Any one of them counts.
  static func guideTerms(_ kind: OperatorHelp.Kind) -> [String] {
    switch kind {
    case .startSessions: ["start sessions", "start a session", "`spawn`"]
    case .state: ["check on them", "`list_sessions`", "what needs"]
    case .messageSession: ["`send`", "message a session", "message to a session", "tell a session"]
    // "Follow-through" alone does not count, because the guide names the background session that.
    case .followThrough: ["follow them through", "actions that run later", "merge"]
    case .settings: ["settings", "live cap"]
    case .projects: ["project"]
    case .schedules: ["schedule"]
    }
  }

  /// The guide that the Operator reads, with its placeholders filled, covers each kind that an example shows.
  @Test(arguments: OperatorHelp.Kind.allCases)
  func theOperatorsGuideCoversEachExamplesKind(_ kind: OperatorHelp.Kind) {
    let guide = Prompts.text(.operatorChat).lowercased()

    #expect(Self.guideTerms(kind).contains { guide.contains($0.lowercased()) }, "\(kind)")
  }
}

/// The chat's last message against the start of its current task, as the summary carries them.
struct HelpTimes: Sendable, CustomTestStringConvertible {
  var testDescription: String
  /// `activity.lastMessageAt`: the last reply, or the last prompt that sbd did not send itself.
  var lastMessageAt: Int64?
  /// `conversationStarted`: the last reset or `/clear`.
  var conversationStarted: Int64?
  var showsHelp: Bool

  static let all = [
    HelpTimes(testDescription: "a new chat", lastMessageAt: nil, conversationStarted: nil, showsHelp: true),
    HelpTimes(
      testDescription: "a message in the first task", lastMessageAt: 5, conversationStarted: nil, showsHelp: false),
    HelpTimes(
      testDescription: "a new task with no message ever", lastMessageAt: nil, conversationStarted: 9, showsHelp: true),
    HelpTimes(testDescription: "a message before the task", lastMessageAt: 5, conversationStarted: 9, showsHelp: true),
    HelpTimes(
      testDescription: "a message at the task's start", lastMessageAt: 9, conversationStarted: 9, showsHelp: true),
    HelpTimes(testDescription: "a message in the task", lastMessageAt: 10, conversationStarted: 9, showsHelp: false),
  ]

  var chat: SessionSummary {
    var s = operatorChatItem()
    s.activity?.lastMessageAt = lastMessageAt
    s.conversationStarted = conversationStarted
    return s
  }
}

/// The help shows by itself only while the chat's summary shows no message in its current task.
@MainActor @Suite struct OperatorHelpShowsByItselfTests {
  @Test(arguments: HelpTimes.all)
  func theHelpShowsByItselfOnlyForATaskWithoutAMessage(_ times: HelpTimes) {
    #expect(appliedModel([times.chat]).operatorHelpShowsByItself(times.chat) == times.showsHelp)
  }

  @Test(arguments: HelpTimes.all)
  func theHelpButtonShowsTheHelpWhateverTheTaskHolds(_ times: HelpTimes) {
    let model = appliedModel([times.chat])
    model.showingOperatorHelp = true

    #expect(model.operatorHelpShown(times.chat))
  }

  @Test func aSummaryWithoutActivityShowsTheHelp() {
    var chat = operatorChatItem()
    chat.activity = nil

    #expect(OperatorHelp.taskIsEmpty(chat))
  }
}

// MARK: - The task history

/// The earlier tasks above the current messages. sbd's `operator-tasks` answers newest first. The view lists at
/// most 20, newest last.
@Suite struct OperatorTaskHistoryTests {
  /// `count` tasks with times 1 to `count`, newest first, as `operator-tasks` answers.
  static func answer(_ count: Int) -> [OperatorTask] {
    guard count > 0 else { return [] }
    return (1...count).reversed().map { t in
      OperatorTask(
        t: Int64(t), summary: "Task \(t)",
        sessions: [OperatorTask.Started(id: "s\(t)", name: "session-\(t)", state: .working)])
    }
  }

  @Test func theLimitIs20() {
    #expect(OperatorTaskHistory.limit == 20)
  }

  @Test func withNoTasksTheHistoryIsEmpty() {
    #expect(OperatorTaskHistory.shown([]).isEmpty)
  }

  @Test func oneTaskShowsAlone() {
    #expect(OperatorTaskHistory.shown(Self.answer(1)).map(\.t) == [1])
  }

  @Test func fewerThan20TasksShowNewestLast() {
    #expect(OperatorTaskHistory.shown(Self.answer(3)).map(\.t) == [1, 2, 3])
  }

  @Test func exactly20TasksAllShowNewestLast() {
    #expect(OperatorTaskHistory.shown(Self.answer(20)).map(\.t) == Array(1...20))
  }

  /// The history keeps the newest 20 and drops the oldest, so a check that kept the first 20 of the answer or
  /// forgot to reverse it fails here.
  @Test(arguments: [21, 25])
  func moreThan20TasksShowTheNewest20NewestLast(_ count: Int) {
    let expected = Array(Int64(count - 19)...Int64(count))

    #expect(OperatorTaskHistory.shown(Self.answer(count)).map(\.t) == expected)
  }

  @Test func eachTaskKeepsItsSessionsForTheirLinks() {
    let shown = OperatorTaskHistory.shown(Self.answer(2))

    #expect(shown.map { $0.sessions.map(\.id) } == [["s1"], ["s2"]])
  }
}

/// The session that a history link names, as the app holds it when the user clicks. The link's enabled state comes
/// from `operator-tasks`, which the view does not read again when a session is removed.
enum TaskLinkTarget: CaseIterable {
  case listed, hiddenByTheOrgFilter, heldByTheRemovalJob, removedSinceTheTasksLoaded, neverListed

  static let id = "sta5k1"

  @MainActor func model() -> BoardModel {
    let model = orgFilterModel(self == .hiddenByTheOrgFilter ? posthogOnly : OrgFilter())
    var sessions = [operatorChatItem(), orgSession("sph234", "PostHog/posthog")]
    if self == .listed || self == .hiddenByTheOrgFilter { sessions.append(orgSession(Self.id, "haacked/switchboard")) }
    if self == .heldByTheRemovalJob { sessions.append(removalSession(Self.id, .queued)) }
    let removed = self == .removedSinceTheTasksLoaded ? [RemovedSession(id: Self.id, name: "gone", removed: 1)] : []
    model.apply(.success(sessions), followups: nil, removed: removed)
    return model
  }

  /// The error banner, or nil when the link selects the session.
  var banner: String? {
    switch self {
    case .listed, .hiddenByTheOrgFilter: nil
    case .heldByTheRemovalJob: "Session \(Self.id) is being removed"
    case .removedSinceTheTasksLoaded: "Session \(Self.id) was removed"
    case .neverListed: "Switchboard has no session \(Self.id)"
    }
  }
}

/// A link in the task history selects a session that the app lists, and reports any other at once.
@MainActor @Suite struct OperatorTaskLinkTests {
  @Test(arguments: TaskLinkTarget.allCases)
  func aLinkSelectsOnlyASessionThatTheAppLists(_ target: TaskLinkTarget) {
    let model = target.model()
    model.selection = "oc"

    model.openTaskSession(TaskLinkTarget.id)

    #expect(model.selection == (target.banner == nil ? TaskLinkTarget.id : "oc"))
    #expect(model.actionError == target.banner)
  }

  /// A failed or cancelled removal lists the session again at the next refresh, so a session link and `sb focus`
  /// select a held session as they did before the history link existed.
  @Test func anyOtherLinkStillSelectsASessionThatTheRemovalJobHolds() {
    let model = TaskLinkTarget.heldByTheRemovalJob.model()

    guard case .reveal(let s) = model.linkOutcome(.id(TaskLinkTarget.id)) else {
      Issue.record("the link does not reveal the held session")
      return
    }
    #expect(s.id == TaskLinkTarget.id)
  }

  /// A pending selection would keep an id that no refresh lists selected, and the detail pane would show no session.
  @Test(arguments: TaskLinkTarget.allCases)
  func aLinkLeavesNoSelectionForALaterRefresh(_ target: TaskLinkTarget) {
    let model = target.model()
    model.selection = "oc"

    model.openTaskSession(TaskLinkTarget.id)

    #expect(model.pendingSelection == nil)
    #expect(model.pendingFocus == nil)
  }

  /// The link is a click in the window, as a click on a sidebar row is.
  @Test func aLinkRecordsItsNavigationAsAClickInTheList() {
    let model = TaskLinkTarget.listed.model()

    model.openTaskSession(TaskLinkTarget.id)

    #expect(model.activity.pendingNav?.via == "list")
  }
}

/// Selecting the Operator row before sbd creates the chat asks sbd for it, and the answer selects it.
@MainActor @Suite struct OperatorRowSelectionTests {
  @Test func selectingThePlaceholderAsksSbdForTheChat() async {
    let sent = await firstRequest {
      $0.show(.chats)
      $0.selection(in: .chats).wrappedValue = [BoardModel.operatorRowPlaceholder]
    }

    #expect(sent.op == "operator-chat")
    #expect(sent.args["text"] == nil)
  }

  @Test func sbdsAnswerSelectsTheChat() async throws {
    let model = offlineModel()
    model.send = { op, _ in op == "operator-chat" ? ["id": "oc1"] : .null }

    model.show(.chats)
    model.selection(in: .chats).wrappedValue = [BoardModel.operatorRowPlaceholder]

    await settle { model.selection == "oc1" }
    #expect(model.selection == "oc1")
  }

  @Test func aMultiSelectionLeavesTheOperatorChatOut() {
    let chat = operatorChatItem()
    let model = appliedModel([chat, needsItem("a", manager: true), needsItem("b", manager: true)])
    model.show(.chats)

    model.selection(in: .chats).wrappedValue = [chat.id, "a", "b"]

    #expect(model.multiSelection == ["a", "b"])
  }

  /// A ⌘-click on a row while the chat is selected leaves one row, which the list selects alone.
  @Test func theOperatorRowAndOneOtherRowSelectThatRowAlone() {
    let chat = operatorChatItem()
    let model = appliedModel([chat, needsItem("a", manager: true), needsItem("b", manager: true)])
    model.show(.chats)

    model.selection(in: .chats).wrappedValue = [chat.id, "a"]

    #expect(model.selection == "a")
    #expect(!model.showsMultiSelection)
  }
}

/// The Operator chat comes first in the order that the keyboard steps through, once sbd has created it.
@MainActor @Suite struct OperatorSidebarOrderTests {
  @Test func theOperatorChatComesBeforeTheConversations() {
    let model = appliedModel([needsItem("m", manager: true, state: .working), operatorChatItem()])

    #expect(model.listedIDs == ["oc", "m"])
  }

  @Test func beforeSbdCreatesTheChatTheOrderLeavesItOut() {
    let model = appliedModel([needsItem("m", manager: true, state: .working)])

    #expect(model.listedIDs == ["m"])
  }
}

/// Go > Open Operator focuses the chat's terminal, and a click on the row leaves the focus alone.
@MainActor @Suite struct OpenOperatorChatTests {
  @Test func openingWithFocusFocusesTheChatsTerminal() async {
    let model = offlineModel()
    model.send = { op, _ in op == "operator-chat" ? ["id": "oc1"] : .null }

    model.openOperatorChat(focus: true)

    await settle { model.terminalFocus == "oc1" }
    #expect(model.terminalFocus == "oc1")
  }

  @Test func openingWithoutFocusLeavesTheTerminalFocusAlone() async {
    let model = offlineModel()
    model.send = { op, _ in op == "operator-chat" ? ["id": "oc1"] : .null }

    model.openOperatorChat()

    await settle { model.selection == "oc1" }
    #expect(model.selection == "oc1")
    #expect(model.terminalFocus == nil)
  }
}

/// A click on an example puts its text in the chat's Claude pane without sending it. A stopped claude starts first.
@MainActor @Suite struct OperatorExampleInsertTests {
  static let text = "What needs me right now?"

  @Test func aLiveChatGetsTheTextAtOnceAndStartsNothing() async {
    let model = appliedModel([operatorChatItem(live: true)])

    let sent = await firstSent(model) { model.insertOperatorExample(Self.text) }

    #expect(model.terminalInserts["oc"] == TerminalInsert(text: Self.text, conversation: "oc/0", afterStart: false))
    #expect(model.terminalFocus == "oc")
    #expect(sent.op == "stop")
  }

  @Test func aStoppedChatStartsClaudeAndPastesAfterItStarts() async {
    let model = appliedModel([operatorChatItem(live: false)])

    let sent = await firstSent(model) { model.insertOperatorExample(Self.text) }

    #expect(model.terminalInserts["oc"] == TerminalInsert(text: Self.text, conversation: "oc/0", afterStart: true))
    #expect(model.terminalFocus == "oc")
    #expect(sent.op == "open")
  }

  /// The click asks for the chat, unlike a stray key in its terminal.
  @Test func anExampleMovesAQueuedChatsStartToTheFront() async {
    var chat = operatorChatItem(live: false)
    chat.queued = true
    let model = appliedModel([chat])

    let sent = await firstSent(model) { model.insertOperatorExample(Self.text) }

    #expect(sent.op == "open")
    #expect(sent.args == ["session": "oc", "keepsQueue": false])
  }

  /// The click reads the board's list, which can be newer than the view that shows the example.
  @Test(arguments: [true, false])
  func theClickReadsTheChatAsTheLastRefreshListedIt(liveNow: Bool) async {
    let model = appliedModel([operatorChatItem(live: !liveNow)])
    model.apply(.success([operatorChatItem(live: liveNow)]), followups: nil)

    let sent = await firstSent(model) { model.insertOperatorExample(Self.text) }

    #expect(model.terminalInserts["oc"]?.afterStart == !liveNow)
    #expect(sent.op == (liveNow ? "stop" : "open"))
  }

  @Test(arguments: InsertWait.allCases.filter(\.coversPrompt))
  func aChatWhosePaneShowsNoPromptTakesNoExample(_ wait: InsertWait) async throws {
    let model = appliedModel([try wait.apply(to: operatorChatItem())])

    let sent = await firstSent(model) { model.insertOperatorExample(Self.text) }

    #expect(model.terminalInserts["oc"] == nil)
    #expect(model.terminalFocus == nil)
    #expect(sent.op == "stop")
  }

  @Test(arguments: InsertWait.allCases.filter { !$0.coversPrompt })
  func aChatWhosePaneShowsItsPromptTakesTheExample(_ wait: InsertWait) throws {
    let model = appliedModel([try wait.apply(to: operatorChatItem())])

    model.insertOperatorExample(Self.text)

    #expect(model.terminalInserts["oc"] == TerminalInsert(text: Self.text, conversation: "oc/0", afterStart: false))
  }
}

/// What the chat waits on the user for when its pane would paste. A permission, question, trust, account, or servers
/// dialog, or a claude that can't go on, shows in the pane in place of the prompt. An MCP, send, or script card shows only in the
/// app, and the pane keeps its prompt.
enum InsertWait: CaseIterable {
  case nothing, permissionCard, questionCard, trustCard, accountCard, serversCard, openPrompt, blockedClaude, mcpCard,
    sendCard,
    scriptCard

  var coversPrompt: Bool {
    switch self {
    case .permissionCard, .questionCard, .trustCard, .accountCard, .serversCard, .openPrompt, .blockedClaude: true
    case .nothing, .mcpCard, .sendCard, .scriptCard: false
    }
  }

  func apply(to chat: SessionSummary) throws -> SessionSummary {
    var s = chat
    switch self {
    case .nothing: break
    case .permissionCard: s = try carded(s, kind: .permission)
    case .questionCard: s = try carded(s, kind: .question)
    case .trustCard: s = try carded(s, kind: .trust)
    case .accountCard: s = try carded(s, kind: .account)
    case .serversCard: s = try carded(s, kind: .projectServers)
    case .mcpCard: s = try carded(s, kind: .mcp)
    case .sendCard: s = try carded(s, kind: .send)
    case .scriptCard: s = try carded(s, kind: .script)
    case .openPrompt: s.openPrompt = true
    case .blockedClaude:
      s.claudeBlocked = true
      s.triage = TriageItem(title: "Log in", kind: .decision, summary: "", source: .rule)
    }
    return s
  }
}

/// The chat when its Claude pane would paste a pending example: whether claude runs, whether the chat still has the
/// conversation that showed at the click, and what it waits on the user for.
/// The chat's conversation when its pane would paste, against the conversation `oc` that started at 1 and showed at
/// the click.
enum InsertConversation: CaseIterable {
  case same, anotherClaudeSession, clearedWithTheSameClaudeSession, sessionGone
}

/// The chat when its Claude pane would paste a pending example: whether claude runs, whether the chat still has the
/// conversation that showed at the click, and what it waits on the user for.
struct InsertDelivery: Sendable, CustomTestStringConvertible {
  var live: Bool
  var conversation: InsertConversation
  var wait: InsertWait

  static let all: [InsertDelivery] = [true, false].flatMap { live in
    InsertConversation.allCases.flatMap { conversation in
      InsertWait.allCases.map { InsertDelivery(live: live, conversation: conversation, wait: $0) }
    }
  }

  /// The chat at the click.
  static func chat(live: Bool = true) -> SessionSummary {
    var chat = operatorChatItem(live: live)
    chat.conversationStarted = 1
    return chat
  }

  /// What a refresh lists when the pane would paste.
  func listed() throws -> [SessionSummary] {
    var now = try wait.apply(to: Self.chat(live: live))
    switch conversation {
    case .same: break
    case .anotherClaudeSession: now.claudeSessionId = "after-new-task"
    case .clearedWithTheSameClaudeSession: now.conversationStarted = 2
    case .sessionGone: return []
    }
    return [now]
  }

  var pastes: Bool { live && conversation == .same && !wait.coversPrompt }
  var testDescription: String { "\(live ? "live" : "stopped"), \(conversation) conversation, waits on \(wait)" }
}

/// The Claude pane pastes a pending example only into the prompt of the conversation that the user clicked in.
@MainActor @Suite struct OperatorExampleDeliveryTests {
  @Test(arguments: InsertDelivery.all)
  func thePanePastesOnlyIntoThePromptOfTheConversationAtTheClick(_ row: InsertDelivery) throws {
    let model = appliedModel([InsertDelivery.chat()])
    model.insertOperatorExample(OperatorExampleInsertTests.text)

    model.apply(.success(try row.listed()), followups: nil)

    #expect((model.terminalInsert(for: "oc") != nil) == row.pastes)
  }

  /// The paste can be due before a refresh forgets the example, so the gate alone must refuse it.
  @Test(arguments: InsertDelivery.all.filter { $0.conversation != .sessionGone })
  func theGateRefusesAnExampleThatNoRefreshHasForgotten(_ row: InsertDelivery) throws {
    let model = appliedModel([InsertDelivery.chat()])
    model.insertOperatorExample(OperatorExampleInsertTests.text)

    let now = try #require(try row.listed().first)

    #expect((model.terminalInsert(in: now) != nil) == row.pastes)
  }

  @Test func aSessionWithNoPendingExamplePastesNothing() {
    let model = appliedModel([operatorChatItem()])

    #expect(model.terminalInsert(for: "oc") == nil)
  }

  /// A clear can give a stopped chat a new conversation while its start waits for a live slot.
  @Test(arguments: InsertConversation.allCases)
  func aRefreshForgetsAnExampleWhoseConversationEnded(_ conversation: InsertConversation) throws {
    let model = appliedModel([InsertDelivery.chat(live: false)])
    model.insertOperatorExample(OperatorExampleInsertTests.text)

    model.apply(
      .success(try InsertDelivery(live: false, conversation: conversation, wait: .nothing).listed()), followups: nil)

    #expect((model.terminalInserts["oc"] != nil) == (conversation == .same))
  }
}

/// The terminal pastes an insert after a delay, and by then the session can show a dialog or have stopped.
@MainActor @Suite struct OperatorExamplePasteTests {
  static let insert = TerminalInsert(text: "What needs me right now?", conversation: "oc", afterStart: false)

  /// What the session's state gives the terminal for its insert. A test changes it as a board refresh would.
  @MainActor final class Source {
    var insert: TerminalInsert? = OperatorExamplePasteTests.insert
  }

  /// A terminal whose pastes go to `pasted` in place of the pane's program.
  @MainActor final class Pane {
    let view = PaddedTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    let source = Source()
    var pasted: [String] = []
    var reported = 0

    init() { view.paste = { [unowned self] in pasted.append($0) } }

    /// The view update that SwiftUI runs after the session's state changes.
    func update() { view.setInsert({ [source] in source.insert }) { [unowned self] in reported += 1 } }
  }

  /// The board lists claude as running before SwiftUI passes that to the view, which still refuses drops.
  @Test func anInsertIsPastedWhileTheViewStillRefusesDrops() async {
    let pane = Pane()
    pane.view.acceptsDrops = false

    pane.update()
    await pause()

    #expect(pane.pasted == [Self.insert.text])
    #expect(pane.reported == 1)
  }

  @Test func anInsertThatStaysIsPastedOnce() async {
    let pane = Pane()

    pane.update()
    pane.update()
    await pause()

    #expect(pane.pasted == [Self.insert.text])
    #expect(pane.reported == 1)
  }

  @Test func anInsertThatAViewUpdateTakesAwayBeforeItsPasteIsNotPasted() async {
    let pane = Pane()

    pane.update()
    pane.source.insert = nil
    pane.update()
    await pause()

    #expect(pane.pasted == [])
    #expect(pane.reported == 0)
  }

  /// A board refresh changes the session's state before SwiftUI updates the view, and the paste can be due between
  /// the two.
  @Test func anInsertThatGoesAwayWithNoViewUpdateBeforeItsPasteIsNotPasted() async {
    let pane = Pane()

    pane.update()
    pane.source.insert = nil
    await pause()

    #expect(pane.pasted == [])
    #expect(pane.reported == 0)
  }

  /// Both callbacks are still due, and only the second request's may paste.
  @Test func anInsertThatIsCancelledAndAskedForAgainBeforeItsPasteIsPastedOnce() async {
    let pane = Pane()

    pane.update()
    pane.source.insert = nil
    pane.update()
    pane.source.insert = Self.insert
    pane.update()
    await pause()

    #expect(pane.pasted == [Self.insert.text])
    #expect(pane.reported == 1)
  }

  @Test(arguments: [true, false])
  func anInsertThatComesBackIsPastedOnce(updatedWhileGone: Bool) async {
    let pane = Pane()

    pane.update()
    pane.source.insert = nil
    if updatedWhileGone { pane.update() }
    await pause()
    pane.source.insert = Self.insert
    pane.update()
    await pause()

    #expect(pane.pasted == [Self.insert.text])
    #expect(pane.reported == 1)
  }
}
