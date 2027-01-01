import SwiftUI
import SwitchboardCore

/// The work sessions, grouped by what each one needs, with a search field above them.
struct SessionsList: View {
  @EnvironmentObject var model: BoardModel
  @FocusState private var focused: Bool
  /// The repo label of each session.
  let repos: [String: String]

  var body: some View {
    let activeAccount = model.activeAccountFolder
    let removableSelection = model.multiSelectionRemovableCount
    let groups = model.sidebarGroups
    let selection = model.selection(in: .sessions)
    let selected = selection.wrappedValue
    List(selection: selection) {
      if groups.isEmpty && model.filterHidesAllWork { FilterHidesAll() }
      if groups.isEmpty && model.sidebarQueryHidesAll { ContentUnavailableView.search(text: model.sidebarQuery) }
      ForEach(groups) { group in
        Section(isExpanded: expanded(group.key)) {
          ForEach(group.rows) { row in
            HStack(spacing: 4) {
              SessionRow(
                session: row.session, activeAccount: activeAccount, repo: repos[row.id], hoverCard: model.hoverCard
              )
              .clickAnchor(row.id)
              NotesButton(session: row.session)
              if CleanupOffer.canCleanUp(row.session) { CleanupButton(session: row.session) }
              if row.session.isRemovableDone { DeleteButton(session: row.session) }
              if group.key == .paused { ResumeButton(session: row.session) }
            }
            .highlightRing(row.session.isHighlighted, cornerRadius: 4, outset: 2)
            .padding(.leading, CGFloat(row.depth) * 14).tag(row.id)
            .sidebarRowChrome(selected: selected.contains(row.id))
            .contextMenu { SessionMenuItems(session: row.session, removableSelection: removableSelection) }
          }
        } header: {
          HStack {
            Text(group.key.title)
            Spacer()
            if group.key == .state(.done) { DeleteAllDoneButton() }
            Text("\(group.rows.count)").monospacedDigit()
          }
          .sectionLabel()
        }
      }
    }
    .sessionListKeys(.sessions, $focused, model: model)
    .onKeyPress(keys: [.delete]) { press in
      guard SelectionKey.action(press.key, modifiers: press.modifiers) == .delete, model.showsMultiSelection,
        removableSelection > 0, !model.showingDoneRemoval
      else { return .ignored }
      model.checkSelectionRemoval()
      return .handled
    }
    .overlay {
      if groups.isEmpty, model.sessionsListIsEmpty {
        ContentUnavailableView {
          Label("No sessions", systemImage: "rectangle.stack")
        } description: {
          Text("Start a session, or import ones that are already running.")
        } actions: {
          // Side by side, the two buttons overflow the list at its minimum width.
          VStack {
            Button("Start a Session…") { model.openNewSession() }
            Button("Import Sessions…") { model.showingImport = true }
          }
        }
        .padding(.horizontal)
      }
    }
    .safeAreaInset(edge: .top, spacing: 0) { SessionSearchField() }
  }

  private func expanded(_ key: BoardModel.SidebarGroup.Key) -> Binding<Bool> {
    Binding(
      get: { !model.collapsed.contains(key) },
      set: { if $0 { model.collapsed.remove(key) } else { model.collapsed.insert(key) } })
  }
}

/// The Operator chat, the Manager conversations, and the project chats.
struct ChatsList: View {
  @EnvironmentObject var model: BoardModel
  @FocusState private var focused: Bool

  var body: some View {
    let removableSelection = model.showsMultiSelection ? model.removableSelectionCount : 0
    List(selection: model.selection(in: .chats)) {
      OperatorSection()
      ConversationsSection(activeAccount: model.activeAccountFolder, removableSelection: removableSelection)
    }
    .sessionListKeys(.chats, $focused, model: model)
  }
}

/// The query of the Sessions list. It is a plain field, because `searchable` adds a toolbar to the window.
private struct SessionSearchField: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    HStack(spacing: 6) {
      Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
      TextField("Search Sessions", text: $model.sidebarQuery).textFieldStyle(.plain)
        .onExitCommand { model.sidebarQuery = "" }
      if !model.sidebarQuery.isEmpty {
        Button {
          model.sidebarQuery = ""
        } label: {
          Image(systemName: "xmark.circle.fill")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .accessibilityLabel("Clear Search")
      }
    }
    .padding(.horizontal, Spacing.small)
    .padding(.vertical, 5)
    .background(RoundedRectangle(cornerRadius: Radius.small).fill(Surface.detail))
    .overlay { RoundedRectangle(cornerRadius: Radius.small).strokeBorder(Surface.line).allowsHitTesting(false) }
    .padding(.horizontal, Spacing.medium)
    .padding(.bottom, Spacing.xSmall)
  }
}

extension View {
  /// The style and the keys that the Sessions and Chats lists share. Return moves the focus to the selected session's
  /// terminal.
  fileprivate func sessionListKeys(
    _ list: MainView, _ focused: FocusState<Bool>.Binding, model: BoardModel
  ) -> some View {
    listStyle(.sidebar)
      .scrollContentBackground(.hidden)
      .focused(focused)
      .onKeyPress(keys: [.return]) { press in
        guard NavKey.action(press.key, modifiers: press.modifiers) == .open, model.selection != nil else {
          return .ignored
        }
        model.focusTerminal()
        return .handled
      }
      .takesListFocus(list, focused, model: model)
  }
}
