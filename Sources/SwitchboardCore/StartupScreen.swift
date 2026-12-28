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
    // tmux takes the captures one after the other, so a redraw can hide the dialog from one of them.
    promptBoxIsLowest(plainLines(rows)) || ![screen, rows].contains { endsWithStartupDialog(kind, $0) }
  }

  /// Whether the screen can end with the dialog: it shows the dialog, or it ends with the last menu item and the
  /// footer, or a short pane shows only an end of those two. Text elsewhere on the screen doesn't count, because other
  /// dialogs can hold the same words. After one Ctrl-C, Claude Code can show "Press Ctrl-C again to exit" in place of
  /// any footer, so that hint counts too.
  private static func endsWithStartupDialog(_ kind: Card.Kind, _ screen: String) -> Bool {
    let plain = plainLines(screen).joined(separator: "\n")
    let text = squeezed(plain).lowercased()
    guard !text.isEmpty else { return false }
    let shows = kind == .trust ? dialog(plain).flatMap(trustDialog) != nil : serversDialog(plain) != nil
    let ends = (kind == .trust ? trustDialogEnds : serversDialogEnds).map { squeezed($0).lowercased() }
    return shows || text.hasSuffix("againtoexit") || ends.contains { text.hasSuffix($0) || $0.hasSuffix(text) }
  }
}
