import Foundation
import Testing
import os

@testable import SwitchboardCore

/// Pads each row with trailing spaces. The terminal leaves out the cells at a row's end that nothing wrote.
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

private func code(
  _ rows: ClosedRange<Int>, _ source: String, isMermaid: Bool = true, isWhole: Bool = false
) -> TerminalBlock {
  TerminalBlock(kind: .code, rows: rows, copy: .text(source), isMermaid: isMermaid, canDraw: isMermaid && isWhole)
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
        code(2...5, shortDiagram, isMermaid: isMermaid, isWhole: true)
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
    #expect(TerminalBlocks.find(rows: rows, messages: [message(source)]) == [code(2...6, source, isWhole: true)])
  }

  @Test(arguments: [
    ["       A[Start here] --> B[Middle]", "       B --> C[End]"],
    ["       A[Start here] --> B[Mi…", "       B --> C[End]"],
  ])
  func aDiagramInAListItemMatches(edges: [String]) {
    let list = "1. Draw it:\n\n   ```mermaid\n   graph TD\n     A[Start here] --> B[Middle]\n     B --> C[End]\n   ```"
    let rows = padded(["\u{23FA} 1. Draw it:", "", "     mermaid", "     graph TD"] + edges + [""])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [list]) == [
        code(2...5, shortDiagram, isWhole: !edges[0].hasSuffix("…"))
      ])
  }

  @Test(arguments: [[], ["  mermaid"]])
  func aWrappedDrawingMatchesAndIsNotMermaid(label: [String]) {
    let rows = screen(
      label + [
        "  graph TD",
        "    A[Start here] --> B{Is it a long label that wraps past the edge of the pane",
        "  when drawn?}",
        "",
        "    B --> C[End]",
      ])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(longDiagram)]) == [
        code(2...(6 + label.count), longDiagram, isMermaid: false)
      ])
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
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(source)]) == [code(2...5, source, isWhole: shown == line)])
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
        code(2...4, composed, isMermaid: false, isWhole: true)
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
        code(2...5, shortDiagram, isMermaid: false, isWhole: true)
      ])
    #expect(
      TerminalBlocks.find(rows: screen(shortRows), messages: ordered) == [
        code(2...5, shortDiagram, isWhole: !extendedIsNewer)
      ])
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
      TerminalBlocks.find(rows: rows, messages: [message(source)]) == [
        code(firstRow...(5 + blankRows), source, isWhole: firstRow == 2)
      ])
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
        code(2...4, Self.pie, isMermaid: false, isWhole: true)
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

  /// The blank row can be white space of the longer diagram's next line, which wrapped.
  @Test func aDiagramThatAnotherOneExtendsIsNotMermaidAboveABlankLastRow() {
    let short = "pie\n  \"A\": 1"
    let rows = screenCutByBottom(["  mermaid", "  pie", "    \"A\": 1", ""])
    let messages = [message(short + "\n  \"B\": 2"), message(short)]
    #expect(
      TerminalBlocks.find(rows: rows, messages: messages) == [code(2...4, short, isMermaid: false, isWhole: true)])
  }

  /// The longer diagram has a blank line where the screen shows one, so the rows fit both.
  @Test func aBlankLastRowCanBeTheBlankLineOfALongerDiagram() {
    let short = "pie\n  \"A\": 1"
    let rows = screenCutByBottom(["  mermaid", "  pie", "    \"A\": 1", ""])
    let messages = [message(short + "\n\n  \"B\": 2"), message(short)]
    #expect(
      TerminalBlocks.find(rows: rows, messages: messages) == [code(2...4, short, isMermaid: false, isWhole: true)])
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
        == [code(2...4, whole, isMermaid: false, isWhole: true)])
  }

  /// The search runs on another thread, because a slow one can take hours and a test can't stop it.
  private func findWithin10Seconds(rows: [String], messages: [String]) -> [TerminalBlock]? {
    let found = OSAllocatedUnfairLock<[TerminalBlock]?>(initialState: nil)
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      let blocks = TerminalBlocks.find(rows: rows, messages: messages)
      found.withLock { $0 = blocks }
      done.signal()
    }
    guard done.wait(timeout: .now() + 10) == .success else {
      Issue.record("The search still runs after 10 seconds")
      return nil
    }
    return found.withLock { $0 }
  }

  /// Each row shows half of a line, and could be cut there.
  @Test func linesThatRepeatAnEllipsisMatchQuickly() {
    let source = Array(repeating: "wait… wait…", count: 60).joined(separator: "\n")
    let rows = screenCutByBottom(["  mermaid"] + Array(repeating: "  wait…", count: 30))
    #expect(findWithin10Seconds(rows: rows, messages: [message(source)]) == [code(2...32, source)])
  }

  /// At the top of the screen, the rows can start at each of the source's lines.
  @Test func manyEqualLinesAtTheTopMatchQuickly() {
    let source = Array(repeating: "0,", count: 20_000).joined(separator: "\n")
    let rows = screenCutByTop(Array(repeating: "  0,", count: 60))
    #expect(findWithin10Seconds(rows: rows, messages: [message(source)]) == [code(0...59, source)])
  }

  // MARK: - Diagrams that differ where the rows show all of both

  @Test func diagramsThatDifferOnlyInSpacesCopyTheNewestAndAreNotMermaid() {
    let newest = "graph TD\n  A[NewYork] --> B"
    let messages = [message(newest), message("graph TD\n  A[New York] --> B")]
    let rows = screen(["  mermaid", "  graph TD", "    A[New York] --> B"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: messages) == [code(2...4, newest, isMermaid: false, isWhole: true)])
  }

  private static let revision = body + "\n\n  B --> C[Payment complete]\n  C --> D"

  /// A whole block wins over a longer one that the bottom of the screen cuts, as for every code block.
  @Test func aWholeDiagramAboveRowsOfItsRevisionCopiesTheWholeOneAndIsNotMermaid() {
    let rows = screenCutByBottom(["  mermaid", "  graph TD", "    A --> B", "", "    B --> C[Payment complete]"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(Self.revision), message(Self.body)]) == [
        code(2...4, Self.body, isMermaid: false, isWhole: true)
      ])
  }

  /// Only row 0 can show a block's end without its start.
  @Test func theEndOfADiagramBelowABlankFirstRowDoesNotMatch() {
    let source = Self.body + "\n\n  B --> C[Payment complete]"
    let rows = padded(["", "    B --> C[Payment complete]", "", "  Done."])
    #expect(TerminalBlocks.find(rows: rows, messages: [message(source)]) == [])
  }

  // MARK: - Blank rows

  private static let longPrint = "print(\"" + String(repeating: "x", count: 70)

  /// Two fences with a blank row between them, and older fences that hold both statements on adjacent lines.
  @Test(arguments: [true, false])
  func aBlankRowEndsABlockWhoseSourceHasNoBlankLineThere(cut: Bool) {
    let first = cut ? Self.longPrint + "one\")" : "print(\"one\")"
    let second = "print(\"done\")"
    let start = cut ? Self.longPrint : "print(\""
    let joined = ["one", "two"].map { message("\(start)\($0)\")\n\(second)", language: "swift") }
    let reply = "Run both:\n\n```swift\n\(first)\n```\n\n```swift\n\(second)\n```\n\nDone."
    let rows = screen(["  \(cut ? Self.longPrint + "…" : first)", "", "  \(second)"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [reply] + joined) == [
        code(2...2, first, isMermaid: false), code(4...4, second, isMermaid: false),
      ])
  }

  /// The longer chart has `blankLines` blank lines where the bottom of the screen shows `blankRows` blank rows. A
  /// blank row can also be white space that wrapped, so the longer chart always fits.
  @Test(arguments: [(1, 0), (1, 1), (1, 2), (2, 1), (2, 2), (3, 2)])
  func aBlankRowBelowADiagramThatAnotherOneExtendsIsNotMermaid(blankRows: Int, blankLines: Int) {
    let longer = Self.pie + String(repeating: "\n", count: blankLines + 1) + "  \"B\": 2"
    let rows = screenCutByBottom(["  mermaid", "  pie", "    \"A\": 1"] + Array(repeating: "", count: blankRows))
    for messages in [[message(longer), message(Self.pie)], [message(Self.pie + "\n"), message(longer)]] {
      #expect(TerminalBlocks.find(rows: rows, messages: messages).map(\.isMermaid) == [false])
    }
  }

  @Test func aDiagramWithMoreBlankRowsThanItsSourceHasBlankLinesMatches() {
    let source = "graph TD\n  A --> B\n\n  B --> C"
    let rows = screen(["  mermaid", "  graph TD", "    A --> B", "", "", "    B --> C"])
    #expect(TerminalBlocks.find(rows: rows, messages: [message(source)]) == [code(2...7, source, isMermaid: false)])
  }

  // MARK: - Rows and source lines

  /// The row `AB` is one line of the first graph. It is not the lines `A` and `B` of the second.
  @Test(arguments: [true, false])
  func aRowIsNotTwoSourceLines(oneLineIsNewer: Bool) {
    let oneLine = "graph TD\n  AB"
    let messages = [message(oneLine), message("graph TD\n  A\n  B\n  A --> B")]
    let rows = screenCutByBottom(["  mermaid", "  graph TD", "    AB"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: oneLineIsNewer ? messages : messages.reversed()) == [
        code(2...4, oneLine, isWhole: oneLineIsNewer)
      ])
  }

  /// A line separator inside a line of the fence starts no new line.
  @Test func aRowShowsALineThatHoldsALineSeparator() {
    let source = "let first = 1\u{2028}let second = 2"
    let rows = screen(["  let first = 1 let second = 2"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(source, language: "swift")]) == [
        code(2...2, source, isMermaid: false)
      ])
  }

  /// The rows start inside a wrapped line, and a blank line is between them and the block's end.
  @Test func theEndOfAWrappedDrawingWithABlankLineMatchesAtTheTop() {
    let rows = screenCutByTop(["  when drawn?}", "", "    B --> C[End]"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(longDiagram)]) == [code(0...2, longDiagram, isMermaid: false)])
  }

  // MARK: - White space that wraps to a row of its own

  private static let longURL = "https://example.com/" + String(repeating: "x", count: 56)

  /// The indented URL fits a row only without its indentation, so a pane that wraps lines leaves a blank row above it.
  @Test func indentationOnARowOfItsOwnKeepsTheCopy() {
    let source = "curl -sSL \\\n    \(Self.longURL)\necho done"
    let rows = screen(["  curl -sSL \\", "", "  \(Self.longURL)", "  echo done"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(source, language: "bash")]) == [
        code(2...5, source, isMermaid: false)
      ])
  }

  @Test func aSpaceAfterALineAsWideAsThePaneKeepsTheCopy() {
    let first = "let a = \"" + String(repeating: "x", count: 68) + "\""
    let source = "\(first) \nlet b = 2"
    let rows = screen(["  \(first)", "", "  let b = 2"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(source, language: "swift")]) == [
        code(2...4, source, isMermaid: false)
      ])
  }

  /// Both kinds of blank row are between the lines.
  @Test func aBlankLineBesideARowOfWhiteSpaceKeepsTheCopy() {
    let source = "curl -sSL \\\n\n    \(Self.longURL)"
    let rows = ["  curl -sSL \\", "", "", "  \(Self.longURL)"]
    let messages = [message(source, language: "bash")]
    #expect(TerminalBlocks.find(rows: screen(rows), messages: messages) == [code(2...5, source, isMermaid: false)])
    #expect(
      TerminalBlocks.find(rows: screenCutByTop(rows), messages: messages) == [code(0...3, source, isMermaid: false)])
  }

  /// The top of the screen hides the block's first line, and the rows start inside a wrapped line.
  @Test func theEndOfADrawingWithARowOfWhiteSpaceMatchesAtTheTop() {
    let source = "echo first second\n    \(Self.longURL)\necho done"
    let rows = screenCutByTop(["  second", "", "  \(Self.longURL)", "  echo done"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(source, language: "bash")]) == [
        code(0...3, source, isMermaid: false)
      ])
  }

  /// The blank row can be the wrapped indentation of the longer diagram's last line, or the end of the shorter one.
  @Test(arguments: [true, false])
  func aDiagramAboveARowOfWhiteSpaceIsNotMermaid(longerIsNewer: Bool) {
    let short = "graph TD\n  A --> B"
    let end = "click_A_https://example.com/" + String(repeating: "x", count: 48)
    let longer = short + "\n    " + end
    let messages = longerIsNewer ? [message(longer), message(short)] : [message(short), message(longer)]
    let rows = ["  mermaid", "  graph TD", "    A --> B", "", "  " + end]
    for rows in [screen(rows), screenCutByBottom(Array(rows.dropLast()))] {
      #expect(
        TerminalBlocks.find(rows: rows, messages: messages) == [code(2...4, short, isMermaid: false, isWhole: true)])
    }
    #expect(
      TerminalBlocks.find(rows: screen(rows), messages: [message(longer)]) == [code(2...6, longer, isMermaid: false)])
  }

  /// The older diagram holds both blocks. Its long line is above the screen, or fits the pane.
  @Test(arguments: [true, false])
  func anOlderDiagramThatJoinsTwoBlocksDoesNotOpen(longLineIsAboveTheScreen: Bool) {
    let last = longLineIsAboveTheScreen ? "make build-all" : String(repeating: "\u{2265}", count: 45)
    let chart =
      longLineIsAboveTheScreen
      ? "graph TD\n  %% \(String(repeating: "x", count: 90))\n  A[Start here] --> B" : "graph TD\n  A[Start here] --> B"
    let reply = "Draw:\n\n```mermaid\n\(chart)\n```\n\n```\n\(last)\n```\n\nDone."
    let rows = screenCutByTop(["    A[Start here] --> B", "", "  " + last])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [reply, message(chart + "\n" + last)]) == [
        code(0...0, chart, isMermaid: false), code(2...2, last, isMermaid: false),
      ])
  }

  /// The first row with text is a word without its indentation, so the row doesn't show the margin.
  @Test(arguments: [74, 75, 76, 77])
  func wrappedIndentationAboveTheFirstLineKeepsTheCopy(length: Int) {
    let url = "https://example.com/" + String(repeating: "x", count: length - 20)
    let source = "    \(url)\n    \(url)\nend"
    let rows = screen(["", "  " + url, "", "  " + url, "  end"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(source, language: "bash")]) == [
        code(3...6, source, isMermaid: false)
      ])
  }

  /// The rows of a list item wrap to column 2, left of the item's margin.
  @Test func theEndOfAWrappedListItemKeepsTheCopyAtTheTop() {
    let url = "https://example.com/" + String(repeating: "x", count: 55)
    let source = "curl \(String(repeating: "x", count: 50)) --header token_abcdef\n  \(url)\nend"
    let indented = source.split(separator: "\n").map { "   " + $0 }.joined(separator: "\n")
    let rows = screenCutByTop(["  token_abcdef", "", "  " + url, "     end"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: ["1. Do it:\n\n   ```bash\n\(indented)\n   ```"]) == [
        code(0...3, source, isMermaid: false)
      ])
  }

  /// The rows don't say how wide the pane was, so the blank row can be the next line's indentation.
  @Test func aBlankLastRowCanBeTheIndentationOfTheNextLine() {
    let short = "graph TD\n  A --> B"
    let rows = screenCutByBottom(["  mermaid", "  graph TD", "    A --> B", ""])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(short + "\n      B --> C"), message(short)]).map(\.isMermaid)
        == [false])
  }

  /// The rows below the blank row are cut, so the pane doesn't wrap, and the older diagram has no blank line there.
  @Test func aBlankRowAboveACutRowIsNotWhiteSpaceThatWrapped() {
    let short = "graph TD\n  A --> B"
    let url = "https://example.com/" + String(repeating: "x", count: 90)
    let reply = "Draw:\n\n```mermaid\n\(short)\n```\n\n```\n\(url)\n```\n\nDone."
    let rows = screen(["  mermaid", "  graph TD", "    A --> B", "", "  \(url.prefix(77))…"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [reply, message(short + "\n  " + url)]) == [
        code(2...4, short, isWhole: true), code(6...6, url, isMermaid: false),
      ])
  }

  @Test(arguments: [true, false])
  func aBlankRowAboveACutRowTellsTwoDiagramsApart(shownIsNewer: Bool) {
    let end = "    note_" + String(repeating: "x", count: 80)
    let shown = "graph TD\n  A --> B\n\n" + end
    let messages = [message(shown), message("graph TD\n  A --> B\n" + end)]
    let rows = screen(["  mermaid", "  graph TD", "    A --> B", "", "  \(end.prefix(77))…"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: shownIsNewer ? messages : messages.reversed()) == [code(2...6, shown)])
  }

  /// The second line fits the pane beside the margin, so the older fence would show no blank row.
  @Test func theIndentationOfTheFirstRowIsNotTheMargin() {
    let first = String(repeating: " ", count: 12) + "first_call()"
    let second = "    second_call(" + String(repeating: "x", count: 56) + ")"
    let reply = "Run both:\n\n```swift\n\(first)\n```\n\n```swift\n\(second)\n```\n\nDone."
    let rows = screen(["  " + first, "", "  " + second])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [reply, message(first + "\n" + second, language: "swift")]) == [
        code(2...2, first, isMermaid: false), code(4...4, second, isMermaid: false),
      ])
  }

  @Test func aDiagramThatDiffersInABlankLineCopiesTheOneWithTheRowsLines() {
    let end = "  A[\"" + String(repeating: "→", count: 45) + "\"]"
    let shown = "graph TD\n  A --> B\n\n" + end
    let messages = [message("graph TD\n  A --> B\n" + end), message(shown)]
    let rows = screen(["  mermaid", "  graph TD", "    A --> B", "", "  " + end])
    #expect(
      TerminalBlocks.find(rows: rows, messages: messages) == [code(2...6, shown, isMermaid: false, isWhole: true)])
  }

  /// Rows of Claude Code 2.1.358 at 60 columns with `CLAUDE_CODE_HORIZONTAL_SCROLL=0`, as the terminal reports them.
  /// The indentation of `u` and the space after `v` are rows of their own. A wider row doesn't change the match.
  @Test(arguments: [0, 150])
  func rowsThatARealPaneWrappedMatch(widerRow: Int) {
    let (u, v) = (String(repeating: "u", count: 56), String(repeating: "v", count: 58))
    let label = "  A[Start here] --> B{Is it a long label that wraps past the edge}"
    let text = "first line\n    \(u)\nafter indent\n\(v) \nafter full line"
    let diagram = "graph TD\n\(label)\n\n  B --> C[End]"
    let rows = [
      "  first line", "", "  " + u, "  after indent", "  " + v, "", "  after full line", "", "  mermaid", "  graph TD",
      "    A[Start here] --> B{Is it a long label that wraps past", "  the edge}", "", "    B --> C[End]", "",
      "  " + String(repeating: "x", count: widerRow),
    ]
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(text, language: "text"), message(diagram)]) == [
        code(0...6, text, isMermaid: false), code(8...13, diagram, isMermaid: false),
      ])
  }

  /// The newer source has both messages on one line, and the terminal leaves out the rest of each short row.
  @Test func shortRowsAreNotAWrappedLine() {
    let shown = "sequenceDiagram\nAlice->>Bob: hi\nBob->>Alice: OK"
    let joined = "sequenceDiagram\nAlice->>Bob: hi Bob->>Alice: OK"
    let rows = ["  mermaid", "  sequenceDiagram", "  Alice->>Bob: hi", "  Bob->>Alice: OK", ""]
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(joined), message(shown)]) == [
        code(0...3, shown, isMermaid: false, isWhole: true)
      ])
  }

  /// Without the space between them, the two characters are one flag.
  @Test func aLineWithTwoRegionalIndicatorsMatches() {
    let source = "sequenceDiagram\nAlice->>Bob: \u{1F1FA} \u{1F1F8}"
    let rows = screen(["  mermaid", "  sequenceDiagram", "  Alice->>Bob: \u{1F1FA} \u{1F1F8}"])
    #expect(TerminalBlocks.find(rows: rows, messages: [message(source)]) == [code(2...4, source, isWhole: true)])
  }

  /// Both sources fit only as wrapped drawings, so the copy is the newest one.
  @Test func twoWrappedDiagramsThatFitCopyTheNewest() {
    let end = "A->>B:" + String(repeating: "x", count: 70)
    let shown = "sequenceDiagram\nAlice->>Bob: hello\n    " + end
    let older = "sequenceDiagram\n\nAlice->>Bob: hello " + end
    let rows = screen(["  sequenceDiagram", "  Alice->>Bob: hello", "", "  " + end])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(shown), message(older)]) == [
        code(2...5, shown, isMermaid: false)
      ])
  }

  /// The shorter diagram ends at the blank line of the longer one.
  @Test(arguments: [true, false])
  func aWrappedDiagramWinsOverTheDiagramThatItExtends(longerIsNewer: Bool) {
    let short = "graph TD\n  A --> B"
    let longer = short + "\n\n  B --> C[This label is long enough that the pane wraps it onto a second row here]"
    let messages = [message(longer), message(short)]
    let rows = screen([
      "  mermaid", "  graph TD", "    A --> B", "",
      "    B --> C[This label is long enough that the pane wraps it onto a",
      "  second row here]",
    ])
    #expect(
      TerminalBlocks.find(rows: rows, messages: longerIsNewer ? messages : messages.reversed()) == [
        code(2...7, longer, isMermaid: false)
      ]
    )
  }

  // MARK: - Diagrams taller than the screen

  private static let tall = "graph TD\n" + (1...40).map { "  N\($0) --> N\($0 + 1)" }.joined(separator: "\n")

  /// The screen shows only a part of `tall`. The other diagram starts or ends at the edge of the screen.
  @Test func aPartOfATallDiagramDoesNotOpenAnother() {
    let rows = Self.tall.split(separator: "\n").map { "  " + $0 }
    let head = Self.tall.split(separator: "\n").prefix(31).joined(separator: "\n")
    let titled = "%%{init: {'theme':'dark'}}%%\n" + Self.tall
    #expect(
      TerminalBlocks.find(rows: Array(rows[11...30]), messages: [message(Self.tall), message(head)])
        == [code(0...19, head, isMermaid: false)])
    #expect(
      TerminalBlocks.find(rows: Array(rows[0..<20]), messages: [message(titled), message(Self.tall)])
        == [code(0...19, Self.tall, isMermaid: false)])
  }

  /// The rows match almost everywhere in the other source, so the search gives up and Diagram stays hidden.
  @Test func aLargeSourceThatRepeatsTheRowsIsSearchedQuickly() {
    let line = String(repeating: "ab", count: 39)
    let shown = Array(repeating: line, count: 59) + ["Z end"]
    let source = shown.joined(separator: "\n")
    let messages = [message(source), message(Array(repeating: line, count: 20_000).joined(separator: "\n"))]
    #expect(
      findWithin10Seconds(rows: shown.map { "  " + $0 }, messages: messages) == [code(0...59, source, isMermaid: false)]
    )
  }

  private static let head = "graph TD\n  A --> B"
  private static let middle = "  subgraph Payments\n    C --> D\n  end"
  private static let paragraphs = head + "\n\n" + middle + "\n\n  D --> E"
  private static let paragraphRows = [
    "  mermaid", "  graph TD", "    A --> B", "", "    subgraph Payments", "      C --> D", "    end", "",
    "    D --> E",
  ]

  /// The other diagrams are paragraphs of the drawn one, which gets no match because an edge of the screen hides its
  /// start.
  @Test(
    arguments: [
      // The first row is a blank line of the diagram.
      screenCutByTop(Array(paragraphRows.dropFirst(3))),
      // Both edges cut the diagram.
      Array(paragraphRows[2...6]),
      // The bottom cuts the diagram.
      screenCutByBottom(Array(paragraphRows.dropLast(2))),
    ], [true, false])
  func aParagraphOfADiagramDoesNotOpenAnother(rows: [String], drawnIsNewer: Bool) {
    let messages = [Self.paragraphs, Self.head, Self.middle].map { message($0) }
    let found = TerminalBlocks.find(rows: rows, messages: drawnIsNewer ? messages : messages.reversed())
    #expect(!found.isEmpty)
    #expect(found.allSatisfy { !$0.isMermaid })
  }

  @Test func aDiagramWhoseParagraphsAreOtherDiagramsOpens() {
    let messages = [Self.head, Self.middle, Self.paragraphs].map { message($0) }
    #expect(
      TerminalBlocks.find(rows: screen(Self.paragraphRows), messages: messages) == [
        // The last two paragraphs can also be text below the newer first diagram.
        code(2...10, Self.paragraphs)
      ])
    #expect(
      TerminalBlocks.find(rows: screen(Array(Self.paragraphRows.prefix(3))), messages: messages)
        == [code(2...4, Self.head, isWhole: true)])
  }

  // MARK: - Wrapped blocks open no diagram

  /// The older diagram fits both fences when its long line wraps.
  @Test func anOlderWrappedDiagramOverTwoFencesDoesNotOpen() {
    let first = "sequenceDiagram\nAlice->>Bob: hi\nBob->>Alice: OK"
    let reply = "Draw:\n\n```mermaid\n\(first)\n```\n\n```\nBob->>Alice: Later\n```\n\nDone."
    let older = "sequenceDiagram\nAlice->>Bob: hi Bob->>Alice: OK\n\nBob->>Alice: Later"
    let rows = screen([
      "  mermaid", "  sequenceDiagram", "  Alice->>Bob: hi", "  Bob->>Alice: OK", "", "  Bob->>Alice: Later",
    ])
    #expect(TerminalBlocks.find(rows: rows, messages: [reply, message(older)]).allSatisfy { !$0.isMermaid })
  }

  /// The indentation of the node is a row of its own.
  @Test(arguments: [
    ["  graph TD", "", "  N[Processing_request]", ""],
    ["  title: Larger", "  ---", "", "  graph TD", "", "  N[Processing_request]"],
  ])
  func aPartOfALargerWrappedDiagramDoesNotOpenAnother(rows: [String]) {
    let short = "graph TD\n    N[Processing_request]"
    let larger = "---\ntitle: Larger\n---\n\n\(short)\n\n    N --> End"
    let found = TerminalBlocks.find(rows: rows, messages: [message(larger), message(short)])
    #expect(!found.isEmpty)
    #expect(found.allSatisfy { !$0.isMermaid })
  }

  /// The space after the first message of the newer diagram wrapped to a row of its own.
  @Test func twoWrappedDiagramsCopyTheNewestWhenOneHasABlankLine() {
    let start = "sequenceDiagram\nA->>B:Processing_order"
    let newer = start + " \nC->>D:Status waiting_for_payment\nD->>C:OK"
    let older = start + "\n\nC->>D:Status waiting_for_payment D->>C:OK"
    let rows = screen([
      "  sequenceDiagram", "  A->>B:Processing_order", "", "  C->>D:Status", "  waiting_for_payment", "  D->>C:OK",
    ])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(newer), message(older)]) == [
        code(2...7, newer, isMermaid: false)
      ])
  }

  @Test func theEndsOfTwoSourceLinesAreNotOneRow() {
    let messages = [message("graph TD\n  AB"), message("graph TD\n  A\n  B")]
    let rows = screenCutByTop(["  graph TD", "    AB"])
    #expect(TerminalBlocks.find(rows: rows, messages: messages) == [code(0...1, "graph TD\n  AB")])
  }

  @Test func aCutBetweenTwoRegionalIndicatorsMatchesNeitherOfTwoDiagrams() {
    let start = "sequenceDiagram\nAlice->>Bob: Sending \u{1F1FA}"
    let messages = [message(start + " \u{1F1F8} tomorrow"), message(start + " Friday")]
    let rows = screen(["  mermaid", "  sequenceDiagram", "  Alice->>Bob: Sending \u{1F1FA}…"])
    #expect(TerminalBlocks.find(rows: rows, messages: messages) == [])
  }

  /// The blank row is the indentation of the first line below the label.
  @Test func aLabelAboveWrappedIndentationDoesNotOpenADiagram() {
    let messages = [
      message("    N[Processing_request]", language: "sequenceDiagram"), message("sequenceDiagram\nAlice->>Bob: Old"),
    ]
    let found = TerminalBlocks.find(rows: screenCutByBottom(["  sequenceDiagram", ""]), messages: messages)
    #expect(found.allSatisfy { !$0.isMermaid })
  }

  /// The blank row can be a line of the longer diagram, which starts above the screen.
  @Test func aDiagramBelowABlankFirstRowIsNotMermaidWhenItEndsAnother() {
    let end = "graph TD\n  A --> B[Payment complete]"
    let messages = [message(end), message("---\ntitle: Flow\n---\n\n" + end)]
    let rows = padded(["", "  graph TD", "    A --> B[Payment complete]", "", "  Done."])
    #expect(TerminalBlocks.find(rows: rows, messages: messages) == [code(1...2, end, isMermaid: false)])
  }

  /// A list item's own indentation can wrap to a row of its own.
  @Test func aRowOfWhiteSpaceInAListItemKeepsTheCopy() {
    let list = "1. Do it:\n\n   ```bash\n   run it:\n   \(Self.longURL)x\n   ```"
    let rows = padded(["\u{23FA} 1. Do it:", "", "     run it:", "", "  \(Self.longURL)x", "", "  Done."])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [list]) == [
        code(2...4, "run it:\n\(Self.longURL)x", isMermaid: false)
      ])
  }

  /// A drawing wraps only at an ordinary space.
  @Test(arguments: ["\u{3000}", "\u{A0}", "\t"])
  func aLongWordWithOtherWhiteSpaceKeepsTheCopy(space: String) {
    let word = String(repeating: "x", count: 40) + space + String(repeating: "x", count: 35)
    let source = "run it:\n    " + word
    let rows = screen(["  run it:", "", "  " + word])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(source, language: "bash")]) == [
        code(2...4, source, isMermaid: false)
      ])
  }

  // MARK: - Two ellipses at a cut

  private static let wideRowPrefix = "Alice->>Bob: " + String(repeating: "x", count: 63)

  /// The matcher doesn't judge how wide a hidden character is.
  @Test(arguments: [true, false])
  func twoEllipsesCanBeTheCutOfALineThatGoesOnInASCII(shownIsNewer: Bool) {
    let shown = "sequenceDiagram\n\(Self.wideRowPrefix)… taking longer"
    let messages = [message(shown), message("sequenceDiagram\n\(Self.wideRowPrefix)different ending")]
    let rows = screen(["  mermaid", "  sequenceDiagram", "  \(Self.wideRowPrefix)……"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: shownIsNewer ? messages : messages.reversed()) == [])
  }

  @Test func twoEllipsesCanBeTheCutOfALineThatGoesOnInWideCharacters() {
    let endings = ["… taking longer", "日本語のラベルです"]
    let messages = endings.map { message("sequenceDiagram\n\(Self.wideRowPrefix)\($0)") }
    let rows = screen(["  mermaid", "  sequenceDiagram", "  \(Self.wideRowPrefix)……"])
    #expect(TerminalBlocks.find(rows: rows, messages: messages) == [])
  }

  /// The first character that the cut hides is a space of two cells.
  @Test(arguments: ["see details below", "ABC"])
  func twoEllipsesCanBeTheCutAtAWideSpace(hidden: String) {
    let source = "sequenceDiagram\n\(Self.wideRowPrefix)\u{3000}\(hidden)"
    let rows = screen(["  mermaid", "  sequenceDiagram", "  \(Self.wideRowPrefix)……"])
    #expect(TerminalBlocks.find(rows: rows, messages: [message(source)]) == [code(2...4, source)])
  }

  @Test(arguments: ["…", "é", "—", "│"], [true, false])
  func twoEllipsesCanBeTheCutOfALineThatEndsInANarrowCharacter(last: String, shownIsNewer: Bool) {
    let shown = "sequenceDiagram\n\(Self.wideRowPrefix)… taking longer"
    let messages = [message(shown), message("sequenceDiagram\n\(Self.wideRowPrefix)\(last)")]
    let rows = screen(["  mermaid", "  sequenceDiagram", "  \(Self.wideRowPrefix)……"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: shownIsNewer ? messages : messages.reversed()) == [])
  }

  /// The line is one cell wider than the pane.
  @Test func aCutThatHidesOnlySpacesMatches() {
    let source = "sequenceDiagram\n\(Self.wideRowPrefix)   \nBob->>Alice: Done"
    let rows = screen(["  mermaid", "  sequenceDiagram", "  \(Self.wideRowPrefix) …", "  Bob->>Alice: Done"])
    #expect(TerminalBlocks.find(rows: rows, messages: [message(source)]) == [code(2...5, source)])
  }

  /// The other line ends in spaces, which a cut can hide.
  @Test(arguments: [true, false])
  func anEllipsisCanBeACutOfSpaces(shownIsNewer: Bool) {
    let shown = "graph TD\n  A --> B: Loading…"
    let messages = [message(shown), message("graph TD\n  A --> B: Loading  ")]
    let rows = screen(["  mermaid", "  graph TD", "    A --> B: Loading…"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: shownIsNewer ? messages : messages.reversed()) == [])
  }

  /// The lines differ only in a space, so the rows show all of both without a cut.
  @Test func linesThatDifferInASpaceBeforeTheirLastEllipsisCopyTheNewestAndAreNotMermaid() {
    let prefix = "sequenceDiagram\nAlice->>Bob: " + String(repeating: "x", count: 64)
    let rows = screen(["  mermaid", "  sequenceDiagram", "  Alice->>Bob: \(String(repeating: "x", count: 64))…"])
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(prefix + " …"), message(prefix + "…")]) == [
        code(2...4, prefix + " …", isMermaid: false, isWhole: true)
      ])
  }

  // MARK: - A label at the bottom of the screen

  /// The bottom of the screen hides the code of a fence whose language is the first line of a diagram.
  @Test(arguments: [(1, 0, false), (1, 1, false), (0, 1, true), (1, 2, true)])
  func aLabelAboveHiddenCodeIsNotTheFirstLineOfADiagram(leadingBlankLines: Int, blankRows: Int, isMermaid: Bool) {
    let diagram = "sequenceDiagram\n\n\nAlice->>Bob: Old"
    let labelled = String(repeating: "\n", count: leadingBlankLines) + "Alice->>Bob: Third"
    let rows = screenCutByBottom(["  sequenceDiagram"] + Array(repeating: "", count: blankRows))
    #expect(
      TerminalBlocks.find(rows: rows, messages: [message(labelled, language: "sequenceDiagram"), message(diagram)])
        == [code(2...(2 + blankRows), diagram, isMermaid: isMermaid)])
  }

  /// The finding's sources. The newer diagram has no blank line below its first line.
  @Test func aLabelAndABlankRowAtTheBottomDoNotOpenAnEarlierDiagram() {
    let old = "sequenceDiagram\n\nAlice->>Bob: Old"
    let messages = [
      message("\nAlice->>Bob: Third", language: "sequenceDiagram"), message("sequenceDiagram\nAlice->>Bob: Newer"),
      message(old),
    ]
    let rows = screenCutByBottom(["  sequenceDiagram", ""])
    #expect(TerminalBlocks.find(rows: rows, messages: messages) == [code(2...3, old, isMermaid: false)])
  }

  // MARK: - Indentation as wide as the pane

  /// A pane of 24 columns that wraps lines draws 22 spaces of indentation as a blank row.
  @Test func aRowOfIndentationBelowAWholeDiagramKeepsTheLongerOnePossible() {
    let short = "graph TD\n  A --> B[Done]"
    let messages = [message(short + "\n" + String(repeating: " ", count: 22) + "B --> C"), message(short)]
    let rows = ["  mermaid", "  graph TD", "    A --> B[Done]", ""].map {
      $0.padding(toLength: 24, withPad: " ", startingAt: 0)
    }
    #expect(
      TerminalBlocks.find(rows: rows, messages: messages) == [code(0...2, short, isMermaid: false, isWhole: true)])
  }

  /// Claude Code 2.1.358 draws a line whose indentation fills the pane as a row with only `…`.
  @Test func aRowWithOnlyAnEllipsisBelowAWholeDiagramMatchesNothing() {
    let short = "graph TD\n  A --> B[Done]"
    let messages = [message(short + "\n" + String(repeating: " ", count: 22) + "B --> C"), message(short)]
    let rows = screenCutByBottom(["  mermaid", "  graph TD", "    A --> B[Done]", "                       …"])
    #expect(TerminalBlocks.find(rows: rows, messages: messages) == [])
  }

  // MARK: - Blocks that show whole

  /// The screen's edge can be directly above the label or below the last line.
  @Test(arguments: [
    screen(shortRows), screenCutByTop(shortRows + ["", "\u{273B} Worked for 2s"]), screenCutByBottom(shortRows),
  ])
  func aBlockWithItsLabelAndEveryLineOnARowIsWhole(rows: [String]) {
    #expect(TerminalBlocks.find(rows: rows, messages: [message(shortDiagram)]).map(\.canDraw) == [true])
  }

  @Test(arguments: [
    // The label row is above the screen, or missing.
    (shortDiagram, screenCutByTop(Array(shortRows.dropFirst()))),
    (shortDiagram, screen(Array(shortRows.dropFirst()))),
    // The last line is below the screen.
    (shortDiagram, screenCutByBottom(Array(shortRows.dropLast()))),
    // A row is cut.
    (longDiagram, screen(longRows)),
    // The pane wraps lines.
    (
      longDiagram,
      screen([
        "  mermaid", "  graph TD", "    A[Start here] --> B{Is it a long label that wraps past the edge of the pane",
        "  when drawn?}", "", "    B --> C[End]",
      ])
    ),
  ])
  func aBlockThatHidesItsLabelOrPartOfALineIsNotWhole(source: String, rows: [String]) {
    #expect(TerminalBlocks.find(rows: rows, messages: [message(source)]).map(\.canDraw) == [false])
  }

  /// The layouts of #1235 where an older diagram fits the rows of the newest message.
  @Test(arguments: [
    // The pane wraps lines, and a blank line of the drawn diagram is the first row.
    (
      message(
        "graph TD\n  A --> B\n\n  B --> C[This label is long enough that the pane wraps it onto a second row here]"),
      "B --> C[This label is long enough that the pane wraps it onto a\nsecond row here]",
      padded([
        "", "    B --> C[This label is long enough that the pane wraps it onto a", "  second row here]", "", "  Done.",
      ])
    ),
    // A row of the first of two fences is cut.
    (
      "Draw:\n\n```mermaid\ngraph TD\n  A --> B[Payment complete]\n```\n\n```\nB --> C\n```\n\nDone.",
      "graph TD\n  A --> B[Payment refused]\n\nB --> C",
      screen(["  mermaid", "  graph TD", "    A --> B[Payment…", "", "  B --> C"])
    ),
    // The bottom of the screen hides all but the language row and a blank row.
    (
      message("Alice->>Bob: Third", language: "sequenceDiagram"),
      "sequenceDiagram\n\nAlice->>Bob: Old", screenCutByBottom(["  sequenceDiagram", ""])
    ),
  ])
  func anOlderDiagramThatFitsTheRowsOfAnotherBlockIsNotWhole(drawn: String, older: String, rows: [String]) {
    let found = TerminalBlocks.find(rows: rows, messages: [drawn, message(older)])
    #expect(!found.isEmpty)
    #expect(found.allSatisfy { !$0.canDraw })
  }
}
