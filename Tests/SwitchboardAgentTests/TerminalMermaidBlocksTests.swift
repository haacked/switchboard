import Foundation
import Testing
import os

@testable import SwitchboardCore

/// Pads each row with trailing spaces, as the terminal reports it.
private func padded(_ rows: [String]) -> [String] {
  rows.map { $0 + String(repeating: " ", count: max(0, 80 - $0.count)) }
}

/// A reply whose `block` has a blank row and prose on both sides.
private func screen(_ block: [String]) -> [String] {
  padded(["\u{23FA} Here is the diagram:", ""] + block + ["", "  Done."])
}

private func screenCutByTop(_ block: [String]) -> [String] { padded(block + ["", "  Done."]) }

private func screenCutByBottom(_ block: [String]) -> [String] {
  padded(["\u{23FA} Here is the diagram:", ""] + block)
}

private func message(_ source: String, language: String = "mermaid") -> String {
  "Here is the diagram:\n\n```\(language)\n\(source)\n```\n\nDone."
}

private func code(_ rows: ClosedRange<Int>, _ source: String, isMermaid: Bool = true) -> TerminalBlock {
  TerminalBlock(kind: .code, rows: rows, copy: .text(source), isMermaid: isMermaid)
}

private let shortDiagram = "graph TD\n  A[Start here] --> B[Middle]\n  B --> C[End]"
private let shortRows = ["  mermaid", "  graph TD", "    A[Start here] --> B[Middle]", "    B --> C[End]"]

private let longDiagram = """
  graph TD
    A[Start here] --> B{Is it a long label that wraps past the edge of the pane when drawn?}

    B --> C[End]
  """

/// The rows that Claude Code 2.1.358 draws for `longDiagram` at 80 columns.
private let longRows = [
  "  mermaid",
  "  graph TD",
  "    A[Start here] --> B{Is it a long label that wraps past the edge of the pane…",
  "",
  "    B --> C[End]",
]

@Suite struct TerminalMermaidBlocksTests {
  // MARK: - Label rows

  @Test(arguments: [("mermaid", true), ("Mermaid", true), ("MERMAID", true), ("dot", false)])
  func aLabelledBlockIncludesItsLabelRow(language: String, isMermaid: Bool) {
    let rows = screen(["  \(language)"] + shortRows.dropFirst())
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(shortDiagram, language: language)]) == [
        code(2...5, shortDiagram, isMermaid: isMermaid)
      ])
  }

  @Test(arguments: ["swift", ""])
  func aBlockWithoutALabelRowIsNotMermaid(language: String) {
    let source = "let first = 1\nlet second = 2"
    let rows = screen(["  let first = 1", "  let second = 2"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(source, language: language)]) == [
        code(2...3, source, isMermaid: false)
      ])
  }

  @Test func aLabelThatIsNotTheFenceLanguageDoesNotMatch() {
    #expect(
      TerminalBlocks.find(rows: screen(shortRows), messages: [message(shortDiagram, language: "dot")]) == [])
  }

  @Test func aLabelWithATextRowDirectlyAboveDoesNotMatch() {
    let rows = screen(["  Some prose."] + shortRows)
    #expect(TerminalBlocks.find(rows: rows, messages: [message(shortDiagram)]) == [])
  }

  @Test func theWordMermaidAboveUnrelatedTextDoesNotMatch() {
    let rows = screen(["  mermaid", "  is a language for drawing diagrams."])
    #expect(TerminalBlocks.find(rows: rows, messages: [message(shortDiagram)]) == [])
  }

  @Test func aLabelAloneAtTheBottomDoesNotMatch() {
    #expect(TerminalBlocks.find(rows: screenCutByBottom(["  mermaid"]), messages: [message(shortDiagram)]) == [])
  }

  // MARK: - Whole blocks

  @Test func aBlankLineInsideADiagramStaysInTheBlock() {
    let source = "graph TD\n  A --> B\n\n  B --> C"
    let rows = screen(["  mermaid", "  graph TD", "    A --> B", "", "    B --> C"])
    #expect(TerminalBlocks.find(rows: rows, messages: [message(source)]) == [code(2...6, source)])
  }

  @Test(arguments: [
    ["       A[Start here] --> B[Middle]", "       B --> C[End]"],
    ["       A[Start here] --> B[Mi…", "       B --> C[End]"],
  ])
  func aDiagramInAListItemMatches(edges: [String]) {
    let list = "1. Draw it:\n\n   ```mermaid\n   graph TD\n     A[Start here] --> B[Middle]\n     B --> C[End]\n   ```"
    let rows = padded(["\u{23FA} 1. Draw it:", "", "     mermaid", "     graph TD"] + edges + [""])
    #expect(TerminalBlocks.find(rows: rows, messages: [list]) == [code(2...5, shortDiagram)])
  }

  @Test(arguments: [[], ["  mermaid"]])
  func aWrappedDrawingMatches(label: [String]) {
    let rows = screen(
      label + [
        "  graph TD",
        "    A[Start here] --> B{Is it a long label that wraps past the edge of the pane",
        "  when drawn?}",
        "",
        "    B --> C[End]",
      ])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(longDiagram)]) == [code(2...(6 + label.count), longDiagram)])
  }

  @Test func aDiagramInAnEarlierMessageMatches() {
    let messages = ["A later reply.", message("let x = 1", language: "swift"), message(longDiagram)]
    #expect(TerminalBlocks.find(rows: screen(longRows), messages: messages) == [code(2...6, longDiagram)])
  }

  // MARK: - Cut rows

  /// An extra blank row can follow a block that has a cut row.
  @Test(arguments: [[], [""]])
  func aDiagramWithACutRowMatches(extraRows: [String]) {
    let rows = screen(longRows + extraRows)
    #expect(TerminalBlocks.find(rows: rows, messages: [message(longDiagram)]) == [code(2...6, longDiagram)])
  }

  @Test func aCutRowInABlockWithoutALabelMatches() {
    let source = "let greeting = \"Hello, this is a long line\"\nprint(greeting)"
    let rows = screen(["  let greeting = \"Hello, th…", "  print(greeting)"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(source, language: "swift")]) == [
        code(2...3, source, isMermaid: false)
      ])
  }

  @Test(arguments: [
    // A cut inside wide characters can end in two ellipses.
    ("A[これは長い日本語のラベルです] --> B[終わり]", "A[これは長い日本語のラ……"),
    // Rows that show the whole line.
    ("A[Loading…] --> B[Ready to go]", "A[Loading…] --> B[Ready to go]"),
    ("A --> B: Loading the page…", "A --> B: Loading the page…"),
    // Cut rows of lines that also contain an ellipsis.
    ("A[Loading…] --> B[Ready to go]", "A[Loading…] --> B[Rea…"),
    ("A --> B: Loading… then ready", "A --> B: Loading……"),
    // The cut falls on the line's own ellipsis.
    ("A --> B: Loading… then ready", "A --> B: Loading…"),
    ("A --> B: Loading … then ready", "A --> B: Loading…"),
    ("A --> B: Loading the page…", "A --> B: Loading the…"),
  ])
  func aLineWithEllipsesMatches(line: String, shown: String) {
    let source = "graph TD\n  \(line)\n  B --> C"
    let rows = screen(["  mermaid", "  graph TD", "    \(shown)", "    B --> C"])
    #expect(TerminalBlocks.find(rows: rows, messages: [message(source)]) == [code(2...5, source)])
  }

  @Test(arguments: [
    // No character of the line is visible.
    "    …",
    "    ……",
    // No character of the line is hidden.
    "    A[Start here] --> B[Middle]…",
    "    A[Start here] --> B[Middle]……",
    // The row does not start where the line starts.
    "    here] --> B[Mid…",
    // The visible part differs from the line.
    "    A[Start there] --> B[Mid…",
  ])
  func aRowThatIsNotACutSourceLineDoesNotMatch(shown: String) {
    let rows = screen(["  mermaid", "  graph TD", shown, "    B --> C[End]"])
    #expect(TerminalBlocks.find(rows: rows, messages: [message(shortDiagram)]) == [])
  }

  @Test func aCutRowDoesNotHideTheLinesAfterIt() {
    let rows = screen(["  mermaid", "  graph T…", "    B --> C[End]"])
    #expect(TerminalBlocks.find(rows: rows, messages: [message(shortDiagram)]) == [])
  }

  /// The count covers the whole match, without the label, the spaces, and the `…`.
  @Test(arguments: [("cdefghijkl", true), ("cdefghijk", false)])
  func aMatchWithACutRowNeedsTwelveVisibleCharacters(shown: String, matches: Bool) {
    let source = "ab\ncdefghijklmnop"
    let rows = screen(["  mermaid", "  ab", "  \(shown)…"])
    #expect(TerminalBlocks.find(rows: rows, messages: [message(source)]) == (matches ? [code(2...4, source)] : []))
  }

  // MARK: - Blocks cut by the edge of the screen

  @Test(arguments: [
    // Only the label row is above the screen.
    (shortDiagram, Array(shortRows.dropFirst())),
    (shortDiagram, Array(shortRows.dropFirst(2))),
    (longDiagram, Array(longRows.dropFirst(2))),
  ])
  func aDiagramCutByTheTopMatches(source: String, visible: [String]) {
    #expect(
      TerminalBlocks.find(rows: screenCutByTop(visible), messages: [message(source)]) == [
        code(0...(visible.count - 1), source)
      ])
  }

  @Test func aCutRowAtTheTopThatStartsInsideALineDoesNotMatch() {
    let rows = screenCutByTop(["  here] --> B{Is it a long label that…", "", "    B --> C[End]"])
    #expect(TerminalBlocks.find(rows: rows, messages: [message(longDiagram)]) == [])
  }

  @Test(arguments: [(shortDiagram, Array(shortRows.prefix(3))), (longDiagram, Array(longRows.prefix(3)))])
  func aDiagramCutByTheBottomMatches(source: String, visible: [String]) {
    #expect(
      TerminalBlocks.find(rows: screenCutByBottom(visible), messages: [message(source)]) == [code(2...4, source)])
  }

  // MARK: - Several diagrams that fit

  @Test(arguments: [
    screen(longRows),
    screenCutByTop(Array(longRows.dropFirst(2))),
    screenCutByBottom(Array(longRows.prefix(3))),
  ])
  func aCutThatHidesTheDifferenceBetweenTwoDiagramsMatchesNeither(rows: [String]) {
    let other = longDiagram.replacing("when drawn?", with: "when resized?")
    #expect(TerminalBlocks.find(rows: rows, messages: [message(other), message(longDiagram)]) == [])
  }

  /// The rows show one diagram's whole line, and they could also be a cut row of the other's.
  @Test(arguments: [true, false])
  func aCutOfOneDiagramThatIsAWholeLineOfAnotherMatchesNeither(literalIsNewer: Bool) {
    let literal = "graph TD\n  A --> B: Loading the page…\n  B --> C"
    let longer = "graph TD\n  A --> B: Loading the page slowly\n  B --> C"
    let messages = [message(literal), message(longer)]
    let rows = screen(["  mermaid", "  graph TD", "    A --> B: Loading the page…", "    B --> C"])
    #expect(TerminalBlocks.find(rows: rows, messages: literalIsNewer ? messages : messages.reversed()) == [])
  }

  @Test func diagramsThatDifferOnlyInUnicodeFormAreNotMermaid() {
    let composed = "graph TD\n  A[Caf\u{E9} open] --> B"
    let combining = "graph TD\n  A[Cafe\u{301} open] --> B"
    let rows = screen(["  mermaid", "  graph TD", "    A[Caf\u{E9} open] --> B"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(composed), message(combining)]) == [
        code(2...4, composed, isMermaid: false)
      ])
  }

  @Test func aDiagramThatANewerPlainFenceRepeatsIsMermaid() {
    let messages = [message(longDiagram, language: ""), message(longDiagram)]
    let rows = screenCutByTop(Array(longRows.dropFirst()))
    #expect(TerminalBlocks.find(rows: rows, messages: messages) == [code(0...3, longDiagram)])
  }

  @Test func aVisibleDifferencePicksTheRightDiagram() {
    let other = longDiagram.replacing("C[End]", with: "C[Stop]")
    let messages = [message(other), message(longDiagram)]
    #expect(TerminalBlocks.find(rows: screen(longRows), messages: messages) == [code(2...6, longDiagram)])
  }

  @Test func theSameDiagramInTwoMessagesMatches() {
    let messages = [message(longDiagram), message(longDiagram)]
    #expect(TerminalBlocks.find(rows: screen(longRows), messages: messages) == [code(2...6, longDiagram)])
  }

  @Test func diagramsThatDifferOnlyBelowTheScreenCopyTheNewestAndAreNotMermaid() {
    let newest = shortDiagram.replacing("C[End]", with: "C[Stop]")
    let rows = screenCutByBottom(Array(shortRows.prefix(3)))
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(newest), message(shortDiagram)]) == [
        code(2...4, newest, isMermaid: false)
      ])
  }

  /// The bottom of the screen can cut the longer diagram just where the shorter one ends.
  @Test(arguments: [true, false])
  func aDiagramThatAnotherOneExtendsIsNotMermaidAtTheBottomOfTheScreen(extendedIsNewer: Bool) {
    let extended = shortDiagram + "\n  C --> D[After]"
    let messages = [message(extended), message(shortDiagram)]
    let ordered = extendedIsNewer ? messages : messages.reversed()
    #expect(
      TerminalBlocks.find(rows: screenCutByBottom(shortRows), messages: ordered) == [
        code(2...5, shortDiagram, isMermaid: false)
      ])
    #expect(TerminalBlocks.find(rows: screen(shortRows), messages: ordered) == [code(2...5, shortDiagram)])
  }

  /// The top of the screen can cut the longer diagram just where the shorter one starts.
  @Test func aDiagramThatEndsAnotherOneIsNotMermaidAtTheTopOfTheScreen() {
    let longer = "---\ntitle: Flow\n---\n" + shortDiagram
    let rows = screenCutByTop(Array(shortRows.dropFirst()))
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(longer), message(shortDiagram)]) == [
        code(0...2, shortDiagram, isMermaid: false)
      ])
  }

  // MARK: - A label row and the rows below it

  /// A fence whose content is another fence's language, above that fence.
  @Test func aRowThatNamesTheLanguageOfTheBlockBelowABlankRowIsItsOwnBlock() {
    let reply = "Run it:\n\n```sh\nswift\n```\n\n```swift\nlet x = 1\n```\n\nDone."
    let rows = screen(["  swift", "", "  let x = 1"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [reply]) == [
        code(2...2, "swift", isMermaid: false), code(4...4, "let x = 1", isMermaid: false),
      ])
  }

  /// Only the source's own leading blank lines can come between the label and the code. Below more blank rows, the
  /// code is a block without the label's row.
  @Test(arguments: [(0, 2), (1, 2), (2, 5)])
  func aLabelIsAtMostTheLeadingBlankLinesOfTheSourceAboveTheCode(blankRows: Int, firstRow: Int) {
    let source = "\n" + shortDiagram
    let rows = screen(["  mermaid"] + Array(repeating: "", count: blankRows) + shortRows.dropFirst())
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(source)]) == [code(firstRow...(5 + blankRows), source)])
  }

  // MARK: - Diagrams that the rows show too little of to tell apart

  private static let pie = "pie\n  \"A\": 1"

  /// The longer diagram shows fewer than `minimumPartial` characters, and the bottom of the screen hides the rest.
  @Test(arguments: [true, false])
  func aShortDiagramThatAnotherOneExtendsIsNotMermaidAtTheBottomOfTheScreen(extendedIsNewer: Bool) {
    let messages = [message(Self.pie + "\n  \"B\": 2"), message(Self.pie)]
    let rows = screenCutByBottom(["  mermaid", "  pie", "    \"A\": 1"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: extendedIsNewer ? messages : messages.reversed()) == [
        code(2...4, Self.pie, isMermaid: false)
      ])
  }

  @Test func aShortDiagramThatEndsAnotherOneIsNotMermaidAtTheTopOfTheScreen() {
    let messages = [message("---\ntitle: Flow\n---\n" + Self.pie), message(Self.pie)]
    let rows = screenCutByTop(["  pie", "    \"A\": 1"])
    #expect(TerminalBlocks.find(rows: rows, messages: messages) == [code(0...1, Self.pie, isMermaid: false)])
  }

  // MARK: - Rows inside a block that matches no one diagram

  private static let body = "graph TD\n  A --> B"
  private static func titled(_ name: String) -> String {
    "---\ntitle: \(String(repeating: "a", count: 80)) \(name)\n---\n\n\(body)"
  }
  private static let titledRows = [
    "  mermaid", "  ---", "  title: \(String(repeating: "a", count: 70))…", "  ---", "", "  graph TD", "    A --> B",
  ]

  @Test func theRowsOfDiagramsThatACutMakesAlikeMatchNoOtherDiagram() {
    let messages = [message(Self.body), message(Self.titled("one")), message(Self.titled("two"))]
    #expect(TerminalBlocks.find(rows: screen(Self.titledRows), messages: messages) == [])
  }

  @Test func aDiagramWithABlankLineKeepsItsRowsFromAShorterDiagram() {
    let messages = [message(Self.body), message(Self.titled("one"))]
    #expect(
      TerminalBlocks.find(rows: screen(Self.titledRows), messages: messages) == [code(2...8, Self.titled("one"))])
  }

  /// `body` shows whole at the head of the refused rows, and `tail` shows whole at their end.
  @Test func aShorterDiagramAtTheHeadOfRefusedRowsLeavesThemRefused() {
    let tail = "C --> D[End of it]"
    func long(_ end: String) -> String {
      "\(Self.body)\n\n  %% \(String(repeating: "a", count: 80)) \(end)\n\n  \(tail)\n  D --> E"
    }
    let rows = screenCutByBottom([
      "  mermaid", "  graph TD", "    A --> B", "", "    %% \(String(repeating: "a", count: 70))…", "", "    \(tail)",
    ])
    let messages = [long("one"), long("two"), Self.body, tail].map { message($0) }
    #expect(TerminalBlocks.find(rows: rows, messages: messages) == [])
  }

  /// The longer diagram has no blank line where the screen shows one.
  @Test func aBlankLastRowEndsADiagramThatAnotherOneExtends() {
    let short = "pie\n  \"A\": 1"
    let rows = screenCutByBottom(["  mermaid", "  pie", "    \"A\": 1", ""])
    let messages = [message(short + "\n  \"B\": 2"), message(short)]
    #expect(TerminalBlocks.find(rows: rows, messages: messages) == [code(2...4, short)])
  }

  /// The longer diagram has a blank line where the screen shows one, so the rows fit both.
  @Test func aBlankLastRowCanBeTheBlankLineOfALongerDiagram() {
    let short = "pie\n  \"A\": 1"
    let rows = screenCutByBottom(["  mermaid", "  pie", "    \"A\": 1", ""])
    let messages = [message(short + "\n\n  \"B\": 2"), message(short)]
    #expect(TerminalBlocks.find(rows: rows, messages: messages) == [code(2...4, short, isMermaid: false)])
  }

  // MARK: - Rows that end in an ellipsis

  /// The pane cuts the comment at its own `…`, and the text after that `…` is the same as the next line.
  @Test func aCutAtALinesOwnEllipsisMatchesWhenTheNextRowRepeatsTheHiddenText() {
    let source = "graph TD\n  %% \(String(repeating: "x", count: 72))…A --> B hidden\n  A --> B"
    let rows = screen(["  mermaid", "  graph TD", "    %% \(String(repeating: "x", count: 72))…", "    A --> B"])
    #expect(TerminalBlocks.find(rows: rows, messages: [message(source)]) == [code(2...5, source)])
  }

  /// The row shows two `…` of one line before the `…` of the cut. The other line has other characters there.
  @Test(arguments: [true, false])
  func theEllipsesOfALineBeforeACutTellTwoDiagramsApart(shownIsNewer: Bool) {
    let prefix = "Alice->>Bob: " + String(repeating: "x", count: 62)
    let shown = "sequenceDiagram\n\(prefix)…… + more"
    let messages = [message(shown), message("sequenceDiagram\n\(prefix)different ending")]
    let rows = screen(["  mermaid", "  sequenceDiagram", "  \(prefix)………"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: shownIsNewer ? messages : messages.reversed()) == [code(2...4, shown)])
  }

  @Test func aRowWithMoreEllipsesThanACutAddsDoesNotMatch() {
    let rows = screen(["  mermaid", "  graph TD", "    A[Start here] --> B[Mi………", "    B --> C[End]"])
    #expect(TerminalBlocks.find(rows: rows, messages: [message(shortDiagram)]) == [])
  }

  /// The last row can be a cut of either line, so the `…` hides the difference.
  @Test func aCutAtALinesOwnEllipsisOnTheLastRowMatchesNeitherOfTwoDiagrams() {
    let messages = ["then ready", "and wait"].map { message("graph TD\n  A --> B: Loading… \($0)\n  B --> C") }
    let rows = screenCutByBottom(["  mermaid", "  graph TD", "    A --> B: Loading…"])
    #expect(TerminalBlocks.find(rows: rows, messages: messages) == [])
  }

  /// A whole line that ends in `…` can also be the cut of a longer line. Nothing in the compared text says how wide
  /// the pane is.
  @Test func aWholeLineWithAnEllipsisInsideThePaneMatchesNeitherOfTwoDiagrams() {
    let messages = ["Loading…", "Loading data"].map { message("sequenceDiagram\n  Alice->>Bob: \($0)") }
    let rows = screen(["  mermaid", "  sequenceDiagram", "    Alice->>Bob: Loading…"])
    #expect(TerminalBlocks.find(rows: rows, messages: messages) == [])
  }

  /// The other source's cut line shows too little to refuse the rows, and enough to make the drawing uncertain.
  @Test(arguments: [true, false])
  func aWholeBlockThatEndsInAnEllipsisKeepsItsCopyBesideAShortCut(wholeIsNewer: Bool) {
    let whole = "pie\n  %% a…"
    let messages = [message(whole), message("pie\n  %% abc")]
    #expect(
      TerminalBlocks.find(
        rows: screen(["  mermaid", "  pie", "    %% a…"]), messages: wholeIsNewer ? messages : messages.reversed())
        == [code(2...4, whole, isMermaid: false)])
  }

  /// Each row is a cut line or half of one, so the number of ways to read the rows doubles about every other row.
  ///
  /// The search runs on another thread, because a slow one can take hours and a test can't stop it.
  @Test func linesThatRepeatAnEllipsisMatchQuickly() {
    let source = Array(repeating: "wait… wait…", count: 60).joined(separator: "\n")
    let rows = screenCutByBottom(["  mermaid"] + Array(repeating: "  wait…", count: 30))
    let messages = [message(source)]
    let found = OSAllocatedUnfairLock<[TerminalBlock]?>(initialState: nil)
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      let blocks = TerminalBlocks.find(rows: rows, messages: messages)
      found.withLock { $0 = blocks }
      done.signal()
    }
    #expect(done.wait(timeout: .now() + 10) == .success, "the search still runs after 10 seconds")
    #expect(found.withLock { $0 } == [code(2...32, source)])
  }

  // MARK: - Diagrams that differ where the rows show all of both

  @Test func diagramsThatDifferOnlyInSpacesCopyTheNewestAndAreNotMermaid() {
    let newest = "graph TD\n  A[NewYork] --> B"
    let messages = [message(newest), message("graph TD\n  A[New York] --> B")]
    let rows = screen(["  mermaid", "  graph TD", "    A[New York] --> B"])
    #expect(TerminalBlocks.find(rows: rows, messages: messages) == [code(2...4, newest, isMermaid: false)])
  }

  private static let revision = body + "\n\n  B --> C[Payment complete]\n  C --> D"

  /// A whole block wins over a longer one that the bottom of the screen cuts, as for every code block.
  @Test func aWholeDiagramAboveRowsOfItsRevisionCopiesTheWholeOneAndIsNotMermaid() {
    let rows = screenCutByBottom(["  mermaid", "  graph TD", "    A --> B", "", "    B --> C[Payment complete]"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(Self.revision), message(Self.body)]) == [
        code(2...4, Self.body, isMermaid: false)
      ])
  }

  /// Only row 0 can show a block's end without its start.
  @Test func theEndOfADiagramBelowABlankFirstRowDoesNotMatch() {
    let source = Self.body + "\n\n  B --> C[Payment complete]"
    let rows = padded(["", "    B --> C[Payment complete]", "", "  Done."])
    #expect(TerminalBlocks.find(rows: rows, messages: [message(source)]) == [])
  }
}
