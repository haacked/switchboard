import SwitchboardCore

/// An action by the user and what it acts on. Two requests are the same action when one can be a retry of the other,
/// so a retry with another text, name, or time matches, and the same request about another session doesn't.
struct UserAction: Equatable {
  let op: String
  let target: [String: JSON]

  init(_ op: String, _ args: [String: JSON] = [:]) {
    self.op = op
    let targets = Self.targets[op]
    target = args.filter { targets?.contains($0.key) ?? !Self.retryChanges.contains($0.key) }
  }

  init(opening link: SessionLink.Target) { self.init("link", ["id": .string(link.text)]) }

  static let installService = UserAction("service-install")

  /// The arguments that a retry can change. An argument that is missing here makes a changed retry a different action,
  /// so the old error stays until the user dismisses it.
  private static let retryChanges: Set<String> = [
    "text", "name", "title", "url", "kind", "label", "options", "threads", "seen",
    "at", "until", "by", "place", "account", "parent", "from", "path",
    "clear", "undo", "done", "open", "pinned", "paused", "highlighted", "all", "none",
    "new", "drop", "resolve", "scope", "stop", "dryRun", "worktree", "branch", "only_saved_files", "skipCommand",
  ]

  /// The only arguments that count for these requests. The first two make something, so the user can change any other
  /// field before a retry. A retried `send` can lack the `ref` of the Inbox item that the first one answered.
  private static let targets: [String: Set<String>] = [
    "new": ["path", "host"], "followup-add": ["repository", "branch"], "send": ["session"],
  ]
}

extension BoardModel {
  /// Shows `text` in the error banner until the user dismisses it or `action` succeeds.
  func showError(_ text: String, from action: UserAction) {
    actionError = text
    actionErrorSource = action
  }

  /// Clears the error banner when `action` set it.
  func clearError(from action: UserAction) {
    if actionErrorSource == action { actionError = nil }
  }
}
