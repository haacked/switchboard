import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardApp

private func at(_ place: NavLocation.Place) -> NavLocation { NavLocation(place: place, terminal: false) }

private let linear = MainView.source("linear")

private let inboxToLoops = ["Inbox", "Board", "Issues", "Loops"]

/// The shortcuts of the first `count` tabs.
private func numbered(_ count: Int) -> [AppShortcut?] { (0..<count).map { AppShortcut.showView($0 + 1) } }

@Suite struct TabDescriptorTests {
  @Test func aHiddenMiddleTabLeavesNoGapInTheNumbers() {
    let tabs = TabDescriptor.withShortcuts([.inbox, .issues, .loops].map { TabDescriptor($0) })

    #expect(tabs.map(\.view) == [.inbox, .issues, .loops])
    #expect(tabs.map(\.shortcut) == numbered(3))
    #expect(AppShortcut.showView(2).title(in: tabs) == "Show Issues")
  }

  @Test func aTabAfterTheNinthHasNoShortcut() {
    let tabs = TabDescriptor.withShortcuts((1...10).map { TabDescriptor(.source("s\($0)")) })

    #expect(tabs.map(\.shortcut) == numbered(9) + [nil])
  }

  /// The source's own title and symbol name its tab, not its id.
  @Test func aSourceTabShowsTheNamesItWasGiven() {
    let tabs = TabDescriptor.withShortcuts([
      TabDescriptor(.inbox), TabDescriptor(linear, title: "Linear issues", symbol: "bolt"),
    ])

    #expect(tabs[1].symbol == "bolt")
    #expect(AppShortcut.showView(2).title(in: tabs) == "Show Linear issues")
    #expect(AppShortcut.entry(menuTitle: "Show Linear issues", in: tabs) == .showView(2))
  }

  /// The overlay says "Show the Inbox" where the menu says "Show Inbox".
  @Test(
    arguments: zip(
      MainView.allCases,
      [
        ("Inbox", "Show Inbox", "Show the Inbox"), ("Board", "Show Board", "Show the Board"),
        ("Issues", "Show Issues", "Show Issues"), ("Loops", "Show Loops", "Show Loops"),
        ("Self-driving", "Show Self-driving", "Show Self-driving"),
      ]))
  func eachTabKeepsItsPickerMenuAndOverlayTitles(
    _ view: MainView, _ titles: (String, String, String)
  ) throws {
    let (picker, menu, overlay) = titles
    let tabs = TabDescriptor.builtIn
    let tab = try #require(tabs.first { $0.view == view })

    #expect(tab.title == picker)
    #expect(tab.menuTitle == menu)
    #expect(try #require(tab.shortcut).title(in: tabs) == overlay)
  }

  /// Only the first colon ends the prefix, so an id can hold one.
  @Test(
    arguments: zip(
      ["source:linear", "source:a:b", "source:", "source"],
      [.source("linear"), .source("a:b"), nil, nil] as [MainView?]))
  func theHistoryHookReadsASourceId(_ name: String, _ view: MainView?) {
    #expect(MainView(historyName: name) == view)
  }

  /// A combining scalar joins the scalar before it into one Character. The prefix is seven scalars either way.
  @Test(
    arguments: zip(
      [
        "source:\u{301}a", "source:\u{301}", "source:\u{FE0F}a", "source:a\u{301}", "source\u{301}:a", "Source:a",
        "swb_ab12c",
      ],
      [.source("\u{301}a"), .source("\u{301}"), .source("\u{FE0F}a"), .source("a\u{301}"), nil, nil, nil]
        as [MainView?]))
  func theHistoryHookReadsThePrefixByScalar(_ name: String, _ view: MainView?) {
    #expect(MainView(historyName: name) == view)
  }

  /// The strip holds one tab per title. A position past the strip has no menu item, so no title finds its entry.
  @Test(
    arguments: zip(
      [
        (inboxToLoops, "Show Tab 5"), (inboxToLoops, "Show Tab 6"), (inboxToLoops, "Show Tab 9"),
        (inboxToLoops + ["Self-driving"], "Show Tab 6"), ([], "Show Tab 1"), (inboxToLoops, "Show Self-driving"),
        (inboxToLoops, "Show Loops"), (inboxToLoops + ["Self-driving"], "Show Self-driving"),
        (["Inbox", "Tab 6"], "Show Tab 6"), (inboxToLoops, "Show Recent Places"),
        (["Inbox", "Linear…"], "Show Linear issues"), (["Inbox", "Linear…"], "Show Linear…"),
      ],
      [
        nil, nil, nil, nil, nil, nil, .showView(4), .showView(5), .showView(2), .showRecentPlaces, nil, .showView(2),
      ] as [AppShortcut?]))
  func theMenuLookupFindsATabOnlyWhereTheStripHasOne(_ row: ([String], String), _ entry: AppShortcut?) {
    let (titles, menuTitle) = row
    let tabs = TabDescriptor.withShortcuts(
      titles.enumerated().map { TabDescriptor(.source("s\($0.offset)"), title: $0.element, symbol: "bolt") })

    #expect(AppShortcut.entry(menuTitle: menuTitle, in: tabs) == entry)
  }
}

@MainActor
@Suite struct BoardModelTabsTests {
  @Test(arguments: [false, true])
  func theShownTabsNumberFromOne(_ showsSelfDriving: Bool) {
    let model = showsSelfDriving ? selfDrivingModel() : offlineModel()

    #expect(model.tabs.map(\.shortcut) == numbered(showsSelfDriving ? 5 : 4))
  }

  @Test(arguments: [false, true])
  func theOverlayListsNoNumberKeyPastTheLastTab(_ showsSelfDriving: Bool) {
    let model = showsSelfDriving ? selfDrivingModel() : offlineModel()
    let positions = AppShortcut.viewPositions.map(AppShortcut.showView)

    let listed = AppShortcut.available(in: model.tabs).filter { positions.contains($0) }

    #expect(listed == numbered(showsSelfDriving ? 5 : 4))
  }

  @Test func thePickersTooltipNamesEachTabWithItsKey() {
    #expect(
      ViewPicker.help(TabDescriptor.builtIn)
        == "Show the Inbox (⌘1), the Board (⌘2), Issues (⌘3), Loops (⌘4), or Self-driving (⌘5)")
  }

  @Test func aHiddenSelfDrivingPlaceKeepsItsTitle() {
    let model = offlineModel()

    #expect(model.label(for: at(.selfDriving)) == "Self-driving")
    #expect(model.tab(.selfDriving).symbol == "sparkles")
    #expect(model.tab(.selfDriving).shortcut == nil)
  }

  // MARK: A source with no tab

  @Test func showingASourceWithNoTabChangesNothing() {
    let model = appliedModel([needsItem("a")])
    model.show(.board)
    model.selection = "a"
    let history = model.history

    model.show(linear)

    #expect(model.selection == "a")
    #expect(model.mainView == .board)
    #expect(model.history == history)
  }

  @Test func historySkipsASourceWithNoTab() throws {
    let model = offlineModel()
    model.show(.board)
    var history = NavHistory(start: at(.inbox(nil)))
    history.push(at(.source("linear")), resolve: { $0 })
    history.push(at(.board), resolve: { $0 })
    try #require(history.entries.count == 3)
    model.history = history

    #expect(model.recentPlaces == [at(.inbox(nil))])
    model.goBack()
    #expect(model.mainView == .inbox)
    model.goForward()
    #expect(model.mainView == .board)
  }
}

@Suite struct AppShortcutAllCases {
  /// The names that `enum AppShortcut` declares. Only a `case` directly in the enum's braces declares one. A `case` in
  /// a `switch` is deeper.
  private static func declaredNames() throws -> [String] {
    let file = AppShortcutSourceTree.folder.appendingPathComponent("AppShortcut.swift")
    var code = String.UnicodeScalarView()
    code.append(contentsOf: SourceScan.stripped(try String(contentsOf: file, encoding: .utf8), maskStrings: true))
    let source = String(code)
    let start = try #require(source.range(of: "enum AppShortcut:")).upperBound
    var depth = 0
    var body = ""
    for c in source[start...] {
      if c == "}" { depth -= 1 }
      if depth == 1 { body.append(c) }
      if c == "{" { depth += 1 }
      if c == "}", depth == 0 { break }
    }
    let flat = body.replacing(#/\([^()]*\)/#, with: "")
    return flat.matches(of: #/\bcase\s+(\w+(?:\s*,\s*\w+)*)/#).flatMap { match in
      match.1.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
  }

  private static func name(_ entry: AppShortcut) -> String {
    String(String(describing: entry).prefix { $0 != "(" })
  }

  /// `allCases` is written by hand, so the compiler does not notice a case that it leaves out.
  @Test func allCasesListsEveryDeclaredCaseOnce() throws {
    let declared = try Self.declaredNames()
    try #require(declared.contains("showView") && declared.contains("terminalNewline"))

    let positions = (1...9).map { AppShortcut.showView($0) }
    let others = AppShortcut.allCases.filter { !positions.contains($0) }

    #expect(AppShortcut.allCases.filter { positions.contains($0) } == positions)
    #expect(others.map(Self.name).sorted() == declared.filter { $0 != "showView" }.sorted())
  }
}
