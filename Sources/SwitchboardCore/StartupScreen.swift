import Foundation

/// Whether the last launch's claude still runs at a startup screen that sbd can't read, or ended there.
public enum StartupScreen: String, Codable, Sendable {
  /// Claude runs and shows the screen.
  case unread
  /// Claude ended at the screen.
  case exited
}

/// The recorded end of the last launch's claude.
public enum LaunchEnd: String, Codable, Sendable {
  /// No message was sent since the end, apart from one that sends an earlier message again.
  case ended
  /// A message was sent since the end.
  case sentSince
}

extension SessionFacts {
  /// Whether claude exited at the trust dialog, the new MCP servers dialog, or a startup screen that sbd can't read,
  /// and no message was sent since claude's recorded end. sbd then doesn't start claude again on its own for the
  /// messages that waited. The order of the `sent` event and the first event that records the end decides, so an exit
  /// at the screen that sbd records after both does not hold the message.
  public var startupExitHoldsLaunch: Bool {
    (exitedAtTrust || exitedAtServers || startupScreen == .exited) && launchEnd != .sentSince
  }

  mutating func noteLaunchEnd() {
    if launchEnd == nil { launchEnd = .ended }
  }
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

  /// Whether the screen shows that claude got past the trust or the new MCP servers dialog, as `kind` says. The
  /// caller leaves out a blank screen, which tells nothing. `screen` and `rows` are the captures that `startupReading`
  /// takes.
  public static func isPastStartupDialog(_ kind: Card.Kind, _ screen: String, rows: String) -> Bool {
    promptBoxIsLowest(plainLines(rows)) || !showsStartupDialogPart(kind, screen)
  }

  /// Whether the screen shows any part of the dialog, also when a short pane cuts its top or a narrow one wraps it.
  /// The parts include the last row of each menu, which only the footer follows. Other dialogs of Claude Code share
  /// "No, exit" and the trust dialog's footer, so those are no parts.
  private static func showsStartupDialogPart(_ kind: Card.Kind, _ screen: String) -> Bool {
    let plain = plainLines(screen).joined(separator: "\n")
    if kind == .projectServers, serversDialog(plain) != nil { return true }
    let parts =
      kind == .trust
      ? trustTitles.keys + ["Yes, I trust this"]
      : [
        "new MCP server", "New MCP server", "MCP servers may execute code", enableSelectedItem, enableOneItem,
        rejectOneItem,
      ]
    let text = squeezed(plain)
    return parts.contains { text.contains(squeezed($0)) }
  }
}
