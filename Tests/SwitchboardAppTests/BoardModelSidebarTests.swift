import AppKit
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// The shapes that a session with a pause can have in sbd's summary, and the sidebar group of each.
private enum PauseShape: String, CaseIterable, CustomTestStringConvertible {
  case hidden, pausing, dueReminder, dueAnswer, wokenNeedsYou, wokenReadyToMerge, wokenCanContinue
  case wokenReadyForReview, wokenWaiting, wokenWorking, wokenMerged, markedDone

  var session: SessionSummary {
    switch self {
    case .hidden: return pausedItem("a")
    case .pausing:
      var s = pausedItem("a")
      s.claudePid = 42
      return s
    case .dueReminder: return pausedItem("a", state: .needsYou, due: .reminder)
    case .dueAnswer: return pausedItem("a", state: .needsYou, due: .answer)
    case .wokenNeedsYou: return pausedItem("a", state: .needsYou, woke: "CI failed")
    case .wokenReadyToMerge: return pausedItem("a", state: .readyToMerge, woke: "CI failed")
    case .wokenCanContinue: return pausedItem("a", state: .canContinue, woke: "CI failed")
    case .wokenReadyForReview: return pausedItem("a", state: .readyForReview, woke: "CI failed")
    case .wokenWaiting: return pausedItem("a", state: .waiting, woke: "CI failed")
    case .wokenWorking: return pausedItem("a", state: .working, woke: "CI failed")
    case .wokenMerged: return pausedItem("a", state: .done, woke: "the PR merged")
    case .markedDone:
      var s = pausedItem("a", state: .done)
      s.markedDone = true
      return s
    }
  }

  var group: BoardModel.SidebarGroup.Key {
    switch self {
    case .hidden, .pausing: .paused
    case .dueReminder, .dueAnswer, .wokenNeedsYou: .state(.needsYou)
    case .wokenReadyToMerge: .state(.readyToMerge)
    case .wokenCanContinue: .state(.canContinue)
    case .wokenReadyForReview: .state(.readyForReview)
    case .wokenWaiting: .state(.waiting)
    case .wokenWorking: .state(.working)
    case .wokenMerged, .markedDone: .state(.done)
    }
  }
}

@MainActor
@Suite struct BoardModelSidebar {
  func summary(_ id: String, parent: String? = nil, manager: Bool = false, state: AttentionState = .working)
    -> SessionSummary
  {
    var s = needsItem(id, manager: manager, state: state)
    s.parent = parent
    return s
  }

  func model(_ sessions: [SessionSummary], followups: [SessionSummary]? = nil) -> BoardModel {
    appliedModel(sessions, followups: followups)
  }

  @Test func aManagerChildIsTopLevel() {
    let model = model([summary("m", manager: true), summary("a", parent: "m"), summary("b", parent: "m")])
    #expect(shown(model) == ["working: a,b"])
  }

  @Test func aChildOfAnOrdinarySessionStillNests() {
    let model = model([summary("p"), summary("c", parent: "p")])
    #expect(shown(model) == ["working: p,>c"])
  }

  @Test func theManagerIsPinnedAndNotInAStateGroup() {
    for state in [AttentionState.working, .needsYou, .done] {
      let model = model([summary("m", manager: true, state: state), summary("a", parent: "m")])
      #expect(model.managers.map(\.id) == ["m"])
      let ids = model.sidebarGroups.flatMap { $0.rows.map(\.id) }
      #expect(!ids.contains("m"))
      #expect(ids == ["a"])
    }
  }

  @Test func managerConversationsArePinnedNewestActivityFirst() {
    var old = summary("m1", manager: true)
    old.lastActivity = 1
    var recent = summary("m2", manager: true)
    recent.lastActivity = 2
    let model = model([old, recent, summary("a")])
    #expect(model.managers.map(\.id) == ["m2", "m1"])
    #expect(model.listedIDs == ["m2", "m1", "a"])
  }

  @Test func theStarOpensTheMostRecentConversationEvenWhenAnotherNeedsYou() async {
    var waiting = summary("m1", manager: true, state: .needsYou)
    waiting.lastActivity = 1
    let sent = await firstRequest {
      $0.apply(.success([waiting, summary("m2", manager: true)]), followups: nil)
      $0.openManager()
    }
    #expect(sent.op == "manager")
    #expect(sent.args["session"] == nil)
  }

  @Test func withoutAManagerThereIsNoPinnedRow() {
    #expect(model([summary("a")]).managers.isEmpty)
  }

  @Test func aGrandchildOfTheManagerNestsUnderItsParent() {
    let model = model([summary("m", manager: true), summary("a", parent: "m"), summary("g", parent: "a")])
    #expect(shown(model) == ["working: a,>g"])
  }

  @Test func aManagerWithNoChildrenLeavesTheSessionsListEmpty() {
    let model = model([summary("m", manager: true)])
    #expect(model.sidebarGroups.isEmpty)
    #expect(model.sessionsListIsEmpty)
  }

  @Test func withNoSessionsTheSessionsListIsEmpty() {
    #expect(model([]).sessionsListIsEmpty)
  }

  @Test func ordinarySessionsFillTheSessionsList() {
    #expect(!model([summary("a")]).sessionsListIsEmpty)
  }

  @Test func anUnreachableServiceIsNotAnEmptySessionsList() {
    struct Down: Error {}
    let model = model([])
    model.apply(.failure(Down()), followups: nil)
    #expect(!model.sessionsListIsEmpty)
  }

  @Test func aChildInAnotherStateIsTopLevelInItsOwnGroup() {
    let model = model([summary("p"), summary("c", parent: "p", state: .needsYou)])
    #expect(shown(model) == ["needsYou: c", "working: p"])
  }

  @Test func aFollowupThatHasNotStartedShowsInItsGroup() {
    let model = model([summary("a")], followups: [summary("f", state: .notStarted)])
    #expect(shown(model) == ["working: a", "notStarted: f"])
  }

  @Test func readyForReviewGroupSitsBetweenClaudeCanContinueAndWaiting() {
    let model = model([
      summary("w", state: .waiting), summary("r", state: .readyForReview), summary("c", state: .canContinue),
    ])
    #expect(shown(model) == ["canContinue: c", "readyForReview: r", "waiting: w"])
  }

  // MARK: The Paused group

  @Test func thePausedGroupComesAfterWorkingAndBeforeDone() {
    let others = AttentionState.allCases.map { summary($0.rawValue, state: $0) }

    let keys = model([pausedItem("p")] + others).sidebarGroups.map(\.key)

    #expect(
      keys == [
        .state(.needsYou), .state(.readyToMerge), .state(.canContinue), .state(.readyForReview), .state(.waiting),
        .state(.working), .paused, .state(.done), .state(.stale), .state(.notStarted),
      ])
  }

  @Test func thePausedGroupsHeaderReadsPaused() {
    #expect(model([pausedItem("p")]).sidebarGroups.map(\.key.title) == ["Paused"])
  }

  @Test(arguments: PauseShape.allCases)
  private func aSessionWithAPauseIsOnlyInTheGroupOfItsShape(_ shape: PauseShape) {
    let groups = model([shape.session]).sidebarGroups

    #expect(groups.map(\.key) == [shape.group])
    #expect(groups.flatMap { $0.rows.map(\.id) } == ["a"])
  }

  @Test func collapsingThePausedGroupHidesItsRowsFromNavigation() {
    let model = model([pausedItem("p"), summary("w", state: .waiting)])

    model.collapsed = [.paused]

    #expect(model.listedIDs == ["w"])
  }

  @Test func collapsingWaitingKeepsThePausedRowsInNavigation() {
    let model = model([pausedItem("p"), summary("w", state: .waiting)])

    model.collapsed = [.state(.waiting)]

    #expect(model.listedIDs == ["p"])
  }

  // MARK: The Operator (#410)

  /// The Operator, which has no sidebar row. Its work shows in the Loops tab's Background Activity.
  func theOperator(_ id: String = "op", state: AttentionState = .waiting) -> SessionSummary {
    var s = summary(id, manager: true, state: state)
    s.kind = .operator
    s.name = Manager.operatorName
    return s
  }

  @Test(arguments: [AttentionState.working, .waiting, .needsYou])
  func theOperatorHasNoSidebarRow(_ state: AttentionState) {
    let model = model([summary("m", manager: true), theOperator(state: state), summary("a")])

    #expect(!model.listedIDs.contains("op"))
  }

  @Test func withOnlyTheOperatorTheSessionsListIsEmpty() {
    #expect(model([theOperator()]).sessionsListIsEmpty)
  }

  @Test func aMultiSelectionLeavesOutTheOperator() {
    let model = model([summary("m", manager: true), theOperator(), summary("a"), summary("b")])

    model.setMultiSelection(["m", "op", "a", "b"])

    #expect(model.multiSelected.map(\.id) == ["m", "a", "b"])
  }

  /// A refresh that keeps a multi-selection with no `selection` selects the first kept row in the sidebar.
  @Test func keepingAMultiSelectionNeverSelectsTheOperator() {
    let model = model([theOperator(), summary("a"), summary("b")])

    model.keepMultiSelection(["op", "a", "b"], onBoard: false)

    #expect(model.selection == "a")
  }

  @Test func theManagerStaysSelectedAcrossARefresh() {
    let sessions = [summary("m", manager: true, state: .needsYou)]
    let model = model(sessions)
    model.selection = "m"
    model.apply(.success(sessions), followups: nil)
    #expect(model.managers.map(\.id) == ["m"])
    #expect(model.selection == "m")
    #expect(model.selected?.id == "m")
  }
}
