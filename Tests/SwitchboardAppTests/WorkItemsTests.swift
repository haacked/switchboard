import Foundation
import SwiftUI
import SwitchboardCore
import Testing
import os

@testable import SwitchboardApp

private func item(_ id: String, _ title: String = "", section: String? = nil) -> WorkItem {
  WorkItem(
    source: "fixture", id: id, title: title.isEmpty ? "Item \(id)" : title, section: section, repo: "acme/ledger")
}

private func list(_ items: [WorkItem], error: String? = nil, polledAt: Int64? = 1) -> WorkItemList {
  WorkItemList(source: "fixture", view: "open", items: items, polledAt: polledAt, error: error)
}

private func source(
  _ id: String = "fixture", title: String = "Fixture", symbol: String = "shippingbox",
  views: [String] = ["open", "mine"],
  state: SourceDescriptor.State = .ready
) -> SourceDescriptor {
  SourceDescriptor(
    id: id, title: title, symbol: symbol, kind: .extension, views: views.map { .init(id: $0, title: $0.capitalized) },
    state: state)
}

private let openPage = WorkItemsState.Page(source: "fixture", view: "open")

/// A model on the fixture's tab, whose list has `items`.
@MainActor private func itemsModel(_ items: [WorkItem], on model: BoardModel? = nil) -> BoardModel {
  let model = model ?? offlineModel()
  model.issueList = IssueList(
    viewer: nil, issues: [], sources: [], team: IssueTeam(), presets: [IssuePreset(name: "plain", prompt: "{url}")],
    defaultPreset: "plain")
  model.apply(itemSources: [source()])
  model.show(.source("fixture"))
  model.apply(itemList: list(items), for: openPage)
  return model
}

@Suite struct WorkItemsContentTests {
  @Test(
    arguments: [
      (.needsSignIn, .needsSignIn), (.needsSettings, .needsSettings), (.needsApproval, .needsApproval),
      (.failed("broken"), .failed("broken")), (.ready, .loading),
    ] as [(SourceDescriptor.State, WorkItemsContent)])
  func aSourceWithNoListShowsItsState(_ state: SourceDescriptor.State, _ content: WorkItemsContent) {
    #expect(WorkItemsContent.of(state, list: nil, refusal: nil, query: "") == content)
  }

  @Test func aFailedFirstReadIsAFailureAndNotAnEndlessSkeleton() throws {
    #expect(WorkItemsContent.of(.ready, list: nil, refusal: "no sbd", query: "") == .failed("no sbd"))
    let unread = list([], error: "bad file", polledAt: nil)
    #expect(WorkItemsContent.of(.ready, list: unread, refusal: nil, query: "") == .failed("bad file"))
  }

  @Test func aFailureAfterAReadKeepsTheItems() throws {
    let read = list([item("A")], error: "bad file")
    let sections = [WorkItemSection(title: nil, items: [item("A")])]

    #expect(WorkItemsContent.of(.failed("bad file"), list: read, refusal: nil, query: "") == .sections(sections))
  }

  @Test func anEmptyViewAndASearchWithNoMatchDiffer() throws {
    #expect(WorkItemsContent.of(.ready, list: list([]), refusal: nil, query: "x") == .empty)
    #expect(WorkItemsContent.of(.ready, list: list([item("A")]), refusal: nil, query: "x") == .noMatch)
  }

  @Test func theSearchMatchesEachWordInAnyFieldCaseAndAccent() {
    let found = item("SEC-12", "Rotate the clé")

    #expect(found.matches("sec CLE"))
    #expect(found.matches("ledger"))
    #expect(!found.matches("sec missing"))
  }

  @Test func eachStateThatHidesTheListHasANotice() throws {
    for content in [.needsSignIn, .needsSettings, .needsApproval, .failed("why")] as [WorkItemsContent] {
      #expect(try #require(WorkItemsNotice(content, source: "Fixture")).title.contains("Fixture"))
    }
    #expect(WorkItemsNotice(.empty, source: "Fixture") == nil)
  }
}

@Suite struct WorkItemSectionTests {
  private func layout(_ items: [WorkItem]) -> [String] {
    WorkItemSection.sections(items).map { "\($0.title ?? "-"): \($0.items.map(\.id).joined(separator: ","))" }
  }

  @Test func sectionsGoByTheirFirstItemAndTheRestGoLast() {
    let items = [
      item("A"), item("B", section: "Low"), item("C", section: "High"), item("D", section: "Low"),
      item("E", section: ""),
    ]

    #expect(layout(items) == ["Low: B,D", "High: C", "Other: A,E"])
  }

  @Test func itemsWithNoSectionsHaveNoHeading() {
    #expect(layout([item("A"), item("B")]) == ["-: A,B"])
  }

  /// Two headings with one title would give two sections one id.
  @Test func aSourcesOwnOtherSectionTakesTheRest() {
    #expect(layout([item("A", section: "Other"), item("B"), item("C", section: "Low")]) == ["Low: C", "Other: A,B"])
  }

  @Test func aRepeatedIdHasOneRow() {
    #expect(layout([item("A"), item("A", section: "Low")]) == ["-: A"])
  }
}

@MainActor
@Suite struct BoardModelItemsTests {
  /// The arguments of the `items-start` that `action` sends.
  private func startArgs(of model: BoardModel, _ action: (BoardModel) -> Void) async -> [String: JSON]? {
    let sent = SentRequests()
    model.send = { op, args in
      sent.append(op, args)
      return .null
    }
    action(model)
    await sent.wait(for: "items-start")
    return sent.value.first { $0.op == "items-start" }?.args
  }

  @Test func aSourceGetsATabAfterTheBuiltInOnes() {
    let model = offlineModel()
    let builtIn = model.tabs.count
    model.apply(itemSources: [source()])

    #expect(model.tabs.count == builtIn + 1)
    #expect(model.tabs.last?.title == "Fixture")
    #expect(model.tabs.last?.symbol == "shippingbox")
    #expect(model.tabs.last?.shortcut == .showView(builtIn + 1))
  }

  @Test func aSourceWithNoTitleOrAnUnknownSymbolStillGetsADrawableTab() {
    let model = offlineModel()
    model.apply(itemSources: [source(title: "", symbol: "no.such.symbol")])

    #expect(model.tabs.last?.title == "fixture")
    #expect(model.tabs.last?.symbol == MainView.source("fixture").symbol)
  }

  @Test func aSourceThatGoesAwayLeavesItsTabForTheInbox() throws {
    let model = itemsModel([item("A")])
    #expect(model.mainView == .source("fixture"))

    model.apply(itemSources: [])

    #expect(model.mainView == .inbox)
  }

  @Test func theTabsCountIsTheSources() {
    let model = offlineModel()
    var counted = source()
    counted.count = 7
    model.apply(itemSources: [counted])

    #expect(model.viewCount(.source("fixture"), now: 0) == 7)
  }

  @Test func movesFollowTheDrawnOrderAcrossSections() throws {
    let model = itemsModel([item("A", section: "One"), item("B", section: "Two"), item("C", section: "One")])
    var seen = [model.currentItem(of: "fixture")?.id]
    for _ in 0..<3 {
      model.moveItem(of: "fixture", by: 1)
      seen.append(model.currentItem(of: "fixture")?.id)
    }

    #expect(seen == ["A", "C", "B", "A"])
  }

  @Test func aFocusedItemThatTheSearchHidesGivesWayToTheFirstRow() throws {
    let model = itemsModel([item("A", "Item-A"), item("B")])
    model.work.focus["fixture"] = "B"
    model.work.queries["fixture"] = "Item-A"

    #expect(model.currentItem(of: "fixture")?.id == "A")
  }

  @Test func aPickedViewThatTheSourceDropsGivesWayToTheFirst() {
    let model = offlineModel()
    model.apply(itemSources: [source()])
    model.showItems("mine", of: "fixture")
    #expect(model.itemView(of: "fixture") == "mine")

    model.apply(itemSources: [source(views: ["all"])])

    #expect(model.itemView(of: "fixture") == "all")
  }

  @Test func startSendsTheItemThePresetAndNoFolder() async {
    let args = await startArgs(of: itemsModel([item("A")])) { model in
      model.startItem(item("A")) {
        Issue.record("an item with a repository asked for a folder")
        return nil
      }
    }

    #expect(args == ["source": "fixture", "id": "A", "preset": "plain"])
  }

  /// sbd has its own default preset, so a failed read of the presets doesn't block a start.
  @Test func startWithoutPresetsLeavesTheChoiceToSbd() async {
    let model = itemsModel([item("A")])
    model.issueList = nil

    #expect(await startArgs(of: model) { $0.startItem(item("A")) } == ["source": "fixture", "id": "A"])
  }

  @Test func oneRowIsReadOnceWhileItsReadIsOnTheWay() {
    let (model, _) = recordingModel()
    model.loadItem(item("A"))
    model.loadItem(item("A"))

    #expect(model.itemState(item("A")).reads == 1)
  }

  @Test func anItemWithNoRepositoryStartsInTheChosenFolderOrNotAtAll() async {
    var bare = item("A")
    bare.repo = nil
    let model = itemsModel([bare])

    model.startItem(bare) { nil }
    #expect(!model.itemState(bare).starting)

    #expect(await startArgs(of: model) { $0.startItem(bare) { "/work" } }?["path"] == "/work")
  }

  @Test func aStartedItemOffersItsSessionAndNoSecondStart() async throws {
    let model = itemsModel([item("A")])
    let answer = try JSON(encoding: ItemStart(started: needsItem("s1")))
    model.send = { op, _ in op == "items-start" ? answer : .null }

    model.startItem(item("A")) { nil }
    #expect(model.itemState(item("A")).starting)
    await settle { !model.itemState(item("A")).starting }

    let row = try #require(model.currentItem(of: "fixture"))
    #expect(model.itemSession(row) == "s1")
    #expect(!model.showsItemStart(row))
  }

  @Test func aHeldItemNamesItsHolderAndOffersNoStart() async throws {
    let model = itemsModel([item("A")])
    let answer = try JSON(encoding: ItemStart(heldBy: WorkItemHolder(name: "Ana")))
    model.send = { op, _ in op == "items-start" ? answer : .null }

    model.startItem(item("A")) { nil }
    await settle { model.itemHolder(item("A")) != nil }

    #expect(model.itemHolder(item("A"))?.name == "Ana")
    #expect(!model.showsItemStart(item("A")))
    #expect(!model.itemState(item("A")).starting)
  }

  @Test func aRefusedStartShowsWhyAndOffersStartAgain() async throws {
    let (recording, _) = recordingModel(refuse: { op, _ in op == "items-start" ? "no checkout" : nil })
    let model = itemsModel([item("A")], on: recording)

    model.startItem(item("A")) { nil }
    await settle { model.itemState(item("A")).startError != nil }

    #expect(model.itemState(item("A")).startError == "no checkout")
    #expect(model.showsItemStart(item("A")))
    #expect(!model.itemState(item("A")).starting)
    #expect(model.actionError == nil)
  }

  @Test func aSessionInTheListCountsBeforeTheRowNamesIt() throws {
    var worker = needsItem("s1")
    worker.item = Box(WorkItemRef(source: "fixture", id: "A"))
    let model = appliedModel([worker])

    #expect(model.itemSession(item("A")) == "s1")
    #expect(model.itemSession(item("B")) == nil)
  }

  /// The first read answers after the second one.
  @Test func anOlderAnswerDoesNotReplaceANewerDetail() async throws {
    let model = itemsModel([item("A")])
    let reads = Counter()
    let release = DispatchSemaphore(value: 0)
    let answered = Counter()
    let old = try JSON(encoding: WorkItemDetail(item: item("A"), body: "old"))
    let new = try JSON(encoding: WorkItemDetail(item: item("A"), body: "new"))
    model.send = { op, _ in
      guard op == "item" else { return .null }
      guard reads.increment() == 1 else { return new }
      release.wait()
      answered.increment()
      return old
    }

    model.loadItem(item("A"))
    await settle { reads.value == 1 }
    model.loadItem(item("A", "Renamed"))
    await settle { model.itemState(item("A")).detail?.body == "new" }
    release.signal()
    await settle { answered.value == 1 }
    try await Task.sleep(for: .milliseconds(100))

    #expect(model.itemState(item("A")).detail?.body == "new")
  }

  /// Only the session differs, which sbd sets and the detail pane doesn't draw.
  @Test func aRowThatOnlyGainsASessionDoesNotReadTheDetailAgain() {
    let (model, _) = recordingModel()
    model.work.items[item("A").key] = WorkItemState(detail: WorkItemDetail(item: item("A")))
    var worked = item("A")
    worked.session = "s1"

    model.loadItem(worked)
    #expect(model.itemState(worked).reads == 0)
    model.loadItem(item("A", "Renamed"))
    #expect(model.itemState(worked).reads == 1)
  }

  @Test func aFailedRefreshIsShownInTheTabAndClearedByTheNextOne() async throws {
    let model = offlineModel()
    model.apply(itemSources: [source()])
    let descriptor = try #require(model.itemSource("fixture"))
    model.send = { _, _ in throw Refusal(description: "offline") }

    model.refreshItems("fixture", olderThan: 0)
    #expect(model.isRefreshingItems("fixture"))
    await settle { !model.isRefreshingItems("fixture") }
    #expect(model.itemsContent(of: descriptor) == .failed("offline"))
    #expect(model.actionError == nil)

    model.send = { _, _ in .null }
    model.refreshItems("fixture", olderThan: 0)
    await settle { !model.isRefreshingItems("fixture") }

    #expect(model.itemsContent(of: descriptor) == .loading)
    #expect(model.itemsWarning(of: descriptor) == nil)
  }

  @Test func anActionSendsItsIdAndShowsItsRefusal() async throws {
    let (recording, sent) = recordingModel(refuse: { op, _ in op == "items-do" ? "not allowed" : nil })
    let model = itemsModel([item("A")], on: recording)

    model.runItemAction(.init(id: "snooze", title: "Snooze"), on: item("A"))
    await settle { model.itemState(item("A")).actionError != nil }

    #expect(sent.value.first { $0.op == "items-do" }?.args == ["source": "fixture", "id": "A", "action": "snooze"])
    #expect(model.itemState(item("A")).actionError == "not allowed")
    #expect(model.itemState(item("A")).runningAction == nil)
  }
}

/// A source picks its tab's title, so it can repeat another menu command's title.
@Suite struct SourceTitleMenuTests {
  private func tabs(_ title: String) -> [TabDescriptor] {
    TabDescriptor.withShortcuts(
      MainView.allCases.map { TabDescriptor($0) } + [TabDescriptor(.source("x"), title: title, symbol: "bolt")])
  }

  /// The menu item of each shortcut that the app offers for `tabs`.
  @MainActor private func items(_ tabs: [TabDescriptor]) -> [ShellSelfTest.MenuKey] {
    AppShortcut.available(in: tabs).filter { $0.kind == .menu || $0.kind == .menuAlternate }.compactMap { entry in
      entry.menuTitles(in: tabs).first.map { .init(title: $0, press: .init(entry.keys[0])) }
    }
  }

  @MainActor @Test(arguments: ["Recent Places", "Inbox", "Linear"])
  func aRepeatedTitleIsNoMismatch(_ title: String) {
    let tabs = tabs(title)
    let items = items(tabs)

    #expect(ShellSelfTest.menuShortcutMismatches(items, in: tabs) == [])
    #expect(ShellSelfTest.menuShortcutMismatches(items.reversed(), in: tabs) == [])
  }

  @MainActor @Test func aCommandThatIsMissingBesideATabOfItsTitleIsStillReported() {
    let tabs = tabs("Recent Places")
    let press = AppShortcut.Press(AppShortcut.showRecentPlaces.keys[0])
    let items = items(tabs).filter { $0.press != press }

    #expect(ShellSelfTest.menuShortcutMismatches(items, in: tabs) == ["missing showRecentPlaces"])
  }

  /// macOS adds the item, so its key is right even though a tab has its title.
  @MainActor @Test func aSystemItemWithATabsTitleIsNoMismatch() throws {
    let press = try #require(AppShortcut.systemPresses.first)
    let tabs = tabs("Tab Bar")
    let system = ShellSelfTest.MenuKey(title: "Show Tab Bar", press: press)

    #expect(ShellSelfTest.menuShortcutMismatches([system] + items(tabs), in: tabs) == [])
    let missing = ShellSelfTest.menuShortcutMismatches(
      [system] + items(tabs).filter { $0.title != "Show Tab Bar" }, in: tabs)
    #expect(missing == ["missing showView(6)"])
  }
}

@Suite struct SessionHeaderItemTests {
  private func link(_ url: String?) -> SessionHeaderLine.Item? {
    var s = needsItem("s1")
    s.item = Box(WorkItemRef(source: "fixture", id: "SEC-12", title: "Rotate the key", url: url))
    return SessionHeaderLine.links(for: s).first { $0.kind == .item }
  }

  @Test func theHeaderNamesTheItemAndLinksItsHttpsUrl() {
    let badge = link("https://example.com/SEC-12")

    #expect(badge?.text == "SEC-12")
    #expect(badge?.help == "Work item SEC-12: Rotate the key")
    #expect(badge?.url?.absoluteString == "https://example.com/SEC-12")
  }

  @Test(arguments: [nil, "javascript:alert(1)", "file:///etc/passwd", "http://example.com"])
  func anItemWithoutAnHttpsUrlHasNoLink(_ url: String?) {
    #expect(link(url)?.text == "SEC-12")
    #expect(link(url)?.url == nil)
  }

  @Test func aSessionWithNoItemHasNoBadge() {
    #expect(!SessionHeaderLine.links(for: needsItem("s1")).contains { $0.kind == .item })
  }
}
