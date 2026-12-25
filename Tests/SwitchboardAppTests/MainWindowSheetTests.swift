import AppKit
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// A window that reports the visibility and the parent that a test sets, because no test shows a window.
/// Tests that run in parallel find the main window by its title and `isVisible`, so a window titled "Switchboard" must
/// not report that it is visible across an `await`.
private final class StubWindow: NSWindow {
  var reportsVisible = false
  var reportedParent: NSWindow?

  override var isVisible: Bool { reportsVisible }
  override var sheetParent: NSWindow? { reportedParent }
}

@MainActor
private func window(titled title: String = "Switchboard") -> StubWindow {
  _ = NSApplication.shared
  let window = StubWindow(
    contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
  window.isReleasedWhenClosed = false
  window.title = title
  return window
}

/// The tests post AppKit's notifications on their own center and never show a window.
@MainActor
@Suite struct MainWindowSheetTests {
  /// A model whose observers listen to a private center.
  @MainActor private final class Bench {
    let model = offlineModel()
    let main = window()
    private let center = NotificationCenter()

    init() { _ = MainWindowSheet.observe(model, center: center) }

    func postBegin(_ window: NSWindow) { center.post(name: NSWindow.willBeginSheetNotification, object: window) }
    func postEnd(_ window: NSWindow) { center.post(name: NSWindow.didEndSheetNotification, object: window) }

    /// The flag after the main queue has run what the notifications queued.
    func settledFlag() async -> Bool {
      await TerminalDropTests.drainMainQueue()
      return model.mainWindowHasSheet
    }
  }

  // MARK: Begin and end

  @Test func aSheetOnTheMainWindowSetsTheFlagUntilItEnds() async {
    let bench = Bench()
    #expect(await !bench.settledFlag())

    bench.postBegin(bench.main)
    #expect(await bench.settledFlag())

    bench.postEnd(bench.main)
    #expect(await !bench.settledFlag())
  }

  /// A confirmation that opens after an async load can begin while the app is hidden.
  @Test func aSheetThatBeginsWhileTheMainWindowIsNotVisibleSetsTheFlag() async throws {
    let bench = Bench()
    try #require(!bench.main.isVisible)

    bench.postBegin(bench.main)

    #expect(await bench.settledFlag())
  }

  @Test func aSheetThatEndsAfterTheMainWindowIsHiddenClearsTheFlag() async {
    let bench = Bench()
    bench.main.reportsVisible = true
    bench.postBegin(bench.main)
    bench.main.reportsVisible = false
    #expect(await bench.settledFlag())

    bench.postEnd(bench.main)

    #expect(await !bench.settledFlag())
  }

  /// AppKit posts begin, end, begin when one sheet replaces another. The posts come with no wait between them, so
  /// this also fails when the flag's changes run out of order.
  @Test func aSwapToAnotherSheetKeepsTheFlagUntilTheLastEnd() async {
    let bench = Bench()

    bench.postBegin(bench.main)
    bench.postEnd(bench.main)
    bench.postBegin(bench.main)
    #expect(await bench.settledFlag())

    bench.postEnd(bench.main)
    #expect(await !bench.settledFlag())
  }

  // MARK: Other windows

  @Test func aSheetOnAnotherWindowLeavesTheFlagOff() async {
    let bench = Bench()

    bench.postBegin(window(titled: "Settings"))

    #expect(await !bench.settledFlag())
  }

  /// The sheet has the main window's title, so only its `sheetParent` tells the two apart.
  @Test func aSheetOnASheetOfTheMainWindowLeavesTheFlagOff() async {
    let bench = Bench()
    let sheet = window()
    sheet.reportedParent = bench.main

    bench.postBegin(sheet)

    #expect(await !bench.settledFlag())
  }

  /// The second title is the main window's own, so a match by title is not enough.
  @Test(arguments: ["Settings", "Switchboard"])
  func anEndFromAnotherWindowKeepsTheFlag(title: String) async {
    let bench = Bench()
    bench.postBegin(bench.main)

    bench.postEnd(window(titled: title))

    #expect(await bench.settledFlag())
  }

  // MARK: The combined gate

  @Test(arguments: [(false, false), (true, false), (false, true)])
  func anySheetOpenIsTrueForEitherInput(presenting: Bool, attached: Bool) throws {
    let model = offlineModel()

    model.showingImport = presenting
    model.mainWindowHasSheet = attached

    try #require(model.presentingSheet == presenting)
    #expect(model.anySheetOpen == (presenting || attached))
  }

  /// The search sheet is still attached to the window when `openFromSearch` asks for the list focus.
  @Test func openFromSearchRequestsListFocusWhileTheSearchSheetIsAttached() {
    let model = appliedModel([needsItem("a")])
    model.showingSearch = true
    model.mainWindowHasSheet = true
    let requests = model.listFocusRequests

    model.openFromSearch("a")

    #expect(model.listFocusRequests == requests + 1)
  }
}
