import Foundation
import Testing

@testable import SwitchboardCore

/// The part of the page between `<body>` and `</body>`. It is empty when the page has no body, so a fragment
/// check never passes on a page that lacks one.
private func body(_ markdown: String) -> String {
  let html = MarkdownCopy.html(markdown)
  guard let start = html.range(of: "<body>\n"), let end = html.range(of: "</body>", options: .backwards),
    start.upperBound <= end.lowerBound
  else { return "" }
  return String(html[start.upperBound..<end.lowerBound])
}

/// The anchor that GitHub makes for an owner/repo#N reference.
private func reference(_ owner: String, _ repo: String, _ number: Int) -> String {
  #"<a href="https://github.com/\#(owner)/\#(repo)/issues/\#(number)">\#(owner)/\#(repo)#\#(number)</a>"#
}

/// The first quote of `markdown` that no other quote encloses, as a quote's copy button copies it.
private func firstQuote(_ markdown: String) throws -> MarkdownCopy.Source {
  let quote = try #require(MarkdownBlock.sourceBlocks(in: markdown).first { $0.kind == .quote })
  return .quote(try #require(quote.blocks), alert: quote.alert)
}

private func count(of fragment: String, in text: String) -> Int {
  text.components(separatedBy: fragment).count - 1
}

/// `MarkdownCopy.html` renders a draft as a full HTML page for the rich text clipboard types.
@Suite struct MarkdownCopyHTMLTests {
  @Test func wrapsTheContentInAPageWithAUTF8Charset() {
    let html = MarkdownCopy.html("hello")

    #expect(html == #"<html><head><meta charset="utf-8"></head><body>"# + "\n<p>hello</p>\n</body></html>")
  }

  @Test func rendersAnEmptyDraftAsAnEmptyPage() {
    #expect(MarkdownCopy.html("") == #"<html><head><meta charset="utf-8"></head><body>"# + "\n</body></html>")
  }

  @Test(arguments: [
    (
      "[a link](https://github.com/PostHog/posthog/pull/131397)",
      #"<p><a href="https://github.com/PostHog/posthog/pull/131397">a link</a></p>"#
    ),
    ("<https://example.com/x>", #"<p><a href="https://example.com/x">https://example.com/x</a></p>"#),
    ("see https://example.com/x now", #"<p>see <a href="https://example.com/x">https://example.com/x</a> now</p>"#),
    ("[`sb ls`](https://example.com/x)", #"<p><a href="https://example.com/x"><code>sb ls</code></a></p>"#),
    ("[t](https://example.com/?a=1&b=2)", #"<p><a href="https://example.com/?a=1&amp;b=2">t</a></p>"#),
    ("[**a** b](https://example.com/x)", #"<p><a href="https://example.com/x"><strong>a</strong> b</a></p>"#),
    ("mail me@example.com", #"<p>mail <a href="mailto:me@example.com">me@example.com</a></p>"#),
    (
      "[fix-cache](switchboard://session/swb_eb4ec)",
      #"<p><a href="switchboard://session/swb_eb4ec">fix-cache</a></p>"#
    ),
    (
      "[fix cache](switchboard://session/fix%20cache)",
      #"<p><a href="switchboard://session/fix%20cache">fix cache</a></p>"#
    ),
    (
      "see switchboard://session/swb_eb4ec now",
      #"<p>see <a href="switchboard://session/swb_eb4ec">switchboard://session/swb_eb4ec</a> now</p>"#
    ),
    (
      "<div>[fix-cache](switchboard://session/swb_eb4ec)</div>",
      #"<p><a href="switchboard://session/swb_eb4ec">fix-cache</a></p>"#
    ),
    (
      "[**one**](https://example.org/\u{E9})[two](https://example.org/e\u{301})",
      #"<p><a href="https://example.org/%C3%A9"><strong>one</strong></a><a href="https://example.org/e%CC%81">two</a></p>"#
    ),
    ("[open](switchboard://session/fix&#32;)", #"<p><a href="switchboard://session/fix%20">open</a></p>"#),
    ("[x](https://example.org/a&#32;)", #"<p><a href="https://example.org/a%20">x</a></p>"#),
    ("[x](<https://example.org/a b>)", #"<p><a href="https://example.org/a%20b">x</a></p>"#),
    ("[x](mailto:me@example.org&#32;)", #"<p><a href="mailto:me@example.org%20">x</a></p>"#),
    ("[x](HTTPS://example.org/a)", #"<p><a href="HTTPS://example.org/a">x</a></p>"#),
  ])
  func rendersLinksAsAnchors(_ markdown: String, _ expected: String) {
    #expect(body(markdown) == expected + "\n")
  }

  @Test(arguments: [
    "[x](javascript:alert(1))", "[x](file:///etc/passwd)", "[x](relative/path)", "[x](switchboard://other/swb_eb4ec)",
    "[x](switchboard://session/swb_eb4ec/more)", "[x](SWITCHBOARD://session/swb_eb4ec)", "[x]()",
    "[x](<https://exa mple.org/>)",
  ])
  func dropsALinkThatIsNotHTTPMailOrASession(_ markdown: String) {
    #expect(body(markdown) == "<p>x</p>\n")
  }

  @Test(arguments: [
    ("Run `bin/test` now", "<p>Run <code>bin/test</code> now</p>"),
    ("**bold** *em* ~~gone~~", "<p><strong>bold</strong> <em>em</em> <del>gone</del></p>"),
    ("***both***", "<p><strong><em>both</em></strong></p>"),
    ("## Title", "<h2>Title</h2>"),
    ("a < b & c \"q\"", "<p>a &lt; b &amp; c &quot;q&quot;</p>"),
    ("line one\nline two", "<p>line one<br>\nline two</p>"),
    ("hard  \nbreak", "<p>hard<br>\nbreak</p>"),
    ("---", "<hr>"),
    ("a[ ]()b", "<p>a b</p>"),
  ])
  func rendersInlineStylesAndSimpleBlocks(_ markdown: String, _ expected: String) {
    #expect(body(markdown) == expected + "\n")
  }

  @Test func rendersAFencedCodeBlockWithItsIndentation() {
    #expect(
      body("```swift\nfunc f() {\n    return 1\n\t}\n```")
        == "<pre><code>func f() {\n    return 1\n\t}</code></pre>\n")
  }

  @Test func rendersABlockQuoteWithItsNestedContent() {
    #expect(
      body("> quoted **line**\n>\n> > inner")
        == "<blockquote>\n<p>quoted <strong>line</strong></p>\n<blockquote>\n<p>inner</p>\n</blockquote>\n"
        + "</blockquote>\n")
  }

  @Test func rendersAnAlertWithItsTitle() {
    #expect(
      body("> [!WARNING]\n> careful")
        == "<blockquote>\n<p><strong>Warning</strong></p>\n<p>careful</p>\n</blockquote>\n")
  }

  /// A quote's copy shows the blocks and the alert title that the parser gives the quote in its document.
  @Test(
    arguments: [
      ("> [!WARNING]\n> careful", "<p><strong>Warning</strong></p>\n<p>careful</p>\n"),
      ("- > [!WARNING]\n  > careful", "<p>[!WARNING]<br>\ncareful</p>\n"),
      ("> [!NOTE]\n> see this[^1]\n>\n> [^1]: foot", "<p><strong>Note</strong></p>\n<p>see this<sup>1</sup></p>\n"),
      ("> mermaid\n> this has **bold**", "<p>mermaid<br>\nthis has <strong>bold</strong></p>\n"),
      ("- > mermaid\n  > this has **bold**", "<p>mermaid<br>\nthis has <strong>bold</strong></p>\n"),
      ("> **hi**", "<p><strong>hi</strong></p>\n"),
      (">\t**x**", "<p><strong>x</strong></p>\n"),
      ("> [!NOTE]\n> foo\n===", "<p><strong>Note</strong></p>\n<p>foo<br>\n===</p>\n"),
      ("  > \t**x**", "<pre><code>**x**</code></pre>\n"),
      ("- > [!NOTE]\n  >\n  >\t**x**", "<p>[!NOTE]</p>\n<p><strong>x</strong></p>\n"),
      (
        "> Read [guide].\n\n[guide]: https://example.org/path",
        #"<p>Read <a href="https://example.org/path">guide</a>.</p>"# + "\n"
      ),
      (
        String(repeating: "> ", count: 32) + "**x**",
        String(repeating: "<blockquote>\n", count: 31) + "<p><strong>x</strong></p>\n"
          + String(repeating: "</blockquote>\n", count: 31)
      ),
    ] as [(String, String)])
  func rendersAQuoteAsTheBlocksThatTheParserGivesIt(_ markdown: String, _ expected: String) throws {
    #expect(MarkdownCopy.html(try firstQuote(markdown)).contains("<body>\n\(expected)</body>"))
  }

  @Test func rendersListsWithOneLinePerTightItem() {
    #expect(
      body("- one\n- two\n  - nested\n\n3. three\n4. four")
        == "<ul>\n<li>one</li>\n<li>two\n<ul>\n<li>nested</li>\n</ul>\n</li>\n</ul>\n"
        + "<ol start=\"3\">\n<li>three</li>\n<li>four</li>\n</ol>\n")
  }

  @Test func rendersATaskListItemWithACheckbox() {
    #expect(body("- [x] done\n- [ ] todo") == "<ul>\n<li>☑ done</li>\n<li>☐ todo</li>\n</ul>\n")
  }

  @Test func rendersATableWithItsAlignments() {
    #expect(
      body("| a | b | c |\n| - | :-: | -: |\n| 1 | 2 | 3 |")
        == "<table>\n<tr><th>a</th><th align=\"center\">b</th><th align=\"right\">c</th></tr>\n"
        + "<tr><td>1</td><td align=\"center\">2</td><td align=\"right\">3</td></tr>\n</table>\n")
  }

  @Test func rendersDetailsWithTheSummaryAndTheHiddenText() {
    #expect(
      body("<details><summary>More</summary>\n\nhidden **text**\n\n</details>")
        == "<p><strong>More</strong></p>\n<p>hidden <strong>text</strong></p>\n")
  }

  /// A footnote reference stays where the text cites it, inside a link too, and its note follows a rule.
  @Test func rendersFootnotesWhereTheTextCitesThem() {
    #expect(
      body("[Apples[^a] and pears[^p]](https://example.org)\n\n[^a]: A\n[^p]: P")
        == #"<p><a href="https://example.org">Apples<sup>1</sup> and pears<sup>2</sup></a></p>"#
        + "\n<hr>\n<ol>\n<li>A</li>\n<li>P</li>\n</ol>\n")
  }

  @Test(arguments: [
    ("![a chart](https://example.com/c.png)", #"<p><a href="https://example.com/c.png">a chart</a></p>"#),
    (
      "![](https://example.com/c.png)",
      #"<p><a href="https://example.com/c.png">https://example.com/c.png</a></p>"#
    ),
    ("[![badge](https://example.com/b.svg)](https://example.com)", #"<p><a href="https://example.com">badge</a></p>"#),
    (
      "![see [docs](https://example.org/docs) here](https://example.org/chart.png)",
      #"<p><a href="https://example.org/chart.png">see docs here</a></p>"#
    ),
    ("![](chart.png)", "<p>chart.png</p>"),
    ("[![chart](https://example.org/a.png)]()", #"<p><a href="https://example.org/a.png">chart</a></p>"#),
    (
      "see [![chart](https://example.org/a.png)]() here",
      #"<p>see <a href="https://example.org/a.png">chart</a> here</p>"#
    ),
    ("[![chart]()](https://example.org)", #"<p><a href="https://example.org">chart</a></p>"#),
    (
      "[See ![](https://example.org/chart.png)](https://example.org/report)",
      #"<p><a href="https://example.org/report">See https://example.org/chart.png</a></p>"#
    ),
    (
      "[![](https://example.org/chart.png)](https://example.org/report)",
      #"<p><a href="https://example.org/report">https://example.org/chart.png</a></p>"#
    ),
    (
      "[![](https://example.org/chart.png) there](https://example.org/report)",
      #"<p><a href="https://example.org/report">https://example.org/chart.png there</a></p>"#
    ),
    (
      "see ![](https://example.org/chart.png) here",
      #"<p>see <a href="https://example.org/chart.png">https://example.org/chart.png</a> here</p>"#
    ),
    (
      "[![](https://example.org/chart.png)]()",
      #"<p><a href="https://example.org/chart.png">https://example.org/chart.png</a></p>"#
    ),
    ("[see ![]()](https://example.org/report)", #"<p><a href="https://example.org/report">see </a></p>"#),
    ("![chart](https://example.org/a.png&#32;)", #"<p><a href="https://example.org/a.png%20">chart</a></p>"#),
    (
      #"<img alt="a chart" src="https://example.org/c.png">"#,
      #"<p><a href="https://example.org/c.png">a chart</a></p>"#
    ),
  ])
  func rendersAnImageAsALinkToItsSource(_ markdown: String, _ expected: String) {
    #expect(body(markdown) == expected + "\n")
    #expect(!body(markdown).contains("<img"))
  }

  /// Raw HTML shows as the app's Markdown view shows it.
  @Test(arguments: [
    ("Use Array<T> here", "<p>Use Array&lt;T&gt; here</p>"),
    ("some <b>bold</b> text<!-- note -->", "<p>some <strong>bold</strong> text</p>"),
    ("see <kbd>sb ls</kbd> now", "<p>see <code>sb ls</code> now</p>"),
    ("Before <pre>one    two</pre>", "<p>Before<br>\n<code>one &nbsp;&nbsp;&nbsp;two</code></p>"),
    ("<pre>a\n  b\n\tc</pre>", "<p><code>a<br>\n&nbsp;&nbsp;b<br>\n&nbsp;&nbsp;&nbsp;&nbsp;c</code></p>"),
    ("<pre title=\"a>b\">\nfirst\nsecond</pre>", "<p><code>first<br>\nsecond</code></p>"),
    ("| a |\n| - |\n| x<br>y |", "<table>\n<tr><th>a</th></tr>\n<tr><td>x<br>\ny</td></tr>\n</table>"),
  ])
  func rendersRawHTMLAsTheViewShowsIt(_ markdown: String, _ expected: String) {
    #expect(body(markdown) == expected + "\n")
  }
}

/// `MarkdownCopy.html` links owner/repo#N references with the rules of the app's Markdown view.
@Suite struct MarkdownCopyReferenceTests {
  static let positions: [(markdown: String, fragment: String)] = [
    (
      "Blocked on PostHog/posthog-private#2107 for now",
      "<p>Blocked on \(reference("PostHog", "posthog-private", 2107)) for now</p>"
    ),
    ("PostHog/posthog#5 is done", "<p>\(reference("PostHog", "posthog", 5)) is done</p>"),
    ("Fixed in PostHog/posthog#5.", "<p>Fixed in \(reference("PostHog", "posthog", 5)).</p>"),
    ("See (PostHog/posthog#5) here", "<p>See (\(reference("PostHog", "posthog", 5))) here</p>"),
    ("my-org/repo_name#3", "<p>\(reference("my-org", "repo_name", 3))</p>"),
    ("vercel/next.js#4", "<p>\(reference("vercel", "next.js", 4))</p>"),
    (
      "PostHog/posthog#1 and PostHog/posthog-js#2.",
      "<p>\(reference("PostHog", "posthog", 1)) and \(reference("PostHog", "posthog-js", 2)).</p>"
    ),
  ]

  @Test(arguments: positions)
  func linksAReferenceInItsPosition(_ markdown: String, _ expected: String) {
    #expect(body(markdown) == expected + "\n")
  }

  @Test(arguments: [
    "**PostHog/posthog#5**",
    "- PostHog/posthog#5",
    "> PostHog/posthog#5",
    "## PostHog/posthog#5",
    "| a |\n| - |\n| PostHog/posthog#5 |",
    "~~PostHog/posthog#5~~",
  ])
  func linksAReferenceInsideAContainer(_ markdown: String) {
    #expect(body(markdown).contains(#"<a href="https://github.com/PostHog/posthog/issues/5">"#))
  }

  @Test(arguments: [
    "`PostHog/posthog#1`",
    "```\nPostHog/posthog#1\n```",
    "    PostHog/posthog#1",
    "<code>PostHog/posthog#1</code>",
    "see <kbd>PostHog/posthog#1</kbd> now",
    "<pre>PostHog/posthog#1</pre>",
  ])
  func doesNotLinkAReferenceInCode(_ markdown: String) {
    let html = body(markdown)

    #expect(html.contains("PostHog/posthog#1"))
    #expect(!html.contains("<a "))
  }

  @Test(arguments: [
    ("[PostHog/posthog#1](https://example.com)", "https://example.com"),
    ("[see PostHog/posthog#1 here](https://example.com)", "https://example.com"),
    ("see https://example.com/PostHog/posthog#1 now", "https://example.com/PostHog/posthog#1"),
    ("![PostHog/posthog#1](https://example.com/a.png)", "https://example.com/a.png"),
    (#"See <a href="https://example.com">PostHog/posthog#1</a>."#, "https://example.com"),
  ])
  func doesNotLinkAReferenceInTheTextOfALink(_ markdown: String, _ href: String) {
    let html = body(markdown)

    #expect(count(of: "<a ", in: html) == 1)
    #expect(html.contains(#"href="\#(href)""#))
  }

  /// A reference whose token goes on in another style is not a reference, as in the view.
  @Test(arguments: [
    "Use **o/r#12**3", "x**o/r#12**", "**o/r#12**`3`", "a/*o/r#12*", "o/r#12<b>3</b>", "*o/r#12*<b>*3*</b>",
    "PostHog/posthog#12abc", "Fixes #123",
  ])
  func doesNotLinkAPartOfAToken(_ markdown: String) {
    #expect(!body(markdown).contains("<a "))
  }

  /// A comment or tag that the view drops leaves one token, so the reference links.
  @Test(arguments: [
    ("See o/<!--note-->r#12.", "<p>See \(reference("o", "r", 12)).</p>"),
    (
      "_**o/**_<!--x-->**_r#12_**",
      "<p><a href=\"https://github.com/o/r/issues/12\"><strong><em>o/r#12</em></strong></a></p>"
    ),
    (#"<a id="bookmark">o/r#12</a>"#, "<p>\(reference("o", "r", 12))</p>"),
  ])
  func linksAReferenceThatADroppedTagSplits(_ markdown: String, _ expected: String) {
    #expect(body(markdown) == expected + "\n")
  }
}

/// `MarkdownCopy.plainText` gives the draft's text with its Markdown syntax removed.
@Suite struct MarkdownCopyPlainTextTests {
  @Test(arguments: [
    ("**bold** and *em* and _em_ and ~~gone~~", "bold and em and em and gone"),
    ("Run `bin/test --filter X` now", "Run bin/test --filter X now"),
    ("``a `b` c``", "a `b` c"),
    ("> quoted line\n>\n> second paragraph", "quoted line\n\nsecond paragraph"),
    ("> > inner", "inner"),
    ("> [!NOTE]\n> look", "Note\nlook"),
    ("<details><summary>More</summary>\n\nhidden **text**\n\n</details>", "More\nhidden text"),
    ("## Title", "Title"),
    ("Line one\n\nLine two", "Line one\n\nLine two"),
    ("line one\nline two", "line one\nline two"),
    ("before\n\n---\n\nafter", "before\n\nafter"),
    (
      "[a link](https://github.com/PostHog/posthog/pull/131397)",
      "a link (https://github.com/PostHog/posthog/pull/131397)"
    ),
    ("[`sb ls`](https://example.com/x)", "sb ls (https://example.com/x)"),
    ("[**a** b](https://example.com/x)", "a b (https://example.com/x)"),
    (#"[t](https://example.com/x "title")"#, "t (https://example.com/x)"),
    ("<https://example.com/x>", "https://example.com/x"),
    ("see https://example.com/x now", "see https://example.com/x now"),
    ("see www.example.com now", "see www.example.com now"),
    ("mail me@example.com now", "mail me@example.com now"),
    ("[build](http://build)", "build (http://build)"),
    ("[me](mailto:me)", "me (mailto:me)"),
    ("[x](javascript:alert(1))", "x (javascript:alert(1))"),
    ("[session](switchboard://session/swb_1)", "session (switchboard://session/swb_1)"),
    ("[f](docs/a.md)", "f (docs/a.md)"),
    ("[x]()", "x"),
    ("see ![a]() here", "see a here"),
    ("[![a]()]()", "a"),
    ("[![chart](https://example.org/a.png)]()", "chart (https://example.org/a.png)"),
    ("see [![chart](https://example.org/a.png)]() here", "see chart (https://example.org/a.png) here"),
    (
      "[**one**](https://example.org/\u{E9})[two](https://example.org/e\u{301})",
      "one (https://example.org/\u{E9})two (https://example.org/e\u{301})"
    ),
    (
      "[**https://example.org/\u{E9}**](https://example.org/e\u{301})[two](https://example.org/\u{E9})",
      "https://example.org/\u{E9} (https://example.org/e\u{301})two (https://example.org/\u{E9})"
    ),
    ("[https://example.org/\u{E9}](https://example.org/\u{E9})", "https://example.org/\u{E9}"),
    (
      "[www.example.org/\u{E9}](http://www.example.org/e\u{301})",
      "www.example.org/\u{E9} (http://www.example.org/e\u{301})"
    ),
    ("[m\u{E9}@example.org](mailto:me\u{301}@example.org)", "m\u{E9}@example.org (mailto:me\u{301}@example.org)"),
    ("[open](switchboard://session/fix&#32;)", "open (switchboard://session/fix )"),
    ("Blocked on PostHog/posthog-private#2107.", "Blocked on PostHog/posthog-private#2107."),
    ("emoji 👋🏽 and é", "emoji 👋🏽 and é"),
    ("a < b & c", "a < b & c"),
    (#"\*not emphasis\*"#, "*not emphasis*"),
    ("![a chart](https://example.com/c.png)", "a chart (https://example.com/c.png)"),
    ("![](https://example.com/c.png)", "https://example.com/c.png"),
    ("[![badge](https://example.com/b.svg)](https://example.com)", "badge (https://example.com)"),
    (
      "[See ![](https://example.org/chart.png)](https://example.org/report)",
      "See https://example.org/chart.png (https://example.org/report)"
    ),
    (
      "[![](https://example.org/chart.png)](https://example.org/report)",
      "https://example.org/chart.png (https://example.org/report)"
    ),
    (
      "[![](https://example.org/chart.png) there](https://example.org/report)",
      "https://example.org/chart.png there (https://example.org/report)"
    ),
    ("see ![](https://example.org/chart.png) here", "see https://example.org/chart.png here"),
    ("[![](https://example.org/chart.png)]()", "https://example.org/chart.png"),
    ("[see ![]()](https://example.org/report)", "see  (https://example.org/report)"),
    ("<div>[fix-cache](switchboard://session/swb_eb4ec)</div>", "fix-cache (switchboard://session/swb_eb4ec)"),
    ("<div>see switchboard://session/swb_eb4ec now</div>", "see switchboard://session/swb_eb4ec now"),
    ("<div>Blocked on PostHog/posthog#12.</div>", "Blocked on PostHog/posthog#12."),
    (
      "[PostHog/posthog#12](https://github.com/PostHog/posthog/issues/12)",
      "PostHog/posthog#12 (https://github.com/PostHog/posthog/issues/12)"
    ),
    ("Use Array<T> here", "Use Array<T> here"),
    ("some <b>bold</b> text<!-- note -->", "some bold text"),
    ("x[^n]\n\n[^n]: note", "x[1]\n\n[1] note"),
    ("", ""),
  ])
  func removesTheMarkdownSyntax(_ markdown: String, _ expected: String) {
    #expect(MarkdownCopy.plainText(markdown) == expected)
  }

  @Test func keepsTheLinesOfAFencedCodeBlockExactly() {
    #expect(
      MarkdownCopy.plainText("Before\n\n```swift\nfunc f() {\n    return 1\n\t}\n```\n\nAfter")
        == "Before\n\nfunc f() {\n    return 1\n\t}\n\nAfter")
  }

  @Test func putsEachListItemOnItsOwnLineUnderItsMarker() {
    #expect(
      MarkdownCopy.plainText("- one\n- two\n  - nested\n\n3. three\n4. four\n\n- [x] done")
        == "- one\n- two\n  - nested\n\n3. three\n4. four\n\n- ☑ done")
  }

  /// A quote's copy shows the blocks and the alert title that the parser gives the quote in its document.
  @Test(
    arguments: [
      ("> [!WARNING]\n> careful", "Warning\ncareful"),
      ("- > [!WARNING]\n  > careful", "[!WARNING]\ncareful"),
      ("1. item\n\n   > [!WARNING]\n   > careful", "[!WARNING]\ncareful"),
      ("> [!NOTE]\n> look\n>\n> more", "Note\nlook\n\nmore"),
      ("> [!NOTE]\n> see this[^1]\n>\n> [^1]: foot", "Note\nsee this[1]"),
      ("- > [!NOTE]\n  > see this[^1]\n  >\n  > [^1]: foot", "[!NOTE]\nsee this[1]"),
      ("> see this[^1]\n>\n> [^1]: foot", "see this[1]"),
      ("one[^a]\n\n> two[^b]\n\n[^a]: A\n\n[^b]: B", "two[2]"),
      ("> mermaid\n> this has **bold**", "mermaid\nthis has bold"),
      ("- > mermaid\n  > this has **bold**", "mermaid\nthis has bold"),
      ("> plain quote", "plain quote"),
      ("- > plain quote", "plain quote"),
      ("> one\r\n> two\n>\n> - item\n>\n> > inner", "one\ntwo\n\n- item\n\ninner"),
      ("> Read [guide].\n>\n> [guide]: https://example.org/path", "Read guide (https://example.org/path)."),
      ("> Read [guide].\n\n[guide]: https://example.org/path", "Read guide (https://example.org/path)."),
      (">\t**x**", "x"),
      ("- >\t**x**", "x"),
      ("> [!NOTE]\n> foo\n===", "Note\nfoo\n==="),
      ("> foo\n===", "foo\n==="),
      ("- > foo\n===", "foo\n==="),
      ("> foo\nlazy **bold**", "foo\nlazy bold"),
      ("  > \t**x**", "**x**"),
      ("- > [!NOTE]\n  >\n  >\t**x**", "[!NOTE]\n\nx"),
      ("- > [!NOTE]\n  >\n  > \t**x**", "[!NOTE]\n\n**x**"),
      ("<details>\n\n> [!TIP]\n> inside\n\n</details>", "Tip\ninside"),
      ("Text[^1]\n\n[^1]: > [!WARNING]\n    > careful", "[!WARNING]\ncareful"),
    ] as [(String, String)])
  func copiesAQuoteAsTheBlocksThatTheParserGivesIt(_ markdown: String, _ expected: String) throws {
    #expect(MarkdownCopy.plainText(try firstQuote(markdown)) == expected)
  }

  @Test func separatesTableCellsWithTabs() {
    #expect(MarkdownCopy.plainText("| a | b |\n| - | - |\n| 1 | **2** |") == "a\tb\n1\t2")
  }
}
