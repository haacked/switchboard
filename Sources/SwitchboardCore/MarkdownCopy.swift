import Foundation

/// A Markdown draft as the clipboard carries it: an HTML page for apps that paste rich text, and plain text without
/// Markdown syntax for the rest. Both come from `MarkdownBlock.parse`, the blocks and runs that the app's Markdown
/// view draws, so a copy reads as the view shows the draft. Slack pastes the plain text when it looks like Markdown,
/// so the plain text holds no backticks and no `[text](url)`.
public enum MarkdownCopy {
  /// What the copied Markdown is.
  public enum Source: Equatable, Sendable {
    case draft
    /// A quote's Markdown without one level of `>`, which keeps an alert's `[!KIND]` line. `alert` says whether
    /// the quote can be an alert: the view drew it as one, or it sits at the top level of its message. The copy
    /// shows an alert's title in place of its `[!KIND]` line, and shows the line as text in any other quote.
    case quote(alert: Bool)
  }

  /// The Markdown as a full HTML page. An image becomes a link to its source, so importing the page never loads a
  /// remote resource. An owner/repo#N reference links to its issue or pull request, as the view links it.
  public static func html(_ markdown: String, as source: Source = .draft) -> String {
    let (alert, blocks) = parse(markdown, as: source)
    let body = html(title: alert) + blocks.map(html).joined()
    return #"<html><head><meta charset="utf-8"></head><body>"# + "\n" + body + "</body></html>"
  }

  /// The Markdown without its syntax. A link or image whose text is not its URL becomes `text (url)`.
  public static func plainText(_ markdown: String, as source: Source = .draft) -> String {
    let (alert, blocks) = parse(markdown, as: source)
    return plainText(blocks, alert: alert)
  }

  /// A quote's source is parsed inside one quote, as the view parsed it. At the top level of a document the parser
  /// would read a first line `mermaid` as a diagram. The parser reads an alert in any quote at the top level. When
  /// it reads one in a quote that cannot be an alert, the source is parsed again inside a second quote, where the
  /// `[!KIND]` line stays text.
  private static func parse(_ markdown: String, as source: Source) -> (MarkdownBlock.AlertKind?, [MarkdownBlock]) {
    guard case .quote(let alert) = source else { return (nil, MarkdownBlock.parse(markdown)) }
    let quote = parse(markdown, quotes: 1)
    return alert || quote.0 == nil ? quote : parse(markdown, quotes: 2)
  }

  /// The blocks of `markdown` inside `quotes` nested quotes, and the alert kind of the innermost quote. cmark-gfm
  /// moves a footnote definition out of the quotes, and it stays after the quote's blocks.
  private static func parse(_ markdown: String, quotes: Int) -> (MarkdownBlock.AlertKind?, [MarkdownBlock]) {
    let marker = String(repeating: "> ", count: quotes)
    let lines = markdown.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
    var blocks = MarkdownBlock.parse(lines.map { marker + $0 }.joined(separator: "\n"))
    var kind: MarkdownBlock.AlertKind?
    var moved: [MarkdownBlock] = []
    for _ in 0..<quotes {
      guard case .quote(let body, let alert, _)? = blocks.first else { break }
      kind = alert
      moved = Array(blocks.dropFirst()) + moved
      blocks = body
    }
    return (kind, blocks + moved)
  }

  // MARK: HTML

  private static func html(_ block: MarkdownBlock) -> String {
    switch block {
    case .heading(let level, let text):
      return "<h\(level)>\(html(text))</h\(level)>\n"
    case .paragraph(let text):
      return "<p>\(html(text))</p>\n"
    case .images(let images):
      return "<p>\(html(imageText(images)))</p>\n"
    case .list(let number, let items):
      let open = number.map { $0 == 1 ? "<ol>" : #"<ol start="\#($0)">"# } ?? "<ul>"
      let items = items.map { "<li>\(checkbox($0.checked))\(html(item: $0.blocks))</li>\n" }.joined()
      return open + "\n" + items + (number == nil ? "</ul>" : "</ol>") + "\n"
    case .code(_, let text):
      return "<pre><code>\(escaped(text))</code></pre>\n"
    case .quote(let blocks, let alert, _):
      return "<blockquote>\n" + html(title: alert) + blocks.map(html).joined() + "</blockquote>\n"
    case .table(let header, let alignments, let rows):
      func row(_ cells: [MarkdownText], _ tag: String) -> String {
        let cells = zip(cells, alignments).map { cell, alignment in
          let align =
            switch alignment {
            case .leading: ""
            case .center: #" align="center""#
            case .trailing: #" align="right""#
            }
          return "<\(tag)\(align)>\(html(cell))</\(tag)>"
        }
        return "<tr>" + cells.joined() + "</tr>\n"
      }
      return "<table>\n" + row(header, "th") + rows.map { row($0, "td") }.joined() + "</table>\n"
    case .rule:
      return "<hr>\n"
    case .details(let summary, _, let blocks):
      return "<p><strong>\(html(summary))</strong></p>\n" + blocks.map(html).joined()
    case .footnotes(let notes):
      return "<hr>\n<ol>\n" + notes.map { "<li>\(html(item: $0.blocks))</li>\n" }.joined() + "</ol>\n"
    }
  }

  private static func html(title alert: MarkdownBlock.AlertKind?) -> String {
    alert.map { "<p><strong>\($0.title)</strong></p>\n" } ?? ""
  }

  /// A list item's or footnote's blocks. A first paragraph shows as text, so a tight list keeps one line per item.
  private static func html(item blocks: [MarkdownBlock]) -> String {
    guard case .paragraph(let text)? = blocks.first else { return blocks.map(html).joined() }
    let rest = blocks.dropFirst().map(html).joined()
    return html(text) + (rest.isEmpty ? "" : "\n" + rest)
  }

  /// The runs as HTML. Runs that share a destination become one anchor. Runs without visible text show the
  /// destination instead.
  private static func html(_ text: MarkdownText) -> String {
    var previous: Character?
    return groups(runs(text, linkingReferences: true)).map { target, runs in
      let blank = target != nil && runs.allSatisfy { $0.text.allSatisfy(\.isWhitespace) }
      let content: String
      if blank, let target {
        content = escaped(target)
        previous = target.last
      } else {
        content = runs.map { run in
          defer { previous = run.text.last ?? previous }
          return html(run, after: previous)
        }.joined()
      }
      guard let target = target.flatMap(href(for:)) else { return content }
      return #"<a href="\#(escaped(target))">\#(content)</a>"#
    }.joined()
  }

  /// The run as HTML. `previous` is the character the view shows before the run, or nil at the start of the text.
  private static func html(_ run: MarkdownText.Run, after previous: Character?) -> String {
    var html = ""
    var previous = previous
    for character in run.text {
      switch character {
      // HTML drops a space at the start of a line and joins a space to the space before it, while the view shows
      // each one. HTML also shows a tab as one space, so a tab becomes four spaces that HTML keeps.
      case " " where previous.map { $0.isWhitespace } ?? true: html += "&nbsp;"
      case "\t": html += String(repeating: "&nbsp;", count: 4)
      case "\n": html += "<br>\n"
      default: html += escaped(String(character))
      }
      previous = character
    }
    let tags: [(MarkdownText.Style, String)] = [
      (.code, "code"), (.emphasis, "em"), (.strong, "strong"), (.strikethrough, "del"), (.footnote, "sup"),
    ]
    for (style, tag) in tags where run.style.contains(style) { html = "<\(tag)>\(html)</\(tag)>" }
    return html
  }

  private static func escaped(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
  }

  // MARK: Plain text

  private static func plainText(_ blocks: [MarkdownBlock]) -> String {
    blocks.map(plainText).filter { !$0.isEmpty }.joined(separator: "\n\n")
  }

  private static func plainText(_ blocks: [MarkdownBlock], alert: MarkdownBlock.AlertKind?) -> String {
    ([alert?.title].compactMap { $0 } + [plainText(blocks)]).joined(separator: "\n")
  }

  private static func plainText(_ block: MarkdownBlock) -> String {
    switch block {
    case .heading(_, let text), .paragraph(let text):
      return plainText(text)
    case .images(let images):
      return plainText(imageText(images))
    case .list(let number, let items):
      return items.enumerated().map { index, item in
        let marker = number.map { "\($0 + index). " } ?? "- "
        return indented(marker + checkbox(item.checked), item.blocks.map(plainText).joined(separator: "\n"))
      }.joined(separator: "\n")
    case .code(_, let text):
      return text
    case .quote(let blocks, let alert, _):
      return plainText(blocks, alert: alert)
    case .table(let header, _, let rows):
      return ([header] + rows).map { $0.map(plainText).joined(separator: "\t") }.joined(separator: "\n")
    case .rule:
      return ""
    case .details(let summary, _, let blocks):
      return [plainText(summary), plainText(blocks)].filter { !$0.isEmpty }.joined(separator: "\n")
    case .footnotes(let notes):
      return notes.map { indented("[\($0.number)] ", plainText($0.blocks)) }.joined(separator: "\n")
    }
  }

  /// `text` after `marker`, with each later line indented to line up under the first.
  private static func indented(_ marker: String, _ text: String) -> String {
    let pad = String(repeating: " ", count: marker.count)
    return marker
      + text.components(separatedBy: "\n").enumerated().map { $0 == 0 || $1.isEmpty ? $1 : pad + $1 }
      .joined(separator: "\n")
  }

  /// The runs as text. Runs that share a destination read as `text (url)`, unless the text is the URL as written.
  /// Every destination stays, because plain text cannot open a link. An owner/repo#N reference stays as written.
  /// A footnote reference reads as its number in brackets.
  private static func plainText(_ text: MarkdownText) -> String {
    groups(runs(text, linkingReferences: false)).map { target, runs in
      let text = runs.map { $0.style.contains(.footnote) ? "[\($0.text)]" : $0.text }.joined()
      guard let target else { return text }
      if text.allSatisfy(\.isWhitespace) { return target }
      // The autolink extension links `www.x` to `http://www.x` and `me@x` to `mailto:me@x`.
      let written =
        same(target, text) || (text.hasPrefix("www.") && same(target, "http://" + text))
        || (text.contains("@") && same(target, "mailto:" + text))
      return written ? text : "\(text) (\(target))"
    }.joined()
  }

  // MARK: Runs

  private static func checkbox(_ checked: Bool?) -> String { checked.map { $0 ? "☑ " : "☐ " } ?? "" }

  /// The images of an `.images` block as runs, one space apart.
  private static func imageText(_ images: [MarkdownBlock.Image]) -> MarkdownText {
    var runs: [MarkdownText.Run] = []
    for image in images {
      if !runs.isEmpty { runs.append(MarkdownText.Run(" ")) }
      runs.append(MarkdownText.Run(image.alt, link: image.link, image: image.source))
    }
    return MarkdownText(runs)
  }

  /// The runs that the view draws for the text: a session link written as `[label](URL)` in text that the parser
  /// left unlinked is a run with the label and the link. Without `linkingReferences`, an owner/repo#N reference
  /// keeps the link of the run it came from, which is none unless the Markdown linked it.
  private static func runs(_ text: MarkdownText, linkingReferences: Bool) -> [MarkdownText.Run] {
    let pieces = InlineMentions(names: .empty, repo: nil).piecesByRun(text)
    return zip(text.runs, pieces).flatMap { run, pieces in
      pieces.map { piece in
        guard !linkingReferences, case .reference = piece.mention else { return piece.run }
        var unlinked = piece.run
        unlinked.link = run.link
        return unlinked
      }
    }
  }

  /// The runs in order, split where the destination changes. A run's destination is its link, else its image
  /// source. An empty destination is no destination. An image without alt text reads as its source, as the view
  /// shows it.
  private static func groups(_ runs: [MarkdownText.Run]) -> [(target: String?, runs: [MarkdownText.Run])] {
    var groups: [(target: String?, runs: [MarkdownText.Run])] = []
    for var run in runs {
      if run.text.isEmpty, let image = run.image { run.text = image }
      let target = [run.link, run.image].compactMap { $0 }.first { !$0.isEmpty }
      if let last = groups.last, same(last.target, target) {
        groups[groups.count - 1].runs.append(run)
      } else {
        groups.append((target, [run]))
      }
    }
    return groups
  }

  /// Whether two destinations hold the same Unicode scalars. String equality calls two URLs equal when their bytes
  /// differ, such as `é` as one scalar and as `e` with an accent.
  private static func same(_ a: String?, _ b: String?) -> Bool {
    a.map { Array($0.unicodeScalars) } == b.map { Array($0.unicodeScalars) }
  }

  /// The URL that the view opens for the destination, when a paste may link to it: an http, https, or mailto URL,
  /// or a link to a session. `URL(string:)` percent-encodes a character that no URL may hold, such as a trailing
  /// space, which an HTML reader would drop.
  private static func href(for destination: String) -> String? {
    guard let url = URL(string: destination) else { return nil }
    let web = url.scheme.map { ["http", "https", "mailto"].contains($0.lowercased()) } ?? false
    return web || SessionLink.target(from: url) != nil ? url.absoluteString : nil
  }
}
