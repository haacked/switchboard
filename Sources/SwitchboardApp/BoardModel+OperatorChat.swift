import SwitchboardCore

/// The Operator chat: the Chats list's first row, its view's task history and help message, and New Task.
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

  /// Starts a Manager conversation that carries `operatorTaskToKeep`, and selects it. `shown` is the hint key of the
  /// offer row that the user clicked. A row that a refresh has not redrawn yet can show an earlier task, and a
  /// click on it does nothing.
  func keepOperatorTaskAsConversation(shown: String?) {
    guard let task = operatorTaskToKeep, operatorChatSession?.endHint?.key == shown else { return }
    performAndSelect("manager", ["new": true, "text": .string(OperatorOffer.conversationPrompt(task))])
  }

  private var operatorOfferLacksItsTask: Bool {
    operatorChatSession.flatMap(OperatorOffer.init)?.taskKey != nil && operatorTaskToKeep == nil
  }

  /// Reads `operator-tasks`, and reads it again every `retry` while the chat's offer names a task that the answer
  /// lacks, as it does after a failed read. The chat's strip runs this while it is on screen, in the Chats list's
  /// session view or the Inbox's, and cancels it when the chat changes or the strip goes away.
  func keepOperatorTasksLoaded(retry: Duration = .seconds(1)) async {
    loadOperatorTasks()
    while (try? await Task.sleep(for: retry)) != nil, operatorTasksRead.running || operatorOfferLacksItsTask {
      if !operatorTasksRead.running { loadOperatorTasks() }
    }
  }

  /// Shows the session that a task of the Operator chat started, as an in-app session link does. A session that sbd
  /// removed since `operator-tasks` answered sets the error banner. So does a session that the removal job holds,
  /// because no list shows it and a selection of it would show nothing.
  func openTaskSession(_ id: String) {
    if allSessions.contains(where: { $0.id == id && $0.isBeingRemoved }) {
      showError("Session \(id) is being removed", from: UserAction(opening: .id(id)))
      return
    }
    withNavVia("list") { openInAppLink(.id(id)) }
  }

  /// Puts an example request in the Operator chat's Claude pane without sending it, and focuses the pane. A stopped
  /// claude starts first, because tmux drops input to a stopped pane. It does nothing while the pane does not show
  /// its prompt. It reads the chat as the last refresh listed it, which can be newer than the view that the user
  /// clicked. It does nothing while the pane holds typed text, which the example would mix with.
  func insertOperatorExample(_ text: String) {
    guard let s = operatorChatSession, OperatorHelp.promptShows(s), !holdsInput(s.id) else { return }
    terminalInserts[s.id] = TerminalInsert(text: text, conversation: s.conversationKey, afterStart: !s.live)
    terminalFocus = s.id
    // The user asked for the chat, so its start goes ahead of the queue, as it does for a message to the chat.
    if !s.live { wake(s.id, keepsQueue: false) }
  }

  /// The text that the Claude pane of the session `id` pastes now, or nil. It reads the session as the last refresh
  /// listed it. The pane pastes only while claude runs the conversation that showed when the user asked, and while
  /// the pane shows its prompt.
  func terminalInsert(for id: String) -> TerminalInsert? {
    allSessions.first { $0.id == id }.flatMap(terminalInsert(in:))
  }

  /// The pending insert of the session, when its Claude pane as `s` shows it can paste the insert.
  func terminalInsert(in s: SessionSummary) -> TerminalInsert? {
    guard s.live, !holdsInput(s.id), OperatorHelp.promptShows(s), let insert = terminalInserts[s.id],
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
