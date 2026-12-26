import Foundation
import Testing

@testable import SwitchboardCore

private typealias Run = MarkdownText.Run

private func item(_ text: MarkdownText, _ more: MarkdownBlock...) -> MarkdownBlock.Item {
  .init(checked: nil, blocks: [.paragraph(text)] + more)
}

private func text(_ runs: Run...) -> MarkdownText { MarkdownText(runs) }

private func alert(_ kind: MarkdownBlock.AlertKind, _ blocks: [MarkdownBlock], source: String) -> MarkdownBlock {
  .quote(blocks, alert: kind, source: source)
}

/// The two diagrams of the request. `Tests/SwitchboardAppTests/MermaidFixtures.swift` holds the same text for the
/// renderer tests, which this test target cannot see.
private enum MermaidDiagrams {
  static let storage = """
    flowchart LR
      Editor[Cohort editor<br/>people list]:::y --> CH[(ClickHouse)]:::g
      Insights[Insights & queries]:::y --> CH
      Flags[Feature flags]:::y --> PG[(Postgres)]:::g
      classDef y fill:#f9bd2b,stroke:#f9bd2b,color:#000;
      classDef g fill:#e5e7eb,stroke:#c7ccd1,color:#000;
    """

  static let removal = """
    flowchart TD
      A[Click Remove]:::y --> B{ClickHouse delete}
      B -- refused, busy --> R[503: try again in a few seconds<br/>nothing changed]:::b
      B -- accepted --> C[Mark the person as removed,<br/>so the background sync doesn't copy them back]
      C --> D{Postgres delete}
      D -- succeeds --> OK[Removed everywhere]:::b
      D -- fails after retries --> BAD[Gone from ClickHouse,<br/>still in Postgres]:::r
      classDef y fill:#f9bd2b,stroke:#f9bd2b,color:#000;
      classDef b fill:#1d4aff,stroke:#1d4aff,color:#fff;
      classDef r fill:#f54e00,stroke:#f54e00,color:#fff;
    """
}

@Suite struct MarkdownTests {
  @Test func headings() {
    let md = "# One\n## Two\n### Three\n#### Four\n##### Five\n###### Six\n\nSetext one\n===\n\nSetext two\n---"
    #expect(
      MarkdownBlock.parse(md) == [
        .heading(level: 1, text: "One"), .heading(level: 2, text: "Two"), .heading(level: 3, text: "Three"),
        .heading(level: 4, text: "Four"), .heading(level: 5, text: "Five"), .heading(level: 6, text: "Six"),
        .heading(level: 1, text: "Setext one"), .heading(level: 2, text: "Setext two"),
      ])
    #expect(
      MarkdownBlock.parse("## The **plan**") == [.heading(level: 2, text: text(Run("The "), Run("plan", .strong)))])
    #expect(MarkdownBlock.parse("#hashtag\n####### seven") == [.paragraph("#hashtag\n####### seven")])
  }

  @Test func paragraphsKeepTheirLineBreaks() {
    #expect(
      MarkdownBlock.parse("The merge loses findings:\nthe old pipeline found 6.\n\nNext") == [
        .paragraph("The merge loses findings:\nthe old pipeline found 6."), .paragraph("Next"),
      ])
    #expect(MarkdownBlock.parse("") == [])
  }

  @Test func emphasis() {
    #expect(
      MarkdownBlock.parse("*it* **bold** ***both*** _u_") == [
        .paragraph(
          text(
            Run("it", .emphasis), Run(" "), Run("bold", .strong), Run(" "), Run("both", [.emphasis, .strong]),
            Run(" "), Run("u", .emphasis)))
      ])
  }

  @Test func nestedAndOrderedLists() {
    let md = "3. a\n   1. x\n   2. y\n      - deep\n4. b\n   + bullet in ordered\n\n1) paren"
    #expect(
      MarkdownBlock.parse(md) == [
        .list(
          number: 3,
          items: [
            item("a", .list(number: 1, items: [item("x"), item("y", .list(number: nil, items: [item("deep")]))])),
            item("b", .list(number: nil, items: [item("bullet in ordered")])),
          ]),
        .list(number: 1, items: [item("paren")]),
      ])
    #expect(
      MarkdownBlock.parse("1. a\n\n   detail\n\n2. b\n\n3. c") == [
        .list(number: 1, items: [item("a", .paragraph("detail")), item("b"), item("c")])
      ])
    #expect(MarkdownBlock.parse("- a\n\nafter") == [.list(number: nil, items: [item("a")]), .paragraph("after")])
    #expect(MarkdownBlock.parse("- one\n  wrapped") == [.list(number: nil, items: [item("one\nwrapped")])])
  }

  @Test func taskLists() {
    #expect(
      MarkdownBlock.parse("- [ ] todo\n- [x] done\n- [X] also\n  - [ ] nested\n- [link](u)") == [
        .list(
          number: nil,
          items: [
            .init(checked: false, blocks: [.paragraph("todo")]),
            .init(checked: true, blocks: [.paragraph("done")]),
            .init(
              checked: true,
              blocks: [
                .paragraph("also"),
                .list(number: nil, items: [.init(checked: false, blocks: [.paragraph("nested")])]),
              ]),
            item(text(Run("link", link: "u"))),
          ])
      ])
  }

  @Test func tablesWithAlignment() {
    let md =
      "intro\n\n| None | Left | Center | Right |\n| --- | :-- | :-: | --: |\n| a | **b** | `c\\|d` | 1 |\n| short |\n\nafter"
    #expect(
      MarkdownBlock.parse(md) == [
        .paragraph("intro"),
        .table(
          header: ["None", "Left", "Center", "Right"], alignments: [.leading, .leading, .center, .trailing],
          rows: [["a", text(Run("b", .strong)), text(Run("c|d", .code)), "1"], ["short", "", "", ""]]),
        .paragraph("after"),
      ])
    #expect(
      MarkdownBlock.parse("a | b\n-|-\nc | d | extra") == [
        .table(header: ["a", "b"], alignments: [.leading, .leading], rows: [["c", "d"]])
      ])
    #expect(
      MarkdownBlock.parse("| a | b |\n| --- |\n| 1 | 2 |").allSatisfy { if case .table = $0 { false } else { true } })
  }

  @Test func aTableHasAtMostSixtyFourColumns() {
    let head = "|" + String(repeating: " a |", count: 65)
    let md = "\(head)\n|" + String(repeating: "---|", count: 65) + "\n\(head)"
    guard case .table(let header, let alignments, let rows) = MarkdownBlock.parse(md).first else {
      Issue.record("65 columns should be a table")
      return
    }
    #expect(header.count == 64)
    #expect(alignments.count == 64)
    #expect(rows.map(\.count) == [64])
  }

  @Test func fencedAndIndentedCode() {
    #expect(
      MarkdownBlock.parse("```swift title=x\nlet x = 1\n\nlet y = 2\n```") == [
        .code(language: "swift", text: "let x = 1\n\nlet y = 2")
      ])
    #expect(MarkdownBlock.parse("~~~\n```\n~~~") == [.code(language: nil, text: "```")])
    #expect(
      MarkdownBlock.parse("````md\n```sh\nx\n```\n````\nafter") == [
        .code(language: "md", text: "```sh\nx\n```"), .paragraph("after"),
      ])
    #expect(MarkdownBlock.parse("```\nabc\ndef") == [.code(language: nil, text: "abc\ndef")])
    #expect(
      MarkdownBlock.parse("text\n\n    indented\n      more") == [
        .paragraph("text"), .code(language: nil, text: "indented\n  more"),
      ])
    #expect(
      MarkdownBlock.parse("10. a\n    ```\n    if x:\n        y\n    ```") == [
        .list(number: 10, items: [item("a", .code(language: nil, text: "if x:\n    y"))])
      ])
  }

  @Test func nestedBlockquotes() {
    let md = "> intro\n>\n> - one\n> - two\n>\n> ```\n>     code\n> ```\n>> inner\n>> > innermost"
    #expect(
      MarkdownBlock.parse(md) == [
        .quote(
          [
            .paragraph("intro"), .list(number: nil, items: [item("one"), item("two")]),
            .code(language: nil, text: "    code"),
            .quote([.paragraph("inner"), .quote([.paragraph("innermost")], source: "")], source: ""),
          ], source: "intro\n\n- one\n- two\n\n```\n    code\n```\n> inner\n> > innermost")
      ])
  }

  @Test func eachAlertKindReadsItsMarker() {
    for kind in MarkdownBlock.AlertKind.allCases {
      #expect(
        MarkdownBlock.parse("> [!\(kind.rawValue.uppercased())]\n> Body text.") == [
          alert(kind, [.paragraph("Body text.")], source: "[!\(kind.rawValue.uppercased())]\nBody text.")
        ])
    }
    #expect(MarkdownBlock.AlertKind.allCases.map(\.title) == ["Note", "Tip", "Important", "Warning", "Caution"])
  }

  @Test func theIssuesWarningIsAnAlert() {
    #expect(
      MarkdownBlock.parse("> [!WARNING]\n> AI draft — James has not edited this yet.\n\nAt 100% of the ramp.") == [
        alert(
          .warning, [.paragraph("AI draft — James has not edited this yet.")],
          source: "[!WARNING]\nAI draft — James has not edited this yet."),
        .paragraph("At 100% of the ramp."),
      ])
  }

  @Test func anAlertMarkerIgnoresCaseAndKeepsTheBlocksAfterIt() {
    #expect(
      MarkdownBlock.parse("> [!note]\n> lower") == [alert(.note, [.paragraph("lower")], source: "[!note]\nlower")])
    #expect(
      MarkdownBlock.parse("> [!TIP]\n> **Bold** start\n>\n> - one\n> - two\n>\n> ```swift\n> let x = 1\n> ```") == [
        alert(
          .tip,
          [
            .paragraph(text(Run("Bold", .strong), Run(" start"))),
            .list(number: nil, items: [item("one"), item("two")]),
            .code(language: "swift", text: "let x = 1"),
          ], source: "[!TIP]\n**Bold** start\n\n- one\n- two\n\n```swift\nlet x = 1\n```")
      ])
    #expect(
      MarkdownBlock.parse("> [!IMPORTANT]\n>\n> After a blank line.") == [
        alert(.important, [.paragraph("After a blank line.")], source: "[!IMPORTANT]\n\nAfter a blank line.")
      ])
    #expect(
      MarkdownBlock.parse("> [!CAUTION]\r\n> One.\r\n> Two.") == [
        alert(.caution, [.paragraph("One.\nTwo.")], source: "[!CAUTION]\nOne.\nTwo.")
      ])
  }

  @Test func aQuoteThatGitHubWouldNotReadAsAnAlertStaysAQuote() {
    // Text on the marker's line, no text after the marker, an unknown kind, or a styled marker.
    #expect(
      MarkdownBlock.parse("> [!NOTE] same line") == [
        .quote([.paragraph("[!NOTE] same line")], source: "[!NOTE] same line")
      ])
    #expect(
      MarkdownBlock.parse("> [!NOTE] **bold**\n> text") == [
        .quote(
          [.paragraph(text(Run("[!NOTE] "), Run("bold", .strong), Run("\ntext")))], source: "[!NOTE] **bold**\ntext")
      ])
    #expect(
      MarkdownBlock.parse("> [!NOTE] [link](https://x.example)\n> text") == [
        .quote(
          [.paragraph(text(Run("[!NOTE] "), Run("link", link: "https://x.example"), Run("\ntext")))],
          source: "[!NOTE] [link](https://x.example)\ntext")
      ])
    #expect(
      MarkdownBlock.parse("> [!NOTE] `code`\n> text") == [
        .quote([.paragraph(text(Run("[!NOTE] "), Run("code", .code), Run("\ntext")))], source: "[!NOTE] `code`\ntext")
      ])
    // HTML after the marker on its line stays a quote, even when the HTML draws a line break.
    for html in ["<br>", "<br/>", "<div>", "<p>", "<b>x</b>", "<span>x</span>"] {
      let blocks = MarkdownBlock.parse("> [!NOTE]\(html)Body\n> more")
      #expect(blocks.count == 1, "\(html)")
      if case .quote(_, let alert, _) = blocks.first {
        #expect(alert == nil, "\(html)")
      } else {
        Issue.record("\(html)")
      }
    }
    // A hard line break after the marker ends its line, as a soft one does.
    #expect(
      MarkdownBlock.parse("> [!NOTE]  \n> Body") == [alert(.note, [.paragraph("Body")], source: "[!NOTE]  \nBody")])
    #expect(
      MarkdownBlock.parse("> [!NOTE]\\\n> Body") == [alert(.note, [.paragraph("Body")], source: "[!NOTE]\\\nBody")])
    #expect(MarkdownBlock.parse("> [!NOTE]") == [.quote([.paragraph("[!NOTE]")], source: "[!NOTE]")])
    #expect(
      MarkdownBlock.parse("> [!DANGER]\n> text") == [.quote([.paragraph("[!DANGER]\ntext")], source: "[!DANGER]\ntext")]
    )
    #expect(
      MarkdownBlock.parse("> `[!NOTE]`\n> text") == [
        .quote([.paragraph(text(Run("[!NOTE]", .code), Run("\ntext")))], source: "`[!NOTE]`\ntext")
      ])
    // GitHub reads an alert only at the top level, not inside a list or another quote.
    #expect(
      MarkdownBlock.parse("- > [!NOTE]\n  > text") == [
        .list(
          number: nil,
          items: [.init(checked: nil, blocks: [.quote([.paragraph("[!NOTE]\ntext")], source: "[!NOTE]\ntext")])])
      ])
    #expect(
      MarkdownBlock.parse("> > [!NOTE]\n> > text") == [
        .quote([.quote([.paragraph("[!NOTE]\ntext")], source: "")], source: "> [!NOTE]\n> text")
      ])
  }

  @Test func anAlertsTextCountsAsTheQuotesDoes() {
    let blocks = MarkdownBlock.parse("> [!NOTE]\n> Read *this*.")
    #expect(blocks.map(\.plainText) == ["Read this."])
  }

  @Test func horizontalRules() {
    #expect(MarkdownBlock.parse("a\n\n---\n\n***\n\n___\n\n- - -") == [.paragraph("a"), .rule, .rule, .rule, .rule])
  }

  @Test func strikethrough() {
    #expect(MarkdownBlock.parse("~~gone~~ kept") == [.paragraph(text(Run("gone", .strikethrough), Run(" kept")))])
    // A single tilde means "about" in replies, so only a double tilde strikes.
    #expect(MarkdownBlock.parse("takes ~5 min, not ~10 min") == [.paragraph("takes ~5 min, not ~10 min")])
  }

  @Test func autolinksAndBareURLs() {
    #expect(
      MarkdownBlock.parse("<https://a.example> https://b.example/x?y=1 www.c.example me@d.example.") == [
        .paragraph(
          text(
            Run("https://a.example", link: "https://a.example"), Run(" "),
            Run("https://b.example/x?y=1", link: "https://b.example/x?y=1"), Run(" "),
            Run("www.c.example", link: "http://www.c.example"), Run(" "),
            Run("me@d.example", link: "mailto:me@d.example"), Run(".")))
      ])
  }

  @Test func inlineCode() {
    #expect(
      MarkdownBlock.parse("run `make **test**` and ``a ` b``") == [
        .paragraph(text(Run("run "), Run("make **test**", .code), Run(" and "), Run("a ` b", .code)))
      ])
  }

  @Test func linksAndImages() {
    let md = """
      [inline](https://a.example "title") and [ref][r] and [collapsed][]

      [r]: https://r.example
      [collapsed]: https://c.example
      """
    #expect(
      MarkdownBlock.parse(md) == [
        .paragraph(
          text(
            Run("inline", link: "https://a.example"), Run(" and "), Run("ref", link: "https://r.example"),
            Run(" and "), Run("collapsed", link: "https://c.example")))
      ])
    #expect(
      MarkdownBlock.parse(
        "![diagram](https://i.example/d.png)\n[![badge](https://i.example/b.svg)](https://ci.example)")
        == [
          .images([
            .init(source: "https://i.example/d.png", alt: "diagram", link: nil),
            .init(source: "https://i.example/b.svg", alt: "badge", link: "https://ci.example"),
          ])
        ])
    #expect(
      MarkdownBlock.parse("See ![the *chart*](c.png) here") == [
        .paragraph(text(Run("See "), Run("the chart", image: "c.png"), Run(" here")))
      ])
  }

  @Test func hardLineBreaks() {
    #expect(
      MarkdownBlock.parse("two spaces  \nbackslash\\\nsoft\nend") == [.paragraph("two spaces\nbackslash\nsoft\nend")])
  }

  @Test func escapedCharactersAndEntities() {
    #expect(
      MarkdownBlock.parse("\\*not em\\* \\# \\`tick\\` \\[x\\](y) &amp; &copy; &#35;") == [
        .paragraph("*not em* # `tick` [x](y) & © #")
      ])
    #expect(MarkdownBlock.parse("\\# not a heading") == [.paragraph("# not a heading")])
  }

  @Test func footnotes() {
    #expect(
      MarkdownBlock.parse("Both[^x][^y]\n\n[^x]: X\n[^y]: Y").first
        == .paragraph(text(Run("Both"), Run("1", .footnote), Run("2", .footnote))))
    let md =
      "First[^a] and second[^2] and first again[^a].\n\n[^2]: Two **bold**.\n[^a]: Alpha.\n\n    More of alpha.\n[^unused]: Nobody cites this."
    #expect(
      MarkdownBlock.parse(md) == [
        .paragraph(
          text(
            Run("First"), Run("1", .footnote), Run(" and second"), Run("2", .footnote), Run(" and first again"),
            Run("1", .footnote), Run("."))),
        .footnotes([
          .init(number: 1, blocks: [.paragraph("Alpha."), .paragraph("More of alpha.")]),
          .init(number: 2, blocks: [.paragraph(text(Run("Two "), Run("bold", .strong), Run(".")))]),
        ]),
      ])
  }

  /// cmark-gfm measures a `[^…]` that cites no footnote with column numbers, which start again on each line.
  @Test(arguments: [
    ("[^a\nsecret smb://h/s]", "[^a\nsecret smb://h/s]"), ("[^a\rsecret]", "[^a\nsecret]"),
    ("[^a\r\nsecret]", "[^a\nsecret]"), ("x [^\nsecret] y", "x [^\nsecret] y"),
    ("x[^a\nb\nsecret]", "x[^a\nb\nsecret]"),
    ("[\\^a\nsecret]", "[^a\nsecret]"), ("[&#94;a\nsecret]", "[^a\nsecret]"), ("[&Hat;a\nsecret]", "[^a\nsecret]"),
    ("![^a\nsecret]", "![^a\nsecret]"), ("![^a]", "![^a]"), ("[^a [b]\nsecret]", "[^a [b]\nsecret]"),
    ("[^a`]`\nsecret]", "[^a]\nsecret]"), ("[^a\\]\nsecret]", "[^a]\nsecret]"), ("> [^a\n> secret]", "[^a\nsecret]"),
    ("\\\\[^a[b]: c\nsecret]", "\\[^a[b]: c\nsecret]"), ("x[^a[b]: c\nsecret]", "x[^a[b]: c\nsecret]"),
    ("x [^a[^b]: c\nsecret]", "x [^a[^b]: c\nsecret]"),
    ("see [^a[b]: c\nsecret]", "see [^a[b]: c\nsecret]"), ("1.[^a[b]: c\nsecret]", "1.[^a[b]: c\nsecret]"),
    ("[^\(String(repeating: "a", count: 2000))\nsecret]", "[^\(String(repeating: "a", count: 2000))\nsecret]"),
    ("[^\u{301}a\nsecret]", "[^\u{301}a\nsecret]"), ("[^\u{FE0F}a\nsecret]", "[^\u{FE0F}a\nsecret]"),
    ("[^\u{200D}a\nsecret]", "[^\u{200D}a\nsecret]"), ("\u{600}[^a\nsecret]", "\u{600}[^a\nsecret]"),
    (
      "\u{600}[&#94;\(String(repeating: "a", count: 80))]", "\u{600}[^\(String(repeating: "a", count: 80))]"
    ),
  ])
  func aBracketThatCitesNoFootnoteKeepsItsText(_ markdown: String, _ drawn: String) {
    #expect(MarkdownBlock.parse(markdown).map(\.plainText) == [drawn])
  }

  /// The label that cmark-gfm cut to `a` cited the footnote, and the rest of the text was lost.
  @Test func aBracketOverTwoLinesCitesNoFootnoteThatItsFirstLineNames() {
    #expect(
      MarkdownBlock.parse("See [^a] and [^a\n  bcd]\n\n[^a]: Note") == [
        .paragraph(text(Run("See "), Run("1", .footnote), Run(" and [^a\nbcd]"))),
        .footnotes([.init(number: 1, blocks: [.paragraph("Note")])]),
      ])
  }

  /// cmark-gfm ends an inner bracket at the first `]`, and ends nothing at a `]` after a backslash, so none of these
  /// labels can be cited. The definition stays a definition.
  @Test(arguments: [
    ("[a", "[a"), ("a[b", "a[b"), ("a[^b", "a[^b"), ("a![b", "a![b"), ("a^[b", "a^[b"), ("a\\\\[b", "a\\[b"),
    ("a\\", "a"),
  ])
  func aBracketWhoseLabelCannotBeCitedKeepsItsText(_ label: String, _ drawn: String) {
    let blocks = MarkdownBlock.parse("See [^\(label)] c\nsecret]\n\n[^\(label)]: Note")

    #expect(blocks.map(\.plainText) == ["See [^\(drawn)] c\nsecret]"])
  }

  @Test func aBracketKeepsItsTextBesideEveryNoncharacterThatCouldSeparateIt() {
    let noncharacters = String(String.UnicodeScalarView((0xFDD0...0xFDEF).compactMap { Unicode.Scalar($0 as UInt32) }))

    #expect(
      MarkdownBlock.parse("\(noncharacters)[^a\nsecret]").first?.plainText.hasSuffix("[^a\nsecret]") == true)
  }

  @Test func aTableCellCitesAFootnoteWhoseLabelHoldsAPipe() {
    let blocks = MarkdownBlock.parse("| a |\n| - |\n| see[^a\\|b] |\n\n[^a|b]: Note")

    #expect(blocks.contains(.footnotes([.init(number: 1, blocks: [.paragraph("Note")])])), "\(blocks)")
  }

  @Test func aFootnoteDefinedAfterAByteOrderMarkIsCited() {
    let blocks = MarkdownBlock.parse("\u{FEFF}[^b]: Note\n\nSee [^b] and [^x\ny]")

    #expect(blocks.contains(.footnotes([.init(number: 1, blocks: [.paragraph("Note")])])), "\(blocks)")
  }

  /// Footnotes whose labels hold punctuation, differ in case, or are defined in another container.
  @Test(arguments: [
    ("[^a`b]", "[^a`b]: Note"), ("[^a<b]", "[^A<B]: Note"), ("[^a\\[b]", "[^a\\[b]: Note"),
    ("[^stra\u{DF}e]", "[^STRASSE]: Note"),
    ("[^b]", "- [^b]: Note"), ("[^ b\t]", "[^b]: Note"), ("[^b]", "> [^b]: Note"),
    ("[^b]", "> 1) [^b]: Note"), ("[^b]", "- a\n\n[^b]:Note"), ("[^b]", "[^a]:[^b]: Note"),
    ("[^b]", "[^a]: [^b]: Note"), ("[^b]", "* [^b]: Note"), ("[^b]", "+ [^b]: Note"), ("[^b]", "a\r\r[^b]: Note"),
  ])
  func aDefinedFootnoteIsCitedBesideABracketOverTwoLines(_ citation: String, _ definition: String) {
    let blocks = MarkdownBlock.parse("See \(citation) and [^x\ny]\n\n\(definition)")

    #expect(blocks.first == .paragraph(text(Run("See "), Run("1", .footnote), Run(" and [^x\ny]"))))
    #expect(blocks.contains(.footnotes([.init(number: 1, blocks: [.paragraph("Note")])])), "\(blocks)")
  }

  /// Code, HTML, and addresses keep a `[^` as it is written.
  @Test func aBracketAndCaretStayAsWrittenOutsideFootnotes() {
    let address = "https://ci.example/?q=[^a&r=[&b"
    let noncharacter = Unicode.Scalar(0xFDD0 as UInt32).map(String.init) ?? ""
    let md =
      "`[^a b]` \(address) <\(address)> [x](/u[^a) <img src=\"/i[^a\" alt=\"[^b\">\n\n```[^c\n[^a\nb] \(noncharacter)\n```"

    #expect(
      MarkdownBlock.parse(md) == [
        .paragraph(
          text(
            Run("[^a b]", .code), Run(" "), Run(address, link: address), Run(" "), Run(address, link: address),
            Run(" "),
            Run("x", link: "/u[^a"), Run(" "), Run("[^b", image: "/i[^a"))),
        .code(language: "[^c", text: "[^a\nb] \(noncharacter)"),
      ])
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["[^", "[^a]", "[^a", "[&", "[^a]: ", "[^a[", "- [^"])
  func aLongTextOfBracketsKeepsItsText(_ piece: String) {
    let markdown = "x" + String(repeating: piece, count: 20_000)

    #expect(MarkdownBlock.parse(markdown).map(\.plainText) == [markdown.trimmingCharacters(in: .whitespaces)])
  }

  /// Every `[^` comes before the same `]`, so a label for each of them would take quadratic time to compare.
  @Test(.timeLimit(.minutes(1)), arguments: ["[^", "\\[^"])
  func manyBracketsBeforeOneEndKeepTheirText(_ piece: String) {
    let brackets = String(repeating: piece, count: 100_000) + "]"

    #expect(
      MarkdownBlock.parse("[^z]: Note\n\nx\(brackets)").map(\.plainText)
        == ["x" + brackets.replacingOccurrences(of: "\\", with: "")])
  }

  /// A reference's label can start with `^` when it holds white space.
  @Test func aCaretLabelWithWhiteSpaceDefinesALink() {
    #expect(
      MarkdownBlock.parse("[x][^a\nb] and [^A b]\n\n[^a b]: /u") == [
        .paragraph(text(Run("x", link: "/u"), Run(" and "), Run("^A b", link: "/u")))
      ])
  }

  @Test func detailsAndSummary() {
    let md = """
      <details>
      <summary>Why it <b>failed</b></summary>

      The **cache** was cold.

      - one

      </details>

      after
      """
    #expect(
      MarkdownBlock.parse(md) == [
        .details(
          summary: text(Run("Why it "), Run("failed", .strong)), open: false,
          blocks: [
            .paragraph(text(Run("The "), Run("cache", .strong), Run(" was cold."))),
            .list(number: nil, items: [item("one")]),
          ]),
        .paragraph("after"),
      ])
    #expect(
      MarkdownBlock.parse("<details open><summary>Log</summary>line one</details>") == [
        .details(summary: "Log", open: true, blocks: [.paragraph("line one")])
      ])
    #expect(
      MarkdownBlock.parse(
        "<details>\n\nno summary\n\n<details><summary>inner</summary>\n\ndeep\n\n</details>\n</details>") == [
          .details(
            summary: "Details", open: false,
            blocks: [.paragraph("no summary"), .details(summary: "inner", open: false, blocks: [.paragraph("deep")])])
        ])
    #expect(
      MarkdownBlock.parse("<details><summary>cut off</summary>\n\nrest") == [
        .details(summary: "cut off", open: false, blocks: [.paragraph("rest")])
      ])
  }

  @Test func aSummaryOutsideDetailsKeepsItsText() {
    #expect(
      MarkdownBlock.parse("Intro\n\n<summary>Orphan text</summary>\n\nEnd") == [
        .paragraph("Intro"), .paragraph("Orphan text"), .paragraph("End"),
      ])
  }

  @Test func anImageInAnImagesAltIsPartOfTheAlt() {
    #expect(MarkdownBlock.parse("![a ![b](x) c](y)") == [.images([.init(source: "y", alt: "a b c", link: nil)])])
  }

  @Test func preformattedHTMLKeepsItsLines() {
    #expect(
      MarkdownBlock.parse("<pre>\nline1\n    indented\n</pre>") == [.paragraph(text(Run("line1\n    indented", .code)))]
    )
  }

  @Test func inlineAndBlockHTML() {
    #expect(
      MarkdownBlock.parse(
        "Press <kbd>⌘</kbd>+<kbd>K</kbd>,<br>then <b>bold</b> <em>it</em> <del>no</del> <a href=\"https://x.example\">x</a> <span>plain</span><!-- hidden -->."
      )
        == [
          .paragraph(
            text(
              Run("Press "), Run("⌘", .code), Run("+"), Run("K", .code), Run(",\nthen "), Run("bold", .strong),
              Run(" "), Run("it", .emphasis), Run(" "), Run("no", .strikethrough), Run(" "),
              Run("x", link: "https://x.example"), Run(" plain.")))
        ])
    #expect(
      MarkdownBlock.parse("<div align=\"center\">\n  <p>Hello &amp;\n  <i>world</i></p>\n</div>\n\n<!-- note -->") == [
        .paragraph(text(Run("Hello & "), Run("world", .emphasis)))
      ])
    #expect(MarkdownBlock.parse("<p>&rsquo;&nbsp;&euro;&#x41;&#0;</p>") == [.paragraph("’\u{00A0}€A\u{FFFD}")])
    #expect(
      MarkdownBlock.parse("<img src=\"https://i.example/a.png\" alt=\"logo\">") == [
        .images([.init(source: "https://i.example/a.png", alt: "logo", link: nil)])
      ])
  }

  @Test func crlfReadsAsLF() {
    let md = "# T\r\n\r\n- a\r\n  - b\r\n\r\n```\r\nc\r\n```\r\n"
    #expect(MarkdownBlock.parse(md) == MarkdownBlock.parse(md.replacingOccurrences(of: "\r\n", with: "\n")))
  }

  @Test func deepNestingStaysBoundedAndKeepsItsText() {
    func depth(_ blocks: [MarkdownBlock]) -> Int {
      1
        + (blocks.map { block -> Int in
          switch block {
          case .quote(let inner, _, _), .details(_, _, let inner): depth(inner)
          case .list(_, let items): items.map { depth($0.blocks) }.max() ?? 0
          default: 0
          }
        }.max() ?? 0)
    }
    let quotes = MarkdownBlock.parse(String(repeating: ">", count: 10_000) + " deep text")
    let lists = MarkdownBlock.parse(String(repeating: "- ", count: 10_000) + "deep text")
    let staircase = MarkdownBlock.parse(
      (0..<600).map { String(repeating: " ", count: $0 * 2) + "- item\($0)" }.joined(separator: "\n"))
    let details = MarkdownBlock.parse(String(repeating: "<details>\n\n", count: 1_000) + "deep text")
    let emphasis = MarkdownBlock.parse(
      String(repeating: "*", count: 10_000) + "deep text" + String(repeating: "*", count: 10_000))
    for blocks in [quotes, lists, staircase, details, emphasis] { #expect(depth(blocks) <= 34) }
    #expect("\(quotes)".contains("deep text"))
    #expect("\(lists)".contains("deep text"))
    #expect("\(staircase)".contains("item599"))
    #expect("\(details)".contains("deep text"))
    #expect("\(emphasis)".contains("deep text"))
  }

  /// Each input takes well under a second, and over two minutes when the work
  /// grows with the square of the input. The limit leaves room for a loaded runner.
  @Test func hostileHTMLParsesQuickly() {
    for unit in ["<!--", "<!x ", "<a b c ", "<a b=\"", "<b>x", "<details>"] {
      let md = "<div>\n" + String(repeating: unit, count: 20_000)
      let start = Date()
      _ = MarkdownBlock.parse(md)
      #expect(Date().timeIntervalSince(start) < 10, "\(unit)")
    }
  }

  @Test func aLongReplyParsesQuickly() {
    let section =
      "## Step\n\nSome **bold** text with `code` and a [link](https://x.example).\n\n- a\n- b\n\n| x | y |\n|---|---|\n| 1 | 2 |\n\n```swift\nlet x = 1\n```\n\n"
    let md = String(repeating: section, count: 500)
    let start = Date()
    let blocks = MarkdownBlock.parse(md)
    #expect(blocks.count == 2_500)
    #expect(Date().timeIntervalSince(start) < 5)
  }

  // MARK: - Mermaid

  @Test(arguments: [MermaidDiagrams.storage, MermaidDiagrams.removal])
  func aBareMermaidLineBeforeADiagramIsAMermaidCodeBlock(diagram: String) {
    #expect(MarkdownBlock.parse("mermaid\n" + diagram) == [.code(language: "mermaid", text: diagram)])
  }

  @Test(arguments: [MermaidDiagrams.storage, MermaidDiagrams.removal])
  func aBareMermaidDiagramParsesAsTheFencedOneDoes(diagram: String) {
    #expect(MarkdownBlock.parse("mermaid\n" + diagram) == MarkdownBlock.parse("```mermaid\n" + diagram + "\n```"))
  }

  @Test func aBareMermaidDiagramKeepsTheTextAroundIt() {
    let md = "Here is the flow:\n\nmermaid\n\(MermaidDiagrams.storage)\n\nThat is all."

    #expect(
      MarkdownBlock.parse(md) == [
        .paragraph("Here is the flow:"), .code(language: "mermaid", text: MermaidDiagrams.storage),
        .paragraph("That is all."),
      ])
  }

  @Test func aBareMermaidDiagramReadsItsSourceLinesNotItsInlines() {
    let diagram = "flowchart LR\n  A[a *b* _c_ `d`<br/>e] --> B[x \\* y &amp; z]\n    B --> C"

    #expect(MarkdownBlock.parse("mermaid\n" + diagram) == [.code(language: "mermaid", text: diagram)])
  }

  @Test func aBareMermaidLineIgnoresTheSpacesAroundIt() {
    #expect(
      MarkdownBlock.parse("  mermaid  \nflowchart LR\n  A --> B") == [
        .code(language: "mermaid", text: "flowchart LR\n  A --> B")
      ])
  }

  @Test func aBareMermaidDiagramLosesTheIndentItsLinesShare() {
    #expect(
      MarkdownBlock.parse("mermaid\n  flowchart LR\n    A --> B\n  B --> C") == [
        .code(language: "mermaid", text: "flowchart LR\n  A --> B\nB --> C")
      ])
  }

  @Test func aBareMermaidDiagramWithWindowsLineEndingsReadsAsWithLF() {
    let lf = "mermaid\n" + MermaidDiagrams.removal

    #expect(MarkdownBlock.parse(lf.replacingOccurrences(of: "\n", with: "\r\n")) == MarkdownBlock.parse(lf))
  }

  /// Mermaid, not the parser, decides whether the text after the `mermaid` line is a diagram.
  @Test(arguments: [
    "graph TD\n  A --> B",
    "sequenceDiagram\n  Alice->>Bob: hi",
    "pie\n  \"a\" : 1",
    "graphs are nice\nand so on",
    "flowcharts help",
    "flowchart LR\n  subgraph one\n    A --> B\n  end",
  ])
  func anyTextAfterABareMermaidLineIsAMermaidCodeBlock(diagram: String) {
    #expect(MarkdownBlock.parse("mermaid\n" + diagram) == [.code(language: "mermaid", text: diagram)])
  }

  @Test func aBlankLineEndsABareMermaidDiagram() {
    #expect(
      MarkdownBlock.parse("mermaid\nflowchart LR\n  A --> B\n\n  B --> C") == [
        .code(language: "mermaid", text: "flowchart LR\n  A --> B"), .paragraph("B --> C"),
      ])
  }

  @Test func twoBareMermaidDiagramsInARowAreTwoCodeBlocks() {
    #expect(
      MarkdownBlock.parse("mermaid\nflowchart LR\nA --> B\n\nmermaid\nflowchart TD\nC --> D") == [
        .code(language: "mermaid", text: "flowchart LR\nA --> B"),
        .code(language: "mermaid", text: "flowchart TD\nC --> D"),
      ])
  }

  /// The `mermaid` line must be the whole first line of the paragraph, in lowercase, with more lines after it.
  @Test(arguments: [
    ("mermaid", [MarkdownBlock.paragraph("mermaid")]),
    ("mermaid\n\nflowchart LR\n  A --> B", [.paragraph("mermaid"), .paragraph("flowchart LR\nA --> B")]),
    ("Diagram:\nmermaid\nflowchart LR\n  A --> B", [.paragraph("Diagram:\nmermaid\nflowchart LR\nA --> B")]),
    ("mermaid diagram:\nflowchart LR\n  A --> B", [.paragraph("mermaid diagram:\nflowchart LR\nA --> B")]),
    ("Mermaid\nflowchart LR\n  A --> B", [.paragraph("Mermaid\nflowchart LR\nA --> B")]),
    ("`mermaid`\nflowchart LR", [.paragraph(text(Run("mermaid", .code), Run("\nflowchart LR")))]),
  ])
  func aParagraphWithoutABareMermaidFirstLineStaysAParagraph(markdown: String, expected: [MarkdownBlock]) {
    #expect(MarkdownBlock.parse(markdown) == expected)
  }

  @Test func aMermaidParagraphInsideAListStaysAParagraph() {
    #expect(
      MarkdownBlock.parse("- mermaid\n  flowchart LR\n  A --> B") == [
        .list(number: nil, items: [item("mermaid\nflowchart LR\nA --> B")])
      ])
  }

  @Test func aMermaidParagraphInsideAQuoteStaysAParagraph() {
    #expect(
      MarkdownBlock.parse("> mermaid\n> flowchart LR\n>   A --> B") == [
        .quote([.paragraph("mermaid\nflowchart LR\nA --> B")], source: "mermaid\nflowchart LR\n  A --> B")
      ])
  }

  @Test func aMermaidParagraphInsideAQuoteWithLazyLinesStaysAParagraph() {
    #expect(
      MarkdownBlock.parse("> mermaid\nflowchart LR\n  A --> B") == [
        .quote([.paragraph("mermaid\nflowchart LR\nA --> B")], source: "mermaid\nflowchart LR\nA --> B")
      ])
  }

  @Test func mermaidSourcesListsFencedAndBareDiagramsInOrder() {
    let md = """
      Intro

      ```mermaid
      flowchart LR
        A --> B
      ```

      ```swift
      let x = 1
      ```

      mermaid
      graph TD
        C --> D

      ```mermaid title="Flow"
      pie
        "a" : 1
      ```
      """

    #expect(
      MarkdownBlock.mermaidSources(md) == ["flowchart LR\n  A --> B", "graph TD\n  C --> D", "pie\n  \"a\" : 1"])
  }

  @Test func mermaidSourcesMatchesTheFenceLanguageInAnyCase() {
    #expect(MarkdownBlock.mermaidSources("```MERMAID\ngraph TD\n  A --> B\n```") == ["graph TD\n  A --> B"])
    #expect(MarkdownBlock.isMermaid("Mermaid"))
    #expect(!MarkdownBlock.isMermaid("text"))
    #expect(!MarkdownBlock.isMermaid(nil))
  }

  @Test func mermaidSourcesHoldsBothTestDiagramsVerbatim() {
    let md = "mermaid\n\(MermaidDiagrams.storage)\n\n```mermaid\n\(MermaidDiagrams.removal)\n```"

    #expect(MarkdownBlock.mermaidSources(md) == [MermaidDiagrams.storage, MermaidDiagrams.removal])
  }

  @Test func mermaidSourcesIncludesDiagramsNestedInListsQuotesDetailsAndFootnotes() {
    let md = """
      - item

        ```mermaid
        flowchart LR
          A --> B
        ```

      > ```mermaid
      > graph TD
      >   C --> D
      > ```

      <details>
      <summary>Flow</summary>

      ```mermaid
      sequenceDiagram
        Alice->>Bob: hi
      ```

      </details>

      Cited[^1]

      [^1]: Flow

          ```mermaid
          graph LR
            E --> F
          ```
      """

    #expect(
      MarkdownBlock.mermaidSources(md) == [
        "flowchart LR\n  A --> B", "graph TD\n  C --> D", "sequenceDiagram\n  Alice->>Bob: hi", "graph LR\n  E --> F",
      ])
  }

  @Test(arguments: [
    "",
    "Just prose about mermaid diagrams.",
    "```\nflowchart LR\n  A --> B\n```",
    "```text\nflowchart LR\n  A --> B\n```",
    "    flowchart LR\n      A --> B",
    "- mermaid\n  flowchart LR\n  A --> B",
    "> mermaid\n> flowchart LR",
    "mermaid",
  ])
  func mermaidSourcesIsEmptyWithoutAMermaidCodeBlock(markdown: String) {
    #expect(MarkdownBlock.mermaidSources(markdown) == [])
  }

  @Test func aBareMermaidParagraphInsideDetailsStaysAParagraph() {
    let blocks = MarkdownBlock.parse(
      "<details>\n<summary>Example</summary>\n\nmermaid\nis a mythical creature\n\n</details>")
    #expect(
      MarkdownBlock.mermaidSources(
        "<details>\n<summary>Example</summary>\n\nmermaid\nis a mythical creature\n\n</details>"
      ).isEmpty)
    guard case .details(_, _, let inner)? = blocks.first else {
      Issue.record("expected a details block, got \(blocks)")
      return
    }
    #expect(inner == [.paragraph("mermaid\nis a mythical creature")])
  }

  @Test func aBareMermaidParagraphAfterAByteOrderMarkIsADiagram() {
    #expect(
      MarkdownBlock.parse("\u{FEFF}mermaid\nflowchart LR\nA --> B") == [
        .code(language: "mermaid", text: "flowchart LR\nA --> B")
      ])
  }

  @Test func anInlineRunOfBackticksBeforeMermaidIsNotADiagram() {
    #expect(MarkdownBlock.mermaidSources("- **Inbox:** ```mermaid code fences render as diagrams.").isEmpty)
  }

  @Test func aFenceLanguageWrittenAsACharacterReferenceIsFound() {
    #expect(MarkdownBlock.mermaidSources("```merm&#97;id\ngraph TD\nA --> B\n```") == ["graph TD\nA --> B"])
  }

  @Test(arguments: [
    "[r]:\nmermaid\nmermaid\nflowchart LR\nA --> B",
    "merm&#97;id\nordinary prose\nmermaid\ninfo",
  ])
  func aParagraphWhoseFirstLineIsNotTheMarkerIsNotADiagram(markdown: String) {
    #expect(MarkdownBlock.mermaidSources(markdown).isEmpty)
  }

  @Test func aMarkerLineThatEndsInANonBreakingSpaceIsADiagram() {
    #expect(MarkdownBlock.mermaidSources("mermaid\u{A0}\nflowchart LR\nA --> B") == ["flowchart LR\nA --> B"])
  }

  @Test func aMarkerLineWithATrailingByteOrderMarkStaysProse() {
    #expect(MarkdownBlock.mermaidSources("Intro\n\nmermaid\u{FEFF}\nis a mythical creature").isEmpty)
  }
}
