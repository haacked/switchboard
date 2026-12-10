import Foundation
import cmark_gfm

/// A Markdown draft as the clipboard carries it: an HTML page for apps that paste rich text, and plain text without
/// Markdown syntax for the rest. Slack pastes the plain text when it looks like Markdown, so the plain text holds
/// no backticks and no `[text](url)`.
public enum MarkdownCopy {
  /// The draft as a full HTML page. An image becomes a link to its source, so importing the page never loads a
  /// remote resource. An owner/repo#N reference outside code and links becomes a link to that issue or pull
  /// request, as GitHub links it. A line break shows as a break, as the app's own view shows it.
  public static func html(_ markdown: String) -> String {
    let body =
      MarkdownBlock.withDocument(markdown) { document in
        replaceHTML(in: document)
        cmark_consolidate_text_nodes(document)
        linkReferences(in: document)
        replaceImages(in: document)
        return render(cmark_render_html(document, CMARK_OPT_HARDBREAKS, nil))
      } ?? ""
    return #"<html><head><meta charset="utf-8"></head><body>"# + "\n" + body + "</body></html>"
  }

  /// The draft without Markdown syntax. A link or image whose text is not its URL becomes `text (url)`.
  public static func plainText(_ markdown: String) -> String {
    var text =
      MarkdownBlock.withDocument(markdown) { document in
        replaceHTML(in: document)
        appendURLs(in: document)
        return render(cmark_render_plaintext(document, CMARK_OPT_DEFAULT, 0))
      } ?? markdown
    while text.hasSuffix("\n") { text.removeLast() }
    return text
  }

  /// Links each owner/repo#N reference that `GitHubRef` finds, as the app's Markdown view links it. A bare `#N`
  /// names no repository here, so it stays text.
  private static func linkReferences(in document: Node) {
    for node in nodes(in: document, ofType: CMARK_NODE_TEXT) where !isInLink(node) {
      let scalars = Array(MarkdownBlock.string(cmark_node_get_literal(node)).unicodeScalars)
      let references = GitHubRef.spans(in: 0..<scalars.count, scalars, repo: nil).compactMap {
        span -> (Range<Int>, GitHubRef)? in
        guard !span.isURL, case .reference(let ref)? = span.mention else { return nil }
        return (span.range, ref)
      }
      guard !references.isEmpty else { continue }
      func slice(_ range: Range<Int>) -> Node? { text(String(String.UnicodeScalarView(scalars[range]))) }
      var rest = 0
      for (range, ref) in references {
        if rest < range.lowerBound { insert(slice(rest..<range.lowerBound), before: node) }
        let link = cmark_node_new(CMARK_NODE_LINK)
        cmark_node_set_url(link, ref.url.absoluteString)
        cmark_node_append_child(link, slice(range))
        if !insert(link, before: node) { insert(slice(range), before: node) }
        rest = range.upperBound
      }
      cmark_node_set_literal(node, String(String.UnicodeScalarView(scalars[rest...])))
    }
  }

  /// Replaces each image with a link to its source that shows its alt text. An image inside a link becomes its
  /// alt text, because a link inside a link is not valid HTML.
  private static func replaceImages(in document: Node) {
    for image in nodes(in: document, ofType: CMARK_NODE_IMAGE) {
      var link: Node?
      if !isInLink(image), let new = cmark_node_new(CMARK_NODE_LINK) {
        cmark_node_set_url(new, cmark_node_get_url(image))
        cmark_node_set_title(new, cmark_node_get_title(image))
        if insert(new, before: image) { link = new }
      }
      while let child = cmark_node_first_child(image) {
        let moved =
          if let link { cmark_node_append_child(link, child) } else { cmark_node_insert_before(image, child) }
        // Freeing a child that does not fit unlinks it, so the loop always ends.
        if moved != 1 { cmark_node_free(child) }
      }
      cmark_node_free(image)
    }
  }

  /// Replaces raw HTML with its text, so that neither renderer drops the text. A tag that HTML defines drops out.
  /// A comment drops out. A break or block tag becomes a line break. An unknown tag, such as the `<T>` in
  /// `Array<T>`, stays as text. An HTML block becomes a paragraph.
  private static func replaceHTML(in document: Node) {
    for node in nodes(in: document, ofType: nil) {
      let type = cmark_node_get_type(node)
      guard type == CMARK_NODE_HTML_INLINE || type == CMARK_NODE_HTML_BLOCK else { continue }
      var lines = shownLines(MarkdownBlock.string(cmark_node_get_literal(node)))
      if type == CMARK_NODE_HTML_BLOCK {
        lines = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if !lines.isEmpty, let paragraph = cmark_node_new(CMARK_NODE_PARAGRAPH) {
          appendLines(lines) { line in
            if let line, cmark_node_append_child(paragraph, line) != 1 { cmark_node_free(line) }
          }
          insert(paragraph, before: node)
        }
      } else {
        appendLines(lines) { _ = insert($0, before: node) }
      }
      cmark_node_free(node)
    }
  }

  /// The text that raw HTML shows, split at its line breaks.
  private static func shownLines(_ html: String) -> [String] {
    var shown = ""
    for token in HTML.tokens(html) {
      switch token {
      case .text(let value): shown += HTML.collapsed(HTML.decode(value))
      case .literal(let value): shown += value
      case .tag(let tag) where HTML.breaks.contains(tag.name) || HTML.blocks.contains(tag.name): shown += "\n"
      case .tag: break
      }
    }
    return shown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
  }

  /// Adds a text node for each non-empty line, with a line break between lines. `add` frees a node that it
  /// cannot place.
  private static func appendLines(_ lines: [String], _ add: (Node?) -> Void) {
    for (index, line) in lines.enumerated() {
      if index > 0 { add(cmark_node_new(CMARK_NODE_LINEBREAK)) }
      if !line.isEmpty { add(text(line)) }
    }
  }

  private static func appendURLs(in document: Node) {
    for node in nodes(in: document, ofType: nil) {
      let type = cmark_node_get_type(node)
      guard type == CMARK_NODE_LINK || type == CMARK_NODE_IMAGE else { continue }
      let url = MarkdownBlock.string(cmark_node_get_url(node))
      let label = nodes(in: node, ofType: nil).map { MarkdownBlock.string(cmark_node_get_literal($0)) }.joined()
      // The autolink extension links `www.x` to `http://www.x` and `me@x` to `mailto:me@x`.
      guard !url.isEmpty, url != label, url != "mailto:" + label, url != "http://" + label else { continue }
      insert(text(" (\(url))"), after: node)
    }
  }

  /// The nodes under `root` of `type`, or every node when `type` is nil, collected before a caller changes the tree.
  private static func nodes(in root: Node, ofType type: cmark_node_type?) -> [Node] {
    guard let iterator = cmark_iter_new(root) else { return [] }
    defer { cmark_iter_free(iterator) }
    var found: [Node] = []
    while case let event = cmark_iter_next(iterator), event != CMARK_EVENT_DONE {
      guard event == CMARK_EVENT_ENTER, let node = cmark_iter_get_node(iterator), node != root else { continue }
      if type == nil || cmark_node_get_type(node) == type { found.append(node) }
    }
    return found
  }

  private static func isInLink(_ node: Node) -> Bool {
    var parent = cmark_node_parent(node)
    while let ancestor = parent {
      let type = cmark_node_get_type(ancestor)
      if type == CMARK_NODE_LINK || type == CMARK_NODE_IMAGE { return true }
      parent = cmark_node_parent(ancestor)
    }
    return false
  }

  /// Inserts `new` before `node`, or frees it when `node`'s parent cannot hold it.
  @discardableResult
  private static func insert(_ new: Node?, before node: Node) -> Bool {
    guard let new else { return false }
    if cmark_node_insert_before(node, new) == 1 { return true }
    cmark_node_free(new)
    return false
  }

  private static func insert(_ new: Node?, after node: Node) {
    guard let new else { return }
    if cmark_node_insert_after(node, new) != 1 { cmark_node_free(new) }
  }

  private static func text(_ literal: some StringProtocol) -> Node? {
    let node = cmark_node_new(CMARK_NODE_TEXT)
    cmark_node_set_literal(node, String(literal))
    return node
  }

  private static func render(_ output: UnsafeMutablePointer<CChar>?) -> String {
    guard let output else { return "" }
    defer { free(output) }
    return String(cString: output)
  }
}
