import AppKit
import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardApp

// MARK: - Fixtures

/// One action from the Inbox detail. `shape` builds each of the sessions a, b, and c with the item that the action
/// needs. Every session gets the same shape, so the Inbox keeps them in the order a, b, c.
struct InboxAdvanceAction: Sendable {
  var shape: @Sendable (String) throws -> SessionSummary = { needsItem($0) }
  var act: @MainActor @Sendable (BoardModel, String) -> Void
}

private let itemRef = "summary:1"

/// A card id per session, so that no two sessions share a card.
private func cardID(_ session: String) -> Int64 { Int64(session.unicodeScalars.first!.value) }

/// A session whose item comes from its open permission cards. Every carded session has rank 0 in the Inbox.
private func cardedSession(_ id: String, cards: [Int64]? = nil) throws -> SessionSummary {
  var s = try carded(needsItem(id), kind: .permission, card: cardID(id))
  s.cards = try (cards ?? [cardID(id)]).map { try cardFixture($0, session: id, kind: .permission) }
  return s
}

/// A session whose decision item holds one draft per state in `posts`, numbered from 1.
private func draftedSession(
  _ id: String, _ posts: [DraftPost] = [.ready(replyTarget)], ref: String = itemRef
) -> SessionSummary {
  var s = needsItem(id)
  let drafts = posts.enumerated().map { i, post in targetedDraft(post, number: i + 1, text: "Draft \(i + 1)") }
  s.triage = TriageItem(title: "Reply", kind: .decision, summary: "", drafts: drafts, source: .summary, ref: ref)
  return s
}

private func dueSession(_ id: String, _ due: PauseDue? = .reminder) -> SessionSummary {
  var s = needsItem(id)
  s.pauseDue = due
  return s
}

private func overdueSession(_ id: String, _ waits: [String] = ["w1"]) -> SessionSummary {
  var s = needsItem(id)
  s.triage?.ref = itemRef
  s.triage?.details = TriageDetails(overdueWaits: waits)
  return s
}

/// A session that Claude works on, which has no Inbox item.
private func working(_ id: String) -> SessionSummary {
  var s = needsItem(id, state: .working)
  s.triage = nil
  return s
}

/// A session whose item holds one ready draft and names one overdue wait.
private func draftAndWaitSession(_ id: String) -> SessionSummary {
  var s = draftedSession(id)
  s.triage?.details = TriageDetails(overdueWaits: ["w1"])
  return s
}

@MainActor
private func cards(of model: BoardModel, _ id: String) -> [Card] {
  model.sessions.first { $0.id == id }?.cards ?? []
}

/// The actions that answer the item, so the Inbox moves on.
private let finishingActions: [Named<InboxAdvanceAction>] = [
  Named("chooseAnOption", InboxAdvanceAction { $0.choose($1, ref: itemRef, option: 1, action: .send) }),
  Named("submitMultiSelectPicks", InboxAdvanceAction { $0.choose($1, picks: tickedPicks([1: "Go"], ref: itemRef)) }),
  Named(
    "answerTheOnlyCard",
    InboxAdvanceAction(shape: { try cardedSession($0) }) { model, id in
      if let card = cards(of: model, id).first { model.answer(card, behavior: "allow") }
    }),
  Named("sendAMessageThatAnswersTheItem", InboxAdvanceAction { $0.send($1, "go on", ref: itemRef) }),
  Named("merge", InboxAdvanceAction { $0.merge($1) }),
  Named(
    "postTheOnlyDraft",
    InboxAdvanceAction(shape: { draftedSession($0) }) { $0.postDraft($1, ref: itemRef, number: 1, text: "Thanks.") }),
  Named("submitDecisions", InboxAdvanceAction(shape: { listed($0) }) { $0.submitDecisions($1) }),
  Named("submitStaleDecisions", InboxAdvanceAction(shape: { listed($0) }) { $0.submitDecisions($1, stale: true) }),
  Named("resendDecisions", InboxAdvanceAction(shape: { listed($0) }) { $0.resendDecisions($1) }),
  Named("resumeADuePause", InboxAdvanceAction(shape: { dueSession($0) }) { $0.resume($1) }),
  Named("keepWaiting", InboxAdvanceAction(shape: { dueSession($0, .answer) }) { $0.keepWaiting($1) }),
  Named("remindAgainAfter", InboxAdvanceAction(shape: { dueSession($0) }) { $0.remindAgain($1, after: 3_600_000) }),
  Named(
    "remindAgainAt",
    InboxAdvanceAction(shape: { dueSession($0) }) { $0.remindAgain($1, at: Date().addingTimeInterval(3_600)) }),
  Named("clearReminder", InboxAdvanceAction(shape: { dueSession($0) }) { $0.clearReminder($1) }),
  Named("retryRemoval", InboxAdvanceAction(shape: { removalSession($0, .failed) }) { $0.retryRemoval($1) }),
  Named("keepRemoval", InboxAdvanceAction(shape: { removalSession($0, .failed) }) { $0.keepRemoval($1) }),
  Named("startFollowup", InboxAdvanceAction { $0.startFollowup($1) }),
  Named(
    "clearTheLastOverdueWait",
    InboxAdvanceAction(shape: { overdueSession($0) }) { $0.clearWait($1, wait: "w1", item: $1) }),
]

/// The actions that leave the Inbox on the item.
private let stayingActions: [Named<InboxAdvanceAction>] = [
  Named(
    "answerOneDecision",
    InboxAdvanceAction(shape: { listed($0) }) { $0.answerDecision($1, ref: itemRef, number: 1, .options([1])) }),
  Named(
    "askAboutADecision",
    InboxAdvanceAction(shape: { listed($0) }) { $0.askDecision($1, ref: itemRef, number: 1, text: "Why?") }),
  Named("discardDecisions", InboxAdvanceAction(shape: { listed($0) }) { $0.discardDecisions($1) }),
  Named("checkDraft", InboxAdvanceAction(shape: { draftedSession($0) }) { $0.checkDraft($1, ref: itemRef, number: 1) }),
  Named("checkWait", InboxAdvanceAction(shape: { overdueSession($0) }) { $0.checkWait(session: $1, wait: "w1") }),
  Named("wake", InboxAdvanceAction { $0.wake($1) }),
  Named("startNow", InboxAdvanceAction { $0.startNow($1) }),
  Named("undoAcknowledge", InboxAdvanceAction { $0.acknowledge($1, undo: true) }),
  Named("resumeWithoutADuePause", InboxAdvanceAction(shape: { dueSession($0, nil) }) { $0.resume($1) }),
  // The header's popover clears any overdue wait of the session, also one that the item is not about.
  Named(
    "clearAWaitOnADuePause",
    InboxAdvanceAction(shape: { dueSession($0) }) { $0.clearWait($1, wait: "w1", item: $1) }),
  Named("clearAWaitOnAPlainItem", InboxAdvanceAction { $0.clearWait($1, wait: "w1", item: $1) }),
  Named(
    "clearAWaitOnAnItemThatNamesAnother",
    InboxAdvanceAction(shape: { overdueSession($0, ["w2"]) }) { $0.clearWait($1, wait: "w1", item: $1) }),
]

/// The two ways that a Pause menu pauses a session.
private let pauseActions: [Named<InboxAdvanceAction>] = [
  Named("pauseUntilResumed", InboxAdvanceAction { $0.pause($1) }),
  Named("pauseUntilATime", InboxAdvanceAction { $0.pause($1, until: Date().addingTimeInterval(3_600)) }),
]

// MARK: - Models

/// A model that has applied `list` and shows the Inbox on `focus`. Each request answers null, and the counter
/// counts them. It requires the Inbox to list the sessions in the order of `list`. `others` have no Inbox item.
@MainActor
private func inbox(
  _ list: [SessionSummary], others: [SessionSummary] = [], focus: String?,
  sourceLocation: SourceLocation = #_sourceLocation
) throws -> (BoardModel, Counter) {
  let model = appliedModel(list + others)
  let sent = countingSends(model)
  model.show(.inbox)
  model.inboxFocus = focus
  try #require(model.triage.map(\.id) == list.map(\.id), sourceLocation: sourceLocation)
  try #require(model.visibleView == .inbox, sourceLocation: sourceLocation)
  return (model, sent)
}

@MainActor
private func inbox(_ action: InboxAdvanceAction, ids: [String] = ["a", "b", "c"], focus: String?) throws -> (
  BoardModel, Counter
) {
  try inbox(ids.map(action.shape), focus: focus)
}

/// The sessions a, b, and c with plain items, in the Inbox on b. Their requests wait for the semaphore.
@MainActor
private func heldInbox(focus: String? = "b") throws -> (BoardModel, DispatchSemaphore, Counter) {
  let held = heldModel(["a", "b", "c"].map { needsItem($0) })
  held.0.show(.inbox)
  held.0.inboxFocus = focus
  try #require(held.0.triage.map(\.id) == ["a", "b", "c"])
  return held
}

/// Waits until sbd got `count` requests and the main-actor work that their answers queue has run.
@MainActor
private func answered(_ sent: Counter, count: Int = 1, sourceLocation: SourceLocation = #_sourceLocation) async {
  await settle { sent.value >= count }
  #expect(sent.value >= count, "sbd got fewer requests than the action sends", sourceLocation: sourceLocation)
  await pause()
}

/// Every request fails, as when sbd refuses it.
@MainActor
private func refusingSends(_ model: BoardModel) -> Counter {
  let sent = Counter()
  model.send = { _, _ in
    sent.increment()
    throw Boom()
  }
  return sent
}

/// What the Inbox shows and records, so that a test can tell that nothing moved.
private struct InboxState: Equatable {
  var focus: String?
  var jumps: Int
  var mainView: MainView
  var selection: String?
  var history: NavHistory<NavLocation>
}

@MainActor
private func inboxState(_ model: BoardModel) -> InboxState {
  InboxState(
    focus: model.inboxFocus, jumps: model.inboxJumps, mainView: model.mainView, selection: model.selection,
    history: model.history)
}

// MARK: - Tests

@MainActor
@Suite(.timeLimit(.minutes(1))) struct InboxAdvanceTests {
  static let abc = ["a", "b", "c"]

  private func plainInbox(focus: String? = "b") throws -> (BoardModel, Counter) {
    try inbox(Self.abc.map { needsItem($0) }, focus: focus)
  }

  // MARK: perform without an advance

  @Test func aPerformWithoutAnAdvanceChangesNoInboxState() async throws {
    let (model, sent) = try plainInbox()
    let before = inboxState(model)

    model.perform("note", ["session": "b", "text": "x"])
    await answered(sent)

    #expect(inboxState(model) == before)
  }

  // MARK: Actions that move on

  @Test(arguments: finishingActions)
  func anActionOnTheCurrentItemScrollsToTheNextItemOnce(_ action: Named<InboxAdvanceAction>) async throws {
    let (model, sent) = try inbox(action.value, focus: "b")
    let jumps = model.inboxJumps

    action.value.act(model, "b")
    await settle { model.inboxFocus != "b" }
    await answered(sent)

    #expect(model.inboxFocus == "c")
    #expect(model.inboxJumps == jumps + 1)
  }

  /// `ListStep.successor` has its own tests for the wrap, so one action stands for all of them.
  @Test func anActionOnTheLastItemWrapsToTheFirst() async throws {
    let action = finishingActions[0]
    let (model, _) = try inbox(action.value, focus: "c")

    action.value.act(model, "c")
    await settle { model.inboxFocus != "c" }

    #expect(model.inboxFocus == "a")
  }

  @Test(arguments: finishingActions)
  func anActionOnTheOnlyItemClearsTheFocus(_ action: Named<InboxAdvanceAction>) async throws {
    let (model, _) = try inbox(action.value, ids: ["b"], focus: "b")

    action.value.act(model, "b")
    await settle { model.inboxFocus != "b" }

    #expect(model.inboxFocus == nil)
  }

  /// Until a refresh drops the answered item, it is still the first item, so the Inbox keeps showing it.
  @Test func theOnlyItemStaysShownUntilItLeavesTheList() async throws {
    let (model, _) = try inbox([needsItem("b")], focus: "b")

    model.send("b", "go on", ref: itemRef)
    await settle { model.inboxFocus != "b" }

    #expect(model.currentInboxItem == "b")
  }

  @Test(arguments: finishingActions)
  func aRefusedActionStaysOnTheItem(_ action: Named<InboxAdvanceAction>) async throws {
    let (model, _) = try inbox(action.value, focus: "b")
    let sent = refusingSends(model)
    let before = inboxState(model)

    action.value.act(model, "b")
    await answered(sent)

    #expect(inboxState(model) == before)
  }

  /// Every `TriageAction` moves on, including the Acknowledge of Ready to merge.
  @Test(arguments: TriageAction.allCases)
  func everyOptionActionMovesToTheNextItem(_ action: TriageAction) async throws {
    let (model, _) = try plainInbox()

    model.choose("b", ref: itemRef, option: 1, action: action)
    await settle { model.inboxFocus != "b" }

    #expect(model.inboxFocus == "c")
  }

  /// An item reached without a click, the default first item, counts as an Inbox item.
  @Test func anActionOnTheDefaultFirstItemMovesToTheSecond() async throws {
    let (model, _) = try plainInbox(focus: nil)
    try #require(model.currentInboxItem == "a")

    model.send("a", "go on", ref: itemRef)
    await settle { model.sending.isEmpty }

    #expect(model.inboxFocus == "b")
  }

  // MARK: Actions that stay

  @Test(arguments: stayingActions)
  func anActionThatLeavesTheItemOpenStaysOnIt(_ action: Named<InboxAdvanceAction>) async throws {
    let (model, sent) = try inbox(action.value, focus: "b")
    let before = inboxState(model)

    action.value.act(model, "b")
    await answered(sent)

    #expect(inboxState(model) == before)
  }

  // MARK: Messages

  @Test(arguments: ["go on", "  go on  ", "go /on", "go on\n/compact"])
  func aMessageThatAnswersTheItemMovesOn(_ text: String) async throws {
    let (model, _) = try plainInbox()

    model.send("b", text, ref: itemRef)
    await settle { model.inboxFocus != "b" }

    #expect(model.inboxFocus == "c")
  }

  /// A slash command runs a Claude Code command and does not answer the item. The check trims the text first.
  @Test(arguments: ["/compact", "  /compact", "\n/compact", "\t/compact\n", "/"])
  func aSlashCommandStaysOnTheItem(_ text: String) async throws {
    let (model, sent) = try plainInbox()

    model.send("b", text, ref: itemRef)
    await answered(sent)
    await settle { model.sending.isEmpty }

    #expect(model.inboxFocus == "b")
  }

  @Test func aMessageWithoutTheItemsRefStaysOnTheItem() async throws {
    let (model, sent) = try plainInbox()

    model.send("b", "go on")
    await answered(sent)
    await settle { model.sending.isEmpty }

    #expect(model.inboxFocus == "b")
  }

  // MARK: Cards

  /// a and c have one card each. b has the cards 21, 22, and 23.
  private func threeCardInbox() throws -> (BoardModel, Counter) {
    try inbox([cardedSession("a"), cardedSession("b", cards: [21, 22, 23]), cardedSession("c")], focus: "b")
  }

  @Test func answeringOneOfTwoCardsStaysOnTheItem() async throws {
    let (model, sent) = try inbox(
      [cardedSession("a"), cardedSession("b", cards: [21, 22]), cardedSession("c")], focus: "b")
    let card = try #require(cards(of: model, "b").first { $0.id == 21 })

    model.answer(card, behavior: "allow")
    await answered(sent)
    await settle { model.answering.isEmpty }

    #expect(model.inboxFocus == "b")
  }

  /// sbd accepted the first card's answer, and the next refresh has not dropped the card yet.
  @Test func answeringTheLastCardAfterAnEarlierOneWasAcceptedMovesOn() async throws {
    let (model, sent) = try inbox(
      [cardedSession("a"), cardedSession("b", cards: [21, 22]), cardedSession("c")], focus: "b")
    let first = try #require(cards(of: model, "b").first { $0.id == 21 })
    let last = try #require(cards(of: model, "b").first { $0.id == 22 })

    model.answer(first, behavior: "allow")
    await answered(sent)
    await settle { model.answering.isEmpty }
    model.answer(last, behavior: "allow")
    await settle { model.inboxFocus != "b" }

    #expect(model.inboxFocus == "c")
  }

  /// Send All and Cancel All answer every card of the session, one click each, before sbd answers any of them.
  @Test(arguments: ["allow", "deny"])
  func answeringEveryCardInOneBatchMovesOn(_ behavior: String) async throws {
    let (model, _) = try threeCardInbox()

    for card in cards(of: model, "b") { model.answer(card, behavior: behavior) }
    await settle { model.inboxFocus != "b" }

    #expect(model.inboxFocus == "c")
  }

  @Test func answeringEveryCardInOneBatchScrollsOnce() async throws {
    let (model, sent) = try threeCardInbox()
    let jumps = model.inboxJumps

    for card in cards(of: model, "b") { model.answer(card, behavior: "allow") }
    await settle { model.inboxFocus != "b" }
    await answered(sent, count: 3)

    #expect(model.inboxJumps == jumps + 1)
  }

  @Test(arguments: [21, 22, 23] as [Int64])
  func aBatchWithOneRefusedCardStaysOnTheItem(_ refused: Int64) async throws {
    let (model, _) = try threeCardInbox()
    let sent = Counter()
    model.send = { _, args in
      sent.increment()
      if args["card"] == .number(Double(refused)) { throw Boom() }
      return .null
    }

    for card in cards(of: model, "b") { model.answer(card, behavior: "allow") }
    await answered(sent, count: 3)
    await settle { model.answering.isEmpty }

    #expect(model.cardErrors[refused] != nil)
    #expect(model.inboxFocus == "b")
  }

  // MARK: Drafts

  /// Only a ready or a failed draft shows an enabled Post, so only those hold the user on the item.
  @Test(arguments: [
    Named("aReadyDraftStays", (DraftPost.ready(replyTarget), false)),
    Named("aFailedDraftStays", (DraftPost.failed(replyTarget, error: "HTTP 422"), false)),
    Named("aPostedDraftMovesOn", (DraftPost.posted(replyTarget, url: "https://x", text: "t"), true)),
    Named("aCopyOnlyDraftMovesOn", (DraftPost.copyOnly(reason: nil), true)),
    Named("aCheckingDraftMovesOn", (DraftPost.checking, true)),
    Named("anUnresolvedDraftMovesOn", (DraftPost.unresolved(error: "no comment"), true)),
    Named("aPostingDraftMovesOn", (DraftPost.posting(replyTarget), true)),
    Named("anUnknownDraftMovesOn", (DraftPost.unknown(replyTarget, error: "HTTP 502"), true)),
  ])
  func postingADraftBesideAnotherDraft(_ other: Named<(DraftPost, Bool)>) async throws {
    let (post, movesOn) = other.value
    let (model, sent) = try inbox(
      [draftedSession("a"), draftedSession("b", [.ready(replyTarget), post]), draftedSession("c")], focus: "b")

    model.postDraft("b", ref: itemRef, number: 1, text: "Thanks.")
    await answered(sent)
    await settle { model.postingDrafts.isEmpty }

    #expect(model.inboxFocus == (movesOn ? "c" : "b"))
  }

  // MARK: Waits

  @Test(arguments: [
    Named("anotherOverdueWaitRemains", (["w1", "w2"], "w1")),
    Named("theClearedWaitIsTheOtherOfTwo", (["w1", "w2"], "w2")),
    Named("theClearedWaitIsNotOverdue", (["w2"], "w1")),
  ])
  func clearingAWaitThatIsNotTheItemsLastOverdueWaitStays(_ c: Named<([String], String)>) async throws {
    let (waits, cleared) = c.value
    let (model, sent) = try inbox([overdueSession("a"), overdueSession("b", waits), overdueSession("c")], focus: "b")

    model.clearWait("b", wait: cleared, item: "b")
    await answered(sent)
    await settle { model.clearingWaits.isEmpty }

    #expect(model.inboxFocus == "b")
  }

  /// The Operator holds the waits of a `held:` item, so the Clear wait request names the Operator, and the item
  /// decides the advance.
  @Test func clearingTheLastWaitThatTheOperatorHoldsForTheItemMovesOn() async throws {
    var held = overdueSession("b")
    held.triage?.ref = "held:w1"
    let (model, _) = try inbox(
      [overdueSession("a"), held, overdueSession("c")], others: [DecisionCardWaitsHolder.theOperator()], focus: "b")

    model.clearWait("op", wait: "w1", item: "b")
    await settle { model.inboxFocus != "b" }

    #expect(model.inboxFocus == "c")
  }

  /// Two sessions can each hold a wait with the same id.
  @Test(arguments: [("held:w1", "b"), ("held:w1", "c"), (itemRef, "op")])
  func clearingAnotherSessionsWaitWithTheSameIDStays(ref: String, holder: String) async throws {
    var item = overdueSession("b")
    item.triage?.ref = ref
    let (model, sent) = try inbox(
      [overdueSession("a"), item, overdueSession("c")], others: [DecisionCardWaitsHolder.theOperator()], focus: "b")

    model.clearWait(holder, wait: "w1", item: "b")
    await answered(sent)
    await settle { model.clearingWaits.isEmpty }

    #expect(model.inboxFocus == "b")
    #expect(model.summary("b")?.triage?.details.overdueWaits == ["w1"])
  }

  @Test func anotherSessionsClearWithTheSameIDDoesNotCountForAHeldItem() async throws {
    var held = overdueSession("b", ["w1", "w2"])
    held.triage?.ref = "held:w1,w2"
    let (model, sent) = try inbox(
      [overdueSession("a"), held, overdueSession("c")], others: [DecisionCardWaitsHolder.theOperator()], focus: "b")
    model.clearingWaits = [BoardModel.WaitKey(session: "a", wait: "w1")]

    model.clearWait("op", wait: "w2", item: "b")
    await answered(sent)
    await settle { model.clearingWaits.count == 1 }

    #expect(model.inboxFocus == "b")
  }

  @Test func theAnswerKeepsTheWaitOfAnItemThatReplacedTheClearedOne() async throws {
    let theOperator = DecisionCardWaitsHolder.theOperator()
    let model = appliedModel([overdueSession("b"), theOperator])
    let release = DispatchSemaphore(value: 0)
    let sent = Counter()
    model.send = { _, _ in
      sent.increment()
      release.wait()
      return .null
    }
    model.clearWait("b", wait: "w1", item: "b")
    await settle { sent.value == 1 }
    var held = overdueSession("b")
    held.triage?.ref = "held:w1"
    model.apply(.success([held, theOperator]), followups: nil)
    release.signal()
    await settle { model.clearingWaits.isEmpty }
    try #require(model.clearingWaits.isEmpty)

    #expect(model.summary("b")?.triage?.details.overdueWaits == ["w1"])
  }

  /// The app can't tell which clear is the item's while it lists no Operator.
  @Test func aHeldItemWithoutItsHolderStaysAfterItsLastDraft() async throws {
    var held = draftAndWaitSession("b")
    held.triage?.ref = "held:w1"
    let (model, sent) = try inbox([draftAndWaitSession("a"), held, draftAndWaitSession("c")], focus: "b")
    model.clearingWaits = [BoardModel.WaitKey(session: "a", wait: "w1")]

    model.postDraft("b", ref: "held:w1", number: 1, text: "Thanks.")
    await answered(sent)
    await settle { model.postingDrafts.isEmpty }

    #expect(model.inboxFocus == "b")
  }

  /// sbd leaves the item of a wait that no session owns on the Operator itself.
  @Test func clearingTheLastWaitOfTheOperatorsOwnItemMovesOn() async throws {
    var own = overdueSession("b")
    own.kind = .operator
    own.triage?.source = .report
    own.triage?.ref = "held:w1"
    let (model, _) = try inbox([overdueSession("a"), own, overdueSession("c")], focus: "b")

    model.clearWait("b", wait: "w1", item: "b")
    await settle { model.inboxFocus != "b" }

    #expect(model.inboxFocus == "c")
  }

  // MARK: Pauses

  @Test(arguments: [PauseDue.reminder, .answer])
  func resumingADuePauseMovesOn(_ due: PauseDue) async throws {
    let (model, _) = try inbox(Self.abc.map { dueSession($0, due) }, focus: "b")

    model.resume("b")
    await settle { model.inboxFocus != "b" }

    #expect(model.inboxFocus == "c")
  }

  // MARK: The click-time guard

  @Test func theAdvanceSavesTheItemTheOrderAndTheFocus() throws {
    let (model, _) = try plainInbox()

    #expect(model.inboxAdvance(for: "b") == InboxAdvance(item: "b", order: Self.abc, focus: "b"))
  }

  /// The click pins the focus on the default first item, so a refresh that drops it keeps the pane on it.
  @Test func theAdvanceOfTheDefaultFirstItemPinsTheFocusOnIt() throws {
    let (model, _) = try plainInbox(focus: nil)

    #expect(model.inboxAdvance(for: "a") == InboxAdvance(item: "a", order: Self.abc, focus: "a"))
    #expect(model.inboxFocus == "a")
  }

  @Test func anActionThatDoesNotFinishTheItemHasNoAdvance() throws {
    let (model, _) = try plainInbox()

    #expect(model.inboxAdvance(for: "b", finishes: false) == nil)
  }

  /// The session view of the sidebar shows the session in place of the Inbox.
  @Test(arguments: ["a", "b"])
  func aSessionSelectedInTheSidebarHasNoAdvance(_ id: String) throws {
    let (model, _) = try plainInbox()
    model.selection = id

    #expect(model.inboxAdvance(for: id) == nil)
  }

  @Test(arguments: [MainView.board, .issues, .loops])
  func anotherMainViewHasNoAdvance(_ view: MainView) throws {
    let (model, _) = try plainInbox()
    model.show(view)
    try #require(model.mainView == view)

    #expect(model.inboxAdvance(for: "b") == nil)
  }

  @Test(arguments: [["a", "c"], ["b", "c"]] as [Set<String>])
  func aMultiSelectionHasNoAdvance(_ ids: Set<String>) throws {
    let (model, _) = try plainInbox()
    model.multiSelection = ids
    try #require(model.showsMultiSelectionPane)

    #expect(model.inboxAdvance(for: "b") == nil)
  }

  @Test(arguments: ["a", "c"])
  func anItemOtherThanTheCurrentOneHasNoAdvance(_ id: String) throws {
    let (model, _) = try plainInbox()

    #expect(model.inboxAdvance(for: id) == nil)
  }

  /// The case of the Left the Inbox banner: the pane stays on b after b started working.
  @MainActor
  private func leftTheList() throws -> (BoardModel, Counter) {
    let (model, sent) = try plainInbox()
    var working = needsItem("b", state: .working)
    working.triage = nil
    model.apply(.success([needsItem("a"), working, needsItem("c")]), followups: nil)
    try #require(model.currentInboxItem == "b")
    try #require(!model.triage.contains { $0.id == "b" })
    return (model, sent)
  }

  @Test func theShownSessionThatLeftTheListHasNoAdvance() throws {
    let (model, _) = try leftTheList()

    #expect(model.inboxAdvance(for: "b") == nil)
  }

  @Test func aMessageToTheShownSessionThatLeftTheListStaysOnIt() async throws {
    let (model, sent) = try leftTheList()

    model.send("b", "go on", ref: itemRef)
    await answered(sent)
    await settle { model.sending.isEmpty }

    #expect(model.inboxFocus == "b")
  }

  @Test func anItemThatTheBoardOpenedHasNoAdvance() throws {
    let (model, _) = try plainInbox(focus: "a")
    model.show(.board)

    model.openFromBoard("b")
    try #require(model.visibleView == .inbox)
    try #require(model.currentInboxItem == "b")

    #expect(model.inboxAdvance(for: "b") == nil)
  }

  @Test func anActionOnAnItemThatTheBoardOpenedStaysOnIt() async throws {
    let (model, sent) = try plainInbox(focus: "a")
    model.show(.board)
    model.openFromBoard("b")

    model.send("b", "go on", ref: itemRef)
    await answered(sent)
    await settle { model.sending.isEmpty }

    #expect(model.inboxFocus == "b")
  }

  /// j and k change the place, which ends the open from the Board.
  @Test func anItemThatTheBoardOpenedMovesOnAfterTheUserStepsAwayAndBack() async throws {
    let (model, _) = try plainInbox(focus: "a")
    model.show(.board)
    model.openFromBoard("b")
    model.moveInbox(by: 1)
    model.moveInbox(by: -1)
    try #require(model.inboxFocus == "b")

    model.send("b", "go on", ref: itemRef)
    await settle { model.inboxFocus != "b" }

    #expect(model.inboxFocus == "c")
  }

  @Test func anItemThatTheBoardOpenedHasAnAdvanceAfterTheUserLeavesTheInboxAndReturns() throws {
    let (model, _) = try plainInbox(focus: "a")
    model.show(.board)
    model.openFromBoard("b")
    model.show(.board)
    model.show(.inbox)
    try #require(model.currentInboxItem == "b")

    #expect(model.inboxAdvance(for: "b") != nil)
  }

  @Test func anotherItemHasAnAdvanceAfterTheBoardOpenedOne() throws {
    let (model, _) = try plainInbox(focus: "a")
    model.show(.board)
    model.openFromBoard("b")
    model.inboxFocus = "c"

    #expect(model.inboxAdvance(for: "c") != nil)
  }

  /// The click happens outside the Inbox, and the user shows the Inbox on b before sbd answers. Only the
  /// click-time guard can refuse these, because the success-time guard sees the Inbox on b again.
  @Test(arguments: ["sidebar", "board", "multiSelection"])
  func anActionOutsideTheInboxStaysWhenTheInboxReturnsBeforeSbdAnswers(_ place: String) async throws {
    let (model, release, requests) = try heldInbox()
    switch place {
    case "sidebar": model.selection = "b"
    case "board": model.show(.board)
    default: model.multiSelection = ["a", "c"]
    }

    model.send("b", "go on", ref: itemRef)
    await settle { requests.value == 1 }
    model.multiSelection = []
    model.show(.inbox)
    let returned = model.visibleView == .inbox && !model.showsMultiSelectionPane && model.inboxFocus == "b"
    release.signal()
    await settle { model.sending.isEmpty }

    #expect(returned)
    #expect(model.inboxFocus == "b")
  }

  // MARK: The success-time guard

  @Test func aNilAdvanceChangesNothing() throws {
    let (model, _) = try plainInbox()
    let before = inboxState(model)

    model.completeInboxAdvance(nil)

    #expect(inboxState(model) == before)
  }

  /// The user moves before sbd answers. The late success leaves them where they went.
  @Test(arguments: ["previous", "next", "board", "boardReopen", "sidebar", "multiSelection", "back"])
  func aSuccessAfterTheUserMovedLeavesThemThere(_ move: String) async throws {
    let (model, release, requests) = try heldInbox()
    try #require(move != "back" || model.canGoBack)
    model.send("b", "go on", ref: itemRef)
    await settle { requests.value == 1 }
    switch move {
    case "previous": model.moveInbox(by: -1)
    case "next": model.moveInbox(by: 1)
    case "board": model.show(.board)
    case "boardReopen":
      model.show(.board)
      model.openFromBoard("b")
    case "sidebar": model.selection = "a"
    case "multiSelection": model.multiSelection = ["a", "c"]
    default: model.goBack()
    }
    let moved = inboxState(model)

    release.signal()
    await settle { model.sending.isEmpty }

    #expect(inboxState(model) == moved)
  }

  /// A timer refresh can drop the item before the answer of sbd reaches the app, as when Claude starts working on
  /// the answer. The session stays listed, so the pane stays on it.
  @Test func aRefreshThatDroppedTheItemBeforeTheSuccessStillMovesToTheNextItem() async throws {
    let (model, release, requests) = try heldInbox()
    model.send("b", "go on", ref: itemRef)
    await settle { requests.value == 1 }

    model.apply(.success([needsItem("a"), working("b"), needsItem("c")]), followups: nil)
    release.signal()
    await settle { model.sending.isEmpty }

    #expect(model.inboxFocus == "c")
  }

  @Test func aRefreshThatDroppedTheItemAndTheNextOneMovesPastBoth() throws {
    let (model, _) = try plainInbox()
    let advance = try #require(model.inboxAdvance(for: "b"))
    model.apply(.success([needsItem("a"), working("b"), working("c")]), followups: nil)
    try #require(model.currentInboxItem == "b")

    model.completeInboxAdvance(advance)

    #expect(model.inboxFocus == "a")
  }

  @Test func aSecondActionOnTheSameItemMovesOnOnce() async throws {
    let (model, release, requests) = try heldInbox()
    let jumps = model.inboxJumps
    model.send("b", "go on", ref: itemRef)
    model.choose("b", ref: itemRef, option: 1, action: .send)
    await settle { requests.value == 1 }

    release.signal()
    release.signal()
    await settle { model.sending.isEmpty && model.choosing.isEmpty }

    #expect(model.inboxFocus == "c")
    #expect(model.inboxJumps == jumps + 1)
  }

  @Test func aRefusedCardOfTheBatchStopsTheAdvance() throws {
    let (model, _) = try plainInbox()
    var advance = try #require(model.inboxAdvance(for: "b"))
    advance.cards = [21, 22]
    model.cardErrors[22] = "refused"

    model.completeInboxAdvance(advance)

    #expect(model.inboxFocus == "b")
  }

  @Test func aRefusedCardOutsideTheBatchDoesNotStopTheAdvance() throws {
    let (model, _) = try plainInbox()
    var advance = try #require(model.inboxAdvance(for: "b"))
    advance.cards = [21, 22]
    model.cardErrors[7] = "refused earlier"

    model.completeInboxAdvance(advance)

    #expect(model.inboxFocus == "c")
  }

  /// Errors that earlier actions left on the item do not come from this action.
  @Test func staleErrorsOnTheItemDoNotStopAnOptionsAdvance() async throws {
    let (model, _) = try inbox([cardedSession("a"), cardedSession("b", cards: [21]), cardedSession("c")], focus: "b")
    model.decisionErrors["b"] = "refused earlier"
    model.cardErrors[21] = "refused earlier"

    model.choose("b", ref: itemRef, option: 1, action: .send)
    await settle { model.inboxFocus != "b" }

    #expect(model.inboxFocus == "c")
  }

  // MARK: History

  @Test func backAfterAnActionReturnsToTheAnsweredItem() async throws {
    let (model, _) = try plainInbox()
    model.send("b", "go on", ref: itemRef)
    await settle { model.inboxFocus != "b" }
    try #require(model.inboxFocus == "c")

    model.goBack()

    #expect(model.currentInboxItem == "b")
  }

  /// The answered item stays the first item until a refresh drops it, so that refresh records the empty Inbox.
  @Test func backAfterAnActionOnTheOnlyItemReturnsToItOnceTheItemLeavesTheList() async throws {
    let (model, _) = try inbox([needsItem("b")], focus: "b")
    model.send("b", "go on", ref: itemRef)
    await settle { model.inboxFocus != "b" }
    await pause()
    try #require(model.inboxFocus == nil)
    var working = needsItem("b", state: .working)
    working.triage = nil
    model.apply(.success([working]), followups: nil)
    try #require(model.currentInboxItem == nil)

    model.goBack()

    #expect(model.currentInboxItem == "b")
  }

  @Test func backAfterAcknowledgeDoesNotReturnToTheAcknowledgedItem() throws {
    let (model, _) = try plainInbox()
    model.acknowledge("b")
    try #require(model.inboxFocus == "c")

    model.goBack()

    #expect(model.currentInboxItem != "b")
  }

  @Test(arguments: pauseActions)
  func backAfterPauseDoesNotReturnToThePausedItem(_ action: Named<InboxAdvanceAction>) throws {
    let (model, _) = try plainInbox()
    action.value.act(model, "b")
    try #require(model.inboxFocus == "c")

    model.goBack()

    #expect(model.currentInboxItem != "b")
  }

  @Test func advancingWithPushLetsBackReturnToTheItem() throws {
    let (model, _) = try plainInbox()

    model.advanceInbox(InboxAdvance(item: "b", order: Self.abc, focus: "b"), record: .push)
    try #require(model.inboxFocus == "c")
    model.goBack()

    #expect(model.inboxFocus == "b")
  }

  @Test func advancingWithReplaceRecordsNoNewEntry() throws {
    let (model, _) = try plainInbox()
    let entries = model.history.entries.count

    model.advanceInbox(InboxAdvance(item: "b", order: Self.abc, focus: "b"), record: .replace)

    #expect(model.inboxFocus == "c")
    #expect(model.history.entries.count == entries)
  }

  // MARK: Acknowledge

  @Test func acknowledgingTheOnlyItemClearsTheFocus() throws {
    let (model, _) = try inbox([needsItem("b")], focus: "b")

    model.acknowledge("b")

    #expect(model.inboxFocus == nil)
  }

  /// Acknowledge moves at the click. The answer of sbd must not move a second time.
  @Test func acknowledgeMovesOnOnlyAtTheClick() async throws {
    let (model, sent) = try plainInbox()
    let jumps = model.inboxJumps

    model.acknowledge("b")
    await answered(sent)

    #expect(model.inboxFocus == "c")
    #expect(model.inboxJumps == jumps + 1)
  }

  // MARK: Pause

  /// Pause moves at the click. The answer of sbd must not move a second time.
  @Test(arguments: pauseActions)
  func pauseMovesOnOnlyAtTheClick(_ action: Named<InboxAdvanceAction>) async throws {
    let (model, sent) = try plainInbox()
    let jumps = model.inboxJumps

    action.value.act(model, "b")
    #expect(model.inboxFocus == "c")
    await answered(sent)

    #expect(model.inboxFocus == "c")
    #expect(model.inboxJumps == jumps + 1)
  }

  @Test(arguments: pauseActions)
  func pausingTheOnlyItemClearsTheFocus(_ action: Named<InboxAdvanceAction>) throws {
    let (model, _) = try inbox([needsItem("b")], focus: "b")

    action.value.act(model, "b")

    #expect(model.inboxFocus == nil)
  }

  @Test(arguments: pauseActions)
  func pausingAnotherItemLeavesTheFocus(_ action: Named<InboxAdvanceAction>) async throws {
    let (model, sent) = try plainInbox()

    action.value.act(model, "c")
    await answered(sent)

    #expect(model.inboxFocus == "b")
  }

  /// The second click lands while the first request is in flight, when the Inbox already shows the next item.
  @Test func aSecondPauseClickMovesTheInboxOnce() async throws {
    let (model, sent) = try plainInbox()
    let jumps = model.inboxJumps

    model.pause("b")
    model.pause("b")
    await answered(sent)

    #expect(model.inboxFocus == "c")
    #expect(model.inboxJumps == jumps + 1)
  }

  // MARK: Review fixes

  /// b's card item ranks first and c's info item ranks last, but the list draws the Needs you section before the
  /// Ready to merge one: b, c, m.
  @Test func theNextItemIsTheNextOneThatTheListDraws() async throws {
    let b = needsItem("b", card: true)
    let m = needsItem("m", state: .readyToMerge)
    var c = needsItem("c")
    c.triage = TriageItem(title: "Done", kind: .info, summary: "", source: .summary, ref: itemRef)
    let (model, _) = try inbox([b, m, c], focus: "b")
    try #require(model.inboxOrder == ["b", "c", "m"])

    model.choose("b", ref: itemRef, option: 1, action: .send)
    await settle { model.inboxFocus != "b" }

    #expect(model.inboxFocus == "c")
  }

  /// a's item shows its own group message and c's. Send All answers both from a's item.
  @MainActor
  private func groupMessages(refusing refused: Int64?) throws -> (BoardModel, Counter) {
    let list = [try carded(needsItem("a"), kind: .send, card: 1), try carded(needsItem("c"), kind: .send, card: 3)]
    let (model, _) = try inbox(list, focus: "a")
    let sent = Counter()
    model.send = { _, args in
      sent.increment()
      if let refused, args["card"] == .number(Double(refused)) { throw Boom() }
      return .null
    }
    let shown = try #require(model.sessions.first { $0.id == "a" })
    let batch = Card.inbox(shown, all: model.sessions)
    try #require(batch.map(\.id) == [1, 3])
    for card in batch { model.answer(card, behavior: "allow", batch: batch.map(\.id)) }
    return (model, sent)
  }

  @Test(arguments: [1, 3] as [Int64])
  func sendAllWithOneGroupMessageRefusedStaysOnTheItem(_ refused: Int64) async throws {
    let (model, sent) = try groupMessages(refusing: refused)

    await answered(sent, count: 2)
    await settle { model.answering.isEmpty }

    #expect(model.cardErrors[refused] != nil)
    #expect(model.inboxFocus == "a")
  }

  @Test func sendAllOverGroupMessagesOfTwoSessionsMovesOnOnce() async throws {
    let (model, sent) = try groupMessages(refusing: nil)
    let jumps = model.inboxJumps

    await settle { model.inboxFocus != "a" }
    await answered(sent, count: 2)

    #expect(model.inboxFocus == "c")
    #expect(model.inboxJumps == jumps + 1)
  }

  /// The default first item leaves the list before sbd answers. Back still finds it.
  @Test func backReturnsToTheDefaultFirstItemThatARefreshDroppedBeforeTheSuccess() async throws {
    let (model, release, requests) = try heldInbox(focus: nil)
    try #require(model.currentInboxItem == "a")
    model.send("a", "go on", ref: itemRef)
    await settle { requests.value == 1 }
    model.apply(.success([working("a"), needsItem("b"), needsItem("c")]), followups: nil)
    release.signal()
    await settle { model.sending.isEmpty }
    try #require(model.inboxFocus == "b")

    model.goBack()

    #expect(model.currentInboxItem == "a")
  }

  /// b leaves the app's sessions before sbd answers, so the pane already shows another item.
  @Test func aSuccessAfterTheItemLeftTheSessionsLeavesThePaneWhereItIs() async throws {
    let (model, release, requests) = try heldInbox()
    model.send("b", "go on", ref: itemRef)
    await settle { requests.value == 1 }
    model.apply(.success([needsItem("a"), needsItem("c")]), followups: nil)
    try #require(model.currentInboxItem == "a")
    let jumps = model.inboxJumps

    release.signal()
    await settle { model.sending.isEmpty }

    #expect(model.currentInboxItem == "a")
    #expect(model.inboxJumps == jumps)
  }

  /// The card still waits for an answer, so a message to the session does not finish the item.
  @Test func aMessageToAnItemWithAnOpenCardStaysOnTheItem() async throws {
    let (model, sent) = try inbox([cardedSession("a"), cardedSession("b"), cardedSession("c")], focus: "b")
    let ref = try #require(model.sessions.first { $0.id == "b" }?.triage?.ref)

    model.send("b", "go on", ref: ref)
    await answered(sent)
    await settle { model.sending.isEmpty }

    #expect(model.inboxFocus == "b")
  }

  @Test func postingTheDraftOfAnItemWithAnOverdueWaitStaysOnTheItem() async throws {
    let (model, sent) = try inbox(["a", "b", "c"].map(draftAndWaitSession), focus: "b")

    model.postDraft("b", ref: itemRef, number: 1, text: "Thanks.")
    await answered(sent)
    await settle { model.postingDrafts.isEmpty }

    #expect(model.inboxFocus == "b")
  }

  @Test func clearingTheWaitOfAnItemWithAReadyDraftStaysOnTheItem() async throws {
    let (model, sent) = try inbox(["a", "b", "c"].map(draftAndWaitSession), focus: "b")

    model.clearWait("b", wait: "w1", item: "b")
    await answered(sent)
    await settle { model.clearingWaits.isEmpty }

    #expect(model.inboxFocus == "b")
  }

  /// The Operator can hold a wait with the id of the item's own wait.
  @Test func postingADraftWhileAnotherSessionsWaitWithTheSameIDClearsStays() async throws {
    let (model, sent) = try inbox(["a", "b", "c"].map(draftAndWaitSession), focus: "b")
    model.clearingWaits = [BoardModel.WaitKey(session: "op", wait: "w1")]

    model.postDraft("b", ref: itemRef, number: 1, text: "Thanks.")
    await answered(sent)
    await settle { model.postingDrafts.isEmpty }

    #expect(model.inboxFocus == "b")
  }

  /// sbd accepted the first post, and no refresh has listed the draft as posted yet.
  @Test func postingTheSecondOfTwoReadyDraftsAfterTheFirstPostedMovesOn() async throws {
    let two: [DraftPost] = [.ready(replyTarget), .ready(replyTarget)]
    let (model, sent) = try inbox(["a", "b", "c"].map { draftedSession($0, two) }, focus: "b")
    model.postDraft("b", ref: itemRef, number: 1, text: "First.")
    await answered(sent)
    await settle { model.postingDrafts.isEmpty }
    try #require(model.inboxFocus == "b")

    model.postDraft("b", ref: itemRef, number: 2, text: "Second.")
    await settle { model.inboxFocus != "b" }

    #expect(model.inboxFocus == "c")
  }

  /// sbd accepted the first Clear wait, and no refresh has dropped the wait yet.
  @Test func clearingTheSecondOfTwoOverdueWaitsAfterTheFirstClearedMovesOn() async throws {
    let (model, sent) = try inbox(["a", "b", "c"].map { overdueSession($0, ["w1", "w2"]) }, focus: "b")
    model.clearWait("b", wait: "w1", item: "b")
    await answered(sent)
    await settle { model.clearingWaits.isEmpty }
    try #require(model.inboxFocus == "b")

    model.clearWait("b", wait: "w2", item: "b")
    await settle { model.inboxFocus != "b" }

    #expect(model.inboxFocus == "c")
  }

  // MARK: Second review fixes

  /// Both posts start before sbd answers either. The first is refused, so the item still holds a draft to post.
  @Test func aSecondPostStaysOnTheItemWhenTheFirstPostInFlightIsRefused() async throws {
    let two: [DraftPost] = [.ready(replyTarget), .ready(replyTarget)]
    let (model, _) = try inbox(["a", "b", "c"].map { draftedSession($0, two) }, focus: "b")
    let first = MessageDrafts.replyKey(session: "b", ref: itemRef, number: 1)
    let release = DispatchSemaphore(value: 0)
    model.send = { _, args in
      if args["draft"] == .number(1) { throw Boom() }
      release.wait()
      return .null
    }

    model.postDraft("b", ref: itemRef, number: 1, text: "First.")
    model.postDraft("b", ref: itemRef, number: 2, text: "Second.")
    await settle { model.draftErrors[first] != nil }
    release.signal()
    await settle { model.postingDrafts.isEmpty }

    #expect(model.draftErrors[first] != nil)
    #expect(model.inboxFocus == "b")
  }

  /// A deferred card waits for the user's own prompt, which the message is.
  @Test func aMessageToAnItemWhoseOnlyCardIsDeferredMovesOn() async throws {
    var b = try cardedSession("b")
    b.cards[0].deferred = true
    let (model, _) = try inbox([cardedSession("a"), b, cardedSession("c")], focus: "b")
    let ref = try #require(model.sessions.first { $0.id == "b" }?.triage?.ref)

    model.send("b", "go on", ref: ref)
    await settle { model.inboxFocus != "b" }

    #expect(model.inboxFocus == "c")
  }

  /// b's item also shows c's group message. That message stays on c's own item, so it does not hold b.
  @Test func cancellingTheSessionsOwnGroupMessageMovesOnPastAnotherSessionsMessage() async throws {
    let list = [try carded(needsItem("b"), kind: .send, card: 2), try carded(needsItem("c"), kind: .send, card: 3)]
    let (model, _) = try inbox(list, focus: "b")
    let own = try #require(cards(of: model, "b").first)

    model.answer(own, behavior: "deny")
    await settle { model.inboxFocus != "b" }

    #expect(model.inboxFocus == "c")
  }

  /// A refresh replaced b's item with a new one under another ref before sbd answered the post. The new item's draft
  /// 1 is another draft.
  @Test func aPostsSuccessLeavesTheDraftOfANewerItemReady() async throws {
    let (model, release, requests) = heldModel(["a", "b", "c"].map { draftedSession($0) })
    model.show(.inbox)
    model.inboxFocus = "b"
    model.postDraft("b", ref: itemRef, number: 1, text: "Thanks.")
    await settle { requests.value == 1 }

    model.apply(
      .success([draftedSession("a"), draftedSession("b", ref: "summary:2"), draftedSession("c")]), followups: nil)
    release.signal()
    await settle { model.postingDrafts.isEmpty }

    let draft = model.sessions.first { $0.id == "b" }?.triage?.drafts.first
    #expect(draft?.post == .ready(replyTarget))
  }

  /// The focus names a session that the app no longer lists, so the pane shows the first item, a. Before sbd
  /// answers, a refresh drops a's item and puts the highlighted d first.
  @Test func anActionOnTheFallbackItemMovesOnAndBackReturnsToIt() async throws {
    let (model, release, requests) = try heldInbox(focus: "gone")
    try #require(model.currentInboxItem == "a")
    model.send("a", "go on", ref: itemRef)
    await settle { requests.value == 1 }
    var d = needsItem("d")
    d.highlighted = true
    model.apply(.success([working("a"), needsItem("b"), needsItem("c"), d]), followups: nil)
    try #require(model.inboxOrder.first == "d")

    release.signal()
    await settle { model.sending.isEmpty }
    try #require(model.inboxFocus == "b")
    model.goBack()

    #expect(model.currentInboxItem == "a")
  }

  /// A refresh lists b's removal as queued before sbd answers the Retry, so b leaves the app's sessions.
  @Test func aRetryMovesOnWhenARefreshQueuedTheRemovalFirst() async throws {
    let (model, release, requests) = heldModel(["a", "b", "c"].map { removalSession($0, .failed) })
    model.show(.inbox)
    model.inboxFocus = "b"
    try #require(model.inboxOrder == ["a", "b", "c"])
    model.retryRemoval("b")
    await settle { requests.value == 1 }

    model.apply(
      .success([removalSession("a", .failed), removalSession("b", .queued), removalSession("c", .failed)]),
      followups: nil)
    release.signal()
    await settle { model.answeringRemovals.isEmpty }

    #expect(model.inboxFocus == "c")
  }
}
