import AppKit
import SwitchboardCore
import Testing

@testable import SwitchboardApp

private func session(_ id: String, _ state: AttentionState, highlighted: Bool = false) -> SessionSummary {
  var s = needsItem(id, state: state)
  if highlighted { s.highlighted = true }
  return s
}

/// A working session with no Inbox item.
private func working(_ id: String) -> SessionSummary {
  var s = needsItem(id, state: .working)
  s.triage = nil
  return s
}

/// The Inbox draws d (Highlighted), c (Needs you), b (Ready to merge), then a (Claude can continue). Session w works
/// and has no item. `triage` ranks b and c alike and sorts them by id. Its order therefore differs from the drawn one.
private let inboxSessions = [
  session("a", .canContinue), session("b", .readyToMerge), session("c", .needsYou),
  session("d", .canContinue, highlighted: true), working("w"),
]

private let drawnOrder = ["d", "c", "b", "a"]

@MainActor
private func steppableInbox(sourceLocation: SourceLocation = #_sourceLocation) throws -> BoardModel {
  let model = appliedModel(inboxSessions)
  try #require(model.inboxOrder == drawnOrder, sourceLocation: sourceLocation)
  try #require(model.triage.map(\.id) != model.inboxOrder, sourceLocation: sourceLocation)
  return model
}

/// The model with the Inbox showing and its focus on `focus`.
@MainActor
private func showingInbox(focus: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> BoardModel {
  let model = try steppableInbox(sourceLocation: sourceLocation)
  model.show(.inbox)
  model.inboxFocus = focus
  try #require(model.visibleView == .inbox, sourceLocation: sourceLocation)
  try #require(model.currentInboxItem == focus, sourceLocation: sourceLocation)
  return model
}

/// The model with session `id` selected and the Inbox's focus on `inboxFocus`. A step that read the focus instead of
/// the selection would land elsewhere.
@MainActor
private func showingSession(
  _ id: String, inboxFocus: String, sourceLocation: SourceLocation = #_sourceLocation
) throws -> BoardModel {
  let model = try steppableInbox(sourceLocation: sourceLocation)
  model.show(.inbox)
  model.inboxFocus = inboxFocus
  model.selection = id
  try #require(model.visibleView == nil, sourceLocation: sourceLocation)
  return model
}

/// A step and the item where it lands.
struct InboxStep: Sendable, CustomTestStringConvertible {
  var from: String
  var step: Int
  var to: String
  var testDescription: String { "\(step > 0 ? "next" : "previous") from \(from) lands on \(to)" }
}

private let listViews: [MainView] = [.board, .issues, .loops]

@MainActor
@Suite struct BoardModelInboxStep {
  // MARK: While the Inbox shows

  /// From c, the drawn order gives b. `triage` order would give a.
  @Test(arguments: [
    InboxStep(from: "c", step: 1, to: "b"),
    InboxStep(from: "c", step: -1, to: "d"),
    InboxStep(from: "b", step: 1, to: "a"),
    InboxStep(from: "b", step: -1, to: "c"),
    InboxStep(from: "a", step: 1, to: "d"),
    InboxStep(from: "d", step: -1, to: "a"),
  ])
  func inTheInboxAStepMovesTheFocusInTheDrawnOrderAndStaysInTheInbox(_ step: InboxStep) throws {
    let model = try showingInbox(focus: step.from)

    model.selectAdjacentInboxItem(by: step.step)

    #expect(model.currentInboxItem == step.to)
    #expect(model.selection == nil)
    #expect(model.visibleView == .inbox)
  }

  @Test func inTheInboxAStepAddsOneHistoryEntry() throws {
    let model = try showingInbox(focus: "c")
    let before = model.history.entries.count

    model.selectAdjacentInboxItem(by: 1)

    #expect(model.history.entries.count == before + 1)
    #expect(model.history.current == NavLocation(place: .inbox("b"), terminal: false))
    #expect(model.history.current == model.location)
  }

  /// The arrow keys keep moving the list after the step, as they do after ⇧⌘].
  @Test(arguments: [1, -1])
  func inTheInboxAStepAsksTheListToTakeKeyboardFocus(_ step: Int) throws {
    let model = try showingInbox(focus: "c")
    let before = model.listFocusRequests

    model.selectAdjacentInboxItem(by: step)

    #expect(model.listFocusRequests == before + 1)
  }

  @Test func inTheInboxNextNeedingYouLeavesTheListFocusAsItWas() throws {
    let model = try showingInbox(focus: "c")
    let before = model.listFocusRequests

    model.selectNextNeedingYou()

    #expect(model.currentInboxItem == "b")
    #expect(model.listFocusRequests == before)
  }

  // MARK: From a session's own view

  /// The Inbox's focus sits on a session other than `from`. A step that read the focus would land elsewhere. w has no
  /// Inbox item. Next goes from w to the first item, and previous goes to the last.
  @Test(arguments: [
    (InboxStep(from: "c", step: 1, to: "b"), "a"),
    (InboxStep(from: "c", step: -1, to: "d"), "a"),
    (InboxStep(from: "b", step: 1, to: "a"), "a"),
    (InboxStep(from: "b", step: -1, to: "c"), "a"),
    (InboxStep(from: "a", step: 1, to: "d"), "c"),
    (InboxStep(from: "d", step: -1, to: "a"), "c"),
    (InboxStep(from: "w", step: 1, to: "d"), "c"),
    (InboxStep(from: "w", step: -1, to: "a"), "c"),
  ])
  func fromASessionAStepSelectsTheAdjacentInboxSession(_ step: InboxStep, _ inboxFocus: String) throws {
    let model = try showingSession(step.from, inboxFocus: inboxFocus)

    model.selectAdjacentInboxItem(by: step.step)

    #expect(model.selection == step.to)
    #expect(model.visibleView == nil)
  }

  @Test func fromASessionAStepAddsOneHistoryEntry() throws {
    let model = try showingSession("c", inboxFocus: "a")
    let before = model.history.entries.count

    model.selectAdjacentInboxItem(by: 1)

    #expect(model.history.entries.count == before + 1)
    #expect(model.history.current == NavLocation(place: .session("b"), terminal: false))
    #expect(model.history.current == model.location)
  }

  @Test func backAfterAStepFromASessionReturnsToThatSession() throws {
    let model = try showingSession("c", inboxFocus: "a")

    model.selectAdjacentInboxItem(by: 1)
    model.goBack()

    #expect(model.selection == "c")
  }

  /// Next Needing You walks only `needsUser`, which leaves out a. The step from b reaches a.
  @Test func nextNeedingYouSkipsTheClaudeCanContinueSessionThatTheStepReaches() throws {
    let model = try showingSession("b", inboxFocus: "c")

    model.selectNextNeedingYou()

    #expect(model.selection == "c")
  }

  // MARK: From the Board, Issues, and Loops

  /// The Inbox's focus sits on c. A step that read the focus would land on b or d.
  @Test(arguments: listViews, [(1, "d"), (-1, "a")])
  func fromAListViewNextSelectsTheFirstInboxSessionAndPreviousTheLast(_ view: MainView, _ step: (Int, String)) throws {
    let model = try steppableInbox()
    model.inboxFocus = "c"
    model.show(view)
    try #require(model.visibleView == view)

    model.selectAdjacentInboxItem(by: step.0)

    #expect(model.selection == step.1)
    #expect(model.visibleView == nil)
  }

  @Test(arguments: listViews)
  func fromAListViewAStepAddsOneHistoryEntry(_ view: MainView) throws {
    let model = try steppableInbox()
    model.show(view)
    let before = model.history.entries.count

    model.selectAdjacentInboxItem(by: 1)

    #expect(model.history.entries.count == before + 1)
    #expect(model.history.current == NavLocation(place: .session("d"), terminal: false))
    #expect(model.history.current == model.location)
  }

  // MARK: A multi-selection over the Inbox

  /// A sidebar selection of two rows leaves `selection` nil, so `visibleView` still says the Inbox while the detail
  /// pane shows the multi-selection. The Inbox's focus sits on c. A step that moved the focus would land on b or d.
  @Test(arguments: [(1, "d"), (-1, "a")])
  func overAMultiSelectionNextSelectsTheFirstInboxSessionAndPreviousTheLast(_ step: (Int, String)) throws {
    let model = try showingInbox(focus: "c")
    model.sidebarSelection.wrappedValue = ["b", "w"]
    try #require(model.visibleView == .inbox)
    try #require(model.showsMultiSelectionPane)

    model.selectAdjacentInboxItem(by: step.0)

    #expect(model.selection == step.1)
    #expect(!model.showsMultiSelectionPane)
    #expect(model.inboxFocus == "c")
  }

  // MARK: An empty Inbox

  @Test(arguments: [.inbox] + listViews, [1, -1])
  func anEmptyInboxLeavesTheViewAsItWas(_ view: MainView, _ step: Int) throws {
    let model = appliedModel([working("w")])
    model.show(view)
    try #require(model.inboxOrder.isEmpty)
    let before = model.history.entries.count

    model.selectAdjacentInboxItem(by: step)

    #expect(model.selection == nil)
    #expect(model.visibleView == view)
    #expect(model.inboxFocus == nil)
    #expect(model.history.entries.count == before)
  }

  @Test(arguments: [1, -1])
  func anEmptyInboxKeepsTheSelectedSession(_ step: Int) throws {
    let model = appliedModel([working("w"), working("x")])
    model.selection = "w"
    try #require(model.inboxOrder.isEmpty)
    let before = model.history.entries.count

    model.selectAdjacentInboxItem(by: step)

    #expect(model.selection == "w")
    #expect(model.history.entries.count == before)
  }
}
