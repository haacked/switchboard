import AppKit
import SwiftTerm
import SwiftUI
import SwitchboardCore

/// A terminal that attaches to one of sbd's tmux panes. Closing the view ends
/// only the tmux client, so the pane keeps running in sbd.
struct TerminalPane: NSViewRepresentable {
  let command: [String]
  /// Runs on the main thread after the tmux client exits.
  var onExit: (() -> Void)? = nil
  /// The terminal takes keyboard focus once it is in a window, then calls `onFocus`.
  var takesFocus = false
  var onFocus: (() -> Void)? = nil
  /// When true, Shift+Return sends ESC CR, which Claude Code reads as a new line in its prompt. Leave it false
  /// for a shell, where Shift+Return sends CR and runs the command.
  var newlineOnShiftReturn = false
  /// Reads the blocks of the session's recent assistant messages for the drawings over Mermaid blocks and the buttons
  /// over quotes and code blocks. A pane without one shows neither.
  var loadBlockSources: BlockSourcesLoader? = nil
  /// The state of the session's conversation. Diagrams draw over the rows only between turns.
  var turn = BlockSourcesFeed.Turn()
  /// Whether claude is stopped, so that no program reads the pane's input. Text then goes to `capture`.
  var stopped = false
  /// Runs on a click aimed at this terminal, or on a key that types no text, as `TerminalWake` decides, while the pane
  /// is `stopped`. Text goes to `capture` instead, which wakes the session itself.
  var wake: (() -> Void)? = nil
  /// Takes the text typed or pasted while claude is stopped or a hold lasts. A pane without one sends all its input
  /// to the terminal.
  var capture: TerminalCapture? = nil
  /// Gets the view on every update, so that the owner of the hold can read and drop its marked text.
  var onView: ((PaddedTerminalView) -> Void)? = nil
  /// Whether a drop on the pane pastes. Pass false while the pane's program does not run, because tmux discards
  /// input to such a pane.
  var acceptsDrops = true
  /// The text that the terminal pastes now without a Return and then reports with `onInserted`, or nil. The terminal
  /// asks again when the paste is due, so it answers from the session's state at that moment.
  var insert: (() -> TerminalInsert?)? = nil
  var onInserted: (() -> Void)? = nil
  @AppStorage(TerminalFont.familyKey) private var fontFamily = TerminalFont.systemFamily
  @AppStorage(TerminalFont.sizeKey) private var fontSize = TerminalFont.defaultSize

  func makeCoordinator() -> Coordinator { Coordinator(onExit: onExit) }

  func makeNSView(context: Context) -> PaddedTerminalView {
    let padded = PaddedTerminalView(frame: .zero)
    let view = padded.terminal
    // The font search can take half a second. The terminal gets the fallback once the search ends.
    Task { @MainActor [weak view] in
      if let fallback = await TerminalGlyphFallback.loadInstalled() { view?.glyphFallbackProvider = fallback }
    }
    view.optionAsMetaKey = true
    view.processDelegate = context.coordinator
    let env = ProcessInfo.processInfo.environment
    var childEnv = ["TERM=xterm-256color", "COLORTERM=truecolor", "LANG=\(env["LANG"] ?? "en_US.UTF-8")"]
    for key in ["HOME", "USER", "LOGNAME", "TMPDIR"] {
      if let value = env[key] { childEnv.append("\(key)=\(value)") }
    }
    view.startProcess(executable: command[0], args: Array(command.dropFirst()), environment: childEnv)
    updateNSView(padded, context: context)
    return padded
  }

  func updateNSView(_ view: PaddedTerminalView, context: Context) {
    view.font = TerminalFont(family: fontFamily, size: fontSize)
    view.onFocus = onFocus
    view.capture = capture
    view.wake = wake
    view.stopped = stopped
    onView?(view)
    view.acceptsDrops = acceptsDrops
    view.focusWhenInWindow = takesFocus
    view.terminal.newlineOnShiftReturn = newlineOnShiftReturn
    view.showCopyButtons(loadBlockSources)
    view.copyOverlay?.turn = turn
    view.setInsert(insert ?? { nil }, then: onInserted)
  }

  static func dismantleNSView(_ view: PaddedTerminalView, coordinator: Coordinator) {
    view.showCopyButtons(nil)
    view.capture = nil
    view.stopMonitor()
    coordinator.removed = true
    view.terminal.terminate()
  }

  final class Coordinator: NSObject, LocalProcessTerminalViewDelegate {
    let onExit: (() -> Void)?
    /// True once SwiftUI removed the pane, which ends the pane's process. `onExit` is for a process that ended on
    /// its own, and an owner that attaches again on each exit would otherwise attach without end.
    var removed = false

    init(onExit: (() -> Void)?) { self.onExit = onExit }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func processTerminated(source: TerminalView, exitCode: Int32?) {
      DispatchQueue.main.async {
        if self.removed { return }
        (source.superview?.superview as? PaddedTerminalView)?.copyOverlay?.isDetached = true
        source.feed(text: "\r\n[detached from Switchboard's terminal]\r\n")
        self.onExit?()
      }
    }
  }
}

/// How a Claude pane gives its input to a hold. The closures read the owner's state when they are called, because
/// the pane's own values can be as old as its last update.
struct TerminalCapture {
  /// The number of the hold that takes the pane's input now, or nil without one. No two holds share a number.
  var hold: () -> Int?
  /// How many times the user pressed Esc or Ctrl-C to discard held text in the pane's session. It only grows.
  var discards: () -> Int
  /// Whether claude reads the keys, because the last list of sessions shows that it runs or shows a dialog. The pane
  /// can still be `stopped` then.
  var keysReachClaude: () -> Bool
  /// Whether the last list shows that claude is stopped. The pane learns of it only when it redraws.
  var showsStopped: () -> Bool
  /// Takes one key or paste. Text starts a hold and wakes the session when none lasts.
  var take: (HeldInput.Key) -> Void
  /// Gets the text, and each Return and Delete, that went to the terminal because no hold took it.
  var passed: (HeldInput.Key) -> Void

  /// Whether a hold takes the pane's input now.
  func captures() -> Bool { hold() != nil }
}

/// Holds a terminal view inset from its edges, and fills the inset with the terminal's background color. SwiftTerm
/// computes columns and rows from its own frame, so the terminal sizes itself to the inset area. A drop anywhere on the
/// view, including the margins and the copy button, pastes into the terminal, because AppKit's drag hit test skips
/// subviews that register no drag types.
final class PaddedTerminalView: NSView {
  static let horizontalPadding: CGFloat = 18
  static let verticalPadding: CGFloat = 14

  let terminal = ThemedTerminalView(frame: .zero)
  // SwiftTerm builds its mouse tracking area and its scroller hit test from its frame as if the frame were in
  // its own coordinates. The terminal therefore sits at the origin of this holder, and the holder is inset.
  private let holder = NSView()

  /// SwiftTerm lays out its grid again and drops the selection each time its font is set, and SwiftUI sets this on
  /// every update. The same setting gives another font once its family is installed or removed.
  var font = TerminalFont() {
    didSet {
      let drawn = font.nsFont
      guard drawn != terminal.font else { return }
      // SwiftTerm's font setter also resets the modes that the program set, such as a hidden cursor, unless the frame
      // is empty. tmux does not set them again when the new font leaves the grid's size unchanged.
      terminal.frame = .zero
      terminal.font = drawn
      placeTerminal()
      // SwiftTerm gives the program its new size in pixels only when the rows or columns change.
      let grid = terminal.terminalDimensions
      terminal.sizeChanged(source: terminal, newCols: grid.cols, newRows: grid.rows)
      copyOverlay?.scheduleRefresh()
    }
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    wantsLayer = true
    terminal.font = font.nsFont
    holder.addSubview(terminal)
    addSubview(holder)
    placeTerminal()
    applyBackground()
    registerForDraggedTypes(TerminalDrop.draggedTypes)
    terminal.activeCapture = { [weak self] in
      guard let self, holds || isStopped else { return nil }
      return capture
    }
    terminal.passed = { [weak self] in self?.capture?.passed($0) }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  /// False while the pane's program does not run. The view then refuses every drag.
  var acceptsDrops = true
  lazy var paste: (String) -> Void = { [unowned self] in terminal.pasteText($0) }
  var beep: () -> Void = { NSSound.beep() }
  var receiveFiles: FilePromises.ReceiveFiles = FilePromises.receivePromisedFiles
  /// Each drop of promised files gets a folder of its own in this folder.
  lazy var dropsFolder = Home().drops

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

  // SwiftUI can change `acceptsDrops` while a drag is over the view.
  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    acceptsDrops ? TerminalDrop.operation(for: sender.draggingPasteboard) : []
  }

  /// Pastes the dropped files' escaped paths, or the promised images' paths once they arrive, or else the web URLs,
  /// or else the text. It beeps when a promise fails.
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard acceptsDrops else { return false }
    let pasteboard = sender.draggingPasteboard
    let urls = pasteboard.urls
    let files = urls.filter(\.isFileURL)
    if !files.isEmpty { return pasteFiles(files) }
    let promises = FilePromises.imagePromises(pasteboard)
    if !promises.isEmpty {
      let (hold, discards) = (capture?.hold(), capture?.discards())
      // The folder stays after the paste. A promise can move its file there. Claude reads the file later.
      return FilePromises.receive(
        promises, intoNewFolderIn: URL(fileURLWithPath: dropsFolder), attributes: [.posixPermissions: 0o700],
        receiveFiles: receiveFiles
      ) { [weak self] _, urls, failed in
        guard let self else { return }
        // The files belong to the hold that lasted at the drop. When that hold has ended, its text was typed or
        // discarded, and a paste now could reach a dialog. Files from before a discard belong to the discarded text,
        // whether or not a hold lasted at the drop.
        guard capture?.discards() == discards, hold == nil || capture?.hold() == hold else { return beep() }
        if pasteFiles(urls) && !failed.isEmpty { beep() }
      }
    }
    let text = TerminalDrop.text(webURLs: urls) ?? pasteboard.string(forType: .string)
    guard let text, !text.isEmpty else { return false }
    return pasteAndFocus(text)
  }

  /// Pastes the files' escaped paths. It beeps and returns false when there are no files, a path holds a control
  /// character, or the view refuses drops.
  private func pasteFiles(_ urls: [URL]) -> Bool {
    guard let text = TerminalDrop.text(paths: urls.map(\.path)) else {
      beep()
      return false
    }
    return pasteAndFocus(text)
  }

  /// The insert that waits to paste.
  private var pendingInsert: TerminalInsert?
  /// Counts the changes of `pendingInsert`, so the paste of an insert that went away and came back waits anew.
  private var insertRequests = 0

  /// Pastes the insert's text and focuses the terminal, then calls `done`. A program that just started can drop a
  /// paste that arrives before it draws its prompt, so an insert that started the program waits as sbd waits before
  /// it delivers a message. A second request for the same insert while the first waits does nothing. A nil insert
  /// cancels the one that waits, because its session stopped showing the prompt that the text is for. The paste
  /// asks `current` again when it is due, because the session can change before the next call.
  func setInsert(_ current: @escaping () -> TerminalInsert?, then done: (() -> Void)?) {
    let insert = current()
    guard pendingInsert != insert else { return }
    pendingInsert = insert
    insertRequests += 1
    guard let insert else { return }
    let request = insertRequests
    let delay = insert.afterStart ? Self.insertSettleSeconds : 0
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      guard let self, insertRequests == request else { return }
      pendingInsert = nil
      // A refresh can change the session before SwiftUI calls this again.
      guard current() == insert else { return }
      // `current` answers only while the program runs. `acceptsDrops` can be as old as the last view update.
      pasteWithFocus(insert.text)
      done?()
    }
  }

  static let insertSettleSeconds = Config().pasteSettleSeconds

  /// Pastes the text and focuses the terminal. It beeps and returns false when the view refuses drops.
  private func pasteAndFocus(_ text: String) -> Bool {
    // Claude can stop while promised files arrive.
    guard acceptsDrops else {
      beep()
      return false
    }
    pasteWithFocus(text)
    return true
  }

  /// A hold takes the text as a paste, so that no byte passes the held text on its way to claude's prompt.
  private func pasteWithFocus(_ text: String) {
    if holds, let capture {
      capture.take(.paste(text))
    } else {
      paste(text)
      capture?.passed(.paste(text))
    }
    window?.makeFirstResponder(terminal)
  }

  var onFocus: (() -> Void)?
  /// While true, the terminal takes keyboard focus as soon as this view is in a window.
  var focusWhenInWindow = false {
    didSet { focusIfAsked() }
  }

  /// The monitor reads this when an event arrives, because `updateNSView` replaces it on every refresh.
  var wake: (() -> Void)?
  /// The monitor also runs without this in a pane with a `capture`, because the pane learns late that claude stopped.
  /// It runs in a pane with a `copyOverlay` too, to close an open diagram on Escape.
  var stopped = false {
    didSet { updateMonitor() }
  }
  var capture: TerminalCapture? {
    didSet { updateMonitor() }
  }
  private var monitor: Any?
  var monitorsInput: Bool { monitor != nil }
  /// Where a left click aimed at the terminal went down, in window coordinates.
  private var clickStart: CGPoint?

  private var holds: Bool { capture?.captures() == true }
  /// Whether claude is stopped, as far as anyone knows.
  private var isStopped: Bool { (stopped || capture?.showsStopped() == true) && capture?.keysReachClaude() != true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    updateMonitor()
    focusIfAsked()
  }

  /// SwiftTerm's key and mouse handlers are not open to subclasses, so a local monitor sees the events first.
  private func updateMonitor() {
    guard stopped || capture != nil || copyOverlay != nil, window != nil else { return stopMonitor() }
    guard monitor == nil else { return }
    monitor = NSEvent.addLocalMonitorForEvents(
      matching: [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp]
    ) { [weak self] event in
      guard let self else { return event }
      return handleMonitored(event)
    }
  }

  func stopMonitor() {
    monitor.map(NSEvent.removeMonitor)
    monitor = nil
    clickStart = nil
  }

  /// Returns the event for AppKit to deliver, or nil when it must not reach the terminal. A hold takes every key aimed
  /// at the terminal, and text aimed at a stopped pane starts one. Any other event passes unchanged. tmux drops a key
  /// that reaches a stopped pane.
  func handleMonitored(_ event: NSEvent) -> NSEvent? {
    // The event can belong to the popover's window, which the next guard ignores.
    if copyOverlay?.closesPopover(event) == true || SidePanelKeys.closesPanel(event) { return nil }
    guard let window, event.window === window else { return event }
    guard holds || isStopped else {
      clickStart = nil
      if event.type == .keyDown, window.firstResponder === terminal, let key = passedKey(event) { capture?.passed(key) }
      return event
    }
    switch event.type {
    case .keyDown where window.firstResponder === terminal: return holds ? takeHeldKey(event) : takeFirstKey(event)
    case .keyUp, .flagsChanged:
      // SwiftTerm reports these to a program only under the kitty keyboard protocol.
      return holds && window.firstResponder === terminal && usesKittyKeyboard ? nil : event
    case .leftMouseDown:
      clickStart = hitsTerminal(event.locationInWindow) ? event.locationInWindow : nil
    case .leftMouseUp:
      let modifiers = event.modifierFlags
      if let start = clickStart, TerminalWake.isClick(down: start, up: event.locationInWindow, modifiers: modifiers) {
        if holds { capture?.take(.click) }
        if isStopped { wake?() }
      }
      clickStart = nil
    default: break
    }
    return event
  }

  /// The key that a running pane gets without a call to the terminal's `insertText`, or nil for any other key. An
  /// input method that composes takes the key and commits its text through `insertText`.
  private func passedKey(_ event: NSEvent) -> HeldInput.Key? {
    guard !event.modifierFlags.contains(.command), !terminal.hasMarkedText() else { return nil }
    switch (event.keyCode, TerminalWake.heldKey(event)) {
    case (TerminalReturnKey.returnKeyCode, _), (TerminalWake.keypadEnterCode, _): return .newline
    case (_, .delete): return .delete
    case (let code, .text(let text)) where TerminalWake.keypadTextCodes.contains(code): return .text(text)
    default: return nil
    }
  }

  private var usesKittyKeyboard: Bool { !terminal.keyboardEnhancementFlags.isEmpty }

  /// A key in a stopped pane without a hold.
  private func takeFirstKey(_ event: NSEvent) -> NSEvent? {
    guard TerminalWake.wakes(key: event.modifierFlags) else { return event }
    // The input method can commit the marked text for a Return, and SwiftTerm then sends a CR into the hold that the
    // commit started.
    if let capture, terminal.hasMarkedText() {
      capture.take(.text(""))
      return takeHeldKey(event)
    }
    guard let capture, case .text = TerminalWake.heldKey(event) else {
      wake?()
      return event
    }
    interpret(event, for: capture)
    return nil
  }

  private func takeHeldKey(_ event: NSEvent) -> NSEvent? {
    guard let capture else { return event }
    if event.modifierFlags.contains(.command) {
      // The menu takes the key after the monitor. SwiftTerm sends one that the menu leaves under the kitty keyboard
      // protocol, so the menu gets it here and the terminal never does.
      guard usesKittyKeyboard else { return event }
      _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
      return nil
    }
    let key = TerminalWake.heldKey(event)
    if case .text = key {
      interpret(event, for: capture)
    } else if terminal.hasMarkedText() {
      switch event.keyCode {
      case TerminalReturnKey.returnKeyCode, TerminalWake.keypadEnterCode:
        capture.take(.text(terminal.takeMarkedText()))
      case TerminalWake.escapeCode, TerminalWake.deleteCode:
        terminal.dropMarkedText()
        // The key did something, so the hold gets no key that it would report as dropped.
        capture.take(.text(""))
      default: capture.take(key)
      }
    } else {
      capture.take(key)
    }
    return nil
  }

  /// The hold starts before the input method sees the key, because the text of a dead key comes with a later key.
  private func interpret(_ event: NSEvent, for capture: TerminalCapture) {
    capture.take(.text(""))
    terminal.interpretHeldKey(event)
  }

  /// A click on a button of the overlay or on the scroller hits that view instead, so it doesn't wake.
  private func hitsTerminal(_ point: CGPoint) -> Bool {
    // `hitTest` takes a point in the superview's coordinates.
    guard let content = window?.contentView, let frame = content.superview else { return false }
    return content.hitTest(frame.convert(point, from: nil)) === terminal
  }

  private(set) var copyOverlay: TerminalCopyOverlay? {
    didSet { updateMonitor() }
  }

  /// Starts the drawings over Mermaid blocks and the buttons over quotes and code blocks with `loadBlockSources`, or
  /// stops them when that is nil. A running overlay keeps the loader it started with, because SwiftUI passes a new
  /// closure on every update.
  func showCopyButtons(_ loadBlockSources: BlockSourcesLoader?) {
    if let loadBlockSources {
      if copyOverlay == nil { copyOverlay = TerminalCopyOverlay(host: self, loadBlockSources: loadBlockSources) }
    } else {
      copyOverlay?.stop()
      copyOverlay = nil
    }
  }

  private func focusIfAsked() {
    guard focusWhenInWindow, let window, window.makeFirstResponder(terminal) else { return }
    focusWhenInWindow = false
    // SwiftUI forbids a state change while it updates the view, and this can run in that update.
    DispatchQueue.main.async { [onFocus] in onFocus?() }
  }

  /// The padded view that holds `terminal`, or nil when the terminal is not in one.
  static func containing(_ terminal: TerminalView) -> PaddedTerminalView? {
    terminal.superview?.superview as? PaddedTerminalView
  }

  override func resizeSubviews(withOldSize oldSize: NSSize) {
    placeTerminal()
    copyOverlay?.scheduleRefresh()
  }

  private func placeTerminal() {
    let (x, y) = (Self.horizontalPadding, Self.verticalPadding)
    holder.frame = NSRect(x: x, y: y, width: max(0, bounds.width - 2 * x), height: max(0, bounds.height - 2 * y))
    terminal.frame = holder.bounds
  }

  // A click, drag, or scroll in the padding goes to the terminal, which clamps it to the nearest cell.
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === self || hit === holder ? terminal : hit
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    applyBackground()
    copyOverlay?.scheduleRefresh()
  }

  // AppKit does not guarantee that the terminal sees an appearance change before this view does, so this
  // view computes the color from the theme instead of reading it from the terminal.
  private func applyBackground() {
    layer?.backgroundColor = TerminalTheme(appearance: effectiveAppearance).background.cgColor
  }
}

/// Text for a terminal to paste without a Return.
struct TerminalInsert: Equatable {
  var text: String
  /// The `conversationKey` of the session when the user asked for the text.
  var conversation: String
  /// Whether the request started the pane's program, so the paste waits for it to settle.
  var afterStart: Bool
}
