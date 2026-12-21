import AppKit
import SwiftUI
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

/// A link in rich text: the text it covers and the URL it opens.
struct RichLink: Equatable, Sendable, CustomStringConvertible {
  let text: String
  let url: String

  var description: String { "\(text) -> \(url)" }
}

private let drafts = [
  "Could someone review #1?",
  "**bold** and `code`",
  "> quoted line\n>\n> second paragraph",
  "- one\n- two\n\n1. first",
  "[a link](https://github.com/PostHog/posthog/pull/131397)",
  "Blocked on PostHog/posthog-private#2107",
  "```swift\nfunc f() {\n    return 1\n}\n```",
  "| a | b |\n| - | - |\n| 1 | 2 |",
  #"say "hi" \ bye"#,
  "a < b & c",
  "emoji 👋🏽 and é",
]

private let otherType = NSPasteboard.PasteboardType("com.switchboard.draft-test.other")

@MainActor
@Suite struct DraftCopyTests {
  /// Runs the body with a pasteboard of its own, so a test never reads or
  /// changes the user's clipboard. The pasteboard is released afterwards.
  func withPasteboard(_ body: (NSPasteboard) throws -> Void) rethrows {
    let board = NSPasteboard(name: NSPasteboard.Name("draft-test-\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    try body(board)
  }

  /// The pasteboard's RTF read back as attributed text.
  func richText(_ board: NSPasteboard) -> NSAttributedString? {
    board.data(forType: .rtf).flatMap { NSAttributedString(rtf: $0, documentAttributes: nil) }
  }

  /// Each run of the RTF that carries a `.link` attribute. The attribute can hold a URL or a string.
  func links(_ board: NSPasteboard) -> [RichLink] {
    guard let text = richText(board) else { return [] }
    var links: [RichLink] = []
    text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
      guard let url = (value as? URL)?.absoluteString ?? (value as? String) else { return }
      links.append(RichLink(text: text.attributedSubstring(from: range).string, url: url))
    }
    return links
  }

  @Test func copiesThePlainTextAsAString() {
    withPasteboard { board in
      DraftCopy.copy("Could someone review #1?", to: board)

      #expect(board.string(forType: .string) == "Could someone review #1?")
    }
  }

  @Test func reportsAWriteThatThePasteboardTook() {
    withPasteboard { board in
      #expect(DraftCopy.copy("a [link](https://example.org)", to: board))
      #expect(DraftCopy.copyPlain("text", to: board))
    }
  }

  @Test func replacesAnEarlierValue() {
    withPasteboard { board in
      board.clearContents()
      board.setString("an earlier copy", forType: .string)
      #expect(board.string(forType: .string) == "an earlier copy")

      DraftCopy.copy("Could someone review #1?", to: board)

      #expect(board.string(forType: .string) == "Could someone review #1?")
    }
  }

  @Test func replacesAnEarlierHTMLValue() {
    withPasteboard { board in
      board.clearContents()
      board.setString("<b>earlier</b>", forType: .html)

      DraftCopy.copy("Could someone review #1?", to: board)

      #expect(board.string(forType: .html) == MarkdownCopy.html("Could someone review #1?"))
    }
  }

  @Test func clearsAnEarlierValueOfAnotherType() {
    withPasteboard { board in
      board.clearContents()
      board.setString("earlier", forType: otherType)
      #expect(board.string(forType: otherType) == "earlier")

      DraftCopy.copy("Could someone review #1?", to: board)

      #expect(board.string(forType: otherType) == nil)
    }
  }

  @Test(arguments: drafts)
  func writesTheHTMLRTFAndPlainTextOfTheMarkdown(_ markdown: String) {
    withPasteboard { board in
      DraftCopy.copy(markdown, to: board)

      #expect(board.string(forType: .html) == MarkdownCopy.html(markdown))
      #expect(richText(board) != nil)
      #expect(board.string(forType: .string) == MarkdownCopy.plainText(markdown))
    }
  }

  @Test func writesTheThreeTypes() throws {
    try withPasteboard { board in
      DraftCopy.copy("a [link](https://example.com/x)", to: board)

      let types = try #require(board.types)
      #expect(types.contains(.html))
      #expect(types.contains(.rtf))
      #expect(types.contains(.string))
    }
  }

  @Test(arguments: [
    (
      "Please see [the PR](https://github.com/PostHog/posthog/pull/131397).",
      RichLink(text: "the PR", url: "https://github.com/PostHog/posthog/pull/131397")
    ),
    (
      "Blocked on PostHog/posthog-private#2107 for now",
      RichLink(text: "PostHog/posthog-private#2107", url: "https://github.com/PostHog/posthog-private/issues/2107")
    ),
    ("<https://example.com/x>", RichLink(text: "https://example.com/x", url: "https://example.com/x")),
    ("see https://example.com/x now", RichLink(text: "https://example.com/x", url: "https://example.com/x")),
    ("[t](https://example.com/?a=1&b=2)", RichLink(text: "t", url: "https://example.com/?a=1&b=2")),
    (
      "[fix-cache](switchboard://session/swb_eb4ec)",
      RichLink(text: "fix-cache", url: "switchboard://session/swb_eb4ec")
    ),
    ("[open](switchboard://session/fix&#32;)", RichLink(text: "open", url: "switchboard://session/fix%20")),
    ("[x](https://example.org/a&#32;)", RichLink(text: "x", url: "https://example.org/a%20")),
    ("![a chart](https://example.com/chart.png)", RichLink(text: "a chart", url: "https://example.com/chart.png")),
    (
      "![](https://example.com/chart.png)",
      RichLink(text: "https://example.com/chart.png", url: "https://example.com/chart.png")
    ),
    (
      "![[docs](https://example.com/docs)](https://example.com/chart.png)",
      RichLink(text: "docs", url: "https://example.com/chart.png")
    ),
  ])
  func writesTheLinksAsRTFHyperlinks(_ markdown: String, _ link: RichLink) {
    withPasteboard { board in
      DraftCopy.copy(markdown, to: board)

      #expect(links(board) == [link])
    }
  }

  @Test func writesEveryLinkOfTheDraftAsAnRTFHyperlink() {
    withPasteboard { board in
      DraftCopy.copy("See PostHog/posthog#1 and [the docs](https://posthog.com/docs).", to: board)

      #expect(
        links(board) == [
          RichLink(text: "PostHog/posthog#1", url: "https://github.com/PostHog/posthog/issues/1"),
          RichLink(text: "the docs", url: "https://posthog.com/docs"),
        ])
    }
  }

  /// The HTML import reads the page as UTF-8 only when the page says so, so this checks the charset.
  @Test func keepsNonASCIITextInTheRTF() {
    withPasteboard { board in
      DraftCopy.copy("emoji 👋🏽 and é in [café ☕](https://example.com/x)", to: board)

      #expect(richText(board)?.string.contains("emoji 👋🏽 and é in café ☕") == true)
      #expect(links(board) == [RichLink(text: "café ☕", url: "https://example.com/x")])
    }
  }

  @Test func setsTheRTFFonts() throws {
    try withPasteboard { board in
      DraftCopy.copy("Use `x`.", to: board)

      let text = try #require(richText(board))
      let fonts = (0..<text.length).compactMap {
        (text.attribute(.font, at: $0, effectiveRange: nil) as? NSFont)?.familyName
      }
      #expect(fonts.contains("Helvetica Neue"))
      #expect(fonts.contains("Menlo"))
    }
  }

  @Test func leavesNoMarkdownSyntaxInTheRTFText() {
    withPasteboard { board in
      DraftCopy.copy("**bold** and `code` and [a link](https://example.com/x)", to: board)

      let text = richText(board)?.string ?? ""
      #expect(text.contains("bold and code and a link"))
      #expect(!text.contains("**"))
      #expect(!text.contains("`"))
      #expect(!text.contains("]("))
    }
  }

  @Test(arguments: [
    "**bold** `code`\n    indented",
    "```swift\nfunc f() {\n    return 1\n}\n```",
    "flowchart TD\n  A[Start] --> B{Is it?}\n  B -->|Yes| C[OK]",
    "\tline with a tab\n\nand a trailing newline\n",
    "emoji 👋🏽 and é",
  ])
  func copyPlainWritesTheTextExactly(_ text: String) {
    withPasteboard { board in
      DraftCopy.copyPlain(text, to: board)

      #expect(board.string(forType: .string) == text)
    }
  }

  /// A Mermaid diagram's source copies exactly, like code. A draft and a quote copy as rich text.
  @Test func onlyTheDiagramButtonCopiesPlainText() {
    #expect(DraftCopyButton.diagram("flowchart TD").content == .exact("flowchart TD"))
    #expect(
      DraftCopyButton.quote([.paragraph("x")], alert: nil).content == .rich(.quote([.paragraph("x")], alert: nil)))
    #expect(DraftCopyButton(text: "x").content == .rich(.markdown("x")))
    #expect(DraftCopyButton(text: "x", plainOnly: true).content == .exact("x"))
  }

  @Test func copyPlainClearsTheRichTypesOfAnEarlierCopy() {
    withPasteboard { board in
      DraftCopy.copy("a [link](https://example.com/x)", to: board)
      #expect(board.string(forType: .html) != nil)
      #expect(board.data(forType: .rtf) != nil)

      DraftCopy.copyPlain("let x = 1", to: board)

      #expect(board.string(forType: .html) == nil)
      #expect(board.data(forType: .rtf) == nil)
    }
  }

  /// A reply pastes into GitHub, so its button copies the source and no HTML. Another draft copies rich text.
  @Test(
    arguments: [
      ("https://github.com/PostHog/charts/pull/18303#discussion_r1001", "Use `x`.", false),
      (nil, "Use x.", true),
    ] as [(String?, String, Bool)])
  func theDraftButtonCopiesRichTextUnlessTheDraftIsAReply(_ replyTo: String?, _ text: String, _ rich: Bool) throws {
    try withPasteboard { board in
      let draft = InboxDraft(TriageDraft(label: nil, text: "Use `x`.", replyTo: replyTo), number: 1)
      let hosted = HostedView(DraftView(draft: draft).environment(\.copyPasteboard, board.name))
      let button = try #require(hosted.elements.first { $0.role == "AXButton" && $0.label == "Copy draft" })

      #expect(button.press())

      #expect(board.string(forType: .string) == text)
      #expect((board.string(forType: .html) != nil) == rich)
    }
  }

  @Test(arguments: [
    "Could you review #7 (Show <br> in the preview)? https://github.com/o/r/pull/7",
    "Review these:\n\n- #1: Handle __init__ https://github.com/o/r/pull/1",
  ])
  func theNudgeButtonCopiesItsTextExactly(_ text: String) throws {
    try withPasteboard { board in
      let hosted = HostedView(NudgeDraftView(title: "Nudge", generated: text).environment(\.copyPasteboard, board.name))
      let button = try #require(hosted.elements.first { $0.role == "AXButton" && $0.label == "Copy draft" })

      #expect(button.press())

      #expect(board.string(forType: .string) == text)
      #expect(board.string(forType: .html) == nil)
    }
  }

  /// The view draws a footnote's definition at the end of the text, outside the quote that holds its line.
  @Test(arguments: [
    ("- > [!WARNING]\n  > careful", "[!WARNING]\ncareful"),
    ("> [!WARNING]\n> careful", "Warning\ncareful"),
    ("> [!NOTE]\n> see this[^1]\n>\n> [^1]: foot", "Note\nsee this[1]"),
    ("one[^a]\n\n> two[^b]\n\n[^a]: A\n\n[^b]: B", "two[2]"),
    ("> mermaid\n> this has **bold**", "mermaid\nthis has bold"),
    ("- > mermaid\n  > this has **bold**", "mermaid\nthis has bold"),
    ("> Read [guide].\n\n[guide]: https://example.org/path", "Read guide (https://example.org/path)."),
    ("> plain **quote**", "plain quote"),
    ("> [!NOTE]\n> foo\n===", "Note\nfoo\n==="),
    ("> foo\nlazy **bold**", "foo\nlazy bold"),
    ("  > \t**x**", "**x**"),
    (">\t**x**", "x"),
    ("- > [!NOTE]\n  >\n  >\t**x**", "[!NOTE]\n\nx"),
    ("- > [!NOTE]\n  >\n  > \t**x**", "[!NOTE]\n\n**x**"),
    ("<details open>\n\n> [!TIP]\n> inside\n\n</details>", "Tip\ninside"),
  ])
  func theQuoteButtonCopiesTheBlocksAndTitleThatTheViewDraws(_ markdown: String, _ expected: String) throws {
    try withPasteboard { board in
      let view = MarkdownView(text: markdown).environment(\.markdownQuoteCopy, true)
      let hosted = HostedView(view.environment(\.copyPasteboard, board.name))
      let button = try #require(hosted.buttons(naming: DraftCopyButton.quoteLabel).first)

      #expect(button.press())

      #expect(board.string(forType: .string) == expected)
    }
  }
}
