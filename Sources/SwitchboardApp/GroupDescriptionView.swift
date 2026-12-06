import SwiftUI
import SwitchboardCore

/// A group's description under its name on the Board. Clicking the text turns
/// it into a field. Return or a click elsewhere saves, and Escape cancels. A
/// group without a description shows a quiet prompt to add one. A description
/// that Claude wrote, or one that waits for the user's approval, says so and
/// offers Approve.
struct GroupDescriptionView: View {
  @EnvironmentObject var model: BoardModel
  let group: GroupSummary
  @State private var editing = false
  @State private var draft = ""
  @State private var opened: String?
  @FocusState private var focused: Bool

  var body: some View {
    if editing {
      TextField("Description", text: $draft, axis: .vertical)
        .lineLimit(1...5)
        .font(.caption)
        .textFieldStyle(.roundedBorder)
        .focused($focused)
        .onAppear { focused = true }
        // The key handler does not see keypad Enter, which saves here.
        .onSubmit(save)
        // A vertical field would otherwise insert a line break on Return. A description is one line, so every Return saves.
        .onKeyPress(.return) {
          // An input method that is composing text takes Return to confirm the composition.
          if TextInput.isComposing { return .ignored }
          save()
          return .handled
        }
        .onExitCommand { editing = false }
        .onChange(of: focused) { _, now in if !now && editing { save() } }
        .accessibilityLabel("Description of \(group.name)")
        .accessibilityIdentifier("group-description-field-\(group.id)")
    } else {
      VStack(alignment: .leading, spacing: 2) {
        descriptionButton
        if let note = Self.note(for: group), let shown = group.description { approval(note, shown: shown) }
      }
    }
  }

  private var descriptionButton: some View {
    Button {
      draft = group.description ?? ""
      opened = group.description
      editing = true
    } label: {
      descriptionText
        .font(.caption)
        .foregroundStyle(group.description == nil ? .tertiary : .secondary)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(group.description ?? "Describe what this project is for")
    .accessibilityLabel(group.description ?? "Add a description")
    .accessibilityHint("Edit description")
    .accessibilityIdentifier("group-description-\(group.id)")
  }

  /// A description that Approve would accept shows its whole raw text, because Approve puts all of it into session
  /// prompts. Another description shows two lines with its Markdown links as their labels.
  @ViewBuilder private var descriptionText: some View {
    if Self.note(for: group) != nil, let text = group.description {
      Text(verbatim: text)
    } else {
      InlineText(plain: group.description ?? "Add a description", links: false).lineLimit(2)
    }
  }

  /// Why the description needs Approve, or nil when it reaches session prompts as it is.
  static func note(for group: GroupSummary) -> String? {
    guard group.descriptionNeedsApproval else { return nil }
    return group.descriptionBy == .claude ? "Written by Claude" : "Waits for your approval"
  }

  /// Approve makes the description the user's and approved. An edit that changes the text does so too, but a click
  /// that leaves the text as it was does not.
  private func approval(_ note: String, shown: String) -> some View {
    HStack(spacing: 4) {
      Text(note).foregroundStyle(.secondary)
      Button("Approve") { model.approveGroupDescription(group.id, shown: shown) }
        .buttonStyle(.link)
        .help("Let this project's sessions see this description as yours")
        .accessibilityLabel("Approve the description of \(group.name)")
        .accessibilityIdentifier("group-description-approve-\(group.id)")
        .clickAnchor("group-description-approve-\(group.id)")
    }
    .font(.caption2)
    .lineLimit(1)
  }

  /// Text that the model refuses stays in the open field, so the user can shorten it.
  private func save() {
    if model.describeGroup(group.id, draft, opened: opened) { editing = false }
  }
}
