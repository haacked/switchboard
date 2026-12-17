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

  /// Whether the view of `s` shows the Operator's controls: the header's New Task and ?, the task history, the help,
  /// and the offer. Only the chat that sbd keeps does. sbd answers `operator-tasks` and `operator-clear` for that
  /// chat alone, so any other Operator chat that the store holds shows as a plain conversation.
  func showsOperatorControls(_ s: SessionSummary) -> Bool {
    s.id == operatorChatSession?.id
  }

  /// Whether the view of the Operator chat `s` shows the help without the ? button.
  func operatorHelpShowsByItself(_ s: SessionSummary) -> Bool { OperatorHelp.taskIsEmpty(s) }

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

  /// Reads `operator-tasks` again while the Operator chat is selected and its offer names a task that the loaded
  /// answer lacks. The chat's strip reads the tasks once per change of the chat, so a read that failed then would
  /// leave the offer without its task. It starts no read while another has not answered.
  func loadOperatorTasksIfOfferLacksItsTask() {
    guard operatorTasksReads == 0, let s = operatorChatSession, s.id == selection, OperatorOffer(s)?.taskKey != nil,
      operatorTaskToKeep == nil
    else { return }
    loadOperatorTasks()
  }

  /// Shows the session that a task of the Operator chat started, as an in-app session link does. A session that sbd
  /// removed since `operator-tasks` answered sets the error banner. So does a session that the removal job holds,
  /// because no list shows it and a selection of it would show nothing.
  func openTaskSession(_ id: String) {
    if allSessions.contains(where: { $0.id == id && $0.isBeingRemoved }) {
      actionError = "Session \(id) is being removed"
      return
    }
    withNavVia("list") { openInAppLink(.id(id)) }
  }

  /// Puts an example request in the Operator chat's Claude pane without sending it, and focuses the pane. A stopped
  /// claude starts first, because tmux drops input to a stopped pane. It does nothing while the pane does not show
  /// its prompt. It reads the chat as the last refresh listed it, which can be newer than the view that the user
  /// clicked.
  func insertOperatorExample(_ text: String) {
    guard let s = operatorChatSession, OperatorHelp.promptShows(s) else { return }
    terminalInserts[s.id] = TerminalInsert(text: text, conversation: s.conversationKey, afterStart: !s.live)
    terminalFocus = s.id
    if !s.live { wake(s.id) }
  }

  /// The text that the Claude pane of the session `id` pastes now, or nil. It reads the session as the last refresh
  /// listed it. The pane pastes only while claude runs the conversation that showed when the user asked, and while
  /// the pane shows its prompt.
  func terminalInsert(for id: String) -> TerminalInsert? {
    allSessions.first { $0.id == id }.flatMap(terminalInsert(in:))
  }

  /// The pending insert of the session, when its Claude pane as `s` shows it can paste the insert.
  func terminalInsert(in s: SessionSummary) -> TerminalInsert? {
    guard s.live, OperatorHelp.promptShows(s), let insert = terminalInserts[s.id],
      insert.conversation == s.conversationKey
    else { return nil }
    return insert
  }

  /// Forgets each pending insert whose session is not in `list` or started another conversation there, such as the
  /// Operator chat after a clear. No pane pastes such an insert.
  func dropStaleTerminalInserts(_ list: [SessionSummary]) {
    for (id, insert) in terminalInserts
    where list.first(where: { $0.id == id })?.conversationKey != insert.conversation {
      terminalInserts[id] = nil
    }
  }
}
