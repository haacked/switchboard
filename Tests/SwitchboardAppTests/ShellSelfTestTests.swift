import AppKit
import SwiftTerm
import Testing

@testable import SwitchboardApp

#if DEBUG
  @MainActor
  @Suite struct ShellSelfTestClickPoint {
    // The pane's label starts at the column's edge, which is the padded view's edge, not the inset terminal's.
    @Test func theClickIsMeasuredFromThePaddedPanesEdge() {
      let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
      let column = NSRect(x: 100, y: 50, width: 400, height: 300)
      let padded = PaddedTerminalView(frame: column)
      root.addSubview(padded)

      let point = ShellSelfTest.labelPoint(of: padded.terminal, offset: 6)

      let buttonX = column.minX + SessionView.labelPadding + SessionView.labelWidth + SessionView.labelSpacing
      #expect(point == NSPoint(x: buttonX + 6, y: column.maxY + 9))
    }

    @Test func aTerminalOutsideAPaddedViewHasNoClickPoint() {
      let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
      let terminal = ThemedTerminalView(frame: NSRect(x: 100, y: 50, width: 400, height: 300))
      root.addSubview(terminal)

      #expect(ShellSelfTest.labelPoint(of: terminal, offset: 6) == nil)
    }
  }

  /// `anchors` reports an anchor as `in` when its frame lies inside its window's content bounds and inside the
  /// container anchor's frame, with 1 pt of tolerance.
  @MainActor
  @Suite struct ShellSelfTestAnchorPlacement {
    static let window = NSRect(x: 0, y: 0, width: 1024, height: 700)
    static let container = NSRect(x: 700, y: 0, width: 240, height: 700)
    static let inside = NSRect(x: 710, y: 100, width: 200, height: 30)

    enum Edge: CaseIterable, Sendable { case left, right, bottom, top }

    /// The row moved `by` points past the container's `edge`.
    static func row(past edge: Edge, of bounds: NSRect, by points: CGFloat) -> NSRect {
      var r = inside
      switch edge {
      case .left: r.origin.x = bounds.minX - points
      case .right: r.origin.x = bounds.maxX - r.width + points
      case .bottom: r.origin.y = bounds.minY - points
      case .top: r.origin.y = bounds.maxY - r.height + points
      }
      return r
    }

    @Test func anAnchorInsideTheContainerIsIn() {
      #expect(ShellSelfTest.anchorIsInside(Self.inside, window: Self.window, container: Self.container))
    }

    @Test func anAnchorInsideTheWindowWithoutAContainerIsIn() {
      #expect(ShellSelfTest.anchorIsInside(Self.inside, window: Self.window, container: nil))
    }

    @Test(arguments: Edge.allCases, [0, 0.5, 1] as [CGFloat])
    func anAnchorPastTheContainersEdgeByAtMostOnePointIsIn(_ edge: Edge, _ points: CGFloat) {
      let frame = Self.row(past: edge, of: Self.container, by: points)

      #expect(ShellSelfTest.anchorIsInside(frame, window: Self.window, container: Self.container))
    }

    @Test(arguments: Edge.allCases, [1.5, 2, 40] as [CGFloat])
    func anAnchorPastTheContainersEdgeByMoreThanOnePointIsOut(_ edge: Edge, _ points: CGFloat) {
      let frame = Self.row(past: edge, of: Self.container, by: points)

      #expect(!ShellSelfTest.anchorIsInside(frame, window: Self.window, container: Self.container))
    }

    /// The side panel lies inside the window, so a row past the panel's left edge is still inside the window.
    @Test func anAnchorOutsideTheContainerButInsideTheWindowIsOut() throws {
      let frame = Self.row(past: .left, of: Self.container, by: 20)
      try #require(Self.window.contains(frame))

      #expect(!ShellSelfTest.anchorIsInside(frame, window: Self.window, container: Self.container))
    }

    @Test(arguments: Edge.allCases, [1.5, 40] as [CGFloat])
    func anAnchorPastTheWindowsEdgeByMoreThanOnePointIsOutWithoutAContainer(_ edge: Edge, _ points: CGFloat) {
      let frame = Self.row(past: edge, of: Self.window, by: points)

      #expect(!ShellSelfTest.anchorIsInside(frame, window: Self.window, container: nil))
    }

    @Test(arguments: Edge.allCases)
    func anAnchorPastTheWindowsEdgeByOnePointIsInWithoutAContainer(_ edge: Edge) {
      let frame = Self.row(past: edge, of: Self.window, by: 1)

      #expect(ShellSelfTest.anchorIsInside(frame, window: Self.window, container: nil))
    }

    /// A container that reaches past the window does not make an anchor outside the window count as in.
    @Test func anAnchorInsideTheContainerButPastTheWindowIsOut() {
      let wide = NSRect(x: 900, y: 0, width: 240, height: 700)
      let frame = NSRect(x: 1030, y: 100, width: 100, height: 30)

      #expect(!ShellSelfTest.anchorIsInside(frame, window: Self.window, container: wide))
    }
  }

  /// `action-press` clicks the middle of one control in a view that holds several.
  @MainActor
  @Suite struct ShellSelfTestAnchorMiddle {
    @Test(arguments: [("nav-back", 250), ("nav-history", 422), ("tab-add", 466)] as [(String, CGFloat)])
    func theClickIsInTheMiddleOfTheNamedControl(_ name: String, _ x: CGFloat) throws {
      let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
      let item = NSView(frame: NSRect(x: 100, y: 560, width: 388, height: 30))
      root.addSubview(item)
      for (anchor, minX, width) in [("nav-back", 0, 300), ("nav-history", 300, 44), ("tab-add", 344, 44)] {
        let view = ClickAnchorView(frame: NSRect(x: minX, y: 5, width: width, height: 20))
        view.name = anchor
        item.addSubview(view)
      }

      let anchor = try #require(ClickAnchorView.find(name, in: root))

      #expect(ShellSelfTest.middle(of: anchor) == NSPoint(x: x, y: 575))
    }
  }

  /// `list-cut` tells a list whose first screen ends between two rows from one whose lower edge cuts a row.
  @MainActor
  @Suite struct ShellSelfTestListCut {
    /// The list spans 100 to 200, and each row is 30 pt high with 10 pt between two rows.
    @Test(
      arguments: [
        (170, "2 shown, 1 cut, 1 below"), (180, "3 shown, 0 cut, 1 below"), (160, "2 shown, 1 cut, 1 below"),
        (340, "0 shown, 0 cut, 0 below"), (90, "0 shown, 0 cut, 4 below"),
      ] as [(CGFloat, String)])
    func countsTheRowsByTheListsLowerEdge(_ top: CGFloat, _ report: String) {
      let rows = (0..<4).map { NSRect(x: 0, y: top - 40 * CGFloat($0) - (top == 90 ? 30 : 0), width: 50, height: 30) }

      #expect(ShellSelfTest.listCut(rows, by: NSRect(x: 0, y: 100, width: 50, height: 100)) == report)
    }
  }

  /// `actions` reports the actions under a view from the top down and from left to right, each as `<name>:in`, or as
  /// `<name>:out` when a scroll view or the window cuts it off.
  @MainActor
  @Suite struct ShellSelfTestActionReport {
    private static let size = NSRect(x: 0, y: 0, width: 300, height: 200)

    private static func anchor(_ name: String, x: CGFloat = 0, y: CGFloat = 100) -> ClickAnchorView {
      let anchor = ClickAnchorView(frame: NSRect(x: x, y: y, width: 30, height: 20))
      anchor.name = name
      return anchor
    }

    private static func report(_ root: NSView) -> String {
      ShellSelfTest.actionReport(ShellSelfTest.actions(in: root).map { ($0.action, $0.isVisible) })
    }

    @Test func listsTheActionsFromTheTopDownAndThenFromLeftToRight() {
      let root = NSView(frame: Self.size)
      // A box at 100 holds Stop, so its own x differs from its x in the window.
      let box = NSView(frame: NSRect(x: 100, y: 0, width: 200, height: 200))
      box.addSubview(Self.anchor("action-stop", x: 20))
      root.addSubview(box)
      root.addSubview(Self.anchor("action-pause", x: 50, y: 103))
      root.addSubview(Self.anchor("session-header", x: 0))
      root.addSubview(Self.anchor("nav-back", x: 200, y: 160))

      #expect(Self.report(root) == "nav-back:in,action-pause:in,action-stop:in")
    }

    enum Hidden: CaseIterable { case nothing, theAnchor, aViewAboveIt }

    @Test(arguments: Hidden.allCases)
    func leavesOutAnActionThatAViewHides(_ hidden: Hidden) {
      let root = NSView(frame: Self.size)
      let box = NSView(frame: Self.size)
      let stop = Self.anchor("action-stop")
      box.addSubview(stop)
      root.addSubview(box)
      stop.isHidden = hidden == .theAnchor
      box.isHidden = hidden == .aViewAboveIt

      #expect(Self.report(root) == (hidden == .nothing ? "action-stop:in" : "none"))
    }

    /// The scroll view shows y 0 to 100 of its document. A control that its edge cuts can't take a press in its middle.
    @Test(arguments: [(0, "in"), (80, "in"), (90, "out"), (150, "out")] as [(CGFloat, String)])
    func anActionThatAScrollViewCutsOffIsOut(_ y: CGFloat, _ place: String) {
      let root = NSView(frame: Self.size)
      let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
      let document = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 400))
      scroll.documentView = document
      document.addSubview(Self.anchor("tab-add", y: y))
      root.addSubview(scroll)
      document.scroll(.zero)

      #expect(Self.report(root) == "tab-add:\(place)")
    }

    @Test func anActionPastTheWindowsEdgeIsOut() {
      let root = NSView(frame: Self.size)
      root.addSubview(Self.anchor("action-more", x: 290))

      #expect(Self.report(root) == "action-more:out")
    }

    @Test func aTextThatIsNoActionNameCantBePressed() {
      #expect(ShellSelfTest.pressAction("Hide Sidebar") == "no action has the name Hide Sidebar")
    }

    @Test func reportsNoneWithoutActions() {
      #expect(ShellSelfTest.actionReport([]) == "none")
    }
  }
#endif
