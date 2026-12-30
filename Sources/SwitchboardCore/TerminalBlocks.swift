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
  /// A code block's lines in its message, counted from 0, with the lines of its fence. Nil for a quote.
  public var lines: ClosedRange<Int>?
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
  /// Whether `copy` holds the source of the one Mermaid diagram that the rows can show, one source line on each row.
  public var isMermaid: Bool
  /// Whether the rows show a code block's language row and then each of its lines on a row of its own, none cut with
  /// `…`.
  public var isWhole: Bool
  public var place: Place

  /// Whether the screen shows a whole code block where its message has it.
  public enum Place: Equatable, Sendable {
    /// The rows hold the label and the lines character for character, the nearest text above the block ends the message's text before the
    /// fence, and the nearest text below starts the message's text after it. A message that starts or ends at the
    /// fence shows that on the screen.
    case fits
    /// A row has other characters or another indentation than its line, or the text around the block is not the message's. The rows can
    /// show a newer block that the transcript lacks.
    case differs
    /// The block is not whole, or the screen's edge hides the text above or below it.
    case unseen
  }

  public init(
    kind: SourceBlock.Kind, rows: ClosedRange<Int>, copy: Copy, isMermaid: Bool = false, isWhole: Bool = false,
    place: Place = .unseen
  ) {
    self.kind = kind
    self.rows = rows
    self.copy = copy
    self.isMermaid = isMermaid
    self.isWhole = isWhole
    self.place = place
  }
}

/// The quotes and code blocks of a session's recent assistant messages, with the keys that matching compares.
/// Building it parses the messages, so a caller that matches many screens builds it once per transcript read.
public struct BlockSources: Equatable, Sendable {
  struct Keyed: Equatable, Sendable {
    var block: SourceBlock
    var key: String
  }
  /// The letters and digits of a message's text, as `quoteKey` gives them.
  struct Prose: Equatable, Sendable {
    var key: [Character] = []
    /// The places in `key` where the text has another character, such as a space.
    private var breaks: Set<Int> = []

    init() {}

    init(_ text: String) {
      for character in TerminalBlocks.linkless(text).lowercased() {
        if TerminalBlocks.isKept(character) { key.append(character) } else { breaks.insert(key.count) }
      }
    }

    /// Whether the text starts with `row`, and not in the middle of a word. The edge `B --> C` has the key of a text that
    /// starts with `B connects`, up to its first letters.
    func starts(with row: String) -> Bool { key.starts(with: row) && canBreak(at: row.count, after: row) }

    func ends(with row: String) -> Bool {
      key.reversed().starts(with: row.reversed()) && canBreak(at: key.count - row.count, after: row)
    }

    /// Whether `row` can end or start at `place`. A pane wraps a word that is longer than its width, such as a URL, and
    /// text of a script without letter case, such as Chinese, between any two characters.
    private func canBreak(at place: Int, after row: String) -> Bool {
      func isPartOfWord(_ character: Character) -> Bool { character.isCased || character.isNumber }
      return row.count >= TerminalBlocks.minimumPartial || place == 0 || place == key.count || breaks.contains(place)
        || !isPartOfWord(key[place - 1]) || !isPartOfWord(key[place])
    }
  }
  /// A code block without its white space.
  struct Code: Equatable, Sendable {
    var block: SourceBlock
    /// The lines from the first to the last one that has text.
    var lines: [Line] = []
    /// The text of all the lines.
    var key: [Character]
    /// Where each of `lines` ends in `key`.
    var lineEnds: [Int] = []
    /// The row that Claude Code draws above the code when its highlighter doesn't know the language. Empty when the
    /// fence names no language.
    var label: [Character]
    /// How many blank lines the code starts with.
    var leadingBlanks = 0
    /// The message's text before and after the fence.
    var before = Prose()
    var after = Prose()
    /// `after` without the language of a fence that follows directly. Claude Code draws no language row for a
    /// language that its highlighter knows.
    var afterUnlabelled = Prose()

    /// `afterUnlabelled` and the other properties come from these.
    static func == (a: Self, b: Self) -> Bool { a.block == b.block && a.before == b.before && a.after == b.after }

    /// `message` holds the lines of the block's message.
    init?(_ block: SourceBlock, in message: [Substring] = []) {
      self.block = block
      if let fence = block.lines, fence.upperBound < message.count {
        before = Prose(message[..<fence.lowerBound].joined(separator: "\n"))
        var below = message[(fence.upperBound + 1)...].drop { $0.allSatisfy(\.isWhitespace) }
        after = Prose(below.joined(separator: "\n"))
        let next = below.first?.drop(while: \.isWhitespace) ?? ""
        if next.hasPrefix("```") || next.hasPrefix("~~~") { below = below.dropFirst() }
        afterUnlabelled = Prose(below.joined(separator: "\n"))
      }
      label = Array(ClaudeScreen.squeezed(block.language ?? ""))
      // Only these characters end a line of a fence. A row can show a line that holds another line separator.
      let all = block.text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }
      func hasText(_ line: Substring) -> Bool { line.contains { !$0.isWhitespace } }
      guard let first = all.firstIndex(where: hasText), let last = all.lastIndex(where: hasText) else { return nil }
      leadingBlanks = first
      lines = all[first...last].map(Line.init)
      key = lines.flatMap(\.key)
      for line in lines {
        lineEnds.append((lineEnds.last ?? 0) + line.key.count)
      }
    }
  }
  /// A line of a code block without its white space.
  struct Line: Equatable, Sendable {
    /// Empty for a blank line.
    var key: [Character] = []
    var endsInWhiteSpace: Bool
    /// The line without the white space at its end.
    var text: String

    init(_ text: Substring) {
      key = Array(ClaudeScreen.squeezed(String(text)))
      endsInWhiteSpace = text.last?.isWhitespace == true
      self.text = TerminalBlocks.trimmedEnd(text)
    }
  }
  var quotes: [Keyed]
  var codes: [Code]

  /// `messages` are assistant message texts, newest first.
  public init(messages: [String]) {
    var quotes: [Keyed] = []
    var codes: [Code] = []
    for message in messages {
      let lines = MarkdownBlock.sourceLines(message)
      for block in MarkdownBlock.sourceBlocks(in: message) {
        switch block.kind {
        case .quote:
          quotes.append(Keyed(block: block, key: TerminalBlocks.quoteKey(block.text)))
        case .code:
          if let code = Code(block, in: lines) { codes.append(code) }
        }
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
/// know the language, as with Mermaid. In fullscreen, Claude Code 2.1.358 cuts a code line at the pane's width and ends
/// it with `…`. Older versions wrap it, as does `CLAUDE_CODE_HORIZONTAL_SCROLL=0`.
public enum TerminalBlocks {
  /// A match shows at least this many compared characters when the screen's edge cuts the block, or when a row of a
  /// code block ends in the `…` that hides the rest of its line.
  static let minimumPartial = 12
  private static let maximumCompared = 20_000

  /// The blocks on the screen, ordered by their first row. `messages` are assistant message texts, newest first.
  static func find(rows: [String], messages: [String]) -> [TerminalBlock] {
    find(rows: rows, sources: BlockSources(messages: messages))
  }

  /// The blocks on the screen, ordered by their first row.
  public static func find(rows shown: [String], sources: BlockSources) -> [TerminalBlock] {
    let rows = screenRows(shown)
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

    let screen = Screen(rows, shown: shown, taken: taken)
    var start = 0
    while start < rows.count {
      if let match = matchCode(at: start, screen: screen, codes: sources.codes) {
        if let block = match.block { found.append(block) }
        start = match.rows.upperBound + 1
      } else {
        start += 1
      }
    }
    return found.sorted { $0.rows.lowerBound < $1.rows.lowerBound }
  }

  /// The text of each Mermaid block that `rows` show and that the transcript can lack: one that none of `blocks`
  /// starts at, and one whose block is not in its message's place. The text goes from the language row down to the
  /// row above the next one that starts at column 0, where the block's message ends, without the blank rows at its end.
  /// A blank row can be a blank line of the block, so the rows below it count.
  public static func unknownMermaid(rows shown: [String], blocks: [TerminalBlock]) -> [[String]] {
    let known = Set(blocks.filter { $0.place != .differs }.map(\.rows.lowerBound))
    let rows = screenRows(shown).map(trimmedEnd)
    let ends = shown.indices.filter { startsAtColumnZero(shown[$0]) }
    return rows.indices.filter { MarkdownBlock.isMermaid(ClaudeScreen.squeezed(rows[$0])) && !known.contains($0) }.map {
      label in
      let end = ends.first { $0 > label } ?? rows.count
      let text = rows[label..<end]
      return Array(text.prefix((text.lastIndex { !$0.isEmpty } ?? label) - label + 1))
    }
  }

  /// Starts a message's first row, at column 0. Claude Code draws `⏺` on a Mac and `●` on another system.
  private static func startsMessage(_ row: String) -> Bool { row.first == "⏺" || row.first == "●" }

  /// Claude Code indents every row of a message but the first, which starts with a marker. A prompt, a spinner, and a rule
  /// of the prompt box start at column 0 too.
  private static func startsAtColumnZero(_ row: String) -> Bool { row.first.map { !$0.isWhitespace } ?? false }

  /// Whether `rows` show an open dialog, or a dashed rule, which a permission dialog draws around the command or the
  /// change that it asks about.
  public static func showsDialog(rows: [String]) -> Bool {
    let rows = screenRows(rows)
    return rows.contains { $0.hasPrefix("╌") && ClaudeScreen.isDashedRule(trimmedEnd($0)) }
      || ClaudeScreen.dialog(rows.joined(separator: "\n")) != nil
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

  /// The rows without tmux's copy-mode position marker, `[n/m]` at the end of row 0, and without the marker that
  /// starts a message's first row.
  static func screenRows(_ rows: [String]) -> [String] {
    rows.enumerated().map { index, row in
      var row = row
      if index == 0, let marker = row.range(of: positionMarker, options: .regularExpression) {
        row.removeSubrange(marker)
      }
      if startsMessage(row) { row = " " + row.dropFirst() }
      return row
    }
  }

  private static let positionMarker = #"\s*\[\d+/\d+\]\s*$"#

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
    return trimmedEnd(body)
  }

  static func trimmedEnd(_ text: some StringProtocol) -> String {
    String(text.reversed().drop(while: \.isWhitespace).reversed())
  }

  private static func startsWithListMarker(_ text: Substring) -> Bool {
    text.range(of: #"^([-*•]|\d+[.)]) "#, options: .regularExpression) != nil
  }

  /// The letters and digits of a quote, lowercased, with each Markdown link reduced to its text. Claude Code drops
  /// the Markdown markup and a link's URL when it draws a quote, and wraps the text anywhere.
  static func quoteKey(_ text: String) -> String {
    String(linkless(text).lowercased().filter(isKept))
  }

  static func linkless(_ text: String) -> String {
    text.replacingOccurrences(of: markdownLink, with: "$1", options: .regularExpression)
  }

  /// Whether `quoteKey` keeps the character.
  static func isKept(_ character: Character) -> Bool { character.isLetter || character.isNumber }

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

  /// The rows of a screen, as matching code blocks reads them.
  private struct Screen {
    /// The rows without white space.
    var keys: [[Character]]
    /// The rows that show a quote.
    var taken: [Bool]
    /// The rows without the white space at their end.
    var texts: [String]
    /// The rows as the terminal shows them.
    var shown: [String]
    /// Whether tmux draws its copy-mode position over the end of row 0.
    var hasPositionMarker: Bool
    var last: Int { keys.count - 1 }

    /// `rows` are `screenRows(shown)`.
    init(_ rows: [String], shown: [String], taken: [Bool]) {
      keys = rows.map { Array(ClaudeScreen.squeezed($0)) }
      texts = rows.map { TerminalBlocks.trimmedEnd($0) }
      self.shown = shown
      hasPositionMarker = shown.first?.range(of: positionMarker, options: .regularExpression) != nil
      self.taken = taken
    }

    /// Whether a block that ends at `row` has a blank row or the screen's edge below it.
    func canEnd(at row: Int) -> Bool { !keys[row].isEmpty && (row == last || keys[row + 1].isEmpty) }
  }

  /// Rows that can show `code`.
  private struct CodeMatch {
    var code: SourceBlock
    var rows: ClosedRange<Int>
    /// Whether the rows show the block's first and last line.
    var whole: Bool
    /// Whether a row ends in the `…` that stands for the rest of its line.
    var cut: Bool
    /// Whether the rows show enough of the block to pick it: all of it without a cut row, or `minimumPartial`
    /// compared characters.
    var enough: Bool
    /// Whether the rows are read as those of a pane that wraps lines. The rows don't say how wide the pane was, so they
    /// can't tell a wrapped line from two lines, or white space that wrapped from a blank line.
    var isWrapped = false
    /// Whether a blank row has no blank line in the block, or a blank line has no blank row.
    var isGuess = false
    /// Whether the first row shows the block's language.
    var isLabelled = false
    /// Whether the rows hold the label and the lines character for character, all moved right by the same number of
    /// columns. The white space at the end of a line does not count.
    var isExact = false
    /// The message's text before and after the block's fence.
    var before = BlockSources.Prose()
    var after = BlockSources.Prose()
    var afterUnlabelled = BlockSources.Prose()
  }

  /// The rows that code blocks can show from `start` on, and their block. A whole block has a blank row or the
  /// screen's edge above and below it, because Claude Code puts a blank line around a fenced block. A block cut by the
  /// top of the screen starts at row 0 and shows the block's end. A block cut by the bottom ends at the last row and
  /// shows the block's start.
  ///
  /// Different blocks can match the same rows. A `…` can hide the part that differs. Then the rows have no block, and
  /// no other block can match inside them. When the screen's edge hides the part that differs, the copy is a block that
  /// shows whole, or else the newest one, and `isMermaid` is false because the drawn diagram could be another one than
  /// the screen shows. A guess counts there too, and it is the copy only when no lines match one by one.
  /// A wrapped block gets no diagram, because its rows can also be other lines.
  private static func matchCode(
    at start: Int, screen: Screen, codes: [BlockSources.Code]
  ) -> (rows: ClosedRange<Int>, block: TerminalBlock?)? {
    let keys = screen.keys
    guard !screen.taken[start], !keys[start].isEmpty, start == 0 || keys[start - 1].isEmpty else { return nil }
    let candidates = codes.flatMap { codeMatches($0, at: start, screen: screen) }
    let all = candidates.filter(\.enough)
    let enough = all.contains { !$0.isWrapped } ? all.filter { !$0.isGuess } : all
    // A longer block that starts with a shorter block's text is the one the rows show.
    let wholes = enough.filter(\.whole)
    let pool = wholes.isEmpty ? enough : wholes
    // Of equal matches, one line by line wins over a wrapped one, and then the newest wins.
    guard let best = pool.max(by: { ($0.rows.count, $0.isWrapped ? 0 : 1) < ($1.rows.count, $1.isWrapped ? 0 : 1) })
    else { return nil }
    // The screen's edge can cut a longer block just where a whole shorter one ends, so every candidate that covers the
    // rows counts here, also one that shows too little to be picked.
    let fits = candidates.filter { $0.rows.count >= best.rows.count }
    // String equality calls two spellings of a letter equal, and Mermaid can draw them differently.
    func isBest(_ code: SourceBlock) -> Bool { code.text.unicodeScalars.elementsEqual(best.code.text.unicodeScalars) }
    let agree = fits.allSatisfy { isBest($0.code) }
    guard agree || !fits.contains(where: { $0.cut && $0.enough }) else {
      return (start...fits.map(\.rows.upperBound).max()!, nil)
    }
    let isMermaid =
      !best.isWrapped && agree && fits.contains { MarkdownBlock.isMermaid($0.code.language) }
      && !canBeInside(codes.filter { !isBest($0.block) }, best.rows, screen: screen)
    func isWhole(_ match: CodeMatch) -> Bool {
      match.whole && match.isLabelled && !match.cut && !match.isWrapped
    }
    // The same code can be in several messages, and the rows show any one of them.
    let places = fits.filter { isBest($0.code) && $0.rows == best.rows && isWhole($0) }.map { place(of: $0, screen) }
    let place = [.fits, .unseen].first(where: places.contains) ?? .differs
    return (
      best.rows,
      TerminalBlock(
        kind: .code, rows: best.rows, copy: .text(best.code.text), isMermaid: isMermaid, isWhole: isWhole(best),
        place: isWhole(best) ? place : .unseen)
    )
  }

  /// Where the screen shows the whole block of `match`. The rows of a block alone can't tell an older block from a
  /// newer one that starts with the same lines and goes on below a blank line. The text around the block can.
  private static func place(of match: CodeMatch, _ screen: Screen) -> TerminalBlock.Place {
    guard match.isExact else { return .differs }
    let places = [placeAbove(match, screen), placeBelow(match, screen)]
    return [.differs, .unseen].first(where: places.contains) ?? .fits
  }

  /// A message's first row starts with its marker at column 0, and its other rows are indented. Another row at column 0 is
  /// a prompt, an echoed user message, or a rule of the prompt box.
  private static func placeAbove(_ match: CodeMatch, _ screen: Screen) -> TerminalBlock.Place {
    let label = match.rows.lowerBound
    if startsMessage(screen.shown[label]) {
      guard match.before.key.isEmpty else { return .differs }
      // The drawing would cover the marker.
      return label == 0 && screen.hasPositionMarker ? .unseen : .fits
    }
    var matched = false
    for row in (0..<label).reversed() {
      let atColumnZero = startsAtColumnZero(screen.shown[row])
      if atColumnZero, !startsMessage(screen.shown[row]) { return .differs }
      // Claude Code draws this before a tool's output.
      if screen.shown[row].drop(while: \.isWhitespace).first == "⎿" { return .differs }
      if !matched {
        let key = quoteKey(screen.texts[row])
        if !key.isEmpty {
          guard match.before.ends(with: key) else { return .differs }
          matched = true
        }
      }
      if atColumnZero { return matched ? .fits : .unseen }
    }
    return matched ? .fits : .unseen
  }

  /// A row at column 0 is below the message's last row.
  private static func placeBelow(_ match: CodeMatch, _ screen: Screen) -> TerminalBlock.Place {
    for row in screen.keys.indices.dropFirst(match.rows.upperBound + 1) {
      if startsAtColumnZero(screen.shown[row]) { return match.after.key.isEmpty ? .fits : .differs }
      let key = quoteKey(screen.texts[row])
      if !key.isEmpty {
        return match.after.starts(with: key) || match.afterUnlabelled.starts(with: key) ? .fits : .differs
      }
    }
    return .unseen
  }

  /// Whether `rows` can be lines inside one of `codes`, with every other visible line of that code on the rows around
  /// them. This also finds a block that is no match, such as one that both edges of the screen cut. Lines that repeat
  /// make the search slow, so after `maximumCompared` rows that matched in vain, the answer is true.
  private static func canBeInside(_ codes: [BlockSources.Code], _ rows: ClosedRange<Int>, screen: Screen) -> Bool {
    var compared = 0
    for code in codes {
      for line in code.lines.indices.dropLast(rows.count - 1) {
        let offset = line - rows.lowerBound
        let visible = max(0, -offset)...min(screen.last, code.lines.count - 1 - offset)
        let run = visible.prefix { shownCount(of: code.lines[$0 + offset], in: screen.keys[$0]) != nil }.count
        compared += run
        if run == visible.count || compared > maximumCompared { return true }
      }
    }
    return false
  }

  /// The matches of `code` whose first row is `start`, which shows its label or its code.
  private static func codeMatches(_ code: BlockSources.Code, at start: Int, screen: Screen) -> [CodeMatch] {
    func matches(at first: Int) -> [CodeMatch] {
      (lineMatches(code, at: first, screen: screen) + wrappedMatches(code, at: first, screen: screen)).map {
        var match = $0
        match.before = code.before
        match.after = code.after
        match.afterUnlabelled = code.afterUnlabelled
        return match
      }
    }
    var found = matches(at: start)
    // Claude Code draws the label directly above the code. Only the blank lines that the code starts with can come
    // between them.
    guard screen.keys[start] == code.label else { return found }
    let below = screen.keys[(start + 1)...]
    if let first = below.prefix(code.leadingBlanks + 1).firstIndex(where: { !$0.isEmpty }) {
      for var match in matches(at: first) {
        match.rows = start...match.rows.upperBound
        match.isLabelled = true
        match.isExact =
          match.isExact && isSame(screen.texts[start].drop(while: \.isWhitespace), code.block.language ?? "")
        found.append(match)
      }
    } else if below.count <= code.leadingBlanks {
      // The bottom of the screen hides all of the code, so the rows show too little to pick the block.
      found.append(CodeMatch(code: code.block, rows: start...screen.last, whole: false, cut: false, enough: false))
    }
    return found
  }

  /// The matches where each row from `start` on shows one line of `code`, whole or cut at the pane's edge.
  private static func lineMatches(
    _ code: BlockSources.Code, at start: Int, screen: Screen
  ) -> [CodeMatch] {
    var origins = [0]
    // Only rows from the top of the screen can show a block's end without its start.
    if start == 0 { origins += code.lines.indices.dropFirst().suffix(screen.keys.count) }
    return origins.compactMap { origin in
      var compared = 0
      var cut = false
      var isExact = true
      var margin: Int?
      for (row, line) in zip(start...screen.last, code.lines[origin...]) {
        guard !screen.taken[row], let shown = shownCount(of: line, in: screen.keys[row]) else {
          return nil
        }
        compared += shown.count
        cut = cut || shown.cut
        if !line.key.isEmpty {
          let column =
            screen.texts[row].prefix(while: \.isWhitespace).count - line.text.prefix(while: \.isWhitespace).count
          isExact = isExact && column == margin ?? column && column >= 0
          isExact = isExact && isSame(screen.texts[row].dropFirst(max(0, column)), line.text)
          margin = column
        }
      }
      let end = start + code.lines.count - origin - 1
      let atEnd = end <= screen.last
      // Rows that miss the block's start can't also miss its end.
      guard atEnd ? screen.canEnd(at: end) : origin == 0 else { return nil }
      let whole = atEnd && origin == 0
      return CodeMatch(
        code: code.block, rows: start...min(end, screen.last), whole: whole, cut: cut,
        enough: whole && !cut || compared >= minimumPartial, isExact: isExact)
    }
  }

  /// Two spellings of a letter are equal strings, and Mermaid tells them apart.
  private static func isSame(_ a: some StringProtocol, _ b: some StringProtocol) -> Bool {
    a.unicodeScalars.elementsEqual(b.unicodeScalars)
  }

  /// How many characters of `line` the row shows, and whether the pane cut the line there. Nil when the row shows
  /// other text.
  private static func shownCount(
    of line: BlockSources.Line, in row: [Character]
  ) -> (count: Int, cut: Bool)? {
    if row == line.key { return (row.count, false) }
    // A cut adds one `…`, or two when a wide character meets the pane's edge. It can hide only the white space at the
    // line's end.
    for added in 1...2 where row.count > added && row.suffix(added).allSatisfy({ $0 == "…" }) {
      let shown = row.dropLast(added)
      if line.key.starts(with: shown) {
        guard shown.count < line.key.count || line.endsInWhiteSpace else { continue }
        return (shown.count, true)
      }
      // The cut can fall between two regional indicators, which are one character in the key.
      if line.key.lazy.flatMap(\.unicodeScalars).starts(with: shown.lazy.flatMap(\.unicodeScalars)) {
        return (shown.count, true)
      }
    }
    return nil
  }

  /// The matches where the rows from `start` on show the lines of `code`, each wrapped to one or more rows. White space
  /// can wrap to a row of its own, so the blank rows say nothing about the blank lines.
  private static func wrappedMatches(
    _ code: BlockSources.Code, at start: Int, screen: Screen
  ) -> [CodeMatch] {
    var origins = [0]
    if start == 0 {
      // The rows down to the block's end show its last characters.
      var shown = 0
      for row in screen.keys.indices {
        shown += screen.keys[row].count
        if screen.taken[row] || shown >= code.key.count { break }
        if screen.canEnd(at: row) { origins.append(code.key.count - shown) }
      }
    }
    return origins.compactMap { wrappedMatch(code, from: $0, at: start, screen: screen) }
  }

  /// The match whose text starts at `origin` in the key of `code`.
  private static func wrappedMatch(
    _ code: BlockSources.Code, from origin: Int, at start: Int, screen: Screen
  ) -> CodeMatch? {
    var position = origin
    var line = origin == 0 ? 0 : (code.lineEnds.lastIndex { $0 <= origin } ?? -1) + 1
    var blankRows = 0
    var isGuess = false
    func match(to row: Int, atEnd: Bool) -> CodeMatch {
      let whole = atEnd && origin == 0
      return CodeMatch(
        code: code.block, rows: start...row, whole: whole, cut: false,
        enough: whole || position - origin >= minimumPartial, isWrapped: true, isGuess: isGuess)
    }
    for row in start...screen.last {
      let text = screen.keys[row]
      if screen.taken[row] { return nil }
      if text.isEmpty {
        blankRows += 1
        continue
      }
      var blankLines = 0
      while code.lineEnds[line] <= position {
        line += 1
        if code.lines[line].key.isEmpty { blankLines += 1 }
      }
      isGuess = isGuess || blankRows != blankLines
      blankRows = 0
      // A row shows text of one line.
      guard position + text.count <= code.lineEnds[line], code.key[position...].starts(with: text) else { return nil }
      position += text.count
      if position == code.key.count { return screen.canEnd(at: row) ? match(to: row, atEnd: true) : nil }
    }
    let blankLines = code.lines[(line + 1)...].prefix { $0.key.isEmpty }.count
    isGuess = isGuess || blankRows > (code.lineEnds[line] == position ? blankLines : 0)
    // Rows that miss the block's start can't also miss its end.
    return origin == 0 ? match(to: screen.last, atEnd: false) : nil
  }
}
