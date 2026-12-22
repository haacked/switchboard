import SwiftUI
import SwitchboardCore

/// The ⇧⌘E panel that asks what the selected session's last reply means. A separate claude turn answers it, so nothing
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
            .accessibilityLabel("About this copied text: \(passage)")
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
  }
}
