import SwiftUI
import SwitchboardCore

/// The hosts that a sign-in asks the user about, as sbd answered them.
struct SignInQuestion: Equatable, Identifiable {
  /// The id of the request that got the question.
  let id: UUID
  let hosts: SignInHosts
}

/// Asks whether a sign-in may use its hosts. No host is ever cut off, and the buttons stay below the part that scrolls.
struct SignInQuestionView: View {
  let question: SignInQuestion
  let name: String
  /// Gets the hosts that this view shows.
  let answer: (SignInHosts) -> Void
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
        Button("Continue") { answer(question.hosts) }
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
      Text(verbatim: SignInHosts.title(for: name)).font(.headline)
      ForEach(Array(question.hosts.uses.enumerated()), id: \.offset) { _, use in
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: use.host).font(.callout.monospaced()).textSelection(.enabled)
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
