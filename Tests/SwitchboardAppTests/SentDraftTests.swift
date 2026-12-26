import AppKit
import Foundation
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// sbd refuses a message to a session that it is deleting (#1156). The session then leaves the list, and the message
/// must stay where the user can copy it.
@MainActor
@Suite struct SentDraftTests {
  enum Content: String, CaseIterable, Sendable {
    case text, imageAlone, both

    var text: String { self == .imageAlone ? "" : "Use rg." }
    var images: Int { self == .text ? 0 : 1 }
  }

  /// A model that lists `a` and `b`, with `content` in the message field of `a`, and an sbd that refuses each send.
  private static func model(_ content: Content = .text) throws -> (BoardModel, MessageField.Draft, FakeSelfDrivingSbd) {
    let model = appliedModel([needsItem("a"), needsItem("b")])
    let draft = model.messageDraft(for: needsItem("a"))
    fill(draft, content)
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("send", "a is being deleted")
    model.send = sbd.send
    return (model, draft, sbd)
  }

  private static func fill(_ draft: MessageField.Draft, _ content: Content) {
    draft.text = content.text
    guard content.images > 0 else { return }
    let picture = NSImage(size: NSSize(width: 2, height: 2), flipped: false) {
      NSColor.red.setFill()
      $0.fill()
      return true
    }
    draft.images = [.init(name: "shot.png", data: picture.tiffRepresentation ?? Data(), thumbnail: nil)]
  }

  /// Submits the field and waits for the answer.
  private static func submit(_ draft: MessageField.Draft, _ model: BoardModel) async {
    draft.submit("a", to: model)
    await settle { model.sending.isEmpty }
  }

  private static func aGoes(_ model: BoardModel) { model.apply(.success([needsItem("b")]), followups: nil) }

  @Test(arguments: Content.allCases, [false, true])
  func aRefusedMessageOutlivesItsSession(_ content: Content, goneFirst: Bool) async throws {
    let (model, draft, _) = try Self.model(content)

    draft.submit("a", to: model)
    if goneFirst { Self.aGoes(model) }
    await settle { model.sending.isEmpty }
    // The removal can take several refreshes, and each one prunes the drafts.
    if !goneFirst { model.apply(.success([needsItem("a"), needsItem("b")]), followups: nil) }
    Self.aGoes(model)
    Self.aGoes(model)

    let kept = try #require(model.goneSessionDrafts.first)
    #expect(model.goneSessionDrafts.count == 1)
    #expect(kept.text == content.text)
    #expect(model.keptImages(kept).map(\.name) == (content.images > 0 ? ["shot.png"] : []))
    #expect(kept.goneSession == model.sessionNames.name("a"))

    model.discardKeptDraft(kept)
    #expect(model.goneSessionDrafts.isEmpty)
  }

  /// The field stays editable while sbd answers.
  @Test(arguments: Content.allCases, [false, true])
  func aLaterEditOfTheFieldChangesNothing(_ content: Content, afterTheAnswer: Bool) async throws {
    let (model, draft, _) = try Self.model(content)

    draft.submit("a", to: model)
    if afterTheAnswer { await settle { model.sending.isEmpty } }
    draft.text = "note to self"
    draft.images = []
    Self.aGoes(model)

    #expect(model.goneSessionDrafts.map(\.text) == [content.text])
    #expect(model.goneSessionDrafts.map(\.images) == [content.images])
  }

  @Test func eachRefusedMessageIsKeptInOrder() async throws {
    let (model, draft, _) = try Self.model()
    for text in ["First.", "Second."] {
      draft.text = text
      await Self.submit(draft, model)
      try await Task.sleep(for: .milliseconds(5))
    }
    Self.aGoes(model)

    #expect(model.goneSessionDrafts.map(\.text) == ["First.", "Second."])
  }

  @Test(arguments: [false, true])
  func anAcceptedMessageLeavesNothing(afterARefusal: Bool) async throws {
    let (model, draft, sbd) = try Self.model()
    if afterARefusal { await Self.submit(draft, model) }
    sbd.reply("send", .null)
    await Self.submit(draft, model)
    #expect(draft.isEmpty)
    // The user never sent this one.
    draft.text = "Another."
    Self.aGoes(model)

    #expect(model.keptDrafts.isEmpty)
  }

  /// The merge card's button sends its own message with `send`. The field can hold the same text and an image.
  @Test(arguments: [false, true])
  func aButtonsMessageLeavesTheCopiesAlone(accepted: Bool) async throws {
    let (model, draft, sbd) = try Self.model()
    await Self.submit(draft, model)
    Self.fill(draft, .both)
    if accepted { sbd.reply("send", .null) }
    model.send("a", "Use rg.")
    await settle { model.sending.isEmpty }
    Self.aGoes(model)

    #expect(sbd.count("send") == 2)
    #expect(model.goneSessionDrafts.map(\.text) == ["Use rg."])
    #expect(model.goneSessionDrafts.map(\.images) == [0])
  }

  /// On an Operator question, the Inbox message field sends through the item's Reply.
  @Test(arguments: [false, true], [false, true])
  func theOperatorsAnswerAndTheMessageKeepTheirOwnCopies(answerAccepted: Bool, messageAccepted: Bool) async throws {
    var s = needsItem("a")
    s.triage = TriageItem(
      title: "Operator: Merge #7?", kind: .question, summary: "",
      options: [TriageOption(label: "Reply", action: .reply)], source: .report, ref: "report:7")
    let model = appliedModel([s, needsItem("b")])
    let sbd = FakeSelfDrivingSbd()
    for (op, accepted) in [("choose", answerAccepted), ("send", messageAccepted)] where !accepted {
      sbd.refuse(op, "a is being deleted")
    }
    model.send = sbd.send
    let answer = model.inboxDraft(for: s)
    answer.text = "Wait for CI."
    let message = model.messageDraft(for: s)
    message.text = "Use rg."

    answer.submit("a", ref: "report:7", to: model)
    message.submit("a", to: model)
    await settle { model.sending.isEmpty && model.choosing.isEmpty }
    Self.aGoes(model)

    #expect(sbd.count("choose") == 1 && sbd.count("send") == 1)
    #expect(
      Set(model.goneSessionDrafts.map(\.text))
        == Set((answerAccepted ? [] : ["Wait for CI."]) + (messageAccepted ? [] : ["Use rg."])))
  }

  /// The strip can draw a row once more after sbd accepts a later message.
  @Test func aRowThatOutlivesItsCopyDoesNotBringItBack() async throws {
    let (model, draft, sbd) = try Self.model(.both)
    await Self.submit(draft, model)
    Self.aGoes(model)
    let row = try #require(model.goneSessionDrafts.first)
    sbd.reply("send", .null)
    model.send("a", "Use fd.", typed: true)
    await settle { model.sending.isEmpty }

    #expect(model.keptImages(row).isEmpty)
    Self.aGoes(model)

    #expect(model.goneSessionDrafts.isEmpty)
  }

  @Test func aMessageThatWasNeverSentGoesWithItsSession() throws {
    let (model, _, _) = try Self.model(.both)

    Self.aGoes(model)

    #expect(model.keptDrafts.isEmpty)
  }

  /// While the session is listed, its own field shows the text.
  @Test func aRefusedMessageOfAListedSessionHasNoKeptRow() async throws {
    let (model, draft, _) = try Self.model()

    await Self.submit(draft, model)
    model.apply(.success([needsItem("a")]), followups: nil)

    #expect(model.keptDrafts.isEmpty)
    #expect(draft.text == "Use rg.")
  }

  @Test func aSentMessageSurvivesARelaunch() throws {
    let folder = "\(NSTemporaryDirectory())sent-draft-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let drafts = MessageDrafts(folder: folder)
    _ = drafts.noteSent("Use rg.", to: "a", name: "charts", route: "message")
    drafts.saveNow()

    let kept = MessageDrafts(folder: folder).keptDrafts([needsItem("b")])

    #expect(kept.map(\.text) == ["Use rg."])
    #expect(kept.map(\.goneSession) == ["charts"])
  }

  @Test func theStripShowsTheMessageWithCopyAndDiscard() async throws {
    let kept = KeptDraft(key: "sent:a/1", kind: .message, session: "a", text: "Use rg.", goneSession: "charts")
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
    let (model, draft, _) = try Self.model(.imageAlone)
    await Self.submit(draft, model)
    Self.aGoes(model)
    let kept = try #require(model.goneSessionDrafts.first)
    let hosted = HostedView(
      KeptDraftView(draft: kept).environmentObject(model).environment(\.copyPasteboard, board.name)
        .frame(width: 700, height: 300))

    #expect(try #require(hosted.elements.first { $0.label == "Copy image shot.png" }).press())

    #expect(board.canReadObject(forClasses: [NSImage.self]))
  }
}
