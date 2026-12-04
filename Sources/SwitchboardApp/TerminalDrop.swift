import AppKit
import SwitchboardCore

/// What a drop on a terminal pastes, as Terminal.app and iTerm2 paste a drop: the escaped paths of the dropped
/// files, or the dragged web URLs or text.
@MainActor
enum TerminalDrop {
  /// The message field's drag types and web URLs. Only the terminal pastes web URLs.
  static let draggedTypes = FilePromises.draggedTypes + [.URL]

  /// The escaped paths, separated by a space and followed by one. Nil when a path holds a Unicode control
  /// character, because SwiftTerm, tmux, the shell, or claude would read it as a key.
  static func text(paths: [String]) -> String? {
    let controls = paths.contains { $0.unicodeScalars.contains { $0.properties.generalCategory == .control } }
    guard !paths.isEmpty, !controls else { return nil }
    return paths.map(Attachments.escapedPath).joined(separator: " ") + " "
  }

  /// The URLs, separated by a space. Nil when there are none.
  static func text(webURLs: [URL]) -> String? {
    webURLs.isEmpty ? nil : webURLs.map(\.absoluteString).joined(separator: " ")
  }

  /// Returns `.copy` when the drag holds file URLs, image promises, text, or web URLs. It refuses a promise of
  /// another kind of file, such as a screen recording, so that a large file never moves into the drops folder.
  static func operation(for pasteboard: NSPasteboard) -> NSDragOperation {
    let pastes =
      !pasteboard.fileURLs.isEmpty || !FilePromises.imagePromises(pasteboard).isEmpty
      || pasteboard.availableType(from: [.string, .URL]) != nil
    return pastes ? .copy : []
  }
}
