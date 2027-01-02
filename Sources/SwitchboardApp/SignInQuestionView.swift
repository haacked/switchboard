import SwiftUI
import SwitchboardCore

/// What a sign-in asks the user about, as sbd answered it.
struct SignInQuestion: Equatable, Identifiable {
  /// The id of the request that got the question.
  let id: UUID
  /// The user's yes sends this value back.
  let asked: ApprovedSignIn

  var hosts: SignInHosts { asked.hosts }
}

/// Asks whether a sign-in may use its hosts. No host is ever cut off, and the buttons stay below the part that scrolls.
/// The text scrolls only where the view around it limits the height.
struct SignInQuestionView: View {
  let question: SignInQuestion
  let name: String
  /// Gets the question that this view shows.
  let answer: (ApprovedSignIn) -> Void
  let cancel: () -> Void
  /// The question can appear under a double-click on Sign In, so Continue waits a second for each question.
  @State private var ready: UUID?

  var body: some View {
    VStack(alignment: .leading, spacing: Spacing.medium) {
      ViewThatFits(in: .vertical) {
        text
        ScrollView { text.padding(.trailing, Spacing.small) }
      }
      HStack(spacing: Spacing.small) {
        Button("Cancel", role: .cancel, action: cancel).clickAnchor("signin-question-cancel")
        Button("Continue") { answer(question.asked) }
          .disabled(ready != question.id)
          .clickAnchor("signin-question-continue")
      }
    }
    .clickAnchor("signin-question")
    .task(id: question.id) {
      let id = question.id
      try? await Task.sleep(for: .seconds(1))
      if !Task.isCancelled { ready = id }
    }
  }

  private var text: some View {
    VStack(alignment: .leading, spacing: Spacing.medium) {
      Text(verbatim: SignInHosts.title(for: name)).font(TypeScale.heading.font)
      ForEach(Array(question.asked.uses.enumerated()), id: \.offset) { _, use in
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: use.host).captionFont(.monospaced).textSelection(.enabled)
          Text(verbatim: use.purpose).secondaryCaption()
        }
        .accessibilityElement(children: .combine)
      }
      Text(verbatim: SignInHosts.advice)
    }
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}
