import Foundation
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// sbd refuses a message to a session that it is deleting (#1156). The session then leaves the list, and the text that
/// the user sent must stay where they can copy it.
@MainActor
@Suite struct SentDraftTests {
  enum Field: String, CaseIterable, Sendable {
    case message, imageAlone, operatorAnswer, replyOption, pauseOption, gitHubReply, cardMessage, cardAnswer,
      otherAnswer, ask

    var op: String {
      switch self {
      case .message, .imageAlone: "send"
      case .operatorAnswer, .replyOption, .pauseOption: "choose"
      case .gitHubReply: "draft-post"
      case .cardMessage, .cardAnswer: "answer"
      case .otherAnswer: "decision-answer"
      case .ask: "decision-ask"
      }
    }

    var text: String {
      switch self {
      case .imageAlone: ""
      case .pauseOption: "https://acme.slack.com/archives/C0123ABCD/p1700000000000100"
      default: "Use rg."
      }
    }
  }

  private static let ref = "session:3"

  private static func card(_ kind: String) throws -> Card {
    let json: JSON = [
      "id": 7, "session": "a", "kind": .string(kind), "tool": "Bash", "summary": "`ls`", "input": [:],
      "questions": [
        [
          "question": "Which?", "header": "Color", "multiSelect": false,
          "options": [["label": "Red"], ["label": "Blue"]],
        ]
      ],
      "since": 0, "deferred": false, "hookClosed": false,
    ]
    return try JSONCoding.convert(json, to: Card.self)
  }

  /// A model that lists `a` and `b`, with the user's text in the field of `a`.
  private static func model(_ field: Field) throws -> (BoardModel, MessageField.Draft) {
    var s = needsItem("a")
    if field == .operatorAnswer {
      s.triage = TriageItem(
        title: "Operator: Merge #7?", kind: .question, summary: "",
        options: [TriageOption(label: "Reply", action: .reply)], source: .report, ref: "report:7")
    }
    if field == .gitHubReply { s = withDrafts("a", [.ready(replyTarget)]) }
    let model = appliedModel([s, needsItem("b")])
    let draft =
      switch field {
      case .message, .imageAlone: model.messageDraft(for: s)
      case .operatorAnswer: model.inboxDraft(for: s)
      // The option's field belongs to its view.
      case .replyOption, .pauseOption: MessageField.Draft()
      case .gitHubReply: model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: "Draft 1")
      case .cardMessage: model.draft(for: try card("permission")).messageField
      case .cardAnswer: model.draft(for: try card("question")).typed[0]
      case .otherAnswer: model.otherAnswerDraft(session: "a", ref: ref, decision: 1)
      case .ask: model.askDraft(session: "a", ref: ref, decision: 1)
      }
    draft.text = field.text
    if field == .imageAlone {
      draft.images = [MessageField.Draft.Image(name: "shot.png", data: Data([1]), thumbnail: nil)]
    }
    return (model, draft)
  }

  private static func submit(_ field: Field, _ draft: MessageField.Draft, _ model: BoardModel) throws {
    switch field {
    case .message, .imageAlone: draft.submit("a", to: model)
    case .operatorAnswer: draft.submit("a", ref: "report:7", to: model)
    case .gitHubReply: model.postDraft("a", ref: "summary:1", number: 1, text: draft.text)
    case .replyOption, .pauseOption:
      TextOption.submit(
        Binding(get: { draft.text }, set: { draft.text = $0 }), session: "a", ref: "summary:1", option: 1,
        action: field == .pauseOption ? .pause : .reply, to: model)
    case .cardMessage: model.answer(try card("permission"), behavior: "deny", message: draft.trimmed)
    case .cardAnswer: model.answer(try card("question"), answers: [draft.trimmed])
    case .otherAnswer: model.answerDecision("a", ref: ref, number: 1, .text(draft.trimmed)) { draft.text = "" }
    case .ask: model.askDecision("a", ref: ref, number: 1, text: draft.trimmed) { draft.text = "" }
    }
  }

  private static func idle(_ model: BoardModel) -> Bool {
    model.sending.isEmpty && model.answering.isEmpty && model.deciding.isEmpty && model.choosing.isEmpty
      && model.postingDrafts.isEmpty
  }

  private static func aGoes(_ model: BoardModel) { model.apply(.success([needsItem("b")]), followups: nil) }

  @Test(arguments: Field.allCases, [false, true])
  func aRefusedTextOutlivesItsSession(_ field: Field, goneFirst: Bool) async throws {
    let (model, draft) = try Self.model(field)
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse(field.op, "a is being deleted")
    model.send = sbd.send

    try Self.submit(field, draft, model)
    if goneFirst { Self.aGoes(model) }
    await settle { !sbd.sent.ops.isEmpty && Self.idle(model) }
    // The session can lose its item before it goes.
    if !goneFirst { model.apply(.success([prompted(needsItem("a")), needsItem("b")]), followups: nil) }
    Self.aGoes(model)
    // The prune runs on each refresh.
    Self.aGoes(model)

    let kept = try #require(model.goneSessionDrafts.first)
    #expect(model.goneSessionDrafts.count == 1)
    #expect(kept.text == field.text)
    #expect(kept.images == (field == .imageAlone ? 1 : 0))
    #expect(kept.goneSession == model.sessionNames.name("a"))

    model.discardKeptDraft(kept)
    #expect(model.goneSessionDrafts.isEmpty)
  }

  @Test(arguments: Field.allCases)
  func anAcceptedTextLeavesNothing(_ field: Field) async throws {
    let (model, draft) = try Self.model(field)
    let sbd = FakeSelfDrivingSbd()
    model.send = sbd.send

    try Self.submit(field, draft, model)
    await settle { draft.isEmpty }
    // A text typed after sbd accepted the first one was never sent.
    draft.text = "Another."
    Self.aGoes(model)

    #expect(sbd.sent.ops.contains(field.op))
    #expect(model.keptDrafts.isEmpty)
  }

  @Test(arguments: Field.allCases)
  func aTextThatWasNeverSentGoesWithItsSession(_ field: Field) throws {
    let (model, _) = try Self.model(field)

    Self.aGoes(model)

    #expect(model.keptDrafts.isEmpty)
  }

  /// The field stays editable while sbd answers.
  @Test(arguments: Field.allCases, [false, true])
  func theSentTextIsKeptAndNotALaterEdit(_ field: Field, afterTheAnswer: Bool) async throws {
    let (model, draft) = try Self.model(field)
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse(field.op, "a is being deleted")
    model.send = sbd.send

    try Self.submit(field, draft, model)
    if afterTheAnswer { await settle { !sbd.sent.ops.isEmpty && Self.idle(model) } }
    draft.text = "note to self"
    draft.images = []
    Self.aGoes(model)

    #expect(model.goneSessionDrafts.map(\.text) == [field.text])
    #expect(model.goneSessionDrafts.map(\.images) == [field == .imageAlone ? 1 : 0])
  }

  @Test func theTextsOfTwoReplyOptionsAreBothKept() async throws {
    let model = appliedModel([needsItem("a"), needsItem("b")])
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("choose", "a is being deleted")
    model.send = sbd.send

    model.choose("a", ref: "summary:1", option: 1, action: .reply, text: "First.")
    model.choose("a", ref: "summary:1", option: 2, action: .reply, text: "Second.")
    await settle { model.choosing.isEmpty }
    Self.aGoes(model)

    #expect(model.goneSessionDrafts.map(\.text) == ["First.", "Second."])
  }

  enum Generated: String, CaseIterable, Sendable { case buttonMessage, pickedOption, reviewers }

  /// The user typed none of these, so they leave no row, and they don't replace the copy of what the user typed.
  @Test(arguments: Generated.allCases)
  func aTextThatTheAppMadeIsNotKept(_ made: Generated) async throws {
    let (model, draft) = try Self.model(.message)
    let sbd = FakeSelfDrivingSbd()
    let ops = ["send", "answer", "choose"]
    for op in ops { sbd.refuse(op, "a is being deleted") }
    func sends() -> Int { ops.map(sbd.count).reduce(0, +) }
    model.send = sbd.send
    draft.submit("a", to: model)
    await settle { !sbd.sent.ops.isEmpty && Self.idle(model) }

    switch made {
    case .buttonMessage: model.send("a", "Merge main into the branch.")
    case .pickedOption: model.answer(try Self.card("question"), answers: ["Red"])
    case .reviewers: model.choose("a", ref: "summary:1", option: 1, action: .requestReview, text: "ann,bob")
    }
    await settle { sends() == 2 && Self.idle(model) }
    Self.aGoes(model)

    #expect(sends() == 2)
    #expect(model.goneSessionDrafts.map(\.text) == ["Use rg."])
  }

  /// While the session is listed, its own field shows the text.
  @Test func aRefusedMessageOfAListedSessionHasNoKeptRow() async throws {
    let (model, draft) = try Self.model(.message)
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("send", "refused")
    model.send = sbd.send

    draft.submit("a", to: model)
    await settle { model.actionError != nil }
    model.apply(.success([needsItem("a")]), followups: nil)

    #expect(model.keptDrafts.isEmpty)
    #expect(draft.text == "Use rg.")
  }

  @Test func aSentTextSurvivesARelaunch() throws {
    let folder = "\(NSTemporaryDirectory())sent-draft-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: "a").text = "Use rg."
    #expect(drafts.noteSent("a", "Use rg.", session: "a", name: "charts") != nil)
    drafts.saveNow()

    let kept = MessageDrafts(folder: folder).keptDrafts([needsItem("b")])

    #expect(kept.map(\.text) == ["Use rg."])
    #expect(kept.map(\.goneSession) == ["charts"])
  }

  @Test func theStripShowsTheTextWithCopyAndDiscard() async throws {
    let kept = KeptDraft(key: "a", kind: .message, session: "a", text: "Use rg.", goneSession: "charts")
    let hosted = HostedView(
      KeptDraftsStrip(drafts: [kept]).environmentObject(offlineModel()).frame(width: 700, height: 400))

    #expect(try #require(hosted.elements.first { $0.label == "Show kept text" }).press())
    await settle { hosted.currentElements().contains { $0.label == "Discard message" } }

    let labels = hosted.currentElements().map(\.label)
    #expect(labels.contains("Discard message"))
    #expect(labels.contains("Copy message"))
    #expect(KeptDraft.summary([kept]) == "1 message kept")
    #expect(kept.caption.contains("charts is no longer listed"))
  }

  @Test func aKeptImageCopies() async throws {
    let board = NSPasteboard(name: NSPasteboard.Name("kept-image-test-\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    let (model, draft) = try Self.model(.message)
    let picture = NSImage(size: NSSize(width: 2, height: 2), flipped: false) {
      NSColor.red.setFill()
      $0.fill()
      return true
    }
    draft.text = ""
    draft.images = [.init(name: "shot.png", data: try #require(picture.tiffRepresentation), thumbnail: nil)]
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("send", "a is being deleted")
    model.send = sbd.send
    draft.submit("a", to: model)
    Self.aGoes(model)
    let kept = try #require(model.goneSessionDrafts.first)
    let hosted = HostedView(
      KeptDraftView(draft: kept).environmentObject(model).environment(\.copyPasteboard, board.name)
        .frame(width: 700, height: 300))

    #expect(try #require(hosted.elements.first { $0.label == "Copy image shot.png" }).press())

    #expect(board.canReadObject(forClasses: [NSImage.self]))
  }
}
