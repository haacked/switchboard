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

  /// The font to draw, which is SF Mono when no fixed-width font of the family is installed.
  var nsFont: NSFont {
    let points = CGFloat(min(max(size, Self.sizes.lowerBound), Self.sizes.upperBound))
    if family != Self.systemFamily, let font = Self.regular(family, size: points), Self.isFixedWidth(font) {
      return font
    }
    return .monospacedSystemFont(ofSize: points, weight: .regular)
  }

  /// The installed families that a terminal can use, without SF Mono. Each call reads every installed fixed-width font.
  static func installedFamilies() -> [String] {
    let names = NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask) ?? []
    let families = Set(names.compactMap { NSFont(name: $0, size: 12)?.familyName }.filter { !$0.hasPrefix(".") })
    return families.filter { regular($0, size: 12).map(isFixedWidth) ?? false }
      .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
  }

  private static func regular(_ family: String, size: CGFloat) -> NSFont? {
    NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size)
  }

  /// Whether the font has every printable ASCII character, each with the same advance. SwiftTerm sizes every cell
  /// from the "W".
  static func isFixedWidth(_ font: NSFont) -> Bool {
    let advances = (0x20...0x7E).map { TerminalGlyphFallback.advance(of: $0, in: font) }
    guard let first = advances[0] else { return false }
    return advances.allSatisfy { $0.map { abs($0 - first) < 0.01 } ?? false }
  }
}
