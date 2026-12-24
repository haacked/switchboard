import Combine
import Foundation
import SwitchboardCore
import Testing
import os

@testable import SwitchboardApp

private let root = "https://example.slack.com/archives/C0EXAMPLE01/p1794965000000100"
private let reply =
  "https://example.slack.com/archives/C0EXAMPLE01/p1794965246462679?thread_ts=1794965000.000100&cid=C0EXAMPLE01"
private let otherRoot = "https://example.slack.com/archives/C0EXAMPLE02/p1794965100000200"

/// A stand-in for the model's `sendCancellable`. It records each request and token. A held call waits for its
/// release and ignores a cancel, as a call whose cancel lost the race does.
private final class PauseStub: Sendable {
  private let calls = OSAllocatedUnfairLock<[(op: String, args: [String: JSON], token: CallCancel)]>(initialState: [])
  private let finished = Counter()
  private let gates = (0..<4).map { _ in DispatchSemaphore(value: 0) }
  private let holds: @Sendable (Int) -> Bool
  private let answer: @Sendable (Int) throws -> JSON

  /// `holds` and `answer` get the call's number, from 1.
  init(
    holds: @escaping @Sendable (Int) -> Bool = { _ in false },
    answer: @escaping @Sendable (Int) throws -> JSON = { _ in .null }
  ) {
    self.holds = holds
    self.answer = answer
  }

  var ops: [String] { calls.withLock { $0.map(\.op) } }
  var args: [[String: JSON]] { calls.withLock { $0.map(\.args) } }
  var tokens: [CallCancel] { calls.withLock { $0.map(\.token) } }
  var returned: Int { finished.value }

  func release(_ number: Int) { gates[number - 1].signal() }

  /// Lets every held call answer, so no queue thread stays blocked after a test.
  func releaseAll() { for gate in gates { gate.signal() } }

  var send: @Sendable (String, [String: JSON], CallCancel) throws -> JSON {
    { [self] op, args, token in
      let number = calls.withLock { calls in
        calls.append((op, args, token))
        return calls.count
      }
      defer { finished.increment() }
      if holds(number) { gates[number - 1].wait() }
      return try answer(number)
    }
  }
}

private func session(_ id: String, links: [String]?) -> SessionSummary {
  var s = notedSession([], id: id)
  s.links = links.map { urls in
    urls.enumerated().map { ExternalLink(id: "l\($0)", title: $1, url: $1, by: .found, t: Int64($0)) }
  }
  return s
}

/// Waits until every request on the slow queue ended and the main actor ran what each one queued. No request may be
/// held.
@MainActor private func drain(_ model: BoardModel) async {
  model.slowWork.sync(flags: .barrier) {}
  await Task { @MainActor in }.value
}

/// The sheet of the Pause menu's "Until a Slack Reply…". Only the request that the open sheet started may change
/// that sheet, and the sheet closes only when that request succeeds.
@MainActor
@Suite struct PauseUntilReplyTests {
  /// A model with sessions s1 and s2, whose cancellable requests go to the stub. `sent` records every other request.
  private func board(_ stub: PauseStub) -> (BoardModel, SentRequests) {
    let (model, sent) = recordingModel([session("s1", links: nil), session("s2", links: nil)])
    model.sendCancellable = stub.send
    return (model, sent)
  }

  // MARK: The menu item

  /// sbd looks for no reply of a session that is marked done, and it refuses a second pause from the menu.
  @Test(arguments: [(false, false, true), (true, false, false), (false, true, false), (true, true, false)])
  func onlyASessionThatIsNeitherDoneNorPausedOffersTheItem(_ done: Bool, _ paused: Bool, _ offers: Bool) {
    var s = session("s1", links: nil)
    s.markedDone = done
    s.pause = paused ? Pause(by: .you, since: 5) : nil

    #expect(s.canPauseUntilReply == offers)
  }

  // MARK: Open

  @Test func openStartsEditingForTheSession() {
    let (model, _) = board(PauseStub())

    model.openPauseUntilReply("s1")

    #expect(model.pausingUntilReply?.session == "s1")
    #expect(model.pausingUntilReply?.phase == .editing)
  }

  @Test func theSessionsOneSlackThreadFillsTheField() {
    let model = appliedModel([session("s1", links: ["https://example.com/rfc", root])])

    model.openPauseUntilReply("s1")

    #expect(model.pausingUntilReply?.prefill == root)
  }

  @Test(arguments: [[root, reply], [reply, root]])
  func twoLinksOfOneThreadFillTheFieldWithThatThread(_ links: [String]) throws {
    let model = appliedModel([session("s1", links: links)])

    model.openPauseUntilReply("s1")

    let text = try #require(model.pausingUntilReply?.prefill)
    #expect(SlackThreadRef.link(text)?.ref.key == SlackThreadRef.link(root)?.ref.key)
  }

  @Test(arguments: [nil, [], ["https://example.com/rfc"], [root, otherRoot]] as [[String]?])
  func noThreadOrSeveralThreadsLeaveTheFieldEmpty(_ links: [String]?) {
    let model = appliedModel([session("s1", links: links)])

    model.openPauseUntilReply("s1")

    #expect(model.pausingUntilReply?.prefill == "")
  }

  // MARK: Submit

  @Test func submitSendsOnlyTheSessionAndTheCleanedLink() async {
    let stub = PauseStub()
    let (model, sent) = board(stub)
    model.openPauseUntilReply("s1")

    model.submitPauseUntilReply("  \(root)\n")
    await settle { model.pausingUntilReply == nil }

    #expect(stub.ops == ["pause"])
    #expect(stub.args == [["session": "s1", "until": .string(root)]])
    #expect(!sent.ops.contains("pause"))
  }

  @Test func submitNamesTheScreenThatTheUserIsOn() async {
    let stub = PauseStub()
    let (model, _) = board(stub)
    model.activity.enabled = true
    model.show(.board)
    model.openPauseUntilReply("s1")

    model.submitPauseUntilReply(root)
    await settle { model.pausingUntilReply == nil }

    #expect(stub.args == [["session": "s1", "until": .string(root), "place": "board"]])
  }

  /// The stub would accept the request, so only the sheet's own check can refuse the text.
  @Test(arguments: [
    "2h", "#12", "https://github.com/acme/widgets/pull/12", "session:s2",
    "https://example.slack.com/archives/C0EXAMPLE01", "see \(root)",
  ])
  func aTextThatIsNotASlackThreadLinkIsRefusedAndSendsNothing(_ text: String) async {
    let stub = PauseStub()
    let (model, sent) = board(stub)
    model.openPauseUntilReply("s1")

    model.submitPauseUntilReply(text)
    await drain(model)

    #expect(
      model.pausingUntilReply?.refusal?.contains("Copy link") == true, "\(String(describing: model.pausingUntilReply))")
    #expect(stub.ops.isEmpty)
    #expect(sent.ops.isEmpty)
  }

  @Test(arguments: ["", " \n\t"])
  func aBlankTextSendsNothing(_ text: String) async {
    let stub = PauseStub()
    let (model, _) = board(stub)
    model.openPauseUntilReply("s1")

    model.submitPauseUntilReply(text)
    await drain(model)

    #expect(stub.ops.isEmpty)
    #expect(model.pausingUntilReply != nil)
  }

  @Test func submitWithoutASheetSendsNothing() async {
    let stub = PauseStub()
    let (model, _) = board(stub)

    model.submitPauseUntilReply(root)
    await drain(model)

    #expect(stub.ops.isEmpty)
  }

  // MARK: While the request runs

  @Test func theSheetShowsCheckingWhileTheRequestRuns() async {
    let stub = PauseStub(holds: { _ in true })
    defer { stub.releaseAll() }
    let (model, _) = board(stub)
    model.openPauseUntilReply("s1")

    model.submitPauseUntilReply(root)
    await settle { stub.ops.count == 1 }

    #expect(model.pausingUntilReply?.phase == .checking)
  }

  @Test func aSecondSubmitWhileCheckingSendsNothing() async {
    let stub = PauseStub(holds: { _ in true })
    defer { stub.releaseAll() }
    let (model, _) = board(stub)
    model.openPauseUntilReply("s1")
    model.submitPauseUntilReply(root)

    model.submitPauseUntilReply(root)
    stub.releaseAll()
    await drain(model)

    #expect(stub.ops == ["pause"])
  }

  @Test func anotherActionCompletesWhileTheRequestRuns() async {
    let stub = PauseStub(holds: { _ in true })
    defer { stub.releaseAll() }
    let (model, sent) = board(stub)
    model.openPauseUntilReply("s1")
    model.submitPauseUntilReply(root)
    await settle { stub.ops.count == 1 }

    model.stop("s2")
    await sent.wait(for: "stop")

    #expect(sent.ops.contains("stop"))
    #expect(stub.returned == 0)
  }

  // MARK: Refusals

  @Test func sbdsRefusalKeepsTheSheetOpen() async {
    let stub = PauseStub(answer: { _ in throw Refusal(description: "can't read the Slack thread") })
    let (model, _) = board(stub)
    model.openPauseUntilReply("s1")

    model.submitPauseUntilReply(root)
    await settle { model.pausingUntilReply?.refusal != nil }

    #expect(model.pausingUntilReply?.refusal?.contains("can't read the Slack thread") == true)
  }

  /// The refresh after the refusal can send the event to sbd before the test reads it.
  @Test func aRefusalIsLoggedWithTheSheetsSession() async throws {
    let stub = PauseStub(answer: { _ in throw Refusal(description: "can't read the Slack thread") })
    let (model, sent) = board(stub)
    model.activity.enabled = true
    model.openPauseUntilReply("s1")
    func errors() -> [ActivityEvent] {
      let flushed = sent.value.filter { $0.op == "activity-record" }.flatMap {
        (try? JSONCoding.convert($0.args["events"] ?? .null, to: [ActivityEvent].self)) ?? []
      }
      return (flushed + model.activity.buffer).filter { $0.kind == "error" }
    }

    model.submitPauseUntilReply(root)
    await settle { !errors().isEmpty }

    #expect(errors().map(\.session) == ["s1"])
    #expect(errors().map { $0.data["where"] } == ["other"])
  }

  @Test func aSubmitAfterARefusalCanSucceed() async {
    let stub = PauseStub(answer: { number in
      if number == 1 { throw Refusal(description: "slack.pollSeconds is 0") }
      return .null
    })
    let (model, _) = board(stub)
    model.openPauseUntilReply("s1")
    model.submitPauseUntilReply(root)
    await settle { model.pausingUntilReply?.refusal != nil }

    model.submitPauseUntilReply(root)
    await settle { model.pausingUntilReply == nil }

    #expect(stub.ops == ["pause", "pause"])
    #expect(model.pausingUntilReply == nil)
  }

  // MARK: The Inbox

  @Test(arguments: [(false, "s2"), (true, "s1")])
  func theInboxMovesOnOnlyOnceSbdPausesTheSession(_ refuses: Bool, _ focus: String) async {
    let stub = PauseStub(answer: { _ in
      if refuses { throw Refusal(description: "can't read the Slack thread") }
      return .null
    })
    let model = appliedModel(["s1", "s2"].map { needsItem($0, state: .needsYou) })
    model.sendCancellable = stub.send
    model.inboxFocus = "s1"
    model.openPauseUntilReply("s1")

    model.submitPauseUntilReply(root)
    await settle { model.pausingUntilReply?.phase != .checking }

    #expect(model.inboxFocus == focus)
  }

  // MARK: Dismissal in flight

  @Test func closingTheSheetCancelsTheRequest() async throws {
    let stub = PauseStub(holds: { _ in true })
    defer { stub.releaseAll() }
    let (model, _) = board(stub)
    model.openPauseUntilReply("s1")
    model.submitPauseUntilReply(root)
    await settle { stub.tokens.count == 1 }
    let token = try #require(stub.tokens.first)
    try #require(!token.isCancelled)

    model.pausingUntilReply = nil

    #expect(token.isCancelled)
  }

  @Test(arguments: ["s1", "s2"])
  func openingAnotherSheetCancelsTheRequest(_ next: String) async throws {
    let stub = PauseStub(holds: { _ in true })
    defer { stub.releaseAll() }
    let (model, _) = board(stub)
    model.openPauseUntilReply("s1")
    model.submitPauseUntilReply(root)
    await settle { stub.tokens.count == 1 }
    let token = try #require(stub.tokens.first)

    model.openPauseUntilReply(next)

    #expect(token.isCancelled)
    #expect(model.pausingUntilReply?.session == next)
    #expect(model.pausingUntilReply?.phase == .editing)
  }

  @Test func aCancelledRequestRecordsNoError() async {
    let stub = PauseStub(holds: { _ in true }, answer: { _ in throw CancellationError() })
    let (model, _) = board(stub)
    model.openPauseUntilReply("s1")
    model.submitPauseUntilReply(root)
    await settle { stub.ops.count == 1 }
    model.pausingUntilReply = nil

    stub.releaseAll()
    await drain(model)

    #expect(!model.activity.buffer.contains { $0.kind == "error" })
  }

  enum Late: String, CaseIterable, Sendable { case success, refusal }

  private static func late(_ late: Late) -> @Sendable (Int) throws -> JSON {
    { number in
      if number == 1, late == .success { return .null }
      throw Refusal(description: "refusal \(number)")
    }
  }

  @Test(arguments: Late.allCases, ["s1", "s2"])
  func aLateAnswerLeavesASheetOpenedLaterEditing(_ late: Late, _ next: String) async {
    let stub = PauseStub(holds: { _ in true }, answer: Self.late(late))
    defer { stub.releaseAll() }
    let (model, _) = board(stub)
    model.openPauseUntilReply("s1")
    model.submitPauseUntilReply(root)
    await settle { stub.ops.count == 1 }
    model.pausingUntilReply = nil
    model.openPauseUntilReply(next)

    stub.release(1)
    await drain(model)

    #expect(model.pausingUntilReply?.session == next)
    #expect(model.pausingUntilReply?.phase == .editing)
  }

  /// The second sheet's request is still running when the first answer arrives, so the test records each phase that
  /// the sheet shows.
  @Test(arguments: Late.allCases, ["s1", "s2"])
  func aLateAnswerLeavesASheetOpenedLaterChecking(_ late: Late, _ next: String) async {
    let stub = PauseStub(holds: { _ in true }, answer: Self.late(late))
    defer { stub.releaseAll() }
    let (model, _) = board(stub)
    model.openPauseUntilReply("s1")
    model.submitPauseUntilReply(root)
    await settle { stub.ops.count == 1 }
    model.pausingUntilReply = nil
    model.openPauseUntilReply(next)
    model.submitPauseUntilReply(otherRoot)
    await settle { stub.ops.count == 2 }
    var shown: [PauseUntilReplyState.Phase?] = []
    let watch = model.$pausingUntilReply.sink { shown.append($0?.phase) }
    defer { watch.cancel() }

    // The first answer's completion always refreshes with the follow-ups, which moves `followupsRead`. `returned`
    // counts on the worker before that completion reaches the main actor, so it can't order the two completions.
    let before = model.followupsRead
    stub.release(1)
    await settle { model.followupsRead > before }
    #expect(stub.returned == 1)
    #expect(model.followupsRead > before)
    stub.release(2)
    await settle { model.pausingUntilReply?.refusal != nil }

    #expect(shown.first == .checking)
    #expect(shown.last == .refused("refusal 2"))
    #expect(shown.allSatisfy { $0 == .checking || $0 == .refused("refusal 2") }, "\(shown)")
    #expect(model.pausingUntilReply?.session == next)
  }
}
