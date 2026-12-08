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
  /// Counts the pane's transcript reads.
  private final class Loads { var count = 0 }

  private func pane(
    sources: [String], rows: [String] = mermaidRows, loads: Loads = Loads()
  ) async throws -> (PaddedTerminalView, [NSView]) {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    let view = PaddedTerminalView(frame: NSRect(x: 0, y: 0, width: 900, height: 400))
    window.contentView = view
    view.terminal.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    view.showBlockOverlays { done in
      loads.count += 1
      done(BlockSources(messages: sources))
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
    let withChart = Loads()
    let (chartView, _) = try await pane(sources: ["```mermaid\n\(diagram)\n```"], loads: withChart)
    chartView.showBlockOverlays(nil)
    let withoutChart = Loads()
    let (plainView, covers) = try await pane(
      sources: ["```text\nls -la\n```"], rows: ["", "⏺ text", "  ls -la", "", "  After."], loads: withoutChart)
    defer { plainView.showBlockOverlays(nil) }

    #expect(withChart.count > 0)
    #expect(covers.isEmpty)
    #expect(withoutChart.count == 0)
  }

  @Test func stoppingRemovesTheCovers() async throws {
    let (view, covers) = try await pane(sources: ["```mermaid\n\(diagram)\n```"])
    try #require(!covers.isEmpty)

    view.showBlockOverlays(nil)

    #expect(!view.subviews.contains { $0 is TerminalDiagramCover })
  }

}
