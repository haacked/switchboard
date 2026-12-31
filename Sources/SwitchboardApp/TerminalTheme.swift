import AppKit
import SwiftTerm
import SwitchboardCore

/// The colors of a SwiftTerm pane in one appearance. The initializer resolves its colors to fixed
/// sRGB values. SwiftTerm copies the foreground and background into the terminal as RGB when the view sets
/// them. Programs read that copy when they ask the terminal for its colors.
struct TerminalTheme {
  let foreground: NSColor
  let background: NSColor
  let selection: NSColor
  let ansi: [SwiftTerm.Color]
  let scheme: TerminalColorScheme

  init(appearance: NSAppearance) {
    var colors: [NSColor] = []
    appearance.performAsCurrentDrawingAppearance {
      colors = [NSColor(Ink.primary), NSColor(Surface.terminal), .selectedTextBackgroundColor].map {
        $0.usingColorSpace(.sRGB) ?? $0
      }
    }
    foreground = colors[0]
    background = colors[1]
    selection = colors[2]
    let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    ansi = isDark ? Self.dark : Self.light
    scheme = isDark ? .dark : .light
  }

  @MainActor
  func apply(to view: TerminalView) {
    view.nativeForegroundColor = foreground
    view.nativeBackgroundColor = background
    view.selectedTextBackgroundColor = selection
    view.selectedTextForegroundColor = foreground
    view.installColors(ansi)
    // SwiftTerm reports .dark until told otherwise. Programs that subscribed with mode 2031, such as tmux,
    // read the new colors again when this call notifies them.
    view.updateColorScheme(scheme)
  }

  // The hues are those of GitHub's Primer terminal colors. Every color reaches 4.5:1 on `Surface.terminal`, except
  // bright white in light and black in dark, which programs use as background colors.
  private static let light = palette([
    0x24292f, 0xb3231a, 0x116329, 0x7a5200, 0x0550ae, 0x7a2e9e, 0x0b6e78, 0x626b7c,
    0x50586a, 0xc4261d, 0x1a7f37, 0x8a5d00, 0x0969da, 0xa230b4, 0x1b7c83, 0x8c959f,
  ])

  private static let dark = palette([
    0x3d4656, 0xff8f86, 0x5fd083, 0xd9b04a, 0x86b4ff, 0xcba4f7, 0x4fcbd6, 0xadb5c4,
    0x929bad, 0xffb3ac, 0x86e3a2, 0xf2d57e, 0xabcbff, 0xdfc4ff, 0x84e0e8, 0xffffff,
  ])

  private static func palette(_ rgb: [UInt32]) -> [SwiftTerm.Color] {
    rgb.map {
      SwiftTerm.Color(red8: UInt16($0 >> 16 & 0xff), green8: UInt16($0 >> 8 & 0xff), blue8: UInt16($0 & 0xff))
    }
  }
}

/// A SwiftTerm view that recolors itself when the app or system switches between light and dark. With
/// `newlineOnShiftReturn` set, Shift+Return sends ESC CR instead of CR.
final class ThemedTerminalView: LocalProcessTerminalView {
  /// Shift+Return sends `TerminalReturnKey.newline` instead of CR.
  var newlineOnShiftReturn = false

  /// Returns the capture while typed and pasted text belongs to a hold, or nil while it goes to the program.
  var activeCapture: () -> TerminalCapture? = { nil }
  /// Gets the text that `insertText` and `paste` give to the program.
  var passed: (HeldInput.Key) -> Void = { _ in }
  /// The clipboard's text, which `paste` gives to a hold, or to the program and to `passed`. Tests replace it.
  var clipboardText: () -> String? = { NSPasteboard.general.string(forType: .string) }

  /// A drawing over the rows must not cover a selection. Select All and a double-click change the selection without
  /// output or a drag, so nothing else refreshes the overlay.
  nonisolated override func selectionChanged(source: SwiftTerm.Terminal) {
    super.selectionChanged(source: source)
    Task { @MainActor [weak self] in
      guard let self else { return }
      PaddedTerminalView.containing(self)?.copyOverlay?.scheduleRefresh()
    }
  }

  /// Input methods, dictation, and the character viewer call this without a key event.
  override func insertText(_ string: Any, replacementRange: NSRange) {
    let text = string as? String ?? (string as? NSAttributedString)?.string ?? ""
    guard let capture = activeCapture() else {
      super.insertText(string, replacementRange: replacementRange)
      if !text.isEmpty { passed(.text(text)) }
      return
    }
    // SwiftTerm ends the marked text in the call that this replaces.
    unmarkText()
    if !text.isEmpty { capture.take(.text(text)) }
  }

  override func paste(_ sender: Any) {
    guard let capture = activeCapture() else {
      // `super.paste` reads the clipboard itself, and another app can change the text between two reads without a new
      // change count. So one read serves the program and the record. `pasteText` sends what `super.paste` sends for
      // the same text, because the app's terminals grant no Kitty clipboard service.
      let text = clipboardText() ?? ""
      // `super.paste` ends the marked text and forgets the key whose text SwiftTerm still expects under the Kitty
      // keyboard protocol. An empty marked text does both, and `unmarkText` keeps the key.
      let none = NSRange(location: NSNotFound, length: 0)
      setMarkedText("", selectedRange: none, replacementRange: none)
      pasteText(text)
      if !text.isEmpty { passed(.paste(text)) }
      return
    }
    guard let text = clipboardText(), !text.isEmpty else { return }
    dropMarkedText()
    capture.take(.paste(text))
  }

  /// Ends the marked text without a commit.
  func dropMarkedText() {
    guard hasMarkedText() else { return }
    inputContext?.discardMarkedText()
    unmarkText()
  }

  /// Ends the marked text and returns it.
  func takeMarkedText() -> String {
    let text = attributedSubstring(forProposedRange: markedRange(), actualRange: nil)?.string ?? ""
    dropMarkedText()
    return text
  }

  /// Lets the input method turn the key into text for the hold. Pass only a key that types text. For any other key
  /// AppKit calls SwiftTerm's `doCommand`, which sends bytes. The user's key bindings can also give a command to a key
  /// that types text, so no command runs during the call. The key is dropped when that can't be ensured.
  func interpretHeldKey(_ event: NSEvent) {
    guard Self.guardsCommands else { return }
    interpretsHeldKey = true
    defer { interpretsHeldKey = false }
    super.interpretKeyEvents([event])
  }

  private var interpretsHeldKey = false

  /// SwiftTerm's `doCommand(by:)` is not open, so Swift can't override it. AppKit calls it by its Objective-C
  /// selector, and this gives the class its own method for that selector. The method runs SwiftTerm's, except while
  /// `interpretHeldKey` runs. It is false when the method could not be added.
  private static let guardsCommands: Bool = {
    let selector = #selector(NSResponder.doCommand(by:))
    guard let method = class_getInstanceMethod(ThemedTerminalView.self, selector) else { return false }
    typealias Command = @convention(c) (ThemedTerminalView, Selector, Selector) -> Void
    let original = unsafeBitCast(method_getImplementation(method), to: Command.self)
    let block: @convention(block) (ThemedTerminalView, Selector) -> Void = { view, command in
      if !MainActor.assumeIsolated({ view.interpretsHeldKey }) { original(view, selector, command) }
    }
    return class_addMethod(
      ThemedTerminalView.self, selector, imp_implementationWithBlock(block), method_getTypeEncoding(method))
  }()

  /// Receives a clicked `switchboard:` link. The app focuses the session itself, so the click does not depend on
  /// Launch Services delivering the URL back to this process.
  @MainActor var openSessionLink: (URL) -> Void = { LinkInbox.shared.receive($0) }

  /// The session link a clicked `link` names, with the scheme in lowercase, or nil for any other link.
  static func sessionLinkURL(_ link: String) -> URL? {
    guard var parts = URLComponents(string: link), parts.scheme?.lowercased() == SessionLink.scheme else {
      return nil
    }
    parts.scheme = SessionLink.scheme
    return parts.url
  }

  override func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
    if let url = Self.sessionLinkURL(link) {
      openSessionLink(url)
    } else {
      super.requestOpenLink(source: source, link: link, params: params)
    }
  }

  // SwiftTerm's keyDown is not open. Without the kitty keyboard protocol, it passes Return to
  // interpretKeyEvents, which it does not override. Its doCommand then sends CR.
  override func interpretKeyEvents(_ eventArray: [NSEvent]) {
    // The monitor of `PaddedTerminalView` takes every key of a hold except ⌘ keys. AppKit turns ⌘. into a
    // `cancelOperation`, for which SwiftTerm sends ESC.
    if activeCapture()?.captures() == true { return }
    if newlineOnShiftReturn, let event = eventArray.first, eventArray.count == 1, event.type == .keyDown,
      TerminalReturnKey.sendsNewline(
        keyCode: event.keyCode, modifiers: event.modifierFlags, composing: hasMarkedText(),
        kittyKeyboard: !keyboardEnhancementFlags.isEmpty)
    {
      send(TerminalReturnKey.newline)
      return
    }
    super.interpretKeyEvents(eventArray)
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    lineSpacing = TerminalFont.lineHeight
    TerminalTheme(appearance: effectiveAppearance).apply(to: self)
    // Programs choose truecolor text for either a light or a dark background. A Claude Code theme set to
    // dark, for example, sends light text that is unreadable on a light pane. SwiftTerm lightens or darkens
    // text whose contrast falls below this ratio. VS Code's terminal uses the same default.
    minimumContrastRatio = 4.5
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    TerminalTheme(appearance: effectiveAppearance).apply(to: self)
  }
}
