import Foundation
import SwitchboardCore
import Testing
import os

@testable import SwitchboardApp

private let lastReply = "The **gate** holds the rollout until the canary passes."

/// Text that a user could have copied for another app. The last reply does not hold it.
private let unrelated = "correct horse battery staple"

private func answered(_ text: String) -> JSON {
  ["answered": true, "answer": .string(text), "basis": ["The reply"], "model": "sonnet"]
}

private typealias ExplainStub = CallStub<[String: JSON]>

extension CallStub where Request == [String: JSON] {
  fileprivate convenience init(
    holds: @escaping @Sendable (Int) -> Bool = { _ in false },
    answer: @escaping @Sendable (String) throws -> JSON = { answered("Answer to \($0)") }
  ) {
    self.init(holding: holds, answering: { try answer($0["question"]?.string ?? "") })
  }
}

/// A `send` that answers each `reply` request with `lastReply` and records which session it named.
private final class ReplyStub: Sendable {
  private let asked = OSAllocatedUnfairLock<[String]>(initialState: [])
  private let finished = Counter()
  private let gate = DispatchSemaphore(value: 0)
  private let holds: Bool
  private let fails: Bool

  init(holds: Bool = false, fails: Bool = false) {
    self.holds = holds
    self.fails = fails
  }

  /// The sessions whose reply the model asked for.
  var sessions: [String] { asked.withLock { $0 } }
  var returned: Int { finished.value }

  func release(_ count: Int = 8) { for _ in 0..<count { gate.signal() } }

  var send: @Sendable (String, [String: JSON]) throws -> JSON {
    { [self] op, args in
      guard op == "reply" else { return .null }
      let session = args["session"]?.string ?? ""
      asked.withLock { $0.append(session) }
      defer { finished.increment() }
      if holds { gate.wait() }
      if fails { throw Refusal(description: "\(session) has no reply yet") }
      return ["session": .string(session), "reply": .string(lastReply), "source": "transcript", "turnRunning": false]
    }
  }
}

private func workSession(_ id: String) -> SessionSummary {
  var s = needsItem(id, state: .working)
  s.triage = nil
  return s
}

/// The Explain panel: it opens for the selected session or the current Inbox item, takes the clipboard's text as the
/// passage only when the session's last reply holds it, and discards the answer when it closes.
@MainActor
@Suite struct BoardModelExplainTests {
  /// A model with s1 selected and the panel closed. The clipboard is always a stub, so no test reads the user's own.
  private func closedModel(
    _ stub: ExplainStub = ExplainStub(), clipboard: String? = nil, replies: ReplyStub = ReplyStub()
  ) -> BoardModel {
    let model = appliedModel([workSession("s1"), workSession("s2")])
    model.explainCall = stub.call
    model.clipboardText = { clipboard }
    model.send = replies.send
    model.selection = "s1"
    return model
  }

  private func openModel(
    _ stub: ExplainStub = ExplainStub(), clipboard: String? = nil, replies: ReplyStub = ReplyStub()
  ) -> BoardModel {
    let model = closedModel(stub, clipboard: clipboard, replies: replies)
    model.openExplain()
    return model
  }

  // MARK: Open

  @Test func openStartsEditingForTheSelectedSession() {
    let model = openModel()

    #expect(model.explain?.session == "s1")
    #expect(model.explain?.passage == nil)
    #expect(model.explain?.ask == AskState())
  }

  @Test func openWithNoSelectedSessionAndAnEmptyInboxOpensNothing() {
    let model = closedModel()
    model.selection = nil

    model.openExplain()

    #expect(model.explain == nil)
  }

  @Test func openInTheInboxOpensForTheCurrentItem() throws {
    let model = appliedModel([needsItem("a"), needsItem("b")])
    model.clipboardText = { nil }
    model.inboxFocus = "b"
    try #require(model.selection == nil && model.visibleView == .inbox)

    model.openExplain()

    #expect(model.explain?.session == "b")
  }

  @Test func openForASessionWithoutAClaudeOpensNothing() {
    var session = workSession("s1")
    session.cwd = ""
    let model = appliedModel([session])
    model.clipboardText = { nil }
    model.selection = "s1"

    model.openExplain()

    #expect(model.explainTarget == nil)
    #expect(model.explain == nil)
  }

  @Test func theReasonForARemoteSessionsRefusalShowsInThePanel() async {
    var session = workSession("s1")
    session.host = "mini"
    let stub = ExplainStub(answer: { _ in throw Refusal(description: "s1 runs on mini") })
    let model = appliedModel([session])
    model.explainCall = stub.call
    model.clipboardText = { nil }
    model.selection = "s1"

    model.openExplain()
    model.submitExplain("")
    await settle { model.explain?.ask.phase == .failed("s1 runs on mini") }

    #expect(model.explain?.ask.phase == .failed("s1 runs on mini"))
  }

  @Test func onlyTheOpenPanelCountsAsASheet() throws {
    let model = closedModel()
    try #require(!model.presentingSheet)

    model.openExplain()
    #expect(model.presentingSheet)

    model.closeExplain()
    #expect(!model.presentingSheet)
  }

  // MARK: The passage

  @Test func copiedTextThatTheReplyHoldsIsThePassage() async {
    let replies = ReplyStub()
    let model = openModel(clipboard: "  gate holds the\n  rollout ", replies: replies)

    await settle { model.explain?.passage != nil }

    #expect(model.explain?.passage == "gate holds the\n  rollout")
    #expect(replies.sessions == ["s1"])
  }

  @Test func copiedTextThatTheReplyDoesNotHoldIsNeverShownOrSent() async {
    let stub = ExplainStub()
    let replies = ReplyStub()
    let model = openModel(stub, clipboard: unrelated, replies: replies)
    #expect(model.explain?.passage == nil)
    await settle { replies.returned == 1 }
    await pause()
    #expect(model.explain?.passage == nil)

    model.submitExplain("what is the gate?")
    await settle { stub.requests.count == 1 }

    #expect(stub.requests.count == 1)
    #expect(stub.requests.allSatisfy { $0["passage"]?.string == nil })
    #expect(!stub.requests.contains { JSON.object($0).text.contains(unrelated) })
  }

  /// The user can press Return before sbd answers with the reply. The unmatched text must not leave the app then.
  @Test func aSubmitBeforeTheReplyArrivesDoesNotSendUnmatchedText() async {
    let stub = ExplainStub()
    let replies = ReplyStub(holds: true)
    defer { replies.release() }
    let model = openModel(stub, clipboard: unrelated, replies: replies)
    await settle { replies.sessions.count == 1 }

    model.submitExplain("what is the gate?")
    #expect(model.explain?.ask.phase == .asking)
    #expect(model.explain?.passage == nil)
    replies.release()
    await settle { model.explain?.ask.phase == .answered("Answer to what is the gate?") }

    #expect(model.explain?.ask.phase == .answered("Answer to what is the gate?"))
    #expect(!stub.requests.contains { JSON.object($0).text.contains(unrelated) })
  }

  @Test func aSubmitBeforeTheReplyArrivesWaitsAndSendsThePassage() async {
    let stub = ExplainStub()
    let replies = ReplyStub(holds: true)
    defer { replies.release() }
    let model = openModel(stub, clipboard: "gate holds the rollout", replies: replies)
    await settle { replies.sessions.count == 1 }

    model.submitExplain("what is the gate?")
    await pause()
    #expect(stub.requests.isEmpty)
    replies.release()
    await settle { stub.requests.count == 1 }

    #expect(stub.requests.map { $0["passage"]?.string } == ["gate holds the rollout"])
  }

  @Test(arguments: [nil, "", " \n\t"])
  func aClipboardWithoutTextAsksForNoReply(_ clipboard: String?) async {
    let replies = ReplyStub()
    let model = openModel(clipboard: clipboard, replies: replies)

    await pause()

    #expect(replies.sessions.isEmpty)
    #expect(model.explain?.passage == nil)
  }

  @Test func aFailedReplyRequestLeavesThePanelUsable() async {
    let stub = ExplainStub()
    let replies = ReplyStub(fails: true)
    let model = openModel(stub, clipboard: "gate holds the rollout", replies: replies)
    await settle { replies.returned == 1 }

    model.submitExplain("what is the gate?")
    await settle { model.explain?.ask.phase == .answered("Answer to what is the gate?") }

    #expect(model.explain?.passage == nil)
    #expect(model.explain?.ask.phase == .answered("Answer to what is the gate?"))
  }

  @Test func aDroppedPassageIsNotSent() async {
    let stub = ExplainStub()
    let model = openModel(stub, clipboard: "gate holds the rollout")
    await settle { model.explain?.passage != nil }

    model.dropExplainPassage()
    #expect(model.explain?.passage == nil)
    model.submitExplain("what is the gate?")
    await settle { stub.requests.count == 1 }

    #expect(stub.requests.count == 1)
    #expect(stub.requests.allSatisfy { $0["passage"]?.string == nil })
  }

  @Test func droppingThePassageDuringAnAskAsksAgainWithoutIt() async throws {
    let stub = ExplainStub(holds: { $0 == 1 })
    defer { stub.releaseAll() }
    let model = openModel(stub, clipboard: "gate holds the rollout")
    await settle { model.explain?.passage != nil }
    model.submitExplain("what is the gate?")
    await settle { stub.requests.count == 1 }
    let first = try #require(stub.tokens.first)

    model.dropExplainPassage()
    #expect(first.isCancelled)
    stub.releaseOne()
    await settle { stub.requests.count == 2 }

    #expect(stub.requests.map { $0["passage"]?.string } == ["gate holds the rollout", nil])
    #expect(stub.requests.map { $0["question"]?.string } == ["what is the gate?", "what is the gate?"])
  }

  @Test func aReplyThatArrivesAfterCloseLeavesTheNextPanelWithoutAPassage() async {
    let replies = ReplyStub(holds: true)
    defer { replies.release() }
    let model = openModel(clipboard: "gate holds the rollout", replies: replies)
    await settle { replies.sessions == ["s1"] }
    model.closeExplain()
    model.clipboardText = { nil }
    model.selection = "s2"
    model.openExplain()

    replies.release()
    await settle { replies.returned == 1 }
    await pause()

    #expect(model.explain?.session == "s2")
    #expect(model.explain?.passage == nil)
  }

  // MARK: Submit

  @Test func submitSendsTheSessionTheTrimmedQuestionAndThePassage() async throws {
    let stub = ExplainStub()
    let model = openModel(stub, clipboard: "gate holds the rollout")
    await settle { model.explain?.passage != nil }

    model.submitExplain("  what is the gate?\n")
    await settle { model.explain?.ask.phase == .answered("Answer to what is the gate?") }

    let args = try #require(stub.requests.first)
    #expect(stub.requests.count == 1)
    #expect(args["session"] == "s1")
    #expect(args["question"] == "what is the gate?")
    #expect(args["passage"] == "gate holds the rollout")
    #expect(model.explain?.ask.asked == "what is the gate?")
    #expect(model.explain?.ask.phase == .answered("Answer to what is the gate?"))
  }

  @Test(arguments: ["", "  \n"])
  func anEmptyQuestionAsks(_ question: String) async {
    let stub = ExplainStub(answer: { _ in answered("The rollout waits.") })
    let model = openModel(stub)

    model.submitExplain(question)
    await settle { model.explain?.ask.phase == .answered("The rollout waits.") }

    #expect(stub.requests.count == 1)
    #expect(stub.requests.first?["question"] == "")
    #expect(model.explain?.ask.phase == .answered("The rollout waits."))
  }

  /// The user can select another session while the panel is open.
  @Test func submitAsksAboutTheSessionThatThePanelOpenedFor() async {
    let stub = ExplainStub()
    let model = openModel(stub)
    model.selection = "s2"

    model.submitExplain("what is the gate?")
    await settle { stub.requests.count == 1 }

    #expect(stub.requests.first?["session"] == "s1")
  }

  @Test func aThrownErrorShowsItsText() async {
    let stub = ExplainStub(answer: { _ in throw Refusal(description: "s1 has no transcript") })
    let model = openModel(stub)

    model.submitExplain("what is the gate?")
    await settle { model.explain?.ask.phase == .failed("s1 has no transcript") }

    #expect(model.explain?.ask.phase == .failed("s1 has no transcript"))
  }

  // MARK: Close

  @Test(arguments: [false, true])
  func closeAndFocusCloseThePanelAndCancelTheRunningAsk(_ focuses: Bool) async throws {
    let stub = ExplainStub(holds: { _ in true })
    defer { stub.releaseAll() }
    let model = openModel(stub)
    model.submitExplain("what is the gate?")
    await settle { stub.tokens.count == 1 }
    let token = try #require(stub.tokens.first)

    if focuses { model.focus(.id("s2")) } else { model.closeExplain() }

    #expect(model.explain == nil)
    #expect(token.isCancelled)
  }
}
