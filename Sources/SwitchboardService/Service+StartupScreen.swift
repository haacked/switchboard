import Foundation
import SwitchboardCore

/// A startup screen that sbd can't read, such as a dialog that a new Claude Code version added or reworded.
extension Service {
  /// How long claude shows such a screen before the session needs the user. A shell's or claude's own start message
  /// shows for less.
  static let startupScreenMs: Int64 = 30_000

  /// Whether a check couldn't read the launch's screen, no later check read it, and claude sent no hook. The tick
  /// decides its stops before it checks the screens. Without this, a stop that falls due on the tick that records the
  /// screen ends claude first. It lasts twice `startupScreenMs`, so a claude whose screen went blank is still stopped.
  func startupScreenPending(_ e: Entry, now: Int64) -> Bool {
    guard let count = e.unreadStartup, count.launch == e.facts.lastLaunch, !e.facts.hookSinceLaunch else {
      return false
    }
    return now - count.since < 2 * Self.startupScreenMs
  }

  /// Takes what one check read on the screen that `launch` showed. It records that sbd can't read the screen once that
  /// has lasted `startupScreenMs`, and that it can once a later check reads the screen. A blank screen changes nothing,
  /// unless a startup card is open.
  /// `now` is a time at which claude was seen running, before the check captured the screen. `captured` is a time
  /// after the capture. A count runs from the `captured` of its first check to the `now` of a later one, so it never
  /// exceeds the time that a running claude showed the screen.
  /// It runs on the state queue.
  func noteStartupScreen(
    _ id: String, _ reading: ClaudeScreen.StartupReading, launch: Int64?, now: Int64, captured: Int64
  ) {
    guard let f = entries[id]?.facts, f.lastLaunch == launch, !f.hookSinceLaunch,
      reading != .blank || f.startupDialogCard != nil
    else { return }
    // An open card already sends the user to the session.
    guard reading == .unknown, f.startupDialogCard == nil else {
      entries[id]?.unreadStartup = nil
      if f.startupScreen == .unread { record(id, SessionFacts.startupScreenEvent, ["known": true]) }
      return
    }
    let started = entries[id]?.unreadStartup
    let since = started.flatMap { $0.launch == launch ? $0.since : nil } ?? captured
    entries[id]?.unreadStartup = (launch, since)
    // Claude can exit between the capture and this check.
    if f.live, f.startupScreen == nil, now - since >= Self.startupScreenMs {
      record(id, SessionFacts.startupScreenEvent, ["known": false])
    }
  }
}
