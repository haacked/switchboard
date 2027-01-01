import SwiftUI
import SwitchboardCore

/// The lists of the list column whose rows select a session.
enum SessionList: Hashable, CaseIterable {
  case sessions, chats

  /// The list that holds `session`.
  init(_ session: SessionSummary) { self = session.kind.isConversation ? .chats : .sessions }

  init?(_ view: MainView) {
    guard let list = Self.allCases.first(where: { $0.view == view }) else { return nil }
    self = list
  }

  var view: MainView {
    switch self {
    case .sessions: .sessions
    case .chats: .chats
    }
  }
}

extension BoardModel {
  /// The `List(selection:)` of `list`. It shows `multiSelection` while that holds two or more ids, and the set
  /// of `selection` otherwise. A Board selection of one card does not show. A click on a row that already shows
  /// as the only selected one changes nothing, so the setter would not run and the row would not open. A set
  /// with two or more ids replaces `multiSelection` and leaves `selection` alone, so it records no history. A
  /// set with one id or none ends the multi-selection and sets `selection`. The Operator row never joins a
  /// multi-selection. Its placeholder, which shows before sbd creates the chat, asks sbd for the chat. A list that the
  /// window hides keeps the selection that it had last, because a list scrolls to a selection that changes.
  /// It changes no selection. An empty set leaves the list up with nothing selected.
  func selection(in list: SessionList) -> Binding<Set<String>> {
    Binding(
      get: {
        guard self.shownView == list.view else {
          return self.lastMultiSelection[list] ?? Set(self.lastSelection[list].map { [$0] } ?? [])
        }
        return self.showsMultiSelection ? self.multiSelection : Set(self.selection.map { [$0] } ?? [])
      },
      set: { selected in
        guard self.shownView == list.view else { return }
        if selected == [Self.operatorRowPlaceholder] {
          self.openOperatorChat()
          return
        }
        let ids = selected.count > 1 ? selected.subtracting([self.operatorRowTag]) : selected
        if ids.count > 1 {
          self.setMultiSelection(ids)
          return
        }
        if !self.multiSelection.isEmpty { self.multiSelection = [] }
        guard self.selection != ids.first else { return }
        self.navigate {
          self.mainView = list.view
          self.selection = ids.first
        }
        if ids.isEmpty { self.lastSelection[list] = nil }
      })
  }

  /// The selection that a click on the rail item of `list` shows again: the session that was selected there last, and
  /// the rows of the list's last multi-selection. Each counts only while the list draws its row. Without the session,
  /// the first of those rows is the selected one. It is nil when the list draws none of them.
  func keptSelection(in list: SessionList) -> (id: String, rows: Set<String>)? {
    let drawn = order(of: list)
    let rows = (lastMultiSelection[list] ?? []).intersection(drawn)
    let last = lastSelection[list].flatMap { drawn.contains($0) ? $0 : nil }
    guard let id = last ?? drawn.first(where: rows.contains) else { return nil }
    return (id, rows.count > 1 ? rows : [])
  }

  var showsMultiSelection: Bool { multiSelection.count > 1 }

  /// Whether the detail pane shows `MultiSelectionView`. The Board shows its own selection in place.
  var showsMultiSelectionPane: Bool { showsMultiSelection && visibleView != .board }

  /// The multi-selected sessions in the order that their lists show them. It includes rows in collapsed sections
  /// and rows that the search field hides, because the Board selects cards that the field hides.
  var multiSelected: [SessionSummary] { sidebarRows.filter { multiSelection.contains($0.id) } }

  /// The number of multi-selected sessions that a work-scope plan can delete, or 0 while fewer than two are selected.
  /// sbd skips the others.
  var removableSelectionCount: Int { showsMultiSelection ? multiSelected.filter(\.isRemovableWork).count : 0 }

  private var sidebarRows: [SessionSummary] {
    let c = conversations
    return c.pinned + c.active + c.archived + Self.sidebarGroups(workBoard).flatMap { $0.rows.map(\.session) }
  }

  /// Sets `multiSelection` to `ids`, the ids that are still listed after a refresh or a filter change. With
  /// `onBoard`, the Board showed before the refresh, so `ids` stay its selection and `selection` stays nil,
  /// which keeps the Board showing. Otherwise one id left becomes `selection`, as a list's set with one id
  /// makes it. With two or more left and no `selection`, the first of them in list order becomes `selection`
  /// first, because setting `selection` empties `multiSelection`. History and the Session menu then still have
  /// a session.
  func keepMultiSelection(_ ids: Set<String>, onBoard: Bool) {
    if !onBoard, ids.count == 1 {
      selection = ids.first
      return
    }
    if !onBoard, ids.count > 1, selection == nil {
      selection = sidebarRows.first { ids.contains($0.id) }?.id ?? ids.min()
    }
    setMultiSelection(ids)
  }

  /// Sets `multiSelection` only when `ids` differ, so an equal set publishes no change.
  func setMultiSelection(_ ids: Set<String>) {
    if multiSelection != ids { multiSelection = ids }
  }
}

/// The detail pane while a list selects two or more sessions.
struct MultiSelectionView: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    let sessions = model.multiSelected
    VStack(spacing: 12) {
      Text(DoneRemovalText.selected(sessions.count)).font(.title2.bold())
      DeleteSelectedButton(count: sessions.filter(\.isRemovableWork).count)
      ScrollView {
        VStack(alignment: .leading, spacing: 6) {
          ForEach(sessions) { session in
            HStack {
              Text(session.name).lineLimit(1)
              Spacer()
              StateBadge(state: session.state)
            }
          }
        }
        .frame(maxWidth: 420)
      }
    }
    .padding()
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

/// Asks sbd for a plan to delete the multi-selection, and shows it in the removal sheet.
struct DeleteSelectedButton: View {
  @EnvironmentObject var model: BoardModel
  let count: Int

  var body: some View {
    Button(role: .destructive) {
      model.checkSelectionRemoval()
    } label: {
      Label(DoneRemovalText.deleteSessions(count), systemImage: "trash")
    }
    .buttonStyle(.borderless)
    .disabled(count == 0 || model.showingDoneRemoval)
    .help("Delete the selected sessions, with their worktrees, and their branches when the PR merged…")
    .clickAnchor("delete-selected")
  }
}
