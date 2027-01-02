import AppKit
import SwiftTerm
import SwiftUI
import SwitchboardCore
import os

extension TerminalView {
  /// The height of a row, which SwiftTerm keeps private, or nil before the terminal has a size.
  var rowHeight: CGFloat? {
    let rows = terminalDimensions.rows
    guard rows > 0 else { return nil }
    let height = getOptimalFrameSize().height / CGFloat(rows)
    return height > 0 ? height : nil
  }
}

/// Finds the block quotes and code blocks on a Claude terminal's screen. `InlineDiagrams` draws the Mermaid blocks over
/// their source. The block under the pointer gets a copy button at its top right. A Mermaid block also gets a Diagram
/// button, which opens the drawn diagram in a popover at the block, and a button that switches between the drawing and
/// the source when the block can show both.
/// It owns the padded view's tracking area, so the terminal's own mouse events do not reach it.
@MainActor
final class TerminalCopyOverlay: NSResponder {
  /// Tests change the two delays.
  var refreshDelay: Duration = .milliseconds(100)
  /// The delay while a drawing covers rows, which can scroll away under it.
  var drawnRefreshDelay: Duration = .milliseconds(16)
  /// How long no diagram draws after Return, which can start a turn. The app learns of the turn from its next poll of
  /// sbd, which comes once a second. Return can also start none. Tests shorten it.
  var returnHold: Duration = .seconds(3)

  private unowned let host: PaddedTerminalView
  let feed: BlockSourcesFeed
  let button = NSButton()
  let diagramButton = NSButton()
  /// Switches a drawable Mermaid block between its drawing and its source.
  let sourceButton = NSButton()
  private lazy var inline = InlineDiagrams(host: host, under: button)
  /// Shows the drawing of a Mermaid source beside a block's rectangle in the host's coordinates. Tests replace it.
  lazy var showDiagram: (String, NSRect) -> Void = { [weak self] in self?.openPopover($0, at: $1) }
  /// The open diagram. Tests set one that never opens a window.
  var popover: NSPopover?
  /// Draws a source in the dark or light theme for the drawings over the rows. Tests replace it.
  var drawDiagram: (String, Bool) async -> NSImage? {
    get { inline.draw }
    set { inline.draw = newValue }
  }
  /// The waits before each new try of a render that failed. Tests shorten them.
  var drawingRetryDelays: [Duration] {
    get { inline.retryDelays }
    set { inline.retryDelays = newValue }
  }
  /// Diagrams draw only between turns, because the terminal shows a running turn's rows before the transcript has them.
  var turn: BlockSourcesFeed.Turn {
    get { feed.turn }
    set {
      guard newValue != feed.turn else { return }
      let sources = feed.sources
      feed.turn = newValue
      if feed.sources == sources { place() } else { refresh(rematching: true) }
    }
  }
  /// The drawings on screen.
  var inlineViews: [InlineDiagramView] { inline.views }
  /// Tests set a pasteboard of their own, so they leave the user's clipboard alone.
  var pasteboard = NSPasteboard.general
  /// From right to left.
  private var buttons: [NSButton] { [button, diagramButton, sourceButton] }
  private var trackingArea: NSTrackingArea?
  private var monitor: Any?
  /// Set on SwiftTerm's parse thread when output arrives, and cleared by `refresh`. Only the output that sets it
  /// wakes the main actor, so a burst of output costs one refresh.
  private let outputPending = OSAllocatedUnfairLock(initialState: false)

  /// The pointer's location in the terminal's coordinates, or nil when the pointer is outside the pane.
  private var pointer: NSPoint?
  private var dragging = false
  private var stopped = false
  /// Whether the pane's process ended. The notice that the pane then prints moves the rows, and `rows` does not change
  /// with it.
  var isDetached = false { didSet { place() } }
  /// Ends the wait of `returnHold`. Nil when no wait runs.
  private var returnWait: Task<Void, Never>?
  private var pendingRefresh: (task: Task<Void, Never>, due: ContinuousClock.Instant)?
  private var rows: [String] = []
  private var blocks: [TerminalBlock] = []
  /// Whether the rows show a Mermaid block, and part of a dialog or that Claude works. sbd can take a turn for finished
  /// while it runs, as when a Stop hook made Claude go on or sbd missed the prompt.
  private var rowsForbidDrawing = false
  /// The rows under the drawings, with the row above and below each block, on which a cell has a background color or is
  /// inverse. tmux and Claude Code draw a selection of their own that way, and SwiftTerm does not know of it.
  private var highlightedRows: Set<Int> = []
  private var shown: TerminalBlock?
  private var copiedUntil: ContinuousClock.Instant?

  init(host: PaddedTerminalView, loadBlockSources: @escaping BlockSourcesLoader) {
    self.host = host
    feed = BlockSourcesFeed(load: loadBlockSources)
    super.init()
    for (button, action) in zip(buttons, [#selector(copyBlock), #selector(openDiagram), #selector(toggleSource)]) {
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
    // The rows can have changed since the last refresh, which waits up to `refreshDelay` after output. Neither
    // callback runs inside SwiftTerm, so the read can run inline.
    inline.onDrawn = { [weak self] in self?.refresh() }
    feed.onChange = { [weak self] in self?.refresh(rematching: true) }
    let area = NSTrackingArea(
      rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
    host.addTrackingArea(area)
    trackingArea = area
    // A drag in the pane selects text, in tmux or in SwiftTerm, and the button would cover the selection.
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp, .keyDown]) {
      [weak self] event in
      if event.type == .keyDown { self?.key(event) } else { self?.mouse(event) }
      return event
    }
    // The terminal redraws as output arrives. The handler runs on SwiftTerm's parse thread.
    host.terminal.setProcessOutputHandler { [weak self, outputPending] in
      let first = outputPending.withLock { pending in
        defer { pending = true }
        return !pending
      }
      if first { Task { @MainActor in self?.scheduleRefresh() } }
    }
    scheduleRefresh()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  func stop() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    host.terminal.setProcessOutputHandler(nil)
    feed.stop()
    returnWait?.cancel()
    stopped = true
    if let trackingArea { host.removeTrackingArea(trackingArea) }
    trackingArea = nil
    buttons.forEach { $0.removeFromSuperview() }
    inline.hide()
    popover?.close()
    popover = nil
  }

  override func mouseEntered(with event: NSEvent) {
    pointer = location(of: event)
    feed.isHovered = true
    feed.fetch()
    refresh(rematching: true)
  }

  override func mouseMoved(with event: NSEvent) {
    pointer = location(of: event)
    placeOnCurrentRows()
  }

  override func mouseExited(with event: NSEvent) {
    pointer = nil
    feed.isHovered = false
    hideButtons()
  }

  private func mouse(_ event: NSEvent) {
    guard event.window === host.window else { return }
    if event.type == .leftMouseDragged, pointer != nil {
      dragging = true
      hideButtons()
      inline.hide()
    } else if event.type == .leftMouseUp, dragging {
      dragging = false
      scheduleRefresh()
    }
  }

  /// Hides the drawings when the user presses Return in the terminal.
  func key(_ event: NSEvent) {
    guard event.window === host.window, host.window?.firstResponder === host.terminal,
      event.charactersIgnoringModifiers == "\r" || event.charactersIgnoringModifiers == "\u{3}"
    else { return }
    returnWait?.cancel()
    returnWait = Task { @MainActor [weak self, returnHold] in
      try? await Task.sleep(for: returnHold)
      guard let self, !Task.isCancelled else { return }
      returnWait = nil
      refresh()
    }
    place()
  }

  private func location(of event: NSEvent) -> NSPoint {
    host.terminal.convert(event.locationInWindow, from: nil)
  }

  /// Runs `refresh` once after a short delay, however many redraws arrive before then. SwiftTerm can report
  /// a redraw while it holds the terminal lock, which `visibleRowsText` takes, so the read never runs inline.
  func scheduleRefresh() {
    // A drawing that appeared since the pending refresh was scheduled needs an earlier one.
    let due = ContinuousClock.now + (inline.views.isEmpty ? refreshDelay : drawnRefreshDelay)
    if let pendingRefresh, pendingRefresh.due <= due { return }
    pendingRefresh?.task.cancel()
    let task = Task { @MainActor [weak self] in
      try? await Task.sleep(until: due, clock: .continuous)
      guard let self, !Task.isCancelled else { return }
      pendingRefresh = nil
      refresh()
    }
    pendingRefresh = (task, due)
  }

  /// Reads the screen, and matches its blocks when it changed or when `rematching`.
  private func refresh(rematching: Bool = false) {
    outputPending.withLock { $0 = false }
    guard !stopped else { return }
    let terminal = host.terminal
    let screen = terminal.visibleRowsText(0..<terminal.terminalDimensions.rows)
    // String equality calls two spellings of a letter equal, and Mermaid can draw them differently.
    let changed = !screen.elementsEqual(rows) { $0.utf8.elementsEqual($1.utf8) }
    rows = screen
    if changed || rematching { rematch() }
    highlightedRows = readHighlightedRows()
    if changed, pointer != nil { feed.fetch() }
    place()
  }

  private func readHighlightedRows() -> Set<Int> {
    let rows = Set(blocks.filter(\.canDraw).flatMap { Self.drawnRows($0) })
    guard !rows.isEmpty, let screen = host.terminal.terminalContentSnapshot(region: .viewport)?.rows else { return [] }
    return rows.filter { row in
      screen.indices.contains(row) && screen[row].cells.contains { Self.isHighlighted($0.attribute) }
    }
  }

  /// SwiftTerm gives a cell without a background color either of the two default colors.
  private static func isHighlighted(_ attribute: Attribute) -> Bool {
    if attribute.style.contains(.inverse) { return true }
    switch attribute.bg {
    case .ansi256, .trueColor: return true
    case .defaultColor, .defaultInvertedColor: return false
    }
  }

  /// A drawing reaches over half of the row above and below its block.
  private static func drawnRows(_ block: TerminalBlock) -> ClosedRange<Int> {
    block.rows.lowerBound - 1...block.rows.upperBound + 1
  }

  /// Without a pointer in the pane, only a Mermaid block needs a match.
  private func rematch() {
    let labels = TerminalBlocks.mermaidLabels(rows: rows)
    let showsMermaid = !labels.isEmpty
    rowsForbidDrawing =
      showsMermaid && (TerminalBlocks.showsWork(rows: rows) || TerminalBlocks.showsDialog(rows: rows))
    blocks = pointer != nil || showsMermaid ? TerminalBlocks.find(rows: rows, sources: feed.sources) : []
    feed.show(
      mermaid: showsMermaid, unmatched: !labels.allSatisfy { label in blocks.contains { $0.rows.contains(label) } })
  }

  /// Reads the screen first when output arrived since the last refresh.
  private func placeOnCurrentRows() {
    if outputPending.withLock({ $0 }) { refresh() } else { place() }
  }

  private func place() {
    guard !stopped else { return }
    let theme = TerminalTheme(appearance: host.effectiveAppearance)
    placeDrawings(theme)
    placeButtons(theme)
  }

  /// A selection would highlight text that a drawing hides.
  private func placeDrawings(_ theme: TerminalTheme) {
    guard !dragging, !host.terminal.selectionActive else { return inline.hide() }
    inline.show(blocks.compactMap(drawable), theme: theme)
  }

  /// The source of a block that can show its drawing, and the block's rows with half of the blank row on each side.
  /// No block can while a dialog is open. The matching rows can be part of a command that the user is about to approve,
  /// and a drawing leaves out the source's comments. A drawing would also hide a selection on the block's rows.
  private func drawable(_ block: TerminalBlock) -> InlineDiagrams.Block? {
    guard feed.isCurrent, !isDetached, returnWait == nil, !rowsForbidDrawing, block.canDraw,
      highlightedRows.isDisjoint(with: Self.drawnRows(block)),
      case .text(let source) = block.copy, let cellHeight = host.terminal.rowHeight, let area = area(of: block)
    else { return nil }
    let terminal = host.convert(host.terminal.bounds, from: host.terminal)
    return InlineDiagrams.Block(
      source: source, frame: area.insetBy(dx: 0, dy: -cellHeight / 2).intersection(terminal))
  }

  /// Shows the buttons on the block under the pointer, or hides them.
  private func placeButtons(_ theme: TerminalTheme) {
    let terminal = host.terminal
    guard let pointer, !dragging, let cellHeight = terminal.rowHeight, !terminal.selectionActive else {
      return hideButtons()
    }
    let row = Self.row(at: pointer.y, cellHeight: cellHeight, height: terminal.bounds.height)
    guard let block = blocks.first(where: { $0.rows.contains(row) }), let area = area(of: block) else {
      return hideButtons()
    }
    let changed = block != shown
    shown = block
    if changed, copiedUntil == nil { showCopyLabel() }
    button.isHidden = false
    diagramButton.isHidden = !block.isMermaid
    let state = drawable(block).map { inline.state(of: $0, dark: theme.scheme == .dark) } ?? .undrawable
    sourceButton.isHidden = state == .undrawable
    sourceButton.title = state == .drawn ? "Source" : "Draw"
    sourceButton.toolTip = state == .drawn ? "Show the diagram's Mermaid source" : "Draw the diagram over its source"
    sourceButton.sizeToFit()
    var right = area.maxX
    for button in buttons where !button.isHidden {
      right -= Self.inset + button.frame.width
      button.setFrameOrigin(NSPoint(x: right, y: area.maxY - button.frame.height))
    }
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

  /// The space between the copy button and the pane's right edge, and between the buttons.
  private static let inset: CGFloat = 4

  /// The rectangle of the block's rows in the host's coordinates.
  private func area(of block: TerminalBlock) -> NSRect? {
    host.terminal.rowHeight.map {
      host.convert(
        Self.rect(rows: block.rows, cellHeight: $0, size: host.terminal.bounds.size), from: host.terminal)
    }
  }

  private func hideButtons() {
    buttons.forEach { $0.isHidden = true }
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
      return placeOnCurrentRows()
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
      placeOnCurrentRows()
    }
  }

  @objc private func toggleSource() {
    guard let shown, case .text(let source) = shown.copy else { return }
    inline.toggleSource(source)
    refresh()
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
    let content = NSHostingController(rootView: DiagramList(sources: [source]).popoverSurface())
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
