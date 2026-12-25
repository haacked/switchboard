import SwiftUI
import SwitchboardCore

/// The session's edited replies that its item no longer offers for posting. An empty list draws nothing.
struct KeptRepliesSection: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  /// True above a session's terminals, where the replies start as one line so that the terminals keep their height.
  var collapses = false
  @State private var open = false

  static func summary(_ count: Int) -> String { count == 1 ? "1 edited reply kept" : "\(count) edited replies kept" }

  var body: some View {
    let replies = model.keptReplies.filter { $0.session == session.id }
    if !replies.isEmpty {
      if collapses {
        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Label(Self.summary(replies.count), systemImage: "text.bubble")
            Spacer()
            Button(open ? "Hide" : "Show") { open.toggle() }
              .accessibilityLabel(open ? "Hide edited replies" : "Show edited replies")
          }
          if open {
            ScrollView { list(replies) }
              .frame(maxHeight: 200)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .padding(8)
      } else {
        VStack(alignment: .leading, spacing: 8) {
          SectionTitle(text: "Edited replies")
          list(replies)
        }
      }
    }
  }

  private func list(_ replies: [KeptReply]) -> some View {
    VStack(alignment: .leading, spacing: 8) { ForEach(replies) { KeptReplyView(reply: $0) } }
  }
}

/// One edited reply, which copies but never posts, because sbd refuses a draft that the item no longer offers.
struct KeptReplyView: View {
  @EnvironmentObject var model: BoardModel
  let reply: KeptReply

  static func caption(_ reply: KeptReply) -> String {
    reply.mayBePosted
      ? "sbd can't tell whether GitHub got this reply. Check the thread before you post it."
      : "Your edited reply, not posted. The Inbox item no longer offers it, so copy it to post it yourself."
  }

  var body: some View {
    let posting = model.postingDrafts.contains(reply.key)
    VStack(alignment: .leading, spacing: 4) {
      if let label = reply.label { Text(label).font(.caption.bold()).foregroundStyle(.secondary) }
      DraftQuote(text: reply.text)
        .overlay(alignment: .topTrailing) { DraftCopyButton(text: reply.text, plainOnly: true).padding(6) }
      if let error = model.draftErrors[reply.key] { DraftErrorLabel(text: error) }
      if !posting { DraftCaption(text: Self.caption(reply)) }
      WrappingRow(spacing: 8) {
        if let url = MergeReviewPanel.link(reply.url) { Link("Open the thread", destination: url) }
        if posting {
          Text("Posting…").foregroundStyle(.secondary)
        } else {
          Button("Discard") { model.discardKeptReply(reply.key) }
            .accessibilityLabel(reply.label.map { "Discard edited reply: \($0)" } ?? "Discard edited reply")
        }
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(reply.label.map { "Edited reply: \($0)" } ?? "Edited reply")
  }
}
