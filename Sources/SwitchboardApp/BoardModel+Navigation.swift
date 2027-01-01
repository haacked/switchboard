import AppKit
import SwitchboardCore

extension BoardModel {
  /// The rows of a list in the order that it draws them. Sessions leaves out the rows of a collapsed section. Chats
  /// starts with the Operator chat, once sbd has created it, and leaves out the archived conversations while the
  /// archive is closed.
  func order(of list: SessionList) -> [String] {
    switch list {
    case .sessions: sidebarGroups.filter { !collapsed.contains($0.key) }.flatMap { $0.rows.map(\.id) }
    case .chats: (operatorChatSession.map { [$0.id] } ?? []) + conversationOrder.map(\.id)
    }
  }

  /// The view whose rail item is selected. A selected session is in Sessions or Chats, whichever lists it. A session
  /// that sbd has not listed yet leaves the main view up.
  var shownView: MainView { selected.map { SessionList($0).view } ?? mainView }

  /// Shows `view` as a click on its rail item does, and moves the keyboard focus to its list. Sessions and Chats come
  /// back with the selection that `keptSelection(in:)` gives.
  func open(_ view: MainView) {
    guard shownMainViews.contains(view) else { return }
    if SessionList(view) != nil, shownView == view {
      // Setting `selection`, even to its own value, would end a multi-selection.
      navigate { mainView = view }
    } else if let list = SessionList(view), let kept = keptSelection(in: list) {
      navigate {
        // The selection changes first, so that it leaves the view that shows now.
        selection = kept.id
        mainView = view
        if !kept.rows.isEmpty { setMultiSelection(kept.rows) }
      }
    } else {
      show(view)
    }
    requestListFocus()
  }

  /// Moves the main view to the Inbox when no tab shows it any more. A selected session stays selected.
  func leaveHiddenMainView() {
    guard !shownMainViews.contains(mainView) else { return }
    withNavVia("auto") { navigate(.replace) { mainView = .inbox } }
  }

  /// Asks the list that the rail shows to take keyboard focus.
  func requestListFocus() { listFocusRequests += 1 }

  /// Closes the search panel and selects `id` as a click on its row does, even when the session has an Inbox
  /// item.
  func openFromSearch(_ id: String) {
    showingSearch = false
    guard let session = board.first(where: { $0.id == id }) else { return }
    withNavVia("search") { showInSidebar(session) }
  }

  /// Selects the session as a click on its row does, and makes its list show the row. A work session's collapsed
  /// section opens, and the search field clears when its query hides the session. The archive opens for an
  /// archived conversation.
  func showInSidebar(_ session: SessionSummary) {
    if session.kind == .work { collapsed.remove(SidebarGroup.Key(session)) }
    openArchive(of: session)
    selection = session.id
    // Setting `selection` widens a filter that hides the session. The query check has to read the widened filter.
    if session.kind == .work, sidebarQueryHides(session) { sidebarQuery = "" }
    // A list focus request would take keyboard focus from an open sheet's fields.
    if !presentingSheet { requestListFocus() }
  }

  /// Opens the Archive groups that list the conversation when it is archived: the Chats list's, and the group column's
  /// for a group chat.
  func openArchive(of session: SessionSummary) {
    guard session.activity?.archived == true, session.kind.isUserConversation else { return }
    showingArchive = true
    if session.kind == .chat, let group = session.chat { shownChatArchives.insert(group) }
  }

  /// The focused Board card while the Board still shows it, else the first card, as the Inbox falls back to
  /// its first item.
  var currentBoardCard: String? { boardFocus.flatMap { boardGrid.contains($0) ? $0 : nil } ?? boardGrid.first }

  /// Focuses the Board card `id` and scrolls the Board to it.
  func jumpToBoardCard(_ id: String) {
    boardFocus = id
    boardJumps += 1
  }

  func moveBoardFocus(_ direction: BoardDirection) {
    boardFocus = boardGrid.move(from: currentBoardCard, direction) ?? boardFocus
    boardJumps += 1
  }

  /// Steps to the next or previous session, around the ends, in the list or on the Board, whichever shows. Then that
  /// view takes keyboard focus, so the arrow keys move from there.
  func selectAdjacentSession(by step: Int) {
    switch visibleView {
    case nil, .sessions, .chats:
      let order = order(of: SessionList(shownView) ?? .sessions)
      if let next = ListStep.step(order, from: selection, by: step, wrap: true) { selection = next }
    case .inbox:
      moveInbox(by: step)
    case .board:
      if let next = ListStep.step(boardGrid.readingOrder, from: currentBoardCard, by: step, wrap: true) {
        jumpToBoardCard(next)
      }
    case .issues:
      moveIssue(by: step)
    case .loops:
      moveLoop(by: step)
    case .selfDriving:
      moveReport(by: step)
    case .source(let id):
      moveItem(of: id, by: step)
    }
    requestListFocus()
  }

  /// The session whose Claude terminal ⌘T and Return go into: the selected session, else the current Inbox
  /// item or Board card. Without a selection, Sessions and Chats show no terminal. The Issues, Loops, Self-driving, and
  /// source views draw no terminal.
  var terminalTarget: SessionSummary? {
    switch visibleView {
    case nil: return selected
    case .inbox:
      let id = currentInboxItem
      return sessions.first { $0.id == id }
    case .board:
      let id = currentBoardCard
      return board.first { $0.id == id }
    case .sessions, .chats, .issues, .loops, .selfDriving, .source: return nil
    }
  }

  var canFocusTerminal: Bool { terminalTarget.map(showsClaudeTerminal) ?? false }

  /// Puts keyboard focus in the target session's Claude terminal. The Inbox keeps showing an item whose
  /// terminal shows in place. Any other target is selected first, so its terminal shows.
  func focusTerminal() {
    guard let target = terminalTarget, showsClaudeTerminal(target) else { return }
    if !inboxShowsTerminal(target) { selection = target.id }
    terminalFocus = target.id
  }

  /// Whether the Inbox shows `target`'s terminal in its right pane.
  private func inboxShowsTerminal(_ target: SessionSummary) -> Bool {
    visibleView == .inbox && TriageDetail.pane(for: target, showingTerminal: showingTerminal) == .terminal
  }

  /// Shows the current Inbox item's terminal in the Inbox's right pane and puts keyboard focus in it.
  func openInboxTerminal() {
    showingTerminal = true
    focusTerminal()
  }

  /// Shows the session's whole conversation: a conversation's own view, or another session's terminal in the Inbox.
  func openTranscript(_ session: SessionSummary) {
    switch session.transcriptTarget {
    case .session:
      selection = session.id
    case .terminal: openInboxTerminal()
    case nil: break
    }
  }

  /// Clears the terminal focus request while it still names `id`.
  func releaseTerminalFocus(_ id: String) {
    if terminalFocus == id { terminalFocus = nil }
  }

  /// The session whose terminal view shows now. The Board and an Inbox summary have no terminal view.
  var terminalViewTarget: SessionSummary? {
    guard let target = terminalTarget, target.docket == nil, showsClaudeTerminal(target) else { return nil }
    switch visibleView {
    case nil: return target
    case .inbox: return inboxShowsTerminal(target) ? target : nil
    case .sessions, .board, .chats, .issues, .loops, .selfDriving, .source: return nil
    }
  }

  private func showsClaudeTerminal(_ session: SessionSummary) -> Bool {
    session.hasTerminals && !session.waitsToStart
  }
}

/// What the Board draws: a lane per repo or group with a cell for each of
/// `columns`, and the Done footer. `grid` holds the ids of the cells' cards,
/// so the arrow keys reach exactly the drawn cards.
struct BoardLayout {
  struct Lane: Identifiable {
    var id: String
    var title: String
    var group: GroupSummary?
    var cells: [[SessionSummary]]
  }

  var columns: [BoardColumn]
  var lanes: [Lane]
  var done: [SessionSummary]
  var grid: BoardGrid
}

extension BoardModel {
  func boardLayout(lanes kind: BoardLanes) -> BoardLayout {
    let board = workBoard
    let open = board.filter { !MergeBoard.isDone($0) }
    let rows: [(id: String, title: String, group: GroupSummary?, sessions: [SessionSummary])]
    switch kind {
    case .repo:
      rows = MergeBoard.repoLanes(open, labels: RepoLabels.labels(board, fullName: true)).map {
        ("repo-\($0.id)", $0.title, nil, $0.sessions)
      }
    case .group:
      rows = BoardRows.make(sessions: open, groups: shownGroups).map { row in
        (row.id, row.title, groups.first { $0.id == row.group }, row.sessions)
      }
    }
    let lanes = rows.map { row in
      BoardLayout.Lane(
        id: row.id, title: row.title, group: row.group,
        cells: MergeBoard.columns.map { MergeBoard.cards(row.sessions, in: $0) })
    }
    return BoardLayout(
      columns: MergeBoard.columns, lanes: lanes, done: board.filter(MergeBoard.isDone),
      grid: BoardGrid(lanes: lanes.map { $0.cells.map { $0.map(\.id) } }))
  }
}

/// Where "Open in transcript" shows a session's whole conversation.
enum TranscriptTarget: Equatable {
  /// The session's own view. The Inbox leaves out some of a conversation's cards, such as a group message that waits for the user.
  case session
  /// The terminal of the Inbox item.
  case terminal
}

extension SessionSummary {
  /// A conversation's own view, or the terminal of another session that runs claude.
  var transcriptTarget: TranscriptTarget? {
    guard runsClaude, !waitsToStart else { return nil }
    return kind.isConversation ? .session : .terminal
  }
}
