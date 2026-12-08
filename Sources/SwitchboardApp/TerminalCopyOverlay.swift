import AppKit
import SwiftTerm
import SwitchboardCore

/// Reads the blocks of the session's recent assistant messages off the main thread, and calls back on it.
typealias BlockSourcesLoader = (@escaping @MainActor @Sendable (BlockSources) -> Void) -> Void

/// Shows a copy button at the top right of the block quote or code block under the pointer in a Claude terminal.
/// It owns the padded view's tracking area, so the terminal's own mouse events do not reach it.
@MainActor
final class TerminalCopyOverlay: NSResponder {
  private unowned let host: PaddedTerminalView
  private let screen: TerminalScreen
  let button = NSButton()
  /// Tests set a pasteboard of their own, so they leave the user's clipboard alone.
  var pasteboard = NSPasteboard.general
  private var trackingArea: NSTrackingArea?
  private var monitor: Any?

  /// The pointer's location in the terminal's coordinates, or nil when the pointer is outside the pane.
  private var pointer: NSPoint?
  private var dragging = false
  private var shown: TerminalBlock?
  private var copiedUntil: ContinuousClock.Instant?

  init(host: PaddedTerminalView, screen: TerminalScreen) {
    self.host = host
    self.screen = screen
    super.init()
    button.bezelStyle = .inline
    button.controlSize = .small
    button.imagePosition = .imageLeading
    button.target = self
    button.action = #selector(copyBlock)
    button.isHidden = true
    button.toolTip = "Copy the block's Markdown"
    showCopyLabel()
    host.addSubview(button)
    let area = NSTrackingArea(
      rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
    host.addTrackingArea(area)
    trackingArea = area
    // A drag in the pane selects text, in tmux or in SwiftTerm, and the button would cover the selection.
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
      self?.mouse(event)
      return event
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  func stop() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    screen.unwatch(self)
    if let trackingArea { host.removeTrackingArea(trackingArea) }
    trackingArea = nil
    button.removeFromSuperview()
  }

  override func mouseEntered(with event: NSEvent) {
    pointer = location(of: event)
    screen.watch(self, needsSources: { _ in true }) { [weak self] in self?.place() }
  }

  override func mouseMoved(with event: NSEvent) {
    pointer = location(of: event)
    place()
  }

  override func mouseExited(with event: NSEvent) {
    pointer = nil
    screen.unwatch(self)
    hide()
  }

  private func mouse(_ event: NSEvent) {
    guard event.window === host.window else { return }
    if event.type == .leftMouseDragged, pointer != nil {
      dragging = true
      hide()
    } else if event.type == .leftMouseUp, dragging {
      dragging = false
      screen.scheduleRefresh()
    }
  }

  private func location(of event: NSEvent) -> NSPoint {
    host.terminal.convert(event.locationInWindow, from: nil)
  }

  /// Shows the button on the block under the pointer, or hides it.
  private func place() {
    let terminal = host.terminal
    guard let pointer, !dragging, !terminal.selectionActive, let cellHeight = screen.cellHeight else { return hide() }
    let size = terminal.bounds.size
    let row = Self.row(at: pointer.y, cellHeight: cellHeight, height: size.height)
    guard let block = screen.blocks.first(where: { $0.rows.contains(row) }) else { return hide() }
    let changed = block != shown
    shown = block
    if changed, copiedUntil == nil { showCopyLabel() }
    let topRight = host.convert(
      Self.topRight(row: block.rows.lowerBound, cellHeight: cellHeight, size: size), from: terminal)
    button.setFrameOrigin(NSPoint(x: topRight.x - button.frame.width, y: topRight.y - button.frame.height))
    button.isHidden = false
  }

  /// The screen row at `y` in the terminal's coordinates. The terminal is not flipped. SwiftTerm draws row 0 at
  /// the top of its bounds, so rows count down from `height`.
  static func row(at y: CGFloat, cellHeight: CGFloat, height: CGFloat) -> Int {
    Int((height - y) / cellHeight)
  }

  /// The button's top right corner in the terminal's coordinates, inset from the pane's right edge.
  static func topRight(row: Int, cellHeight: CGFloat, size: NSSize) -> NSPoint {
    NSPoint(x: size.width - 4, y: size.height - CGFloat(row) * cellHeight)
  }

  private func hide() {
    button.isHidden = true
    shown = nil
  }

  @objc private func copyBlock() {
    guard let shown else { return }
    DraftCopy.copy(shown.copyText, to: pasteboard)
    button.title = "Copied"
    button.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
    button.setAccessibilityLabel("Copied")
    button.sizeToFit()
    let until = ContinuousClock.now + .seconds(DraftCopyButton.copiedSeconds)
    copiedUntil = until
    Task { @MainActor [weak self] in
      try? await Task.sleep(until: until, clock: .continuous)
      guard let self, copiedUntil == until else { return }
      copiedUntil = nil
      showCopyLabel()
      place()
    }
  }

  private func showCopyLabel() {
    button.title = ""
    button.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
    button.setAccessibilityLabel(shown?.kind == .code ? "Copy code" : DraftCopyButton.quoteLabel)
    button.sizeToFit()
  }
}
