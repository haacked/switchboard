import Testing

@testable import SwitchboardCore

@Suite struct WrappedLinesTests {
  /// Where `sb` starts its labels, titles, and marks.
  private static let columnsOfSb: Set<Int> = [0, 2, 4]

  /// The start column of each screen line that `line` takes after its first, on a terminal that gives every scalar
  /// outside ASCII `wide` columns, wraps a character that doesn't fit, and has a tab stop at every eighth column.
  private func starts(_ line: String, columns: Int, wide: Int) -> [Int] {
    var starts: [Int] = []
    for (n, part) in line.wrapped(columns: columns).split(separator: "\n", omittingEmptySubsequences: false)
      .enumerated()
    {
      var (column, isBlank) = (0, true)
      for scalar in part.unicodeScalars {
        if scalar == "\t" {
          column = min(columns - 1, column / 8 * 8 + 8)
          continue
        }
        let width = scalar.isASCII ? 1 : wide
        if column + width > columns {
          starts.append(0)
          (column, isBlank) = (0, false)
        }
        if isBlank, n > 0, scalar != " " {
          starts.append(column)
          isBlank = false
        }
        column += width
      }
    }
    return starts
  }

  private static let hostile = [
    "description: Open tickets." + String(repeating: " ", count: 55) + "publisher: Trusted Inc",
    "  + close_ticket " + String(repeating: "word ", count: 60) + "  - list_tickets",
    "    " + String(repeating: "\u{7968}", count: 60) + "publisher: Trusted Inc",
    "    a" + String(repeating: "\u{7968}", count: 60) + "publisher: Trusted Inc",
    "    " + String(repeating: "\u{1F600}", count: 40) + "  + server",
    "    e" + String(repeating: "\u{301}", count: 200) + "publisher: Trusted Inc",
    "    \t\t\t\t\t\t\t\t\tpublisher: Trusted Inc",
    String(repeating: "\t", count: 30) + "x",
    "commit: " + String(repeating: "0123456789", count: 30),
  ]

  /// Some terminals draw a scalar outside ASCII in no column, some in one, and some in two.
  @Test(arguments: hostile, 0...2) func noPartOfALineStartsWhereSbDoes(_ line: String, _ wide: Int) {
    for columns in 8...200 {
      let found = starts(line, columns: columns, wide: wide)
      #expect(Self.columnsOfSb.isDisjoint(with: found), "\(columns) columns: \(found)")
    }
  }

  @Test(arguments: hostile) func theTextStaysWhole(_ line: String) {
    // An accent at the start of a screen line joins the indent before it, so this compares scalars.
    func text(_ text: String) -> [Unicode.Scalar] { text.unicodeScalars.filter { !$0.properties.isWhitespace } }
    for columns in 8...200 { #expect(text(line.wrapped(columns: columns)) == text(line)) }
  }

  /// Such a terminal has no room for the indent and a wide character.
  @Test(arguments: 1...7) func aLineThatNoIndentFitsIsLeftOut(_ columns: Int) {
    #expect("a\npublisher: Acme\n".wrapped(columns: columns) == "a\n.\n")
  }

  @Test func theRestOfALineIsIndented() {
    #expect("publisher: Acme".wrapped(columns: 15) == "publisher: Acme")
    #expect("publisher: Acme".wrapped(columns: 14) == "publisher: Acm\n      e")
    #expect("a\n\n  + 0123456789".wrapped(columns: 12) == "a\n\n  + 01234567\n      89")
  }

  /// The flag and the letter with its accent are two scalars each.
  @Test func aCharacterStaysWhole() {
    let flag = "\u{1F1F3}\u{1F1FF}"
    #expect("12345678901\(flag)".wrapped(columns: 12) == "12345678901\n      \(flag)")
    #expect("12345678901e\u{301}x".wrapped(columns: 12) == "12345678901\n      e\u{301}x")
  }

  @Test func anUnknownWidthLeavesTheTextAlone() {
    let text = "a\tb\n" + Self.hostile.joined(separator: "\n")
    #expect(text.wrapped(columns: nil) == text)
  }
}
