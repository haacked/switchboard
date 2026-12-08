import AppKit
import SwiftUI
import SwitchboardCore

/// Covers each Mermaid flowchart that Claude Code drew as a code block in a Claude terminal with the drawn
/// diagram. The diagram shrinks to fit the block's rows, and a click shows it at full size. The copy button
/// still copies the block's source. A block that the screen's edge cuts, and a block whose source
/// `MermaidFlowchart` cannot read, keep their text.
@MainActor
final class TerminalDiagramOverlay {
  private unowned let host: PaddedTerminalView
  private let screen: TerminalScreen
  private var covers: [TerminalDiagramCover] = []
  private var monitor: Any?
  /// Whether the last press of the mouse button was in the pane and off every cover.
  private var pressedTerminal = false
  private var dragging = false

  init(host: PaddedTerminalView, screen: TerminalScreen) {
    self.host = host
    self.screen = screen
    screen.watch(self, needsSources: TerminalBlocks.mayHoldFlowchart) { [weak self] in self?.place() }
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) {
      [weak self] event in
      self?.mouse(event)
      return event
    }
  }

  func stop() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    screen.unwatch(self)
    for cover in covers { cover.removeFromSuperview() }
    covers = []
  }

  /// A drag that starts on the terminal selects text, in tmux or in SwiftTerm. A cover would hide the
  /// selection. tmux does not report its selection, so the covers come back when the drag ends.
  func mouse(_ event: NSEvent) {
    guard event.window === host.window else { return }
    switch event.type {
    case .leftMouseDown:
      let point = host.convert(event.locationInWindow, from: nil)
      // A press on a cover shows its diagram at full size and selects nothing.
      pressedTerminal = host.bounds.contains(point) && !covers.contains { $0.frame.contains(point) }
    case .leftMouseDragged where pressedTerminal && !dragging:
      dragging = true
      show([])
    case .leftMouseUp:
      pressedTerminal = false
      guard dragging else { return }
      dragging = false
      screen.scheduleRefresh()
    default:
      break
    }
  }

  private func place() {
    let terminal = host.terminal
    guard !dragging, !terminal.selectionActive, let cellHeight = screen.cellHeight else { return show([]) }
    let height = terminal.bounds.height
    let shown = screen.blocks.compactMap { block -> (TerminalBlock, NSRect)? in
      guard block.kind == .code, !block.cut,
        MermaidDiagram.make(language: block.language, source: block.copyText) != nil
      else { return nil }
      let top = height - CGFloat(block.rows.lowerBound) * cellHeight
      let bottom = height - CGFloat(block.rows.upperBound + 1) * cellHeight
      let frame = NSRect(x: 0, y: bottom, width: terminal.bounds.width, height: top - bottom)
      return (block, host.convert(frame, from: terminal))
    }
    show(shown)
  }

  private func show(_ shown: [(TerminalBlock, NSRect)]) {
    while covers.count > shown.count { covers.removeLast().removeFromSuperview() }
    for (i, (block, frame)) in shown.enumerated() {
      if i == covers.count {
        let cover = TerminalDiagramCover(terminal: host.terminal)
        host.addCover(cover)
        covers.append(cover)
      }
      covers[i].frame = frame
      covers[i].show(block, background: host.terminal.nativeBackgroundColor)
    }
  }
}

/// One diagram over a code block's rows. A click shows the diagram at full size in a popover. A scroll passes
/// to the terminal.
final class TerminalDiagramCover: NSView {
  private unowned let terminal: NSView
  private let hosting = NSHostingView(rootView: AnyView(EmptyView()))
  private var diagram: MermaidDiagram?
  /// The source and background the cover draws, so a refresh that changes neither skips the redraw.
  private(set) var drawn: (source: String, background: NSColor)?

  init(terminal: NSView) {
    self.terminal = terminal
    super.init(frame: .zero)
    hosting.translatesAutoresizingMaskIntoConstraints = true
    hosting.autoresizingMask = [.width, .height]
    addSubview(hosting)
    toolTip = "Click to show the diagram at full size"
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  func show(_ block: TerminalBlock, background: NSColor) {
    hosting.frame = bounds
    guard drawn?.source != block.copyText || drawn?.background != background,
      let diagram = MermaidDiagram.make(language: block.language, source: block.copyText)
    else { return }
    drawn = (block.copyText, background)
    self.diagram = diagram
    hosting.rootView = AnyView(FittedDiagram(diagram: diagram, background: Color(nsColor: background)))
    setAccessibilityElement(true)
    setAccessibilityRole(.image)
    setAccessibilityLabel(diagram.spokenDescription)
  }

  // The hosting view would take the click otherwise.
  override func hitTest(_ point: NSPoint) -> NSView? {
    frame.contains(point) ? self : nil
  }

  override func mouseDown(with event: NSEvent) {
    guard let diagram else { return }
    let size = diagram.layout.size
    let controller = NSHostingController(
      rootView: ScrollView([.horizontal, .vertical]) { MermaidDiagramView(diagram: diagram).padding(12) })
    controller.preferredContentSize = NSSize(width: min(size.width + 24, 960), height: min(size.height + 24, 720))
    let popover = NSPopover()
    popover.contentViewController = controller
    popover.behavior = .transient
    popover.show(relativeTo: bounds, of: self, preferredEdge: .maxY)
  }

  override func scrollWheel(with event: NSEvent) { terminal.scrollWheel(with: event) }
}

/// A diagram shrunk to fit the space, never enlarged, on the terminal's background.
private struct FittedDiagram: View {
  let diagram: MermaidDiagram
  let background: Color

  var body: some View {
    GeometryReader { space in
      let size = diagram.layout.size
      let scale = min(1, space.size.width / size.width, space.size.height / size.height)
      MermaidDiagramView(diagram: diagram, background: background)
        .scaleEffect(scale, anchor: .topLeading)
        .frame(width: size.width * scale, height: size.height * scale, alignment: .topLeading)
        .frame(width: space.size.width, height: space.size.height, alignment: .leading)
    }
    .background(background)
  }
}
