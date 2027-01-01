import Foundation

/// Characters that a card can't show, such as a right-to-left override or a zero-width space.
public enum HiddenText {
  /// A control character isn't one of these, because `sb cards` and the app escape it.
  static let categories: Set<Unicode.GeneralCategory> = [.format, .lineSeparator, .paragraphSeparator]

  /// Whether the text holds a scalar of `categories`.
  public static func isIn(_ text: String) -> Bool {
    text.unicodeScalars.contains { categories.contains($0.properties.generalCategory) }
  }

  /// The most combining marks in a row. More of them can draw over the lines around them.
  static let maxMarks = 4
  private static let markCategories: Set<Unicode.GeneralCategory> = [.nonspacingMark, .spacingMark, .enclosingMark]
  /// The most blank characters in a row on a line, and the most blank lines in a row. More of them can push the text
  /// after them out of the user's view.
  static let maxBlanks = 100
  static let maxBlankLines = 5
  /// How many blank characters a tab counts as.
  private static let tabBlanks = 8

  /// The scalars outside the space separators that fonts draw as nothing: the blank Braille pattern,
  /// the object replacement character, the null notehead, and the blank hieroglyphs.
  private static let blankSymbols: Set<Unicode.Scalar> = [
    "\u{2800}", "\u{FFFC}", "\u{1D159}", "\u{13441}", "\u{13442}",
  ]

  /// How many blank characters the scalar counts as, or 0 when it draws something.
  private static func blanks(_ scalar: Unicode.Scalar) -> Int {
    if scalar == "\t" { return tabBlanks }
    return scalar.properties.generalCategory == .spaceSeparator || blankSymbols.contains(scalar) ? 1 : 0
  }

  static func isBlank(_ text: String) -> Bool { text.unicodeScalars.allSatisfy { $0 == "\n" || blanks($0) > 0 } }

  /// Why a card can't show the text exactly as it is, or nil when it can. It refuses each control character, except a
  /// newline and a tab with `multiline`, each scalar of `categories`, and each one that Unicode lets a font leave out.
  /// It also refuses runs of marks, blank characters, and blank lines that could cover or push away other text.
  static func problem(in text: String, multiline: Bool) -> String? {
    var (line, marks, blankRun, blankLines, lineIsBlank) = (1, 0, 0, 0, true)
    func place() -> String { multiline ? " on line \(line)" : "" }
    for scalar in text.unicodeScalars {
      let category = scalar.properties.generalCategory
      let allowedBreak = multiline && (scalar == "\n" || scalar == "\t")
      if category == .control && !allowedBreak || categories.contains(category)
        || scalar.properties.isDefaultIgnorableCodePoint
      {
        return "holds \(String(format: "U+%04X", scalar.value))\(place()), which the card can't show"
      }
      if scalar == "\n" {
        blankLines = lineIsBlank ? blankLines + 1 : 0
        if blankLines > maxBlankLines { return "has more than \(maxBlankLines) blank lines in a row\(place())" }
        (line, marks, blankRun, lineIsBlank) = (line + 1, 0, 0, true)
        continue
      }
      let isMark = markCategories.contains(category)
      marks = isMark ? marks + 1 : 0
      if marks > maxMarks { return "has more than \(maxMarks) combining marks in a row\(place())" }
      let width = blanks(scalar)
      blankRun = width > 0 ? blankRun + width : 0
      if blankRun > maxBlanks { return "has more than \(maxBlanks) blank characters in a row\(place())" }
      if width == 0 { lineIsBlank = false }
    }
    if lineIsBlank, blankLines + 1 > maxBlankLines {
      return "has more than \(maxBlankLines) blank lines in a row on line \(line)"
    }
    return nil
  }
}
