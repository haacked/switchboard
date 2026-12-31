import AppKit
import SwitchboardCore

/// An action on the current Inbox item, saved at the click.
struct InboxAdvance: Equatable {
  let item: String
  /// The Inbox's ids at the click, in list order.
  let order: [String]
  /// `inboxFocus` at the click.
  let focus: String?
  /// For a card answer, the session's other cards that were in `answering` at the click. Empty otherwise.
  var cards: Set<Int64> = []
  /// For a draft's post, the keys of the item's other drafts whose posts were in flight at the click.
  var drafts: Set<String> = []
}

extension BoardModel {
  /// The focused Inbox session while it exists, else `firstInboxRow`. A session
  /// that leaves the list on its own, such as one that starts a turn, stays
  /// shown. An action that the user takes on the item moves the Inbox on.
  var currentInboxItem: String? {
    sessions.contains { $0.id == inboxFocus } ? inboxFocus : firstInboxRow
  }

  /// The session that the Inbox shows without a focus: the first item, else the first session with kept text.
  var firstInboxRow: String? { (triage.first ?? keptTextSessions.first)?.id }

  func keptDrafts(of session: String) -> [KeptDraft] { keptDrafts.filter { $0.session == session } }

  /// The kept text of sessions that are no longer listed. No Inbox row or session view can show it.
  var goneSessionDrafts: [KeptDraft] { keptDrafts.filter(\.sessionGone) }

  private var sessionsWithKeptText: Set<String> { Set(keptDrafts.map(\.session)) }

  /// The shown sessions that hold kept text and have no Inbox item, longest in their state first. They don't count
  /// as needing the user.
  var keptTextSessions: [SessionSummary] {
    let kept = sessionsWithKeptText
    // `triage` sorts every session, so the cheap check runs first.
    guard !kept.isEmpty else { return [] }
    let items = Set(triage.map(\.id))
    return sessions.filter { kept.contains($0.id) && !items.contains($0.id) }
      .sorted { ($0.since, $0.id) < ($1.since, $1.id) }
  }

  /// How many sessions with kept text the filter hides.
  var hiddenKeptText: Int {
    let kept = sessionsWithKeptText
    return listedBoard.count { kept.contains($0.id) } - board.count { kept.contains($0.id) }
  }

  /// Moves the Inbox's focus to the next item when `id` is the current one,
  /// because the user set that item aside.
  func stepInboxPast(_ id: String) {
    guard currentInboxItem == id else { return }
    advanceInbox(InboxAdvance(item: id, order: inboxOrder, focus: inboxFocus), record: .replace)
  }

  /// The session that the Session menu's Acknowledge acts on: the current
  /// Inbox item while the Inbox shows, else the selected session.
  var acknowledgeTarget: SessionSummary? {
    visibleView == .inbox ? sessions.first { $0.id == currentInboxItem } : selected
  }

  /// Whether the Session menu's Acknowledge is on. Acknowledge moves the Inbox to the next item, which replaces the
  /// view that owns a sheet, so it is off while the main window has a sheet.
  var canAcknowledgeFromMenu: Bool { !anySheetOpen && acknowledgeTarget?.canAcknowledge == true }

  /// Opens a Board card. A session in the Inbox list is focused there and
  /// scrolled into view. Any other session opens directly. Its own view shows
  /// its kept text.
  func openFromBoard(_ id: String) {
    guard triage.contains(where: { $0.id == id }) else {
      selection = id
      return
    }
    navigate {
      show(.inbox)
      inboxFocus = id
    }
    inboxOpenedFromBoard = id
    inboxJumps += 1
  }

  /// Focuses the Inbox row `step` places after the current one. With `wrap`,
  /// the step goes around the end of the list, else it stops there.
  func moveInbox(by step: Int, wrap: Bool = true) { moveInbox(by: step, wrap: wrap, in: inboxRows) }

  /// Focuses the next Inbox item and skips the sessions that only hold kept text.
  func moveToNextInboxItem() { moveInbox(by: 1, wrap: true, in: inboxOrder) }

  private func moveInbox(by step: Int, wrap: Bool, in ids: [String]) {
    guard let next = ListStep.step(ids, from: currentInboxItem, by: step, wrap: wrap) else { return }
    inboxFocus = next
    inboxJumps += 1
  }

  /// Moves to the next Inbox item while the Inbox shows. Otherwise selects
  /// the next session that needs you, after the selected one.
  func selectNextNeedingYou() {
    if visibleView == .inbox {
      guard !triage.isEmpty else { return }
      moveToNextInboxItem()
      resignInboxField()
    } else if let next = ListStep.step(needsUser.map(\.id), from: selection, by: 1, wrap: true) {
      selection = next
    }
  }

  /// Moves the Inbox's focus `step` items on while the Inbox shows and no multi-selection replaces it. The list then
  /// takes keyboard focus, and the arrow keys move from the new item. Otherwise selects the Inbox session `step` places
  /// from the selected one, which opens its view. With no selected session, or a selected session that has no Inbox
  /// row, the step starts before the first item, or after the last for a backward step. The step goes around the
  /// ends of the list.
  func selectAdjacentInboxItem(by step: Int) {
    if visibleView == .inbox, !showsMultiSelectionPane {
      guard !inboxRows.isEmpty else { return }
      moveInbox(by: step)
      requestListFocus()
    } else if let next = ListStep.step(inboxRows, from: selection, by: step, wrap: true) {
      selection = next
    }
  }

  /// The advance for an action on `id`, saved at the click, or nil when the action doesn't move the Inbox on. It
  /// moves on only when the Inbox shows `id` as its current item, `id` is in the list, no multi-selection replaces
  /// the Inbox, a Board double-click didn't open `id`, and `finishes` says the action leaves nothing open on it.
  /// `cards` and `drafts` name the other requests in flight that the advance counts on.
  func inboxAdvance(
    for id: String, finishes: Bool = true, cards: Set<Int64> = [], drafts: Set<String> = []
  ) -> InboxAdvance? {
    // `triage` sorts every session, so the cheap checks run first.
    guard finishes, inboxShows(id) else { return nil }
    let order = inboxOrder
    guard order.contains(id), currentInboxItem == id else { return nil }
    // The pane stays on the item when a refresh drops it before sbd answers, so Back still finds it. A focus on a
    // session that the filter hides doesn't pin the item that the pane shows.
    if inboxFocus != id { navigate(.replace) { inboxFocus = id } }
    return InboxAdvance(item: id, order: order, focus: inboxFocus, cards: cards, drafts: drafts)
  }

  /// Whether the Inbox item of `id` has nothing open once the requests in flight finish: each card that the item
  /// shows is being answered, each draft that can post is posting, and each overdue wait is being cleared. `posting`
  /// names the draft of an action whose request has not started yet. A `message` answers a deferred card.
  func inboxItemFinishes(_ id: String, posting: Int? = nil, message: Bool = false) -> Bool {
    guard let session = sessions.first(where: { $0.id == id }), let item = session.triage else { return true }
    // Other sessions' group messages leave the pane once the session's own cards close.
    let cards = item.source == .card ? session.cards.filter { !(message && $0.deferred) } : []
    let drafts = item.drafts.filter { draft in
      draft.post.postable != nil && draft.number != posting
        && !postingDrafts.contains(MessageDrafts.replyKey(session: id, ref: item.draftRef, number: draft.number))
    }
    guard let waits = overdueWaitKeys(item, on: session) else { return false }
    return cards.allSatisfy { answering.contains($0.id) } && drafts.isEmpty && waits.isSubset(of: clearingWaits)
  }

  /// The overdue waits that `item` names, each with the session that holds it, because two sessions can each hold a
  /// wait with the same id. Nil when the app lists no holder.
  private func overdueWaitKeys(_ item: TriageItem, on session: SessionSummary) -> Set<WaitKey>? {
    guard !item.details.overdueWaits.isEmpty else { return [] }
    guard let holder = DecisionCard.waitPanelSession(item, on: session, sessions: allSessions) else { return nil }
    return Set(item.details.overdueWaits.map { WaitKey(session: holder.id, wait: $0) })
  }

  /// Whether the Inbox item of `id` names `wait` as overdue.
  func inboxItem(_ id: String, names wait: WaitKey) -> Bool {
    guard let session = allSessions.first(where: { $0.id == id }), let item = session.triage else { return false }
    return overdueWaitKeys(item, on: session)?.contains(wait) == true
  }

  /// The ids of the Inbox's items in the order that the list draws them: the highlighted items, then one section per
  /// state. An action moves the Inbox on in this order, so it never passes an item for a session with kept text.
  var inboxOrder: [String] { Triage.sections(triage).flatMap { $0.sessions.map(\.id) } }

  /// The ids of every row that the Inbox list draws: the items, then the sessions with kept text.
  var inboxRows: [String] { inboxOrder + keptTextSessions.map(\.id) }

  /// Moves to the successor of the acted item when `inboxAdvanceHolds` says the user is still where they acted. A
  /// nil advance does nothing.
  func completeInboxAdvance(_ advance: InboxAdvance?) {
    guard let advance, inboxAdvanceHolds(advance) else { return }
    advanceInbox(advance, record: .push)
  }

  /// Whether the user is still where they acted: the Inbox shows, no multi-selection replaces it, the focus has not
  /// moved, the pane still shows the item, a Board double-click didn't reopen it, and no other request that the
  /// advance counted on was refused. `perform` reads it before the action's own success closure, which can take
  /// the item out of the list, as a Retry of a failed removal does.
  func inboxAdvanceHolds(_ advance: InboxAdvance) -> Bool {
    // A removal that sbd queued hides the session, so the pane falls back to another item without a move.
    let shown = currentInboxItem == advance.item || allSessions.first { $0.id == advance.item }?.isBeingRemoved == true
    return inboxShows(advance.item) && inboxFocus == advance.focus && shown
      && !advance.cards.contains(where: { cardErrors[$0] != nil })
      && !advance.drafts.contains(where: { draftErrors[$0] != nil })
  }

  /// Focuses the item after `advance.item` in the order the user saw, scrolls to it, and takes the keyboard
  /// focus from a field that the Inbox reuses for the next item. With no other item, the focus clears, so the
  /// Inbox shows the first session with kept text, or its empty state, once the acted item leaves the list.
  func advanceInbox(_ advance: InboxAdvance, record: NavRecord) {
    let next = ListStep.successor(of: advance.item, in: advance.order, remaining: inboxOrder)
    navigate(record) { inboxFocus = next }
    // The Inbox still shows the item as its first one, so this navigation added no history entry for it.
    if next == nil, record == .push, location.place == .inbox(advance.item) { inboxAnsweredLast = advance.item }
    inboxJumps += 1
    if visibleView == .inbox { resignInboxField() }
  }

  /// Whether the Inbox can move on from `id`: the Inbox shows, no multi-selection replaces it, and a Board
  /// double-click didn't open `id`.
  private func inboxShows(_ id: String) -> Bool {
    visibleView == .inbox && !showsMultiSelectionPane && inboxOpenedFromBoard != id
  }

  /// A field in the item that scrolls away would keep the keystrokes. A sheet or another window that is key keeps
  /// its own field.
  private func resignInboxField() { NSApp.switchboardWindow?.makeFirstResponder(nil) }

  /// The shown Inbox session when it is not in the Inbox list, such as one Claude works on after an answer.
  var leftInboxItem: SessionSummary? {
    guard let id = currentInboxItem, !inboxRows.contains(id) else { return nil }
    return sessions.first { $0.id == id }
  }
}
