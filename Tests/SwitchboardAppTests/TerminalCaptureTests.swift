import AppKit
import SwiftTerm
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// Holds a terminal in a window, with a real program that writes each byte it gets to a file. A terminal has two
/// routes for bytes, and only the program sees both.
@MainActor
private final class Program {
  let terminal: LocalProcessTerminalView
  let window: NSWindow
  private let folder = NSTemporaryDirectory() + "terminal-capture-" + UUID().uuidString
  private var marks = 0

  /// Puts `view` in a window with `terminal` as its first responder. `terminal` is `view` or a view inside it.
  init(_ terminal: LocalProcessTerminalView, in view: NSView) {
    // SwiftTerm reads `NSApp.mainMenu` for a ⌘ key.
    _ = NSApplication.shared
    self.terminal = terminal
    window = NSWindow(
      contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView?.addSubview(view)
    window.makeFirstResponder(terminal)
    terminal.optionAsMetaKey = true
  }

  func start() async throws {
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    let script = #"stty raw -echo; : > "$1/ready"; exec cat > "$1/bytes""#
    terminal.startProcess(executable: "/bin/sh", args: ["-c", script, "sh", folder], environment: nil)
    try await wait { FileManager.default.fileExists(atPath: "\(self.folder)/ready") }
  }

  func close() {
    terminal.terminate()
    window.close()
    try? FileManager.default.removeItem(atPath: folder)
  }

  private func wait(_ done: () -> Bool) async throws {
    var finished = done()
    for _ in 0..<3_000 where !finished {
      try await Task.sleep(nanoseconds: 10_000_000)
      finished = done()
    }
    try #require(finished, "the terminal's program did not answer in 30 s")
  }

  /// Every byte so far. It sends a mark past the capture and waits for it, so the bytes sent before it have arrived.
  private func received() async throws -> (all: Data, markLength: Int) {
    // SwiftTerm sends a paste from a later block of the main queue. The mark must follow it.
    await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    marks += 1
    let mark = Data("<mark \(marks)>".utf8)
    terminal.send([UInt8](mark))
    var all = Data()
    try await wait {
      all = FileManager.default.contents(atPath: "\(self.folder)/bytes") ?? Data()
      return all.suffix(mark.count) == mark
    }
    return (all, mark.count)
  }

  /// The bytes that reach the program while `action` runs.
  func bytes(_ action: () async throws -> Void) async throws -> String {
    let before = try await received().all.count
    try await action()
    let after = try await received()
    return String(decoding: after.all.dropFirst(before).dropLast(after.markLength), as: UTF8.self)
  }
}

private let frame = NSRect(x: 0, y: 0, width: 600, height: 300)
private let noRange = NSRange(location: NSNotFound, length: 0)

/// The Claude pane as `TerminalPane` sets it up, with a stand-in for the model's hold.
@MainActor
private final class Pane {
  let view = PaddedTerminalView(frame: frame)
  let program: Program
  var terminal: ThemedTerminalView { view.terminal }
  var window: NSWindow { program.window }

  var holding = false
  var keysReachClaude = false
  var taken: [HeldInput.Key] = []
  /// What the pane reported as sent to the terminal.
  var recorded: [HeldInput.Key] = []
  var wakes = 0
  var clipboard: String?
  var clipboardReads = 0

  init(stopped: Bool = false, holding: Bool = false, queued: Bool = false) {
    program = Program(view.terminal, in: view)
    self.holding = holding
    terminal.newlineOnShiftReturn = true
    terminal.clipboardText = { [unowned self] in
      clipboardReads += 1
      return clipboard
    }
    update(stopped: stopped, queued: queued)
  }

  /// The view update that SwiftUI runs after the session's state changes. The view can outlive the pane, because
  /// AppKit keeps a closed window for a moment. A `queued` session's pane is stopped and has no `wake`.
  func update(stopped: Bool, queued: Bool = false) {
    view.capture = TerminalCapture(
      hold: { [weak self] in self?.holding == true ? 1 : nil }, discards: { 0 },
      keysReachClaude: { [weak self] in self?.keysReachClaude ?? false }, showsStopped: { false },
      take: { [weak self] key in
        guard let self else { return }
        taken.append(key)
        // The model starts a hold for these two.
        switch key {
        case .text, .paste: holding = true
        case .newline, .delete, .cancel, .other, .click: break
        }
      },
      passed: { [weak self] in self?.recorded.append($0) })
    view.wake = stopped && !queued ? { [weak self] in self?.wakes += 1 } : nil
    view.stopped = stopped
  }

  /// The keys that the hold got. A hold can start with an empty text before the text of the first key arrives.
  var takenKeys: [HeldInput.Key] { taken.filter { $0 != .text("") } }

  /// Delivers the event as AppKit does: to the monitor when one is installed, and to the terminal unless the monitor
  /// swallows it.
  @discardableResult
  func deliver(_ event: NSEvent) -> NSEvent? {
    let passed = view.monitorsInput ? view.handleMonitored(event) : event
    if let passed, passed.type == .keyDown { terminal.keyDown(with: passed) }
    return passed
  }

  func press(_ key: Press) throws { deliver(try key.event(in: window)) }

  /// Gives the monitor a mouse event at the terminal's center, and expects it to pass on to AppKit.
  func passMouse(_ type: NSEvent.EventType) throws {
    let point = terminal.convert(NSPoint(x: terminal.bounds.midX, y: terminal.bounds.midY), to: nil)
    let event = try #require(NSEvent.mouse(type, at: point, in: window))
    #expect(view.handleMonitored(event) === event)
  }

  func compose(_ text: String) {
    terminal.setMarkedText(
      text, selectedRange: NSRange(location: text.utf16.count, length: 0), replacementRange: noRange)
  }
}

/// A key as AppKit reports it.
struct Press: Sendable, CustomTestStringConvertible {
  let testDescription: String
  var characters: String
  var plain: String?
  var code: UInt16
  var flags: NSEvent.ModifierFlags = []
  /// What a hold gets for the key, or nil when the plan doesn't say.
  var held: HeldInput.Key?
  /// Whether the key sends bytes on a running pane, or false when that depends on the Mac's key bindings.
  var sends = true

  init(
    _ name: String, _ characters: String, _ plain: String? = nil, code: UInt16, _ flags: NSEvent.ModifierFlags = [],
    held: HeldInput.Key?, sends: Bool = true
  ) {
    testDescription = name
    self.characters = characters
    self.plain = plain
    self.code = code
    self.flags = flags
    self.held = held
    self.sends = sends
  }

  /// The key code comes from this Mac's keyboard layout for a key that types a character outside the keypad.
  @MainActor func event(in window: NSWindow) throws -> NSEvent {
    var code = code
    if let scalar = (plain ?? characters).unicodeScalars.first, (0x21...0x7E).contains(scalar.value),
      !flags.contains(.numericPad)
    {
      let found = TerminalSelfTest.code(for: String(scalar).lowercased())
      if found != 0 { code = found }
    }
    return try #require(
      NSEvent.key(.keyDown, characters, ignoringModifiers: plain, code: code, flags: flags, in: window))
  }

  static let functionKey: NSEvent.ModifierFlags = .function
  static let arrow: NSEvent.ModifierFlags = [.function, .numericPad]

  static let letter = Press("a", "a", code: 0, held: .text("a"))
  static let returnKey = Press("Return", "\r", code: 36, held: .other)
  static let keypadEnter = Press("keypad Enter", "\u{3}", code: 76, .numericPad, held: .other)
  static let shiftKeypadEnter = Press(
    "Shift+keypad Enter", "\u{3}", code: 76, [.shift, .numericPad], held: .other)
  static let shiftReturn = Press("Shift+Return", "\r", code: 36, .shift, held: .newline)
  static let escape = Press("Esc", "\u{1B}", code: 53, held: .cancel)
  static let delete = Press("Delete", "\u{7F}", code: 51, held: .delete)
  static let tab = Press("Tab", "\t", code: 48, held: .other)
  static let up = Press("up", "\u{F700}", code: 126, arrow, held: .other)
  static let controlC = Press("Ctrl-C", "\u{3}", "c", code: 8, .control, held: .cancel)
  static let commandV = Press("⌘V", "v", code: 9, .command, held: nil, sends: false)
  static let deadKey = Press("a dead key", "", "´", code: 39, held: nil, sends: false)
  static let commandPeriod = Press("⌘.", ".", code: 47, .command, held: nil, sends: false)

  static let text: [Press] = [
    letter,
    Press("A", "A", code: 0, .shift, held: .text("A")),
    Press("é", "é", "e", code: 14, held: .text("é")),
    Press("Space", " ", code: 49, held: .text(" ")),
    Press("1", "1", code: 18, held: .text("1")),
    Press("keypad 5", "5", code: 87, .numericPad, held: .text("5")),
    Press("keypad +", "+", code: 69, .numericPad, held: .text("+")),
  ]

  static let other: [Press] = [
    returnKey, keypadEnter, shiftReturn, escape, delete, tab, up, controlC,
    shiftKeypadEnter,
    Press("Shift+Tab", "\u{19}", code: 48, .shift, held: .other),
    Press("down", "\u{F701}", code: 125, arrow, held: .other),
    Press("left", "\u{F702}", code: 123, arrow, held: .other),
    Press("right", "\u{F703}", code: 124, arrow, held: .other),
    Press("Home", "\u{F729}", code: 115, functionKey, held: .other),
    Press("End", "\u{F72B}", code: 119, functionKey, held: .other),
    Press("Page Up", "\u{F72C}", code: 116, functionKey, held: .other, sends: false),
    Press("Page Down", "\u{F72D}", code: 121, functionKey, held: .other, sends: false),
    Press("forward delete", "\u{F728}", code: 117, functionKey, held: nil),
    Press("F1", "\u{F704}", code: 122, functionKey, held: .other),
    Press("F5", "\u{F708}", code: 96, functionKey, held: .other),
    Press("Option+Return", "\r", code: 36, .option, held: nil),
    Press("Option+b", "∫", "b", code: 11, .option, held: .other),
    Press("Option+left", "\u{F702}", code: 123, arrow.union(.option), held: .other),
    Press("Option+Delete", "\u{7F}", code: 51, .option, held: nil),
    Press("Ctrl-D", "\u{4}", "d", code: 2, .control, held: .other),
    Press("Ctrl-J", "\u{A}", "j", code: 38, .control, held: nil),
    Press("Ctrl-M", "\u{D}", "m", code: 46, .control, held: nil),
    Press("Ctrl-[", "\u{1B}", "[", code: 33, .control, held: nil),
  ]

  /// ⌘ keys that no menu takes.
  static let command: [Press] = [
    commandPeriod, commandV,
    Press("⌘k", "k", code: 40, .command, held: nil, sends: false),
    Press("⌘Return", "\r", code: 36, .command, held: nil, sends: false),
    Press("⌘Delete", "\u{7F}", code: 51, .command, held: nil, sends: false),
    Press("⌘left", "\u{F702}", code: 123, arrow.union(.command), held: nil, sends: false),
  ]

  static let all = text + other + command
}

/// How the pane's program asked for keys. Under the kitty keyboard protocol, SwiftTerm sends some keys itself.
enum CaptureKeyMode: CaseIterable {
  case legacy, kitty

  @MainActor func set(on terminal: TerminalView) {
    if self == .kitty { terminal.feed(text: "\u{1B}[>1u") }
    #expect(terminal.keyboardEnhancementFlags.isEmpty == (self == .legacy))
  }
}

/// Runs `body` with the terminal view of the pane that `root` draws in a window.
@MainActor
private func withHostedPane<T>(_ root: some View, _ body: (PaddedTerminalView) throws -> T) throws -> T {
  let host = NSHostingView(rootView: root)
  let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
  window.isReleasedWhenClosed = false
  window.contentView = host
  defer { window.close() }
  host.layoutSubtreeIfNeeded()
  let view = try #require(host.firstDescendant(PaddedTerminalView.self))
  defer {
    view.stopMonitor()
    view.terminal.terminate()
  }
  return try body(view)
}

/// While sbd has not yet typed the held text, a byte that reaches the pane can answer a dialog.
@MainActor
@Suite(.timeLimit(.minutes(2))) struct TerminalCaptureTests {
  // MARK: A running pane

  /// The list can show that claude stopped before the pane redraws, and the monitor must take the next key then.
  @Test func aRunningPaneWithACaptureInstallsTheMonitor() {
    let pane = Pane()
    defer { pane.program.close() }

    #expect(pane.view.monitorsInput)
  }

  @Test func aPaneWithoutACaptureInstallsNoMonitor() {
    let pane = Pane()
    defer { pane.program.close() }

    pane.view.capture = nil

    #expect(!pane.view.monitorsInput)
  }

  /// The reference is SwiftTerm's own view, which has none of the overrides.
  @Test(arguments: CaptureKeyMode.allCases)
  func aRunningPaneSendsTheSameBytesAsAPlainTerminalForEveryKey(_ mode: CaptureKeyMode) async throws {
    let pane = Pane()
    let plain = LocalProcessTerminalView(frame: frame)
    let reference = Program(plain, in: plain)
    defer {
      pane.program.close()
      reference.close()
    }
    try await pane.program.start()
    try await reference.start()
    mode.set(on: pane.terminal)
    mode.set(on: plain)

    for key in Press.all where !(mode == .legacy && key.testDescription == Press.shiftReturn.testDescription) {
      let expected = try await reference.bytes { plain.keyDown(with: try key.event(in: reference.window)) }
      let event = try key.event(in: pane.window)
      let sent = try await pane.program.bytes {
        #expect(pane.view.handleMonitored(event) === event, "\(key.testDescription)")
        pane.terminal.keyDown(with: event)
      }

      #expect(sent == expected, "\(key.testDescription)")
      // A program that gets nothing would make the tests of a hold pass too.
      if key.sends { #expect(!sent.isEmpty, "\(key.testDescription)") }
    }
    #expect(pane.taken.isEmpty)
    #expect(pane.view.monitorsInput)
  }

  /// Claude Code reads ESC CR as a new line in its prompt.
  @Test func shiftReturnInARunningPaneSendsANewLine() async throws {
    let pane = Pane()
    defer { pane.program.close() }
    try await pane.program.start()

    let sent = try await pane.program.bytes { try pane.press(.shiftReturn) }

    #expect(sent == "\u{1B}\r")
  }

  /// Dictation and input methods call `insertText` with no key event.
  @Test(arguments: ["a", "héllo wörld", "日本", "two\nlines", "tab\t", ""])
  func aRunningPaneSendsInsertedTextUnchanged(_ text: String) async throws {
    let pane = Pane()
    defer { pane.program.close() }
    try await pane.program.start()

    let sent = try await pane.program.bytes { pane.terminal.insertText(text, replacementRange: noRange) }

    #expect(sent == text)
    #expect(pane.taken.isEmpty)
  }

  /// SwiftTerm pastes from the user's clipboard. This pane has no program, so that text goes nowhere. The one read is
  /// for the record of what went to the terminal.
  @Test func aPasteIntoARunningPaneEndsTheMarkedTextAndReadsTheClipboardOnce() {
    let pane = Pane()
    defer { pane.program.close() }
    pane.clipboard = "from the test"
    pane.compose("´")

    pane.terminal.paste(self)

    // SwiftTerm's paste ends the marked text.
    #expect(!pane.terminal.hasMarkedText())
    #expect(pane.taken.isEmpty)
    #expect(pane.clipboardReads == 1)
    #expect(pane.recorded == [.paste("from the test")])
    #expect(pane.wakes == 0)
  }

  /// What the clipboard holds when the user pastes into a running pane.
  struct Clipboard: Sendable, CustomTestStringConvertible {
    var text: String?
    /// Whether the program asked for bracketed pastes, as claude does.
    var bracketed = false
    /// Whether an input method composes text when the paste arrives.
    var composing = false

    var recorded: [HeldInput.Key] { text.flatMap { $0.isEmpty ? nil : [.paste($0)] } ?? [] }

    var testDescription: String {
      "\(text.map { "\"\($0)\"" } ?? "no text")\(bracketed ? ", bracketed" : "")\(composing ? ", composing" : "")"
    }
  }

  /// SwiftTerm's own `paste` reads the clipboard of this Mac, which a test must not change. So the reference is its
  /// `pasteText` on a view without the overrides. The program gets the stub's text only when the pane read the
  /// clipboard once, for the program and for the record.
  @Test(arguments: [
    Clipboard(text: "fix the build"),
    Clipboard(text: "fix the build", bracketed: true),
    Clipboard(text: "one\ntwo"),
    Clipboard(text: "one\ntwo", bracketed: true),
    Clipboard(text: "private note", bracketed: true, composing: true),
    Clipboard(text: ""),
    Clipboard(text: "", bracketed: true),
    Clipboard(text: nil),
    Clipboard(text: nil, bracketed: true),
  ])
  func aPasteIntoARunningPaneSendsAndRecordsTheOneTextThatItRead(_ clipboard: Clipboard) async throws {
    let pane = Pane()
    let plain = LocalProcessTerminalView(frame: frame)
    let reference = Program(plain, in: plain)
    defer {
      pane.program.close()
      reference.close()
    }
    try await pane.program.start()
    try await reference.start()
    if clipboard.bracketed {
      pane.terminal.feed(text: "\u{1B}[?2004h")
      plain.feed(text: "\u{1B}[?2004h")
    }
    pane.clipboard = clipboard.text
    if clipboard.composing { pane.compose("´") }

    let expected = try await reference.bytes { plain.pasteText(clipboard.text ?? "") }
    let sent = try await pane.program.bytes { pane.terminal.paste(self) }

    #expect(sent == expected)
    if let text = clipboard.text, !text.isEmpty { #expect(!sent.isEmpty) }
    #expect(pane.recorded == clipboard.recorded)
    #expect(pane.taken.isEmpty)
    #expect(pane.clipboardReads == 1)
    #expect(!pane.terminal.hasMarkedText())
  }

  /// A hold takes the app's own read, and the program gets nothing.
  @Test func aPasteIntoAHoldTakesTheClipboard() {
    let pane = Pane(stopped: true, holding: true)
    defer { pane.program.close() }
    pane.clipboard = "fix the build"

    pane.terminal.paste(self)

    #expect(pane.taken == [.paste("fix the build")])
    #expect(pane.recorded.isEmpty)
    #expect(pane.clipboardReads == 1)
  }

  /// SwiftTerm keeps a key whose text it expects, and encodes the next single character as that key. A key that
  /// arrives during a hold stays so, because the hold takes its text. SwiftTerm's own paste forgets the key.
  @Test func aPasteIntoARunningPaneForgetsTheKeyThatWaitsForItsText() async throws {
    let pane = Pane(holding: true)
    defer { pane.program.close() }
    try await pane.program.start()
    // Kitty `reportAllKeys` without `reportText`.
    pane.terminal.feed(text: "\u{1B}[>8u")
    pane.clipboard = "fix the build"
    pane.terminal.keyDown(with: try Press.letter.event(in: pane.window))
    pane.holding = false

    let pasted = try await pane.program.bytes { pane.terminal.paste(self) }
    let sent = try await pane.program.bytes { pane.terminal.insertText("é", replacementRange: noRange) }

    #expect(pasted == "fix the build")
    #expect(sent == "é")
  }

  @Test func composingInARunningPaneSendsTheCommittedText() async throws {
    let pane = Pane()
    defer { pane.program.close() }
    try await pane.program.start()

    let sent = try await pane.program.bytes {
      pane.compose("に")
      pane.terminal.insertText("日", replacementRange: noRange)
    }

    #expect(sent == "日")
    #expect(!pane.terminal.hasMarkedText())
    #expect(pane.taken.isEmpty)
  }

  // MARK: What went to the terminal

  /// The reference is a legacy pane, whose program gets the text of each key as it is. Under the kitty keyboard
  /// protocol a keypad key can arrive as an escape sequence.
  @Test(arguments: CaptureKeyMode.allCases)
  func eachTextKeyInARunningPaneIsRecordedOnceAsTheTextOfTheKey(_ mode: CaptureKeyMode) async throws {
    let legacy = Pane()
    let pane = Pane()
    defer {
      legacy.program.close()
      pane.program.close()
    }
    try await legacy.program.start()
    try await pane.program.start()
    mode.set(on: pane.terminal)

    for key in Press.text {
      let text = try await legacy.program.bytes { try legacy.press(key) }
      pane.recorded = []
      let sent = try await pane.program.bytes { try pane.press(key) }

      #expect(!text.isEmpty, "\(key.testDescription)")
      #expect(!sent.isEmpty, "\(key.testDescription)")
      #expect(pane.recorded == [.text(text)], "\(key.testDescription)")
    }
    #expect(pane.taken.isEmpty)
  }

  @Test(arguments: CaptureKeyMode.allCases)
  func returnsAndDeleteInARunningPaneAreRecordedAsEdits(_ mode: CaptureKeyMode) async throws {
    let pane = Pane()
    defer { pane.program.close() }
    try await pane.program.start()
    mode.set(on: pane.terminal)

    // Claude Code reads Option+Return as a new line.
    let optionReturn = Press("Option+Return", "\r", code: 36, .option, held: nil)
    let returns = [Press.returnKey, .shiftReturn, .keypadEnter, .shiftKeypadEnter, optionReturn]
    for key in returns + [.delete] { try pane.press(key) }

    #expect(pane.recorded == returns.map { _ in HeldInput.Key.newline } + [.delete])
  }

  /// Esc and Ctrl-C can interrupt a turn or wake a frozen pane, so they don't discard what the user typed.
  @Test(arguments: CaptureKeyMode.allCases)
  func noOtherKeyInARunningPaneIsRecorded(_ mode: CaptureKeyMode) async throws {
    let pane = Pane()
    defer { pane.program.close() }
    try await pane.program.start()
    mode.set(on: pane.terminal)
    let edits =
      [Press.returnKey, .shiftReturn, .keypadEnter, .shiftKeypadEnter, .delete].map(\.testDescription)
      + ["Option+Return"]

    for key in Press.other + Press.command where !edits.contains(key.testDescription) {
      try pane.press(key)
      #expect(pane.recorded.isEmpty, "\(key.testDescription)")
      pane.recorded = []
    }
  }

  @Test(arguments: ["hello", "日本", "two\nlines"])
  func dictationInARunningPaneIsRecordedOnce(_ text: String) async throws {
    let pane = Pane()
    defer { pane.program.close() }
    try await pane.program.start()

    let sent = try await pane.program.bytes { pane.terminal.insertText(text, replacementRange: noRange) }

    #expect(sent == text)
    #expect(pane.recorded == [.text(text)])
  }

  @Test(arguments: CaptureKeyMode.allCases)
  func aCommitInARunningPaneIsRecordedOnce(_ mode: CaptureKeyMode) async throws {
    let pane = Pane()
    defer { pane.program.close() }
    try await pane.program.start()
    mode.set(on: pane.terminal)

    let sent = try await pane.program.bytes {
      pane.compose("に")
      pane.terminal.insertText("日", replacementRange: noRange)
    }

    #expect(sent == "日")
    #expect(pane.recorded == [.text("日")])
  }

  /// While an input method composes, the key's text comes through `insertText`.
  @Test(arguments: CaptureKeyMode.allCases)
  func aKeypadKeyDuringMarkedTextIsRecordedOnce(_ mode: CaptureKeyMode) async throws {
    let pane = Pane()
    defer { pane.program.close() }
    try await pane.program.start()
    mode.set(on: pane.terminal)
    let keypad5 = try #require(Press.text.first { $0.testDescription == "keypad 5" })
    pane.compose("´")

    let sent = try await pane.program.bytes { try pane.press(keypad5) }

    #expect(!sent.isEmpty)
    #expect(pane.recorded == [.text(sent)])
  }

  /// The input method takes these keys, and they edit the text that it composes.
  @Test(arguments: [Press.returnKey, .keypadEnter, .shiftReturn, .delete])
  func anEditDuringMarkedTextIsNotRecorded(_ key: Press) throws {
    let pane = Pane()
    defer { pane.program.close() }
    pane.compose("´")

    #expect(pane.view.handleMonitored(try key.event(in: pane.window)) != nil)

    #expect(pane.recorded.isEmpty)
  }

  @Test(arguments: [nil, ""] as [String?])
  func aPasteOfNoTextInARunningPaneIsNotRecorded(_ clipboard: String?) {
    let pane = Pane()
    defer { pane.program.close() }
    pane.clipboard = clipboard

    pane.terminal.paste(self)

    #expect(pane.recorded.isEmpty)
  }

  @Test func anInsertIntoARunningPaneIsRecordedOnce() async throws {
    let pane = Pane()
    defer { pane.program.close() }
    try await pane.program.start()
    let insert = TerminalInsert(text: "What needs me?", conversation: "a", afterStart: false)
    var done = false

    let sent = try await pane.program.bytes {
      pane.view.setInsert({ insert }, then: { done = true })
      await settle { done }
    }

    #expect(sent == insert.text)
    #expect(pane.recorded == [.paste(insert.text)])
  }

  @Test func nothingIsRecordedDuringAHold() async throws {
    let pane = Pane(holding: true)
    defer { pane.program.close() }
    try await pane.program.start()
    pane.clipboard = "one\ntwo"

    for key in Press.all { try pane.press(key) }
    pane.terminal.insertText("日本", replacementRange: noRange)
    pane.terminal.paste(self)
    #expect(drop("dropped text", on: pane))

    #expect(!pane.taken.isEmpty)
    #expect(pane.recorded.isEmpty)
  }

  /// tmux drops the keys that pass, and the text starts a hold.
  @Test(arguments: Press.text + [Press.returnKey, .keypadEnter, .shiftReturn, .escape, .delete, .tab, .up, .controlC])
  func noKeyInAStoppedPaneIsRecorded(_ key: Press) throws {
    let pane = Pane(stopped: true)
    defer { pane.program.close() }

    try pane.press(key)

    #expect(pane.recorded.isEmpty)
  }

  @Test func aPasteAndDictationInAStoppedPaneAreNotRecorded() {
    for dictates in [false, true] {
      let pane = Pane(stopped: true)
      defer { pane.program.close() }
      pane.clipboard = "one\ntwo"

      if dictates { pane.terminal.insertText("hello", replacementRange: noRange) } else { pane.terminal.paste(self) }

      #expect(pane.holding)
      #expect(pane.recorded.isEmpty)
    }
  }

  @Test func keysForAnotherViewAreNotRecorded() throws {
    let pane = Pane()
    defer { pane.program.close() }
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
    pane.window.contentView?.addSubview(field)
    try #require(pane.window.makeFirstResponder(field))

    for key in Press.text + [.returnKey, .delete] {
      _ = pane.view.handleMonitored(try key.event(in: pane.window))
    }

    #expect(pane.recorded.isEmpty)
  }

  /// The shell and Codex panes have no capture.
  @Test func aPaneWithoutACaptureRecordsNothingAndSendsItsInput() async throws {
    let pane = Pane()
    defer { pane.program.close() }
    try await pane.program.start()
    pane.view.capture = nil

    let sent = try await pane.program.bytes {
      for key in [Press.letter, .returnKey] { try pane.press(key) }
      pane.terminal.insertText("日本", replacementRange: noRange)
      #expect(drop("dropped text", on: pane))
    }

    #expect(sent == "a\r日本dropped text")
    #expect(pane.recorded.isEmpty)
    #expect(pane.taken.isEmpty)
  }

  // MARK: The monitor

  @Test func aPaneWithoutACaptureHasTheMonitorOnlyWhileItIsStopped() {
    let pane = Pane(stopped: true)
    defer { pane.program.close() }
    pane.view.capture = nil
    #expect(pane.view.monitorsInput)

    pane.view.stopped = false

    #expect(!pane.view.monitorsInput)
  }

  /// A queued session's pane has no wake action. Without the monitor, its keys would vanish.
  @Test func aHostedStoppedPaneWithoutAWakeActionMonitorsInput() throws {
    let monitors = try withHostedPane(TerminalPane(command: ["/bin/cat"], stopped: true)) { $0.monitorsInput }

    #expect(monitors)
  }

  /// The list shows that claude runs before sbd has typed the text.
  @Test func aHoldTakesTheKeysWhenWakeGoesAwayAndTheMonitorOutlastsIt() throws {
    let pane = Pane(stopped: true)
    defer { pane.program.close() }
    try pane.press(.letter)

    pane.update(stopped: false)

    #expect(pane.view.monitorsInput)
    try pane.press(.letter)
    #expect(pane.takenKeys == [.text("a"), .text("a")])

    pane.holding = false
    pane.update(stopped: false)
    #expect(pane.view.monitorsInput)
  }

  /// Keys for a message field must not go to the held text.
  @Test(arguments: [true, false])
  func aKeyForAnotherViewPassesUnchanged(holding: Bool) throws {
    let pane = Pane(stopped: true, holding: holding)
    defer { pane.program.close() }
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
    pane.window.contentView?.addSubview(field)
    try #require(pane.window.makeFirstResponder(field))

    for key in [Press.letter, .returnKey, .escape] {
      let event = try key.event(in: pane.window)
      #expect(pane.view.handleMonitored(event) === event)
    }

    #expect(pane.taken.isEmpty)
    #expect(pane.wakes == 0)
  }

  @Test(arguments: [true, false])
  func aKeyInAnotherWindowPassesUnchanged(holding: Bool) throws {
    let pane = Pane(stopped: true, holding: holding)
    let other = Pane()
    defer {
      pane.program.close()
      other.program.close()
    }
    let event = try Press.letter.event(in: other.window)

    #expect(pane.view.handleMonitored(event) === event)
    #expect(pane.taken.isEmpty)
    #expect(pane.wakes == 0)
  }

  // MARK: A stopped pane with no hold

  @Test(arguments: Press.text)
  func aTextKeyInAStoppedPaneIsTakenOnceAndSendsNothing(_ key: Press) async throws {
    let pane = Pane(stopped: true)
    defer { pane.program.close() }
    try await pane.program.start()

    let held = try #require(key.held)

    let sent = try await pane.program.bytes { try pane.press(key) }

    #expect(sent == "")
    #expect(pane.takenKeys == [held])
    #expect(!pane.terminal.hasMarkedText())
  }

  /// AppKit reports a dead key with no characters. The next key must find a hold.
  @Test func aDeadKeyInAStoppedPaneStartsAnEmptyHold() async throws {
    let pane = Pane(stopped: true)
    defer { pane.program.close() }
    try await pane.program.start()

    let sent = try await pane.program.bytes { try pane.press(.deadKey) }

    #expect(sent == "")
    #expect(pane.taken.first == .text(""))
    #expect(pane.holding)
  }

  /// tmux drops a key that reaches a stopped pane.
  @Test(arguments: [Press.returnKey, .keypadEnter, .shiftReturn, .escape, .delete, .tab, .up, .controlC])
  func anotherKeyInAStoppedPaneWakesAndPasses(_ key: Press) throws {
    let pane = Pane(stopped: true)
    defer { pane.program.close() }
    let event = try key.event(in: pane.window)

    #expect(pane.view.handleMonitored(event) === event)
    #expect(pane.wakes == 1)
    #expect(!pane.holding)
  }

  @Test(arguments: Press.command)
  func aCommandKeyInAStoppedPaneDoesNotWake(_ key: Press) throws {
    let pane = Pane(stopped: true)
    defer { pane.program.close() }
    let event = try key.event(in: pane.window)

    #expect(pane.view.handleMonitored(event) === event)
    #expect(pane.wakes == 0)
    #expect(pane.taken.isEmpty)
  }

  @Test func aPasteInAStoppedPaneIsTakenAndSendsNothing() async throws {
    let pane = Pane(stopped: true)
    defer { pane.program.close() }
    try await pane.program.start()
    pane.clipboard = "one\ntwo"

    let sent = try await pane.program.bytes { pane.terminal.paste(self) }

    #expect(sent == "")
    #expect(pane.takenKeys == [.paste("one\ntwo")])
  }

  @Test(arguments: [nil, ""] as [String?], [true, false])
  func aPasteOfNoTextDoesNothing(clipboard: String?, holding: Bool) async throws {
    let pane = Pane(stopped: true, holding: holding)
    defer { pane.program.close() }
    try await pane.program.start()
    pane.clipboard = clipboard

    let sent = try await pane.program.bytes { pane.terminal.paste(self) }

    #expect(sent == "")
    #expect(pane.taken.isEmpty)
    #expect(pane.wakes == 0)
  }

  // MARK: A pane whose start is queued

  @Test func aQueuedPaneInstallsTheMonitor() {
    let pane = Pane(stopped: true, queued: true)
    defer { pane.program.close() }

    #expect(pane.view.wake == nil)
    #expect(pane.view.monitorsInput)
  }

  @Test(arguments: Press.text)
  func aTextKeyInAQueuedPaneIsTakenAndSendsNothing(_ key: Press) async throws {
    let pane = Pane(stopped: true, queued: true)
    defer { pane.program.close() }
    try await pane.program.start()
    let held = try #require(key.held)

    let sent = try await pane.program.bytes { try pane.press(key) }

    #expect(sent == "")
    #expect(pane.takenKeys == [held])
  }

  @Test func aPasteInAQueuedPaneIsTakenAndSendsNothing() async throws {
    let pane = Pane(stopped: true, queued: true)
    defer { pane.program.close() }
    try await pane.program.start()
    pane.clipboard = "one\ntwo"

    let sent = try await pane.program.bytes { pane.terminal.paste(self) }

    #expect(sent == "")
    #expect(pane.takenKeys == [.paste("one\ntwo")])
  }

  /// tmux drops a key that reaches a stopped pane.
  @Test(arguments: [Press.returnKey, .keypadEnter, .shiftReturn, .escape, .delete, .tab, .up, .controlC])
  func anotherKeyInAQueuedPanePassesAndStartsNoHold(_ key: Press) throws {
    let pane = Pane(stopped: true, queued: true)
    defer { pane.program.close() }
    let event = try key.event(in: pane.window)

    #expect(pane.view.handleMonitored(event) === event)
    #expect(pane.taken.isEmpty)
    #expect(!pane.holding)
    #expect(pane.wakes == 0)
  }

  @Test func aClickInAQueuedPanePassesAndStartsNoHold() throws {
    let pane = Pane(stopped: true, queued: true)
    defer { pane.program.close() }

    try pane.passMouse(.leftMouseDown)
    try pane.passMouse(.leftMouseUp)

    #expect(pane.taken.isEmpty)
    #expect(pane.wakes == 0)
  }

  /// A Codex pane has no capture, because sbd refuses held text for Codex.
  @Test(arguments: [Press.letter, .returnKey])
  func aKeyInAQueuedPaneWithoutACapturePasses(_ key: Press) throws {
    let pane = Pane(stopped: true, queued: true)
    defer { pane.program.close() }
    pane.view.capture = nil
    let event = try key.event(in: pane.window)

    #expect(pane.view.handleMonitored(event) === event)
    #expect(pane.taken.isEmpty)
    #expect(pane.wakes == 0)
  }

  // MARK: During a hold

  /// The pane can be stopped or running, because the list can show claude before sbd has typed.
  @Test(arguments: CaptureKeyMode.allCases, [true, false])
  func noKeySendsBytesDuringAHold(mode: CaptureKeyMode, stopped: Bool) async throws {
    let pane = Pane(stopped: stopped, holding: true)
    defer { pane.program.close() }
    try await pane.program.start()
    mode.set(on: pane.terminal)
    #expect(pane.view.monitorsInput)

    // The dead key is last, because it can leave marked text.
    for key in Press.all + [Press.deadKey] {
      let sent = try await pane.program.bytes { try pane.press(key) }
      #expect(sent == "", "\(key.testDescription)")
    }
  }

  @Test(arguments: Press.text + Press.other)
  func theMonitorSwallowsAKeyDuringAHoldAndGivesItToTheHold(_ key: Press) throws {
    let pane = Pane(holding: true)
    defer { pane.program.close() }

    let event = try key.event(in: pane.window)

    #expect(pane.view.handleMonitored(event) == nil)
    if let held = key.held { #expect(pane.takenKeys == [held]) }
  }

  /// Under the kitty keyboard protocol, SwiftTerm also reports modifier keys and the release of a key.
  @Test func noModifierOrReleaseSendsBytesDuringAHold() async throws {
    let pane = Pane()
    defer { pane.program.close() }
    try await pane.program.start()
    pane.terminal.feed(text: "\u{1B}[>15u")
    let shift = try #require(NSEvent.key(.flagsChanged, "", code: 56, flags: .shift, in: pane.window))
    let release = try #require(NSEvent.key(.keyUp, "a", code: 0, in: pane.window))
    func deliver() {
      let passed = [shift, release].compactMap { pane.view.monitorsInput ? pane.view.handleMonitored($0) : $0 }
      for event in passed {
        if event.type == .keyUp { pane.terminal.keyUp(with: event) } else { pane.terminal.flagsChanged(with: event) }
      }
    }
    let running = try await pane.program.bytes {
      try pane.press(.letter)
      deliver()
    }
    #expect(!running.isEmpty)
    try pane.press(.letter)
    pane.holding = true
    pane.update(stopped: false)

    let sent = try await pane.program.bytes { deliver() }

    #expect(sent == "")
  }

  /// ⌘-hover over a link reads the modifier keys.
  @Test func modifiersReachTheTerminalDuringAHoldWithoutTheKittyProtocol() throws {
    let pane = Pane(holding: true)
    defer { pane.program.close() }
    let event = try #require(NSEvent.key(.flagsChanged, "", code: 55, flags: .command, in: pane.window))

    #expect(pane.view.handleMonitored(event) === event)
  }

  /// AppKit runs the installed monitor for an event that the app sends itself. The event stays in this process.
  @Test func theInstalledMonitorTakesAKeyAndAppKitDropsIt() async throws {
    let pane = Pane(holding: true)
    defer { pane.program.close() }
    try await pane.program.start()
    let event = try Press.letter.event(in: pane.window)

    let sent = try await pane.program.bytes { NSApp.sendEvent(event) }

    #expect(pane.takenKeys == [.text("a")])
    #expect(sent == "")
  }

  /// The menu takes ⌘V after the monitor returns it.
  @Test(arguments: [Press.commandV, .commandPeriod])
  func theMonitorReturnsACommandKeyDuringAHold(_ key: Press) throws {
    let pane = Pane(holding: true)
    defer { pane.program.close() }
    let event = try key.event(in: pane.window)

    #expect(pane.view.handleMonitored(event) === event)
    #expect(pane.taken.isEmpty)
  }

  /// AppKit turns ⌘. into `cancelOperation`, for which SwiftTerm sends ESC. A dialog reads that as an answer.
  @Test func aCommandKeyThatReachesTheTerminalDuringAHoldSendsNothing() async throws {
    let pane = Pane(holding: true)
    defer { pane.program.close() }
    try await pane.program.start()

    for key in Press.command {
      let event = try key.event(in: pane.window)
      let sent = try await pane.program.bytes {
        pane.terminal.interpretKeyEvents([event])
        pane.terminal.keyDown(with: event)
      }
      #expect(sent == "", "\(key.testDescription)")
    }
  }

  @Test(arguments: ["hello", "日本", "two\nlines"])
  func dictationDuringAHoldGoesToTheHold(_ text: String) async throws {
    let pane = Pane(holding: true)
    defer { pane.program.close() }
    try await pane.program.start()

    let sent = try await pane.program.bytes { pane.terminal.insertText(text, replacementRange: noRange) }

    #expect(sent == "")
    #expect(pane.takenKeys == [.text(text)])
  }

  @Test func dictationInAStoppedPaneStartsAHold() async throws {
    let pane = Pane(stopped: true)
    defer { pane.program.close() }
    try await pane.program.start()

    let sent = try await pane.program.bytes { pane.terminal.insertText("hello", replacementRange: noRange) }

    #expect(sent == "")
    #expect(pane.takenKeys == [.text("hello")])
  }

  @Test func aPasteDuringAHoldGoesToTheHold() async throws {
    let pane = Pane(holding: true)
    defer { pane.program.close() }
    try await pane.program.start()
    pane.clipboard = "one\ntwo"

    let sent = try await pane.program.bytes { pane.terminal.paste(self) }

    #expect(sent == "")
    #expect(pane.takenKeys == [.paste("one\ntwo")])
  }

  /// The user's key bindings can give a command such as `insertNewline:` to a key that types text, and SwiftTerm
  /// sends bytes for a command. AppKit gives that command to the Return character, which stands for such a key here.
  @Test func aHeldKeyThatAppKitBindsToACommandSendsNothing() async throws {
    let pane = Pane(holding: true)
    defer { pane.program.close() }
    try await pane.program.start()
    let event = try Press.returnKey.event(in: pane.window)

    let sent = try await pane.program.bytes { pane.terminal.interpretHeldKey(event) }

    #expect(sent == "")
  }

  // MARK: Marked text during a hold

  @Test(arguments: [Press.returnKey, .keypadEnter])
  func returnCommitsTheMarkedTextToTheHold(_ key: Press) async throws {
    let pane = Pane(holding: true)
    defer { pane.program.close() }
    try await pane.program.start()
    pane.compose("日本")

    let sent = try await pane.program.bytes { try pane.press(key) }

    #expect(sent == "")
    #expect(pane.takenKeys == [.text("日本")])
    #expect(!pane.terminal.hasMarkedText())
  }

  /// A dead key can outlive the hold that it was typed in. The input method commits it for a Return, and SwiftTerm
  /// would then send a CR.
  @Test(arguments: [Press.returnKey, .keypadEnter])
  func returnInAStoppedPaneWithMarkedTextStartsAHoldAndSendsNothing(_ key: Press) async throws {
    let pane = Pane(stopped: true)
    defer { pane.program.close() }
    try await pane.program.start()
    pane.compose("´")

    let sent = try await pane.program.bytes { try pane.press(key) }

    #expect(sent == "")
    #expect(pane.holding)
    #expect(pane.takenKeys == [.text("´")])
    #expect(!pane.terminal.hasMarkedText())
  }

  /// Esc and Delete belong to the text that the user composes, so the held text stays.
  @Test(arguments: [Press.escape, .delete])
  func escAndDeleteDropOnlyTheMarkedText(_ key: Press) async throws {
    let pane = Pane(holding: true)
    defer { pane.program.close() }
    try await pane.program.start()
    pane.compose("´")

    let sent = try await pane.program.bytes { try pane.press(key) }

    #expect(sent == "")
    #expect(!pane.terminal.hasMarkedText())
    #expect(pane.takenKeys.isEmpty)
  }

  @Test(arguments: [Press.tab, .up])
  func tabAndArrowsLeaveTheMarkedTextAlone(_ key: Press) async throws {
    let pane = Pane(holding: true)
    defer { pane.program.close() }
    try await pane.program.start()
    pane.compose("に")

    let sent = try await pane.program.bytes { try pane.press(key) }

    #expect(sent == "")
    #expect(pane.terminal.hasMarkedText())
    #expect(pane.taken.filter { $0 != .other }.isEmpty)
  }

  /// SwiftTerm clears the marked text in the `insertText` that the capture replaces.
  @Test func aCommitDuringAHoldEndsTheMarkedText() async throws {
    let pane = Pane(holding: true)
    defer { pane.program.close() }
    try await pane.program.start()
    pane.compose("´")

    let sent = try await pane.program.bytes { pane.terminal.insertText("é", replacementRange: noRange) }

    #expect(sent == "")
    #expect(pane.takenKeys == [.text("é")])
    #expect(!pane.terminal.hasMarkedText())
  }

  // MARK: Clicks and drops

  /// A click ends the time in which a discard swallows keys.
  @Test func aClickDuringAHoldGoesToTheHoldAndWakesAStoppedSession() throws {
    let pane = Pane(stopped: true, holding: true)
    defer { pane.program.close() }

    try pane.passMouse(.leftMouseDown)
    try pane.passMouse(.leftMouseUp)

    #expect(pane.takenKeys == [.click])
    #expect(pane.wakes == 1)
  }

  /// The monitor outlasts the stop, so it must forget a press whose release arrives while claude runs.
  @Test func aPressReleasedWhileClaudeRunsIsNoClickAfterItStops() throws {
    let pane = Pane(stopped: true)
    defer { pane.program.close() }

    try pane.passMouse(.leftMouseDown)
    pane.keysReachClaude = true
    try pane.passMouse(.leftMouseUp)
    pane.keysReachClaude = false
    try pane.passMouse(.leftMouseUp)

    #expect(pane.wakes == 0)
  }

  // MARK: Drops

  private func drop(_ text: String, on pane: Pane) -> Bool {
    let board = NSPasteboard.withUniqueName()
    board.setString(text, forType: .string)
    return pane.view.performDragOperation(DragSimulator.DraggingInfo(window: nil, location: .zero, pasteboard: board))
  }

  /// A drop that went to the terminal would pass the held text on its way to claude's prompt.
  @Test func aDropWhileAHoldCapturesGoesToTheHoldAsAPaste() async throws {
    let pane = Pane(stopped: true, holding: true)
    defer { pane.program.close() }
    try await pane.program.start()

    let sent = try await pane.program.bytes { #expect(drop("dropped text", on: pane)) }

    #expect(sent == "")
    #expect(pane.taken == [.paste("dropped text")])
  }

  @Test func aDropWithoutAHoldGoesToTheTerminal() async throws {
    let pane = Pane()
    defer { pane.program.close() }
    try await pane.program.start()

    let sent = try await pane.program.bytes { #expect(drop("dropped text", on: pane)) }

    #expect(sent == "dropped text")
    #expect(pane.taken.isEmpty)
    #expect(pane.recorded == [.paste("dropped text")])
  }

  // MARK: Right after sbd typed

  /// The view stays `stopped` until the next list, and a second hold would find text in the prompt.
  @Test func keysGoStraightToAPaneThatIsProvenLive() async throws {
    let pane = Pane(stopped: true)
    defer { pane.program.close() }
    try await pane.program.start()
    pane.keysReachClaude = true

    let sent = try await pane.program.bytes {
      for key in [Press.letter, .returnKey, .escape] { try pane.press(key) }
      pane.terminal.insertText("日本", replacementRange: noRange)
    }

    #expect(sent == "a\r\u{1B}日本")
    #expect(pane.taken.isEmpty)
    #expect(pane.wakes == 0)
  }

  @Test func aPasteGoesStraightToAPaneThatIsProvenLive() {
    let pane = Pane(stopped: true)
    defer { pane.program.close() }
    pane.keysReachClaude = true
    pane.clipboard = "from the test"
    pane.compose("´")

    pane.terminal.paste(self)

    // SwiftTerm's paste ends the marked text.
    #expect(!pane.terminal.hasMarkedText())
    #expect(pane.taken.isEmpty)
    #expect(pane.clipboardReads == 1)
    #expect(pane.recorded == [.paste("from the test")])
    #expect(pane.wakes == 0)
  }
}

/// A real pane on a real model, with only sbd replaced.
@MainActor
@Suite(.timeLimit(.minutes(2))) struct TerminalCaptureModelTests {
  let stub = TypeHeldStub()

  func stoppedModel() -> BoardModel {
    let model = appliedModel([stoppedSession()])
    model.send = stub.send
    return model
  }

  private func makePane(on model: BoardModel, queued: Bool = false) -> Pane {
    let pane = Pane()
    pane.view.capture = model.terminalCapture(for: "a")
    pane.view.wake = queued ? nil : { [weak model] in model?.wake("a") }
    pane.view.stopped = true
    model.setClaudePane(pane.view, for: "a")
    return pane
  }

  private static let typed = HeldText.Reply(outcome: .typed, launch: 7, pane: "%1 42")

  /// What sbd got in each `type-held` request: its text, or the number of its Deletes.
  private var typedBySbd: [JSON?] { stub.requests("type-held").map { $0["text"] ?? $0["deletes"] } }

  /// Only sbd types held keys. The pane gets no byte of them during a request, after the reply,
  /// or at the end of the hold. Once a list shows that claude runs, the keys go to the terminal as in any running
  /// pane.
  @Test func heldKeysReachOnlySbdAndLaterKeysGoStraightToTheTerminal() async throws {
    let model = stoppedModel()
    let pane = makePane(on: model)
    defer {
      stub.finish()
      pane.program.close()
    }
    try await pane.program.start()
    try stub.answerHeld(Self.typed)
    stub.hold("type-held")

    let held = try await pane.program.bytes {
      try pane.press(.letter)
      await settle { !stub.requests("type-held").isEmpty }
      try pane.press(.delete)
      try pane.press(Press("b", "b", code: 11, held: .text("b")))
      try pane.press(.shiftReturn)
      pane.clipboard = "x\ny"
      pane.terminal.paste(self)
      #expect(model.held.inputs["a"]?.text == "b\nx\ny")
      stub.release("type-held")
      await settle { model.held.inputs["a"]?.isSettled == true }
      for key in [Press("d", "d", code: 2, held: .text("d")), .returnKey] { try pane.press(key) }
      await settle { model.held.inputs["a"]?.isSettled == true && stub.requests("type-held").count == 4 }
      model.apply(.success([needsItem("a", state: .waiting)]), followups: nil)
    }
    let typed = try await pane.program.bytes {
      for key in [Press("e", "e", code: 14, held: .text("e")), .returnKey] { try pane.press(key) }
    }

    #expect(held == "")
    #expect(typed == "e\r")
    #expect(typedBySbd == ["a", 1, "b\nx\ny", "d"])
    #expect(stub.requests("type-held").map { $0["pane"] } == [nil, "%1 42", "%1 42", "%1 42"])
    #expect(stub.requests("type-held").map { $0["launch"] } == [nil, 7, 7, 7])
    #expect(stub.ops.first == "open")
    #expect(stub.requests("open").count == 1)
  }

  /// claude crashed, and the user types before a list shows the exit. The key after that list starts a hold.
  @Test func keysTypedBetweenACrashAndTheListReachTheCardAndLaterKeysAHold() async throws {
    var running = needsItem("a", state: .waiting)
    running.launch = 1
    let model = appliedModel([running])
    model.send = stub.send
    stub.hold("open")
    let pane = Pane()
    pane.view.capture = model.terminalCapture(for: "a")
    model.setClaudePane(pane.view, for: "a")
    defer {
      stub.finish()
      pane.program.close()
    }
    let crash = nowMs()

    for key in [Press.letter, Press("b", "b", code: 11, held: .text("b"))] { try pane.press(key) }
    var stopped = stoppedSession()
    stopped.launch = 1
    stopped.keysLostSince = crash
    stopped.keysLostEnd = UUID()
    model.apply(.success([stopped]), followups: nil)
    try pane.press(Press("c", "c", code: 8, held: .text("c")))

    #expect(model.held.kept["a"]?.text == "ab")
    #expect(model.held.inputs["a"]?.text == "c")
  }

  /// The view stays `stopped` until a list shows claude running, so the paste belongs to the hold.
  @Test func aPasteRightAfterTypedGoesThroughSbd() async throws {
    let model = stoppedModel()
    let pane = makePane(on: model)
    defer {
      stub.finish()
      pane.program.close()
    }
    try stub.answerHeld(Self.typed)
    try pane.press(.letter)
    await settle { model.held.inputs["a"]?.isSettled == true }
    pane.clipboard = "one\ntwo"

    pane.terminal.paste(self)
    await settle { stub.requests("type-held").count == 2 }

    #expect(pane.clipboardReads == 1)
    #expect(typedBySbd == ["a", "one\ntwo"])
    #expect(stub.requests("open").count == 1)
  }

  /// A pane whose hold sbd has typed, while the list still says that claude is stopped.
  private func settledPane(on model: BoardModel) async throws -> Pane {
    let pane = makePane(on: model)
    try stub.answerHeld(Self.typed)
    try pane.press(.letter)
    await settle { model.held.inputs["a"]?.isSettled == true }
    try #require(model.held.inputs["a"]?.isSettled == true)
    return pane
  }

  /// The hold can't end before a list shows that claude runs, so it tells the user that the key did nothing. The
  /// hold and the text that the user composes stay.
  @Test func aKeyThatASettledHoldDropsShowsANoticeAndKeepsTheHoldAndTheMarkedText() async throws {
    let model = stoppedModel()
    let pane = try await settledPane(on: model)
    defer {
      stub.finish()
      pane.program.close()
    }
    try await pane.program.start()

    let sent = try await pane.program.bytes {
      model.handleHeld(.key(.click), "a")
      #expect(model.held.notices["a"] == nil)
      for key in [Press.returnKey, .escape, .tab, .up] {
        model.held.notices["a"] = nil
        try pane.press(key)
        #expect(model.held.notices["a"] == HeldInput.keyDidNothing, "\(key)")
      }
      pane.compose("に")
      for key in [Press.up, .controlC] {
        model.held.notices["a"] = nil
        try pane.press(key)
        #expect(pane.terminal.hasMarkedText(), "\(key)")
        #expect(model.held.notices["a"] == HeldInput.keyDidNothing, "\(key)")
        #expect(model.held.inputs["a"]?.isSettled == true, "\(key)")
      }
      pane.terminal.dropMarkedText()
    }

    #expect(sent == "")
    #expect(stub.requests("type-held").count == 1)
    // The hold asks for a list of its own once the composition has ended.
    await pause()
    model.apply(.success([needsItem("a", state: .waiting)]), followups: nil)
    #expect(model.held.inputs["a"] == nil)
    #expect(model.held.notices["a"] == nil)
  }

  /// Esc ends the composition, so that key did something.
  @Test func escThatEndsACompositionInASettledHoldShowsNoNotice() async throws {
    let model = stoppedModel()
    let pane = try await settledPane(on: model)
    defer {
      stub.finish()
      pane.program.close()
    }
    pane.compose("に")

    try pane.press(.escape)

    #expect(!pane.terminal.hasMarkedText())
    #expect(model.held.notices["a"] == nil)
    #expect(model.held.inputs["a"]?.isSettled == true)
  }

  /// Lists are ignored while the user composes. A list that the app asked for before the composition ended can be
  /// older than a dialog, so only a later one says who reads the keys.
  @Test func aListFromBeforeACancelledCompositionDoesNotEndASettledHold() async throws {
    let model = stoppedModel()
    let pane = try await settledPane(on: model)
    defer {
      stub.finish()
      pane.program.close()
    }
    pane.compose("に")
    await pause()
    let before = model.beginRefresh()
    model.apply(.success([BoardModelHeldInputTests.atADialog()]), followups: nil, began: before)
    #expect(model.held.inputs["a"]?.isSettled == true)

    pane.terminal.dropMarkedText()
    try await Task.sleep(for: .milliseconds(400))
    model.apply(.success([BoardModelHeldInputTests.atADialog()]), followups: nil, began: before)
    #expect(model.held.inputs["a"]?.isSettled == true)
    model.apply(.success([BoardModelHeldInputTests.atADialog()]), followups: nil)

    #expect(model.held.inputs["a"]?.isQuiet == true)
    #expect(model.held.notices["a"] == nil)
  }

  /// Text that the user composes when the reply arrives belongs to the hold, also when a newer
  /// list shows a claude that runs. That claude can be another one, so the commit goes to sbd with the pane and the
  /// launch of the first part, and never to the terminal.
  @Test func textComposedAcrossAReplyAndANewerListGoesThroughSbd() async throws {
    let model = stoppedModel()
    let pane = makePane(on: model)
    defer {
      stub.finish()
      pane.program.close()
    }
    try await pane.program.start()
    try stub.answerHeld(Self.typed, HeldText.Reply(outcome: .refused, reason: "claude started again after you typed"))
    stub.hold("type-held")

    let sent = try await pane.program.bytes {
      try pane.press(.letter)
      await settle { !stub.requests("type-held").isEmpty }
      pane.compose("に")
      stub.release("type-held")
      await settle { model.held.inputs["a"]?.isSettled == true }
      var replacement = needsItem("a", state: .waiting)
      replacement.claudePid = 43
      model.apply(.success([replacement]), followups: nil)
      #expect(model.terminalCapture(for: "a").captures())
      pane.terminal.insertText("に", replacementRange: noRange)
      await settle { model.held.kept["a"] != nil }
      try pane.press(.returnKey)
    }

    #expect(sent == "")
    #expect(typedBySbd == ["a", "に"])
    #expect(stub.requests("type-held").last?["pane"] == "%1 42")
    #expect(stub.requests("type-held").last?["launch"] == 7)
    #expect(model.held.kept["a"]?.reason.contains("claude started again") == true)
  }

  /// A menu takes ⌘V, so the pane sees no key for the paste.
  @Test func aPasteAsTheFirstInputStartsClaudeAndIsSent() async throws {
    let model = stoppedModel()
    let pane = makePane(on: model)
    defer {
      stub.finish()
      pane.program.close()
    }
    try stub.answerHeld(Self.typed)
    pane.clipboard = "one\ntwo"

    pane.terminal.paste(self)
    await settle { !stub.requests("type-held").isEmpty }

    #expect(stub.ops == ["open", "type-held"])
    #expect(stub.requests("type-held").first?["text"] == "one\ntwo")
  }

  @Test func aRefusedHoldSendsNoByteToThePane() async throws {
    let model = stoppedModel()
    let pane = makePane(on: model)
    defer {
      stub.finish()
      pane.program.close()
    }
    try await pane.program.start()
    try stub.answerHeld(HeldText.Reply(outcome: .refused, reason: "claude shows a dialog"))
    stub.hold("type-held")

    let sent = try await pane.program.bytes {
      try pane.press(.letter)
      await settle { !stub.requests("type-held").isEmpty }
      for key in [Press.letter, .returnKey] { try pane.press(key) }
      stub.release("type-held")
      await settle { model.held.kept["a"] != nil }
      for key in [Press.letter, .returnKey, .escape] { try pane.press(key) }
    }

    #expect(sent == "")
    #expect(model.held.kept["a"] != nil)
    #expect(stub.ops == ["open", "type-held"])
  }

  @Test func nothingIsSentUntilTheUserCommitsTheMarkedText() async throws {
    let model = stoppedModel()
    let pane = makePane(on: model)
    defer {
      stub.finish()
      pane.program.close()
    }
    stub.hold("open")
    try pane.press(.letter)
    pane.compose("´")
    stub.release("open")
    try await Task.sleep(nanoseconds: 1_200_000_000)
    #expect(stub.ops == ["open"])

    pane.terminal.insertText("é", replacementRange: noRange)
    await settle { !stub.requests("type-held").isEmpty }

    #expect(stub.requests("type-held").first?["text"] == "aé")
  }

  /// Text composed at the discard is the end of the discarded text. Text composed after it is new, and only the card
  /// can take it, because a dialog could read it.
  @Test(arguments: [true, false])
  func aDiscardDropsOnlyTheTextThatWasComposedAtIt(composedBefore: Bool) async throws {
    let model = stoppedModel()
    let pane = makePane(on: model)
    defer {
      stub.finish()
      pane.program.close()
    }
    try await pane.program.start()
    try stub.answerHeld(Self.typed)
    stub.hold("type-held")

    let sent = try await pane.program.bytes {
      try pane.press(.letter)
      await settle { !stub.requests("type-held").isEmpty }
      if composedBefore { pane.compose("に") }
      try pane.press(.controlC)
      #expect(!pane.terminal.hasMarkedText())
      #expect(model.held.notices["a"] == nil)
      pane.compose("日")
      stub.release("type-held")
      await settle { model.held.notices["a"] != nil }

      #expect(model.held.notices["a"]?.hasSuffix(HeldInput.composedDiscarded) == composedBefore)
      #expect(pane.terminal.hasMarkedText())
      pane.terminal.insertText("日", replacementRange: noRange)
    }

    #expect(sent == "")
    #expect(model.held.kept["a"]?.text == "日")
    #expect(typedBySbd == ["a"])
  }

  @Test(arguments: HeldInputTests.QuietEnd.allCases)
  func textComposedAfterADiscardOutlastsQuietAndItsCommitIsKept(_ end: HeldInputTests.QuietEnd) async throws {
    let model = stoppedModel()
    let pane = makePane(on: model)
    defer {
      stub.finish()
      pane.program.close()
    }
    try await pane.program.start()
    stub.hold("open")

    let sent = try await pane.program.bytes {
      try pane.press(.letter)
      pane.compose("´")
      try pane.press(.controlC)
      try #require(model.held.inputs["a"]?.isQuiet == true)
      #expect(!pane.terminal.hasMarkedText())
      pane.compose("に")

      model.apply(.success(model.allSessions), followups: nil)
      switch end {
      case .click: model.handleHeld(.key(.click), "a")
      case .dismiss: model.dismissHeldNotice("a")
      case .pause: try await Task.sleep(for: .milliseconds(1_500))
      }
      await pause()
      #expect(model.held.inputs["a"]?.isQuiet == true)
      #expect(pane.terminal.hasMarkedText())
      pane.terminal.insertText("に", replacementRange: noRange)
      await settle { model.held.inputs["a"] == nil }
    }

    #expect(sent == "")
    #expect(model.held.kept["a"]?.text == "に")
    #expect(model.held.inputs["a"] == nil)
    #expect(stub.requests("type-held").isEmpty)
  }

  /// No tick of the hold's timer comes between the key that ends the composition and the Return.
  @Test(arguments: [HeldInputTests.QuietEnd.dismiss, .click], [Press.controlC, .escape, .delete])
  func theKeyAfterTheEndOfACompositionInAReleasedHoldReachesClaude(
    _ end: HeldInputTests.QuietEnd, _ key: Press
  ) async throws {
    let model = stoppedModel()
    let pane = makePane(on: model)
    defer {
      stub.finish()
      pane.program.close()
    }
    try await pane.program.start()
    stub.hold("open")
    try pane.press(.letter)
    try pane.press(.controlC)
    pane.compose("に")
    model.apply(.success([needsItem("a", state: .waiting)]), followups: nil)
    if end == .click { model.handleHeld(.key(.click), "a") } else { model.dismissHeldNotice("a") }
    try #require(model.held.inputs["a"]?.isQuiet == true)

    let sent = try await pane.program.bytes {
      try pane.press(key)
      try pane.press(.returnKey)
    }

    #expect(sent == "\r")
    #expect(!pane.terminal.hasMarkedText())
    #expect(model.held.inputs["a"] == nil)
    #expect(model.held.kept["a"] == nil)
  }

  /// The list can still show a claude that has just stopped. Its pane would lose the key.
  @Test func aKeyAfterADismissReachesThePaneOnlyAfterANewList() async throws {
    let model = stoppedModel()
    let pane = makePane(on: model)
    defer {
      stub.finish()
      pane.program.close()
    }
    try await pane.program.start()
    try stub.answerHeld(HeldText.Reply(outcome: .refused, reason: "claude is not running"))
    stub.hold("type-held")
    try pane.press(.letter)
    await settle { !stub.requests("type-held").isEmpty }
    let running = [needsItem("a", state: .waiting)]
    let earlier = model.beginRefresh()
    model.apply(.success(running), followups: nil)
    stub.release("type-held")
    await settle { model.held.kept["a"] != nil }
    let b = Press("b", "b", code: 11, held: .text("b"))

    model.dismissKeptText("a")
    model.apply(.success(running), followups: nil, began: earlier)
    let lost = try await pane.program.bytes { try pane.press(b) }

    #expect(lost == "")
    #expect(model.held.kept["a"]?.text == "b")

    model.dismissKeptText("a")
    model.apply(.success(running), followups: nil)
    let sent = try await pane.program.bytes { try pane.press(b) }

    #expect(sent == "b")
    #expect(model.held.kept["a"] == nil)
  }

  /// A model whose list shows that claude stopped, and a pane that last redrew while claude ran.
  private func paneBeforeItsRedraw() async throws -> (model: BoardModel, pane: Pane) {
    let model = appliedModel([needsItem("a", state: .waiting)])
    model.send = stub.send
    let pane = makePane(on: model)
    stub.hold("open")
    try await pane.program.start()
    pane.view.stopped = false
    model.apply(.success([stoppedSession()]), followups: nil)
    return (model, pane)
  }

  /// SwiftTerm sends a keypad key itself, without the input method, so only the monitor can take it.
  @Test(arguments: CaptureKeyMode.allCases, Press.text.filter { $0.held == .text("a") || $0.flags == .numericPad })
  func aTextKeyBeforeThePaneRedrawsAsStoppedStartsAHold(_ mode: CaptureKeyMode, _ key: Press) async throws {
    let (model, pane) = try await paneBeforeItsRedraw()
    defer {
      stub.finish()
      pane.program.close()
    }
    mode.set(on: pane.terminal)

    let sent = try await pane.program.bytes { try pane.press(key) }
    await settle { !stub.ops.isEmpty }

    #expect(sent == "")
    #expect(model.held.inputs["a"]?.text == key.characters)
    #expect(stub.ops == ["open"])
  }

  @Test func aPasteBeforeThePaneRedrawsAsStoppedStartsAHold() async throws {
    let (model, pane) = try await paneBeforeItsRedraw()
    defer {
      stub.finish()
      pane.program.close()
    }
    pane.clipboard = "new draft"

    let sent = try await pane.program.bytes { pane.terminal.paste(self) }

    #expect(sent == "")
    #expect(model.held.inputs["a"]?.text == "new draft")
  }

  /// The commit of text that the user still composes has nowhere to go but the card, because a dialog could get it.
  @Test func dismissDuringACompositionForgetsTheOldTextAndKeepsTheComposedText() async throws {
    let model = stoppedModel()
    let pane = makePane(on: model)
    defer {
      stub.finish()
      pane.program.close()
    }
    try stub.answerHeld(HeldText.Reply(outcome: .refused, reason: "claude is working"))
    try pane.press(.letter)
    await settle { model.held.kept["a"] != nil }
    pane.compose("に")

    model.dismissKeptText("a")
    #expect(model.held.kept["a"] == nil)
    #expect(pane.terminal.hasMarkedText())
    pane.terminal.insertText("に", replacementRange: noRange)

    #expect(model.held.kept["a"]?.text == "に")
  }

  /// The app keeps text that sbd refuses, so the text that the user composes at its end is kept too, whether the
  /// composition began before the refusal or in the quiet second after it.
  @Test(arguments: [true, false])
  func markedTextGoesOnAfterTheTextIsKeptAndItsCommitIsKeptToo(composingBefore: Bool) async throws {
    let model = appliedModel([queuedSession()])
    model.send = stub.send
    let pane = makePane(on: model, queued: true)
    defer {
      stub.finish()
      pane.program.close()
    }
    try await pane.program.start()
    try stub.answerHeld(HeldText.Reply(outcome: .refused, reason: "claude is working"))
    stub.hold("type-held")

    let sent = try await pane.program.bytes {
      try pane.press(.letter)
      #expect(stub.ops == [])
      model.apply(.success([needsItem("a", state: .waiting)]), followups: nil)
      await settle { !stub.requests("type-held").isEmpty }
      if composingBefore { pane.compose("に") }
      stub.release("type-held")
      await settle { model.held.kept["a"] != nil }
      if !composingBefore { pane.compose("に") }
      #expect(model.held.kept["a"]?.text == "a")
      try await Task.sleep(for: .milliseconds(1_500))
      #expect(pane.terminal.hasMarkedText())
      #expect(model.terminalCapture(for: "a").captures())
      pane.terminal.insertText("に", replacementRange: noRange)
      model.apply(.success(model.allSessions), followups: nil)
      await settle { model.held.inputs["a"] == nil }
    }

    #expect(sent == "")
    #expect(model.held.kept["a"]?.text == "aに")
    #expect(model.held.inputs["a"] == nil)
    #expect(model.held.notices["a"] == nil)
    #expect(!pane.terminal.hasMarkedText())
  }

  /// SwiftUI makes the pane again when the user leaves the session and comes back.
  @Test func aRecreatedPaneKeepsTheHold() async throws {
    let model = stoppedModel()
    stub.hold("open")
    let first = makePane(on: model)
    try first.press(.letter)
    first.program.close()

    let second = makePane(on: model)
    defer {
      stub.finish()
      second.program.close()
    }
    try second.press(.letter)
    await pause()

    #expect(model.held.inputs["a"]?.text == "aa")
    #expect(stub.ops == ["open"])
  }

  @Test func aClickThenAKeyKeepsOneHoldAndSendsOneOpen() async throws {
    let model = stoppedModel()
    stub.hold("open")
    let pane = makePane(on: model)
    defer {
      stub.finish()
      pane.program.close()
    }

    pane.view.wake?()
    try pane.press(.letter)
    await pause()

    #expect(model.held.inputs["a"]?.text == "a")
    #expect(stub.ops == ["open"])
  }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct HeldInputOverlayTests {
  private func held(_ text: String) -> HeldInput {
    var held = HeldInput()
    _ = held.handle(.key(.paste(text)), now: 0)
    return held
  }

  /// tmux draws claude's screen again when the size changes.
  @Test func theTerminalKeepsItsColumnsAndRowsUnderTheOverlay() throws {
    func size(_ held: HeldInput?, _ notice: String?, kept: String? = nil) throws -> [Int] {
      let store = HeldInputStore()
      store.inputs["a"] = held
      store.notices["a"] = notice
      store.kept["a"] = kept.map { KeptText(text: $0, reason: "claude is working") }
      let pane = TerminalPane(command: ["/bin/cat"])
        .overlay(alignment: .bottom) { HeldInputOverlay(store: store, id: "a") {} }
        .overlay(alignment: .top) { KeptTextCard(store: store, id: "a") {} }
      let size = try withHostedPane(pane) { $0.terminal.terminalStateSnapshot().dimensions }
      return [size.cols, size.rows]
    }
    let plain = try size(nil, nil)

    #expect(plain.allSatisfy { $0 > 10 })
    #expect(try size(held(String(repeating: "line\n", count: 40)), nil) == plain)
    #expect(try size(nil, String(repeating: "Your text was discarded. ", count: 20)) == plain)
    #expect(try size(held("x"), nil, kept: String(repeating: "line\n", count: 40)) == plain)
  }

  @Test func theOverlayShowsTheEndOfALongText() {
    #expect(HeldInputOverlay.lastLines("1\n2\n3\n4\n5\n6\n7") == "3\n4\n5\n6\n7")
    #expect(HeldInputOverlay.lastLines("one") == "one")
  }

  /// sbd refuses held text for Codex, so a hold would lose all of it.
  @Test(arguments: [true, false])
  func onlyAClaudeSessionsPaneHoldsInput(queued: Bool) {
    var session = queued ? queuedSession() : stoppedSession()
    #expect(SessionView.canHoldInput(session))

    session.agent = .codex

    #expect(!SessionView.canHoldInput(session))
  }

  /// The terminal shows what the prompt holds, so the overlay shows only the rest.
  @Test func theOverlayShowsOnlyWhatThePromptDoesNotHoldYet() {
    var held = held("ab")
    _ = held.handle(.opened(), now: 0)
    _ = held.handle(.tick, now: 0)
    #expect(HeldInputOverlay.shows(held))
    #expect(held.unsent == "ab")

    _ = held.handle(.key(.text("cd")), now: 0)
    _ = held.handle(.reply(HeldText.Reply(outcome: .typed, launch: 7, pane: "%1 42")), now: 0)
    #expect(HeldInputOverlay.shows(held))
    #expect(held.unsent == "cd")

    _ = held.handle(.reply(HeldText.Reply(outcome: .typed, launch: 7, pane: "%1 42")), now: 0)
    #expect(!HeldInputOverlay.shows(held))
    #expect(held.unsent.isEmpty)

    _ = held.handle(.key(.delete), now: 0)
    #expect(HeldInputOverlay.shows(held))
    #expect(held.unsent.isEmpty)
  }

  @Test func theOverlayNamesEscOnlyWhileItCanStillDiscard() {
    var held = held("x")
    #expect(
      HeldInputOverlay.status(held, waitReason: nil)
        == "Waiting for claude's prompt. Return won't send this text. Esc discards it.")
    _ = held.handle(.opened(), now: 0)

    _ = held.handle(.key(.cancel), now: 0)

    #expect(HeldInputOverlay.status(held, waitReason: nil) == "Discarding this text…")
  }

  /// The reason comes from the last list, so the hold holds no copy that can be old.
  @Test(
    arguments: [
      ("queued: 1 of 1 live, 2nd in line", "claude hasn't started yet (queued: 1 of 1 live, 2nd in line)."),
      (nil, "claude hasn't started yet."),
    ] as [(String?, String)])
  func theOverlayShowsWhyAQueuedStartWaits(_ reason: String?, _ start: String) {
    var held = HeldInput(queued: 1)
    _ = held.handle(.key(.text("x")), now: 0)

    #expect(HeldInputOverlay.shows(held))
    #expect(
      HeldInputOverlay.status(held, waitReason: reason)
        == "\(start) sbd types this text into its prompt once it starts. Return won't send it. Esc discards it.")
  }

  // MARK: The kept card

  private func keptStore(_ text: String) -> HeldInputStore {
    let store = HeldInputStore()
    store.kept["a"] = KeptText(text: text, reason: "claude is working")
    store.kept["b"] = KeptText(text: "another session's", reason: "claude is working")
    return store
  }

  /// The card shows only the last lines, and Copy must give the user all of them.
  @Test func theKeptCardCopiesAllOfTheTextAndKeepsIt() throws {
    let text = (1...20).map { "line \($0)" }.joined(separator: "\n")
    let store = keptStore(text)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let hosted = HostedView(
      KeptTextCard(store: store, id: "a") {}.environment(\.copyPasteboard, board.name))
    let button = try #require(hosted.elements.button("Copy text"))

    #expect(button.press())

    #expect(board.string(forType: .string) == text)
    #expect(store.kept["a"]?.text == text)
  }

  @Test func aSessionWithoutTerminalsShowsItsKeptText() throws {
    var session = stoppedSession()
    session.cleanup = CleanupStatus(state: .removed)
    try #require(!session.hasTerminals)
    let model = appliedModel([session])
    model.held.kept["a"] = KeptText(text: "x", reason: "claude is working")

    let hosted = HostedView(SessionView(session: session).environmentObject(model).inlineLinks(model))

    #expect(hosted.elements.button("Copy text") != nil)
  }

  /// The hold that handed back the text takes the keys for one more second.
  @Test func dismissForgetsOnlyThatSessionsKeptTextAndFreesTheKeys() throws {
    var session = stoppedSession()
    session.cleanup = CleanupStatus(state: .removed)
    let model = appliedModel([session, stoppedSession("b")])
    var held = held("x")
    _ = held.handle(.openFailed("no"), now: nowMs())
    try #require(held.isQuiet)
    model.held.inputs["a"] = held
    for id in ["a", "b"] { model.held.kept[id] = KeptText(text: id, reason: "claude is working") }
    let hosted = HostedView(SessionView(session: session).environmentObject(model).inlineLinks(model))
    let button = try #require(hosted.elements.button("Dismiss"))

    #expect(button.press())

    #expect(model.held.kept["a"] == nil)
    model.apply(.success([session, stoppedSession("b")]), followups: nil)
    #expect(model.held.inputs["a"] == nil)
    #expect(model.held.kept["b"]?.text == "b")
  }

  /// The card can lie over a dialog that the user must answer in the terminal. A click on its text reaches the
  /// terminal, one press of Dismiss removes it, and the terminal keeps the keys.
  @Test func onePressDismissesTheKeptCardAndLeavesTheTerminalUsable() throws {
    HostedView.accessibilityOn
    let store = keptStore("a line of the kept text")
    let pane = TerminalPane(command: ["/bin/cat"]).overlay(alignment: .top) {
      KeptTextCard(store: store, id: "a") { store.kept["a"] = nil }
    }
    try withHostedPane(pane) { view in
      let window = try #require(view.window)
      let host = try #require(window.contentView)
      window.makeFirstResponder(view.terminal)
      let elements = HostedView.elements(under: host)
      @MainActor func center(_ element: HostedElement) throws -> NSPoint {
        let area = try #require(element.object as? any NSAccessibilityElementProtocol).accessibilityFrame()
        return window.convertPoint(fromScreen: NSPoint(x: area.midX, y: area.midY))
      }
      let dismiss = try #require(elements.button("Dismiss"))
      let button = try center(dismiss)
      let texts = try ["claude is working", "a line of the kept text"].map { text in
        try center(
          try #require(
            elements.first {
              $0.role == "AXStaticText" && ($0.object.value(forKey: "accessibilityValue") as? String) == text
            }))
      }
      @MainActor func reachesTerminal(_ point: NSPoint) -> Bool {
        host.superview?.hitTest(point)?.isDescendant(of: view) == true
      }
      #expect(!reachesTerminal(button))
      for text in texts { #expect(reachesTerminal(text)) }

      #expect(dismiss.press())
      RunLoop.current.run(until: Date().addingTimeInterval(0.2))
      host.layoutSubtreeIfNeeded()

      #expect(store.kept["a"] == nil)
      #expect(reachesTerminal(button))
      #expect(window.firstResponder === view.terminal)
    }
  }
}
