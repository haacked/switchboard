import Foundation

/// A block quote or a code block in a message's Markdown.
public struct SourceBlock: Equatable, Sendable {
  public enum Kind: Sendable { case quote, code }
  public var kind: Kind
  /// A code block's content, or a quote's Markdown without one level of `>`.
  public var text: String
  /// The language of a code block's fence, or nil for a quote and for a code block that names none.
  public var language: String?
  /// A quote's blocks and alert, as `MarkdownBlock.parse` reads them in the message. `blocks` is nil for a code
  /// block, and for a quote that the parser's depth limit turns into text in whole or in part.
  public var blocks: [MarkdownBlock]?
  public var alert: MarkdownBlock.AlertKind?
}

/// A block quote or code block that Claude Code drew on the terminal screen.
public struct TerminalBlock: Equatable, Sendable {
  public enum Copy: Equatable, Sendable {
    /// A code block's content, or the screen's text of a quote that no one transcript parse stands for. It copies
    /// exactly. Claude Code has already rendered the screen's text, so parsing it as Markdown would drop
    /// characters such as `__`.
    case text(String)
    /// The blocks and alert that every transcript quote with the screen quote's text has. They copy as rich text.
    case quote([MarkdownBlock], alert: MarkdownBlock.AlertKind?)
  }

  public var kind: SourceBlock.Kind
  /// Visible rows, 0 being the top of the screen.
  public var rows: ClosedRange<Int>
  public var copy: Copy
  /// Whether `copy` holds the source of the one Mermaid diagram that the rows can show.
  public var isMermaid: Bool

  public init(kind: SourceBlock.Kind, rows: ClosedRange<Int>, copy: Copy, isMermaid: Bool = false) {
    self.kind = kind
    self.rows = rows
    self.copy = copy
    self.isMermaid = isMermaid
  }
}

/// The quotes and code blocks of a session's recent assistant messages, with the keys that matching compares.
/// Building it parses the messages, so a caller that matches many screens builds it once per transcript read.
public struct BlockSources: Equatable, Sendable {
  struct Keyed: Equatable, Sendable {
    var block: SourceBlock
    var key: String
  }
  /// A code block without its white space.
  struct Code: Equatable, Sendable {
    var block: SourceBlock
    var key: [Character]
    /// Where each source line that has text starts in `key`, in order. The first is 0.
    var lineStarts: [Int]
    /// The row that Claude Code draws above the code when its highlighter doesn't know the language. Empty when the
    /// fence names no language.
    var label: [Character]

    /// The other properties come from `block`.
    static func == (a: Self, b: Self) -> Bool { a.block == b.block }

    init?(_ block: SourceBlock) {
      self.block = block
      label = Array(ClaudeScreen.squeezed(block.language ?? ""))
      key = []
      lineStarts = []
      for line in block.text.split(whereSeparator: \.isNewline) {
        let line = ClaudeScreen.squeezed(String(line))
        guard !line.isEmpty else { continue }
        lineStarts.append(key.count)
        key += line
      }
      if key.isEmpty { return nil }
    }
  }
  var quotes: [Keyed]
  var codes: [Code]

  /// `messages` are assistant message texts, newest first.
  public init(messages: [String]) {
    var quotes: [Keyed] = []
    var codes: [Code] = []
    for block in messages.flatMap(MarkdownBlock.sourceBlocks) {
      switch block.kind {
      case .quote:
        quotes.append(Keyed(block: block, key: TerminalBlocks.quoteKey(block.text)))
      case .code:
        if let code = Code(block) { codes.append(code) }
      }
    }
    self.quotes = quotes
    self.codes = codes
  }
}

/// Finds the block quotes and code blocks on a Claude Code screen, and the Markdown each came from.
///
/// Claude Code draws a quote as rows that start with `▎` after the message's margin, and hard-wraps every
/// paragraph to the pane's width. It draws a fenced code block as colored text with no frame, so only the
/// transcript can show where a code block is. A row with the fence's language comes first when the highlighter doesn't
/// know the language, as with Mermaid. Claude Code 2.1.358 cuts a code line at the pane's width and ends it with `…`.
/// Version 2.1.322 wraps it.
public enum TerminalBlocks {
  /// A match shows at least this many compared characters when the screen's edge cuts the block, or when a row of a
  /// code block ends in the `…` that hides the rest of its line.
  static let minimumPartial = 12

  /// The blocks on the screen, ordered by their first row. `messages` are assistant message texts, newest first.
  static func find(rows: [String], messages: [String]) -> [TerminalBlock] {
    find(rows: rows, sources: BlockSources(messages: messages))
  }

  /// The blocks on the screen, ordered by their first row.
  public static func find(rows: [String], sources: BlockSources) -> [TerminalBlock] {
    let rows = screenRows(rows)
    var taken = Array(repeating: false, count: rows.count)
    var found: [TerminalBlock] = []

    for run in quoteRuns(rows) {
      let quoteRows = Array(rows[run])
      let key = quoteKey(quoteRows.map(afterBar).joined(separator: " "))
      guard !key.isEmpty else { continue }
      let matches = matchQuote(key, run: run, lastRow: rows.count - 1, quotes: sources.quotes)
      found.append(
        TerminalBlock(kind: .quote, rows: run, copy: richCopy(matches) ?? .text(screenQuoteText(quoteRows))))
      for row in run { taken[row] = true }
    }

    let keys = rows.map { Array(ClaudeScreen.squeezed($0)) }
    var start = 0
    while start < rows.count {
      if let match = matchCode(at: start, keys: keys, taken: taken, codes: sources.codes) {
        found.append(match)
        start = match.rows.upperBound + 1
      } else {
        start += 1
      }
    }
    return found.sorted { $0.rows.lowerBound < $1.rows.lowerBound }
  }

  /// The copy text of a screen quote that has no rich copy. `rows` are the quote's rows as the screen shows them.
  static func screenQuoteText(_ rows: [String]) -> String {
    var paragraphs: [String] = []
    var current: String?
    for row in rows {
      let body = afterBar(row)
      let trimmed = body.drop { $0 == " " }
      if trimmed.isEmpty {
        if let paragraph = current { paragraphs.append(paragraph) }
        current = nil
      } else if let paragraph = current {
        current = paragraph + (startsWithListMarker(trimmed) ? "\n" + body : " " + trimmed)
      } else {
        current = body
      }
    }
    if let paragraph = current { paragraphs.append(paragraph) }
    return paragraphs.joined(separator: "\n\n")
  }

  /// The rows without tmux's copy-mode position marker, `[n/m]` at the end of row 0, and without the `⏺` that
  /// starts a message's first row.
  static func screenRows(_ rows: [String]) -> [String] {
    rows.enumerated().map { index, row in
      var row = row
      if index == 0, let marker = row.range(of: #"\s*\[\d+/\d+\]\s*$"#, options: .regularExpression) {
        row.removeSubrange(marker)
      }
      if row.first == "⏺" { row = " " + row.dropFirst() }
      return row
    }
  }

  /// Runs of rows whose first character other than a space is `▎`, at the same column. A quote nested in a list
  /// item has its bar further right than a quote beside it.
  static func quoteRuns(_ rows: [String]) -> [ClosedRange<Int>] {
    var runs: [ClosedRange<Int>] = []
    var current: (start: Int, column: Int)?
    for (index, row) in rows.enumerated() {
      let column = barColumn(row)
      if let open = current, open.column != column {
        runs.append(open.start...(index - 1))
        current = nil
      }
      if current == nil, let column { current = (index, column) }
    }
    if let open = current { runs.append(open.start...(rows.count - 1)) }
    return runs
  }

  /// The column of the row's `▎`, or nil when another character comes first after the row's leading spaces.
  static func barColumn(_ row: String) -> Int? {
    row.firstIndex { $0 != " " }.flatMap { row[$0] == "▎" ? row.distance(from: row.startIndex, to: $0) : nil }
  }

  /// A quote row's text after the bar and the one space that follows it, without trailing spaces.
  static func afterBar(_ row: String) -> String {
    guard let bar = row.firstIndex(of: "▎") else { return row }
    var body = row[row.index(after: bar)...]
    if body.first == " " { body = body.dropFirst() }
    return String(body.reversed().drop(while: \.isWhitespace).reversed())
  }

  private static func startsWithListMarker(_ text: Substring) -> Bool {
    text.range(of: #"^([-*•]|\d+[.)]) "#, options: .regularExpression) != nil
  }

  /// The letters and digits of a quote, lowercased, with each Markdown link reduced to its text. Claude Code drops
  /// the Markdown markup and a link's URL when it draws a quote, and wraps the text anywhere.
  static func quoteKey(_ text: String) -> String {
    let linkless = text.replacingOccurrences(of: markdownLink, with: "$1", options: .regularExpression)
    return String(linkless.lowercased().filter { $0.isLetter || $0.isNumber })
  }

  /// The URLs that `quoteKey` leaves out.
  static func linkURLs(_ text: String) -> [Substring] {
    guard let link = try? NSRegularExpression(pattern: markdownLink) else { return [] }
    return link.matches(in: text, range: NSRange(text.startIndex..., in: text))
      .compactMap { Range($0.range(at: 2), in: text).map { text[$0] } }
  }

  /// Group 1 is the link's text, and group 2 is its URL.
  static let markdownLink = #"\[([^\]]*)\]\(([^)]*)\)"#

  /// Every transcript quote that the screen quote can show. Whole matches in any message win over parts cut by the
  /// screen's edge. Several quotes can match, because the key leaves out a quote's markup and its place in the
  /// message.
  private static func matchQuote(
    _ key: String, run: ClosedRange<Int>, lastRow: Int, quotes: [BlockSources.Keyed]
  ) -> [SourceBlock] {
    let whole = quotes.filter { $0.key == key }
    guard whole.isEmpty, key.count >= minimumPartial else { return whole.map(\.block) }
    return quotes.filter { quote in
      (run.lowerBound == 0 && quote.key.hasSuffix(key)) || (run.upperBound == lastRow && quote.key.hasPrefix(key))
    }.map(\.block)
  }

  /// The rich copy of a screen quote whose transcript matches are `matches`, or nil when the screen's text is the
  /// copy. Nothing on the screen says which match the quote shows, so the copy is rich only when every match has
  /// parsed blocks that write the same HTML and plain text, and that text is not empty.
  private static func richCopy(_ matches: [SourceBlock]) -> TerminalBlock.Copy? {
    guard let first = matches.first, let blocks = first.blocks else { return nil }
    let source = MarkdownCopy.Source.quote(blocks, alert: first.alert)
    let html = MarkdownCopy.html(source)
    let plain = MarkdownCopy.plainText(source)
    // String equality calls two link destinations equal when their percent-encoded URLs differ, so the copies are
    // compared by Unicode scalars.
    let agree = matches.dropFirst().allSatisfy { match in
      guard let blocks = match.blocks else { return false }
      let other = MarkdownCopy.Source.quote(blocks, alert: match.alert)
      return MarkdownCopy.html(other).unicodeScalars.elementsEqual(html.unicodeScalars)
        && MarkdownCopy.plainText(other).unicodeScalars.elementsEqual(plain.unicodeScalars)
    }
    guard agree, !plain.isEmpty else { return nil }
    return .quote(blocks, alert: first.alert)
  }

  /// Rows that can show `code`.
  private struct CodeMatch {
    var code: SourceBlock
    var rows: ClosedRange<Int>
    /// Whether the rows show the block's first and last line.
    var whole: Bool
    /// Whether a row ends in the `…` that stands for the rest of its line.
    var cut: Bool
  }

  /// The code block whose text the rows from `start` show. A whole block has a blank row or the screen's edge
  /// above and below it, because Claude Code puts a blank line around a fenced block. A block cut by the top of
  /// the screen starts at row 0 and shows the block's end. A block cut by the bottom ends at the last row and
  /// shows the block's start.
  ///
  /// Different blocks can match the same rows. A `…` can hide the part that differs, and then nothing matches. When
  /// the screen's edge hides it, the copy is a block that shows whole, or else the newest one, and `isMermaid` is false
  /// because the drawn diagram could be another one than the screen shows.
  private static func matchCode(
    at start: Int, keys: [[Character]], taken: [Bool], codes: [BlockSources.Code]
  ) -> TerminalBlock? {
    guard !taken[start], !keys[start].isEmpty, start == 0 || keys[start - 1].isEmpty else { return nil }
    let candidates = codes.flatMap { codeMatches($0, at: start, keys: keys, taken: taken) }
    // A longer block that starts with a shorter block's text is the one the rows show.
    let wholes = candidates.filter(\.whole)
    let pool = wholes.isEmpty ? candidates : wholes
    guard let best = pool.max(by: { $0.rows.count < $1.rows.count }) else { return nil }
    // The screen's edge can cut a longer block just where a whole shorter one ends, so every candidate that covers the
    // rows counts here.
    let fits = candidates.filter { $0.rows.count >= best.rows.count }
    // String equality calls two spellings of a letter equal, and Mermaid can draw them differently.
    let agree = fits.allSatisfy { $0.code.text.unicodeScalars.elementsEqual(best.code.text.unicodeScalars) }
    guard agree || !fits.contains(where: \.cut) else { return nil }
    return TerminalBlock(
      kind: .code, rows: best.rows, copy: .text(best.code.text),
      isMermaid: agree && fits.contains { MarkdownBlock.isMermaid($0.code.language) })
  }

  /// The matches of `code` whose first row is `start`, which shows its label or its code. Only rows from the top of the
  /// screen can show a block's end without its start.
  private static func codeMatches(
    _ code: BlockSources.Code, at start: Int, keys: [[Character]], taken: [Bool]
  ) -> [CodeMatch] {
    var origins: Set<Int> = [0]
    if start == 0 {
      // Rows that wrap can start inside a source line. Then they show all of the block's last characters.
      origins.formUnion(code.lineStarts)
      var shown = 0
      for row in keys.indices {
        shown += keys[row].count
        if taken[row] || shown >= code.key.count { break }
        if !keys[row].isEmpty { origins.insert(code.key.count - shown) }
      }
    }
    var matches = origins.compactMap { walk(code, from: $0, at: start, keys: keys, taken: taken) }
    if start + 1 < keys.count, keys[start] == code.label,
      var match = walk(code, from: 0, at: start + 1, keys: keys, taken: taken)
    {
      match.rows = start...match.rows.upperBound
      matches.append(match)
    }
    return matches
  }

  /// The match of `code` whose text from `origin` on starts at the row `start`, or nil when the rows show other text.
  private static func walk(
    _ code: BlockSources.Code, from origin: Int, at start: Int, keys: [[Character]], taken: [Bool]
  ) -> CodeMatch? {
    let last = keys.count - 1
    var position = origin
    var compared = 0
    var cut = false
    for row in start...last {
      if taken[row] { return nil }
      if !keys[row].isEmpty {
        let next = row < last ? keys[row + 1] : nil
        guard let step = advance(code, from: position, over: keys[row], next: next) else { return nil }
        position = step.position
        compared += step.compared
        cut = cut || step.cut
      }
      let atEnd = position == code.key.count
      guard atEnd || row == last else { continue }
      let whole = atEnd && origin == 0
      // The block's end needs a blank row below it, and rows that miss the start can't also miss the end.
      guard row == last || keys[row + 1].isEmpty, atEnd || origin == 0 else { return nil }
      guard whole && !cut || compared >= minimumPartial else { return nil }
      return CodeMatch(code: code.block, rows: start...row, whole: whole, cut: cut)
    }
    return nil
  }

  /// Where `code` continues after a row that shows its text from `position` on, or nil when the row shows other text.
  /// A row that ends in `…` shows the start of one source line and hides the rest of it, unless the line itself has that
  /// `…`. `next` is the row below, or nil at the bottom of the screen.
  private static func advance(
    _ code: BlockSources.Code, from position: Int, over row: [Character], next: [Character]?
  ) -> (position: Int, compared: Int, cut: Bool)? {
    let rest = code.key[position...]
    let literal: (position: Int, compared: Int, cut: Bool)? =
      rest.starts(with: row) ? (position + row.count, row.count, false) : nil
    guard row.last == "…", code.lineStarts.contains(position) else { return literal }
    let end = code.lineStarts.first { $0 > position } ?? code.key.count
    if let literal {
      // A cut can fall on a `…` of the source line. The next row then doesn't continue that line.
      let continues = next.map { !$0.isEmpty && code.key[literal.position...].starts(with: $0) } ?? true
      if literal.position >= end || continues { return literal }
    }
    // Claude Code can end a row with two `…` when a wide character meets the pane's edge.
    let shown = row.reversed().drop { $0 == "…" }.reversed()
    guard !shown.isEmpty, position + shown.count < end, rest.starts(with: shown) else {
      return nil
    }
    return (end, shown.count, true)
  }
}
