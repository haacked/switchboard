import Foundation
import Testing

@testable import SwitchboardCore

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

/// A screen, the messages newest first, and whether each block that the screen shows can draw.
struct DrawCase: CustomTestStringConvertible, Sendable {
  let name: String
  let rows: [String]
  let messages: [String]
  let draws: [Bool]

  var testDescription: String { name }

  init(_ name: String, _ rows: [String], _ messages: [String], _ draws: [Bool]) {
    self.name = name
    self.rows = rows
    self.messages = messages
    self.draws = draws
  }

  static let all: [DrawCase] = [
    .init("the first and the last fence of a real reply", realRows, [realReply], [true, true]),
    .init("a block in a reply", screen(), [reply()], [true]),
    .init(
      "the fence starts the message", ["\u{23FA} mermaid"] + chartRows.dropFirst() + ["", "  Finished."],
      [reply(before: "")], [true]),
    .init("a block that its message indents further", screen(chartRows.map { "   " + $0 }), [reply()], [true]),
    .init(
      "a longer chart that starts with the lines of an older one", screen(chartRows + ["", "      B --> C"]),
      [reply(longerChart), reply()], [false]),
    .init("a label on the top row", chartRows + ["", "  Finished.", "", rule, "\u{276F} "], [reply()], [true]),
    .init("rows with neither end of their message on screen", chartRows + ["", "  Finished."], [reply()], [false]),
    .init("a last line on the bottom row", ["\u{23FA} Flow:", ""] + chartRows, [reply()], [true]),
    .init(
      "a row that is cut", screen(["  mermaid", "  flowchart LR", "      A --> B[A label that the…"]),
      [reply("flowchart LR\n    A --> B[A label that the pane cuts off here]")], [false]),

    // The characters of the label and the lines.
    .init(
      "a line that is indented further than the others", screen(["  mermaid", "  flowchart LR", "        A --> B"]),
      [reply()], [false]),
    .init(
      "a label row that is indented further than the lines", screen(["    mermaid"] + chartRows.dropFirst()),
      [reply()], [false]),
    .init("a label row with a space inside", screen(["  mer maid"] + chartRows.dropFirst()), [reply()], [false]),
    .init(
      "a letter with another spelling in Unicode",
      screen(["  mermaid", "  flowchart LR", "      E\u{301} --> B"]), [reply("flowchart LR\n    \u{C9} --> B")],
      [false]),
    .init(
      "a label without the space that its line has",
      screen(["  mermaid", "  flowchart LR", "      A[Login] --> B"]), [reply("flowchart LR\n    A[Log in] --> B")],
      [false]),

    .init(
      "a tool call on the row that would be the last line",
      ["\u{23FA} Flow:", ""] + chartRows + ["", "\u{23FA} Bash(ls)"],
      [reply("flowchart LR\n    A --> B\n\nBash(ls)")],
      [false]),
    .init(
      "a label on row 0 with a count behind it", ["\u{23FA} mermaid [1/2]"] + chartRows.dropFirst(), [reply()], [false]),

    .init(
      "two fences whose rows equal an older chart", screen(chartRows + ["", "      B --> C"]),
      ["Flow:\n\n\(fence(chart))\n\n```\n    B --> C\n```\n\nFinished.", reply(longerChart)], [false]),
    .init(
      "three fences whose rows equal an older chart", screen(chartRows + ["", "      B --> C", "", "      C --> D"]),
      [
        "Flow:\n\n\(fence(chart))\n\n```\n    B --> C\n```\n\n```\n    C --> D\n```\n\nFinished.",
        reply(longerChart + "\n\n    C --> D"),
      ], [false]),
    .init(
      "text below a fence whose rows equal an older chart", screen(chartRows + ["", "  B"]),
      ["Flow:\n\n\(fence(chart))\n\nB\n\nFinished.", reply(chart + "\n\nB")], [false]),
    .init(
      "an older fence that is wrapped and rows that equal a newer chart",
      screen(chartRows + ["", "      %% \(String(repeating: "x", count: 50))", "      B --> C"]),
      [
        reply(
          longerChart.replacingOccurrences(of: "    B", with: "    %% \(String(repeating: "x", count: 50))\n    B")),
        "Flow:\n\n\(fence(chart))\n\n```\n    %% \(String(repeating: "x", count: 50)) B --> C\n```\n\nFinished.",
      ], [false]),
    .init(
      "text below a wrapped fence whose rows equal an older chart",
      screen(chartRows + ["      %% \(String(repeating: "x", count: 50))", "      B --> C", "", "  B"]),
      [
        "Flow:\n\n\(fence(chart + "\n    %% \(String(repeating: "x", count: 50)) B --> C"))\n\nB\n\nFinished.",
        reply(chart + "\n    %% \(String(repeating: "x", count: 50))\n    B --> C\n\nB"),
      ], [false]),
    .init(
      "text below a fence, and the older chart quoted in a text fence", screen(chartRows + ["", "  B"]),
      [
        "Flow:\n\n\(fence(chart))\n\nB\n\nFinished.\n\n```text\n\(chart)\n\nB\n```", reply(chart + "\n\nB"),
      ], [false]),
    .init(
      "an unlabelled fence between two texts whose rows equal an older chart",
      screen(["  mermaid", ""] + chartRows.dropFirst() + ["", "  B"]),
      ["Flow:\n\nmermaid\n\n```\n\(chart)\n```\n\nB\n\nFinished.", reply("\n" + chart + "\n\nB")], [false]),
    .init(
      "a tool's output above tmux's search prompt", ["  Flow:", ""] + chartRows + ["", "  more", "(search up) "],
      [reply()], [false]),
    .init(
      "a chart below an earlier version of it in one reply", screen(chartRows + ["", "      B --> C"]),
      ["Before:\n\n\(fence(chart))\n\n" + reply(longerChart)], [false]),
    .init(
      "a chart whose last lines are another block", screen(chartRows + ["", "      B --> C"]),
      [reply(longerChart), "```\n    B --> C\n```"], [false]),

    // Only a chart of the newest message draws.
    .init("a chart of the reply before the newest message", screen(), ["Thanks.", reply()], [false]),
    .init(
      "an older chart that the newest message quotes in a fence with another label", screen(),
      ["Flow:\n\n```Mermaid\n\(chart)\n```\n\nFinished.", reply()], [false]),
    .init("a chart that the newest message repeats", screen(), [reply(), reply()], [true]),
    .init(
      "an older chart, and its last line in a newer Mermaid fence", screen(chartRows + ["", "      B --> C"]),
      [fence("    B --> C"), reply(longerChart)], [false]),
    .init(
      "text below a fence, and the longer chart quoted in a fence with another label",
      screen(chartRows + ["", "  B"]),
      ["Flow:\n\n\(fence(chart))\n\nB\n\nFinished.\n\n```Mermaid\n\(chart)\n\nB\n```", reply(chart + "\n\nB")],
      [false]),

    // Another block of the newest message fits in a part of the chart's rows.
    .init(
      "text below a fence, and the longer chart further down in the same reply", screen(chartRows + ["", "  B"]),
      ["Flow:\n\n\(fence(chart))\n\nB\n\nFinished.\n\n" + fence(chart + "\n\nB")], [false]),
    .init(
      "text below a wrapped fence, and the longer chart further down in the same reply",
      screen(chartRows + ["      %% \(String(repeating: "x", count: 50))", "      B --> C", "", "  B"]),
      [
        "Flow:\n\n\(fence(chart + "\n    %% \(String(repeating: "x", count: 50)) B --> C"))\n\nB\n\nFinished.\n\n"
          + fence(chart + "\n    %% \(String(repeating: "x", count: 50))\n    B --> C\n\nB")
      ], [false]),
    .init(
      "text below a fence whose first indentation wraps, and the longer chart further down in the same reply",
      screen(["  mermaid", ""] + chartRows.dropFirst() + ["", "  B"]),
      [
        "Flow:\n\n\(fence(String(repeating: " ", count: 60) + chart))\n\nB\n\nFinished.\n\n"
          + fence("\n" + chart + "\n\nB")
      ], [false]),
    .init(
      "an unlabelled fence between two texts, and the longer chart further down in the same reply",
      screen(["  mermaid", ""] + chartRows.dropFirst() + ["", "  B"]),
      ["Flow:\n\nmermaid\n\n```\n\(chart)\n```\n\nB\n\nFinished.\n\n" + fence("\n" + chart + "\n\nB")], [false]),

    // Claude Code draws a Mermaid fence below its label row, so its lines alone are no other block.
    .init(
      "a chart whose last line is also a Mermaid fence of an older reply", screen(chartRows + ["", "      B --> C"]),
      [reply(longerChart), fence("    B --> C")], [true]),
    .init(
      "a chart whose last line is also a Mermaid fence of the same reply", screen(chartRows + ["", "      B --> C"]),
      [reply(longerChart) + "\n\n" + fence("    B --> C")], [true]),
    .init(
      "a chart that starts with a blank line", screen(["  mermaid", ""] + chartRows.dropFirst()),
      [reply("\n" + chart)], [true]),

    // Rows that are not in a reply.
    .init(
      "a tool's output with its first row above the screen's top",
      ["  Flow:", ""] + chartRows + ["", "\u{23FA} Finished."], [reply()], [false]),
    .init(
      "an interrupted tool's output with its first row above the screen's top",
      ["  Flow:", ""] + chartRows + ["", "  \u{23BF}  Interrupted", "", "\u{276F} Go on"], [reply()], [false]),
    .init(
      "a reply with its first row above the screen's top",
      ["  Flow:", ""] + chartRows + ["", "\u{273B} Worked for 2s"],
      [reply()], [true]),
    .init(
      "a reply above the prompt box in Bash mode, with its first row above the screen's top",
      ["  Flow:", ""] + chartRows + ["", rule, "!\u{A0}ls", rule], [reply()], [true]),
    .init(
      "the prompt box with only its closing rule on screen",
      ["  Flow:", ""] + chartRows + ["", rule, "  ? for shortcuts"], [reply()], [false]),
    .init(
      "a reply above the prompt box, with its first row above the screen's top",
      ["  Flow:", ""] + chartRows + ["", rule, "\u{276F}\u{A0}", rule], [reply()], [true]),
    .init(
      "a file that a tool prints",
      ["\u{23FA} Bash(cat a.txt)", "  \u{23BF}  Flow:", ""] + chartRows + ["", "  Finished."], [reply()], [false]),
    .init(
      "a tool's output that starts above the screen's top row but one",
      ["  \u{23BF}  Flow:", ""] + chartRows + ["", "  Finished."], [reply()], [false]),
    .init(
      "the prompt box",
      ["\u{23FA} Hi.", "", rule, "\u{276F} Flow:", ""] + chartRows + ["", rule, "  ? for shortcuts"], [reply()],
      [false]),
    .init(
      "the prompt box with its first row above the screen's top", [rule, "  Flow:", ""] + chartRows + ["", rule],
      [reply()], [false]),
    .init(
      "an echoed user message", ["\u{276F} Flow:", ""] + chartRows + ["", "\u{23FA} Drawn."], [reply()], [false]),
  ]
}

@Suite struct TerminalMermaidDrawTests {
  /// The hover buttons need every block's rows and copy, also of one that can't draw.
  @Test(arguments: DrawCase.all)
  func aBlockDrawsWhenItsRowsHoldItCharacterForCharacterInAReply(_ expected: DrawCase) {
    let found = TerminalBlocks.find(rows: expected.rows, messages: expected.messages)

    #expect(found.map(\.canDraw) == expected.draws)
    #expect(found.first?.isMermaid == true)
  }

  /// Rows that Claude Code 2.1.358 drew.
  @Test(arguments: [
    ("\u{2722} Nucleating\u{2026}", true), ("\u{B7} Nucleating\u{2026} (12s · \u{2193} 340 tokens · thinking)", true),
    ("* Running the tests\u{2026} (1s)", true), ("\u{273B} Worked for 12s · done 1:05 PM", false),
    ("  \u{B7} Nucleating\u{2026}", false), ("\u{23FA} Waiting six seconds\u{2026}", false),
  ])
  func theSpinnerRowShowsThatClaudeWorks(row: String, works: Bool) {
    #expect(TerminalBlocks.showsWork(rows: screen().dropLast() + [row, rule]) == works)
  }

  /// Claude Code on a Linux host starts a message with another marker.
  @Test func aMessageCanStartWithTheMarkerOfAnotherSystem() {
    let rows = screen().map { $0.replacingOccurrences(of: "\u{23FA}", with: "\u{25CF}") }

    #expect(TerminalBlocks.find(rows: rows, messages: [reply()]).map(\.canDraw) == [true])
  }

  @Test func theLongerChartCoversItsRows() {
    let rows = screen(chartRows + ["", "      B --> C"])

    #expect(
      TerminalBlocks.find(rows: rows, messages: [reply(longerChart), reply()]) == [
        TerminalBlock(kind: .code, rows: 2...6, copy: .text(longerChart), isMermaid: true, canDraw: false)
      ])
  }

  @Test(arguments: [
    (["  mermaid"], true), (["\u{23FA} mermaid"], true), (["  Mermaid  "], true), (["  mer maid"], false),
    (["  A mermaid chart"], false), (["  Finished."], false),
  ])
  func aRowWithTheLanguageAloneShowsMermaid(rows: [String], shows: Bool) {
    #expect(!TerminalBlocks.mermaidLabels(rows: rows).isEmpty == shows)
  }

  @Test(arguments: [
    ("Finished.", true), ("\n Finished. \n", true), ("Finished", false), ("Older.", false), (nil, false),
  ])
  func aReplyIsTheNewestMessageApartFromTheWhiteSpaceAroundIt(reply: String?, isNewest: Bool) {
    #expect(BlockSources(messages: ["\nFinished.", "Older."]).isNewest(reply) == isNewest)
  }

  /// The strings are equal in Swift.
  @Test func aReplyWithAnotherSpellingOfALetterIsNotTheNewestMessage() {
    #expect(!BlockSources(messages: ["\u{C5} --> B"]).isNewest("\u{212B} --> B"))
  }
}
