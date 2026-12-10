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
        // This runs before `replaceHTML`, because it frees text nodes and `unlinked` holds text nodes.
        cmark_consolidate_text_nodes(document)
        var unlinked = replaceHTML(in: document)
        joinSiblings(in: document, &unlinked)
        replaceImages(in: document)
        labelEmptyLinks(in: document)
        linkReferences(in: document, except: unlinked)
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

  /// Joins sibling text nodes that are both in `unlinked` or both outside it, and sibling spans of one style, as
  /// the app's view joins runs of one style. A reference that a removed tag or comment split is then one node.
  private static func joinSiblings(in document: Node, _ unlinked: inout Set<Node>) {
    for node in nodes(in: document, ofType: nil) {
      let type = cmark_node_get_type(node)
      guard let before = cmark_node_previous(node), cmark_node_get_type(before) == type else { continue }
      if type == CMARK_NODE_TEXT, unlinked.contains(before) == unlinked.contains(node) {
        cmark_node_set_literal(node, [before, node].map { MarkdownBlock.string(cmark_node_get_literal($0)) }.joined())
        unlinked.remove(before)
      } else if ["emph", "strong", "strikethrough"].contains(MarkdownBlock.string(cmark_node_get_type_string(node))) {
        while let child = cmark_node_last_child(before), cmark_node_prepend_child(node, child) == 1 {}
      } else {
        continue
      }
      cmark_node_free(before)
    }
  }

  /// Links each owner/repo#N reference that `GitHubRef` finds, as the app's Markdown view links it. A bare `#N`
  /// names no repository here, so it stays text. The boundary rules read the text on each side of a reference
  /// even when that text sits in another node of the same block. Text in `unlinked` gets no link.
  private static func linkReferences(in document: Node, except unlinked: Set<Node>) {
    var scalars: [Unicode.Scalar] = []
    var texts: [(node: Node, range: Range<Int>)] = []
    for node in nodes(in: document, ofType: nil) {
      guard isInline(node) else {
        scalars.append("\n")
        continue
      }
      let type = cmark_node_get_type(node)
      let start = scalars.count
      if type == CMARK_NODE_SOFTBREAK || type == CMARK_NODE_LINEBREAK {
        scalars.append("\n")
      } else {
        scalars.append(contentsOf: MarkdownBlock.string(cmark_node_get_literal(node)).unicodeScalars)
      }
      if type == CMARK_NODE_TEXT, outerLink(node) == nil, !unlinked.contains(node) {
        texts.append((node, start..<scalars.count))
      }
    }
    for (node, range) in texts {
      let references = GitHubRef.spans(in: range, scalars, repo: nil).compactMap {
        span -> (Range<Int>, GitHubRef)? in
        guard !span.isURL, case .reference(let ref)? = span.mention else { return nil }
        return (span.range, ref)
      }
      guard !references.isEmpty else { continue }
      func slice(_ range: Range<Int>) -> Node? { text(String(String.UnicodeScalarView(scalars[range]))) }
      var rest = range.lowerBound
      for (span, ref) in references {
        if rest < span.lowerBound { insert(slice(rest..<span.lowerBound), before: node) }
        let link = cmark_node_new(CMARK_NODE_LINK)
        cmark_node_set_url(link, ref.url.absoluteString)
        cmark_node_append_child(link, slice(span))
        if !insert(link, before: node) { insert(slice(span), before: node) }
        rest = span.upperBound
      }
      cmark_node_set_literal(node, String(String.UnicodeScalarView(scalars[rest..<range.upperBound])))
    }
  }

  /// Replaces each image with a link to its source that shows its alt text. An image inside a link becomes its
  /// alt text, because a link inside a link is not valid HTML. A link in the alt text becomes its text for the
  /// same reason. A footnote reference renders as a link, so it moves to after the link or image that holds it.
  private static func replaceImages(in document: Node) {
    for note in nodes(in: document, ofType: CMARK_NODE_FOOTNOTE_REFERENCE).reversed() {
      if let link = outerLink(note) { cmark_node_insert_after(link, note) }
    }
    for image in nodes(in: document, ofType: CMARK_NODE_IMAGE) {
      for link in nodes(in: image, ofType: CMARK_NODE_LINK) { unwrap(link) }
      var link: Node?
      if outerLink(image) == nil, let new = cmark_node_new(CMARK_NODE_LINK) {
        cmark_node_set_url(new, cmark_node_get_url(image))
        cmark_node_set_title(new, cmark_node_get_title(image))
        if insert(new, before: image) { link = new }
      }
      unwrap(image, into: link)
    }
  }

  /// Moves the node's children into `parent`, or to the node's own place when `parent` is nil, and frees the node.
  private static func unwrap(_ node: Node, into parent: Node? = nil) {
    while let child = cmark_node_first_child(node) {
      let moved =
        if let parent { cmark_node_append_child(parent, child) } else { cmark_node_insert_before(node, child) }
      // Freeing a child that does not fit unlinks it, so the loop always ends.
      if moved != 1 { cmark_node_free(child) }
    }
    cmark_node_free(node)
  }

  /// Gives a link without visible text its URL as its only text, because such an anchor disappears from a paste.
  private static func labelEmptyLinks(in document: Node) {
    for link in nodes(in: document, ofType: CMARK_NODE_LINK) where label(link).allSatisfy(\.isWhitespace) {
      let url = MarkdownBlock.string(cmark_node_get_url(link))
      guard !url.isEmpty, let shown = text(url) else { continue }
      while let child = cmark_node_first_child(link) { cmark_node_free(child) }
      cmark_node_append_child(link, shown)
    }
  }

  /// Replaces raw HTML with its text, so that neither renderer drops the text. A tag that HTML defines drops out.
  /// A comment drops out. A break or block tag becomes a line break, or a space where a line break does not fit.
  /// An `<img>` becomes its alt text. An unknown tag, such as the `<T>` in `Array<T>`, stays as text. An HTML
  /// block becomes paragraphs, and its `<pre>` text becomes a code block. Returns the text nodes inside a raw
  /// `<a>` or code tag, which the app's view never links to an issue.
  @discardableResult
  private static func replaceHTML(in document: Node) -> Set<Node> {
    var unlinked: Set<Node> = []
    var reader = RawHTML()
    for node in nodes(in: document, ofType: nil) {
      let type = cmark_node_get_type(node)
      // cmark-gfm gives each inline tag as its own node, so one reader counts the open tags of a block.
      if !isInline(node) { reader = RawHTML() }
      if type == CMARK_NODE_TEXT, !reader.linkable { unlinked.insert(node) }
      guard type == CMARK_NODE_HTML_INLINE || type == CMARK_NODE_HTML_BLOCK else { continue }
      let isBlock = type == CMARK_NODE_HTML_BLOCK
      var paragraph: Node?
      var breakPending = false
      for part in reader.parts(MarkdownBlock.string(cmark_node_get_literal(node))) {
        guard case .text(var string, let linkable, let preformatted) = part else {
          if isBlock {
            breakPending = paragraph != nil
          } else if !insert(cmark_node_new(CMARK_NODE_LINEBREAK), before: node) {
            insert(text(" "), before: node)
          }
          continue
        }
        if isBlock, preformatted {
          if !string.hasSuffix("\n") { string += "\n" }
          let code = cmark_node_new(CMARK_NODE_CODE_BLOCK)
          cmark_node_set_literal(code, string)
          insert(code, before: node)
          paragraph = nil
          breakPending = false
          continue
        }
        guard let new = text(string) else { continue }
        if isBlock {
          if paragraph == nil, let block = cmark_node_new(CMARK_NODE_PARAGRAPH), insert(block, before: node) {
            paragraph = block
          }
          if breakPending { cmark_node_append_child(paragraph, cmark_node_new(CMARK_NODE_LINEBREAK)) }
          breakPending = false
          guard cmark_node_append_child(paragraph, new) == 1 else {
            cmark_node_free(new)
            continue
          }
        } else if cmark_node_insert_before(node, new) != 1 {
          cmark_node_free(new)
          continue
        }
        if !linkable { unlinked.insert(new) }
      }
      cmark_node_free(node)
    }
    return unlinked
  }

  /// Reads the text that raw HTML shows, one node's HTML at a time.
  private struct RawHTML {
    enum Part {
      case text(String, linkable: Bool, preformatted: Bool)
      case lineBreak
    }

    /// The open `<a>` and code tags, innermost last, each with whether its text gets no issue link. A closing tag
    /// closes the innermost open tag of its name, as in the app's view.
    private var open: [(name: String, unlinked: Bool)] = []
    private var preformatted: Bool { open.contains { $0.name == "pre" } }

    /// Whether the text that follows sits outside every open `<a href>` and code tag.
    var linkable: Bool { !open.contains { $0.unlinked } }

    /// The text and line breaks of `html`. Text outside `<pre>` has no space at either end of a line.
    mutating func parts(_ html: String) -> [Part] {
      var parts: [Part] = []
      // HTML drops a newline that follows `<pre>`.
      let html = html.replacingOccurrences(of: #"(?i)(<pre(\s[^>]*)?>)\n"#, with: "$1", options: .regularExpression)
      for token in HTML.tokens(html) {
        switch token {
        case .text(let value):
          let value = HTML.decode(value)
          add(preformatted ? value : HTML.collapsed(value), to: &parts)
        case .literal(let value):
          add(value, to: &parts)
        case .tag(let tag):
          let wasPreformatted = preformatted
          if tag.closing {
            if let index = open.lastIndex(where: { $0.name == tag.name }) { open.remove(at: index) }
          } else if !tag.selfClosing, tag.name == "a" || HTML.styles[tag.name] == .code {
            open.append((tag.name, tag.name != "a" || tag.attributes["href"] != nil))
          }
          if tag.name == "img" {
            add(tag.attributes["alt"] ?? "", to: &parts)
          } else if HTML.breaks.contains(tag.name) || HTML.blocks.contains(tag.name) {
            if wasPreformatted, preformatted {
              add("\n", to: &parts)
            } else {
              Self.endLine(&parts)
              parts.append(.lineBreak)
            }
          }
        }
      }
      Self.endLine(&parts)
      return parts
    }

    private func add(_ string: String, to parts: inout [Part]) {
      var string = string
      if preformatted {
        if case .text(let before, _, true)? = parts.last {
          parts[parts.count - 1] = .text(before + string, linkable: linkable, preformatted: true)
          return
        }
      } else if string.hasPrefix(" ") {
        switch parts.last {
        case .text(let before, _, _)? where !before.hasSuffix(" "): break
        default: string.removeFirst()
        }
      }
      if !string.isEmpty { parts.append(.text(string, linkable: linkable, preformatted: preformatted)) }
    }

    /// Removes the space that ends a line.
    private static func endLine(_ parts: inout [Part]) {
      guard case .text(var string, let linkable, false)? = parts.last, string.hasSuffix(" ") else { return }
      string.removeLast()
      parts.removeLast()
      if !string.isEmpty { parts.append(.text(string, linkable: linkable, preformatted: false)) }
    }
  }

  private static func appendURLs(in document: Node) {
    // In reverse, so a label that the loop removes holds no node that the loop has yet to read.
    for node in nodes(in: document, ofType: nil).reversed() {
      let type = cmark_node_get_type(node)
      // An image in a link, or a link in an image's alt text, is text of the outer link.
      guard type == CMARK_NODE_LINK || type == CMARK_NODE_IMAGE, outerLink(node) == nil else { continue }
      let url = MarkdownBlock.string(cmark_node_get_url(node))
      let label = label(node)
      // The autolink extension links `www.x` to `http://www.x` and `me@x` to `mailto:me@x`.
      let autolinked =
        (label.hasPrefix("www.") && url == "http://" + label) || (label.contains("@") && url == "mailto:" + label)
      guard !url.isEmpty, url != label, !autolinked else { continue }
      let blank = label.allSatisfy(\.isWhitespace)
      while blank, let child = cmark_node_first_child(node) { cmark_node_free(child) }
      insert(text(blank ? url : " (\(url))"), after: node)
    }
  }

  private static func label(_ node: Node) -> String {
    nodes(in: node, ofType: nil).map { MarkdownBlock.string(cmark_node_get_literal($0)) }.joined()
  }

  /// cmark-gfm sets this bit in the type of every inline node.
  private static func isInline(_ node: Node) -> Bool { cmark_node_get_type(node).rawValue & 0x4000 != 0 }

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

  /// The outermost link or image that holds `node`.
  private static func outerLink(_ node: Node) -> Node? {
    var outer: Node?
    var parent = cmark_node_parent(node)
    while let ancestor = parent {
      let type = cmark_node_get_type(ancestor)
      if type == CMARK_NODE_LINK || type == CMARK_NODE_IMAGE { outer = ancestor }
      parent = cmark_node_parent(ancestor)
    }
    return outer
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
