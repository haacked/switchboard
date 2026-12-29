import AppKit
import SwiftTerm
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

private let chart = "graph LR\n  X --> Y"
private let reply = "Flow:\n\n```mermaid\n\(chart)\n```\n\nFinished."

/// The chart's block is rows 2 to 4, with a blank row on each side.
private let chartRows = ["\u{23FA} Flow:", "", "  mermaid", "  graph LR", "    X --> Y", "", "  Finished."]

private let clearScreen = "\u{1B}[2J\u{1B}[H"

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

  @Test func aDiagramThatFailsToRenderIsAskedForOnce() async {
    let diagrams = FakeDiagrams(size: nil)
    let pane = await showPane(diagrams)
    defer { pane.view.showCopyButtons(nil) }
    await settle { diagrams.answered > 0 }

    for tick in 1...3 { await pane.show(chartRows + ["", "  Tick \(tick)"], last: "Tick \(tick)") }

    #expect(diagrams.requests.count == 1)
    #expect(pane.drawings.isEmpty)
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
    await pane.refresh()

    #expect(pane.drawings.isEmpty)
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

    pane.view.terminal.selectAll()
    await pane.refresh()
    #expect(pane.drawings.isEmpty)

    pane.view.terminal.selectNone()
    await pane.refresh()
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
