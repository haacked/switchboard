import SwitchboardCore

/// The marks of the sidebar's Operator row. They read `ChatMark` as a conversation's row does, so the row shows Needs
/// you only for a card, an open prompt, or a blocked claude, and never because the chat is idle or new.
struct OperatorRowMarks: Equatable {
  /// The progress mark during a turn, or the orange mark while something waits on the user.
  var trailing: ChatMark?
  /// The blue dot of an unread reply.
  var unreadDot: Bool

  init(_ session: SessionSummary?) {
    trailing = session.flatMap { ConversationRow.trailingMark(ChatMark($0)) }
    unreadDot = (session?.activity?.unread ?? 0) > 0
  }
}

/// New Task, in the Operator chat's header and in its offer row. sbd names what blocks a clear, and the button then
/// shows that as its help.
struct OperatorNewTask: Equatable {
  var disabled: Bool
  var help: String

  init(_ session: SessionSummary) {
    if let blocker = session.clearBlocker {
      disabled = true
      help = "You can't start a new task while \(blocker)."
    } else {
      disabled = false
      help = "Clear the Operator's context and start a new task. The earlier tasks stay listed above."
    }
  }
}

/// The row that offers a new task when sbd sends the Operator chat an end hint.
struct OperatorOffer: Equatable {
  var text: String
  /// Whether the hint says that a task ended, so Keep as Conversation has a task to carry.
  var taskEnded: Bool

  init?(_ session: SessionSummary) {
    guard let hint = session.endHint else { return nil }
    text = hint.text
    taskEnded = hint.reason == .task
  }

  /// The first prompt of the Manager conversation that Keep as Conversation starts. The summary comes first, so the
  /// conversation takes its name from it.
  static func conversationPrompt(_ task: OperatorTask) -> String {
    var lines = [
      task.summary, "",
      "The Operator chat did this task. Continue it here. The sessions that it started:",
    ]
    lines += task.sessions.map { "- " + SessionLink.markdown(name: $0.name, id: $0.id) }
    if task.sessions.isEmpty { lines.append("- none") }
    return lines.joined(separator: "\n")
  }
}

/// The message that the Operator chat's view shows while the current task has no messages, and when the user asks
/// for it with the header's ? button. The app holds the text, so it costs no tokens.
enum OperatorHelp {
  /// A kind of request that the Operator handles.
  enum Kind: CaseIterable, Hashable, Sendable {
    case startSessions, state, messageSession, followThrough, settings, projects, schedules
  }

  struct Example: Hashable, Sendable {
    var text: String
    var kind: Kind
  }

  static let title = "Operator"
  static let purpose =
    "I manage Switchboard for you. Ask me to start sessions, check on them, follow them through, or explain how "
    + "Switchboard is set up. I don't write code myself: I start a session that does."
  /// One example for each kind of request, so the user sees what to ask. A click puts an example's text in the
  /// Claude pane without sending it.
  static let examples = [
    Example(text: "Start a session to fix the flaky poller test in switchboard", kind: .startSessions),
    Example(
      text: "Start three sessions, one for each open issue labeled bug in haacked/switchboard", kind: .startSessions),
    Example(text: "What needs me right now?", kind: .state),
    Example(text: "Tell poller-fixed-order to also update the docs", kind: .messageSession),
    Example(text: "Merge it when it's ready, then remove its worktree", kind: .followThrough),
    Example(text: "What's my live cap, and which repos merge without asking?", kind: .settings),
    Example(text: "Make a project named Billing and move these sessions into it", kind: .projects),
    Example(text: "Every morning at 9, tell me which PRs are waiting on review", kind: .schedules),
  ]

  /// Whether `log` holds a message that the user wrote.
  static func hasUserMessage(_ log: [ChatMessage]) -> Bool { log.contains(where: \.isUserWritten) }
}

/// The earlier tasks that the Operator chat's view lists above the current conversation.
enum OperatorTaskHistory {
  static let limit = 20

  /// The newest `limit` tasks, oldest first. `newestFirst` is the answer of `operator-tasks`.
  static func shown(_ newestFirst: [OperatorTask]) -> [OperatorTask] {
    Array(newestFirst.prefix(limit).reversed())
  }
}
