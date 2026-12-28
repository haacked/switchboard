import Foundation

/// The last minute of what the user typed or pasted straight into a session's running claude. The app learns of a
/// crash late, and tmux drops the keys that reach the dead pane until then. The text can be a secret, so the tail
/// stays in memory, forgets old entries, and never goes to a log.
struct TypedTail {
  /// Longer than one tick of sbd plus a refresh that waits for a request to time out, which takes 30 seconds.
  static let keepsMs: Int64 = 60_000

  private var entries: [(at: Int64, key: HeldInput.Key)] = []

  var isEmpty: Bool { entries.isEmpty }

  mutating func append(_ key: HeldInput.Key, now: Int64) {
    prune(now: now)
    entries.append((now, key))
  }

  mutating func prune(now: Int64) {
    entries.removeAll { now - $0.at > Self.keepsMs }
  }

  /// The text that the entries from `since` on leave, or nil when it is blank. A Delete removes nothing from before
  /// `since`. Esc and Ctrl-C remove nothing, because the user also presses them to wake a pane that doesn't answer.
  func text(since: Int64) -> String? {
    var text = ""
    for entry in entries where entry.at >= since { entry.key.edit(&text) }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}
