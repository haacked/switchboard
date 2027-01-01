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

  @MainActor
  @Suite struct ShellSelfTestToolbarSegment {
    /// A tab's label ends with its count, and one tab's title can start another's.
    @Test(arguments: [
      ("Board", 1), ("Inbox", 0), ("Tickets", 3), ("Tickets Old", 2), ("Tickets 2", 4), ("Issues", nil), ("Old", nil),
      ("Inbo", nil), ("", nil),
    ])
    func findsASegmentByTheTabsTitle(_ title: String, _ index: Int?) {
      let labels = ["Inbox 3", "Board", "Tickets Old 7", "Tickets 12", "Tickets 2 5"]

      #expect(ShellSelfTest.segment(of: title, in: labels) == index)
    }
  }

  /// `action-press` clicks the middle of one control in a toolbar item that holds several.
  @MainActor
  @Suite struct ShellSelfTestToolbarAnchor {
    @Test(arguments: [("view-picker", 250), ("tab-more", 422), ("tab-add", 466)] as [(String, CGFloat)])
    func theClickIsInTheMiddleOfTheNamedControl(_ name: String, _ x: CGFloat) throws {
      let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
      let item = NSView(frame: NSRect(x: 100, y: 560, width: 388, height: 30))
      root.addSubview(item)
      for (anchor, minX, width) in [("view-picker", 0, 300), ("tab-more", 300, 44), ("tab-add", 344, 44)] {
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

  /// `actions` reports the window's actions in the order that it draws them, each as `<name>:in`, or as `<name>:out`
  /// when the toolbar's overflow menu holds it.
  @MainActor
  @Suite struct ShellSelfTestActionReport {
    @Test func reportsEachActionInOrderAndMarksTheOnesInTheOverflowMenu() {
      let report = ShellSelfTest.actionReport([
        (action: .newSession, isVisible: true), (action: .stop, isVisible: false), (action: .back, isVisible: true),
      ])

      #expect(report == "action-new-session:in,action-stop:out,nav-back:in")
    }

    /// The view of an item in the overflow menu is in no window.
    @Test func findsTheToolbarsActionsOnceAndThenTheWindowsOtherActions() {
      let root = NSView()
      let content = Self.view(holding: ["session-header", "action-stop"])
      let shown = Self.view(holding: ["nav-back", "nav-forward"])
      let overflowed = Self.view(holding: ["action-remove"])
      root.addSubview(content)
      root.addSubview(shown)

      let actions = ShellSelfTest.actions(
        inToolbar: [
          (view: shown, isVisible: true), (view: nil, isVisible: true), (view: overflowed, isVisible: false),
        ],
        window: root)

      #expect(
        ShellSelfTest.actionReport(actions.map { ($0.action, $0.isVisible) })
          == "nav-back:in,nav-forward:in,action-remove:out,action-stop:in")
    }

    private static func view(holding anchors: [String]) -> NSView {
      let view = NSView()
      for name in anchors { view.addSubview(anchor(name)) }
      return view
    }

    private static func anchor(_ name: String, x: CGFloat = 0) -> ClickAnchorView {
      let anchor = ClickAnchorView(frame: NSRect(x: x, y: 0, width: 30, height: 20))
      anchor.name = name
      return anchor
    }

    enum Place: CaseIterable { case shownItem, overflowedItem, elsewhere }
    enum Hidden: CaseIterable { case nothing, theAnchor, aViewAboveIt }

    /// The overflow menu holds an action whatever its view's `isHidden` says.
    @Test(arguments: Place.allCases, Hidden.allCases)
    func reportsAnActionAsInOnlyWhenNoViewHidesIt(_ place: Place, _ hidden: Hidden) {
      let root = NSView()
      let item = NSView()
      let box = NSView()
      let stop = Self.anchor("action-stop")
      box.addSubview(stop)
      item.addSubview(Self.anchor("nav-back"))
      root.addSubview(item)
      (place == .elsewhere ? root : item).addSubview(box)
      stop.isHidden = hidden == .theAnchor
      box.isHidden = hidden == .aViewAboveIt

      let actions = ShellSelfTest.actions(inToolbar: [(view: item, isVisible: place != .overflowedItem)], window: root)

      let back = place == .overflowedItem ? "nav-back:out" : "nav-back:in"
      let expected =
        switch (place, hidden) {
        case (.overflowedItem, _): "\(back),action-stop:out"
        case (_, .nothing): "\(back),action-stop:in"
        default: back
        }
      #expect(ShellSelfTest.actionReport(actions.map { ($0.action, $0.isVisible) }) == expected)
    }

    /// Each row gives the x of Remove, Pause, and Stop, which the item's view gets in that order.
    @Test(
      arguments: [
        ([200], false, true, "action-remove:in"),
        ([10, 50, 90], false, true, "action-remove:in,action-pause:in,action-stop:in"),
        ([200, 50, 120], false, true, "action-pause:in,action-stop:in,action-remove:in"),
        ([200, 50, 120], true, true, "action-pause:in,action-stop:in,action-remove:in"),
        ([200, 50, 120], false, false, "action-pause:out,action-stop:out,action-remove:out"),
        ([200, 50, 120], true, false, "action-pause:out,action-stop:out,action-remove:out"),
      ] as [([CGFloat], Bool, Bool, String)])
    func listsTheActionsOfOneItemFromLeftToRight(_ xs: [CGFloat], _ nested: Bool, _ isVisible: Bool, _ report: String) {
      let item = NSView(frame: NSRect(x: 40, y: 0, width: 300, height: 30))
      for (name, x) in zip(["action-remove", "action-pause", "action-stop"], xs) {
        // A box at 100 holds the first anchor, so its own x differs from its x in the item.
        let box = nested && name == "action-remove" ? NSView(frame: NSRect(x: 100, y: 0, width: 200, height: 30)) : nil
        let anchor = Self.anchor(name, x: x - (box?.frame.minX ?? 0))
        if let box {
          box.addSubview(anchor)
          item.addSubview(box)
        } else {
          item.addSubview(anchor)
        }
      }
      let before = Self.view(holding: ["nav-back"])

      let actions = ShellSelfTest.actions(
        inToolbar: [(view: before, isVisible: true), (view: item, isVisible: isVisible)], window: NSView())

      #expect(ShellSelfTest.actionReport(actions.map { ($0.action, $0.isVisible) }) == "nav-back:in,\(report)")
    }

    /// Each row gives whether each copy of Pause is drawn, in the resolver's order, and the copy that the press takes.
    @Test(
      arguments: [
        ([], nil), ([true], 0), ([false], 0), ([false, true], 1), ([true, false], 0), ([true, true], 0),
        ([false, false], 0),
      ] as [([Bool], Int?)])
    func pressesACopyThatTheWindowDrawsWhenOneExists(_ copies: [Bool], _ taken: Int?) {
      let pauses = copies.map { (action: ActionAnchor.pause, anchor: Self.anchor("action-pause"), isVisible: $0) }
      let shown = [(action: ActionAnchor.stop, anchor: Self.anchor("action-stop"), isVisible: true)] + pauses

      let target = ShellSelfTest.pressTarget(of: .pause, in: shown, window: nil)

      #expect(target?.anchor === taken.map { pauses[$0].anchor })
      #expect(target?.isVisible == taken.map { copies[$0] })
    }

    @Test func pressesTheCopyInTheWindowWhenAnotherVisibleCopyIsInNone() {
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: .borderless, backing: .buffered,
        defer: true)
      let detached = Self.anchor("action-pause")
      let drawn = Self.anchor("action-pause")
      window.contentView?.addSubview(drawn)
      let shown = [detached, drawn].map { (action: ActionAnchor.pause, anchor: $0, isVisible: true) }

      #expect(ShellSelfTest.pressTarget(of: .pause, in: shown, window: window)?.anchor === drawn)
    }

    /// The split view's sidebar toggle has no click anchor and no action name.
    @Test func aToolbarItemWithoutAnActionIsNotListedAndItsTitleIsNoName() {
      let sidebarToggle = NSView()
      sidebarToggle.addSubview(NSButton(title: "Hide Sidebar", target: nil, action: nil))
      let actions = ShellSelfTest.actions(
        inToolbar: [(view: sidebarToggle, isVisible: true), (view: Self.view(holding: ["nav-back"]), isVisible: true)],
        window: NSView())

      #expect(ShellSelfTest.actionReport(actions.map { ($0.action, $0.isVisible) }) == "nav-back:in")
      #expect(ShellSelfTest.pressAction("Hide Sidebar") == "no action has the name Hide Sidebar")
    }

    @Test func reportsNoneWithoutActions() {
      #expect(ShellSelfTest.actionReport([]) == "none")
    }
  }
#endif
