import AppKit
import SwiftTerm
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

private let diagram = """
  flowchart LR
    Editor[Cohort editor<br/>people list]:::y --> CH[(ClickHouse)]:::g
    classDef y fill:#f9bd2b,stroke:#f9bd2b,color:#000;
  """

/// A fenced block of `diagram` as Claude Code 2.1.339 draws it, with its language row first.
private func block(_ language: String) -> [String] {
  ["⏺ \(language)"] + diagram.split(separator: "\n").map { "  \($0)" }
}

/// A message's first rows as Claude Code draws a fenced Mermaid block, from row 1 down.
private let mermaidRows = [""] + block("mermaid") + ["", "  After."]

@MainActor
@Suite struct TerminalDiagramOverlayTests {
  /// `sources` gives the assistant messages for each transcript read, which `loads` has counted, or nil for a
  /// read that fails.
  private func pane(
    rows: [String] = mermaidRows, loads: Counter = Counter(), sources: @escaping @MainActor (Int) -> [String]?
  ) async throws -> (PaddedTerminalView, [NSView]) {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    let view = PaddedTerminalView(frame: NSRect(x: 0, y: 0, width: 900, height: 400))
    window.contentView = view
    view.terminal.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    view.showBlockOverlays { done in
      loads.increment()
      done(sources(loads.value).map(BlockSources.init(messages:)))
    }
    let terminal = view.terminal
    let rowCount = terminal.terminalDimensions.rows
    terminal.feed(text: rows.joined(separator: "\r\n"))
    for _ in 0..<200 where !terminal.visibleRowsText(0..<rowCount).contains(where: { $0.contains("After.") }) {
      try await Task.sleep(for: .milliseconds(10))
    }
    // Only output from the pane's process calls the output handler. A feed does not call it, so a resize reads
    // the screen instead.
    view.resizeSubviews(withOldSize: view.bounds.size)
    for _ in 0..<300 where !view.subviews.contains(where: { $0 is TerminalDiagramCover }) {
      try await Task.sleep(for: .milliseconds(10))
    }
    return (view, view.subviews.filter { $0 is TerminalDiagramCover })
  }

  private func pane(
    sources: [String], rows: [String] = mermaidRows, loads: Counter = Counter()
  ) async throws -> (PaddedTerminalView, [NSView]) {
    try await pane(rows: rows, loads: loads) { _ in sources }
  }

  private func covers(in view: PaddedTerminalView) -> [TerminalDiagramCover] {
    view.subviews.compactMap { $0 as? TerminalDiagramCover }
  }

  /// Waits until `done` holds, for at most `seconds`.
  private func wait(seconds: Double = 3, until done: () -> Bool) async throws {
    for _ in 0..<Int(seconds * 100) where !done() { try await Task.sleep(for: .milliseconds(10)) }
  }

  @Test func coversAMermaidBlockAndItsLanguageRowUnderTheCopyButton() async throws {
    let (view, covers) = try await pane(sources: ["```mermaid\n\(diagram)\n```"])
    defer { view.showBlockOverlays(nil) }
    let cover = try #require(covers.first)
    let terminal = view.terminal
    let cellHeight = terminal.getOptimalFrameSize().height / CGFloat(terminal.terminalDimensions.rows)
    let top = terminal.convert(NSPoint(x: 0, y: terminal.bounds.height - 1 * cellHeight), to: view).y
    let bottom = terminal.convert(NSPoint(x: 0, y: terminal.bounds.height - 5 * cellHeight), to: view).y

    #expect(covers.count == 1)
    #expect(abs(cover.frame.maxY - top) < 0.5)
    #expect(abs(cover.frame.minY - bottom) < 0.5)
    let button = try #require(view.copyOverlay?.button)
    #expect(view.subviews.firstIndex(of: button)! > view.subviews.firstIndex(of: cover)!)
  }

  /// Claude Code 2.1.322 drew no language row.
  @Test func coversAMermaidBlockThatHasNoLanguageRowBetweenRowsOfText() async throws {
    let screen = ["  Before.", ""] + diagram.split(separator: "\n").map { "  \($0)" } + ["", "  After."]
    let (view, covers) = try await pane(sources: ["```mermaid\n\(diagram)\n```"], rows: screen)
    defer { view.showBlockOverlays(nil) }

    #expect(covers.count == 1)
  }

  @Test func aBlockThatIsNotADiagramKeepsItsText() async throws {
    let screen = [""] + block("mermaid") + [""] + block("text") + ["", "  After."]
    let sources = ["```mermaid\n\(diagram)\n```\n\n```text\n\(diagram)\n```"]
    let (view, covers) = try await pane(sources: sources, rows: screen)
    defer { view.showBlockOverlays(nil) }
    let cover = try #require(covers.first)
    let terminal = view.terminal
    let cellHeight = terminal.getOptimalFrameSize().height / CGFloat(terminal.terminalDimensions.rows)
    let top = terminal.convert(NSPoint(x: 0, y: terminal.bounds.height - 1 * cellHeight), to: view).y

    // The `text` block matches too, so only its language keeps it uncovered.
    #expect(view.screen?.blocks.count == 2)
    #expect(covers.count == 1)
    #expect(abs(cover.frame.maxY - top) < 0.5)
  }

  @Test func readsTheTranscriptOnlyWhileARowStartsAFlowchart() async throws {
    let withChart = Counter()
    let (chartView, _) = try await pane(sources: ["```mermaid\n\(diagram)\n```"], loads: withChart)
    chartView.showBlockOverlays(nil)
    let withoutChart = Counter()
    let (plainView, covers) = try await pane(
      sources: ["```text\nls -la\n```"], rows: ["", "⏺ text", "  ls -la", "", "  After."], loads: withoutChart)
    defer { plainView.showBlockOverlays(nil) }

    #expect(withChart.value > 0)
    #expect(covers.isEmpty)
    #expect(withoutChart.value == 0)
  }

  @Test func stoppingRemovesTheCovers() async throws {
    let (view, covers) = try await pane(sources: ["```mermaid\n\(diagram)\n```"])
    try #require(!covers.isEmpty)

    view.showBlockOverlays(nil)

    #expect(!view.subviews.contains { $0 is TerminalDiagramCover })
  }

  @Test func aTranscriptThatGetsTheBlockAfterTheScreenSettlesStillCoversIt() async throws {
    let loads = Counter()
    let (view, _) = try await pane(loads: loads) { read in read == 1 ? [] : ["```mermaid\n\(diagram)\n```"] }
    defer { view.showBlockOverlays(nil) }

    try await wait(seconds: 3 * Double(TerminalScreen.fetchInterval.components.seconds)) { !covers(in: view).isEmpty }

    #expect(covers(in: view).count == 1)
    #expect(loads.value >= 2)
  }

  @Test func aTranscriptReadThatFailsKeepsTheCover() async throws {
    let loads = Counter()
    let (view, shown) = try await pane(loads: loads) { read in read == 1 ? ["```mermaid\n\(diagram)\n```"] : nil }
    defer { view.showBlockOverlays(nil) }
    try #require(!shown.isEmpty)

    try await wait(seconds: 3 * Double(TerminalScreen.fetchInterval.components.seconds)) { loads.value >= 2 }
    try await Task.sleep(for: TerminalScreen.refreshDelay * 3)

    #expect(loads.value >= 2)
    #expect(covers(in: view).count == 1)
  }

  @Test func aSettledScreenStopsReadingTheTranscript() async throws {
    let loads = Counter()
    let (view, _) = try await pane(sources: [], loads: loads)
    defer { view.showBlockOverlays(nil) }

    // `pane` has waited for a cover, so a read past the last allowed one would start inside this wait.
    try await Task.sleep(for: TerminalScreen.fetchInterval * TerminalScreen.readsPerScreen)

    #expect(loads.value == TerminalScreen.readsPerScreen)
  }

  @Test func selectingAllUncoversTheBlockAndClearingTheSelectionCoversItAgain() async throws {
    let (view, shown) = try await pane(sources: ["```mermaid\n\(diagram)\n```"])
    defer { view.showBlockOverlays(nil) }
    try #require(!shown.isEmpty)

    view.terminal.selectAll(nil)
    try await wait { covers(in: view).isEmpty }
    #expect(covers(in: view).isEmpty)

    view.terminal.selectNone()
    try await wait { !covers(in: view).isEmpty }
    #expect(covers(in: view).count == 1)
  }

  private func mouse(_ type: NSEvent.EventType, at point: NSPoint, in view: PaddedTerminalView) throws -> NSEvent {
    // The pane's window is gone once `pane` returns, so the event names no window, as the pane then has none.
    try #require(
      NSEvent.mouseEvent(
        with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
        windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
  }

  @Test func aDragThatStartsOnTheTerminalUncoversTheBlockUntilItEnds() async throws {
    let (view, shown) = try await pane(sources: ["```mermaid\n\(diagram)\n```"])
    defer { view.showBlockOverlays(nil) }
    let cover = try #require(shown.first)
    let overlay = try #require(view.diagramOverlay)
    let below = NSPoint(x: cover.frame.midX, y: cover.frame.minY - 30)

    overlay.mouse(try mouse(.leftMouseDown, at: below, in: view))
    overlay.mouse(try mouse(.leftMouseDragged, at: NSPoint(x: cover.frame.midX, y: cover.frame.midY), in: view))
    #expect(covers(in: view).isEmpty)
    // tmux redraws the rows as the selection grows, and each redraw reads the screen.
    view.resizeSubviews(withOldSize: view.bounds.size)
    try await Task.sleep(for: TerminalScreen.refreshDelay * 3)
    #expect(covers(in: view).isEmpty)

    overlay.mouse(try mouse(.leftMouseUp, at: below, in: view))
    try await wait { !covers(in: view).isEmpty }
    #expect(covers(in: view).count == 1)
  }

  @Test func aDragThatStartsOnACoverLeavesItInPlace() async throws {
    let (view, shown) = try await pane(sources: ["```mermaid\n\(diagram)\n```"])
    defer { view.showBlockOverlays(nil) }
    let cover = try #require(shown.first)
    let overlay = try #require(view.diagramOverlay)
    let onCover = NSPoint(x: cover.frame.midX, y: cover.frame.midY)

    overlay.mouse(try mouse(.leftMouseDown, at: onCover, in: view))
    overlay.mouse(try mouse(.leftMouseDragged, at: NSPoint(x: onCover.x + 3, y: onCover.y), in: view))

    #expect(covers(in: view).count == 1)
  }

  @Test func scrollingTheTerminalsOwnBufferMovesTheCoverOffWithTheBlock() async throws {
    let filler = (0..<60).map { "  line \($0)" }
    let (view, shown) = try await pane(sources: ["```mermaid\n\(diagram)\n```"], rows: filler + mermaidRows)
    defer { view.showBlockOverlays(nil) }
    try #require(!shown.isEmpty)
    let terminal = view.terminal

    terminal.scrollUp(lines: terminal.terminalDimensions.rows)
    try await wait { covers(in: view).isEmpty }

    #expect(!terminal.visibleRowsText(0..<terminal.terminalDimensions.rows).contains { $0.contains("flowchart") })
    #expect(covers(in: view).isEmpty)
  }

  @Test func anAppearanceChangeGivesTheCoverTheTerminalsNewBackground() async throws {
    let (view, shown) = try await pane(sources: ["```mermaid\n\(diagram)\n```"])
    defer { view.showBlockOverlays(nil) }
    let cover = try #require(shown.first as? TerminalDiagramCover)
    let before = try #require(cover.drawn?.background)
    let dark = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    let other = try #require(NSAppearance(named: dark ? .aqua : .darkAqua))

    view.appearance = other
    try await wait { cover.drawn?.background != before }

    #expect(cover.drawn?.background == TerminalTheme(appearance: other).background)
    #expect(cover.drawn?.background == view.terminal.nativeBackgroundColor)
  }
}
