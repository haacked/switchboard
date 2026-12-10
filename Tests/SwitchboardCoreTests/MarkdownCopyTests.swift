import Foundation
import Testing

@testable import SwitchboardCore

/// The part of the page between `<body>` and `</body>`. It is empty when the page has no body, so a fragment
/// check never passes on a page that lacks one.
private func body(_ markdown: String) -> String {
  let html = MarkdownCopy.html(markdown)
  guard let start = html.range(of: "<body>"), let end = html.range(of: "</body>", options: .backwards),
    start.upperBound <= end.lowerBound
  else { return "" }
  return String(html[start.upperBound..<end.lowerBound])
}

/// The anchor that GitHub makes for an owner/repo#N reference.
private func reference(_ owner: String, _ repo: String, _ number: Int) -> String {
  #"<a href="https://github.com/\#(owner)/\#(repo)/issues/\#(number)">\#(owner)/\#(repo)#\#(number)</a>"#
}

private func count(of fragment: String, in text: String) -> Int {
  text.components(separatedBy: fragment).count - 1
}

/// `MarkdownCopy.html` renders a draft as a full HTML page for the rich text clipboard types.
@Suite struct MarkdownCopyHTMLTests {
  @Test func wrapsTheContentInAPageWithAUTF8Charset() {
    let html = MarkdownCopy.html("hello")

    #expect(html.hasPrefix("<html>"))
    #expect(html.contains("<head>"))
    #expect(html.contains(#"<meta charset="utf-8">"#))
    #expect(html.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("</html>"))
  }

  @Test func putsTheRenderedContentInTheBody() {
    #expect(body("hello").contains("<p>hello</p>"))
  }

  @Test func rendersAnEmptyDraftAsAPage() {
    let html = MarkdownCopy.html("")

    #expect(html.hasPrefix("<html>"))
    #expect(html.contains("<body>"))
  }

  @Test(arguments: [
    (
      "[a link](https://github.com/PostHog/posthog/pull/131397)",
      #"<a href="https://github.com/PostHog/posthog/pull/131397">a link</a>"#
    ),
    ("<https://example.com/x>", #"<a href="https://example.com/x">https://example.com/x</a>"#),
    ("see https://example.com/x now", #"<a href="https://example.com/x">https://example.com/x</a>"#),
    ("[`sb ls`](https://example.com/x)", #"<a href="https://example.com/x"><code>sb ls</code></a>"#),
    ("[t](https://example.com/?a=1&b=2)", #"<a href="https://example.com/?a=1&amp;b=2">t</a>"#),
  ])
  func rendersLinksAsAnchors(_ markdown: String, _ anchor: String) {
    #expect(body(markdown).contains(anchor))
  }

  @Test func rendersACodeSpan() {
    #expect(body("Run `bin/test --filter X` now").contains("<code>bin/test --filter X</code>"))
  }

  @Test func rendersAFencedCodeBlockWithItsIndentation() {
    let html = body("```swift\nfunc f() {\n    return 1\n}\n```")

    #expect(html.contains("<pre"))
    #expect(html.contains("<code"))
    #expect(html.contains("func f() {\n    return 1\n}"))
    #expect(html.contains("swift"))
  }

  @Test func rendersABlockQuoteWithItsNestedContent() {
    let html = body("> first *line*\n>\n> - an [item](https://example.com/i)\n>\n> > inner")

    #expect(html.contains("<blockquote>"))
    #expect(html.contains("<em>line</em>"))
    #expect(html.contains("<ul>"))
    #expect(html.contains(#"<a href="https://example.com/i">item</a>"#))
    #expect(count(of: "<blockquote>", in: html) == 2)
  }

  @Test(arguments: [
    ("**bold**", "<strong>bold</strong>"),
    ("*em*", "<em>em</em>"),
    ("_em_", "<em>em</em>"),
    ("~~gone~~", "<del>gone</del>"),
  ])
  func rendersInlineStyles(_ markdown: String, _ fragment: String) {
    #expect(body(markdown).contains(fragment))
  }

  @Test func rendersABulletedList() {
    let html = body("- one\n- two")

    #expect(html.contains("<ul>"))
    #expect(html.contains("<li>one</li>"))
    #expect(html.contains("<li>two</li>"))
  }

  @Test func rendersANumberedList() {
    let html = body("1. first\n2. second")

    #expect(html.contains("<ol>"))
    #expect(html.contains("<li>first</li>"))
  }

  @Test func rendersATaskListItemAsACheckbox() {
    #expect(body("- [ ] todo\n- [x] done").contains("checkbox"))
  }

  @Test func rendersATable() {
    let html = body("| a | b |\n| - | - |\n| 1 | 2 |")

    #expect(html.contains("<table>"))
    #expect(html.contains("<td>1</td>"))
  }

  @Test func escapesAngleBracketsAndAmpersandsInText() {
    #expect(body("a < b & c").contains("a &lt; b &amp; c"))
  }

  @Test(arguments: [
    "before <script>alert(1)</script> after",
    "<script>alert(1)</script>",
    "some <b>bold</b> text",
    "<div>\n<b>block</b>\n</div>",
    "<iframe src=\"https://example.com\"></iframe>",
  ])
  func omitsRawHTML(_ markdown: String) {
    let html = body(markdown)

    #expect(!html.contains("<script"))
    #expect(!html.contains("<b>"))
    #expect(!html.contains("<div"))
    #expect(!html.contains("<iframe"))
  }

  /// Raw HTML shows as its text. A tag that HTML defines drops out. An unknown tag stays as text. A comment drops
  /// out.
  @Test(arguments: [
    ("Use Array<T> here", "<p>Use Array&lt;T&gt; here</p>"),
    ("some <b>bold</b> text", "<p>some bold text</p>"),
    ("before <!-- note --> after", "<p>before  after</p>"),
    ("one<br>two", "<p>one<br />\ntwo</p>"),
    ("<details>\n<summary>More</summary>\n\nHidden text\n</details>", "<p>More</p>"),
    ("- <div>in a list</div>", "<li>in a list</li>"),
  ])
  func showsRawHTMLAsItsText(_ markdown: String, _ fragment: String) {
    #expect(body(markdown).contains(fragment))
  }

  /// A table cell cannot hold a line break, so a `<br>` in one becomes a space.
  @Test func separatesTheLinesOfATableCellWithASpace() {
    let markdown = "| States |\n| --- |\n| Closed<br>Open |"

    #expect(body(markdown).contains("<td>Closed Open</td>"))
    #expect(MarkdownCopy.plainText(markdown).contains("Closed Open"))
  }

  @Test(arguments: [
    "<pre>\nline1\n    indented\n</pre>",
    "<pre><code>line1\n    indented</code></pre>",
    "> <pre>\n> line1\n>     indented\n> </pre>",
  ])
  func keepsTheLinesOfPreformattedHTML(_ markdown: String) {
    #expect(body(markdown).contains("<pre><code>line1\n    indented\n</code></pre>"))
    #expect(MarkdownCopy.plainText(markdown) == "line1\n    indented")
  }

  @Test func keepsTheTextAroundPreformattedHTML() {
    let markdown = "<div>before<pre>a\n  b</pre>after</div>"

    #expect(body(markdown).contains("<p>before</p>\n<pre><code>a\n  b\n</code></pre>\n<p>after</p>"))
    #expect(MarkdownCopy.plainText(markdown) == "before\n\na\n  b\n\nafter")
  }

  /// A `<pre>` inside a paragraph starts a line, as the app's view shows it.
  @Test func startsALineAtPreformattedHTMLInAParagraph() {
    let markdown = "Before <pre>one    two</pre> after"

    #expect(body(markdown).contains("<br />\none    two<br />\n"))
    #expect(MarkdownCopy.plainText(markdown).contains("\none    two\n"))
  }

  /// HTML drops only the newline that follows `<pre>` in the source.
  @Test(arguments: [
    "<pre><br>first\nsecond</pre>",
    "<pre><code>\nfirst\nsecond</code></pre>",
    "<pre><!--note-->\nfirst\nsecond</pre>",
    "<pre>\n<br>first\nsecond</pre>",
  ])
  func keepsALeadingBreakInPreformattedHTML(_ markdown: String) {
    #expect(body(markdown).contains("<pre><code>\nfirst\nsecond\n</code></pre>"))
    #expect(MarkdownCopy.plainText(markdown).contains("\nfirst\nsecond"))
  }

  @Test(arguments: [
    ("<img alt=\"logo\" src=\"https://example.org/logo.png\">", "logo"),
    ("see <img alt=\"logo\" src=\"https://example.org/logo.png\"> here", "see logo here"),
    ("<p>see <img src=\"https://example.org/logo.png\" alt='the logo'></p>", "see the logo"),
  ])
  func showsARawHTMLImageAsItsAltText(_ markdown: String, _ text: String) {
    #expect(body(markdown).contains("<p>\(text)</p>"))
    #expect(MarkdownCopy.plainText(markdown) == text)
  }

  /// cmark's safe mode drops a link destination with a scheme that runs code.
  @Test func dropsAJavaScriptLinkDestination() {
    #expect(!body("[x](javascript:alert(1))").contains("javascript:"))
  }

  @Test func rendersAnImageAsALinkToItsSource() {
    #expect(
      body("![alt text](https://example.com/a.png)").contains(#"<a href="https://example.com/a.png">alt text</a>"#))
  }

  /// An anchor without text disappears from a rich-text paste, so the URL is the text.
  @Test(arguments: [
    ("![](https://example.org/chart.png)", "https://example.org/chart.png"),
    ("[![](https://example.org/b.svg)](https://example.org)", "https://example.org"),
    ("[](https://example.org/page)", "https://example.org/page"),
  ])
  func showsALinkWithoutTextAsItsURL(_ markdown: String, _ url: String) {
    #expect(body(markdown).contains(#"<a href="\#(url)">\#(url)</a>"#))
    #expect(MarkdownCopy.plainText(markdown) == url)
  }

  /// The URL replaces a label that shows nothing, so the label's spaces and line breaks leave the paste.
  @Test(arguments: [
    "![ ](chart.png)", "[ ](chart.png)", "![\n](chart.png)", "[ ` ` ](chart.png)", "[<b> </b>](chart.png)",
  ])
  func showsALinkWithOnlySpacesAsItsURL(_ markdown: String) {
    #expect(body("See \(markdown) now").contains(#"<p>See <a href="chart.png">chart.png</a> now</p>"#))
    #expect(MarkdownCopy.plainText("See \(markdown) now") == "See chart.png now")
  }

  /// cmark-gfm renders a footnote reference as an anchor, and an anchor cannot hold an anchor. The reference
  /// keeps its id, which the footnote's return link names.
  @Test(arguments: [
    ("![see[^n]](https://example.org/chart.png)", "see"),
    ("![[^n]](https://example.org/chart.png)", "https://example.org/chart.png"),
    ("[see[^n]](https://example.org/chart.png)", "see"),
    ("[![see[^n]](https://example.org/b.svg)](https://example.org/chart.png)", "see"),
  ])
  func movesAFootnoteReferenceOutOfALink(_ markdown: String, _ label: String) {
    let html = body(markdown + "\n\n[^n]: note")

    #expect(html.contains(#"<a href="https://example.org/chart.png">\#(label)</a><sup"#))
    #expect(html.contains(#"id="fnref-n""#))
    #expect(html.contains(##"href="#fnref-n""##))
  }

  /// A link in an image's alt text becomes its text, so the image's link is the only link.
  @Test func rendersALinkInAltTextAsItsText() {
    let html = body("![see [docs](https://example.org/docs) here](https://example.org/chart.png)")

    #expect(html.contains(#"<a href="https://example.org/chart.png">see docs here</a>"#))
    #expect(!html.contains("example.org/docs"))
  }

  /// A link cannot hold a link, so an image inside one becomes its alt text.
  @Test func rendersAnImageInsideALinkAsItsAltText() {
    #expect(
      body("[![badge](https://example.com/b.svg)](https://example.com)").contains(
        #"<a href="https://example.com">badge</a>"#))
  }

  /// A single newline inside a paragraph stays a line break, as the app's own view shows it.
  @Test func rendersANewlineInAParagraphAsALineBreak() {
    #expect(body("line one\nline two").contains("<p>line one<br />\nline two</p>"))
  }

  /// Importing the HTML must never load a remote resource, so no shape of image may become an `<img>`.
  @Test(arguments: [
    "![alt](https://example.com/a.png)",
    "![alt][r]\n\n[r]: https://example.com/a.png",
    "- ![alt](https://example.com/a.png)",
    "| a |\n| - |\n| ![alt](https://example.com/a.png) |",
    "> ![alt](https://example.com/a.png)",
    "[![badge](https://example.com/b.svg)](https://example.com)",
    "<img src=\"https://example.com/a.png\">",
    "text <img src=\"https://example.com/a.png\"> text",
  ])
  func neverRendersAnImageElement(_ markdown: String) {
    let html = MarkdownCopy.html(markdown)

    #expect(!html.contains("<img"))
    #expect(!html.contains("src="))
  }
}

/// `MarkdownCopy.html` links owner/repo#N references to GitHub the way GitHub does.
@Suite struct MarkdownCopyReferenceTests {
  @Test func linksAReferenceToItsGitHubIssue() {
    #expect(
      body("Blocked on PostHog/posthog-private#2107 for now").contains(
        #"<a href="https://github.com/PostHog/posthog-private/issues/2107">PostHog/posthog-private#2107</a>"#))
  }

  static let positions: [(markdown: String, fragment: String)] = [
    ("PostHog/posthog#5 is done", "<p>\(reference("PostHog", "posthog", 5)) is done</p>"),
    ("Done in PostHog/posthog#5", "<p>Done in \(reference("PostHog", "posthog", 5))</p>"),
    ("Fixed in PostHog/posthog#5.", "<p>Fixed in \(reference("PostHog", "posthog", 5)).</p>"),
    ("PostHog/posthog#5, then more", "<p>\(reference("PostHog", "posthog", 5)), then more</p>"),
    ("See (PostHog/posthog#5) here", "(\(reference("PostHog", "posthog", 5)))"),
    ("haacked/switchboard#776", reference("haacked", "switchboard", 776)),
    ("my-org/repo_name#3", reference("my-org", "repo_name", 3)),
    ("vercel/next.js#4", reference("vercel", "next.js", 4)),
  ]

  @Test(arguments: positions)
  func linksAReferenceInItsPosition(_ markdown: String, _ fragment: String) {
    #expect(body(markdown).contains(fragment))
  }

  /// The text around a reference stays, including the text of a styled reference inside a link.
  @Test(arguments: [
    (
      "[**PostHog/posthog#1**](https://example.com)",
      #"<a href="https://example.com"><strong>PostHog/posthog#1</strong></a>"#
    ),
    ("a_b PostHog/posthog#1 c_d", "<p>a_b \(reference("PostHog", "posthog", 1)) c_d</p>"),
  ])
  func keepsTheTextAroundAReference(_ markdown: String, _ fragment: String) {
    #expect(body(markdown).contains(fragment))
  }

  @Test func linksEveryReferenceInAParagraph() {
    let html = body("PostHog/posthog#1 and PostHog/posthog-js#2, also haacked/switchboard#3.")

    #expect(
      html.contains(
        "<p>\(reference("PostHog", "posthog", 1)) and \(reference("PostHog", "posthog-js", 2)), also "
          + "\(reference("haacked", "switchboard", 3)).</p>"))
  }

  /// A reference is plain text wherever it sits, so the containers around it don't stop the link.
  @Test(arguments: [
    "**PostHog/posthog#5**",
    "*PostHog/posthog#5*",
    "- PostHog/posthog#5",
    "1. PostHog/posthog#5",
    "> PostHog/posthog#5",
    "## PostHog/posthog#5",
    "| a |\n| - |\n| PostHog/posthog#5 |",
    "~~PostHog/posthog#5~~",
  ])
  func linksAReferenceInsideAContainer(_ markdown: String) {
    #expect(body(markdown).contains(reference("PostHog", "posthog", 5)))
  }

  @Test(arguments: [
    "`PostHog/posthog#1`",
    "Run `see PostHog/posthog#1` now",
    "```\nPostHog/posthog#1\n```",
    "```text\nsee PostHog/posthog#1\n```",
    "    PostHog/posthog#1",
    "> ```\n> PostHog/posthog#1\n> ```",
    "- `PostHog/posthog#1`",
  ])
  func doesNotLinkAReferenceInCode(_ markdown: String) {
    let html = body(markdown)

    #expect(html.contains("PostHog/posthog#1"))
    #expect(!html.contains("/issues/"))
  }

  @Test(arguments: [
    ("[PostHog/posthog#1](https://example.com)", "https://example.com"),
    ("[see PostHog/posthog#1 here](https://example.com)", "https://example.com"),
    ("<https://example.com/PostHog/posthog#1>", "https://example.com/PostHog/posthog#1"),
    ("see https://example.com/PostHog/posthog#1 now", "https://example.com/PostHog/posthog#1"),
    ("![PostHog/posthog#1](https://example.com/a.png)", "https://example.com/a.png"),
  ])
  func doesNotLinkAReferenceInTheTextOfALink(_ markdown: String, _ href: String) {
    let html = body(markdown)

    #expect(count(of: "<a ", in: html) == 1)
    #expect(html.contains(#"href="\#(href)""#))
    #expect(!html.contains("/issues/"))
  }

  /// The boundary rules read the text of the neighboring span, as the app's Markdown view reads it.
  @Test(arguments: [
    "Use **o/r#12**3",
    "x**o/r#12**",
    "**o/r#12**`3`",
    "a/*o/r#12*",
    "o/r#12[](3)",
    "o/r#12![](3)",
    "*o/*<!--note-->**r#12**",
  ])
  func doesNotLinkAPartOfATokenThatContinuesInTheNextSpan(_ markdown: String) {
    #expect(!body(markdown).contains("/issues/"))
  }

  /// A removed tag or comment leaves no mark in the paste, so the text on each side of it is one token.
  @Test(arguments: [
    ("See o/<!--note-->r#12.", 12),
    ("o/<span>r</span>#12", 12),
    ("o/r#12<b>3</b>", 123),
    ("<a id=\"bookmark\">o/r#12</a>", 12),
    ("<a>o/</a>r#12", 12),
    ("*o/*<!--note-->*r#12*", 12),
    ("**o/**<span></span>**r#12**", 12),
    ("~~o/~~<!--note-->~~r#12~~", 12),
    ("***o/***<!--note-->***r#12***", 12),
  ])
  func linksAReferenceThatRemovedHTMLSplits(_ markdown: String, _ number: Int) {
    #expect(body(markdown).contains(reference("o", "r", number)))
  }

  @Test(arguments: [
    "See <a href=\"https://example.org\">o/r#12</a>.",
    "<code>o/r#12</code>",
    "see <kbd>o/r#12</kbd> now",
    "<a href=\"https://example.org\">see **o/r#12** now</a>",
    "| a |\n| - |\n| <code>o/r#12</code> |",
    "<p>See <a href=\"https://example.org\">o/r#12</a>.</p>",
    "<div>\n<code>o/r#12</code>\n</div>",
    "<pre>o/r#12</pre>",
    "See <code>unused </kbd>o/r#12</code>",
    "<code>a</a></pre>o/r#12</code>",
    "text <pre>o/r#12</pre>",
    "See <a href=\"https://example.org/\">one <a id=\"x\"></a>o/r#12</a>",
    "<p><a href=\"https://example.org/\">one <a>two</a> o/r#12</a></p>",
  ])
  func doesNotLinkAReferenceInARawHTMLLinkOrCode(_ markdown: String) {
    let html = body(markdown)

    #expect(html.contains("o/r#12"))
    #expect(!html.contains("<a "))
  }

  @Test(arguments: [
    "<a href=\"https://example.org\">docs</a> and o/r#13",
    "<code>x</code> o/r#13",
    "<p><a href=\"https://example.org\">o/r#12</a> and o/r#13</p>",
    "<a href=\"https://example.org\">unclosed\n\no/r#13",
    "<a href=\"https://example.org\">one <a id=\"x\">two</a></a> o/r#13",
  ])
  func linksAReferenceAfterARawHTMLLinkOrCode(_ markdown: String) {
    let html = body(markdown)

    #expect(html.contains(reference("o", "r", 13)))
    #expect(count(of: "<a ", in: html) == 1)
  }

  @Test(arguments: ["Fixes #123", "#123", "see #123."])
  func doesNotLinkABareNumber(_ markdown: String) {
    #expect(!body(markdown).contains("<a "))
  }

  @Test(arguments: [
    "a/PostHog/posthog#1",
    "PostHog/posthog#12abc",
    "PostHog/posthog#12_x",
  ])
  func doesNotLinkAReferenceGluedToItsNeighbors(_ markdown: String) {
    #expect(!body(markdown).contains("/issues/"))
  }

  /// The text `xPostHog/posthog#1` is not a reference to PostHog/posthog, because the `x` joins the owner.
  @Test(arguments: ["xPostHog/posthog#1", "see 1PostHog/posthog#1"])
  func doesNotLinkAReferenceAfterAWordCharacter(_ markdown: String) {
    let html = body(markdown)

    #expect(!html.contains("github.com/PostHog/posthog/issues/1"))
    #expect(!html.contains(">PostHog/posthog#1</a>"))
  }
}

/// `MarkdownCopy.plainText` gives the draft's text with its Markdown syntax removed.
@Suite struct MarkdownCopyPlainTextTests {
  @Test(arguments: [
    ("**bold** and *em* and _em_", "bold and em and em"),
    ("Run `bin/test --filter X` now", "Run bin/test --filter X now"),
    ("``a `b` c``", "a `b` c"),
    ("> quoted line\n>\n> second paragraph", "quoted line\n\nsecond paragraph"),
    ("> > inner", "inner"),
    ("Line one\n\nLine two", "Line one\n\nLine two"),
    ("line one\nline two", "line one\nline two"),
    (
      "[a link](https://github.com/PostHog/posthog/pull/131397)",
      "a link (https://github.com/PostHog/posthog/pull/131397)"
    ),
    ("[`sb ls`](https://example.com/x)", "sb ls (https://example.com/x)"),
    (#"[t](https://example.com/x "title")"#, "t (https://example.com/x)"),
    ("<https://example.com/x>", "https://example.com/x"),
    ("see https://example.com/x now", "see https://example.com/x now"),
    ("see www.example.com now", "see www.example.com now"),
    ("mail me@example.com now", "mail me@example.com now"),
    ("<me@example.com>", "me@example.com"),
    ("[https://example.com/x](https://example.com/x)", "https://example.com/x"),
    ("Blocked on PostHog/posthog-private#2107.", "Blocked on PostHog/posthog-private#2107."),
    ("emoji 👋🏽 and é", "emoji 👋🏽 and é"),
    ("a < b & c", "a < b & c"),
    (#"say "hi" \ bye"#, #"say "hi" \ bye"#),
    (#"\*not emphasis\*"#, "*not emphasis*"),
    ("Could someone review #1?", "Could someone review #1?"),
    ("![a chart](https://example.com/c.png)", "a chart (https://example.com/c.png)"),
    ("[![badge](https://example.com/b.svg)](https://example.com)", "badge (https://example.com)"),
    (
      "![see [docs](https://example.org/docs) here](https://example.org/chart.png)",
      "see docs here (https://example.org/chart.png)"
    ),
    ("[build](http://build)", "build (http://build)"),
    ("[me](mailto:me)", "me (mailto:me)"),
    ("[www.example.com](http://www.example.com)", "www.example.com"),
    ("Use Array<T> here", "Use Array<T> here"),
    ("some <b>bold</b> text<!-- note -->", "some bold text"),
  ])
  func removesTheMarkdownSyntax(_ markdown: String, _ expected: String) {
    #expect(MarkdownCopy.plainText(markdown) == expected)
  }

  @Test func keepsTheLinesOfAFencedCodeBlockExactly() {
    let text = MarkdownCopy.plainText("Before\n\n```swift\nfunc f() {\n    return 1\n\t}\n```\n\nAfter")

    #expect(text.contains("func f() {\n    return 1\n\t}"))
    #expect(!text.contains("```"))
    #expect(!text.contains("swift"))
    #expect(text.hasPrefix("Before\n\n"))
    #expect(text.hasSuffix("\n\nAfter"))
  }

  @Test func removesQuoteMarkersFromNestedContent() {
    let text = MarkdownCopy.plainText("> first **line**\n>\n> - an [item](https://example.com/i)\n>\n> > inner")

    #expect(!text.contains(">"))
    #expect(!text.contains("**"))
    #expect(text.contains("first line"))
    #expect(text.contains("item (https://example.com/i)"))
    #expect(text.contains("inner"))
  }

  @Test func keepsEachListItemOnItsOwnLine() {
    let lines = MarkdownCopy.plainText("- one\n- two\n\n1. first").components(separatedBy: "\n")

    #expect(lines.contains { $0.hasSuffix("one") })
    #expect(lines.contains { $0.hasSuffix("two") })
    #expect(lines.contains { $0.hasSuffix("first") })
  }

  @Test func removesHeadingMarkers() {
    #expect(MarkdownCopy.plainText("## Title") == "Title")
  }

  @Test func givesAnEmptyDraftAsEmptyText() {
    #expect(MarkdownCopy.plainText("") == "")
  }
}
