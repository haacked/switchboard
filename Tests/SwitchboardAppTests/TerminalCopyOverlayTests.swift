import AppKit
import SwiftTerm
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

/// The rows that Claude Code v2.1.322 drew in a 90-column tmux pane for `markdown`, as `tmux capture-pane -e`
/// printed them.
private let claudeRows = [
  "\u{1B}[38;5;231m\u{1B}[49m⏺\u{1B}[39m Here is code:",
  "",
  "  \u{1B}[34mfunc\u{1B}[39m \u{1B}[33mgreet\u{1B}[39m(name: \u{1B}[2m\u{1B}[36mString\u{1B}[0m) -> \u{1B}[2m\u{1B}[36mString\u{1B}[0m {",
  "      \u{1B}[34mreturn\u{1B}[39m \u{1B}[31m\"Hello, \u{1B}[39m\\(name)! This is a deliberately long line so that it has to wrap in a",
  "  narrow terminal window somewhere.\"",
  "  }",
  "",
  "  And a quote:",
  "",
  "  \u{1B}[2m▎\u{1B}[0m First paragraph of the quote with \u{1B}[1mbold\u{1B}[0m and \u{1B}[38;5;153mcode\u{1B}[39m and a \u{1B}[94m\u{1B}]8;id=16mxgfr;https://example.com/x\u{1B}\\link\u{1B}[39m\u{1B}]8;;\u{1B}\\ in it, long enough to wrap",
  "  \u{1B}[2m▎\u{1B}[0m around the terminal edge.",
  "  \u{1B}[2m▎\u{1B}[0m",
  "  \u{1B}[2m▎\u{1B}[0m Second paragraph.",
  "",
  "  \u{1B}[38;5;153mplain block\u{1B}[39m",
  "    \u{1B}[38;5;153mindented line\u{1B}[39m",
]

private let markdown = """
  Here is code:

  ```swift
  func greet(name: String) -> String {
      return "Hello, \\(name)! This is a deliberately long line so that it has to wrap in a narrow terminal window somewhere."
  }
  ```

  And a quote:

  > First paragraph of the quote with **bold** and `code` and a [link](https://example.com/x) in it, long enough to wrap around the terminal edge.
  >
  > Second paragraph.

  ```
  plain block
    indented line
  ```
  """

/// Assistant messages, newest first, the quote rows that Claude Code draws for them, and what each screen quote
/// copies. A row is the column of its bar and the text after the bar. A row at column 0 with no text is a blank
/// row between quotes.
struct TranscriptQuoteCopy: CustomTestStringConvertible, Sendable {
  struct Row: Sendable {
    var column: Int
    var text: String
  }

  enum Copy: Equatable, Sendable {
    /// The plain text of a copy that also holds rich text.
    case rich(String)
    /// The screen's text, which is the only type on the pasteboard.
    case screen(String)
    case nothing
  }

  let name: String
  let messages: [String]
  let screen: [Row]
  let copies: [Copy]

  var testDescription: String { name }

  func row(_ row: Row) -> String { String(repeating: " ", count: row.column) + "\u{258E} " + row.text }

  static func top(_ text: String) -> Row { Row(column: 2, text: text) }
  static func nested(_ text: String) -> Row { Row(column: 4, text: text) }
  static func leftOfTheMargin(_ text: String) -> Row { Row(column: 0, text: text) }
  static let blank = Row(column: 0, text: "")

  static let nestedWarning = "- item\n\n  > [!WARNING]\n  > careful"
  static let topWarning = "> [!WARNING]\n> careful"
  static let warningRows = ["[!WARNING]", "careful"]
  static let warningScreen = Copy.screen("[!WARNING] careful")
  static let longNote = "[!NOTE]\n> abcdefghijkl mnop"
  /// Enough containers that the parser reads the quote after them as text, without blocks.
  static let pastTheDepthLimit = String(repeating: "<details>", count: 32) + "\n\n- item\n\n  > "

  static let all: [TranscriptQuoteCopy] = [
    .init(
      name: "alert at the top level", messages: [topWarning], screen: warningRows.map(top),
      copies: [.rich("Warning\ncareful")]),
    .init(
      name: "alert marker in a list item", messages: [nestedWarning], screen: warningRows.map(nested),
      copies: [.rich("[!WARNING]\ncareful")]),
    .init(
      name: "the same quote in a list item, then at the top level",
      messages: [nestedWarning + "\n\n" + topWarning], screen: warningRows.map(nested) + [blank] + warningRows.map(top),
      copies: [warningScreen, warningScreen]),
    .init(
      name: "the same quote at the top level, then in a list item",
      messages: [topWarning + "\n\n" + nestedWarning], screen: warningRows.map(top) + [blank] + warningRows.map(nested),
      copies: [warningScreen, warningScreen]),
    .init(
      name: "only the top-level one of two same quotes on screen",
      messages: [nestedWarning + "\n\n" + topWarning], screen: warningRows.map(top), copies: [warningScreen]),
    .init(
      name: "only the nested one of two same quotes on screen",
      messages: [topWarning + "\n\n" + nestedWarning], screen: warningRows.map(nested), copies: [warningScreen]),
    .init(
      name: "the same quote nested in the newest message and at the top level of an older one",
      messages: [nestedWarning, topWarning], screen: warningRows.map(top), copies: [warningScreen]),
    .init(
      name: "two same quotes with bars left of the margin",
      messages: [topWarning + "\n\n" + nestedWarning], screen: warningRows.map(leftOfTheMargin),
      copies: [warningScreen]),
    .init(
      name: "a nested quote drawn at the margin, with no quote at the top level",
      messages: [nestedWarning], screen: warningRows.map(top), copies: [.rich("[!WARNING]\ncareful")]),
    .init(
      name: "a top-level quote drawn right of the margin, with no nested quote",
      messages: [topWarning], screen: warningRows.map(nested), copies: [.rich("Warning\ncareful")]),
    .init(
      name: "two quotes with the same text that parse differently",
      messages: ["> Status\n===\n\n> Status\n> ==="], screen: [top("Status"), top("==="), blank, top("Status")],
      copies: [.screen("Status ==="), .screen("Status")]),
    .init(
      name: "two quotes with the same text and the same parse in one message",
      messages: ["> same **bold**\n\ntext\n\n> same **bold**"], screen: [top("same bold"), blank, top("same bold")],
      copies: [.rich("same bold"), .rich("same bold")]),
    .init(
      name: "the same parse at the top level and in a list item",
      messages: ["> same **bold**\n\n- item\n\n  > same **bold**"],
      screen: [top("same bold"), blank, nested("same bold")],
      copies: [.rich("same bold"), .rich("same bold")]),
    .init(
      name: "the same parse in two messages", messages: ["> same **bold**", "> same **bold**"],
      screen: [top("same bold")], copies: [.rich("same bold")]),
    .init(
      name: "the same text with different markup in two messages", messages: ["> same **bold**", "> same *bold*"],
      screen: [top("same bold")], copies: [.screen("same bold")]),
    .init(
      name: "the same text with different link targets",
      messages: ["> see [docs](https://a.example)\n\n> see [docs](https://b.example)"],
      screen: [top("see docs")], copies: [.screen("see docs")]),
    .init(
      name: "two same quotes cut by the top of the screen",
      messages: ["- item\n\n  > \(longNote.replacingOccurrences(of: "\n", with: "\n  "))\n\n> \(longNote)"],
      screen: [top("abcdefghijkl mnop")], copies: [.screen("abcdefghijkl mnop")]),
    .init(
      name: "one quote cut by the top of the screen", messages: ["> \(longNote)"],
      screen: [top("abcdefghijkl mnop")], copies: [.rich("Note\nabcdefghijkl mnop")]),
    .init(
      name: "a whole match and a quote that ends with the same text",
      messages: ["> [!NOTE]\n> Deployment completed\n\n- item\n\n  > Deployment completed"],
      screen: [top("Deployment completed"), blank, nested("Deployment completed")],
      copies: [.rich("Deployment completed"), .rich("Deployment completed")]),
    .init(
      name: "HTML in a quote past the depth limit", messages: [pastTheDepthLimit + "<div>Ready</div>"],
      screen: [nested("<div>Ready</div>")], copies: [.screen("<div>Ready</div>")]),
    .init(
      name: "HTML and text in a quote on the depth limit",
      messages: [String(repeating: "<details>", count: 31) + "\n\n- item\n\n  > <div>Ready</div>\n  >\n  > after"],
      screen: ["<div>Ready</div>", "", "after"].map(nested), copies: [.screen("<div>Ready</div>\n\nafter")]),
    .init(
      name: "a quote without text and the same text in another message",
      messages: ["> hidden note", "> <!-- hidden note -->"], screen: [top("hidden note")],
      copies: [.screen("hidden note")]),
    .init(
      name: "text in a quote past the depth limit", messages: [pastTheDepthLimit + "quoted **text**"],
      screen: [nested("quoted text")], copies: [.screen("quoted text")]),
    .init(
      name: "the same quote past the depth limit and at the top level",
      messages: ["> quoted **text**", pastTheDepthLimit + "quoted **text**"], screen: [top("quoted text")],
      copies: [.screen("quoted text")]),
    .init(
      name: "only an HTML comment in the quote", messages: ["> <!-- hidden note -->"],
      screen: [top("<!-- hidden note -->")], copies: [.screen("<!-- hidden note -->")]),
    .init(
      name: "lazy continuation line", messages: ["> [!NOTE]\n> foo\n==="],
      screen: ["[!NOTE]", "foo", "==="].map(top), copies: [.rich("Note\nfoo\n===")]),
    .init(
      name: "tab after an indented marker", messages: ["  > \t**x**"], screen: [top("**x**")],
      copies: [.rich("**x**")]),
    .init(
      name: "tab after a marker in a list item", messages: ["- > [!NOTE]\n  >\n  >\t**x**"],
      screen: ["[!NOTE]", "", "x"].map(nested), copies: [.rich("[!NOTE]\n\nx")]),
    .init(
      name: "link definition outside the quote", messages: ["> Read [guide].\n\n[guide]: https://example.org/path"],
      screen: [top("Read guide.")], copies: [.rich("Read guide (https://example.org/path).")]),
    .init(
      name: "first line mermaid", messages: ["> mermaid\n> this has **bold**"],
      screen: ["mermaid", "this has bold"].map(top), copies: [.rich("mermaid\nthis has bold")]),
    .init(
      name: "footnote definition in the quote", messages: ["> [!NOTE]\n> see this[^1]\n>\n> [^1]: foot"],
      screen: ["[!NOTE]", "see this[^1]", "", "[^1]: foot"].map(top), copies: [.rich("Note\nsee this[1]")]),
    .init(
      name: "no transcript quote", messages: ["Plain answer."], screen: [top("Nobody __wrote__ this.")],
      copies: [.screen("Nobody __wrote__ this.")]),
  ]
}

@MainActor
@Suite struct TerminalCopyOverlayTests {
  /// SwiftTerm parses fed bytes on another thread, so this waits until the last row shows.
  private func screen(after rows: [String]) async -> [String] {
    let view = ThemedTerminalView(frame: .zero)
    view.resize(cols: 90, rows: 20)
    view.feed(text: rows.joined(separator: "\r\n"))
    for _ in 0..<200 {
      let text = view.visibleRowsText(0..<20)
      if text.contains(where: { $0.contains("indented line") }) { return text }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return view.visibleRowsText(0..<20)
  }

  @Test func findsEveryBlockInWhatSwiftTermDrewForClaudeCode() async {
    let rows = await screen(after: claudeRows)

    let blocks = TerminalBlocks.find(rows: rows, sources: BlockSources(messages: [markdown]))

    #expect(
      blocks == [
        TerminalBlock(
          kind: .code, rows: 2...5,
          copy: .text(
            """
            func greet(name: String) -> String {
                return "Hello, \\(name)! This is a deliberately long line so that it has to wrap in a narrow terminal window somewhere."
            }
            """)),
        TerminalBlock(
          kind: .quote, rows: 9...12,
          copy: .quote(
            MarkdownBlock.parse(
              """
              First paragraph of the quote with **bold** and `code` and a [link](https://example.com/x) in it, long enough to wrap around the terminal edge.

              Second paragraph.
              """), alert: nil)),
        TerminalBlock(kind: .code, rows: 14...15, copy: .text("plain block\n  indented line")),
      ])
  }

  @Test func aQuoteWithNoTranscriptCopiesTheScreenText() async {
    let rows = await screen(after: claudeRows)

    let quote = TerminalBlocks.find(rows: rows, sources: BlockSources(messages: [])).first

    #expect(
      quote
        == TerminalBlock(
          kind: .quote, rows: 9...12,
          copy: .text(
            "First paragraph of the quote with bold and code and a link in it, long enough to wrap around the terminal edge.\n\nSecond paragraph."
          )))
  }

  @Test func aQuoteOfTheScreensTextCopiesItExactlyAsPlainText() {
    let board = NSPasteboard(name: NSPasteboard.Name("terminal-copy-test-\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    let text = #"override the __init__ method, keep a*b*c, wrap it in a <div>, and escape \."#

    TerminalCopyOverlay.copy(TerminalBlock(kind: .quote, rows: 0...0, copy: .text(text)), to: board)

    #expect(board.string(forType: .string) == text)
    #expect(board.string(forType: .html) == nil)
  }

  @Test(arguments: TranscriptQuoteCopy.all)
  func aScreenQuoteCopiesAsRichTextOnlyWhenEveryTranscriptMatchParsesTheSame(_ shape: TranscriptQuoteCopy) {
    let board = NSPasteboard(name: NSPasteboard.Name("terminal-copy-test-\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    let rows = shape.screen.map { $0.text.isEmpty && $0.column == 0 ? "" : shape.row($0) }

    let copies = TerminalBlocks.find(rows: rows, sources: BlockSources(messages: shape.messages)).map { block in
      board.clearContents()
      TerminalCopyOverlay.copy(block, to: board)
      guard let text = board.string(forType: .string) else { return TranscriptQuoteCopy.Copy.nothing }
      return board.string(forType: .html) == nil ? .screen(text) : .rich(text)
    }

    #expect(copies == shape.copies)
  }

  @Test func hoveringABlockShowsTheButtonOnItsFirstRowAndClickingCopiesIt() async throws {
    let board = NSPasteboard(name: NSPasteboard.Name("terminal-copy-test-\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    let view = PaddedTerminalView(frame: NSRect(x: 0, y: 0, width: 900, height: 400))
    window.contentView = view
    // The font of the Claude pane. The captured rows need 90 columns, or SwiftTerm wraps them.
    view.terminal.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    // The service answers after the overlay has read the screen, so the test holds the answer until then.
    var deliver: (@MainActor @Sendable (BlockSources) -> Void)?
    view.showCopyButtons { done in deliver = done }
    let overlay = try #require(view.copyOverlay)
    overlay.pasteboard = board
    let terminal = view.terminal
    let rowCount = terminal.terminalDimensions.rows
    terminal.feed(text: claudeRows.joined(separator: "\r\n"))
    for _ in 0..<200 where !terminal.visibleRowsText(0..<rowCount).contains(where: { $0.contains("indented line") }) {
      try? await Task.sleep(for: .milliseconds(10))
    }
    let cellHeight = terminal.getOptimalFrameSize().height / CGFloat(rowCount)
    // The terminal is not flipped, and SwiftTerm draws row 0 at the top of its bounds.
    func onRow(_ row: CGFloat) -> NSPoint {
      terminal.convert(NSPoint(x: 50, y: terminal.bounds.height - row * cellHeight), to: nil)
    }
    func event(_ type: NSEvent.EventType, onRow row: CGFloat) throws -> NSEvent {
      if type == .mouseMoved {
        return try #require(
          NSEvent.mouseEvent(
            with: type, location: onRow(row), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
      }
      return try #require(
        NSEvent.enterExitEvent(
          with: type, location: onRow(row), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
          context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
    }

    overlay.mouseEntered(with: try event(.mouseEntered, onRow: 10.5))
    try #require(deliver != nil)
    deliver?(BlockSources(messages: [markdown]))

    let button = overlay.button
    #expect(!button.isHidden)
    let quoteTop = terminal.convert(NSPoint(x: 0, y: terminal.bounds.height - 9 * cellHeight), to: view).y
    #expect(abs(button.frame.maxY - quoteTop) < 0.5)
    #expect(button.frame.maxX <= terminal.convert(terminal.bounds, to: view).maxX)

    button.performClick(nil)

    let quote =
      "First paragraph of the quote with **bold** and `code` and a [link](https://example.com/x) in it, long enough to wrap around the terminal edge.\n\nSecond paragraph."
    #expect(board.string(forType: .string) == MarkdownCopy.plainText(quote))
    #expect(board.string(forType: .html) == MarkdownCopy.html(quote))
    #expect(button.title == "Copied")

    overlay.mouseMoved(with: try event(.mouseMoved, onRow: 7.5))
    #expect(button.isHidden)
    overlay.mouseMoved(with: try event(.mouseMoved, onRow: 10.5))
    #expect(!button.isHidden)

    // A code block copies its exact text without rich text.
    overlay.mouseMoved(with: try event(.mouseMoved, onRow: 14.5))
    #expect(!button.isHidden)
    button.performClick(nil)
    #expect(board.string(forType: .string) == "plain block\n  indented line")
    #expect(board.string(forType: .html) == nil)

    overlay.mouseExited(with: try event(.mouseExited, onRow: 10.5))
    #expect(button.isHidden)
    view.showCopyButtons(nil)
  }

  @Test func showingTheButtonsAgainKeepsTheRunningOverlay() throws {
    let view = PaddedTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    view.showCopyButtons { done in done(BlockSources(messages: [])) }
    let first = try #require(view.copyOverlay)

    view.showCopyButtons { done in done(BlockSources(messages: ["other"])) }

    #expect(view.copyOverlay === first)
    #expect(view.subviews.filter { $0 is NSButton }.count == 1)
    view.showCopyButtons(nil)
  }

  @Test func theButtonTakesClicksOverTheTerminal() throws {
    let view = PaddedTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    view.showCopyButtons { done in done(BlockSources(messages: [])) }
    let button = try #require(view.copyOverlay?.button)
    button.isHidden = false
    button.frame = NSRect(x: 300, y: 150, width: 30, height: 20)

    #expect(view.hitTest(NSPoint(x: button.frame.midX, y: button.frame.midY)) === button)

    view.showCopyButtons(nil)
    #expect(button.superview == nil)
  }

  @Test func theButtonSitsOnTheBlocksFirstRowAtTheRightEdge() {
    #expect(
      TerminalCopyOverlay.topRight(row: 3, cellHeight: 15, size: NSSize(width: 600, height: 310))
        == NSPoint(x: 596, y: 265))
  }

  @Test func rowsCountDownFromTheTopOfTheTerminal() {
    #expect(TerminalCopyOverlay.row(at: 310 - 3.5 * 15, cellHeight: 15, height: 310) == 3)
    #expect(TerminalCopyOverlay.row(at: 309, cellHeight: 15, height: 310) == 0)
  }
}
