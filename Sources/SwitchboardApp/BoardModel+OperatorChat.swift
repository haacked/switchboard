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
    chatLogs[s.id].map { !OperatorHelp.hasUserMessage($0) } == true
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

  /// Starts a Manager conversation that carries the Operator chat's newest task, and selects it.
  func keepOperatorTaskAsConversation() {
    guard let task = operatorTasks.first else { return }
    performAndSelect("manager", ["new": true, "text": .string(OperatorOffer.conversationPrompt(task))])
  }

  /// Puts an example request in the Operator chat's Claude pane without sending it, and focuses the pane. A stopped
  /// claude starts first, because tmux drops input to a stopped pane.
  func insertOperatorExample(_ text: String) {
    guard let s = operatorChatSession else { return }
    terminalInserts[s.id] = TerminalInsert(text: text, afterStart: !s.live)
    terminalFocus = s.id
    if !s.live { wake(s.id) }
  }
}
