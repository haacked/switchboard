import AppKit
import SwiftTerm
import Testing

@testable import SwitchboardApp

@MainActor
@Suite struct PaddedTerminalViewLayout {
  let padding = PaddedTerminalView.horizontalPadding
  let verticalPadding = PaddedTerminalView.verticalPadding

  /// The width of the terminal's whole columns. SwiftTerm keeps its column count private.
  func columnsWidth(_ view: TerminalView) -> CGFloat { view.getOptimalFrameSize().width }

  @Test func thePaddingIs18PointsAtTheSidesAnd14AtTheTopAndBottom() {
    #expect(padding == 18)
    #expect(verticalPadding == 14)
  }

  @Test func resizingKeepsTheTerminalInsetOnEverySide() {
    let view = PaddedTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))

    view.setFrameSize(NSSize(width: 640, height: 300))

    let frame = view.terminal.convert(view.terminal.bounds, to: view)
    #expect(
      frame
        == NSRect(
          x: padding, y: verticalPadding, width: 640 - 2 * padding, height: 300 - 2 * verticalPadding))
  }

  // SwiftTerm builds its mouse tracking area from its frame, which must start at its parent's origin.
  @Test func theTerminalSitsAtItsParentsOrigin() {
    let view = PaddedTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))

    #expect(view.terminal.frame.origin == .zero)
  }

  @Test(arguments: [
    (NSSize.zero, NSSize.zero), (NSSize(width: 20, height: 10), NSSize.zero),
    (NSSize(width: 20, height: 300), NSSize(width: 0, height: 272)),
    (NSSize(width: 300, height: 10), NSSize(width: 264, height: 0)),
  ])
  func aPaneSmallerThanItsPaddingGivesTheTerminalAnEmptyFrame(pane: NSSize, terminal: NSSize) {
    let view = PaddedTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))

    view.setFrameSize(pane)

    #expect(view.terminal.frame == NSRect(origin: .zero, size: terminal))
  }

  /// The middle of the terminal, the middle of each side's padding, and two corners.
  @Test(arguments: [
    NSPoint(x: 200, y: 100), NSPoint(x: 2, y: 100), NSPoint(x: 398, y: 100), NSPoint(x: 200, y: 2),
    NSPoint(x: 200, y: 198), NSPoint(x: 2, y: 2), NSPoint(x: 398, y: 198),
  ])
  func aHitInThePaddingGoesToTheTerminal(point: NSPoint) {
    let view = PaddedTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))

    #expect(view.hitTest(point) === view.terminal)
  }

  // A bare terminal as wide as the padded one shows the column count tmux should see. Text would clip at
  // the right edge if the padded terminal reported the full width's columns.
  @Test(arguments: [400.0, 641.0, 1003.0])
  func columnsComeFromThePaddedWidth(width: Double) {
    let view = PaddedTerminalView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
    let narrow = ThemedTerminalView(frame: NSRect(x: 0, y: 0, width: width - 2 * padding, height: 200))
    let full = ThemedTerminalView(frame: NSRect(x: 0, y: 0, width: width, height: 200))

    view.setFrameSize(NSSize(width: width, height: 200))

    #expect(columnsWidth(view.terminal) == columnsWidth(narrow))
    #expect(columnsWidth(view.terminal) < columnsWidth(full))
  }

  @Test(arguments: [200.0, 333.0, 700.0])
  func rowsComeFromThePaddedHeight(height: Double) {
    let view = PaddedTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 100))
    let short = ThemedTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: height - 2 * verticalPadding))
    let full = ThemedTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: height))

    view.setFrameSize(NSSize(width: 400, height: height))

    #expect(view.terminal.terminalDimensions.rows == short.terminalDimensions.rows)
    #expect(view.terminal.terminalDimensions.rows < full.terminalDimensions.rows)
  }

  @Test(arguments: Mode.allCases)
  func paddingMatchesTheTerminalBackground(mode: Mode) {
    let view = PaddedTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    view.appearance = mode.other.appearance

    view.appearance = mode.appearance

    let padding = RGB(NSColor(cgColor: view.layer!.backgroundColor!)!)
    let terminal = RGB(NSColor(cgColor: view.terminal.layer!.backgroundColor!)!)
    #expect(padding.isClose(to: RGB(TerminalTheme(appearance: mode.appearance).background)))
    #expect(padding.isClose(to: terminal))
  }
}
