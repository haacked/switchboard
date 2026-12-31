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

  // The system font has an optical size axis: its "A" is 1368 font units wide at 13 pt and 1301 at 2048 pt.
  @Test(arguments: TerminalFont.sizes)
  func theMeasuredGlyphsAreThoseOfTheDefaultSize(size: Int) throws {
    let drawn = NSFont.systemFont(ofSize: CGFloat(TerminalFont.defaultSize))
    let perEm = CGFloat(CTFontGetUnitsPerEm(drawn))
    let scale = perEm / drawn.pointSize
    let ownSize = CTFontCreateCopyWithAttributes(drawn, perEm, nil, nil)
    let measured = TerminalFont.unscaled(.systemFont(ofSize: CGFloat(size)))

    for character in [0x20, 0x41, 0x57, 0x69] as [UInt32] {
      let expected = try #require(TerminalGlyphFallback.advance(of: character, in: drawn)) * scale
      let other = try #require(TerminalGlyphFallback.advance(of: character, in: ownSize))
      let advance = try #require(TerminalGlyphFallback.advance(of: character, in: measured))
      try #require(abs(other - expected) > 10, "the system font no longer changes its advances with the optical size")
      #expect(abs(advance - expected) < 0.5)
    }
  }

  @Test(arguments: [
    ("Menlo", true), ("Courier New", true), ("Helvetica", false), ("Apple Color Emoji", false),
    (".AppleSystemUIFont", false),
  ])
  func theListHasAFamilyOnlyWhenATerminalCanDrawIt(family: String, listed: Bool) {
    #expect(TerminalFont.installedFamilies().contains(family) == listed)
  }

  // Hack and the Meslo fonts are such fonts.
  @Test func theListHasAFixedWidthFamilyThatDoesNotDeclareTheFixedPitchTrait() async throws {
    let font = try UndeclaredFixedWidthFont()
    defer { font.unregister() }
    try font.register()
    let regular = try #require(NSFontManager.shared.font(withFamily: font.family, traits: [], weight: 5, size: 12))
    try #require(!regular.isFixedPitch)
    // AppKit reads the installed families again after the main thread's next turn.
    await settle { NSFontManager.shared.availableFontFamilies.contains(font.family) }

    #expect(TerminalFont.installedFamilies().contains(font.family))
    #expect(TerminalFont(family: font.family).nsFont.familyName == font.family)
  }

  // The 13 pt glyphs decide for every size, and a width may differ from the space's by less than 0.1%.
  @Test func theListHasFixedWidthFamiliesOnly() {
    let families = TerminalFont.installedFamilies()
    let size = CGFloat(TerminalFont.defaultSize)

    #expect(!families.contains { $0.hasPrefix(".") })
    for family in families {
      guard let font = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size) else {
        Issue.record("\(family) has no font")
        continue
      }
      let widths = (0x20...0x7E as ClosedRange<UInt8>).map {
        (String(UnicodeScalar($0)) as NSString).size(withAttributes: [.font: font]).width
      }
      let uneven = widths.filter { abs($0 - widths[0]) >= widths[0] * 0.001 }
      #expect(uneven.isEmpty, "\(family) draws a space \(widths[0]) pt wide and other characters \(uneven) pt wide")
    }
  }

  // A family that the list offers and `nsFont` refuses would draw SF Mono under the wrong name.
  @Test(arguments: TerminalFont.sizes)
  func everyListedFamilyIsTheOneDrawn(size: Int) {
    for family in TerminalFont.installedFamilies() {
      #expect(TerminalFont(family: family, size: size).nsFont.familyName == family)
    }
  }

  // Roboto Mono has glyphs that are one font unit wider than the others, which is 0.08% of the advance. The last font's
  // "A" is wider by exactly the part allowed, and its advances in points are not whole binary fractions.
  @Test(
    arguments: TerminalFont.sizes, [(1229, 1230, 2048, true), (1229, 1231, 2048, false), (1000, 1001, 1001, false)])
  func aFamilyWithOneWiderGlyphGetsOneAnswerAtEverySize(
    size: Int, font: (each: Int, a: Int, perEm: Int, usable: Bool)
  ) async throws {
    let installed = try UndeclaredFixedWidthFont(units: (font.each, font.a, font.perEm))
    defer { installed.unregister() }
    try installed.register()
    await settle { NSFontManager.shared.availableFontFamilies.contains(installed.family) }
    try #require(NSFontManager.shared.availableFontFamilies.contains(installed.family))

    #expect(TerminalFont.installedFamilies().contains(installed.family) == font.usable)
    #expect((TerminalFont(family: installed.family, size: size).nsFont.familyName == installed.family) == font.usable)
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

  /// The Claude pane in a 1024 by 700 pt window, with the shell closed and the side panel closed or open. The sidebar
  /// and the side panel each take their width and a divider of 1 pt.
  @Test(arguments: [(false, 85), (true, 55)])
  func theDefaultFontGivesThePaneItsGridIn1024Points(sidePanel: Bool, columns: Int) {
    let width = 1024 - ContentView.sidebarIdealWidth - 1 - (sidePanel ? SidePanel.width + 1 : 0)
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

  // Menlo and Courier New at 24 points give this pane the same grid with rows of different heights.
  @Test(arguments: [
    (TerminalFont(family: "Menlo", size: 24), TerminalFont(family: "Courier New", size: 24), true),
    (TerminalFont(), TerminalFont(family: "Menlo", size: 13), true), (TerminalFont(), TerminalFont(size: 20), false),
  ])
  func aFontChangeGivesTheProgramTheNewSize(from: TerminalFont, to: TerminalFont, sameGrid: Bool) async throws {
    let pane = PaddedTerminalView(frame: NSRect(x: 0, y: 0, width: 723, height: 586))
    pane.font = from
    pane.terminal.startProcess(executable: "/bin/cat")
    defer { pane.terminal.terminate() }
    await settle { pane.terminal.process.running }
    func sizes(_ size: winsize) -> [UInt16] { [size.ws_row, size.ws_col, size.ws_xpixel, size.ws_ypixel] }
    func programSize() -> [UInt16] {
      var size = winsize()
      _ = ioctl(pane.terminal.process.childfd, TIOCGWINSZ, &size)
      return sizes(size)
    }
    let before = programSize()
    try #require(before == sizes(pane.terminal.getWindowSize()))

    pane.font = to

    let drawn = sizes(pane.terminal.getWindowSize())
    #expect((Array(drawn.prefix(2)) == Array(before.prefix(2))) == sameGrid)
    #expect(programSize() == drawn)
  }

  @Test func aFamilyInstalledAfterThePaneOpenedIsDrawnAtTheNextUpdate() throws {
    let installed = try UndeclaredFixedWidthFont()
    defer { installed.unregister() }
    let saved = TerminalFont(family: installed.family, size: 14)
    view.font = saved
    try #require(view.terminal.font.familyName != installed.family)
    try installed.register()

    view.font = saved

    #expect(view.terminal.font.familyName == installed.family)
    #expect(view.terminal.font.pointSize == 14)
  }

  @Test func aFamilyRemovedAfterThePaneOpenedGivesWayToSFMonoAtTheNextUpdate() async throws {
    let removed = try UndeclaredFixedWidthFont()
    defer { removed.unregister() }
    let saved = TerminalFont(family: removed.family, size: 14)
    try removed.register()
    view.font = saved
    try #require(view.terminal.font.familyName == removed.family)
    removed.unregister()

    // AppKit forgets the family after the main thread's next turn.
    await settle {
      view.font = saved
      return view.terminal.font.familyName != removed.family
    }

    #expect(view.terminal.font == NSFont.monospacedSystemFont(ofSize: 14, weight: .regular))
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
    try await withHostedPane(TerminalPane(command: ["/bin/cat"]).defaultAppStorage(defaults)) { view in
      #expect(view.terminal.font.familyName == "Menlo")
      #expect(view.terminal.font.pointSize == 16)

      defaults.set("Monaco", forKey: TerminalFont.familyKey)
      defaults.set(20, forKey: TerminalFont.sizeKey)
      await settle {
        view.window?.contentView?.layoutSubtreeIfNeeded()
        return view.terminal.font.familyName == "Monaco" && view.terminal.font.pointSize == 20
      }

      #expect(view.terminal.font.familyName == "Monaco")
      #expect(view.terminal.font.pointSize == 20)
    }
  }
}

/// The Terminal tab of Settings, with the font saved in a private defaults suite.
@MainActor
@Suite struct TerminalFontInSettings {
  private func sizeLabels(_ elements: [HostedElement]) -> [String] {
    elements.filter { $0.role == "AXStaticText" }
      .compactMap { $0.object.value(forKey: "accessibilityValue") as? String }.filter { $0.hasSuffix(" pt") }
  }

  @Test(arguments: [(Int.min, 9), (0, 9), (8, 9), (9, 9), (13, 13), (24, 24), (25, 24), (Int.max, 24)])
  func theLabelShowsTheSizeThatTheTerminalsDraw(saved: Int, drawn: Int) throws {
    let name = "TerminalFontTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set(saved, forKey: TerminalFont.sizeKey)
    let settings = HostedView(TerminalSettings().defaultAppStorage(defaults))

    #expect(sizeLabels(settings.elements) == ["\(drawn) pt"])
  }

  // A press at the end of the range saves nothing, so a size out of range stays saved.
  @Test(arguments: [
    (Int.min, true, 10, 10), (2, true, 10, 10), (2, false, 2, 9), (9, false, 9, 9), (9, true, 10, 10),
    (13, true, 14, 14), (13, false, 12, 12), (24, false, 23, 23), (24, true, 24, 24), (25, true, 25, 24),
    (25, false, 23, 23), (Int.max, false, 23, 23),
  ])
  func aPressOfTheStepperStepsFromTheSizeThatTheTerminalsDraw(saved: Int, up: Bool, stepped: Int, drawn: Int)
    async throws
  {
    let name = "TerminalFontTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set(saved, forKey: TerminalFont.sizeKey)
    let settings = HostedView(TerminalSettings().defaultAppStorage(defaults))
    func views(under view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
    let host = try #require(settings.window.contentView)
    let stepper = try #require(views(under: host).lazy.compactMap { $0 as? NSStepper }.first)

    // A click on an arrow changes the stepper's value and then sends its action, unless the value is at that end.
    let value = stepper.doubleValue + (up ? stepper.increment : -stepper.increment)
    if (stepper.minValue...stepper.maxValue).contains(value) {
      stepper.doubleValue = value
      _ = stepper.target?.perform(stepper.action, with: stepper)
    }

    #expect(defaults.integer(forKey: TerminalFont.sizeKey) == stepped)
    await settle { sizeLabels(settings.currentElements()) == ["\(drawn) pt"] }
    #expect(sizeLabels(settings.currentElements()) == ["\(drawn) pt"])
  }

  @Test func theOpenTabFollowsAFontThatIsInstalledAndRemoved() async throws {
    let name = "TerminalFontTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let font = try UndeclaredFixedWidthFont()
    defer { font.unregister() }
    defaults.set(font.family, forKey: TerminalFont.familyKey)
    let settings = HostedView(TerminalSettings().defaultAppStorage(defaults))
    let host = try #require(settings.window.contentView)
    func chosen() -> String? {
      host.layoutSubtreeIfNeeded()
      return HostedView.elements(under: host).first { $0.role == "AXPopUpButton" }?
        .object.value(forKey: "accessibilityValue") as? String
    }
    await settle { chosen() == "\(font.family) (not installed)" }
    try #require(chosen() == "\(font.family) (not installed)")

    try font.register()
    await settle { chosen() == font.family }
    #expect(chosen() == font.family)

    font.unregister()
    await settle { chosen() == "\(font.family) (not installed)" }
    #expect(chosen() == "\(font.family) (not installed)")
  }
}

/// A copy of Courier New under a family name of its own that does not declare the fixed-pitch trait. `register` makes
/// it an installed font of this process only. Courier New has 2048 font units per em, and each letter is 1229 wide.
private struct UndeclaredFixedWidthFont {
  let family: String
  private let file: URL

  /// - Parameter units: The advance of each glyph and of the "A" in font units, and the font units per em. Nil keeps
  ///   Courier New's own.
  init(units: (each: Int, a: Int, perEm: Int)? = nil) throws {
    let name = "Sb" + String((0..<5).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement()! })
    family = "\(name) New"
    var data = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Courier New.ttf"))
    func number(at offset: Int, bytes: Int) -> Int { data[offset..<offset + bytes].reduce(0) { $0 << 8 | Int($1) } }
    func bytes(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).reversed().map { UInt8(value >> (8 * $0) & 0xFF) } }
    var tables: [String: Range<Int>] = [:]
    var records: [String: Int] = [:]
    for record in (0..<number(at: 4, bytes: 2)).map({ 12 + 16 * $0 }) {
      let start = number(at: record + 8, bytes: 4)
      let tag = String(decoding: data[record..<record + 4], as: UTF8.self)
      tables[tag] = start..<start + number(at: record + 12, bytes: 4)
      records[tag] = record
    }
    let post = try #require(tables["post"])
    let names = try #require(tables["name"])
    // The `post` table's isFixedPitch field is what declares the trait.
    data.replaceSubrange(post.lowerBound + 12..<post.lowerBound + 16, with: [0, 0, 0, 0])
    // The name table holds each name in ASCII and in UTF-16.
    func utf16(_ text: String) -> [UInt8] { text.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] } }
    for (old, new) in [(Array("Courier".utf8), Array(name.utf8)), (utf16("Courier"), utf16(name))] {
      for start in names.lowerBound...names.upperBound - old.count
      where data[start..<start + old.count].elementsEqual(old) {
        data.replaceSubrange(start..<start + old.count, with: new)
      }
    }
    if let units {
      let head = try #require(tables["head"])
      let hhea = try #require(tables["hhea"])
      let hmtx = try #require(tables["hmtx"])
      let maxp = try #require(tables["maxp"])
      let record = try #require(records["hmtx"])
      let glyphs = number(at: maxp.lowerBound + 4, bytes: 2)
      // The `hmtx` table holds an advance for each of the first glyphs only, and the last one stands for the rest.
      let advances = number(at: hhea.lowerBound + 34, bytes: 2)
      var character = UniChar(0x41)
      var wide = CGGlyph()
      let original = try #require(NSFont(name: "Courier New", size: 12))
      try #require(CTFontGetGlyphsForCharacters(original, &character, &wide, 1))
      var table: [UInt8] = []
      for glyph in 0..<glyphs {
        let bearing =
          hmtx.lowerBound + (glyph < advances ? 4 * glyph + 2 : 4 * advances + 2 * (glyph - advances))
        table += bytes(glyph == Int(wide) ? units.a : units.each, 2) + data[bearing..<bearing + 2]
      }
      // A table starts at a multiple of 4 bytes. The new table goes at the end, with an advance for every glyph.
      data.append(contentsOf: [UInt8](repeating: 0, count: (4 - data.count % 4) % 4))
      data.replaceSubrange(record + 8..<record + 16, with: bytes(data.count, 4) + bytes(table.count, 4))
      data.replaceSubrange(hhea.lowerBound + 34..<hhea.lowerBound + 36, with: bytes(glyphs, 2))
      data.replaceSubrange(head.lowerBound + 18..<head.lowerBound + 20, with: bytes(units.perEm, 2))
      data.append(contentsOf: table)
    }
    file = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).ttf")
    try data.write(to: file)
  }

  func register() throws {
    try #require(CTFontManagerRegisterFontsForURL(file as CFURL, .process, nil))
  }

  func unregister() {
    CTFontManagerUnregisterFontsForURL(file as CFURL, .process, nil)
    try? FileManager.default.removeItem(at: file)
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
