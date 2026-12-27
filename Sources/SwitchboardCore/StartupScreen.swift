import Foundation

/// Whether the last launch's claude still runs at a startup screen that sbd can't read, or ended there.
public enum StartupScreen: String, Codable, Sendable {
  /// Claude runs and shows the screen.
  case unread
  /// Claude ended at the screen.
  case exited
}

extension ClaudeScreen {
  /// What the screen of a claude that has sent no hook since its launch shows.
  public enum StartupReading: Equatable, Sendable {
    /// No text, as while claude starts slowly.
    case blank
    /// A prompt box, or a startup dialog that opens a card.
    case known
    /// Text that sbd has no reader for.
    case unknown
  }

  public static func startupReading(_ screen: String) -> StartupReading {
    let plain = plainLines(screen).joined(separator: "\n")
    if plain.allSatisfy(\.isWhitespace) { return .blank }
    let known =
      promptBoxState(plain) != .missing || dialog(plain).flatMap(trustDialog) != nil || serversDialog(plain) != nil
    return known ? .known : .unknown
  }
}
