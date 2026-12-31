import Foundation

/// Whether the last launch's claude still runs at a startup screen that sbd can't read, or ended there.
public enum StartupScreen: String, Codable, Sendable {
  /// Claude runs and shows the screen.
  case unread
  /// Claude ended at the screen.
  case exited
}

/// What the log says about the end of the last launch's claude and the messages sent around it.
public enum LaunchEnd: String, Codable, Sendable {
  /// No message was sent since the end, apart from one that sends an earlier message again.
  case ended
  /// A message was sent since the end.
  case sentSince
  /// The log holds no end yet, and sbd stored a message while it couldn't read the session's host. Claude may have
  /// ended before that message.
  case sentUnread
}

extension SessionFacts {
  /// Whether claude exited at the trust dialog, the new MCP servers dialog, or a startup screen that sbd can't read,
  /// and no message was sent since claude's recorded end. sbd then doesn't start claude again on its own for the
  /// messages that waited. The order of the `sent` event and the first event that records the end decides, so an exit
  /// at the screen that sbd records after both does not hold the message. A message that sbd stored while it couldn't
  /// read the session's host counts as sent since the end, unless a later read showed claude.
  public var startupExitHoldsLaunch: Bool {
    (exitedAtTrust || exitedAtServers || startupScreen == .exited) && launchEnd != .sentSince
  }

  /// Whether the last launch's claude has no recorded end.
  public var lacksLaunchEnd: Bool { launchEnd == nil || launchEnd == .sentUnread }

  mutating func noteLaunchEnd() {
    switch launchEnd {
    case nil: launchEnd = .ended
    case .sentUnread: launchEnd = .sentSince
    case .ended, .sentSince: break
    }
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
    ![screen, rows].contains { endsWithStartupDialog(kind, $0) }
  }

  /// Whether the screen can end with the dialog. It does when the reader that opens the dialog's card reads it. It also
  /// does when its last rows are the dialog's last menu item and footer, or when a short pane shows only an end of
  /// those. After one Ctrl-C or Ctrl-D, Claude Code can show a hint in place of the footer.
  /// Another screen can show the same few words as such an end, such as "exit". The card then stays, because closing it
  /// too early can lose the launch's prompt.
  private static func endsWithStartupDialog(_ kind: Card.Kind, _ screen: String) -> Bool {
    let lines = plainLines(screen)
    let plain = lines.joined(separator: "\n")
    if kind == .trust ? dialog(plain).flatMap(trustDialog) != nil : serversDialog(plain) != nil { return true }
    let filled = lines.filter { !$0.allSatisfy(\.isWhitespace) }
    guard !filled.isEmpty else { return false }
    let text = { (rows: ArraySlice<String>) in squeezed(rows.joined()).lowercased() }
    // Only the first row of an item carries the highlight and the number, so an end that starts later has neither.
    let fromItem = filled.indices.map { index in
      let mark = "^ *(❯ )?(\\d+\\. )?"
      let first = filled[index].replacingOccurrences(of: mark, with: "", options: .regularExpression)
      return text([first] + filled[(index + 1)...])
    }
    let ends = (kind == .trust ? trustDialogEnds : serversDialogEnds)
      .flatMap { end in
        [end.footer, "Press Ctrl-C again to exit", "Press Ctrl-D again to exit"].map {
          squeezed(end.item + $0).lowercased()
        }
      }
    // A longer menu item can end with the same words, so the item must start its row.
    return ends.contains { end in
      end.hasSuffix(text(filled[...])) || fromItem.contains(end)
    }
  }
}
