import SwitchboardCore
import Testing

@testable import SwitchboardApp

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
private let everyCardKind: [Card.Kind] = [.permission, .question, .trust, .send, .mcp, .script]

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
    let offer = try #require(OperatorOffer(operatorChat(hint: try #require(Self.taskHint))))

    #expect(offer.text == "Started poller-fixed-order. Type a follow-up, or start a new task.")
    #expect(offer.taskEnded)
  }

  /// A context hint offers only New Task, because no finished task exists for Keep as Conversation to carry.
  @Test func theOfferShowsTheContextHintsText() throws {
    let hint = try #require(Self.contextHint)

    let offer = try #require(OperatorOffer(operatorChat(hint: hint)))

    #expect(offer.text == hint.text)
    #expect(!offer.taskEnded)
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

/// Keep as Conversation starts a Manager conversation that carries the newest task of `operator-tasks`.
@MainActor @Suite struct OperatorKeepAsConversationTests {
  static let newest = OperatorTask(
    t: 2, summary: "Fixed the poller", sessions: [OperatorTask.Started(id: "s2", name: "poller", state: .working)])
  static let older = OperatorTask(t: 1, summary: "Answered a question", sessions: [])

  @Test func withNoTaskKeepSendsNothing() async {
    let model = offlineModel()

    let sent = await firstSent(model) { model.keepOperatorTaskAsConversation() }

    #expect(sent.op == "stop")
  }

  @Test func keepStartsAManagerConversationWithTheNewestTask() async {
    let model = offlineModel()
    model.operatorTasks = [Self.newest, Self.older]

    let sent = await firstSent(model) { model.keepOperatorTaskAsConversation() }

    #expect(sent.op == "manager")
    #expect(sent.args["new"] == true)
    #expect(sent.args["text"]?.string == OperatorOffer.conversationPrompt(Self.newest))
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

/// Selecting the Operator row before sbd creates the chat asks sbd for it, and the answer selects it.
@MainActor @Suite struct OperatorRowSelectionTests {
  @Test func selectingThePlaceholderAsksSbdForTheChat() async {
    let sent = await firstRequest { $0.sidebarSelection.wrappedValue = [BoardModel.operatorRowPlaceholder] }

    #expect(sent.op == "operator-chat")
    #expect(sent.args["text"] == nil)
  }

  @Test func sbdsAnswerSelectsTheChat() async throws {
    let model = offlineModel()
    model.send = { op, _ in op == "operator-chat" ? ["id": "oc1"] : .null }

    model.sidebarSelection.wrappedValue = [BoardModel.operatorRowPlaceholder]

    await settle { model.selection == "oc1" }
    #expect(model.selection == "oc1")
  }

  @Test func aMultiSelectionLeavesTheOperatorChatOut() {
    let chat = operatorChatItem()
    let model = appliedModel([chat, needsItem("a"), needsItem("b")])

    model.sidebarSelection.wrappedValue = [chat.id, "a", "b"]

    #expect(model.multiSelection == ["a", "b"])
  }

  /// A ⌘-click on a row while the chat is selected leaves one row, which the sidebar selects alone.
  @Test func theOperatorRowAndOneOtherRowSelectThatRowAlone() {
    let chat = operatorChatItem()
    let model = appliedModel([chat, needsItem("a"), needsItem("b")])

    model.sidebarSelection.wrappedValue = [chat.id, "a"]

    #expect(model.selection == "a")
    #expect(!model.showsMultiSelection)
  }
}

/// The Operator chat comes first in the order that the keyboard steps through, once sbd has created it.
@MainActor @Suite struct OperatorSidebarOrderTests {
  @Test func theOperatorChatComesBeforeTheConversations() {
    let model = appliedModel([needsItem("m", manager: true, state: .working), operatorChatItem()])

    #expect(model.sidebarOrder == ["oc", "m"])
  }

  @Test func beforeSbdCreatesTheChatTheOrderLeavesItOut() {
    let model = appliedModel([needsItem("m", manager: true, state: .working)])

    #expect(model.sidebarOrder == ["m"])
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

    #expect(model.terminalInserts["oc"] == TerminalInsert(text: Self.text, afterStart: false))
    #expect(model.terminalFocus == "oc")
    #expect(sent.op == "stop")
  }

  @Test func aStoppedChatStartsClaudeAndPastesAfterItStarts() async {
    let model = appliedModel([operatorChatItem(live: false)])

    let sent = await firstSent(model) { model.insertOperatorExample(Self.text) }

    #expect(model.terminalInserts["oc"] == TerminalInsert(text: Self.text, afterStart: true))
    #expect(model.terminalFocus == "oc")
    #expect(sent.op == "open")
  }
}
