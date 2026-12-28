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

  /// `screen` is the joined capture, which the dialog readers take. `rows` is the capture with one row of the pane per
  /// line. The prompt box is read from the rows, because a joined capture can put a box's top rule on its first row.
  public static func startupReading(_ screen: String, rows: String) -> StartupReading {
    let lines = plainLines(rows)
    if lines.joined().allSatisfy(\.isWhitespace) { return .blank }
    let plain = plainLines(screen).joined(separator: "\n")
    let known = promptBoxIsLowest(lines) || dialog(plain).flatMap(trustDialog) != nil || serversDialog(plain) != nil
    return known ? .known : .unknown
  }
}
