import Foundation
import cmark_gfm
import cmark_gfm_extensions

private typealias Node = UnsafeMutablePointer<cmark_node>

/// Text with inline styles: the content of a paragraph, heading, or table cell.
public struct MarkdownText: Equatable, Sendable, ExpressibleByStringLiteral {
  public struct Style: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let emphasis = Style(rawValue: 1 << 0)
    public static let strong = Style(rawValue: 1 << 1)
    public static let strikethrough = Style(rawValue: 1 << 2)
    public static let code = Style(rawValue: 1 << 3)
    /// A footnote reference. The run's text is the footnote's number.
    public static let footnote = Style(rawValue: 1 << 4)
  }

  public struct Run: Equatable, Sendable {
    public var text: String
    public var style: Style
    public var link: String?
    /// An image's source. The run's text is the image's alt text.
    public var image: String?

    public init(_ text: String, _ style: Style = [], link: String? = nil, image: String? = nil) {
      self.text = text
      self.style = style
      self.link = link
      self.image = image
    }
  }

  public var runs: [Run]

  public init(_ runs: [Run] = []) { self.runs = runs }
  public init(stringLiteral value: String) { self.init(value.isEmpty ? [] : [Run(value)]) }

  /// The text without its styles and links. An image gives its alt text.
  public var plain: String { runs.map(\.text).joined() }

  /// Appends a run, and joins it to the last run when the two differ only in text.
  mutating func append(_ run: Run) {
    guard !run.text.isEmpty || run.image != nil else { return }
    if let last = runs.last, last.image == nil, run.image == nil, !run.style.contains(.footnote),
      last.style == run.style, last.link == run.link
    {
      runs[runs.count - 1].text += run.text
    } else {
      runs.append(run)
    }
  }

  /// Removes the whitespace at the start and the end.
  func trimmed() -> MarkdownText {
    var runs = runs
    while let first = runs.first, first.image == nil, first.text.first?.isWhitespace ?? true {
      if let start = first.text.firstIndex(where: { !$0.isWhitespace }) {
        runs[0].text = String(first.text[start...])
      } else {
        runs.removeFirst()
      }
    }
    while let last = runs.last, last.image == nil, last.text.last?.isWhitespace ?? true {
      if let end = last.text.lastIndex(where: { !$0.isWhitespace }) {
        runs[runs.count - 1].text = String(last.text[...end])
      } else {
        runs.removeLast()
      }
    }
    return MarkdownText(runs)
  }
}

/// A block of GitHub Flavored Markdown. `parse` reads a reply with cmark-gfm,
/// GitHub's own parser, and turns its tree into these blocks for the app to draw.
public enum MarkdownBlock: Equatable, Sendable {
  /// A list item. `checked` is nil unless the item is a task.
  public struct Item: Equatable, Sendable {
    public var checked: Bool?
    public var blocks: [MarkdownBlock]

    public init(checked: Bool?, blocks: [MarkdownBlock]) {
      self.checked = checked
      self.blocks = blocks
    }
  }

  public enum Alignment: Equatable, Sendable {
    case leading, center, trailing
  }

  public struct Image: Equatable, Sendable {
    public var source: String
    public var alt: String
    public var link: String?

    public init(source: String, alt: String, link: String?) {
      self.source = source
      self.alt = alt
      self.link = link
    }
  }

  public struct Footnote: Equatable, Sendable {
    public var number: Int
    public var blocks: [MarkdownBlock]
  }

  /// The kinds of GitHub alert. An alert is a quote whose first line is `[!NOTE]`,
  /// `[!TIP]`, `[!IMPORTANT]`, `[!WARNING]`, or `[!CAUTION]`.
  public enum AlertKind: String, CaseIterable, Sendable {
    case note, tip, important, warning, caution

    /// The title GitHub shows above the alert's text.
    public var title: String { rawValue.capitalized }
  }

  case heading(level: Int, text: MarkdownText)
  case paragraph(MarkdownText)
  /// A paragraph that holds only images.
  case images([Image])
  /// `number` is the first item's number for a numbered list, or nil for bullets.
  case list(number: Int?, items: [Item])
  case code(language: String?, text: String)
  /// `alert` is set for a GitHub alert. An alert's blocks leave out the `[!KIND]` line.
  /// `source` is the quote's Markdown without one level of `>`. An alert's `source` keeps its `[!KIND]` line.
  /// A quote inside another quote has an empty `source`, because its lines also carry the outer quote's markers.
  /// A quote with an empty `source` shows no copy button.
  case quote([MarkdownBlock], alert: AlertKind? = nil, source: String)
  /// Every row has one cell for each header cell.
  case table(header: [MarkdownText], alignments: [Alignment], rows: [[MarkdownText]])
  case rule
  /// An HTML `<details>` element. `open` says whether it starts expanded.
  case details(summary: MarkdownText, open: Bool, blocks: [MarkdownBlock])
  /// The footnote definitions, in the order the text first cites them. cmark-gfm
  /// moves them to the end of the document and drops the ones nothing cites.
  case footnotes([Footnote])

  public static func parse(_ markdown: String) -> [MarkdownBlock] {
    let lines = sourceLines(markdown)
    return withDocument(markdown, options: CMARK_OPT_SOURCEPOS) {
      blocks(of: $0, depth: 0, lines: lines, sources: nil)
    } ?? []
  }

  /// Collects the quotes and code blocks that a parse reads, for `sourceBlocks`.
  private final class Sources {
    var found: [SourceBlock] = []
    /// Whether the parse read a container past the depth limit as text.
    var flattened = false
  }

  /// Parses `markdown` and passes the document to `body`, or returns nil when cmark-gfm fails.
  private static func withDocument<T>(
    _ markdown: String, options: Int32 = 0, _ body: (Node) -> T
  ) -> T? {
    _ = registered
    // A single tilde means "about" in replies, such as "~5 min", so only a
    // double tilde strikes text through.
    guard let parser = cmark_parser_new(options | CMARK_OPT_FOOTNOTES | CMARK_OPT_STRIKETHROUGH_DOUBLE_TILDE) else {
      return nil
    }
    defer { cmark_parser_free(parser) }
    for name in ["table", "strikethrough", "tasklist", "autolink"] {
      if let syntax = cmark_find_syntax_extension(name) { cmark_parser_attach_syntax_extension(parser, syntax) }
    }
    let brackets = SeparatedBrackets(markdown)
    let source = brackets?.markdown ?? markdown
    cmark_parser_feed(parser, source, source.utf8.count)
    guard let document = cmark_parser_finish(parser) else { return nil }
    defer { cmark_node_free(document) }
    if let brackets { remove(brackets.separator, from: document) }
    return body(document)
  }

  /// Removes `separator` from each string of the tree that this file reads.
  private static func remove(_ separator: Unicode.Scalar, from document: Node) {
    guard let iterator = cmark_iter_new(document) else { return }
    defer { cmark_iter_free(iterator) }
    func clean(_ get: (Node?) -> UnsafePointer<CChar>?, _ set: (Node?, UnsafePointer<CChar>?) -> Int32, _ node: Node) {
      let text = string(get(node)).unicodeScalars
      guard text.contains(separator) else { return }
      _ = set(node, String(text.filter { $0 != separator }))
    }
    while case let event = cmark_iter_next(iterator), event != CMARK_EVENT_DONE {
      guard event == CMARK_EVENT_ENTER, let node = cmark_iter_get_node(iterator) else { continue }
      clean(cmark_node_get_literal, cmark_node_set_literal, node)
      clean(cmark_node_get_url, cmark_node_set_url, node)
      clean(cmark_node_get_fence_info, cmark_node_set_fence_info, node)
    }
  }

  /// cmark-gfm registers its extensions in a global list without a lock, so
  /// this registers them once.
  private static let registered: Void = cmark_gfm_core_extensions_ensure_registered()

  /// Blocks nest this deep at most. A deeper container becomes one paragraph of
  /// its text. The limit keeps the recursion here and in the view from
  /// overflowing the stack on a reply such as ten thousand `>`.
  static let maxDepth = 32

  /// A table has this many columns at most. A wider table loses the columns past it.
  static let maxColumns = 64

  /// `sources` gets each code block and each quote of `parent` that no other quote encloses.
  private static func blocks(
    of parent: Node, depth: Int, lines: [Substring], sources: Sources?
  ) -> [MarkdownBlock] {
    guard depth <= maxDepth else {
      if let sources {
        sources.flattened = true
        collect(under: parent, lines: lines, into: sources)
      }
      return flattened(parent)
    }
    var builder = BlockBuilder(depth: depth)
    var footnotes: [Footnote] = []
    for node in children(parent) {
      switch kind(node) {
      case "html_block":
        builder.html(literal(node))
      case "footnote_definition":
        footnotes.append(
          Footnote(
            number: footnotes.count + 1,
            blocks: blocks(of: node, depth: depth + 1, lines: lines, sources: sources)))
      default:
        if let block = block(node, depth: builder.depth, lines: lines, sources: sources) { builder.append(block) }
      }
    }
    if builder.skippedDetails, let sources { sources.flattened = true }
    var blocks = builder.finish()
    if !footnotes.isEmpty { blocks.append(.footnotes(footnotes)) }
    return blocks
  }

  /// The one paragraph that a container past the depth limit becomes.
  private static func flattened(_ parent: Node) -> [MarkdownBlock] {
    let text = plainText(parent)
    return text.isEmpty ? [] : [.paragraph(MarkdownText(stringLiteral: text))]
  }

  /// Adds the code blocks and outermost quotes under a container past the depth limit. Claude Code draws them at
  /// any depth. Such a quote has no parsed blocks. The walk uses cmark's iterator, so it needs no recursion.
  private static func collect(under parent: Node, lines: [Substring], into sources: Sources) {
    guard let iterator = cmark_iter_new(parent) else { return }
    defer { cmark_iter_free(iterator) }
    var quote: Node?
    while case let event = cmark_iter_next(iterator), event != CMARK_EVENT_DONE {
      guard let node = cmark_iter_get_node(iterator), node != parent else { continue }
      if event == CMARK_EVENT_EXIT {
        if node == quote { quote = nil }
      } else if quote == nil, kind(node) == "code_block" {
        sources.found.append(SourceBlock(kind: .code, text: codeText(node)))
      } else if quote == nil, kind(node) == "block_quote" {
        quote = node
        if let source = quoteSource(node, lines: lines) {
          sources.found.append(SourceBlock(kind: .quote, text: source))
        }
      }
    }
  }

  private static func block(_ node: Node, depth: Int, lines: [Substring], sources: Sources?) -> MarkdownBlock? {
    switch kind(node) {
    case "paragraph":
      // At depth 0 the paragraph is outside every list, quote, and `<details>`. cmark-gfm leaves a paragraph inside
      // `<details>` at the top of its tree.
      if depth == 0, let diagram = bareMermaid(node, lines: lines) {
        return .code(language: mermaidLanguage, text: diagram)
      }
      return textBlock(inlines(node))
    case "heading":
      return .heading(level: Int(cmark_node_get_heading_level(node)), text: inlines(node))
    case "list":
      let number = cmark_node_get_list_type(node) == CMARK_ORDERED_LIST ? Int(cmark_node_get_list_start(node)) : nil
      let items = children(node).map { item in
        Item(
          checked: kind(item) == "tasklist" ? cmark_gfm_extensions_get_tasklist_item_checked(item) : nil,
          blocks: blocks(of: item, depth: depth + 1, lines: lines, sources: sources))
      }
      return .list(number: number, items: items)
    case "code_block":
      let info = string(cmark_node_get_fence_info(node)).split(whereSeparator: \.isWhitespace).first.map(String.init)
      let text = codeText(node)
      sources?.found.append(SourceBlock(kind: .code, text: text))
      return .code(language: info, text: text)
    case "block_quote":
      // The quote's own collector finds a container inside the quote that is past the depth limit. Its blocks
      // are part of the quote, so they are not source blocks.
      let inside = sources.map { _ in Sources() }
      let blocks = blocks(of: node, depth: depth + 1, lines: lines, sources: inside)
      // A quote that holds a flattened quote is flattened too.
      if inside?.flattened == true { sources?.flattened = true }
      let source = quoteSource(node, lines: lines)
      // GitHub reads an alert only at the top level of the document.
      let topLevel = cmark_node_get_type(cmark_node_parent(node)) == CMARK_NODE_DOCUMENT
      let parsed =
        topLevel && firstLineIsPlainText(node)
        ? quote(alerting: blocks, source: source ?? "") : .quote(blocks, source: source ?? "")
      if let source, case .quote(let blocks, let alert, _) = parsed {
        sources?.found.append(
          SourceBlock(kind: .quote, text: source, blocks: inside?.flattened == true ? nil : blocks, alert: alert))
      }
      return parsed
    case "thematic_break":
      return .rule
    case "table":
      return table(node)
    default:
      return nil
    }
  }

  /// Whether the quote's first paragraph opens with a line of plain text, which a line break or the paragraph's end
  /// follows. The line is read from cmark-gfm's tree, so styled text or HTML after the text on the same line,
  /// such as `<br>`, makes it false.
  private static func firstLineIsPlainText(_ quote: Node) -> Bool {
    guard let paragraph = cmark_node_first_child(quote), kind(paragraph) == "paragraph" else { return false }
    var child = cmark_node_first_child(paragraph)
    while let node = child, kind(node) == "text" { child = cmark_node_next(node) }
    return child.map { ["softbreak", "linebreak"].contains(kind($0)) } ?? true
  }

  /// A quote whose first line is a marker such as `[!WARNING]` is an alert, when some text follows the marker.
  /// The caller checks that the first line is plain text, as GitHub requires.
  private static func quote(alerting blocks: [MarkdownBlock], source: String) -> MarkdownBlock {
    guard case .paragraph(let text)? = blocks.first, let first = text.runs.first else {
      return .quote(blocks, source: source)
    }
    let line = first.text.prefix { $0 != "\n" }
    let marker = line.trimmingCharacters(in: .whitespaces)
    guard marker.hasPrefix("[!"), marker.hasSuffix("]"),
      let kind = AlertKind(rawValue: marker.dropFirst(2).dropLast().lowercased())
    else { return .quote(blocks, source: source) }
    var rest = text
    rest.runs[0].text.removeFirst(line.count)
    let body = [textBlock(rest)].compactMap { $0 } + blocks.dropFirst()
    return body.isEmpty ? .quote(blocks, source: source) : .quote(body, alert: kind, source: source)
  }

  /// A paragraph of only images and whitespace becomes `.images`.
  fileprivate static func textBlock(_ text: MarkdownText) -> MarkdownBlock? {
    let text = text.trimmed()
    if text.runs.isEmpty { return nil }
    let images = text.runs.compactMap { run in run.image.map { Image(source: $0, alt: run.text, link: run.link) } }
    if !images.isEmpty, text.runs.allSatisfy({ $0.image != nil || $0.text.allSatisfy(\.isWhitespace) }) {
      return .images(images)
    }
    return .paragraph(text)
  }

  private static func table(_ node: Node) -> MarkdownBlock {
    let count = Int(cmark_gfm_extensions_get_table_columns(node))
    let columns = min(count, maxColumns)
    let marks = cmark_gfm_extensions_get_table_alignments(node)
    let alignments: [Alignment] = (0..<columns).map { i in
      switch marks?[i] {
      case UInt8(ascii: "c"): .center
      case UInt8(ascii: "r"): .trailing
      default: .leading
      }
    }
    var rows = children(node).map { row in
      let cells = children(row).prefix(columns).map { inlines($0) }
      return cells + Array(repeating: MarkdownText(), count: columns - cells.count)
    }
    let header = rows.isEmpty ? [] : rows.removeFirst()
    return .table(header: header, alignments: alignments, rows: rows)
  }

  /// The text of a node's inlines, with their styles and links. It walks the
  /// tree with cmark's iterator, so deep emphasis needs no recursion.
  private static func inlines(_ parent: Node) -> MarkdownText {
    var builder = InlineBuilder()
    guard let iterator = cmark_iter_new(parent) else { return MarkdownText() }
    defer { cmark_iter_free(iterator) }
    // The first event enters the parent itself.
    _ = cmark_iter_next(iterator)
    while case let event = cmark_iter_next(iterator), event != CMARK_EVENT_DONE {
      guard let node = cmark_iter_get_node(iterator), node != parent else { continue }
      let entering = event == CMARK_EVENT_ENTER
      switch kind(node) {
      // cmark-gfm's iterator also exits a footnote reference, so leaves act on entering.
      case "text": if entering { builder.add(literal(node)) }
      case "softbreak", "linebreak": if entering { builder.add("\n") }
      case "code": if entering { builder.add(literal(node), .code) }
      case "html_inline": if entering { builder.tag(literal(node)) }
      case "footnote_reference": if entering { builder.add(literal(node), .footnote) }
      case "emph": entering ? builder.push(style: .emphasis) : builder.pop()
      case "strong": entering ? builder.push(style: .strong) : builder.pop()
      case "strikethrough": entering ? builder.push(style: .strikethrough) : builder.pop()
      case "link": entering ? builder.push(link: string(cmark_node_get_url(node))) : builder.pop()
      case "image": entering ? builder.beginImage() : builder.endImage(source: string(cmark_node_get_url(node)))
      default: break
      }
    }
    return builder.text
  }

  /// The text of every node under `parent`, without styles.
  private static func plainText(_ parent: Node) -> String {
    guard let text = cmark_render_plaintext(parent, CMARK_OPT_DEFAULT, 0) else { return "" }
    defer { free(text) }
    return String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  fileprivate static func children(_ node: Node) -> [Node] {
    var nodes: [Node] = []
    var child = cmark_node_first_child(node)
    while let node = child {
      nodes.append(node)
      child = cmark_node_next(node)
    }
    return nodes
  }

  /// cmark-gfm's name for the node's type. It names no footnote type, so
  /// those get names here.
  private static func kind(_ node: Node) -> String {
    switch cmark_node_get_type(node) {
    case CMARK_NODE_FOOTNOTE_DEFINITION: "footnote_definition"
    case CMARK_NODE_FOOTNOTE_REFERENCE: "footnote_reference"
    default: string(cmark_node_get_type_string(node))
    }
  }
  private static func literal(_ node: Node) -> String { string(cmark_node_get_literal(node)) }
  /// A code block's text without the newline that cmark-gfm keeps after its last line.
  private static func codeText(_ node: Node) -> String {
    var text = literal(node)
    if text.hasSuffix("\n") { text.removeLast() }
    return text
  }
  private static func string(_ c: UnsafePointer<CChar>?) -> String { c.map { String(cString: $0) } ?? "" }
}

extension MarkdownBlock {
  /// The block quotes and code blocks of `markdown`, in order. A code block inside a quote is part of the quote.
  /// They come from the parse that `parse` runs, so a quote holds the blocks and the alert that `parse` gives it.
  public static func sourceBlocks(in markdown: String) -> [SourceBlock] {
    let lines = sourceLines(markdown)
    let sources = Sources()
    withDocument(markdown, options: CMARK_OPT_SOURCEPOS) {
      _ = blocks(of: $0, depth: 0, lines: lines, sources: sources)
    }
    return sources.found
  }

  /// The fence language of a Mermaid diagram.
  public static let mermaidLanguage = "mermaid"

  /// Whether a code block with the fence language `language` holds a Mermaid diagram.
  public static func isMermaid(_ language: String?) -> Bool {
    language?.lowercased() == mermaidLanguage
  }

  /// The text of each Mermaid code block in `markdown`, in order, including blocks inside lists, quotes, details,
  /// and footnotes.
  public static func mermaidSources(_ markdown: String) -> [String] {
    func sources(_ blocks: [MarkdownBlock]) -> [String] {
      blocks.flatMap { block -> [String] in
        switch block {
        case .code(let language, let text): isMermaid(language) ? [text] : []
        case .list(_, let items): items.flatMap { sources($0.blocks) }
        case .quote(let blocks, _, _), .details(_, _, let blocks): sources(blocks)
        case .footnotes(let notes): notes.flatMap { sources($0.blocks) }
        default: []
        }
      }
    }
    return sources(parse(markdown))
  }

  /// The diagram of a top-level paragraph whose first line is `mermaid`, as text copied from Claude Code's
  /// drawing of a Mermaid code block shows it. The diagram is the paragraph's other lines without their common
  /// indent, so a blank line ends it. Nil for any other paragraph.
  fileprivate static func bareMermaid(_ node: Node, lines: [Substring]) -> String? {
    guard cmark_node_get_type(cmark_node_parent(node)) == CMARK_NODE_DOCUMENT,
      let text = cmark_node_first_child(node), kind(text) == "text",
      literal(text).trimmingCharacters(in: .whitespaces) == mermaidLanguage,
      let next = cmark_node_next(text), ["softbreak", "linebreak"].contains(kind(next))
    else { return nil }
    // The paragraph's first line must be the marker too, because cmark-gfm counts link reference definitions above
    // the text in the paragraph's lines. cmark-gfm skips a byte order mark only at the start of the document.
    let first = Int(cmark_node_get_start_line(node)) - 1
    let last = min(Int(cmark_node_get_end_line(node)), lines.count) - 1
    guard first >= 0, first < last else { return nil }
    let head = first == 0 && lines[0].first == "\u{FEFF}" ? lines[0].dropFirst() : lines[first]
    guard head.trimmingCharacters(in: .whitespaces) == mermaidLanguage else { return nil }
    let body = lines[(first + 1)...last]
    let indent =
      body.filter { !$0.allSatisfy(\.isWhitespace) }.map { $0.prefix { $0 == " " || $0 == "\t" }.count }.min() ?? 0
    return body.map { $0.dropFirst(min(indent, $0.count)) }.joined(separator: "\n")
  }

  /// The lines of `markdown`, in the order cmark-gfm numbers them from 1.
  private static func sourceLines(_ markdown: String) -> [Substring] {
    // cmark-gfm breaks lines only at LF, CR, and CRLF, not at other newlines such as U+2028 or a form feed. Swift
    // reads CRLF as one character.
    return markdown.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
  }

  /// A quote node's Markdown without one level of `>`, read from `lines`, the lines of the parsed text. Nil when
  /// cmark-gfm gives the node no line range inside `lines`, or when another quote's `>` comes before the quote's
  /// own on its first line. Each line of such a quote also carries the other quote's `>`, which `quoteLine` does
  /// not remove.
  private static func quoteSource(_ node: Node, lines: [Substring]) -> String? {
    let first = Int(cmark_node_get_start_line(node)) - 1
    let last = min(Int(cmark_node_get_end_line(node)), lines.count) - 1
    guard first >= 0, first <= last else { return nil }
    let column = Int(cmark_node_get_start_column(node)) - 1
    // Every line of a quote nested in another quote carries the outer quote's `>` before `column`. The check reads
    // the line instead of the tree, because cmark-gfm moves a footnote definition out of the quote that holds it.
    // A footnote label can hold `>`, so the check skips the label.
    var prefix = Array(lines[first].utf8.prefix(column))
    if let open = prefix.indices.first(where: {
      prefix[$0] == UInt8(ascii: "[") && prefix.dropFirst($0 + 1).first == UInt8(ascii: "^")
    }) {
      prefix.removeSubrange(open...(prefix[open...].firstIndex(of: UInt8(ascii: "]")) ?? prefix.endIndex - 1))
    }
    guard !prefix.contains(UInt8(ascii: ">")) else { return nil }
    let base = contentColumn(of: node, lines: lines)
    return (first...last).map { quoteLine(lines[$0], column: column, base: base, opening: $0 == first) }
      .joined(separator: "\n")
  }

  /// The column where the content of the quote's container starts. A list item's content starts where its first
  /// block starts. A footnote definition's content is indented 4 columns.
  private static func contentColumn(of quote: Node, lines: [Substring]) -> Int {
    guard let parent = cmark_node_parent(quote) else { return 0 }
    switch kind(parent) {
    case "item":
      guard let child = cmark_node_first_child(parent) else { return 0 }
      let line = Int(cmark_node_get_start_line(child)) - 1
      guard lines.indices.contains(line) else { return 0 }
      return width(lines[line].utf8.prefix(Int(cmark_node_get_start_column(child)) - 1))
    case "footnote_definition":
      return 4
    default:
      return 0
    }
  }

  /// The width of `bytes` in columns, as cmark-gfm counts them: one column for each byte, and a tab to the next
  /// multiple of 4.
  private static func width<Bytes: Sequence<UInt8>>(_ bytes: Bytes) -> Int {
    bytes.reduce(0) { $1 == UInt8(ascii: "\t") ? $0 / 4 * 4 + 4 : $0 + 1 }
  }

  /// A quote's line without its container's prefix, its `>`, and the one space after that. On the quote's first
  /// line the prefix is the `column` UTF-8 bytes before the `>`, because cmark-gfm counts that column in bytes. On
  /// the other lines the prefix is the leading indent, and a `>` is the quote's marker only when the indent reaches
  /// at most 3 columns past `base`, the column where the container's content starts. A line without the marker is a
  /// lazy continuation and keeps its text.
  private static func quoteLine(_ line: Substring, column: Int, base: Int, opening: Bool) -> String {
    let space = UInt8(ascii: " ")
    let tab = UInt8(ascii: "\t")
    var rest = line.utf8.dropFirst(opening ? column : 0)
    let indent = rest.prefix { $0 == space || $0 == tab }
    rest = rest.dropFirst(indent.count)
    // The marker is compared as a byte, because a combining mark after it joins it into one Swift character.
    if rest.first == UInt8(ascii: ">"), opening || width(indent) - base <= 3 {
      rest = rest.dropFirst()
      if rest.first == space { rest = rest.dropFirst() }
    }
    return String(decoding: rest, as: UTF8.self)
  }
}

/// Collects a container's blocks, and nests the blocks between an HTML
/// `<details>` and its `</details>` inside a `.details` block. cmark-gfm leaves
/// each tag in an HTML block of its own when blank lines surround the Markdown
/// between them.
private struct BlockBuilder {
  private struct Frame {
    var summary: MarkdownText?
    var open = false
    var blocks: [MarkdownBlock] = []
  }

  /// The bottom frame is the container. Each frame above it is an open `<details>`.
  private var frames = [Frame()]
  /// The `<details>` tags that went past the depth limit and opened no frame.
  private var skipped = 0
  /// Whether a `<details>` tag went past the depth limit, which reads its summary and body as one paragraph.
  private(set) var skippedDetails = false
  private let base: Int

  init(depth: Int) { base = depth }

  /// The depth of a block that is appended now.
  var depth: Int { base + frames.count - 1 }

  mutating func append(_ block: MarkdownBlock) { frames[frames.count - 1].blocks.append(block) }

  /// Reads an HTML block's tags. The text between them becomes a paragraph.
  mutating func html(_ html: String) {
    var text = InlineBuilder(collapsesWhitespace: true)
    var summary: InlineBuilder?
    func flush() {
      if let block = MarkdownBlock.textBlock(text.text) { append(block) }
      text = InlineBuilder(collapsesWhitespace: true)
    }
    func endSummary() {
      if let s = summary, frames.count > 1 { frames[frames.count - 1].summary = s.text.trimmed() }
      summary = nil
    }
    for token in HTML.tokens(html) {
      guard case .tag(let tag) = token, ["details", "summary"].contains(tag.name) else {
        if summary != nil { summary?.feed(token) } else { text.feed(token) }
        continue
      }
      switch (tag.name, tag.closing) {
      case ("details", false):
        flush()
        endSummary()
        if depth < MarkdownBlock.maxDepth {
          frames.append(Frame(open: tag.attributes["open"] != nil))
        } else {
          skipped += 1
          skippedDetails = true
        }
      case ("details", true):
        flush()
        endSummary()
        if skipped > 0 { skipped -= 1 } else { close() }
      case ("summary", false):
        // A summary outside an open `<details>` stays as text.
        guard frames.count > 1, skipped == 0 else { continue }
        flush()
        summary = InlineBuilder(collapsesWhitespace: true)
      default:
        endSummary()
      }
    }
    endSummary()
    flush()
  }

  private mutating func close() {
    guard frames.count > 1 else { return }
    let frame = frames.removeLast()
    let summary = frame.summary.flatMap { $0.runs.isEmpty ? nil : $0 } ?? "Details"
    append(.details(summary: summary, open: frame.open, blocks: frame.blocks))
  }

  /// Closes every `<details>` that is still open, as a browser does at the end
  /// of a document.
  mutating func finish() -> [MarkdownBlock] {
    while frames.count > 1 { close() }
    return frames[0].blocks
  }
}

/// Builds styled text from text and the tags around it, from both Markdown and HTML.
private struct InlineBuilder {
  private struct Frame {
    /// The HTML tag that opened the frame, or nil for a Markdown span.
    var tag: String?
    var style: MarkdownText.Style
    var link: String?
  }

  private(set) var text = MarkdownText()
  private var frames: [Frame] = []
  /// The alt text of the image that is open, which collects its text as plain text.
  private var alt: String?
  /// The images open inside the image whose alt text is collecting. Their text joins its alt.
  private var innerImages = 0
  /// The `<pre>` elements that are open. Their text keeps its whitespace.
  private var preformatted = 0
  /// HTML text collapses each run of whitespace to one space, as a browser shows it.
  let collapsesWhitespace: Bool

  init(collapsesWhitespace: Bool = false) { self.collapsesWhitespace = collapsesWhitespace }

  /// Spans nest this deep at most. The limit keeps the style of each run quick
  /// to find. A deeper span adds no style.
  private static let maxFrames = 64
  /// The Markdown spans that opened past `maxFrames` and pushed no frame.
  /// `pop` ends these before it removes a frame.
  private var skipped = 0

  private var style: MarkdownText.Style { frames.reduce([]) { $0.union($1.style) } }
  private var link: String? { frames.last { $0.link != nil }?.link }

  mutating func add(_ string: String, _ extra: MarkdownText.Style = []) {
    if alt != nil {
      alt? += string
      return
    }
    text.append(MarkdownText.Run(string, style.union(extra), link: link))
  }

  mutating func image(source: String, alt: String) {
    text.append(MarkdownText.Run(alt, style, link: link, image: source))
  }

  mutating func beginImage() {
    if alt == nil { alt = "" } else { innerImages += 1 }
  }

  mutating func endImage(source: String) {
    guard innerImages == 0 else {
      innerImages -= 1
      return
    }
    image(source: source, alt: alt ?? "")
    alt = nil
  }

  mutating func push(style: MarkdownText.Style = [], link: String? = nil, tag: String? = nil) {
    guard frames.count < Self.maxFrames else {
      if tag == nil { skipped += 1 }
      return
    }
    frames.append(Frame(tag: tag, style: style, link: link))
  }

  /// Ends the innermost Markdown span. An HTML tag that is still open inside it stays open.
  mutating func pop() {
    if skipped > 0 {
      skipped -= 1
    } else if let i = frames.lastIndex(where: { $0.tag == nil }) {
      frames.remove(at: i)
    }
  }

  /// Reads an inline HTML node, which cmark-gfm gives one tag at a time.
  mutating func tag(_ html: String) {
    for token in HTML.tokens(html) { feed(token) }
  }

  mutating func feed(_ token: HTML.Token) {
    switch token {
    case .text(let string):
      guard collapsesWhitespace, preformatted == 0 else { return add(HTML.decode(string)) }
      var string = HTML.collapsed(HTML.decode(string))
      if string.hasPrefix(" "), text.runs.last.map({ $0.image == nil && $0.text.last?.isWhitespace == true }) ?? true {
        string.removeFirst()
      }
      add(string)
    case .literal(let string):
      add(string)
    case .tag(let tag):
      if tag.name == "pre", !tag.selfClosing { preformatted = max(0, preformatted + (tag.closing ? -1 : 1)) }
      if HTML.breaks.contains(tag.name) {
        lineBreak()
      } else if tag.name == "img" {
        if let source = tag.attributes["src"] { image(source: source, alt: tag.attributes["alt"] ?? "") }
      } else {
        if tag.closing, let i = frames.lastIndex(where: { $0.tag == tag.name }) { frames.remove(at: i) }
        if HTML.blocks.contains(tag.name) { lineBreak() }
        if !tag.closing, !tag.selfClosing, !HTML.void.contains(tag.name) {
          push(style: HTML.styles[tag.name] ?? [], link: tag.name == "a" ? tag.attributes["href"] : nil, tag: tag.name)
        }
      }
    }
  }

  /// Starts a new line, unless the text is empty or already ends one.
  private mutating func lineBreak() {
    if let i = text.runs.indices.last, text.runs[i].image == nil {
      while text.runs[i].text.last == " " { text.runs[i].text.removeLast() }
      if text.runs[i].text.isEmpty { text.runs.removeLast() }
    }
    if let last = text.runs.last, last.image != nil || last.text.last != "\n" { add("\n") }
  }
}

/// Markdown with a separator after each `[` that cmark-gfm could read as the start of a footnote reference and that
/// cites no footnote.
/// cmark-gfm turns such a reference back into text, and measures the text with column numbers, which start again on
/// each line. So it loses text when the `[` and its `]` are on different lines. A `[` that a separator follows starts
/// no footnote reference.
/// The text up to the first `]` is compared with the labels of the defined footnotes. A `[` gets no separator when that
/// text names a footnote, even if cmark-gfm ends the bracket at a later `]`, as it does when the first is in a code span,
/// an autolink, or HTML.
private struct SeparatedBrackets {
  let markdown: String
  /// A noncharacter that the original text does not hold, unless the text holds all of them.
  let separator: Unicode.Scalar

  /// Nil when `markdown` needs no separator.
  init?(_ markdown: String) {
    // cmark-gfm resolves a backslash or an entity before it looks for the `^`.
    // This compares bytes because a combining or prepend mark can join the `[` or the `^` in one `Character`.
    let bytes = markdown.utf8
    guard zip(bytes, bytes.dropFirst()).contains(where: { $0 == UInt8(ascii: "[") && "^\\&".utf8.contains($1) })
    else { return nil }
    let scalars = Array(markdown.unicodeScalars)
    let candidates = Self.separators.compactMap(Unicode.Scalar.init)
    guard let separator = candidates.first(where: { !scalars.contains($0) }) ?? candidates.first else { return nil }

    // cmark-gfm ignores case in a label, and white space around a citation's label. Upper case after lower case also
    // joins `ẞ`, `ß`, and `ss`. In a table cell, cmark-gfm reads `\|` as `|` before it reads the label.
    func label(_ start: Int, _ end: Int) -> String {
      String(String.UnicodeScalarView(scalars[(start + 2)..<end])).trimmingCharacters(in: .whitespaces).lowercased()
        .uppercased().replacingOccurrences(of: "\\|", with: "|")
    }
    let labels = Self.labels(in: scalars)
    var definitions: Set<Int> = []
    var defined: Set<String> = []
    var definitionEnd = 0
    for (i, (end, citable)) in labels.sorted(by: { $0.key < $1.key }) where scalars[(end + 1)...].first == ":" {
      guard i >= definitionEnd, !scalars[i..<end].contains(where: { $0 == " " || $0 == "\t" }),
        Self.canStartADefinition(scalars[definitionEnd..<i])
      else { continue }
      definitions.insert(i)
      if citable { defined.insert(label(i, end)) }
      definitionEnd = end + 2
    }

    var out = String.UnicodeScalarView()
    var separated = false
    for (i, c) in scalars.enumerated() {
      out.append(c)
      guard c == "[" else { continue }
      let rest = scalars[(i + 1)...]
      let citesAFootnote =
        !defined.isEmpty && labels[i].map { $0.citable && defined.contains(label(i, $0.end)) } == true
      if rest.first == "&" || rest.starts(with: "\\^".unicodeScalars)
        || rest.first == "^" && !citesAFootnote && !definitions.contains(i)
      {
        out.append(separator)
        separated = true
      }
    }
    guard separated else { return nil }
    self.markdown = String(out)
    self.separator = separator
  }

  /// The noncharacters U+FDD0 to U+FDEF, which Unicode reserves for use inside a program.
  private static let separators: ClosedRange<UInt32> = 0xFDD0...0xFDEF

  /// The longest label that a citation can have.
  private static let maxLabel = 1000

  /// The label that follows each `[^`, up to the first `]`. A label holds no line break.
  /// A definition's label can hold any other character. No citation has a label that holds a `[` without a backslash or
  /// that ends in a backslash, because cmark-gfm then ends the bracket at a later `]`. No two citable labels overlap, so
  /// the time to compare them grows with the length of the text.
  private static func labels(in scalars: [Unicode.Scalar]) -> [Int: (end: Int, citable: Bool)] {
    var labels: [Int: (end: Int, citable: Bool)] = [:]
    var close: (end: Int, citable: Bool)?
    func isEscaped(_ i: Int) -> Bool { !scalars[..<i].reversed().prefix { $0 == "\\" }.count.isMultiple(of: 2) }
    for i in scalars.indices.reversed() {
      switch scalars[i] {
      case "]": close = (i, !isEscaped(i))
      case "\r", "\n", "\0": close = nil
      case "[" where !isEscaped(i):
        if let close, scalars[i + 1] == "^", (1...maxLabel).contains(close.end - i - 2) { labels[i] = close }
        close?.citable = false
      default: break
      }
    }
    return labels
  }

  /// Whether a footnote's definition can follow `text`, which starts at the start of the Markdown or after the last
  /// definition's `]:`. Only white space and the marks of quotes and lists can come before a definition on its line.
  private static func canStartADefinition(_ text: ArraySlice<Unicode.Scalar>) -> Bool {
    guard text.last.map({ " \t\r\n>\u{FEFF}".unicodeScalars.contains($0) }) ?? true else { return false }
    let other = text.last { !" \t>-+*.)0123456789\u{FEFF}".unicodeScalars.contains($0) }
    return other == nil || other == "\n" || other == "\r"
  }
}

extension MarkdownText {
  /// The text with a backslash before each character that could start
  /// Markdown syntax, so that Markdown shows it as it is and makes no link,
  /// image, emphasis, list, or HTML of it. Other punctuation stays bare, so
  /// that `sb --json` shows readable text.
  /// cmark-gfm finds email addresses after it resolves the backslashes, so a
  /// word joiner, which draws nothing, goes before each `@`.
  /// It walks Unicode scalars, as cmark-gfm does. A grapheme cluster would
  /// hide a bracket behind a prepend or combining mark.
  public static func escaped(_ text: String) -> String {
    var out = String.UnicodeScalarView()
    let scalars = Array(text.unicodeScalars)
    var word = ""
    var lineStart = true
    var number = false
    for (i, c) in scalars.enumerated() {
      let next = i + 1 < scalars.count ? scalars[i + 1] : nil
      var escape = alwaysEscaped.contains(c)
      // A list marker, a heading underline, or an ordered list number at the start of a line.
      if lineStart, "-+=".unicodeScalars.contains(c) { escape = true }
      if number, ".)".unicodeScalars.contains(c) { escape = true }
      // GFM turns `scheme://`, `mailto:`, `xmpp:`, and `www.` into links.
      if c == ":", next == "/" || ["mailto", "xmpp"].contains(word.lowercased()) { escape = true }
      if c == ".", word.lowercased() == "www" { escape = true }
      if c == "@" { out.append("\u{2060}") }
      if escape { out.append("\\") }
      out.append(c)
      number = (lineStart || number) && ("0"..."9").contains(c)
      if c == "\n" || c == "\r" {
        lineStart = true
      } else if !c.properties.isWhitespace {
        lineStart = false
      }
      word = c.properties.isAlphabetic ? word + String(c) : ""
    }
    return String(out)
  }

  /// The text with a word joiner, which draws nothing, where Markdown could hide a URL behind a label: after a `]` that a
  /// link's `(` follows, after a `]` that a `:` follows and that could end the label of a reference definition or a
  /// footnote, and after a `<` that could open a tag or a link.
  /// A link to a session stays, because wait lines hold them. A web address stays as it is, in angle brackets or with
  /// brackets inside it, unless it holds `](`, or a `]:` that could end a label.
  /// The text keeps its other Markdown.
  /// Use it instead of `escaped` for a string that is also shown as plain text, where a backslash would show.
  static func withoutHiddenLinks(_ text: String) -> String {
    let scalars = Array(text.unicodeScalars)
    var out = String.UnicodeScalarView()
    var labels = OpenLabels()
    for (i, c) in scalars.enumerated() {
      out.append(c)
      let previous = i > 0 ? scalars[i - 1] : nil
      let rest = scalars[(i + 1)...]
      let hides: Bool
      switch c {
      case "[":
        labels.readOpeningBracket(after: previous, before: rest.first)
        hides = false
      case "]":
        hides =
          rest.first == "(" && !rest.starts(with: "(\(SessionLink.prefix)".unicodeScalars)
          || rest.first == ":" && labels.anyOpen
        labels.readClosingBracket(after: previous)
      case " ", "\t", "\n", "\r":
        labels.readWhiteSpace()
        hides = false
      case "<":
        let start = String(String.UnicodeScalarView(rest.prefix(8))).lowercased()
        hides = !start.hasPrefix("http://") && !start.hasPrefix("https://")
      default: hides = false
      }
      if hides { out.append("\u{2060}") }
    }
    return String(out)
  }

  /// The labels that cmark-gfm could still complete at a point in the text. A reference definition's label and a
  /// footnote's label can be open at once, and each ends by its own rule.
  private struct OpenLabels {
    private var reference = false
    private var footnote = false

    var anyOpen: Bool { reference || footnote }

    /// Characters that a web address can hold and that show, directly before a `[`, that the `[` starts no label.
    /// cmark-gfm starts one only at the start of a block's text, which follows a line's start, white space, a `>`, or a
    /// footnote's `]:`. `withoutHiddenLinks` breaks each such `]:`, so a `:` can be here.
    /// A `^` can't, because cmark-gfm drops a line that starts with `^[label]:`.
    private static let addressCharacters = Set(
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?#]@!$&'()*+,;=%{}|\"`".unicodeScalars)

    /// Whether `previous`, directly before a `[`, shows that the `[` starts no label.
    /// A character outside ASCII shows it as an address character does. cmark-gfm reads none of them as white space
    /// or as part of a block's start, except a byte order mark, which it skips at the start of the text that it
    /// parses. The card can draw the first line of a summary by itself, so a byte order mark after a line break can
    /// be at that start. A byte order mark at any place counts as able to start a label.
    private static func startsNoLabel(_ previous: Unicode.Scalar?) -> Bool {
      guard let previous else { return false }
      return addressCharacters.contains(previous) || !previous.isASCII && previous != "\u{FEFF}"
    }

    mutating func readOpeningBracket(after previous: Unicode.Scalar?, before next: Unicode.Scalar?) {
      // cmark-gfm keeps a `\[` inside a reference's label, and no label starts directly after a backslash.
      if previous == "\\" { return }
      // A `[` without a backslash ends a reference's label. A footnote's label can hold it.
      reference = !Self.startsNoLabel(previous)
      if reference, next == "^" { footnote = true }
    }

    mutating func readClosingBracket(after previous: Unicode.Scalar?) {
      // cmark-gfm ends a footnote's label at its first `]`. A backslash keeps the `]` inside a reference's label.
      footnote = false
      if previous != "\\" { reference = false }
    }

    /// cmark-gfm ends a footnote's label at a space, a tab, or a line break. A reference's label can hold them and can
    /// start with `^`.
    mutating func readWhiteSpace() { footnote = false }
  }

  static let alwaysEscaped = Set("\\`*_[]<>!#|~&".unicodeScalars)
}

extension MarkdownBlock {
  /// The block's text without styles, for a paragraph, a heading, a list,
  /// or a quote. Other blocks give none.
  public var plainText: String {
    switch self {
    case .paragraph(let text), .heading(_, let text): text.plain
    case .list(_, let items): items.flatMap(\.blocks).map(\.plainText).joined(separator: " ")
    case .quote(let blocks, _, _): blocks.map(\.plainText).joined(separator: " ")
    default: ""
    }
  }
}
