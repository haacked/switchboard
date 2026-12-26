import SwiftUI
import SwitchboardCore

/// What the user typed on the session's items and did not send, and that its item no longer shows. An empty list draws
/// nothing.
struct KeptDraftsSection: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  /// True above a session's terminals, where the drafts start as one line so that the terminals keep their height.
  var collapses = false

  var body: some View {
    let drafts = model.keptDrafts.filter { $0.session == session.id }
    if !drafts.isEmpty {
      if collapses {
        KeptDraftsStrip(drafts: drafts)
      } else {
        VStack(alignment: .leading, spacing: 8) {
          SectionTitle(text: KeptDraft.title(drafts))
          KeptDraftList(drafts: drafts)
        }
      }
    }
  }
}

extension KeptDraft {
  /// What the views call the draft, without a capital.
  var noun: String {
    switch kind {
    case .reply: "edited reply"
    case .answer: "unsent answer"
    case .question: "unsent question"
    }
  }

  private static func areReplies(_ drafts: [KeptDraft]) -> Bool { drafts.allSatisfy { $0.kind == .reply } }

  static func title(_ drafts: [KeptDraft]) -> String { areReplies(drafts) ? "Edited replies" : "Unsent text" }

  /// The strip's one line, such as "1 unsent answer kept".
  static func summary(_ drafts: [KeptDraft]) -> String {
    if drafts.count == 1 { return "1 \(drafts[0].noun) kept" }
    return "\(drafts.count) \(areReplies(drafts) ? "edited replies" : "unsent texts") kept"
  }

  var caption: String {
    switch kind {
    case .reply where mayBePosted:
      "sbd can't tell whether GitHub got this reply. Check the thread before you post it."
    case .reply:
      "Your edited reply, not posted. The Inbox item no longer offers it, so copy it to post it yourself."
    case .answer where mayBePosted:
      "Your typed answer, which sbd may already have. The Inbox item doesn't show this decision now."
    case .question where mayBePosted:
      "Your question, which may already have reached the session. The Inbox item doesn't show this decision now."
    case .answer:
      "Your typed answer, not sent. The Inbox item doesn't show this decision now."
    case .question:
      "Your question to the session, not sent. The Inbox item doesn't show this decision now."
    }
  }
}

/// One line that opens to the drafts. It holds `open` itself, so a strip that goes with its last draft starts closed
/// when the next draft is kept.
private struct KeptDraftsStrip: View {
  let drafts: [KeptDraft]
  @State private var open = false

  var body: some View {
    let title = KeptDraft.title(drafts).lowercased()
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Label(KeptDraft.summary(drafts), systemImage: "text.bubble")
        Spacer()
        Button(open ? "Hide" : "Show") { open.toggle() }
          .accessibilityLabel(open ? "Hide \(title)" : "Show \(title)")
      }
      if open {
        ScrollView { KeptDraftList(drafts: drafts) }
          .frame(maxHeight: 200)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(8)
  }
}

private struct KeptDraftList: View {
  let drafts: [KeptDraft]

  var body: some View {
    VStack(alignment: .leading, spacing: 8) { ForEach(drafts) { KeptDraftView(draft: $0) } }
  }
}

/// One kept draft, which copies but never sends, because sbd refuses text for an item that the session no longer shows.
struct KeptDraftView: View {
  @EnvironmentObject var model: BoardModel
  let draft: KeptDraft

  /// `name` with the draft's label, when it has one.
  private func labeled(_ name: String) -> String { draft.label.map { "\(name): \($0)" } ?? name }

  var body: some View {
    let posting = model.postingDrafts.contains(draft.key)
    VStack(alignment: .leading, spacing: 4) {
      if let label = draft.label { Text(label).font(.caption.bold()).foregroundStyle(.secondary) }
      if let question = draft.question {
        InlineText(plain: question).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
      }
      // These come before the quote, which alone can fill the opened strip, so the user sees them before Copy.
      if let error = model.draftErrors[draft.key] { DraftErrorLabel(text: error) }
      if !posting { DraftCaption(text: draft.caption) }
      // The decision fields are plain text fields, so only a reply is Markdown.
      DraftQuote(
        text: draft.text, plainOnly: true, verbatim: draft.kind != .reply, copyLabel: labeled("Copy \(draft.noun)"))
      WrappingRow(spacing: 8) {
        if let url = MergeReviewPanel.link(draft.url) { Link("Open the thread", destination: url) }
        if posting {
          Text("Posting…").foregroundStyle(.secondary)
        } else {
          Button("Discard") { model.discardKeptDraft(draft.key) }
            .accessibilityLabel(labeled("Discard \(draft.noun)"))
        }
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(labeled(Triage.capitalized(draft.noun)))
    // The post can fail after its draft's own view went away with the item.
    .announcesRefusal(model.draftErrors[draft.key])
  }
}
