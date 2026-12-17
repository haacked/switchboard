import SwitchboardCore

extension SessionSummary {
  /// Names the Claude conversation that the session has now. A `/resume` or a reset changes the Claude session id.
  /// A `/clear` can keep the id, and then only the conversation's start changes.
  var conversationKey: String { "\(claudeSessionId)/\(conversationStarted ?? 0)" }

  /// Changes when the Operator chat's log or its tasks can have changed: at a new conversation, a reply, a change
  /// of state, or a new end hint. The chat's strip reads both again when it changes.
  var operatorStripKey: String {
    "\(conversationKey)/\(lastReply?.count ?? 0)/\(state)/\(endHint?.key ?? "")"
  }
}

/// What the app last read of the Operator chat's log, and the state of the chat that it read it for.
struct OperatorLog: Equatable {
  /// The session's `operatorStripKey` when the app asked for the log.
  var stripKey: String
  /// `OperatorHelp.taskIsEmpty` of the log.
  var taskIsEmpty: Bool
}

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
  /// The hint's key when the hint says that a task ended, and nil for another hint.
  var taskKey: String?

  init?(_ session: SessionSummary) {
    guard let hint = session.endHint else { return nil }
    text = hint.text
    taskKey = hint.reason == .task ? hint.key : nil
  }

  /// The task that the offer names, for Keep as Conversation to carry. `tasks` is the answer of `operator-tasks`,
  /// which the view reads after the summary. It is nil until that answer lists the task, and for a hint that names
  /// no task.
  func task(in tasks: [OperatorTask]) -> OperatorTask? {
    taskKey.flatMap { key in tasks.first { EndHint.taskKey($0.t) == key } }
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

  /// Whether `log`, the answer of `chat-log` with no limit, shows that the task has no message that the user wrote.
  /// An answer of `ChatMessage.defaultLogLimit` messages can leave older ones out, so it shows nothing.
  static func taskIsEmpty(_ log: [ChatMessage]) -> Bool {
    log.count < ChatMessage.defaultLogLimit && !log.contains(where: \.isUserWritten)
  }

  /// Whether the chat's Claude pane shows its prompt, as far as sbd reports, so a pasted example lands there. A
  /// permission, question, or trust dialog covers the prompt, and so does a claude that can't go on. An MCP, send,
  /// or script card shows only in the app.
  static func promptShows(_ s: SessionSummary) -> Bool {
    let dialog = s.cards.contains {
      switch $0.kind {
      case .permission, .question, .trust: true
      case .send, .mcp, .script: false
      }
    }
    return !s.openPrompt && !dialog && !Triage.showsBlockedClaude(s)
  }
}

/// The earlier tasks that the Operator chat's view lists above the current conversation.
enum OperatorTaskHistory {
  static let limit = 20

  /// The newest `limit` tasks, oldest first. `newestFirst` is the answer of `operator-tasks`.
  static func shown(_ newestFirst: [OperatorTask]) -> [OperatorTask] {
    Array(newestFirst.prefix(limit).reversed())
  }
}
