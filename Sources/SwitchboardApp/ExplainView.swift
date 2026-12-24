import SwiftUI
import SwitchboardCore

/// The ⇧⌘E panel that asks what a session's last reply means. A separate claude turn answers it, so nothing
/// enters the session.
struct ExplainView: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    AskPanel(
      title: "Explain the last reply, or ask about it", state: model.explain?.ask ?? AskState(),
      submit: model.submitExplain, close: model.closeExplain
    ) {
      if let passage = model.explain?.passage {
        HStack(alignment: .top, spacing: 8) {
          Text(passage)
            .lineLimit(4)
            .secondaryCaption()
            .accessibilityLabel(spoken(passage))
          Spacer()
          Button("Don't Use the Copied Text", systemImage: "xmark.circle.fill", action: model.dropExplainPassage)
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Ask about the whole reply")
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
      }
    } buttons: {
      EmptyView()
    }
    // The passage arrives after focus is in the question field.
    .onChange(of: model.explain?.passage) { _, passage in
      if let passage { AccessibilityNotification.Announcement(spoken(passage)).post() }
    }
  }

  private func spoken(_ passage: String) -> String { "About this copied text: \(passage)" }
}
