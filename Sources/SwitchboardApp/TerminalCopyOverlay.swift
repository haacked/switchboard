import AppKit
import SwiftTerm
import SwiftUI
import SwitchboardCore
import os

/// Reads the blocks of the session's recent assistant messages off the main thread, and calls back on it.
typealias BlockSourcesLoader = (@escaping @MainActor @Sendable (BlockSources) -> Void) -> Void

/// Shows a copy button at the top right of the block quote or code block under the pointer in a Claude terminal. A
/// Mermaid block also gets a Diagram button, which opens the drawn diagram in a popover at the block.
/// It owns the padded view's tracking area, so the terminal's own mouse events do not reach it.
@MainActor
final class TerminalCopyOverlay: NSResponder {
  static let refreshDelay: Duration = .milliseconds(100)
  static let fetchInterval: Duration = .seconds(2)

  private unowned let host: PaddedTerminalView
  private let loadBlockSources: BlockSourcesLoader
  let button = NSButton()
  let diagramButton = NSButton()
  /// Shows the drawing of a Mermaid source beside a block's rectangle in the host's coordinates. Tests replace it.
  lazy var showDiagram: (String, NSRect) -> Void = { [weak self] in self?.openPopover($0, at: $1) }
  /// The open diagram. Tests set one that never opens a window.
  var popover: NSPopover?
  /// Tests set a pasteboard of their own, so they leave the user's clipboard alone.
  var pasteboard = NSPasteboard.general
  private var trackingArea: NSTrackingArea?
  private var monitor: Any?
  /// Set on SwiftTerm's parse thread when output arrives, and cleared by `refresh`. Only the output that sets it
  /// wakes the main actor, so a burst of output costs one refresh.
  private let outputPending = OSAllocatedUnfairLock(initialState: false)

  /// The pointer's location in the terminal's coordinates, or nil when the pointer is outside the pane.
  private var pointer: NSPoint?
  private var dragging = false
  private var refreshPending = false
  private var rows: [String] = []
  private var sources = BlockSources(messages: [])
  private var blocks: [TerminalBlock] = []
  private var shown: TerminalBlock?
  private var fetching = false
  private var fetchRequested = false
  private var pendingFetch: Task<Void, Never>?
  private var lastFetch: ContinuousClock.Instant?
  private var copiedUntil: ContinuousClock.Instant?

  init(host: PaddedTerminalView, loadBlockSources: @escaping BlockSourcesLoader) {
    self.host = host
    self.loadBlockSources = loadBlockSources
    super.init()
    for (button, action) in [(button, #selector(copyBlock)), (diagramButton, #selector(openDiagram))] {
      button.bezelStyle = .inline
      button.controlSize = .small
      button.imagePosition = .imageLeading
      button.target = self
      button.action = action
      button.isHidden = true
      host.addSubview(button)
    }
    button.toolTip = "Copy the block's Markdown"
    showCopyLabel()
    diagramButton.title = "Diagram"
    diagramButton.toolTip = "Show the Mermaid diagram that this block draws"
    diagramButton.sizeToFit()
    let area = NSTrackingArea(
      rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
    host.addTrackingArea(area)
    trackingArea = area
    // A drag in the pane selects text, in tmux or in SwiftTerm, and the button would cover the selection.
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp, .keyDown]) {
      [weak self] event in
      guard let self else { return event }
      if closesPopover(event) { return nil }
      mouse(event)
      return event
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  func stop() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    host.terminal.setProcessOutputHandler(nil)
    pendingFetch?.cancel()
    if let trackingArea { host.removeTrackingArea(trackingArea) }
    trackingArea = nil
    button.removeFromSuperview()
    diagramButton.removeFromSuperview()
    popover?.close()
    popover = nil
  }

  override func mouseEntered(with event: NSEvent) {
    pointer = location(of: event)
    // The terminal redraws as output arrives. The handler runs on SwiftTerm's parse thread, only while the
    // pointer is in the pane.
    host.terminal.setProcessOutputHandler { [weak self, outputPending] in
      let first = outputPending.withLock { pending in
        defer { pending = true }
        return !pending
      }
      if first { Task { @MainActor in self?.scheduleRefresh() } }
    }
    fetchIfStale()
    refresh()
  }

  override func mouseMoved(with event: NSEvent) {
    pointer = location(of: event)
    place()
  }

  override func mouseExited(with event: NSEvent) {
    pointer = nil
    host.terminal.setProcessOutputHandler(nil)
    hide()
  }

  private func mouse(_ event: NSEvent) {
    guard event.window === host.window else { return }
    if event.type == .leftMouseDragged, pointer != nil {
      dragging = true
      hide()
    } else if event.type == .leftMouseUp, dragging {
      dragging = false
      scheduleRefresh()
    }
  }

  private func location(of event: NSEvent) -> NSPoint {
    host.terminal.convert(event.locationInWindow, from: nil)
  }

  /// Runs `refresh` once after a short delay, however many redraws arrive before then. SwiftTerm can report
  /// a redraw while it holds the terminal lock, which `visibleRowsText` takes, so the read never runs inline.
  func scheduleRefresh() {
    guard pointer != nil, !refreshPending else { return }
    refreshPending = true
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: Self.refreshDelay)
      self?.refreshPending = false
      self?.refresh()
    }
  }

  private func refresh() {
    outputPending.withLock { $0 = false }
    guard pointer != nil else { return hide() }
    let terminal = host.terminal
    let screen = terminal.visibleRowsText(0..<terminal.terminalDimensions.rows)
    if screen != rows {
      rows = screen
      rematch()
      fetchIfStale()
    }
    place()
  }

  private func rematch() { blocks = TerminalBlocks.find(rows: rows, sources: sources) }

  /// Reads the transcript at most once per `fetchInterval`. A request inside the interval runs when the interval
  /// ends, and a request during a read runs one interval after that read. The transcript gets a reply's last
  /// lines as the screen settles. No later screen change would ask for them.
  private func fetchIfStale() {
    if fetching {
      fetchRequested = true
      return
    }
    guard pendingFetch == nil else { return }
    let wait = lastFetch.map { Self.fetchInterval - (ContinuousClock.now - $0) } ?? .zero
    if wait > .zero {
      pendingFetch = Task { @MainActor [weak self] in
        try? await Task.sleep(for: wait)
        guard let self, !Task.isCancelled else { return }
        pendingFetch = nil
        if pointer != nil { fetchIfStale() }
      }
      return
    }
    fetching = true
    loadBlockSources { [weak self] sources in
      guard let self else { return }
      fetching = false
      lastFetch = ContinuousClock.now
      if sources != self.sources {
        self.sources = sources
        rematch()
        place()
      }
      if fetchRequested {
        fetchRequested = false
        fetchIfStale()
      }
    }
  }

  /// Shows the buttons on the block under the pointer, or hides them.
  private func place() {
    let terminal = host.terminal
    guard let pointer, !dragging, let cellHeight, !terminal.selectionActive else { return hide() }
    let row = Self.row(at: pointer.y, cellHeight: cellHeight, height: terminal.bounds.height)
    guard let block = blocks.first(where: { $0.rows.contains(row) }), let area = area(of: block) else { return hide() }
    let changed = block != shown
    shown = block
    if changed, copiedUntil == nil { showCopyLabel() }
    button.setFrameOrigin(
      NSPoint(x: area.maxX - Self.inset - button.frame.width, y: area.maxY - button.frame.height))
    button.isHidden = false
    diagramButton.setFrameOrigin(
      NSPoint(
        x: button.frame.minX - Self.inset - diagramButton.frame.width, y: area.maxY - diagramButton.frame.height))
    diagramButton.isHidden = !block.isMermaid
  }

  /// The screen row at `y` in the terminal's coordinates. The terminal is not flipped. SwiftTerm draws row 0 at
  /// the top of its bounds, so rows count down from `height`.
  static func row(at y: CGFloat, cellHeight: CGFloat, height: CGFloat) -> Int {
    Int((height - y) / cellHeight)
  }

  /// The rectangle of `rows` across the terminal, in its coordinates.
  static func rect(rows: ClosedRange<Int>, cellHeight: CGFloat, size: NSSize) -> NSRect {
    NSRect(
      x: 0, y: size.height - CGFloat(rows.upperBound + 1) * cellHeight, width: size.width,
      height: CGFloat(rows.count) * cellHeight)
  }

  /// The space between the copy button and the pane's right edge, and between the two buttons.
  private static let inset: CGFloat = 4

  /// The height of a row, or nil before the terminal has a size.
  private var cellHeight: CGFloat? {
    let rows = host.terminal.terminalDimensions.rows
    guard rows > 0 else { return nil }
    let height = host.terminal.getOptimalFrameSize().height / CGFloat(rows)
    return height > 0 ? height : nil
  }

  /// The rectangle of the block's rows in the host's coordinates.
  private func area(of block: TerminalBlock) -> NSRect? {
    cellHeight.map {
      host.convert(
        Self.rect(rows: block.rows, cellHeight: $0, size: host.terminal.bounds.size), from: host.terminal)
    }
  }

  private func hide() {
    button.isHidden = true
    diagramButton.isHidden = true
    shown = nil
  }

  /// Copies a transcript quote as rich text. A code block, or a quote of the screen's text, copies its exact
  /// text as plain text. Returns whether the pasteboard took the write.
  @discardableResult
  static func copy(_ block: TerminalBlock, to pasteboard: NSPasteboard) -> Bool {
    switch block.copy {
    case .quote(let blocks, let alert): DraftCopy.copy(.quote(blocks, alert: alert), to: pasteboard)
    case .text(let text): DraftCopy.copyPlain(text, to: pasteboard)
    }
  }

  @objc private func copyBlock() {
    guard let shown else { return }
    guard Self.copy(shown, to: pasteboard) else {
      copiedUntil = nil
      showCopyLabel()
      return place()
    }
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

  @objc private func openDiagram() {
    guard let shown, shown.isMermaid, case .text(let source) = shown.copy, let area = area(of: shown) else { return }
    showDiagram(source, area)
  }

  /// The popover belongs to the host and not to the button, which hides once the pointer moves into the popover.
  private func openPopover(_ source: String, at rect: NSRect) {
    // AppKit raises an exception for a popover on a view that has no window.
    guard host.window != nil else { return }
    popover?.close()
    let content = NSHostingController(rootView: DiagramList(sources: [source]))
    // By default the popover opens at the content's minimum size.
    content.sizingOptions = .preferredContentSize
    let popover = NSPopover()
    popover.behavior = .transient
    popover.contentViewController = content
    popover.show(relativeTo: rect, of: host, preferredEdge: .minY)
    self.popover = popover
  }

  /// Closes an open diagram popover when `event` is Escape, and returns whether it did. The terminal stays the first
  /// responder under the popover, so the key would otherwise reach Claude and could interrupt its turn.
  func closesPopover(_ event: NSEvent) -> Bool {
    guard let popover, popover.isShown, event.type == .keyDown, event.keyCode == TerminalWake.escapeCode,
      event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
      event.window === host.window || event.window === popover.contentViewController?.view.window
    else { return false }
    popover.close()
    self.popover = nil
    return true
  }

  private func showCopyLabel() {
    button.title = ""
    button.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
    button.setAccessibilityLabel(shown?.kind == .code ? "Copy code" : DraftCopyButton.quoteLabel)
    button.sizeToFit()
  }
}
