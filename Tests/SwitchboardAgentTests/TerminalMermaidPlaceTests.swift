import Foundation
import Testing

@testable import SwitchboardCore

private typealias Place = TerminalBlock.Place

private let chart = "flowchart LR\n    A --> B"
private let chartRows = ["  mermaid", "  flowchart LR", "      A --> B"]
private let longerChart = chart + "\n\n    B --> C"
private let rule = String(repeating: "\u{2500}", count: 60)

private func fence(_ source: String) -> String { "```mermaid\n\(source)\n```" }

private func reply(_ source: String = chart, before: String = "Flow:", after: String = "Finished.") -> String {
  [before, fence(source), after].filter { !$0.isEmpty }.joined(separator: "\n\n")
}

/// A reply's rows with `block` between its first row and its last text.
private func screen(_ block: [String] = chartRows) -> [String] {
  ["\u{23FA} Flow:", ""] + block + ["", "  Finished.", "", "\u{273B} Worked for 2s"]
}

/// What Claude Code 2.1.358 drew for `realReply` in a tmux pane.
private let realRows = [
  "\u{23FA} Here is the first chart, see docs:",
  "",
  "  mermaid",
  "  flowchart LR",
  "      A --> B",
  "      B --> C",
  "",
  "      C --> D",
  "",
  "  - one",
  "  - two",
  "",
  "  mermaid",
  "  flowchart LR",
  "      X --> Y",
  "",
  "\u{273B} Worked for 2s · done 3:36 PM",
  "",
]

private let realReply = """
  Here is the **first** chart, see [docs](https://example.com/a):

  ```mermaid
  flowchart LR
      A --> B
      B --> C

      C --> D
  ```

  - one
  - two

  ```mermaid
  flowchart LR
      X --> Y
  ```
  """

/// A screen, the messages newest first, and the place of each block that the screen shows.
struct PlaceCase: CustomTestStringConvertible, Sendable {
  let name: String
  let rows: [String]
  let messages: [String]
  let places: [TerminalBlock.Place]

  var testDescription: String { name }

  init(_ name: String, _ rows: [String], _ messages: [String], _ places: [TerminalBlock.Place]) {
    self.name = name
    self.rows = rows
    self.messages = messages
    self.places = places
  }

  static let all: [PlaceCase] = [
    // The message's own text is around the block.
    .init("the first and the last fence of a real reply", realRows, [realReply], [.fits, .fits]),
    .init("prose above and below", screen(), [reply()], [.fits]),
    .init(
      "the fence starts the message", ["\u{23FA} mermaid"] + chartRows.dropFirst() + ["", "  Finished."],
      [reply(before: "")], [.fits]),
    .init(
      "the fence ends the message", ["\u{23FA} Flow:", ""] + chartRows + ["", "\u{273B} Worked for 2s"],
      [reply(after: "")], [.fits]),
    .init(
      "a rule between the block and the text below",
      ["\u{23FA} Flow:", ""] + chartRows + ["", "  " + rule, "", "  Finished."], [reply(after: "---\n\nFinished.")],
      [.fits]),
    .init(
      "a paragraph that wraps above and below",
      ["\u{23FA} A long line that", "  the pane wraps:", ""] + chartRows + ["", "  More text that", "  wraps."],
      [reply(before: "A long line that the pane wraps:", after: "More text that wraps.")], [.fits]),
    .init(
      "the same chart in two messages, with the older one on screen", screen(),
      [reply(before: "Again:", after: "Bye."), reply()], [.fits]),
    .init(
      "a block that its message indents further", screen(chartRows.map { "   " + $0 }), [reply()], [.fits]),
    .init(
      "a wrapped paragraph of a script without spaces",
      ["\u{23FA} \u{56FE}\u{8868}", ""] + chartRows + ["", "  \u{5B8C}\u{6210}", "  \u{4E86}"],
      [reply(before: "\u{56FE}\u{8868}", after: "\u{5B8C}\u{6210}\u{4E86}")], [.fits]),
    .init(
      "a fence below whose language Claude Code knows, drawn without a language row",
      ["\u{23FA} Flow:", ""] + chartRows + ["", "  let x = 1", "", "  Finished."],
      [reply(after: "```swift\nlet x = 1\n```\n\nFinished.")], [.fits, .unseen]),
    .init(
      "a fence below whose language Claude Code draws as a row",
      ["\u{23FA} Flow:", ""] + chartRows + ["", "  dot", "  digraph { a }", "", "  Finished."],
      [reply(after: "```dot\ndigraph { a }\n```\n\nFinished.")], [.fits, .fits]),
    .init(
      "the longer chart once the transcript has it",
      screen(chartRows + ["", "      B --> C"]), [reply(longerChart), reply()], [.fits]),

    .init(
      "a word below that is longer than the pane is wide",
      ["\u{23FA} Flow:", ""] + chartRows + ["", "  https://example.com/lon", "  gpath"],
      [reply(after: "https://example.com/longpath")], [.fits]),

    // The rows go on below a blank line, and the transcript has only the shorter chart.
    .init(
      "a row of a longer chart below the block", screen(chartRows + ["", "      B --> C"]), [reply()], [.differs]),
    .init(
      "a row of a longer chart below a block that ends its message",
      ["\u{23FA} Flow:", ""] + chartRows + ["", "      B --> C", "", "\u{273B} Worked for 2s"], [reply(after: "")],
      [.differs]),
    .init(
      "the message goes on, and the screen shows its end",
      ["\u{23FA} Flow:", ""] + chartRows + ["", "\u{273B} Worked for 2s"], [reply()], [.differs]),
    .init(
      "other text below", ["\u{23FA} Flow:", ""] + chartRows + ["", "  Something else."], [reply()], [.differs]),
    .init(
      "other text above", ["\u{23FA} Another intro:", ""] + chartRows + ["", "  Finished."], [reply()], [.differs]),
    .init(
      "the message starts on the label row, and the transcript's has text before the fence",
      ["\u{23FA} mermaid"] + chartRows.dropFirst() + ["", "  Finished."], [reply()], [.differs]),
    .init(
      "the transcript's message starts with the fence, and the screen's does not",
      ["\u{23FA} Flow:", ""] + chartRows + ["", "  Finished."], [reply(before: "")], [.differs]),

    // The letters of a row that is not the message's text start or end that text.
    .init(
      "an edge below whose letters start the text after the fence", screen(chartRows + ["", "      B --> C"]),
      [reply(after: "B connects to the next stage.")], [.differs]),
    .init(
      "text above whose letters end the text before the fence",
      ["\u{23FA} low", ""] + chartRows + ["", "  Finished."], [reply()], [.differs]),

    // A tool's output.
    .init(
      "a file that a tool prints",
      ["\u{23FA} Bash(cat a.txt)", "  \u{23BF}  Flow:", ""] + chartRows + ["", "  Finished."],
      [reply()], [.differs]),
    .init(
      "text of a tool's output between its first row and the block",
      ["\u{23FA} Bash(cat a.txt)", "  \u{23BF}  First.", "  Flow:", ""] + chartRows + ["", "  Finished."],
      [reply()], [.differs]),

    // The characters of the label and the lines.
    .init(
      "a line that is indented further than the others", screen(["  mermaid", "  flowchart LR", "        A --> B"]),
      [reply()], [.differs]),
    .init(
      "a label row with a space inside", screen(["  mer maid"] + chartRows.dropFirst()), [reply()], [.differs]),
    .init(
      "a letter with another spelling in Unicode",
      screen(["  mermaid", "  flowchart LR", "      E\u{301} --> B"]), [reply("flowchart LR\n    \u{C9} --> B")],
      [.differs]),
    .init(
      "a label without the space that its line has",
      screen(["  mermaid", "  flowchart LR", "      A[Login] --> B"]), [reply("flowchart LR\n    A[Log in] --> B")],
      [.differs]),

    // The prompt box and an echoed user message.
    .init(
      "the prompt box",
      ["\u{23FA} Hi.", "", rule, "\u{276F} Flow:", ""] + chartRows + ["", rule, "  ? for shortcuts"],
      [reply(after: "")], [.differs]),
    .init(
      "the prompt box with its first row above the screen's top",
      [rule, "  Flow:", ""] + chartRows + ["", rule], [reply(after: "")], [.differs]),
    .init(
      "an echoed user message", ["\u{276F} Flow:", ""] + chartRows + ["", "\u{23FA} Drawn."], [reply(after: "")],
      [.differs]),

    // The screen's edge hides a neighbour.
    .init(
      "a label on the top row under tmux's position marker",
      ["\u{23FA} mermaid" + String(repeating: " ", count: 40) + "[3/57]"] + chartRows.dropFirst() + [
        "", "  Finished.",
      ],
      [reply(before: "")], [.unseen]),
    .init("a label on the top row", chartRows + ["", "  Finished."], [reply()], [.unseen]),
    .init("a last line on the bottom row", ["\u{23FA} Flow:", ""] + chartRows, [reply()], [.unseen]),
    .init("blank rows down to the bottom row", ["\u{23FA} Flow:", ""] + chartRows + ["", ""], [reply()], [.unseen]),
    .init(
      "no text between the block and the top row", ["", ""] + chartRows + ["", "  Finished."], [reply()], [.unseen]),
    .init(
      "a row that is cut", screen(["  mermaid", "  flowchart LR", "      A --> B[A label that the…"]),
      [reply("flowchart LR\n    A --> B[A label that the pane cuts off here]")], [.unseen]),
  ]
}

/// A screen with one Mermaid label row, and the rows that stand for its block while the transcript lacks it.
struct UnknownCase: CustomTestStringConvertible, Sendable {
  let name: String
  let rows: [String]
  let messages: [String]
  let unknown: [[String]]

  var testDescription: String { name }

  init(_ name: String, _ rows: [String], messages: [String] = [], _ unknown: [[String]]) {
    self.name = name
    self.rows = rows
    self.messages = messages
    self.unknown = unknown
  }

  private static let text = chartRows

  static let all: [UnknownCase] = [
    .init("a block in its place", screen(), messages: [reply()], []),
    .init("a block that no message has", screen(), [text + ["", "  Finished."]]),
    .init(
      "a row below a blank line of the block", screen(chartRows + ["", "      B --> C"]),
      [text + ["", "      B --> C", "", "  Finished."]]),
    // The older chart matches, and the rows can show a newer one.
    .init(
      "a block that is not in its message's place", screen(chartRows + ["", "      B --> C"]), messages: [reply()],
      [text + ["", "      B --> C", "", "  Finished."]]),
    .init(
      "a block with other characters than its line", screen(["  mermaid", "  flowchart LR", "      A[Login] --> B"]),
      messages: [reply("flowchart LR\n    A[Log in] --> B")],
      [["  mermaid", "  flowchart LR", "      A[Login] --> B", "", "  Finished."]]),
    // The rows below the message change all the time while Claude works.
    .init(
      "rows below the message's end", screen() + ["", "\u{23FA} Bash(ls)", "  \u{23BF}  file"],
      [text + ["", "  Finished."]]),
    .init("blank rows below the block", ["\u{23FA} Flow:", ""] + chartRows + ["", "", ""], [text]),
    .init(
      "a block whose neighbours the screen's edge hides", chartRows + ["", "  Finished."], messages: [reply()], []),
  ]
}

@Suite struct TerminalMermaidPlaceTests {
  @Test(arguments: PlaceCase.all)
  func aBlockIsInItsMessagesPlaceWhenTheTextAroundItIsTheMessages(_ expected: PlaceCase) {
    let found = TerminalBlocks.find(rows: expected.rows, messages: expected.messages)

    #expect(found.map(\.place) == expected.places)
    #expect(found.first?.isMermaid == true)
  }

  /// The hover buttons need a block's rows and its copy, which the place leaves alone.
  @Test(arguments: PlaceCase.all.filter { $0.places == [.differs] })
  func aBlockOutOfPlaceKeepsItsRowsAndItsCopy(_ expected: PlaceCase) {
    let found = TerminalBlocks.find(rows: expected.rows, messages: expected.messages)

    #expect(found.map(\.isWhole) == [true])
    #expect(found.map(\.rows.count) == [3])
  }

  /// Claude Code on a Linux host starts a message with another marker.
  @Test func aMessageCanStartWithTheMarkerOfAnotherSystem() {
    let rows = screen().map { $0.replacingOccurrences(of: "\u{23FA}", with: "\u{25CF}") }

    #expect(TerminalBlocks.find(rows: rows, messages: [reply()]).map(\.place) == [.fits])
  }

  @Test func theLongerChartCoversItsRowsOnceTheTranscriptHasIt() {
    let rows = screen(chartRows + ["", "      B --> C"])

    #expect(
      TerminalBlocks.find(rows: rows, messages: [reply(longerChart), reply()]) == [
        TerminalBlock(kind: .code, rows: 2...6, copy: .text(longerChart), isMermaid: true, isWhole: true, place: .fits)
      ])
  }

  @Test(arguments: UnknownCase.all)
  func theFeedTakesABlockAsUnknownByAllItsRows(_ expected: UnknownCase) {
    let blocks = TerminalBlocks.find(rows: expected.rows, messages: expected.messages)

    #expect(TerminalBlocks.unknownMermaid(rows: expected.rows, blocks: blocks) == expected.unknown)
  }

  @Test func aCodeBlockKeepsTheMessagesLettersAndDigitsAroundItsFence() {
    let codes = BlockSources(messages: [realReply]).codes

    #expect(
      codes.map { String($0.before.key) } == [
        "hereisthefirstchartseedocs", "hereisthefirstchartseedocsmermaidflowchartlrabbccdonetwo",
      ])
    #expect(codes.map { String($0.after.key) } == ["onetwomermaidflowchartlrxy", ""])
  }

  /// What Claude Code 2.1.358 drew for a reply whose fences have a list, a table, a quote, a rule, and code beside them.
  @Test func realTextOfEachKindAroundAFenceIsTheMessages() {
    let reply = """
      1. First step with `code`
      2. Second *step*

      ```mermaid
      flowchart LR
          A --> B
      ```

      | Name | Use |
      | --- | --- |
      | a | one |

      ```mermaid
      flowchart LR
          C --> D
      ```

      ### Next heading

      - outer
        - inner **bold** & <b>x</b>

      ```mermaid
      flowchart LR
          E --> F
      ```

      > A quote.

      ---

      ```mermaid
      flowchart LR
          G --> H
      ```

      ```swift
      let x = 1
      ```
      """
    let rows = """
      ⏺ 1. First step with code
        2. Second step

        mermaid
        flowchart LR
            A --> B

        ┌──────┬─────┐
        │ Name │ Use │
        ├──────┼─────┤
        │ a    │ one │
        └──────┴─────┘

        mermaid
        flowchart LR
            C --> D

        Next heading

        - outer
          - inner bold & <b>x</b>

        mermaid
        flowchart LR
            E --> F

        ▎ A quote.

        ---

        mermaid
        flowchart LR
            G --> H

        let x = 1

      ✻ Cooked for 3s · done 4:11 PM
      """.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

    let diagrams = TerminalBlocks.find(rows: rows, messages: [reply]).filter(\.isMermaid)

    #expect(diagrams.map(\.place) == [.fits, .fits, .fits, .fits])
  }
}
