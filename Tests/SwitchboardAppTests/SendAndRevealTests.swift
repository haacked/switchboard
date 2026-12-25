import AppKit
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// A work session, a group chat, a Manager conversation, and the operator all send the same way.
@MainActor
@Suite struct BoardModelSend {

  @Test(arguments: ["a", "c", "m", "op"])
  func aRefusedSendShowsTheErrorBannerAndDoesNotReportTheSend(_ session: String) async {
    let (model, _) = recordingModel(everyKind) { op, _ in op == "send" ? "the session is gone" : nil }
    let sent = Counter()

    model.send(session, "hello") { sent.increment() }
    await settle { model.actionError != nil }
    try? await Task.sleep(nanoseconds: 100_000_000)

    #expect(model.actionError == "send: the session is gone")
    #expect(sent.value == 0)
  }

  @Test(arguments: ["a", "c", "m", "op"])
  func anAcceptedSendReportsTheSendOnceAndKeepsTheBannerOfAnotherAction(_ session: String) async {
    let (model, _) = recordingModel(everyKind)
    model.showError("merge: refused", from: UserAction("merge", ["session": "b"]))
    let sent = Counter()

    model.send(session, "hello") { sent.increment() }
    await settle { sent.value > 0 }
    await settle { !model.sending.contains(session) }
    try? await Task.sleep(nanoseconds: 100_000_000)

    #expect(sent.value == 1)
    #expect(model.actionError == "merge: refused")
  }

  @Test(arguments: ["a", "c", "m", "op"])
  func ignoresASecondSendWhileTheFirstIsPending(_ session: String) async {
    let (model, release, requests) = heldModel(everyKind)
    let sent = Counter()

    model.send(session, "hello") { sent.increment() }
    model.send(session, "hello") { sent.increment() }
    #expect(model.sending == [session])
    await settle { requests.value == 1 }
    release.signal()
    await settle { sent.value > 0 }
    await settle { model.sending.isEmpty }

    #expect(requests.value == 1)
    #expect(sent.value == 1)
    #expect(model.sending.isEmpty)
  }

  @Test(arguments: ["a", "c", "m", "op"])
  func allowsASendAfterAFailedOne(_ session: String) async {
    let (model, _) = recordingModel(everyKind) { _, _ in "the session is gone" }
    model.send(session, "hello")
    await settle { model.actionError != nil }
    await settle { model.sending.isEmpty }
    #expect(model.sending.isEmpty)
  }
}

@MainActor
@Suite struct MessageDraft {
  @Test func clearsAnUnchangedDraft() {
    let draft = MessageField.Draft()
    draft.text = "hello"
    draft.clear(ifStill: "hello")
    #expect(draft.text.isEmpty)
  }

  @Test func clearsADraftThatOnlyGainedTrailingWhitespace() {
    let draft = MessageField.Draft()
    draft.text = "hello \n"
    draft.clear(ifStill: "hello")
    #expect(draft.text.isEmpty)
  }

  @Test func keepsTextTypedAfterTheSend() {
    let draft = MessageField.Draft()
    draft.text = "hello again"
    draft.clear(ifStill: "hello")
    #expect(draft.text == "hello again")
  }

  @Test func keepsTheTextWhenTheSendFails() async {
    let model = offlineModel()
    model.send = { _, _ in throw Boom() }
    let draft = MessageField.Draft()
    draft.text = "hello"
    draft.submit("a", to: model)
    for _ in 0..<300 where model.actionError == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
    #expect(model.actionError != nil)
    #expect(draft.text == "hello")
  }

  @Test func clearsTheTextWhenTheSendSucceeds() async {
    let model = offlineModel()
    model.send = { _, _ in .null }
    let draft = MessageField.Draft()
    draft.text = "hello"
    draft.submit("a", to: model)
    for _ in 0..<300 where !draft.text.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
    #expect(draft.text.isEmpty)
  }

  @Test func submitOfAnEmptyDraftSendsNothing() async {
    let model = offlineModel()
    let requests = countingSends(model)
    let draft = MessageField.Draft()

    draft.submit("a", to: model)
    try? await Task.sleep(nanoseconds: 50_000_000)

    #expect(requests.value == 0)
  }
}

@MainActor
@Suite struct BoardModelReveal {
  @Test func selectsTheSessionAndOpensTheWindow() {
    let model = appliedModel([needsItem("a"), needsItem("b")])
    let opened = Counter()
    model.showWindow = { opened.increment() }
    model.reveal("b")
    #expect(model.selection == "b")
    #expect(opened.value == 1)
  }
}
