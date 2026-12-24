extension String {
  /// Past columns 0, 2, and 4, where `sb` starts its labels, titles, marks, and the text after a mark.
  private static let wrapIndent = 6
  /// The narrowest terminal that shows a long line. The indent and a wide character need this much.
  public static let minWrapColumns = wrapIndent + 2

  /// The text with every line broken before the terminal would wrap it. The rest of a broken line is indented past
  /// every column where `sb` starts something of its own, so no part of a line looks like a line of `sb`. On a terminal
  /// narrower than `minWrapColumns`, a dot stands for a line that doesn't fit. A window that gets narrower later can
  /// still wrap the lines. The text must be `printable` or `printableLines`. Without `columns` it stays as it is.
  public func wrapped(columns: Int?) -> String {
    guard let columns else { return self }
    return split(separator: "\n", omittingEmptySubsequences: false)
      .map { Self.wrapped($0.replacing("\t", with: "    "), columns: columns) }.joined(separator: "\n")
  }

  private static func wrapped(_ line: Substring, columns: Int) -> String {
    guard line.columnsAtMost > columns else { return String(line) }
    guard columns >= minWrapColumns else { return "." }
    var result = ""
    var used = 0
    func append(_ piece: String) {
      let width = piece.columnsAtMost
      if used + width > columns {
        result += "\n" + String(repeating: " ", count: wrapIndent)
        used = wrapIndent
      }
      result += piece
      used += width
    }
    for character in line.map(String.init) {
      if character.columnsAtMost <= columns - wrapIndent {
        append(character)
      } else {
        // A letter can have any number of accents, each of which counts.
        character.unicodeScalars.forEach { append(String($0)) }
      }
    }
    return result
  }
}

extension StringProtocol {
  /// The most columns that a terminal can use for the text. Terminals disagree about emoji, accents, and some symbols,
  /// but none uses more than two columns for a scalar.
  fileprivate var columnsAtMost: Int { unicodeScalars.reduce(0) { $0 + ($1.isASCII ? 1 : 2) } }
}
