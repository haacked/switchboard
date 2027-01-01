import SwitchboardCore

/// An action by the user and what it acts on. Two requests are the same action when one can be a retry of the other,
/// so a retry with another text, name, or time matches, and the same request about another session doesn't.
struct UserAction: Equatable {
  let op: String
  let target: [String: JSON]

  init(_ op: String, _ args: [String: JSON] = [:]) {
    self.op = op
    let targets = Self.targets[op]
    var target = args.filter { targets?.contains($0.key) ?? !Self.retryChanges.contains($0.key) }
    // sbd reads the text of a review request as a set of reviewers.
    if op == "choose", target["action"]?.string == TriageAction.requestReview.rawValue,
      let text = target["text"]?.string
    {
      target["text"] = .array(Set(ReviewRequests.reviewers(in: text)).sorted().map(JSON.string))
    }
    for key in Self.sets {
      if let ids = target[key]?.strings { target[key] = .array(Set(ids).sorted().map(JSON.string)) }
    }
    self.target = target
  }

  init(opening link: SessionLink.Target) { self.init("link", ["id": .string(link.text)]) }

  static let installService = UserAction("service-install")

  /// The arguments that a retry can change. An argument that is missing here makes a changed retry a different action,
  /// so the old error stays until the user dismisses it. An argument belongs here only when two requests that differ
  /// in it alone are the same action, for every request that sends it and has no entry in `targets`.
  private static let retryChanges: Set<String> = [
    "text", "name", "title", "url",
    "at", "until", "by", "place", "account", "parent", "from", "path",
    "clear", "undo", "done", "open", "pinned", "paused", "highlighted", "all", "none",
    "drop", "resolve", "scope", "stop", "worktree", "branch", "only_saved_files", "skipCommand",
  ]

  /// The only arguments that count for these requests. `new` and `followup-add` make something, so the user can change
  /// any other field before a retry. The New Session form sets `issue` and `parent` when it opens. The `text` of a
  /// `manager` request carries the task that the new conversation continues. A retried `send` can lack the `ref` of
  /// the Inbox item that the first one answered. A `choose` clicks one button of an Inbox item. Its `label` names the
  /// button, its `text` can name the reviewers, `threads` and `seen` name the review threads, and `options` are the
  /// picks of a multi-select reply. `labels` name the option at each pick, because a poll can put another option
  /// under the same number. `message` and `messages` tell two options with the same label apart. A `note` with another
  /// text or kind is another note. A `group-link-add` with another URL adds another link.
  private static let targets: [String: Set<String>] = [
    "new": ["path", "repository", "host", "issue", "parent"], "followup-add": ["repository", "branch"],
    "send": ["session"],
    "manager": ["new", "text"],
    "choose": [
      "session", "ref", "option", "options", "labels", "messages", "action", "label", "message", "text", "threads",
      "seen",
    ],
    "note": ["session", "text", "kind"], "group-link-add": ["group", "url"],
  ]

  /// The arguments whose lists of ids or picks name the same things in any order, however often one repeats.
  private static let sets: Set<String> = ["sessions", "targets", "options"]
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
