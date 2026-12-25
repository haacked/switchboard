import Foundation
import SwitchboardCore

/// A message that waits because the session's screen shows no prompt box to paste it into.
extension Service {
  /// How long a message waits without a prompt box on the screen before the session needs the user. A redraw or a menu
  /// that the user has open hides the box for less.
  static let promptBoxMs: Int64 = 60_000

  /// Takes what one check for a held message read on the screen that `launch` showed, or nil when sbd couldn't read the
  /// screen. It records that no prompt box shows once that has lasted `promptBoxMs`. sbd checks no screen during a turn
  /// or a start, so the time before the last one doesn't count. The caller first puts the message back, because a
  /// message in flight reads as not ready for a paste. It runs on the state queue.
  func notePromptBox(_ id: String, _ reading: ClaudeScreen.PromptBoxState?, launch: Int64?, now: Int64) {
    guard let reading, let e = entries[id], e.facts.lastLaunch == launch, readyForPaste(id, now: now) else { return }
    guard reading == .missing else { return notePromptBoxShown(id) }
    let since = max(e.noPromptBoxSince ?? now, e.facts.lastTurnEnd ?? 0, e.facts.lastStart ?? 0)
    entries[id]?.noPromptBoxSince = since
    if !e.facts.promptBoxMissing, now - since >= Self.promptBoxMs {
      record(id, SessionFacts.promptBoxEvent, ["shown": false])
    }
  }

  /// Ends the count of `notePromptBox`, and records that the prompt box is back when the log says that none shows.
  func notePromptBoxShown(_ id: String) {
    entries[id]?.noPromptBoxSince = nil
    if entries[id]?.facts.promptBoxMissing == true { record(id, SessionFacts.promptBoxEvent, ["shown": true]) }
  }
}
