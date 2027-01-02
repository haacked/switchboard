import SwiftUI
import SwitchboardCore

/// A sheet with one question field, the answer below it, and a row of buttons. Closing it discards the answer.
struct AskPanel<Context: View, Buttons: View>: View {
  let title: String
  let state: AskState
  let submit: (String) -> Void
  let close: () -> Void
  /// What the panel shows below the field, such as the text that the question is about.
  @ViewBuilder let context: Context
  /// The buttons after Close.
  @ViewBuilder let buttons: Buttons

  @FocusState private var fieldFocused: Bool
  // The text stays in the view. A @Published copy on BoardModel would redraw every view that observes the model on
  // each keystroke.
  @State private var question = ""

  var body: some View {
    VStack(spacing: 0) {
      field
      context
      if state.phase != .editing {
        Divider().surfaceLine()
        result(state.phase)
      }
      Divider().surfaceLine()
      footer
    }
    .frame(width: 600)
    .onAppear { fieldFocused = true }
    .onDisappear(perform: close)
    .onChange(of: state.phase) {
      switch state.phase {
      case .answered(let answer): AccessibilityNotification.Announcement(answer).post()
      case .failed(let reason): AccessibilityNotification.Announcement(reason).post()
      case .editing, .asking: break
      }
    }
    .onExitCommand(perform: close)
  }

  private var field: some View {
    HStack(spacing: 8) {
      Image(systemName: "questionmark.bubble").foregroundStyle(.secondary)
      TextField(title, text: $question)
        .textFieldStyle(.plain)
        .font(TypeScale.summary.font)
        .focused($fieldFocused)
        .accessibilityLabel(title)
        // An input method that is composing keeps Return. onSubmit only fires once it commits.
        .onSubmit { submit(question) }
    }
    .padding(12)
  }

  @ViewBuilder
  private func result(_ phase: AskState.Phase) -> some View {
    switch phase {
    case .editing:
      EmptyView()
    case .asking:
      HStack(spacing: 8) {
        ProgressView().controlSize(.small)
        Text("Asking…").secondaryText()
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(12)
    case .answered(let answer):
      ScrollView {
        MarkdownView(text: answer).padding(12)
      }
      .frame(maxHeight: 360)
      .fixedSize(horizontal: false, vertical: true)
    case .failed(let reason):
      Label(reason, systemImage: "exclamationmark.triangle")
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
    }
  }

  private var footer: some View {
    HStack {
      Text("Read-only. The answer goes away when this closes.")
        .secondaryCaption()
      Spacer()
      Button("Close", action: close)
        .keyboardShortcut(.cancelAction)
      buttons
    }
    .padding(12)
  }
}
