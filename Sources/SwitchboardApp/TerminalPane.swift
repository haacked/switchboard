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
  /// Reads the blocks of the session's recent assistant messages for the copy button over quotes and code blocks. A pane
  /// without one shows no copy button.
  var loadBlockSources: BlockSourcesLoader? = nil
  /// Runs on a key or a click aimed at this terminal, as `TerminalWake` decides. Pass it only while claude is stopped.
  var wake: (() -> Void)? = nil
  /// Whether a drop on the pane pastes. Pass false while the pane's program does not run, because tmux discards
  /// input to such a pane.
  var acceptsDrops = true
  /// The text that the terminal pastes now without a Return and then reports with `onInserted`, or nil. The terminal
  /// asks again when the paste is due, so it answers from the session's state at that moment.
  var insert: (() -> TerminalInsert?)? = nil
  var onInserted: (() -> Void)? = nil

  func makeCoordinator() -> Coordinator { Coordinator(onExit: onExit) }

  func makeNSView(context: Context) -> PaddedTerminalView {
    let padded = PaddedTerminalView(frame: .zero)
    let view = padded.terminal
    view.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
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
    view.onFocus = onFocus
    view.wake = wake
    view.acceptsDrops = acceptsDrops
    view.focusWhenInWindow = takesFocus
    view.terminal.newlineOnShiftReturn = newlineOnShiftReturn
    view.showCopyButtons(loadBlockSources)
    view.setInsert(insert ?? { nil }, then: onInserted)
  }

  static func dismantleNSView(_ view: PaddedTerminalView, coordinator: Coordinator) {
    view.showCopyButtons(nil)
    view.stopWakeMonitor()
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
        source.feed(text: "\r\n[detached from Switchboard's terminal]\r\n")
        self.onExit?()
      }
    }
  }
}

/// Holds a terminal view inset from its left and right edges, and fills the inset with the terminal's
/// background color. SwiftTerm computes columns and rows from its own frame, so the terminal sizes itself
/// to the inset width. A drop anywhere on the view, including the margins and the copy button, pastes into the
/// terminal, because AppKit's drag hit test skips subviews that register no drag types.
final class PaddedTerminalView: NSView {
  static let horizontalPadding: CGFloat = 10

  let terminal = ThemedTerminalView(frame: .zero)
  // SwiftTerm builds its mouse tracking area and its scroller hit test from its frame as if the frame were in
  // its own coordinates. The terminal therefore sits at the origin of this holder, and the holder is inset.
  private let holder = NSView()

  override init(frame: CGRect) {
    super.init(frame: frame)
    wantsLayer = true
    holder.addSubview(terminal)
    addSubview(holder)
    placeTerminal()
    applyBackground()
    registerForDraggedTypes(TerminalDrop.draggedTypes)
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
      // The folder stays after the paste. A promise can move its file there. Claude reads the file later.
      return FilePromises.receive(
        promises, intoNewFolderIn: URL(fileURLWithPath: dropsFolder), attributes: [.posixPermissions: 0o700],
        receiveFiles: receiveFiles
      ) { [weak self] _, urls, failed in
        guard let self else { return }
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

  private func pasteWithFocus(_ text: String) {
    paste(text)
    window?.makeFirstResponder(terminal)
  }

  var onFocus: (() -> Void)?
  /// While true, the terminal takes keyboard focus as soon as this view is in a window.
  var focusWhenInWindow = false {
    didSet { focusIfAsked() }
  }

  /// The monitor reads this when an event arrives, because `updateNSView` replaces it on every refresh. The monitor
  /// runs only while this is set and the view is in a window.
  var wake: (() -> Void)? {
    didSet { updateWakeMonitor() }
  }
  private var wakeMonitor: Any?
  /// Where a left click aimed at the terminal went down, in window coordinates.
  private var clickStart: CGPoint?

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    updateWakeMonitor()
    focusIfAsked()
  }

  /// SwiftTerm's key and mouse handlers are not open to subclasses, so a local monitor sees the events first.
  /// The monitor returns every event unchanged. The summary can still say stopped just after claude starts,
  /// and swallowing then would eat real keys. tmux drops a key sent to the stopped pane.
  private func updateWakeMonitor() {
    guard wake != nil, window != nil else { return stopWakeMonitor() }
    guard wakeMonitor == nil else { return }
    wakeMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .leftMouseUp]) {
      [weak self] event in
      self?.wakeIfAimed(event)
      return event
    }
  }

  func stopWakeMonitor() {
    wakeMonitor.map(NSEvent.removeMonitor)
    wakeMonitor = nil
    clickStart = nil
  }

  private func wakeIfAimed(_ event: NSEvent) {
    guard let wake, let window, event.window === window else { return }
    let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    switch event.type {
    case .keyDown:
      if window.firstResponder === terminal && TerminalWake.wakes(key: modifiers) { wake() }
    case .leftMouseDown:
      clickStart = hitsTerminal(event.locationInWindow) ? event.locationInWindow : nil
    case .leftMouseUp:
      if let start = clickStart, TerminalWake.isClick(down: start, up: event.locationInWindow, modifiers: modifiers) {
        wake()
      }
      clickStart = nil
    default: break
    }
  }

  /// A click on the copy button or the scroller hits that view instead, so it doesn't wake.
  private func hitsTerminal(_ point: CGPoint) -> Bool {
    // `hitTest` takes a point in the superview's coordinates.
    guard let content = window?.contentView, let frame = content.superview else { return false }
    return content.hitTest(frame.convert(point, from: nil)) === terminal
  }

  private(set) var copyOverlay: TerminalCopyOverlay?

  /// Starts the copy button over quotes and code blocks with `loadBlockSources`, or stops it when that is nil. A
  /// running overlay keeps the loader it started with, because SwiftUI passes a new closure on every update.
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
    let pad = Self.horizontalPadding
    holder.frame = NSRect(x: pad, y: 0, width: max(0, bounds.width - 2 * pad), height: bounds.height)
    terminal.frame = holder.bounds
  }

  // A click, drag, or scroll in the padding goes to the terminal, which clamps it to the nearest column.
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === self || hit === holder ? terminal : hit
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    applyBackground()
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
