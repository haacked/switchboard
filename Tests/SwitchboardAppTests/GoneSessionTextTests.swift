import AppKit
import Foundation
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// A field that can hold text for session `a`.
private enum TypedField: CaseIterable {
  case message, operatorAnswer, cardMessage, cardAnswer, decisionAnswer, decisionQuestion, reply, optionReply, pauseLink

  /// Session `a` with what shows the field.
  func session() throws -> SessionSummary {
    switch self {
    case .message: return needsItem("a")
    case .operatorAnswer:
      var s = needsItem("a")
      s.triage = operatorQuestionItem
      s.triage?.options = [BoardModelMessageFieldAsk.reply]
      return s
    case .cardMessage: return try carded(needsItem("a"), kind: .permission)
    case .cardAnswer:
      var s = try carded(needsItem("a"), kind: .question)
      s.cards[0].questions = [Question(question: "Which one?", header: "Which", options: [], multiSelect: false)]
      return s
    case .decisionAnswer, .decisionQuestion: return listed("a")
    case .reply: return withDrafts("a", [.ready(replyTarget)])
    case .optionReply, .pauseLink:
      var s = needsItem("a")
      s.triage?.options = [TriageOption(label: "Other", action: self == .pauseLink ? .pause : .reply)]
      return s
    }
  }

  @MainActor func draft(_ s: SessionSummary, in model: BoardModel) -> MessageField.Draft {
    switch self {
    case .message: model.messageDraft(for: s)
    case .operatorAnswer: model.inboxDraft(for: s)
    case .cardMessage: model.draft(for: s.cards[0]).messageField
    case .cardAnswer: model.draft(for: s.cards[0]).typed[0]
    case .decisionAnswer: model.otherAnswerDraft(session: "a", ref: "summary:1", decision: 1)
    case .decisionQuestion: model.askDraft(session: "a", ref: "summary:1", decision: 1)
    case .reply: model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: "Draft 1")
    case .optionReply, .pauseLink: model.optionDraft(session: "a", item: s.triage!, index: 0)
    }
  }
}

/// sbd refuses text for a session that it is deleting (#1156). The session then leaves the list, and the text must
/// stay where the user can copy it.
@MainActor
@Suite struct GoneSessionTextTests {
  enum Content: CaseIterable {
    case text, imageAlone, both

    var text: String { self == .imageAlone ? "" : "Use rg." }
    var images: [String] { self == .text ? [] : ["shot.png"] }
  }

  /// A model that lists `a` and `b`, with `content` in the message field of `a`, and an sbd that refuses each send.
  private static func model(_ content: Content = .text) -> (BoardModel, MessageField.Draft, FakeSelfDrivingSbd) {
    let model = appliedModel([needsItem("a"), needsItem("b")])
    let draft = model.messageDraft(for: needsItem("a"))
    draft.text = content.text
    for name in content.images { draft.append(name: name, data: MessageAttachmentTests.png) }
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("send", "a is being deleted")
    model.send = sbd.send
    return (model, draft, sbd)
  }

  private static func aGoes(_ model: BoardModel) { model.apply(.success([needsItem("b")]), followups: nil) }

  @Test(arguments: Content.allCases, [false, true])
  func aRefusedMessageOutlivesItsSession(_ content: Content, goneFirst: Bool) async throws {
    let (model, draft, sbd) = Self.model(content)

    draft.submit("a", to: model)
    if goneFirst { Self.aGoes(model) }
    await settle { model.sending.isEmpty }
    // Each refresh prunes the drafts.
    Self.aGoes(model)
    Self.aGoes(model)

    #expect(sbd.count("send") == 1)
    let kept = try #require(model.goneSessionDrafts.first)
    #expect(model.goneSessionDrafts.count == 1)
    #expect(kept.text == content.text)
    #expect(kept.images.map(\.name) == content.images)

    model.discardKeptDraft(kept)
    Self.aGoes(model)
    #expect(model.keptDrafts.isEmpty)
  }

  @Test func aMessageAcceptedAfterItsSessionIsGoneLeavesNothing() async {
    let (model, draft, sbd) = Self.model(.both)
    sbd.reply("send", .null)

    draft.submit("a", to: model)
    Self.aGoes(model)
    #expect(model.goneSessionDrafts.count == 1)
    await settle { model.sending.isEmpty }

    #expect(model.keptDrafts.isEmpty)
  }

  @Test func anOperatorAnswerAcceptedAfterItsSessionIsGoneLeavesNothing() async throws {
    let s = try TypedField.operatorAnswer.session()
    let model = appliedModel([s])
    model.send = FakeSelfDrivingSbd().send
    let draft = model.inboxDraft(for: s)
    draft.text = "Wait for CI."

    draft.submit("a", ref: "report:7", to: model)
    Self.aGoes(model)
    #expect(model.goneSessionDrafts.count == 1)
    await settle { model.choosing.isEmpty }

    #expect(model.keptDrafts.isEmpty)
  }

  /// The item can leave one refresh before its session does.
  @Test(arguments: TypedField.allCases, [false, true])
  private func textInAnyFieldOutlivesItsSession(_ field: TypedField, itemGoesFirst: Bool) throws {
    let s = try field.session()
    let model = appliedModel([s])
    field.draft(s, in: model).text = "Use rg."
    try #require(model.keptDrafts.isEmpty)

    if itemGoesFirst {
      var bare = prompted(s)
      bare.cards = []
      model.apply(.success([bare]), followups: nil)
    }
    Self.aGoes(model)
    Self.aGoes(model)
    #expect(model.goneSessionDrafts.map(\.text) == ["Use rg."])

    model.apply(.success([s]), followups: nil)
    #expect(model.keptDrafts.isEmpty)
    #expect(field.draft(s, in: model).text == "Use rg.")
  }

  /// The field of a draft reply starts with the session's text, which the user didn't type.
  @Test func aReplyThatTheUserLeftAsItWasGoesWithItsSession() throws {
    let s = try TypedField.reply.session()
    let model = appliedModel([s])
    _ = TypedField.reply.draft(s, in: model)

    Self.aGoes(model)

    #expect(model.keptDrafts.isEmpty)
  }

  /// sbd can lose GitHub's answer, so the text needs the warning before the user posts it again.
  @Test func aReplyWhosePostFailedKeepsItsWarningOnceItsSessionIsGone() async throws {
    let s = try TypedField.reply.session()
    let model = appliedModel([s])
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("draft-post", "timed out")
    model.send = sbd.send
    TypedField.reply.draft(s, in: model).text = "Use rg."

    model.postDraft("a", ref: "summary:1", number: 1, text: "Use rg.")
    Self.aGoes(model)
    await settle { model.postingDrafts.isEmpty }
    Self.aGoes(model)

    #expect(model.goneSessionDrafts.map(\.text) == ["Use rg."])
    #expect(model.goneSessionDrafts.map(\.mayBePosted) == [true])
  }

  /// While the session is listed, its own field shows the text.
  @Test func aRefusedMessageOfAListedSessionIsNotKeptText() async {
    let (model, draft, _) = Self.model()

    draft.submit("a", to: model)
    await settle { model.sending.isEmpty }
    model.apply(.success([needsItem("a")]), followups: nil)

    #expect(model.keptDrafts.isEmpty)
    #expect(draft.text == "Use rg.")
  }

  /// A closed question's answer is kept text on its own session.
  @Test func anOperatorAnswerWhoseQuestionClosedIsKept() throws {
    let s = try TypedField.operatorAnswer.session()
    let model = appliedModel([s])
    model.inboxDraft(for: s).text = "Wait for CI."

    model.apply(.success([prompted(needsItem("a"))]), followups: nil)

    let kept = try #require(model.keptDrafts(of: "a").first)
    #expect(kept.question == "Operator: Merge #7?")
    #expect(!kept.sessionGone)
    #expect(model.goneSessionDrafts.isEmpty)
    #expect(model.keptTextSessions.map(\.id) == ["a"])
  }

  /// An answer must not open in the field of another question, where a Return would send it.
  @Test(arguments: [false, true])
  func aLaterOperatorQuestionStartsEmpty(afterAGap: Bool) throws {
    let s = try TypedField.operatorAnswer.session()
    var later = s
    later.triage?.title = "Operator: Delete the branch?"
    later.triage?.ref = "report:9"
    let model = appliedModel([s])
    model.inboxDraft(for: s).text = "Yes, merge it."

    if afterAGap { model.apply(.success([prompted(needsItem("a"))]), followups: nil) }
    model.apply(.success([later]), followups: nil)

    #expect(model.inboxDraft(for: later).text.isEmpty)
    #expect(model.keptDrafts.map(\.text) == ["Yes, merge it."])
    #expect(model.keptDrafts.map(\.question) == ["Operator: Merge #7?"])
  }

  /// Before the first list, the app can't tell which sessions are gone.
  @Test func anAnswerFromSbdBeforeTheFirstListMarksNoSessionAsGone() async {
    let folder = "\(NSTemporaryDirectory())gone-session-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: "a").text = "Use rg."
    drafts.saveNow()
    let model = BoardModel(client: offlineClient(), draftsFolder: folder)
    model.send = FakeSelfDrivingSbd().send

    var answered = false
    model.perform("repos", [:], then: { _ in answered = true }, refreshes: false)
    await settle { answered }

    #expect(answered)
    #expect(model.keptDrafts.isEmpty)
    #expect(model.messageDraft(for: needsItem("a")).text == "Use rg.")
  }

  @Test func aDiscardOfAnOldRowLeavesNewerText() throws {
    let (model, draft, _) = Self.model()
    Self.aGoes(model)
    let row = try #require(model.goneSessionDrafts.first)
    draft.text = "Use fd."

    model.discardKeptDraft(row)

    #expect(model.goneSessionDrafts.map(\.text) == ["Use fd."])
  }

  @Test func aDiscardOfAnOldRowLeavesNewerImages() throws {
    let (model, draft, _) = Self.model()
    Self.aGoes(model)
    let row = try #require(model.goneSessionDrafts.first)
    draft.append(name: "shot.png", data: MessageAttachmentTests.png)

    model.discardKeptDraft(row)

    #expect(model.goneSessionDrafts.map { $0.images.map(\.name) } == [["shot.png"]])
  }

  /// The files are the ones that the running app saved after the session left.
  @Test func theTextAndImagesSurviveARelaunch() async throws {
    let folder = "\(NSTemporaryDirectory())gone-session-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: folder) }
    _ = NSApplication.shared
    let running = BoardModel(client: offlineClient(), draftsFolder: folder)
    running.apply(.success([needsItem("a"), needsItem("b")]), followups: nil)
    let draft = running.messageDraft(for: needsItem("a"))
    draft.text = "Use rg."
    draft.append(name: "shot.png", data: MessageAttachmentTests.png)

    Self.aGoes(running)
    Self.aGoes(running)
    // The first save comes half a second after the last change.
    await settle { FileManager.default.fileExists(atPath: "\(folder)/drafts.json") }

    let kept = try #require(launched(folder, needsItem("b")).goneSessionDrafts.first)
    #expect(kept.text == "Use rg.")
    #expect(kept.images.map(\.name) == ["shot.png"])
    #expect(kept.images.map(\.data) == [MessageAttachmentTests.png])
  }

  /// An older app saved the answer under a key without the question's ref.
  @Test func anOperatorAnswerThatAnOlderAppSavedIsKept() throws {
    let folder = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    try #"{"operator-answer:a":{"text":"Wait for CI.","images":[]}}"#
      .write(toFile: "\(folder)/drafts.json", atomically: true, encoding: .utf8)
    let s = try TypedField.operatorAnswer.session()

    let model = launched(folder, s)
    // Each refresh prunes the drafts.
    model.apply(.success([s]), followups: nil)

    #expect(model.keptDrafts.map(\.text) == ["Wait for CI."])
    #expect(model.inboxDraft(for: s).text.isEmpty)
  }

  // MARK: Views

  /// With no item and no listed session, the Inbox draws its empty state and no list.
  @Test func anEmptyInboxShowsTheTextWithCopyAndDiscard() async throws {
    var session = needsItem("a")
    session.name = "Fix the build"
    let model = appliedModel([session])
    model.messageDraft(for: session).text = "Use rg."
    model.apply(.success([]), followups: nil)
    model.show(.inbox)
    let hosted = HostedView(InboxView().environmentObject(model).frame(width: 1000, height: 700))

    #expect(hosted.staticTexts("Nothing needs you").count == 1)
    #expect(try #require(hosted.elements.first { $0.label == "Show kept text" }).press())
    await settle { hosted.currentElements().contains { $0.label.hasPrefix("Discard typed message") } }

    let labels = hosted.currentElements().map(\.label)
    #expect(labels.contains("Copy typed message: Fix the build"))
    #expect(labels.contains("Discard typed message: Fix the build"))
  }

  @Test func theSummarySaysThatTheSessionIsGone() {
    func kept(_ session: String) -> KeptDraft {
      KeptDraft(key: session, kind: .message, session: session, text: "text", sessionGone: true)
    }
    #expect(KeptDraft.summary([kept("a")]) == "1 typed message kept for a session that is gone")
    #expect(KeptDraft.summary([kept("a"), kept("a")]) == "2 typed texts kept for a session that is gone")
    #expect(KeptDraft.summary([kept("a"), kept("b")]) == "2 typed texts kept for sessions that are gone")
  }

  @Test func aKeptImageCopies() throws {
    let board = NSPasteboard(name: NSPasteboard.Name("kept-image-test-\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    let (model, _, _) = Self.model(.imageAlone)
    Self.aGoes(model)
    let kept = try #require(model.goneSessionDrafts.first)
    let hosted = HostedView(
      KeptDraftView(draft: kept).environmentObject(model).environment(\.copyPasteboard, board.name)
        .frame(width: 700, height: 300))

    #expect(try #require(hosted.elements.first { $0.label == "Copy image shot.png" }).press())

    defer { DraftCopyTests.removeCopiedFile(board) }
    #expect(board.canReadObject(forClasses: [NSImage.self]))
  }
}
