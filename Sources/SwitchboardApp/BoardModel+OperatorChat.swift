import SwitchboardCore

/// The Operator chat: the sidebar's first row, its view's task history and help message, and New Task.
extension BoardModel {
  /// The tag of the Operator row before sbd creates the chat. Selecting it asks sbd for the chat.
  static let operatorRowPlaceholder = "operator-chat-row"

  /// The Operator chat. It reads every listed session, so neither filter nor the search field hides it.
  var operatorChatSession: SessionSummary? { Self.keptSession(.operatorChat, in: allSessions) }

  /// The Operator row's tag: the chat's id, or `operatorRowPlaceholder` before sbd creates the chat.
  var operatorRowTag: String { operatorChatSession?.id ?? Self.operatorRowPlaceholder }

  /// Selects the Operator chat. sbd creates it when none exists. With `focus`, its Claude terminal takes keyboard
  /// focus once it shows.
  func openOperatorChat(focus: Bool = false) {
    performAndSelect("operator-chat", [:]) { id in
      if focus { self.terminalFocus = id }
    }
  }

  /// Whether the view of the Operator chat `s` shows the help without the ? button: its log has loaded and holds no
  /// message that the user wrote. Until the log loads, the help would flash over a conversation that has messages.
  func operatorHelpShowsByItself(_ s: SessionSummary) -> Bool {
    chatLogs[s.id].map(OperatorHelp.taskIsEmpty) == true
  }

  /// Whether the view of the Operator chat `s` shows the help, by itself or because the user pressed ?.
  func operatorHelpShown(_ s: SessionSummary) -> Bool {
    showingOperatorHelp || operatorHelpShowsByItself(s)
  }

  /// Clears the Operator chat's context. sbd refuses while something blocks a clear, and the banner shows why.
  func startNewOperatorTask() {
    // The clear gives the chat a new Claude session id. The chat's strip then reloads the tasks.
    perform("operator-clear", [:]) { _ in self.showingOperatorHelp = false }
  }

  /// The task that Keep as Conversation carries now, or nil when the chat's offer names no task that
  /// `operator-tasks` listed. The offer row shows the button only for a task.
  var operatorTaskToKeep: OperatorTask? {
    operatorChatSession.flatMap(OperatorOffer.init)?.task(in: operatorTasks)
  }

  /// Starts a Manager conversation that carries `operatorTaskToKeep`, and selects it.
  func keepOperatorTaskAsConversation() {
    guard let task = operatorTaskToKeep else { return }
    performAndSelect("manager", ["new": true, "text": .string(OperatorOffer.conversationPrompt(task))])
  }

  /// Shows the session that a task of the Operator chat started, as an in-app session link does. A session that sbd
  /// removed since `operator-tasks` answered sets the error banner.
  func openTaskSession(_ id: String) {
    withNavVia("list") { openInAppLink(.id(id)) }
  }

  /// Puts an example request in the Operator chat's Claude pane without sending it, and focuses the pane. A stopped
  /// claude starts first, because tmux drops input to a stopped pane. It does nothing while the pane does not show
  /// its prompt.
  func insertOperatorExample(_ text: String) {
    guard let s = operatorChatSession, OperatorHelp.promptShows(s) else { return }
    terminalInserts[s.id] = TerminalInsert(text: text, conversation: s.claudeSessionId, afterStart: !s.live)
    terminalFocus = s.id
    if !s.live { wake(s.id) }
  }

  /// The text that the Claude pane of `s` pastes now, or nil. The pane pastes only while claude runs the
  /// conversation that showed when the user asked, and while the pane shows its prompt.
  func terminalInsert(for s: SessionSummary) -> TerminalInsert? {
    guard s.live, OperatorHelp.promptShows(s), let insert = terminalInserts[s.id],
      insert.conversation == s.claudeSessionId
    else { return nil }
    return insert
  }

  /// Forgets each pending insert whose session is not in `list` or started another conversation there, such as the
  /// Operator chat after a clear. No pane pastes such an insert.
  func dropStaleTerminalInserts(_ list: [SessionSummary]) {
    for (id, insert) in terminalInserts
    where list.first(where: { $0.id == id })?.claudeSessionId != insert.conversation {
      terminalInserts[id] = nil
    }
  }
}
