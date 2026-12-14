import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

@MainActor
private func copyQuoteButtons(_ hosted: HostedView) -> [HostedElement] {
  hosted.buttons(naming: DraftCopyButton.quoteLabel)
}

/// A Summary text and the number of "Copy quote" buttons it shows with `markdownQuoteCopy` on.
struct QuoteCopyViewCase: CustomTestStringConvertible, Sendable {
  let name: String
  let markdown: String
  let buttons: Int

  var testDescription: String { name }

  static let all: [QuoteCopyViewCase] = [
    .init(name: "one-line quote", markdown: "> Could someone review #1?", buttons: 1),
    .init(
      name: "quote with a link and inline code",
      markdown: "> Could someone from feature flags review [#146157](https://x.example) `flags`?", buttons: 1),
    .init(name: "multi-line quote", markdown: "> one\n> two\n> three", buttons: 1),
    .init(name: "nested quote", markdown: "> outer\n> > inner", buttons: 1),
    .init(name: "list inside a quote with a quote inside it", markdown: "> - a\n>   > b", buttons: 1),
    .init(name: "two quotes", markdown: "> one\n\n> two", buttons: 2),
    .init(name: "quote in a list item", markdown: "- > in a list", buttons: 1),
    .init(name: "GitHub alert", markdown: "> [!NOTE]\n> Body", buttons: 1),
    .init(name: "quote in an open details element", markdown: "<details open>\n\n> q\n\n</details>", buttons: 1),
    .init(name: "quote in a cited footnote", markdown: "Text[^1]\n\n[^1]: > in note", buttons: 1),
    .init(name: "paragraph and no quote", markdown: "Just a paragraph.", buttons: 0),
  ]
}

@MainActor
@Suite struct MarkdownQuoteCopyViewTests {
  // MARK: - MarkdownView with and without the flag

  @Test(arguments: QuoteCopyViewCase.all)
  func withTheFlagEachOutermostQuoteShowsOneCopyButton(_ shape: QuoteCopyViewCase) {
    let hosted = HostedView(MarkdownView(text: shape.markdown).environment(\.markdownQuoteCopy, true))

    #expect(copyQuoteButtons(hosted).count == shape.buttons)
  }

  /// The flag-on test above is this test's control. It shows the buttons for the same texts.
  @Test(arguments: QuoteCopyViewCase.all)
  func withoutTheFlagNoQuoteShowsACopyButton(_ shape: QuoteCopyViewCase) {
    let hosted = HostedView(MarkdownView(text: shape.markdown))

    #expect(copyQuoteButtons(hosted).isEmpty)
  }

  // MARK: - the Inbox Summary

  @Test func aQuotedSummaryInTheInboxShowsOneCopyButton() {
    var session = needsItem("quote")
    session.triage?.summary = "> Could someone review #1?"

    let hosted = HostedView(
      TriageDetail(session: session)
        .environmentObject(offlineModel())
        .frame(width: ListDetailSplit<EmptyView, EmptyView>.detailMinWidth))

    #expect(copyQuoteButtons(hosted).count == 1)
  }

  // MARK: - DraftCopyButton labels

  @Test func aDraftCopyButtonWithoutALabelIsLabeledCopyDraft() {
    let hosted = HostedView(DraftCopyButton(text: "x"))

    #expect(hosted.elements.filter { $0.role == "AXButton" }.map(\.label) == ["Copy draft"])
  }

  @Test func aQuoteCopyButtonIsLabeledCopyQuote() {
    let hosted = HostedView(DraftCopyButton.quote([.paragraph("x")], alert: nil))

    #expect(hosted.elements.filter { $0.role == "AXButton" }.map(\.label) == ["Copy quote"])
  }

  // MARK: - first-line layout

  /// The first line's button copies the whole opening quote, as the parser reads it in the whole summary.
  @Test(arguments: [
    ("> a\n> b\n\nrest", "a\nb"),
    (
      "> Could someone from feature flags review [#146157](https://x.example) `flags`?\n> Thanks.",
      "Could someone from feature flags review #146157 (https://x.example) flags?\nThanks."
    ),
    (">\u{301}a", "\u{301}a"),
    ("\u{FEFF}> a\n> b", "a\nb"),
    ("> [!NOTE]\n> look", "Note\nlook"),
    ("> [!NOTE]", "[!NOTE]"),
    ("> look", "look"),
    ("> [!NOTE]\n> foo\n===", "Note\nfoo\n==="),
    ("  > \t**x**", "**x**"),
    ("> Read [guide].\n\n[guide]: https://example.org/path", "Read guide (https://example.org/path)."),
    ("> [!NOTE]\n> see this[^1]\n>\n> [^1]: foot", "Note\nsee this[1]"),
    ("> mermaid\n> this has **bold**", "mermaid\nthis has bold"),
  ])
  func theFirstLineCopiesTheOpeningQuoteAsTheParserReadsIt(_ summary: String, _ expected: String) throws {
    let quote = try #require(MarkdownView.firstQuote(summary))

    #expect(MarkdownCopy.plainText(.quote(quote.blocks, alert: quote.alert)) == expected)
  }

  @Test(arguments: ["text\n\n> q", "- > q", "", "Just a paragraph."])
  func theFirstLineHasNoQuoteToCopyWhenAnotherBlockOpensTheText(_ summary: String) {
    #expect(MarkdownView.firstQuote(summary) == nil)
  }
}
