import AppKit
import CoreText

/// The font of the terminal panes, which Settings ▸ Terminal changes. The app saves it in its own defaults and not
/// through sbd, because only the app draws terminals.
struct TerminalFont: Equatable {
  static let familyKey = "terminalFontFamily"
  static let sizeKey = "terminalFontSize"
  /// The saved family that stands for SF Mono. The system lists no family of that name.
  static let systemFamily = ""
  static let systemFamilyName = "SF Mono"
  static let defaultSize = 13
  static let sizes = 9...24
  /// The height of a row as a multiple of the font's own line height.
  static let lineHeight: CGFloat = 1.2

  var family = systemFamily
  var size = defaultSize

  /// The size to draw, which is the nearest size in `sizes`.
  var drawnSize: Int { min(max(size, Self.sizes.lowerBound), Self.sizes.upperBound) }

  /// The font to draw, which is SF Mono when no fixed-width font of the family is installed.
  var nsFont: NSFont {
    let points = CGFloat(drawnSize)
    if family != Self.systemFamily, let font = Self.regular(family, size: points), Self.isFixedWidth(font) {
      return font
    }
    return .monospacedSystemFont(ofSize: points, weight: .regular)
  }

  /// The installed families that a terminal can use, without SF Mono. Fonts such as Hack have a fixed width and do not
  /// declare the fixed-pitch trait, so each call measures the regular font of every installed family. The first call
  /// takes tens of milliseconds, and a later one about 2 ms.
  static func installedFamilies() -> [String] {
    NSFontManager.shared.availableFontFamilies
      .filter { !$0.hasPrefix(".") && (regular($0, size: 12).map(isFixedWidth) ?? false) }
      .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
  }

  private static func regular(_ family: String, size: CGFloat) -> NSFont? {
    NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size)
  }

  /// Whether the font has every printable ASCII character, each with the same advance. SwiftTerm sizes every cell
  /// from the "W". The advances are measured in font units, whatever the size of `font`, so a family gets one answer at
  /// every size. Roboto Mono has glyphs that are 0.08% wider than the others.
  static func isFixedWidth(_ font: NSFont) -> Bool {
    let unscaled = unscaled(font)
    let advances = (0x20...0x7E).map { TerminalGlyphFallback.advance(of: $0, in: unscaled) }
    guard let first = advances[0] else { return false }
    return advances.allSatisfy { $0.map { abs($0 - first) < first * 0.001 } ?? false }
  }

  /// A copy of the font whose advances are in font units. A font with an optical size axis has other glyphs at each
  /// size. The copy has the glyphs of the default size, not those of its own size, which no terminal draws.
  static func unscaled(_ font: NSFont) -> CTFont {
    let opticalSize = CTFontDescriptorCreateWithAttributes([kCTFontOpticalSizeAttribute: defaultSize] as CFDictionary)
    return CTFontCreateCopyWithAttributes(font, CGFloat(CTFontGetUnitsPerEm(font)), nil, opticalSize)
  }
}
