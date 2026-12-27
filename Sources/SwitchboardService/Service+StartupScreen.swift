import Foundation
import SwitchboardCore

/// A startup screen that sbd can't read, such as a dialog that a new Claude Code version added or reworded.
extension Service {
  /// How long claude shows such a screen before the session needs the user. A shell's or claude's own start message
  /// shows for less.
  static let startupScreenMs: Int64 = 30_000

  /// Takes what one check read on the screen that `launch` showed. It records that sbd can't read the screen once that
  /// has lasted `startupScreenMs`, and that it can once a later check reads the screen. A blank screen changes nothing.
  /// It runs on the state queue.
  func noteStartupScreen(_ id: String, _ reading: ClaudeScreen.StartupReading, launch: Int64?, now: Int64) {
    guard reading != .blank, let f = entries[id]?.facts, f.lastLaunch == launch, !f.hookSinceLaunch
    else { return }
    // An open card already sends the user to the session.
    guard reading == .unknown, f.startupDialogCard == nil else {
      entries[id]?.unreadStartup = nil
      if f.startupScreen == .unread { record(id, SessionFacts.startupScreenEvent, ["known": true]) }
      return
    }
    let started = entries[id]?.unreadStartup
    let since = started.flatMap { $0.launch == launch ? $0.since : nil } ?? now
    entries[id]?.unreadStartup = (launch, since)
    // Claude can exit between the capture and this check.
    if f.live, f.startupScreen == nil, now - since >= Self.startupScreenMs {
      record(id, SessionFacts.startupScreenEvent, ["known": false])
    }
  }
}
