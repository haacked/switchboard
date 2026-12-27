import SwiftUI
import SwitchboardCore

/// What the user typed on the session's items and cards and that no field shows now. An empty list draws
/// nothing.
struct KeptDraftsSection: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  /// True above a session's terminals, where the drafts start as one line so that the terminals keep their height.
  var collapses = false

  var body: some View {
    let drafts = model.keptDrafts(of: session.id)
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
    case .answer, .cardAnswer, .operatorAnswer: "typed answer"
    case .cardMessage, .message: "typed message"
    case .question: "typed question"
    case .optionReply: "typed reply"
    case .pauseLink: "typed link"
    }
  }

  private static func areReplies(_ drafts: [KeptDraft]) -> Bool { drafts.allSatisfy { $0.kind == .reply } }

  static func title(_ drafts: [KeptDraft]) -> String { areReplies(drafts) ? "Edited replies" : "Kept text" }

  /// The strip's one line, such as "1 typed answer kept".
  static func summary(_ drafts: [KeptDraft]) -> String {
    let kept =
      drafts.count == 1
      ? "1 \(drafts[0].noun) kept" : "\(drafts.count) \(areReplies(drafts) ? "edited replies" : "typed texts") kept"
    guard drafts.contains(where: \.sessionGone) else { return kept }
    return kept
      + (Set(drafts.map(\.session)).count == 1 ? " for a session that is gone" : " for sessions that are gone")
  }

  var caption: String {
    switch kind {
    case .reply where mayBePosted:
      "sbd can't tell whether GitHub got this reply. Check the thread before you post it."
    case .reply:
      "Your edited reply, not posted. The Inbox item doesn't offer it now, so copy it to post it yourself."
    // The app can miss sbd's reply to a request, so these don't say whether the text was sent.
    case .answer:
      "Your typed answer. The Inbox item doesn't show this decision now."
    case .question:
      "Your question to the session. The Inbox item doesn't show this decision now."
    case .cardMessage:
      "Your typed message for Claude. This permission prompt is closed."
    case .cardAnswer:
      "Your typed answer. This question is closed."
    // A prompt or a second question can take the answer out of the field while its question is still open.
    case .operatorAnswer:
      "Your typed answer to background follow-through. The message field doesn't hold it now."
    case .optionReply:
      "Your typed reply. The Inbox item doesn't show this option now."
    case .pauseLink:
      "Your typed Slack link. The Inbox item doesn't show this option now."
    case .message:
      "Your typed message. Copy it to send it to another session."
    }
  }
}

/// One line that opens to the drafts. It holds `open` itself, so a strip that goes with its last draft starts closed
/// when the next draft is kept.
struct KeptDraftsStrip: View {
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

  /// The name of the draft's session when that session is gone.
  private var goneSession: String? { draft.sessionGone ? model.sessionNames.name(draft.session) : nil }

  /// `name` with what tells the draft from the others. Two cards can share a tool or a question's header, and two items
  /// can offer options with the same label, so the question follows the label. A decision's label names it alone.
  private func labeled(_ name: String) -> String {
    let labelIsEnough = draft.label != nil && (draft.kind == .answer || draft.kind == .question)
    let question = labelIsEnough ? nil : draft.question
    let about = [goneSession, draft.label, question].compactMap { $0 }
    return about.isEmpty ? name : "\(name): \(about.joined(separator: ", "))"
  }

  var body: some View {
    let posting = draft.posting || model.postingDrafts.contains(draft.key)
    VStack(alignment: .leading, spacing: 4) {
      if let goneSession { Text("For \(goneSession), which is gone").font(.caption).foregroundStyle(.secondary) }
      if let label = draft.label { Text(label).font(.caption.bold()).foregroundStyle(.secondary) }
      if let question = draft.question {
        InlineText(plain: question).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
      }
      // These come before the quote, which alone can fill the opened strip, so the user sees them before Copy.
      if let error = model.draftErrors[draft.key] { DraftErrorLabel(text: error) }
      if !posting { DraftCaption(text: draft.caption) }
      // The decision and card fields are plain text fields, so only a reply is Markdown.
      if !draft.text.isBlank {
        DraftQuote(
          text: draft.text, plainOnly: true, verbatim: draft.kind != .reply, copyLabel: labeled("Copy \(draft.noun)"))
      }
      ForEach(draft.images) { image in
        HStack(spacing: 8) {
          if let thumbnail = image.thumbnail {
            Image(nsImage: thumbnail).resizable().scaledToFit().frame(maxWidth: 80, maxHeight: 48)
              .accessibilityHidden(true)
          }
          Text(verbatim: image.name)
          DraftCopyButton.image(image)
        }
      }
      WrappingRow(spacing: 8) {
        if let url = MergeReviewPanel.link(draft.url) { Link("Open the thread", destination: url) }
        if posting {
          Text("Posting…").foregroundStyle(.secondary)
        } else {
          Button("Discard") { model.discardKeptDraft(draft) }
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
