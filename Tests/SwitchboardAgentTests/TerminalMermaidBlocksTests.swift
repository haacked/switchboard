import Testing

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
}
