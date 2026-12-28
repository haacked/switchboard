import AppKit
import SwitchboardCore

/// Which input in a stopped session's Claude terminal resumes the session, and what a hold gets for a key.
enum TerminalWake {
  /// A mouse-up farther than this from its mouse-down is a drag, which selects text to copy.
  static let clickSlop: CGFloat = 4

  /// A key with ⌘ is a menu shortcut or a copy from the stopped screen, so it doesn't wake.
  static func wakes(key modifiers: NSEvent.ModifierFlags) -> Bool { !modifiers.contains(.command) }

  static let keypadEnterCode: UInt16 = 76
  /// The keypad's digits, period, and operators. SwiftTerm sends them as function keys, past `insertText`.
  static let keypadTextCodes: Set<UInt16> = [65, 67, 69, 75, 78, 81, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92]
  private static let tabCode: UInt16 = 48
  static let deleteCode: UInt16 = 51
  static let escapeCode: UInt16 = 53

  /// What a hold gets for a key without ⌘. Only a key that types text gives `.text`. A dead key has no characters.
  static func heldKey(_ event: NSEvent) -> HeldInput.Key {
    let modifiers = event.modifierFlags.intersection([.shift, .control, .option])
    let plain = modifiers.isDisjoint(with: [.control, .option])
    switch event.keyCode {
    case TerminalReturnKey.returnKeyCode: return modifiers == .shift ? .newline : .other
    case keypadEnterCode, tabCode: return .other
    case escapeCode: return plain ? .cancel : .other
    case deleteCode: return plain ? .delete : .other
    default: break
    }
    let characters = event.characters ?? ""
    if plain { return characters.unicodeScalars.allSatisfy(isPrintable) ? .text(characters) : .other }
    let isControlC = characters == "\u{3}" || event.charactersIgnoringModifiers?.lowercased() == "c"
    return modifiers.contains(.control) && !modifiers.contains(.option) && isControlC ? .cancel : .other
  }

  /// AppKit gives arrows and function keys as characters from U+F700 to U+F8FF.
  private static func isPrintable(_ scalar: Unicode.Scalar) -> Bool {
    scalar.properties.generalCategory != .control && !(0xF700...0xF8FF).contains(scalar.value)
  }

  /// A ⌘-click opens a link.
  static func isClick(down: CGPoint, up: CGPoint, modifiers: NSEvent.ModifierFlags) -> Bool {
    !modifiers.contains(.command) && hypot(up.x - down.x, up.y - down.y) <= clickSlop
  }
}

extension SessionSummary {
  /// Whether the session has a Claude pane whose claude is stopped.
  var showsStoppedClaude: Bool { hasTerminals && !live && !waitsToStart }
  /// A queued session waits for a live slot, and the header's Start Now starts it.
  var wakesOnTerminalInput: Bool { showsStoppedClaude && queued != true }
}
