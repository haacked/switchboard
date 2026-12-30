import AppKit
import SwiftTerm
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

private let chart = "graph LR\n  X --> Y"
private let reply = "Flow:\n\n```mermaid\n\(chart)\n```\n\nFinished."

/// The chart's block is rows 2 to 4, with a blank row on each side.
private let chartRows = ["\u{23FA} Flow:", "", "  mermaid", "  graph LR", "    X --> Y", "", "  Finished."]

/// The chart after Claude added a section below a blank line. Its first lines are the whole old chart.
private let longerChart = chart + "\n\n  Y --> Z"
private let longerReply = "Flow:\n\n```mermaid\n\(longerChart)\n```\n\nFinished."
private let longerRows = Array(chartRows.dropLast()) + ["    Y --> Z", "", "  Finished."]

private let clearScreen = "\u{1B}[2J\u{1B}[H"

private let inverse = "\u{1B}[7m"
/// tmux's default `mode-style`, which sbd's tmux keeps.
private let modeStyle = "\u{1B}[30;43m"
private let plain = "\u{1B}[0m"

/// `chartRows` with `label`, `first` and `second` as the rows of the chart's block.
private func chartRows(label: String = "mermaid", first: String = "graph LR", second: String = "X --> Y") -> [String] {
  ["\u{23FA} Flow:", "", "  \(label)", "  \(first)", "    \(second)", "", "  Finished."]
}

extension HoveredPane {
  /// Replaces the screen, and refreshes the overlay once `last` shows. Only a process's output wakes the overlay by
  /// itself.
  fileprivate func show(_ rows: [String], last: String) async {
    view.terminal.feed(text: clearScreen + rows.joined(separator: "\r\n"))
    let count = view.terminal.terminalDimensions.rows
    await settle { view.terminal.visibleRowsText(0..<count).contains { $0.contains(last) } }
    await refresh()
  }

  /// Waits until a refresh has run and its answer had time to arrive.
  fileprivate func refresh() async {
    view.copyOverlay?.scheduleRefresh()
    try? await Task.sleep(for: .milliseconds(200))
  }

  fileprivate var drawings: [InlineDiagramView] { view.copyOverlay?.inlineViews ?? [] }

  /// The top and bottom of the drawing in the pane's coordinates, or nil without exactly one drawing.
  fileprivate var drawnRows: (top: CGFloat, bottom: CGFloat)? {
    guard drawings.count == 1, let drawing = drawings.first else { return nil }
    let frame = view.convert(drawing.bounds, from: drawing)
    return (frame.maxY, frame.minY)
  }

  /// Whether the one drawing covers the chart's rows and half of the blank row on each side, with the chart's label on
  /// row `label`.
  fileprivate func drawsChart(label: CGFloat) -> Bool {
    guard let drawnRows else { return false }
    return abs(drawnRows.top - top(ofRow: label - 0.5)) < 1 && abs(drawnRows.bottom - top(ofRow: label + 3.5)) < 1
  }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct InlineDiagramTests {
  /// A pane that shows `rows`, after one refresh. The pointer is outside it.
  private func showPane(
    _ diagrams: FakeDiagrams, rows: [String] = chartRows, messages: [String] = [reply]
  ) async -> HoveredPane {
    let pane = await HoveredPane(rows: rows, last: "Finished.", diagrams: diagrams) { done in
      done(BlockSources(messages: messages))
    }
    await pane.refresh()
    return pane
  }

  /// A pane that shows the drawn chart. The pointer is outside it.
  private func drawnPane(_ diagrams: FakeDiagrams) async throws -> HoveredPane {
    let pane = await showPane(diagrams)
    await settle { !pane.drawings.isEmpty }
    try #require(pane.drawsChart(label: 2))
    return pane
  }

  private let small = NSSize(width: 100, height: 30)

  // MARK: - Which blocks draw

  @Test func aDiagramDrawsOverItsRowsWithoutAPointer() async throws {
    let diagrams = FakeDiagrams(size: small)
    let pane = try await drawnPane(diagrams)
    defer { pane.view.showCopyButtons(nil) }

    #expect(diagrams.requests.map(\.source) == [chart])
    #expect(pane.drawings.first?.accessibilityLabel()?.contains(chart) == true)
  }

  /// The first diagram has a cut row. The second one shows that the pane draws.
  @Test func aDiagramWithACutRowStaysTextWithoutASourceButton() async throws {
    let long = "graph TD\n  A[Start here] --> B{Is it a long label that the pane cuts?}"
    let rows = ["  mermaid", "  graph TD", "    A[Start here] --> B{Is it a long…", ""] + chartRows
    let diagrams = FakeDiagrams(size: small)
    let pane = await showPane(diagrams, rows: rows, messages: ["```mermaid\n\(long)\n```\n\n" + reply])
    defer { pane.view.showCopyButtons(nil) }
    let overlay = try #require(pane.view.copyOverlay)

    await settle { pane.drawsChart(label: 6) }

    #expect(pane.drawsChart(label: 6))
    #expect(diagrams.requests.map(\.source) == [chart])
    overlay.mouseEntered(with: try pane.event(.mouseEntered, onRow: 1.5))
    #expect(!overlay.diagramButton.isHidden)
    #expect(overlay.sourceButton.isHidden)
  }

  nonisolated private static let sizes: [(width: Double, rows: Double, draws: Bool)] = [
    (100, 2, true), (100, 5.5, true), (1200, 2, true), (100, 12, false), (3000, 2, false),
  ]

  /// The chart has room for four rows of height and the pane's width. The sizes stay clear of the smallest scale,
  /// because the drawing can have a margin.
  @Test(arguments: sizes)
  func aDiagramThatWouldBeTooSmallToReadStaysText(_ size: (width: Double, rows: Double, draws: Bool)) async {
    let diagrams = FakeDiagrams(size: nil)
    diagrams.holds = true
    let pane = await showPane(diagrams)
    defer { pane.view.showCopyButtons(nil) }
    diagrams.size = NSSize(width: size.width, height: size.rows * pane.cellHeight)
    diagrams.holds = false

    await settle { diagrams.answered > 0 }
    await pane.refresh()

    #expect(diagrams.answered == 1)
    #expect(pane.drawings.count == (size.draws ? 1 : 0))
  }

  @Test func aDiagramThatFailsToRenderIsNotAskedForOnEachRedraw() async {
    let diagrams = FakeDiagrams(size: nil)
    let pane = await showPane(diagrams)
    defer { pane.view.showCopyButtons(nil) }
    await settle { diagrams.answered > 0 }

    for tick in 1...3 { await pane.show(chartRows + ["", "  Tick \(tick)"], last: "Tick \(tick)") }

    #expect(diagrams.requests.count == 1)
    #expect(pane.drawings.isEmpty)
  }

  @Test func aDiagramWhoseFirstRenderFailsDrawsOnALaterTry() async throws {
    let diagrams = FakeDiagrams(size: nil)
    diagrams.holds = true
    let pane = await showPane(diagrams)
    defer { pane.view.showCopyButtons(nil) }
    let overlay = try #require(pane.view.copyOverlay)
    overlay.drawingRetryDelays = [.milliseconds(300)]
    diagrams.holds = false
    await settle { diagrams.answered == 1 }
    #expect(pane.drawings.isEmpty)

    diagrams.size = small
    await settle { !pane.drawings.isEmpty }

    #expect(pane.drawsChart(label: 2))
  }

  /// A render that times out ends the web view's process, so a diagram that never renders gets one more try.
  @Test func aDiagramThatNeverRendersIsTriedOnceMore() async throws {
    let diagrams = FakeDiagrams(size: nil)
    diagrams.holds = true
    let pane = await showPane(diagrams)
    defer { pane.view.showCopyButtons(nil) }
    let overlay = try #require(pane.view.copyOverlay)
    #expect(overlay.drawingRetryDelays == [.seconds(10)])
    overlay.drawingRetryDelays = overlay.drawingRetryDelays.map { _ in .milliseconds(10) }
    diagrams.holds = false
    await settle { diagrams.answered == 2 }

    for tick in 1...2 { await pane.show(chartRows + ["", "  Tick \(tick)"], last: "Tick \(tick)") }

    #expect(diagrams.requests.count == 2)
    #expect(pane.drawings.isEmpty)
  }

  // MARK: - Rows that changed since the last refresh

  /// Text that a test feeds does not call the terminal's output handler, so no refresh has read the new rows.
  private func feed(_ pane: HoveredPane, _ rows: [String], last: String) async {
    pane.view.terminal.feed(text: clearScreen + rows.joined(separator: "\r\n"))
    let count = pane.view.terminal.terminalDimensions.rows
    await settle { pane.view.terminal.visibleRowsText(0..<count).contains { $0.contains(last) } }
  }

  @Test(arguments: [false, true])
  func aRenderThatEndsPlacesItsDrawingOverTheRowsOnScreen(blockStays: Bool) async {
    let diagrams = FakeDiagrams(size: small)
    diagrams.holds = true
    let pane = await showPane(diagrams)
    defer { pane.view.showCopyButtons(nil) }
    await settle { !diagrams.requests.isEmpty }

    let rows = blockStays ? ["  One."] + chartRows + ["", "  Two."] : ["  Another reply."]
    await feed(pane, rows, last: blockStays ? "Two." : "Another")
    diagrams.holds = false
    await settle { diagrams.answered == 1 }
    // The render's own callback runs after the answer.
    try? await Task.sleep(for: .milliseconds(50))

    if blockStays { #expect(pane.drawsChart(label: 3)) } else { #expect(pane.drawings.isEmpty) }
  }

  /// The chart's image is ready, so no render ends after the read and refreshes the overlay.
  @Test(arguments: [false, true])
  func aTranscriptReadThatEndsMatchesTheRowsOnScreen(blockStays: Bool) async throws {
    let reads = Counter()
    var answer: (@MainActor @Sendable (BlockSources?) -> Void)?
    let pane = await HoveredPane(rows: chartRows, last: "Finished.", diagrams: FakeDiagrams(size: small)) { done in
      if reads.increment() == 1 { done(BlockSources(messages: [reply])) } else { answer = done }
    }
    defer { pane.view.showCopyButtons(nil) }
    await pane.refresh()
    await settle { !pane.drawings.isEmpty }
    try #require(pane.drawsChart(label: 2))
    let overlay = try #require(pane.view.copyOverlay)
    overlay.feed.fetchInterval = .milliseconds(20)
    overlay.transcriptKey = "first"
    overlay.transcriptKey = "next"
    await settle { answer != nil }
    let done = try #require(answer)

    let rows = blockStays ? ["  One."] + chartRows + ["", "  Two."] : ["  Another reply."]
    await feed(pane, rows, last: blockStays ? "Two." : "Another")
    done(BlockSources(messages: ["```\nnewer\n```", reply]))

    if blockStays { #expect(pane.drawsChart(label: 3)) } else { #expect(pane.drawings.isEmpty) }
  }

  // MARK: - A selection that another program draws

  /// tmux draws its copy-mode selection through the cells' attributes, and SwiftTerm has no selection then.
  nonisolated private static let selections: [(name: String, rows: [String], draws: Bool)] = [
    ("no selection", chartRows, true),
    ("inverse cells on a row of the block", chartRows(second: "\(inverse)X --> Y\(plain)"), false),
    ("tmux's mode style on a row of the block", chartRows(first: "\(modeStyle)graph LR\(plain)"), false),
    (
      "inverse cells on the blank row above, which the drawing reaches",
      [chartRows[0], "\(inverse)   \(plain)"] + chartRows.dropFirst(2), false
    ),
    (
      "inverse cells on the blank row below", chartRows.dropLast(2) + ["\(inverse)   \(plain)", chartRows[6]], false
    ),
    ("tmux's mode style on the label row", chartRows(label: "\(modeStyle)mermaid\(plain)"), false),
    (
      "highlighted cells on the rows around the block",
      ["\u{23FA} \(modeStyle)Flow:\(plain)"] + chartRows.dropFirst().dropLast() + ["  \(inverse)Finished.\(plain)"],
      true
    ),
  ]

  @Test(arguments: selections)
  func aDrawingNeverCoversARowWithHighlightedCells(
    _ selection: (name: String, rows: [String], draws: Bool)
  ) async throws {
    let pane = try await drawnPane(FakeDiagrams(size: small))
    defer { pane.view.showCopyButtons(nil) }

    await pane.show(selection.rows, last: "Finished.")
    await settle { pane.drawsChart(label: 2) == selection.draws }
    #expect(pane.drawsChart(label: 2) == selection.draws)

    // The drawing comes back when the selection ends.
    await pane.show(chartRows, last: "Finished.")
    await settle { !pane.drawings.isEmpty }
    #expect(pane.drawsChart(label: 2))
  }

  @Test func aRenderThatEndsAfterItsBlockLeftTheScreenDrawsNothing() async {
    let diagrams = FakeDiagrams(size: small)
    diagrams.holds = true
    let pane = await showPane(diagrams)
    defer { pane.view.showCopyButtons(nil) }
    await settle { !diagrams.requests.isEmpty }
    #expect(diagrams.requests.count == 1)

    await pane.show(["  Another reply."], last: "Another")
    diagrams.holds = false
    await settle { diagrams.answered == 1 }
    await pane.refresh()

    #expect(diagrams.answered == 1)
    #expect(pane.drawings.isEmpty)
  }

  // MARK: - Dialogs

  /// A command that holds the chart's lines, with the parts of a permission dialog that can be on screen around it.
  /// The rows around the chart are the text that `commandReply` has around its fence.
  nonisolated private static let command = [
    "  echo start", "", "  mermaid", "  graph LR", "    X --> Y", "", "  echo done",
  ]
  nonisolated private static let commandReply = "echo start\n\n```mermaid\n\(chart)\n```\n\necho done"
  nonisolated private static let rule = String(repeating: "\u{254C}", count: 90)
  nonisolated private static let dialogs: [(rows: [String], last: String)] = [
    ([rule] + command + [rule, "  Do you want to proceed?", "", "  Esc to cancel"], "Esc to cancel"),
    ([rule] + command, "echo done"),
    (command + ["", "  Esc to cancel"], "Esc to cancel"),
  ]

  /// A drawing would hide a comment line of the source, which a shell can still run.
  @Test(arguments: dialogs)
  func aDrawingNeverCoversTheCommandOfADialog(_ dialog: (rows: [String], last: String)) async throws {
    let pane = await showPane(FakeDiagrams(size: small), messages: [Self.commandReply, reply])
    defer { pane.view.showCopyButtons(nil) }
    await settle { !pane.drawings.isEmpty }
    try #require(pane.drawsChart(label: 2))

    await pane.show(dialog.rows, last: dialog.last)
    #expect(pane.drawings.isEmpty)

    // The same rows outside a dialog draw.
    await pane.show(Self.command + ["", "  After."], last: "After.")
    await settle { !pane.drawings.isEmpty }
    #expect(pane.drawsChart(label: 2))
  }

  @Test func theEndOfADialogDrawsNothingOverNewRows() async throws {
    let pane = try await drawnPane(FakeDiagrams(size: small))
    defer { pane.view.showCopyButtons(nil) }
    let overlay = try #require(pane.view.copyOverlay)
    overlay.showsDialog = true

    await feed(pane, ["  Another reply."], last: "Another")
    overlay.showsDialog = false

    #expect(pane.drawings.isEmpty)
  }

  /// The rows show no part of the dialog, as when the user scrolls through a command that is taller than the pane.
  @Test func nothingDrawsWhileTheSessionWaitsOnADialog() async throws {
    let pane = try await drawnPane(FakeDiagrams(size: small))
    defer { pane.view.showCopyButtons(nil) }
    let overlay = try #require(pane.view.copyOverlay)
    overlay.mouseEntered(with: try pane.event(.mouseEntered, onRow: 3.5))

    overlay.showsDialog = true
    #expect(pane.drawings.isEmpty)
    #expect(overlay.sourceButton.isHidden)

    overlay.showsDialog = false
    #expect(pane.drawsChart(label: 2))
  }

  @Test func aSessionShowsADialogForAPromptOrACardThatHasOne() throws {
    var prompt = needsItem("a")
    prompt.cards = []
    prompt.openPrompt = false
    #expect(!SessionView.waitsOnDialog(prompt))
    prompt.openPrompt = true
    #expect(SessionView.waitsOnDialog(prompt))

    var card = try needsItem("b", waitingOn: .permission)
    card.openPrompt = false
    #expect(SessionView.waitsOnDialog(card))
  }

  // MARK: - Output

  /// A real process writes the rows, because text that a test feeds does not call the terminal's output handler.
  @Test func aDrawingFollowsAProcessesOutputAfterThePointerLeft() async throws {
    let folder = URL(fileURLWithPath: try tempFolder())
    defer { try? FileManager.default.removeItem(at: folder) }
    let screens = [chartRows, ["  One.", "  Two."] + chartRows, Array(chartRows.dropFirst(3))]
    let files = try screens.enumerated().map { index, rows in
      let file = folder.appendingPathComponent("\(index)")
      try Data((clearScreen + rows.joined(separator: "\n")).utf8).write(to: file)
      return file.path
    }
    let pane = await HoveredPane(rows: ["Starting."], last: "Starting.", diagrams: FakeDiagrams(size: small)) { done in
      done(BlockSources(messages: [reply]))
    }
    defer { pane.view.showCopyButtons(nil) }
    let overlay = try #require(pane.view.copyOverlay)
    let terminal = pane.view.terminal
    defer { terminal.terminate() }

    // The shell shows the next screen after each line of input.
    let script = #"stty -echo; for file; do cat "$file"; read -r _; done"#
    terminal.startProcess(executable: "/bin/sh", args: ["-c", script, "sh"] + files, environment: nil)
    await settle { pane.drawsChart(label: 2) }
    #expect(pane.drawsChart(label: 2))

    overlay.mouseEntered(with: try pane.event(.mouseEntered, onRow: 3.5))
    overlay.mouseExited(with: try pane.event(.mouseExited, onRow: 3.5))
    #expect(pane.drawsChart(label: 2))
    terminal.send(txt: "\n")
    await settle { pane.drawsChart(label: 4) }
    #expect(pane.drawsChart(label: 4))

    // The label row is above the screen.
    terminal.send(txt: "\n")
    await settle { pane.drawings.isEmpty }
    #expect(pane.drawings.isEmpty)
  }

  // MARK: - Transcript reads

  @Test func aScreenWithoutAMermaidRowReadsNoTranscriptWithoutAPointer() async {
    let reads = Counter()
    let pane = await HoveredPane(rows: ["  Finished."], last: "Finished.") { done in
      reads.increment()
      done(BlockSources(messages: [reply]))
    }
    defer { pane.view.showCopyButtons(nil) }

    for tick in 1...3 { await pane.show(["  Tick \(tick)"], last: "Tick \(tick)") }

    #expect(reads.value == 0)
  }

  /// The transcript gets the reply after the screen shows it. Other rows change all the time while Claude works.
  @Test func aDiagramThatTheTranscriptLacksIsReadAgainLaterAndNotOnEachRedraw() async {
    let reads = Counter()
    let diagrams = FakeDiagrams(size: small)
    let pane = await HoveredPane(rows: chartRows, last: "Finished.", diagrams: diagrams) { done in
      done(BlockSources(messages: reads.increment() == 1 ? [] : [reply]))
    }
    defer { pane.view.showCopyButtons(nil) }

    let start = ContinuousClock.now
    for tick in 1...4 { await pane.show(chartRows + ["", "  Tick \(tick)"], last: "Tick \(tick)") }
    // The second read comes two seconds after the first. A loaded machine can take longer than that for the redraws.
    if ContinuousClock.now - start < .seconds(1.5) { #expect(reads.value == 1) }

    for _ in 0..<3 { await settle { !pane.drawings.isEmpty } }
    #expect(pane.drawsChart(label: 2))
    for tick in 5...7 { await pane.show(chartRows + ["", "  Tick \(tick)"], last: "Tick \(tick)") }
    #expect(reads.value == 2)
  }

  /// A pane whose chart draws after one read. Read `replyRead` is the first that gives the longer chart.
  private func readPane(_ reads: Counter, replyRead: Int) async throws -> HoveredPane {
    let pane = await HoveredPane(rows: chartRows, last: "Finished.", diagrams: FakeDiagrams(size: small)) { done in
      done(BlockSources(messages: [reads.increment() < replyRead ? reply : longerReply]))
    }
    await pane.refresh()
    await settle { !pane.drawings.isEmpty }
    try #require(pane.drawsChart(label: 2))
    try #require(reads.value == 1)
    pane.view.copyOverlay?.feed.fetchInterval = .milliseconds(50)
    pane.view.copyOverlay?.transcriptKey = "first"
    return pane
  }

  private func drawsLongerChart(_ pane: HoveredPane) -> Bool {
    pane.drawings.count == 1 && pane.drawings[0].accessibilityLabel()?.contains(longerChart) == true
  }

  /// The old chart matches the longer one's first rows, and the row below it is not the old reply's text. The first
  /// reads can come before the transcript has the longer chart.
  @Test(arguments: [2, 3])
  func aLongerDiagramShowsItsSourceUntilTheTranscriptHasIt(replyRead: Int) async throws {
    let reads = Counter()
    let pane = try await readPane(reads, replyRead: replyRead)
    defer { pane.view.showCopyButtons(nil) }
    let feed = try #require(pane.view.copyOverlay).feed
    feed.settleInterval = .milliseconds(20)
    feed.unknownFetchIntervals = Array(repeating: .milliseconds(20), count: 4)

    await pane.show(longerRows, last: "Y --> Z")
    #expect(!pane.drawsChart(label: 2))

    await settle { drawsLongerChart(pane) }
    #expect(drawsLongerChart(pane))
    #expect(reads.value == replyRead)
    // The chart is known, so no read follows.
    await pane.refresh()
    #expect(reads.value == replyRead)
  }

  /// The pointer is outside the pane, and the transcript never gets the longer chart.
  @Test func readsForADiagramOutOfItsPlaceStopWhileNoRowChanges() async throws {
    let reads = Counter()
    let pane = try await readPane(reads, replyRead: .max)
    defer { pane.view.showCopyButtons(nil) }
    let feed = try #require(pane.view.copyOverlay).feed
    feed.settleInterval = .milliseconds(20)
    feed.unknownFetchIntervals = Array(repeating: .milliseconds(20), count: 3)

    await pane.show(longerRows, last: "Y --> Z")
    await settle { reads.value == 4 }
    for _ in 0..<3 { await pane.refresh() }

    #expect(reads.value == 4)
    #expect(pane.drawings.isEmpty)
  }

  @Test func theFirstTranscriptKeyCausesNoRead() async throws {
    let reads = Counter()
    let pane = try await readPane(reads, replyRead: 2)
    defer { pane.view.showCopyButtons(nil) }

    try await Task.sleep(for: .milliseconds(300))
    #expect(reads.value == 1)
  }

  @Test func aTranscriptChangeCausesAReadOnceAMermaidBlockShows() async throws {
    let reads = Counter()
    let pane = try await readPane(reads, replyRead: 2)
    defer { pane.view.showCopyButtons(nil) }
    let overlay = try #require(pane.view.copyOverlay)
    await pane.show(["  Another reply."], last: "Another")

    overlay.transcriptKey = "next"
    await pane.refresh()
    #expect(reads.value == 1)

    await pane.show(longerRows, last: "Y --> Z")
    await settle { drawsLongerChart(pane) }
    #expect(drawsLongerChart(pane))
  }

  @Test func readsForAnUnknownDiagramStopAndATranscriptChangeStartsThemAgain() async throws {
    let reads = Counter()
    var messages: [String] = []
    let pane = await HoveredPane(rows: ["Starting."], last: "Starting.", diagrams: FakeDiagrams(size: small)) { done in
      reads.increment()
      done(BlockSources(messages: messages))
    }
    defer { pane.view.showCopyButtons(nil) }
    let overlay = try #require(pane.view.copyOverlay)
    overlay.feed.fetchInterval = .milliseconds(20)
    overlay.feed.settleInterval = .milliseconds(20)
    overlay.feed.unknownFetchIntervals = Array(repeating: .milliseconds(20), count: 3)
    overlay.transcriptKey = "first"

    await pane.show(chartRows, last: "Finished.")
    await settle { reads.value == 3 }
    await pane.refresh()
    #expect(reads.value == 3)
    #expect(pane.drawings.isEmpty)

    messages = [reply]
    overlay.transcriptKey = "next"
    await settle { !pane.drawings.isEmpty }
    #expect(pane.drawsChart(label: 2))
  }

  // MARK: - The source

  @Test func theSourceButtonSwitchesBetweenTheDrawingAndItsText() async throws {
    let pane = try await drawnPane(FakeDiagrams(size: small))
    defer { pane.view.showCopyButtons(nil) }
    let overlay = try #require(pane.view.copyOverlay)
    let source = overlay.sourceButton
    #expect(source.isHidden)

    overlay.mouseEntered(with: try pane.event(.mouseEntered, onRow: 3.5))
    #expect(!source.isHidden && !overlay.diagramButton.isHidden && !overlay.button.isHidden)
    #expect(source.title == "Source")
    #expect(source.frame.maxX < overlay.diagramButton.frame.minX)

    source.performClick(nil)
    await settle { pane.drawings.isEmpty }
    #expect(source.title == "Draw")
    overlay.mouseExited(with: try pane.event(.mouseExited, onRow: 3.5))
    await pane.show(["  More."] + chartRows, last: "Finished.")
    #expect(pane.drawings.isEmpty)

    overlay.mouseEntered(with: try pane.event(.mouseEntered, onRow: 4.5))
    #expect(source.title == "Draw")
    source.performClick(nil)
    await settle { !pane.drawings.isEmpty }
    #expect(pane.drawsChart(label: 3))
    #expect(source.title == "Source")
  }

  @Test func theDrawButtonDrawsNothingOverNewRows() async throws {
    let pane = try await drawnPane(FakeDiagrams(size: small))
    defer { pane.view.showCopyButtons(nil) }
    let overlay = try #require(pane.view.copyOverlay)
    overlay.mouseEntered(with: try pane.event(.mouseEntered, onRow: 3.5))
    overlay.sourceButton.performClick(nil)
    await settle { pane.drawings.isEmpty }

    await feed(pane, ["  Another reply."], last: "Another")
    overlay.sourceButton.performClick(nil)

    #expect(pane.drawings.isEmpty)
  }

  @Test func theSourceButtonLeavesOtherDrawingsAlone() async throws {
    let otherChart = "graph TD\n  P --> Q"
    let rows = chartRows + ["", "  mermaid", "  graph TD", "    P --> Q", "", "  Ended."]
    let pane = await showPane(
      FakeDiagrams(size: small), rows: rows, messages: [reply + "\n\n```mermaid\n\(otherChart)\n```\n\nEnded."])
    defer { pane.view.showCopyButtons(nil) }
    let overlay = try #require(pane.view.copyOverlay)
    await settle { pane.drawings.count == 2 }
    try #require(pane.drawings.count == 2)

    overlay.mouseEntered(with: try pane.event(.mouseEntered, onRow: 3.5))
    overlay.sourceButton.performClick(nil)
    await settle { pane.drawings.count == 1 }

    #expect(pane.drawings.count == 1)
    #expect(pane.drawings.first?.accessibilityLabel()?.contains(otherChart) == true)
  }

  @Test func aDrawingLeavesClicksToTheTerminalAndTheButtonsOnTop() async throws {
    let pane = try await drawnPane(FakeDiagrams(size: small))
    defer { pane.view.showCopyButtons(nil) }
    let overlay = try #require(pane.view.copyOverlay)
    let drawing = try #require(pane.drawings.first)
    overlay.mouseEntered(with: try pane.event(.mouseEntered, onRow: 3.5))
    let frame = pane.view.convert(drawing.bounds, from: drawing)

    #expect(pane.view.hitTest(NSPoint(x: frame.midX, y: frame.midY)) === pane.view.terminal)
    func layer(of view: NSView) -> Int? { pane.view.subviews.firstIndex { view.isDescendant(of: $0) } }
    let back = try #require(layer(of: drawing))
    for button in [overlay.sourceButton, overlay.diagramButton, overlay.button] {
      let front = try #require(layer(of: button))
      #expect(front > back)
    }
  }

  @Test func aDragShowsTheTextUntilTheButtonIsUp() async throws {
    _ = NSApplication.shared
    let pane = try await drawnPane(FakeDiagrams(size: small))
    defer { pane.view.showCopyButtons(nil) }
    let overlay = try #require(pane.view.copyOverlay)
    overlay.mouseEntered(with: try pane.event(.mouseEntered, onRow: 3.5))

    // AppKit runs the overlay's monitor for an event that the app sends itself.
    NSApp.sendEvent(try pane.event(.leftMouseDragged, onRow: 3.5))
    await pane.refresh()
    #expect(pane.drawings.isEmpty)

    NSApp.sendEvent(try pane.event(.leftMouseUp, onRow: 3.5))
    await settle { !pane.drawings.isEmpty }
    #expect(pane.drawsChart(label: 2))
  }

  @Test func aSelectionShowsTheTextUntilItEnds() async throws {
    let pane = try await drawnPane(FakeDiagrams(size: small))
    defer { pane.view.showCopyButtons(nil) }

    // Neither change comes with output or a drag.
    pane.view.terminal.selectAll()
    await settle { pane.drawings.isEmpty }
    #expect(pane.drawings.isEmpty)

    pane.view.terminal.selectNone()
    await settle { !pane.drawings.isEmpty }
    #expect(pane.drawsChart(label: 2))
  }

  // MARK: - Appearance and stop

  @Test func anAppearanceChangeDrawsAgain() async throws {
    let diagrams = FakeDiagrams(size: small)
    let pane = try await drawnPane(diagrams)
    defer { pane.view.showCopyButtons(nil) }
    // The test can run on a Mac in either appearance.
    let dark = try #require(diagrams.requests.first).dark

    pane.view.appearance = NSAppearance(named: dark ? .aqua : .darkAqua)
    await settle { diagrams.requests.count > 1 }
    await pane.refresh()

    #expect(diagrams.requests.map(\.dark) == [dark, !dark])
    #expect(pane.drawsChart(label: 2))
  }

  @Test func stoppingTheOverlayRemovesItsDrawings() async throws {
    let pane = try await drawnPane(FakeDiagrams(size: small))
    let drawing = try #require(pane.drawings.first)

    pane.view.showCopyButtons(nil)

    #expect(!drawing.isDescendant(of: pane.view))
  }
}
