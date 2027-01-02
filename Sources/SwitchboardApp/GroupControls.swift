import SwiftUI
import SwitchboardCore

/// The New Project control in the Board's header. A "New Project" button opens a name
/// field. Return creates the project, and Escape or Return on a blank name
/// closes the field. A name that sbd refuses keeps the field open.
struct NewGroupRow: View {
  @EnvironmentObject var model: BoardModel
  @State private var name = ""
  @FocusState private var focused: Bool

  var body: some View {
    if model.namingGroup {
      TextField("Project name", text: $name)
        .textFieldStyle(.roundedBorder)
        .frame(width: 160)
        .focused($focused)
        .onAppear { focused = true }
        .onDisappear { name = "" }
        .onSubmit { if name.isBlank { close() } else { model.createGroup(name) } }
        .onExitCommand(perform: close)
        .onChange(of: focused) { _, now in if !now && name.isBlank { close() } }
        .accessibilityLabel("New project name")
        .accessibilityIdentifier("new-group-field")
    } else {
      Button {
        model.startNewGroup()
      } label: {
        Label("New Project", systemImage: "plus")
      }
      .linkButton()
      .help("Create an empty project, then move sessions into it")
      .accessibilityIdentifier("new-group")
    }
  }

  private func close() { model.namingGroup = false }
}

extension String {
  /// The text without white space and newlines at either end.
  var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }

  /// Whether the text holds only white space and newlines, or nothing.
  var isBlank: Bool { trimmed.isEmpty }
}

extension View {
  /// Asks whether to delete the group in `confirmingGroupDelete`.
  func groupDeleteDialog(_ model: BoardModel) -> some View {
    confirmationDialog(
      "Delete \(model.confirmingGroupDelete?.name ?? "this project")?",
      isPresented: model.isPresent(\.confirmingGroupDelete),
      presenting: model.confirmingGroupDelete
    ) { group in
      Button("Delete Project", role: .destructive) { model.deleteGroup(group.id) }
    } message: { group in
      Text(GroupDeletion.message(group, hasChat: model.hasOpenChat(group.id)))
    }
  }
}

enum GroupDeletion {
  /// True when deleting the group does more than remove it, so the app asks first.
  static func asks(_ group: GroupSummary, hasChat: Bool) -> Bool { !message(group, hasChat: hasChat).isEmpty }

  /// What deleting the group does to its sessions, its open chat, and its plans. sbd never lists the chat in `sessions`.
  static func message(_ group: GroupSummary, hasChat: Bool) -> String {
    var lines: [String] = []
    switch group.sessions.count {
    case 0: break
    case 1: lines.append("Its session moves to \(BoardRows.ungroupedTitle) and keeps running.")
    case let n: lines.append("Its \(n) sessions move to \(BoardRows.ungroupedTitle) and keep running.")
    }
    if hasChat { lines.append("Its chat is marked done.") }
    if !(group.plans ?? []).isEmpty { lines.append("Switchboard detaches its plans. The plan documents stay.") }
    return lines.joined(separator: " ")
  }
}
