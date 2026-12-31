import AppKit
import SwiftTerm
import SwiftUI
import Testing

@testable import SwitchboardApp

@MainActor
@Suite struct TerminalFontChoice {
  /// Whether `font` is the font that macOS gives for SF Mono at `size`.
  private func isSFMono(_ font: NSFont, size: CGFloat) -> Bool {
    let system = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    return font.fontName == system.fontName && font.pointSize == size
  }

  @Test func theDefaultIsSFMonoAt13Points() {
    #expect(TerminalFont() == TerminalFont(family: "", size: 13))
    #expect(isSFMono(TerminalFont().nsFont, size: 13))
  }

  @Test func anInstalledFixedWidthFamilyIsUsed() {
    let font = TerminalFont(family: "Menlo", size: 15).nsFont

    #expect(font.familyName == "Menlo")
    #expect(font.pointSize == 15)
  }

  @Test(arguments: ["No Such Family", "Helvetica", "Times New Roman", "Apple Color Emoji", ".AppleSystemUIFont"])
  func aFamilyThatCannotDrawATerminalFallsBackToSFMono(family: String) {
    #expect(isSFMono(TerminalFont(family: family, size: 15).nsFont, size: 15))
  }

  @Test(arguments: [(Int.min, 9), (0, 9), (8, 9), (9, 9), (24, 24), (25, 24), (Int.max, 24)])
  func aSizeOutOfRangeIsClamped(saved: Int, drawn: Int) {
    for family in ["", "Menlo"] {
      #expect(TerminalFont(family: family, size: saved).nsFont.pointSize == CGFloat(drawn))
    }
  }

  @Test(arguments: ["Menlo", "Monaco", "Courier New"])
  func aFixedWidthFontIsAccepted(name: String) throws {
    let font = try #require(NSFont(name: name, size: 12))

    #expect(TerminalFont.isFixedWidth(font))
  }

  // Apple Color Emoji has no letters, so no letter's width differs from another's.
  @Test(arguments: ["Helvetica", "Times New Roman", "Apple Color Emoji"])
  func aFontWithoutEqualWidthLettersIsRefused(name: String) throws {
    let font = try #require(NSFont(name: name, size: 12))

    #expect(!TerminalFont.isFixedWidth(font))
  }

  @Test func aFontWithFixedWidthDigitsOnlyIsRefused() {
    #expect(!TerminalFont.isFixedWidth(.monospacedDigitSystemFont(ofSize: 12, weight: .regular)))
  }

  @Test func theListHasFixedWidthFamiliesOnly() {
    let families = TerminalFont.installedFamilies()

    #expect(families.contains("Menlo"))
    #expect(!families.contains("Helvetica"))
    #expect(!families.contains { $0.hasPrefix(".") })
    for family in families {
      guard let font = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: 100) else {
        Issue.record("\(family) has no font")
        continue
      }
      let widths = ["i", "W"].map { ($0 as NSString).size(withAttributes: [.font: font]).width }
      #expect(abs(widths[0] - widths[1]) < 0.1, "\(family) draws i and W at the widths \(widths)")
    }
  }

  // A family that the list offers and `nsFont` refuses would draw SF Mono under the wrong name.
  @Test func everyListedFamilyIsTheOneDrawn() {
    for family in TerminalFont.installedFamilies() {
      #expect(TerminalFont(family: family).nsFont.familyName == family)
    }
  }
}

@MainActor
@Suite struct TerminalFontInAPane {
  let view = PaddedTerminalView(frame: NSRect(x: 0, y: 0, width: 700, height: 400))

  private func selectText() async throws {
    view.terminal.feed(text: "some text")
    await settle { view.terminal.visibleRowsText(0..<1).contains { $0.contains("some text") } }
    view.terminal.selectAll()
    try #require(view.terminal.selectionActive)
  }

  /// SwiftTerm's cell height for a line height of 1.2. A whole number of points is on the pixel grid of every scale.
  private func expectedRowHeight(_ font: NSFont) -> CGFloat {
    let line = CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)
    return (line * 1.2).rounded(.up)
  }

  /// The size of the Claude pane in a 1024 by 700 pt window, with the shell closed and the side panel closed or open.
  @Test(arguments: [(723.0, 85), (482.0, 55)])
  func theDefaultFontGivesThePaneItsGridIn1024Points(width: Double, columns: Int) {
    let pane = PaddedTerminalView(frame: NSRect(x: 0, y: 0, width: width, height: 586))

    #expect(pane.terminal.terminalDimensions.cols == columns)
    #expect(pane.terminal.terminalDimensions.rows == 29)
  }

  @Test func theTerminalDrawsInTheChosenFont() {
    view.font = TerminalFont(family: "Menlo", size: 16)

    #expect(view.terminal.font.familyName == "Menlo")
    #expect(view.terminal.font.pointSize == 16)
  }

  @Test func aLargerSizeLeavesFewerColumnsAndRows() {
    view.font = TerminalFont(size: 13)
    let before = view.terminal.terminalDimensions

    view.font = TerminalFont(size: 20)

    let after = view.terminal.terminalDimensions
    #expect(after.cols < before.cols)
    #expect(after.rows < before.rows)
  }

  // SwiftUI sets the font on each update of the pane, and SwiftTerm's setter drops the selection.
  @Test func settingTheSameFontAgainKeepsTheSelection() async throws {
    view.font = TerminalFont(family: "Menlo", size: 14)
    try await selectText()

    view.font = TerminalFont(family: "Menlo", size: 14)

    #expect(view.terminal.selectionActive)
  }

  // Menlo at 13 points has the cell size of the default font, so tmux gets no size change and sets no mode again.
  @Test(arguments: [TerminalFont(family: "Menlo", size: 13), TerminalFont(size: 20)])
  func aFontChangeKeepsTheModesThatTheProgramSet(font: TerminalFont) async throws {
    func applicationCursor() -> Bool { view.terminal.terminalInputStateSnapshot()?.applicationCursor == true }
    view.terminal.feed(text: "\u{1B}[?1h")
    await settle { applicationCursor() }
    try #require(applicationCursor())

    view.font = font

    #expect(applicationCursor())
  }

  @Test(arguments: [
    TerminalFont(), TerminalFont(size: 9), TerminalFont(size: 24), TerminalFont(family: "Menlo", size: 14),
  ])
  func aRowIsTheFontsLineHeightTimes1Point2(font: TerminalFont) {
    view.font = font

    #expect(view.terminal.rowHeight == expectedRowHeight(font.nsFont))
  }

  @Test(arguments: Mode.allCases)
  func aTerminalWithoutPaddingKeepsTheRowHeightInTheOtherAppearance(mode: Mode) {
    let terminal = ThemedTerminalView(frame: NSRect(x: 0, y: 0, width: 700, height: 400))
    terminal.appearance = mode.appearance
    let before = terminal.rowHeight

    terminal.appearance = mode.other.appearance

    #expect(before == expectedRowHeight(terminal.font))
    #expect(terminal.rowHeight == before)
  }
}

/// A pane in a window, with the font saved in a private defaults suite.
@MainActor
@Suite struct TerminalFontSetting {
  @Test func anOpenPaneStartsInTheSavedFontAndFollowsAChange() async throws {
    let name = "TerminalFontTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set("Menlo", forKey: TerminalFont.familyKey)
    defaults.set(16, forKey: TerminalFont.sizeKey)
    let host = NSHostingView(rootView: TerminalPane(command: ["/bin/cat"]).defaultAppStorage(defaults))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 700, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.close() }
    host.layoutSubtreeIfNeeded()
    let view = try #require(host.firstDescendant(PaddedTerminalView.self))
    defer {
      view.stopMonitor()
      view.terminal.terminate()
    }

    #expect(view.terminal.font.familyName == "Menlo")
    #expect(view.terminal.font.pointSize == 16)

    defaults.set("Monaco", forKey: TerminalFont.familyKey)
    defaults.set(20, forKey: TerminalFont.sizeKey)
    await settle {
      host.layoutSubtreeIfNeeded()
      return view.terminal.font.familyName == "Monaco" && view.terminal.font.pointSize == 20
    }

    #expect(view.terminal.font.familyName == "Monaco")
    #expect(view.terminal.font.pointSize == 20)
  }
}

/// A window that reports `scale` whatever screen it is on. SwiftTerm aligns its cells to the pixels of that scale.
private final class ScaledWindow: NSWindow {
  var scale: CGFloat = 1
  override var backingScaleFactor: CGFloat { scale }
}

/// The pixels of a terminal's rows at `scale`. The bitmap starts transparent, and SwiftTerm leaves the default
/// background to its layer, so only drawn cells have opaque pixels. SwiftTerm fills the space below the last row, so
/// that space is left out.
@MainActor
private struct Drawing {
  let width: Int
  let height: Int
  private let alpha: [UInt8]

  init(_ terminal: TerminalView, scale: CGFloat) throws {
    width = Int((terminal.bounds.width * scale).rounded(.up))
    height = Int(terminal.getOptimalFrameSize().height * scale)
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.scaleBy(x: scale, y: scale)
    context.translateBy(x: 0, y: CGFloat(height) / scale - terminal.bounds.height)
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    // The view's own `draw` paints at any scale. Its layer keeps pixels at the scale of the Mac's screen.
    terminal.draw(terminal.bounds)
    let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    alpha = (0..<width * height).map { bytes[$0 * 4 + 3] }
  }

  /// Whether the pixel is mostly covered. A seam between two cells can hold a faint pixel.
  func hasInk(x: Int, y: Int) -> Bool { alpha[y * width + x] > 127 }

  /// The smallest rectangle that holds every inked pixel, or nil when nothing was drawn.
  var inked: (columns: ClosedRange<Int>, rows: ClosedRange<Int>)? {
    let columns = (0..<width).filter { x in (0..<height).contains { hasInk(x: x, y: $0) } }
    let rows = (0..<height).filter { y in (0..<width).contains { hasInk(x: $0, y: y) } }
    guard let left = columns.first, let right = columns.last, let top = rows.first, let bottom = rows.last else {
      return nil
    }
    return (left...right, top...bottom)
  }
}

@MainActor
@Suite struct TerminalBoxLines {
  static let box = ["┌────────┐", "│        │", "│        │", "│        │", "│        │", "└────────┘"]

  /// SwiftTerm draws from a copy of the screen that only a frame refreshes. A hidden window's display link can stay
  /// silent, so this ends SwiftTerm's pause for hidden windows, which draws a frame at once.
  private func render(_ terminal: TerminalView, scale: CGFloat) async throws -> Drawing {
    var drawing = try Drawing(terminal, scale: scale)
    for _ in 0..<100 where drawing.inked == nil {
      terminal.suspendsRenderingWhenNotVisible = true
      terminal.requestRedraw()
      try await Task.sleep(for: .milliseconds(20))
      terminal.suspendsRenderingWhenNotVisible = false
      drawing = try Drawing(terminal, scale: scale)
    }
    return drawing
  }

  @Test(arguments: [1, 2] as [CGFloat])
  func aBoxHasNoGaps(scale: CGFloat) async throws {
    let view = PaddedTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    let window = ScaledWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.scale = scale
    window.contentView = view
    defer { window.close() }
    let terminal = view.terminal
    terminal.feed(text: Self.box.joined(separator: "\r\n"))
    await settle { terminal.visibleRowsText(0..<Self.box.count).last?.contains("┘") == true }

    let drawing = try await render(terminal, scale: scale)

    let inked = drawing.inked
    let (columns, rows) = try #require(inked, "the terminal drew nothing")
    // The lines run between the middles of the corner cells.
    let cellHeight = try #require(terminal.rowHeight) * scale
    #expect(abs(CGFloat(rows.count) - CGFloat(Self.box.count - 1) * cellHeight) <= 4 * scale)
    let middle = (x: (columns.lowerBound + columns.upperBound) / 2, y: (rows.lowerBound + rows.upperBound) / 2)
    // A failed `#expect` prints every value in it, and the drawing holds each pixel.
    let middleIsInked = drawing.hasInk(x: middle.x, y: middle.y)
    #expect(!middleIsInked)
    for x in [columns.lowerBound, columns.upperBound] {
      let gaps = rows.filter { !drawing.hasInk(x: x, y: $0) }
      #expect(gaps.isEmpty, "the vertical line at \(x) has gaps at \(gaps)")
    }
    for y in [rows.lowerBound, rows.upperBound] {
      let gaps = columns.filter { !drawing.hasInk(x: $0, y: y) }
      #expect(gaps.isEmpty, "the horizontal line at \(y) has gaps at \(gaps)")
    }
  }
}
