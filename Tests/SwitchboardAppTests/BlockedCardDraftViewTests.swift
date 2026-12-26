import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// The drafts of an answered card, shown on the item that says what blocks Claude in place of the card (#1104).
@MainActor
@Suite struct BlockedCardDraftViewTests {
  private static let ref = "summary:1"
  private static let key = MessageDrafts.replyKey(session: "a", ref: ref, number: 1)
  private static let posted = DraftPost.posted(
    replyTarget, url: "https://github.com/o/r/pull/1#r2", text: "Edited.")

  /// Session `a` once something blocks its claude. Its item hides the card of `withDrafts`.
  private static func blocked(_ posts: [DraftPost]) -> SessionSummary {
    var s = withDrafts("a", ref: ref, posts)
    let drafts = s.triage?.drafts ?? []
    s.triage = TriageItem(
      title: "Can't take messages", kind: .review, summary: "", drafts: drafts, source: .rule, ref: "rule:no box")
    s.triage?.hiddenCardRef = ref
    return s
  }

  private func apply(_ s: SessionSummary, to model: BoardModel) { model.apply(.success([s]), followups: nil) }

  /// The model lists the card, takes the user's edit, and then lists the item that hides the card.
  private func editedThenBlocked(_ posts: [DraftPost] = [.ready(replyTarget)]) -> BoardModel {
    let model = appliedModel([withDrafts("a", ref: Self.ref, posts)])
    model.replyDraft(session: "a", ref: Self.ref, number: 1, initial: "Draft 1").text = "Edited."
    apply(Self.blocked(posts), to: model)
    return model
  }

  @Test func theEditStaysInItsFieldWithPostAndNotUnderEditedReplies() throws {
    let model = editedThenBlocked()
    let session = Self.blocked([.ready(replyTarget)])

    let hosted = KeptDraftsViewTests.detail(session, model)

    #expect(hosted.buttons(naming: "Post reply to \(replyTarget.author)").count == 1)
    #expect(model.replyField(session: "a", ref: Self.ref, number: 1).text == "Edited.")
    #expect(model.keptDrafts.isEmpty)
  }

  @Test func thePostButtonSendsTheCardsRef() async throws {
    let session = Self.blocked([.ready(replyTarget)])
    let (model, sent) = recordingModel([session])
    model.replyDraft(session: "a", ref: Self.ref, number: 1, initial: "Draft 1").text = "Edited."
    let hosted = KeptDraftsViewTests.detail(session, model)

    try #require(hosted.buttons(naming: "Post reply to \(replyTarget.author)").first).press()
    await settle { model.postingDrafts.isEmpty && sent.value.contains { $0.op == "draft-post" } }

    let posts = sent.value.filter { $0.op == "draft-post" }
    #expect(posts.map(\.args) == [["session": "a", "ref": .string(Self.ref), "draft": 1, "text": "Edited."]])
    #expect(model.sessions.first?.triage?.drafts.first?.post == .posting(replyTarget))
  }

  /// A post that starts on the card and one that starts on the blocking item share a key, so the other item's Post
  /// button waits.
  @Test(arguments: [false, true])
  func aPressOnOneItemHoldsTheOther(startsOnTheCard: Bool) async throws {
    let card = withDrafts("a", ref: Self.ref, [.ready(replyTarget)])
    let block = Self.blocked([.ready(replyTarget)])
    let release = DispatchSemaphore(value: 0)
    let (model, sent) = recordingModel([startsOnTheCard ? card : block])
    let record = model.send
    model.send = { op, args in
      let answer = try record(op, args)
      if op == "draft-post" { release.wait() }
      return answer
    }
    let requests = { sent.value.filter { $0.op == "draft-post" }.count }
    model.replyDraft(session: "a", ref: Self.ref, number: 1, initial: "Draft 1").text = "Edited."
    model.postDraft("a", ref: Self.ref, number: 1, text: "Edited.")
    await settle { requests() == 1 }

    let next = startsOnTheCard ? block : card
    apply(next, to: model)
    let hosted = KeptDraftsViewTests.detail(next, model)
    let posts = hosted.buttons(naming: "Post reply to \(replyTarget.author)")
    let enabled = posts.map(\.isEnabled)
    try #require(posts.first).press()
    model.postDraft("a", ref: next.triage?.draftRef ?? "", number: 1, text: "Edited.")
    release.signal()
    release.signal()
    await settle { model.postingDrafts.isEmpty }

    #expect(enabled == [false])
    #expect(requests() == 1, "\(sent.value.map(\.op))")
  }

  @Test func aPostedDraftLeavesNoEditedReply() {
    let model = editedThenBlocked()

    apply(Self.blocked([Self.posted]), to: model)

    #expect(model.keptDrafts.isEmpty)
  }

  @Test func aCheckThatFindsTheReplyClearsTheField() async throws {
    let unknown = DraftPost.unknown(replyTarget, error: "HTTP 502")
    let model = editedThenBlocked([unknown])
    let answer = try JSON(encoding: try #require(Self.blocked([Self.posted]).triage))
    model.send = { _, _ in answer }

    model.checkDraft("a", ref: Self.ref, number: 1)
    await settle { model.checkingDrafts.isEmpty }

    #expect(model.replyField(session: "a", ref: Self.ref, number: 1).text.isEmpty)
    #expect(model.sessions.first?.triage?.drafts.first?.post == Self.posted)
  }

  @Test func aReadyDraftHoldsTheInboxOnTheItemUntilItPosts() {
    let model = appliedModel([Self.blocked([.ready(replyTarget), .ready(replyTarget)])])

    #expect(!model.inboxItemFinishes("a", posting: 1))
    model.postingDrafts = [MessageDrafts.replyKey(session: "a", ref: Self.ref, number: 2)]
    #expect(model.inboxItemFinishes("a", posting: 1))
  }
}
