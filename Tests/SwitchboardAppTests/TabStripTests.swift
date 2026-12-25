import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardApp

private let sources = (1...5).map { MainView.source("acme.s\($0)") }

/// The five built-in tabs, then five sources with the titles "S1" to "S5".
private let tenTabs = TabDescriptor.withShortcuts(
  TabDescriptor.builtIn + sources.enumerated().map { TabDescriptor($1, title: "S\($0 + 1)", symbol: "bolt") })

/// 50 pt for each segment and 20 pt for the frame around them. The widths of single tabs therefore don't add up to
/// the width of the set.
private func evenWidth(_ tabs: [TabDescriptor]) -> CGFloat {
  tabs.isEmpty ? 0 : 20 + 50 * CGFloat(tabs.count)
}

/// 10 pt for each character of the labels.
private func textWidth(_ labels: [String]) -> CGFloat { CGFloat(10 * labels.reduce(0) { $0 + $1.count }) }

private func letters(_ count: Int, _ letter: String = "a") -> String { String(repeating: letter, count: count) }

/// The views that the strip shows and the ones in More, after the checks that hold for every split.
private func split(
  _ tabs: [TabDescriptor], current: MainView?, budget: CGFloat,
  width: ([TabDescriptor]) -> CGFloat = evenWidth, sourceLocation: SourceLocation = #_sourceLocation
) -> (shown: [MainView], more: [MainView]) {
  let strip = TabStrip.split(tabs: tabs, current: current, budget: budget, width: width)
  let shown = strip.shown.map(\.view)

  // Whole descriptors, so a tab also keeps its full title and its shortcut.
  #expect(strip.shown == tabs.filter { shown.contains($0.view) }, sourceLocation: sourceLocation)
  #expect(strip.more == tabs.filter { !shown.contains($0.view) }, sourceLocation: sourceLocation)
  if let current, tabs.contains(where: { $0.view == current }) {
    #expect(shown.contains(current), sourceLocation: sourceLocation)
  }
  let hasSource = tabs.contains { !MainView.allCases.contains($0.view) }
  let showsOnlyCurrent = shown.count == 1 && shown.first == current
  if hasSource, !shown.isEmpty, !showsOnlyCurrent {
    #expect(width(strip.shown) <= budget, sourceLocation: sourceLocation)
  }
  return (shown, strip.more.map(\.view))
}

@Suite struct TabStripTests {
  // MARK: Everything shows

  @Test(arguments: [-100, 0, 100, 1000] as [CGFloat])
  func withoutASourceEveryTabShows(_ budget: CGFloat) {
    let strip = split(TabDescriptor.builtIn, current: .inbox, budget: budget)

    #expect(strip.shown == MainView.allCases)
    #expect(strip.more == [])
  }

  @Test(arguments: [nil, .inbox, sources[4]] as [MainView?])
  func tabsThatFitExactlyAllShow(_ current: MainView?) {
    let strip = split(tenTabs, current: current, budget: 520)

    #expect(strip.shown == MainView.allCases + sources)
    #expect(strip.more == [])
  }

  // MARK: Overflow

  @Test func onePointTooFewMovesTheLastTabIntoMore() {
    let strip = split(tenTabs, current: .inbox, budget: 519)

    #expect(strip.more == [sources[4]])
  }

  @Test func onePointTooFewKeepsACurrentLastTab() {
    let strip = split(tenTabs, current: sources[4], budget: 519)

    #expect(strip.more == [sources[3]])
  }

  /// 320 pt hold six of the ten tabs. A current tab before the cut takes no second place.
  @Test(
    arguments: zip(
      [nil, .inbox, sources[0], sources[2], sources[4]] as [MainView?],
      [sources[0], sources[0], sources[0], sources[2], sources[4]]))
  func aCurrentTabPastTheCutIsTheLastSegment(_ current: MainView?, _ last: MainView) {
    let strip = split(tenTabs, current: current, budget: 320)

    #expect(strip.shown == MainView.allCases + [last])
    #expect(strip.more == sources.filter { $0 != last })
  }

  @Test func aBuiltInTabPastTheCutShowsWhileItIsCurrent() {
    let strip = split(tenTabs, current: .loops, budget: 120)

    #expect(strip.shown == [.inbox, .loops])
    #expect(strip.more == [.board, .issues, .selfDriving] + sources)
  }

  /// "S2" would fit in the room that "A wide source" leaves, but the strip shows no tab after the first one in More.
  @Test func aNarrowTabDoesNotPassAWideOne() {
    let tabs = TabDescriptor.withShortcuts([
      TabDescriptor(.inbox), TabDescriptor(sources[0], title: "A wide source", symbol: "bolt"),
      TabDescriptor(sources[1], title: "S2", symbol: "bolt"),
    ])

    let strip = split(tabs, current: .inbox, budget: 100) { textWidth($0.map(\.title)) }

    #expect(strip.shown == [.inbox])
    #expect(strip.more == [sources[0], sources[1]])
  }

  /// The budget is negative when the column is narrower than the room that the budget leaves out.
  @Test(arguments: [0, -200] as [CGFloat])
  func withoutRoomOnlyTheCurrentTabShows(_ budget: CGFloat) {
    #expect(split(tenTabs, current: sources[1], budget: budget).shown == [sources[1]])
    #expect(split(tenTabs, current: nil, budget: budget).shown == [])
  }

  /// Self-driving can be the main view while its tab is hidden.
  @Test func aCurrentViewWithoutATabTakesNoRoom() {
    let tabs = TabDescriptor.withShortcuts(tenTabs.filter { $0.view != .selfDriving })

    let strip = split(tabs, current: .selfDriving, budget: 320)

    #expect(strip.shown == [.inbox, .board, .issues, .loops, sources[0], sources[1]])
  }

  @Test(arguments: [nil] + (MainView.allCases + sources).map(MainView?.some))
  func noBudgetLosesOrRepeatsATab(_ current: MainView?) {
    for budget in stride(from: CGFloat(-10), through: 530, by: 10) {
      _ = split(tenTabs, current: current, budget: budget)
    }
  }

  // MARK: Labels

  @MainActor @Test func aCountThatGrowsALabelMovesATabIntoMore() {
    let tabs = TabDescriptor.withShortcuts([TabDescriptor(.inbox), tenTabs[5], tenTabs[6]])
    func width(inboxCount: Int) -> ([TabDescriptor]) -> CGFloat {
      { textWidth($0.map { ContentView.viewLabel($0.title, $0.view == .inbox ? inboxCount : 0) }) }
    }

    let before = split(tabs, current: .inbox, budget: 110, width: width(inboxCount: 9))
    let after = split(tabs, current: .inbox, budget: 110, width: width(inboxCount: 10))

    #expect(before.more == [])
    #expect(after.more == [sources[1]])
  }

  /// "Inbox" and the cut name have 24 characters.
  @Test func aLongNameTakesTheRoomOfItsCutTitle() {
    let name = String(repeating: "n", count: 60)
    let tabs = TabDescriptor.withShortcuts([
      TabDescriptor(.inbox), TabDescriptor(sources[0], title: name, symbol: "bolt"),
    ])
    func width(_ tabs: [TabDescriptor]) -> CGFloat { textWidth(tabs.map(\.pickerTitle)) }

    #expect(split(tabs, current: .inbox, budget: 240, width: width).more == [])
    #expect(split(tabs, current: .inbox, budget: 239, width: width).more == [sources[0]])
  }

  /// The last row's 18th character is one character made of five scalars.
  @Test(
    arguments: zip(
      [
        letters(18), letters(19), letters(60), letters(18, "e\u{301}"), letters(19, "e\u{301}"),
        letters(17) + "👩‍👩‍👧" + "b",
      ] as [String],
      [
        letters(18), letters(18) + "…", letters(18) + "…", letters(18, "e\u{301}"), letters(18, "e\u{301}") + "…",
        letters(17) + "👩‍👩‍👧" + "…",
      ] as [String]))
  func thePickerCutsATitleAfter18Characters(_ title: String, _ cut: String) {
    let tab = TabDescriptor(sources[0], title: title, symbol: "bolt")

    // `==` on strings ignores how a character is composed.
    #expect(Array(tab.pickerTitle.unicodeScalars) == Array(cut.unicodeScalars))
  }

  // MARK: The budget

  /// The allowance is a measured number, so this checks only the margin and that the budget follows the column.
  @Test func theBudgetBeforeTheFirstLayoutKeepsTheMargin() {
    let narrow = TabStrip.budget(column: 700, leading: nil)
    let wide = TabStrip.budget(column: 900, leading: nil)

    #expect(narrow <= 660)
    #expect(wide - narrow == 200)
  }

  // MARK: The room in the toolbar

  @Test func theRoomStartsAtTheEndOfTheNavigationButtons() {
    var room = TabStripRoom()
    room.column = 300...1024
    #expect(room.budget == TabStrip.budget(column: 724, leading: nil))

    room.navigationEnd = 377

    #expect(room.budget == TabStrip.budget(column: 724, leading: 77))
  }

  /// The sidebar opens, and the buttons are still where they were beside a hidden sidebar.
  @Test func anOldPlaceOfTheButtonsAddsNoRoom() {
    var room = TabStripRoom()
    room.column = 0...1024
    room.navigationEnd = 179

    room.column = 300...1024

    #expect(room.budget == TabStrip.budget(column: 724, leading: nil))
  }

  /// Beside the sidebar at 1024 pt, the + button would move a session's own buttons into the overflow menu.
  @Test(arguments: [(300, true, false), (300, false, true), (0, true, true)] as [(CGFloat, Bool, Bool)])
  func theAddButtonLeavesTheRoomToASession(_ sidebar: CGFloat, _ besideSession: Bool, _ shows: Bool) {
    var room = TabStripRoom()
    room.column = sidebar...1024

    #expect(room.hasPlaceForAdd(besideSession: besideSession) == shows)
  }

  /// SwiftUI gives every segment the width of the widest one.
  @MainActor @Test func theMeasuredSegmentsAreEquallyWide() {
    let short = TabStrip.width(ofSegments: ["S1", "S2"])
    let long = TabStrip.width(ofSegments: ["S1", "A much longer name"])

    #expect(TabStrip.width(ofSegments: []) == 0)
    #expect(short > 0)
    #expect(long >= 2 * TabStrip.width(ofSegments: ["A much longer name"]) - 20)
    #expect(TabStrip.width(ofSegments: ["A much longer name", "A much longer name"]) == long)
  }
}
