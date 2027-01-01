import SwitchboardCore
import Testing

@testable import SwitchboardApp

private func at(_ place: NavLocation.Place) -> NavLocation { NavLocation(place: place, terminal: false) }

/// The Operator chat, as sbd lists it while it needs nothing.
private func operatorChat(_ id: String = "oc") -> SessionSummary {
  var s = needsItem(id, manager: true, state: .waiting)
  s.kind = .operatorChat
  s.triage = nil
  return s
}

private let workIDs: Set<String> = ["a", "b", "w"]
private let chatIDs: Set<String> = ["m", "c", "oc"]

/// Three work sessions, a Manager conversation, a project chat, and the Operator chat.
private func bothLists() -> [SessionSummary] {
  [
    needsItem("a"), needsItem("b"), needsItem("w", state: .working), needsItem("m", manager: true),
    chatItem("c", group: "g1"), operatorChat(),
  ]
}

@MainActor private func bothListsModel() -> BoardModel { appliedModel(bothLists()) }

/// A model whose rail offers every kind of view: Self-driving and the source `fixture` too.
@MainActor private func everyViewModel() -> BoardModel {
  let model = selfDrivingModel(sessions: bothLists())
  model.apply(itemSources: [fixtureSource])
  return model
}

private let fixtureSource = SourceDescriptor(
  id: "fixture", title: "Fixture", symbol: "shippingbox", kind: .extension, views: [.init(id: "open", title: "Open")],
  state: .ready)

private let viewsWithoutSessions: [MainView] = [.inbox, .board, .issues, .loops, .selfDriving, .source("fixture")]

/// A list, a session in it, another session in it, and the same for the other list.
struct ListPair: Sendable, CustomTestStringConvertible {
  let list: SessionList
  let id: String
  let otherID: String
  let hidden: SessionList
  let hiddenIDs: [String]

  var testDescription: String { "\(list)" }

  static let all = [
    ListPair(list: .sessions, id: "a", otherID: "b", hidden: .chats, hiddenIDs: ["m", "c"]),
    ListPair(list: .chats, id: "m", otherID: "c", hidden: .sessions, hiddenIDs: ["a", "b"]),
  ]
}

@MainActor
@Suite struct ShownDestination {
  @Test(
    arguments: [
      ("a", .sessions), ("w", .sessions), ("m", .chats), ("c", .chats), ("oc", .chats),
    ] as [(String, MainView)], [MainView.inbox, .board, .sessions, .chats])
  func aSelectedSessionShowsItsList(_ session: (String, MainView), _ mainView: MainView) {
    let model = bothListsModel()
    model.show(mainView)

    model.selection = session.0

    #expect(model.shownView == session.1)
  }

  @Test(arguments: MainView.allCases + [.source("fixture")])
  func withNothingSelectedTheMainViewShows(_ view: MainView) {
    let model = everyViewModel()

    model.show(view)

    #expect(model.selection == nil)
    #expect(model.shownView == view)
  }
}

@MainActor
@Suite struct OpeningADestination {
  @Test(arguments: [MainView.sessions, .chats])
  func aListOpenedForTheFirstTimeSelectsNothing(_ view: MainView) {
    let model = bothListsModel()

    model.open(view)

    #expect(model.shownView == view)
    #expect(model.selection == nil)
  }

  @Test(arguments: ListPair.all, viewsWithoutSessions)
  func aListSelectsItsLastSessionAgain(_ pair: ListPair, _ other: MainView) {
    let model = everyViewModel()
    model.open(pair.list.view)
    model.selection = pair.otherID
    model.selection = pair.id
    model.open(other)

    model.open(pair.list.view)

    #expect(model.selection == pair.id)
    #expect(model.shownView == pair.list.view)
  }

  @Test func eachListRemembersItsOwnSession() {
    let model = bothListsModel()
    model.open(.sessions)
    model.selection = "b"
    model.open(.chats)
    #expect(model.selection == nil)
    model.selection = "c"

    model.open(.sessions)
    #expect(model.selection == "b")

    model.open(.chats)
    #expect(model.selection == "c")
  }

  @Test(arguments: ListPair.all)
  func openingTheShownListKeepsItsSelection(_ pair: ListPair) {
    let model = bothListsModel()
    model.selection = pair.id

    model.open(pair.list.view)

    #expect(model.selection == pair.id)
    #expect(model.shownView == pair.list.view)
  }

  @Test(arguments: ListPair.all)
  func openingTheShownListKeepsAMultiSelection(_ pair: ListPair) {
    let model = bothListsModel()
    model.open(pair.list.view)
    model.selection(in: pair.list).wrappedValue = [pair.id, pair.otherID]

    model.open(pair.list.view)

    #expect(model.multiSelection == [pair.id, pair.otherID])
    #expect(model.shownView == pair.list.view)
  }

  /// The operator's transcript opens from Loops and the menu bar, and Chats has no row for it.
  @Test func chatsDoesNotComeBackWithTheOperatorsTranscript() {
    let model = appliedModel(bothLists() + [operatorItem()])
    model.selection = "m"
    model.selection = "op"
    model.open(.inbox)

    model.open(.chats)

    #expect(model.selection == "m")
  }

  /// sbd lists a session that the user creates only after the app selects it.
  @Test func aListSelectsASessionAgainThatSbdListedAfterItsSelection() {
    let model = bothListsModel()
    model.selectUnlisted("new")
    model.apply(.success(bothLists() + [needsItem("new")]), followups: nil)
    model.open(.board)

    model.open(.sessions)

    #expect(model.selection == "new")
  }

  /// Selecting a session that the filter hides would widen the filter.
  @Test func aSessionThatTheFilterHidesIsNotSelectedAgain() {
    let model = twoOrgs()
    model.selection = "hk"
    model.open(.board)
    model.orgFilter = posthogOnly

    model.open(.sessions)

    #expect(model.selection == nil)
    #expect(model.shownView == .sessions)
    #expect(model.orgFilter == posthogOnly)
  }

  @Test(arguments: ListPair.all)
  func aSessionThatLeftWhileAnotherViewShowedIsNotSelected(_ pair: ListPair) {
    let model = bothListsModel()
    model.open(pair.list.view)
    model.selection = pair.id
    model.open(.board)
    model.apply(.success(bothLists().filter { $0.id != pair.id }), followups: nil)

    model.open(pair.list.view)

    #expect(model.selection == nil)
    #expect(model.shownView == pair.list.view)
  }

  /// The session selected before the one that left is not the last one, so it doesn't come back either.
  @Test(arguments: ListPair.all)
  func aSessionThatLeftWhileSelectedBringsBackNoEarlierOne(_ pair: ListPair) {
    let model = bothListsModel()
    model.open(pair.list.view)
    model.selection = pair.otherID
    model.selection = pair.id
    model.apply(.success(bothLists().filter { $0.id != pair.id }), followups: nil)
    model.open(.board)

    model.open(pair.list.view)

    #expect(model.selection == nil)
    #expect(model.shownView == pair.list.view)
  }

  @Test(arguments: viewsWithoutSessions, ["a", "m"])
  func anotherViewClearsTheSelection(_ view: MainView, _ selected: String) {
    let model = everyViewModel()
    model.selection = selected

    model.open(view)

    #expect(model.selection == nil)
    #expect(model.mainView == view)
    #expect(model.shownView == view)
  }

  @Test(arguments: MainView.allCases + [.source("fixture")])
  func theOpenedListTakesKeyboardFocus(_ view: MainView) {
    let model = everyViewModel()
    let requests = model.listFocusRequests

    model.open(view)

    #expect(model.listFocusRequests > requests)
    #expect(model.shownView == view)
  }

  @Test(arguments: ListPair.all)
  func aListThatSelectsItsSessionAgainTakesKeyboardFocus(_ pair: ListPair) throws {
    let model = bothListsModel()
    model.selection = pair.id
    model.open(.board)
    let requests = model.listFocusRequests

    model.open(pair.list.view)

    try #require(model.selection == pair.id)
    #expect(model.listFocusRequests > requests)
    #expect(model.shownView == pair.list.view)
  }
}

@MainActor
@Suite struct ListSelectionBindings {
  @Test(arguments: ListPair.all)
  func onlyTheShownListReadsTheSelection(_ pair: ListPair) {
    let model = bothListsModel()
    model.selection = pair.id

    #expect(model.selection(in: pair.list).wrappedValue == [pair.id])
    #expect(model.selection(in: pair.hidden).wrappedValue.isEmpty)
  }

  @Test(arguments: ListPair.all)
  func onlyTheShownListReadsAMultiSelection(_ pair: ListPair) {
    let model = bothListsModel()
    model.open(pair.list.view)

    model.selection(in: pair.list).wrappedValue = [pair.id, pair.otherID]

    #expect(model.selection(in: pair.list).wrappedValue == [pair.id, pair.otherID])
    #expect(model.selection(in: pair.hidden).wrappedValue.isEmpty)
  }

  @Test(arguments: ListPair.all)
  func aRowOfTheShownListSetsTheSelection(_ pair: ListPair) {
    let model = bothListsModel()
    model.open(pair.list.view)

    model.selection(in: pair.list).wrappedValue = [pair.id]

    #expect(model.selection == pair.id)
    #expect(model.shownView == pair.list.view)
  }

  /// A list whose selection changes scrolls to it, so a list that comes back must not see a change.
  @Test(arguments: ListPair.all, [MainView.board, .inbox])
  func aHiddenListKeepsItsSelection(_ pair: ListPair, _ view: MainView) {
    let model = bothListsModel()
    model.open(pair.list.view)
    model.selection(in: pair.list).wrappedValue = [pair.id]

    for shown in [view, pair.hidden.view] {
      model.open(shown)
      #expect(model.selection(in: pair.list).wrappedValue == [pair.id])
    }

    model.open(pair.list.view)
    #expect(model.selection(in: pair.list).wrappedValue == [pair.id])
  }

  /// A hidden `List` writes an empty set, one row, or several rows.
  @Test(arguments: ListPair.all, 0...2)
  func aWriteFromTheHiddenListChangesNothing(_ pair: ListPair, _ rows: Int) {
    let model = bothListsModel()
    model.open(pair.list.view)
    model.selection = pair.id
    let history = model.history

    model.selection(in: pair.hidden).wrappedValue = Set(pair.hiddenIDs.prefix(rows))

    #expect(model.selection == pair.id)
    #expect(model.multiSelection.isEmpty)
    #expect(model.shownView == pair.list.view)
    #expect(model.history == history)
  }

  @Test(arguments: ListPair.all, 0...2)
  func aWriteFromTheHiddenListKeepsAMultiSelection(_ pair: ListPair, _ rows: Int) {
    let model = bothListsModel()
    model.open(pair.list.view)
    model.selection(in: pair.list).wrappedValue = [pair.id, pair.otherID]

    model.selection(in: pair.hidden).wrappedValue = Set(pair.hiddenIDs.prefix(rows))

    #expect(model.multiSelection == [pair.id, pair.otherID])
  }

  @Test(arguments: SessionList.allCases, 0...2)
  func whileAnotherViewShowsNeitherListChangesTheSelection(_ list: SessionList, _ rows: Int) {
    let model = bothListsModel()
    model.open(.board)
    let ids = list == .sessions ? ["a", "b"] : ["m", "c"]

    model.selection(in: list).wrappedValue = Set(ids.prefix(rows))

    #expect(model.selection == nil)
    #expect(model.multiSelection.isEmpty)
    #expect(model.shownView == .board)
  }

  /// The session can be selected from any view, so the view under it differs from its list.
  @Test(arguments: ListPair.all, [MainView.inbox, .board, .sessions, .chats])
  func clearingTheShownListLeavesItShownWithNothingSelected(_ pair: ListPair, _ from: MainView) {
    let model = bothListsModel()
    model.show(from)
    model.selection = pair.id

    model.selection(in: pair.list).wrappedValue = []

    #expect(model.selection == nil)
    #expect(model.shownView == pair.list.view)
  }

  @Test(arguments: ListPair.all, [nil, .board, .sessions, .chats] as [MainView?])
  func aClearedSelectionStaysClearedWhenItsListOpensAgain(_ pair: ListPair, _ between: MainView?) {
    let model = bothListsModel()
    model.open(pair.list.view)
    model.selection = pair.otherID
    model.selection = pair.id
    model.selection(in: pair.list).wrappedValue = []
    if let between { model.open(between) }

    model.open(pair.list.view)

    #expect(model.selection == nil)
    #expect(model.shownView == pair.list.view)
  }
}

@MainActor
@Suite struct ListPlacesInHistory {
  @Test(arguments: [(.sessions, .sessions), (.chats, .chats)] as [(MainView, NavLocation.Place)])
  func backAndForwardReturnToAListWithNothingSelected(_ view: MainView, _ place: NavLocation.Place) {
    let model = bothListsModel()
    model.open(.board)
    model.open(view)
    #expect(model.history.current == at(place))
    model.open(.loops)

    model.goBack()
    #expect(model.shownView == view)
    #expect(model.selection == nil)

    model.goBack()
    #expect(model.shownView == .board)

    model.goForward()
    #expect(model.shownView == view)
    #expect(model.selection == nil)
  }

  @Test func theTwoEmptyListsAreTwoPlaces() {
    let model = bothListsModel()
    model.open(.sessions)
    let before = model.history.entries.count

    model.open(.chats)

    #expect(model.history.entries.count == before + 1)
    model.goBack()
    #expect(model.shownView == .sessions)
    model.goForward()
    #expect(model.shownView == .chats)
  }

  @Test(arguments: ListPair.all)
  func backFromASessionReturnsToItsEmptyList(_ pair: ListPair) {
    let model = bothListsModel()
    model.open(pair.list.view)
    model.selection = pair.id

    model.goBack()
    #expect(model.selection == nil)
    #expect(model.shownView == pair.list.view)

    model.goForward()
    #expect(model.selection == pair.id)
    #expect(model.shownView == pair.list.view)
  }

  @Test(arguments: ListPair.all)
  func clearingASelectionRecordsTheEmptyList(_ pair: ListPair) {
    let model = bothListsModel()
    model.selection = pair.id
    model.selection(in: pair.list).wrappedValue = []
    #expect(model.history.current == at(pair.list == .sessions ? .sessions : .chats))

    model.goBack()
    #expect(model.selection == pair.id)

    model.goForward()
    #expect(model.selection == nil)
    #expect(model.shownView == pair.list.view)
  }
}

@MainActor
@Suite struct DestinationShortcuts {
  private func shortcuts(_ model: BoardModel) -> [MainView: AppShortcut] {
    Dictionary(uniqueKeysWithValues: model.tabs.compactMap { tab in tab.shortcut.map { (tab.view, $0) } })
  }

  @Test func theBuiltInViewsKeepTheirNumbers() {
    #expect(
      shortcuts(offlineModel()) == [
        .inbox: .showView(1), .board: .showView(2), .issues: .showView(3), .loops: .showView(4),
      ])
  }

  @Test func selfDrivingAndThenTheSourcesTakeTheNextNumbers() {
    #expect(
      shortcuts(everyViewModel()) == [
        .inbox: .showView(1), .board: .showView(2), .issues: .showView(3), .loops: .showView(4),
        .selfDriving: .showView(5), .source("fixture"): .showView(6),
      ])
  }

  @Test func aSourceTakesFiveWithoutSelfDriving() {
    let model = offlineModel()

    model.apply(itemSources: [fixtureSource])

    #expect(model.tab(.source("fixture")).shortcut == .showView(5))
  }

  @Test(arguments: [MainView.sessions, .chats])
  func aSessionListIsOnTheRailWithoutANumber(_ view: MainView) throws {
    let tab = try #require(offlineModel().tabs.first { $0.view == view })

    #expect(tab.shortcut == nil)
  }
}

@MainActor
@Suite struct SteppingWithinAList {
  /// A full turn reaches every row of the list and no row of the other one.
  @Test(arguments: [("a", workIDs), ("m", chatIDs)], [1, -1])
  func aFullTurnStaysInTheList(_ start: (String, Set<String>), _ step: Int) {
    let (id, ids) = start
    let model = bothListsModel()
    model.selection = id
    var visited: [String?] = []

    for _ in ids {
      model.selectAdjacentSession(by: step)
      visited.append(model.selection)
    }

    #expect(Set(visited) == Set(ids.map { Optional($0) }))
    #expect(model.selection == id)
  }

  @Test(arguments: [(.sessions, workIDs), (.chats, chatIDs)] as [(MainView, Set<String>)], [1, -1])
  func withNothingSelectedAStepSelectsARowOfTheShownList(_ shown: (MainView, Set<String>), _ step: Int) throws {
    let (view, ids) = shown
    let model = bothListsModel()
    model.open(view)

    model.selectAdjacentSession(by: step)

    let selected = try #require(model.selection)
    #expect(ids.contains(selected))
    #expect(model.shownView == view)
  }

  @Test(arguments: [1, -1])
  func anEmptyListSelectsNothingFromTheOther(_ step: Int) {
    let model = appliedModel([needsItem("a"), needsItem("b")])
    model.open(.chats)

    model.selectAdjacentSession(by: step)

    #expect(model.selection == nil)
    #expect(model.shownView == .chats)
  }
}
