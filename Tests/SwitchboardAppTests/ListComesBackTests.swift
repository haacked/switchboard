import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// A list with three rows, and a change that makes the list stop drawing one of them.
struct KeptList: Sendable, CustomTestStringConvertible {
  let testDescription: String
  let list: SessionList
  /// Two rows that `hide` leaves drawn, and the row that it hides.
  let id: String
  let stays: String
  let hides: String
  /// A session of the other list.
  let away: String
  let hide: @MainActor @Sendable (BoardModel) -> Void
  let unhide: @MainActor @Sendable (BoardModel) -> Void

  var rows: Set<String> { [id, stays, hides] }

  static let all = [
    KeptList(
      testDescription: "Sessions, the search field", list: .sessions, id: "a", stays: "b", hides: "w", away: "m",
      hide: { $0.sidebarQuery = "keep" }, unhide: { $0.sidebarQuery = "" }),
    KeptList(
      testDescription: "Sessions, a collapsed section", list: .sessions, id: "a", stays: "b", hides: "w", away: "m",
      hide: { $0.collapsed.insert(.state(.working)) }, unhide: { $0.collapsed.remove(.state(.working)) }),
    KeptList(
      testDescription: "Chats, the closed Archive", list: .chats, id: "m", stays: "c", hides: "z", away: "a",
      hide: { $0.showingArchive = false }, unhide: { $0.showingArchive = true }),
  ]

  /// Sessions draws `a` and `b` in one section and `w` in another. Only `a` and `b` match the search text "keep".
  /// Chats draws `m` and `c`, and `z` in its Archive, which is open.
  @MainActor func model() -> BoardModel {
    var a = needsItem("a")
    a.name = "keep-a"
    var b = needsItem("b")
    b.name = "keep-b"
    let model = appliedModel([
      a, b, needsItem("w", state: .working), needsItem("m", manager: true), chatItem("c", group: "g1"),
      groupConversation("z", lastActivity: 2, archived: true),
    ])
    model.showingArchive = true
    return model
  }

  /// A model whose list shows with `ids` selected, as clicks on its rows select them. The first is `selection`.
  @MainActor func model(selecting ids: [String]) -> BoardModel {
    let model = model()
    model.open(list.view)
    model.selection = ids.first
    if ids.count > 1 { model.selection(in: list).wrappedValue = Set(ids) }
    return model
  }

  /// Applies the model's sessions without `ids`, as a refresh does after sbd removed them.
  @MainActor func remove(_ ids: Set<String>, from model: BoardModel) {
    model.apply(.success(model.allSessions.filter { !ids.contains($0.id) }), followups: nil)
  }
}

private let viewsWithoutLists: [MainView] = [.inbox, .board, .issues, .loops]

@MainActor
@Suite struct ListComesBackWithItsRows {
  @Test(arguments: KeptList.all)
  func theFixtureDrawsEveryRowUntilItHidesOne(_ kept: KeptList) {
    let model = kept.model()
    #expect(Set(model.order(of: kept.list)) == kept.rows)

    kept.hide(model)
    #expect(Set(model.order(of: kept.list)) == [kept.id, kept.stays])

    kept.unhide(model)
    #expect(Set(model.order(of: kept.list)) == kept.rows)
  }

  @Test(arguments: KeptList.all)
  func aSessionWhoseRowTheListHidesIsNotSelectedAgain(_ kept: KeptList) {
    let model = kept.model(selecting: [kept.hides])
    model.open(.board)
    kept.hide(model)

    model.open(kept.list.view)

    #expect(model.selection == nil)
    #expect(model.shownView == kept.list.view)
  }

  @Test(arguments: KeptList.all)
  func aSessionWhoseRowStillShowsIsSelectedAgain(_ kept: KeptList) {
    let model = kept.model(selecting: [kept.stays])
    model.open(.board)
    kept.hide(model)

    model.open(kept.list.view)

    #expect(model.selection == kept.stays)
  }

  @Test(arguments: KeptList.all)
  func aRowThatShowedAgainBeforeTheReturnIsSelected(_ kept: KeptList) {
    let model = kept.model(selecting: [kept.hides])
    model.open(.board)
    kept.hide(model)
    kept.unhide(model)

    model.open(kept.list.view)

    #expect(model.selection == kept.hides)
  }

  /// The list showed with nothing selected, so that is how the window left it.
  @Test(arguments: KeptList.all)
  func aListThatCameBackEmptyStaysEmptyOnceTheRowShows(_ kept: KeptList) {
    let model = kept.model(selecting: [kept.hides])
    model.open(.board)
    kept.hide(model)
    model.open(kept.list.view)
    model.open(.board)
    kept.unhide(model)

    model.open(kept.list.view)

    #expect(model.selection == nil)
    #expect(model.shownView == kept.list.view)
  }
}

/// How the window comes to show a list with nothing selected, from the list with `id` selected.
struct EmptyVia: Sendable, CustomTestStringConvertible {
  let testDescription: String
  let run: @MainActor @Sendable (BoardModel, KeptList) -> Void

  static let all = [
    EmptyVia(testDescription: "Back") { model, _ in model.goBack() },
    EmptyVia(testDescription: "a deselect, Back, and Forward") { model, kept in
      model.selection(in: kept.list).wrappedValue = []
      model.goBack()
      model.goForward()
    },
    EmptyVia(testDescription: "Recent Places") { model, kept in
      model.go(to: NavLocation(place: kept.list == .sessions ? .sessions : .chats, terminal: false))
    },
    EmptyVia(testDescription: "a deselect") { model, kept in model.selection(in: kept.list).wrappedValue = [] },
  ]
}

@MainActor
@Suite struct ListComesBackEmpty {
  @Test(arguments: KeptList.all, EmptyVia.all)
  func aListLeftWithNothingSelectedComesBackEmpty(_ kept: KeptList, _ via: EmptyVia) throws {
    let model = kept.model(selecting: [kept.id])
    via.run(model, kept)
    try #require(model.selection == nil)
    try #require(model.shownView == kept.list.view)
    model.open(.board)

    model.open(kept.list.view)

    #expect(model.selection == nil)
    #expect(model.multiSelection.isEmpty)
    #expect(model.shownView == kept.list.view)
  }

  @Test(arguments: KeptList.all, EmptyVia.all)
  func aListLeftWithNothingSelectedForgetsItsMultiSelection(_ kept: KeptList, _ via: EmptyVia) throws {
    let model = kept.model(selecting: [kept.id, kept.stays])
    via.run(model, kept)
    try #require(model.selection == nil)
    model.open(.board)

    model.open(kept.list.view)

    #expect(model.selection == nil)
    #expect(model.multiSelection.isEmpty)
    #expect(model.selection(in: kept.list).wrappedValue.isEmpty)
  }

  /// Forward returns to the session, so the list has a selection again when the window leaves it.
  @Test(arguments: KeptList.all)
  func aSessionThatHistoryReturnsToComesBack(_ kept: KeptList) {
    let model = kept.model(selecting: [kept.id])
    model.goBack()
    model.goForward()
    model.open(.board)

    model.open(kept.list.view)

    #expect(model.selection == kept.id)
  }
}

@MainActor
@Suite struct ListComesBackWithItsMultiSelection {
  @Test(arguments: KeptList.all, viewsWithoutLists)
  func aRailVisitShowsTheMultiSelectionAgain(_ kept: KeptList, _ other: MainView) {
    let model = kept.model(selecting: [kept.id, kept.stays])
    model.open(other)
    #expect(model.multiSelection.isEmpty)

    model.open(kept.list.view)

    #expect(model.multiSelection == [kept.id, kept.stays])
    #expect(model.selection == kept.id)
    #expect(model.shownView == kept.list.view)
    #expect(model.showsMultiSelectionPane)
  }

  @Test(arguments: KeptList.all)
  func theOtherListAndASessionOfItKeepTheMultiSelection(_ kept: KeptList) {
    let model = kept.model(selecting: [kept.id, kept.stays])
    model.selection = kept.away
    #expect(model.multiSelection.isEmpty)

    model.open(kept.list.view)

    #expect(model.multiSelection == [kept.id, kept.stays])
    #expect(model.selection == kept.id)
  }

  @Test(arguments: KeptList.all)
  func itComesBackOnEveryVisit(_ kept: KeptList) {
    let model = kept.model(selecting: [kept.id, kept.stays])

    for _ in 0..<2 {
      model.open(.board)
      model.open(kept.list.view)
      #expect(model.multiSelection == [kept.id, kept.stays])
    }
  }

  /// A list whose selection changes scrolls to it, so a list that comes back must not see a change.
  @Test(arguments: KeptList.all)
  func theHiddenListKeepsShowingIt(_ kept: KeptList) {
    let model = kept.model(selecting: [kept.id, kept.stays])

    model.open(.board)

    #expect(model.selection(in: kept.list).wrappedValue == [kept.id, kept.stays])
  }

  @Test(arguments: KeptList.all)
  func aBoardSelectionMadeMeanwhileDoesNotReplaceIt(_ kept: KeptList) {
    let model = kept.model(selecting: [kept.id, kept.stays])
    model.open(.board)
    model.setMultiSelection(["w"])

    model.open(kept.list.view)

    #expect(model.multiSelection == [kept.id, kept.stays])
  }

  @Test(arguments: SessionList.allCases)
  func aBoardSelectionDoesNotFollowIntoAList(_ list: SessionList) {
    let model = KeptList.all[0].model()
    model.open(.board)
    model.setMultiSelection(["a", "b"])

    model.open(list.view)

    #expect(model.multiSelection.isEmpty)
    #expect(model.selection == nil)
  }

  /// A click on one row ends the multi-selection. The click on the row that is `selection` changes no selection.
  @Test(arguments: KeptList.all, [\KeptList.id, \.stays, \.hides])
  func oneRowClickedAfterItComesBackAlone(_ kept: KeptList, _ row: KeyPath<KeptList, String> & Sendable) {
    let model = kept.model(selecting: [kept.id, kept.stays])
    model.selection(in: kept.list).wrappedValue = [kept[keyPath: row]]
    model.open(.board)

    model.open(kept.list.view)

    #expect(model.selection == kept[keyPath: row])
    #expect(model.multiSelection.isEmpty)
  }

  @Test(arguments: KeptList.all, [1, -1])
  func aStepToAnotherRowComesBackAlone(_ kept: KeptList, _ step: Int) throws {
    let model = kept.model(selecting: [kept.id, kept.stays])
    model.selectAdjacentSession(by: step)
    let stepped = try #require(model.selection)
    model.open(.board)

    model.open(kept.list.view)

    #expect(model.selection == stepped)
    #expect(model.multiSelection.isEmpty)
  }

  /// Back returns to the one session that history holds.
  @Test(arguments: KeptList.all)
  func aSessionOfTheListSelectedThroughHistoryComesBackAlone(_ kept: KeptList) {
    let model = kept.model(selecting: [kept.id, kept.stays])
    model.open(.board)
    model.goBack()
    #expect(model.selection == kept.id)
    model.open(.board)

    model.open(kept.list.view)

    #expect(model.selection == kept.id)
    #expect(model.multiSelection.isEmpty)
  }

  @Test(arguments: KeptList.all)
  func onlyTheRowsThatTheListStillDrawsComeBack(_ kept: KeptList) {
    let model = kept.model(selecting: [kept.id, kept.stays, kept.hides])
    model.open(.board)
    kept.hide(model)

    model.open(kept.list.view)

    #expect(model.multiSelection == [kept.id, kept.stays])
    #expect(model.selection == kept.id)
  }

  @Test(arguments: KeptList.all)
  func oneRowLeftComesBackAsTheSelection(_ kept: KeptList) {
    let model = kept.model(selecting: [kept.hides, kept.stays])
    model.open(.board)
    kept.hide(model)

    model.open(kept.list.view)

    #expect(model.selection == kept.stays)
    #expect(model.multiSelection.isEmpty)
  }

  /// The session that was `selection` has no row, so the first of the other rows takes its place.
  @Test(arguments: KeptList.all)
  func withoutTheSelectedSessionTheOtherRowsComeBack(_ kept: KeptList) throws {
    let model = kept.model(selecting: [kept.hides, kept.id, kept.stays])
    model.open(.board)
    kept.hide(model)

    model.open(kept.list.view)

    #expect(model.multiSelection == [kept.id, kept.stays])
    #expect([kept.id, kept.stays].contains(try #require(model.selection)))
  }

  @Test(arguments: KeptList.all)
  func theOneRowLeftOfARemovedSelectionComesBack(_ kept: KeptList) {
    let model = kept.model(selecting: [kept.id, kept.stays])
    model.open(.board)
    kept.remove([kept.id], from: model)

    model.open(kept.list.view)

    #expect(model.selection == kept.stays)
    #expect(model.multiSelection.isEmpty)
  }

  @Test(arguments: KeptList.all)
  func aMultiSelectionWhoseRowsAllLeftComesBackEmpty(_ kept: KeptList) {
    let model = kept.model(selecting: [kept.id, kept.stays])
    model.open(.board)
    kept.remove([kept.id, kept.stays], from: model)

    model.open(kept.list.view)

    #expect(model.selection == nil)
    #expect(model.multiSelection.isEmpty)
    #expect(model.shownView == kept.list.view)
  }

  /// sbd lists a session that the user creates only after the app selects it.
  @Test(arguments: KeptList.all)
  func aNewSessionThatSbdHasNotListedEndsIt(_ kept: KeptList) {
    let model = kept.model(selecting: [kept.id, kept.stays])
    model.selectUnlisted("new")
    var new = needsItem("new", manager: kept.list == .chats)
    new.triage = nil
    model.apply(.success(model.allSessions + [new]), followups: nil)
    model.open(.board)

    model.open(kept.list.view)

    #expect(model.selection == "new")
    #expect(model.multiSelection.isEmpty)
  }

  /// A removal clears the selection before a refresh drops the session.
  @Test(arguments: KeptList.all)
  func aSelectionClearedForARemovedSessionEndsIt(_ kept: KeptList) {
    let model = kept.model(selecting: [kept.id, kept.stays, kept.hides])
    model.deselect([kept.id])
    kept.remove([kept.id], from: model)
    #expect(model.multiSelection.isEmpty)
    model.open(.board)
    #expect(model.selection(in: kept.list).wrappedValue.count <= 1)

    model.open(kept.list.view)

    #expect(model.selection == nil)
    #expect(model.multiSelection.isEmpty)
  }

  /// The list's last session still comes back, as it does without a multi-selection.
  @Test(arguments: KeptList.all)
  func aFilterThatHidEveryRowEndsIt(_ kept: KeptList) {
    let model = kept.model(selecting: [kept.id, kept.stays])
    let sessions = model.allSessions
    kept.remove(kept.rows, from: model)
    model.apply(.success(sessions), followups: nil)
    #expect(model.multiSelection.isEmpty)
    model.open(.board)

    model.open(kept.list.view)

    #expect(model.selection == kept.id)
    #expect(model.multiSelection.isEmpty)
  }

  /// A list can hold a multi-selection with no selected session, as Select All makes it.
  @Test(arguments: KeptList.all, [MainView.board, .inbox])
  func aMultiSelectionWithoutASelectedSessionComesBack(_ kept: KeptList, _ other: MainView) {
    let model = kept.model()
    model.open(kept.list.view)
    model.selection(in: kept.list).wrappedValue = [kept.id, kept.stays]
    #expect(model.selection == nil)
    model.open(other)

    model.open(kept.list.view)

    #expect(model.multiSelection == [kept.id, kept.stays])
  }

  @Test(arguments: KeptList.all)
  func aMultiSelectionWithoutASelectedSessionOutlastsASessionOfTheOtherList(_ kept: KeptList) {
    let model = kept.model()
    model.open(kept.list.view)
    model.selection(in: kept.list).wrappedValue = [kept.id, kept.stays]
    model.selection = kept.away

    model.open(kept.list.view)

    #expect(model.multiSelection == [kept.id, kept.stays])
  }

  /// The other list comes back with a session, which ends the multi-selection on screen.
  @Test(arguments: KeptList.all)
  func aMultiSelectionWithoutASelectedSessionOutlastsTheOtherListsSession(_ kept: KeptList) throws {
    let model = kept.model()
    let other = try #require(SessionList.allCases.first { $0 != kept.list })
    model.selection = kept.away
    model.open(kept.list.view)
    model.selection(in: kept.list).wrappedValue = [kept.id, kept.stays]
    model.open(other.view)
    try #require(model.selection == kept.away)

    model.open(kept.list.view)

    #expect(model.multiSelection == [kept.id, kept.stays])
  }

  /// The refresh selects another row of the multi-selection, which stays up.
  @Test(arguments: KeptList.all)
  func aRefreshThatRemovesTheSelectedSessionKeepsTheRest(_ kept: KeptList) throws {
    let model = kept.model(selecting: [kept.id, kept.stays, kept.hides])
    kept.remove([kept.id], from: model)
    try #require(model.multiSelection == [kept.stays, kept.hides])
    model.open(.board)

    model.open(kept.list.view)

    #expect(model.multiSelection == [kept.stays, kept.hides])
  }
}
