import AppKit
import SwitchboardCore
import Testing
import os

@testable import SwitchboardApp
@testable import SwitchboardCore

/// A stand-in for sbd's `open` and `type-held`. It records each request, and it can hold an op's answer until the test
/// releases it. An op with no answer set answers null.
final class TypeHeldStub: Sendable {
  private struct State {
    var answers: [String: [Result<JSON, any Error>]] = [:]
    var held: Set<String> = []
  }

  private let state = OSAllocatedUnfairLock(initialState: State())
  private let gates = ["open": DispatchSemaphore(value: 0), "type-held": DispatchSemaphore(value: 0)]
  private let sent = SentRequests()

  /// The requests of `open` and `type-held`, in order.
  var ops: [String] { sent.ops.filter { gates[$0] != nil } }
  func requests(_ op: String) -> [[String: JSON]] { sent.value.filter { $0.op == op }.map(\.args) }

  /// Makes `op` answer with `results` in turn. The last one answers every later request.
  func answer(_ op: String, _ results: Result<JSON, any Error>...) { state.withLock { $0.answers[op] = results } }

  func answerHeld(_ replies: HeldText.Reply...) throws {
    let results = try replies.map { Result<JSON, any Error>.success(try JSON(encoding: $0)) }
    state.withLock { $0.answers["type-held"] = results }
  }

  func hold(_ op: String) { state.withLock { _ = $0.held.insert(op) } }

  /// Lets the request of `op` that waits answer, and holds no later one.
  func release(_ op: String) {
    state.withLock { _ = $0.held.remove(op) }
    gates[op]?.signal()
  }

  /// Lets every request answer, so no queue thread stays blocked after a test.
  func finish() {
    state.withLock { $0.held = [] }
    for gate in gates.values { for _ in 0..<8 { gate.signal() } }
  }

  var send: @Sendable (String, [String: JSON]) throws -> JSON {
    { [self] op, args in
      sent.append(op, args)
      if state.withLock({ $0.held.contains(op) }) { gates[op]?.wait() }
      let answer = state.withLock { state -> Result<JSON, any Error>? in
        guard let answers = state.answers[op], let first = answers.first else { return nil }
        if answers.count > 1 { state.answers[op] = Array(answers.dropFirst()) }
        return first
      }
      let json = try answer?.get() ?? .null
      // sbd names the time of its check in each `typed` reply.
      guard op == "type-held", var reply = try? JSONCoding.convert(json, to: HeldText.Reply.self),
        reply.outcome == .typed, reply.at == nil
      else { return json }
      reply.at = nowMs()
      return try JSON(encoding: reply)
    }
  }
}

func stoppedSession(_ id: String = "a") -> SessionSummary {
  var s = needsItem(id, state: .waiting)
  s.live = false
  s.claudePid = nil
  return s
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct BoardModelHeldInputTests {
  let stub = TypeHeldStub()

  func makeModel(_ list: [SessionSummary] = [stoppedSession()]) -> BoardModel {
    let model = appliedModel(list)
    model.send = stub.send
    return model
  }

  /// Longer than the half second after which a hold asks again, so a request that should not come has time to.
  func pastTheRetry() async { try? await Task.sleep(nanoseconds: 1_200_000_000) }

  func take(_ key: HeldInput.Key, _ model: BoardModel, _ id: String = "a") {
    model.terminalCapture(for: id).take(key)
  }

  // MARK: Requests

  nonisolated static let starts: [Named<(key: HeldInput.Key, text: String)>] = [
    Named("text", (.text("x"), "x")), Named("a paste", (.paste("x\ny"), "x\ny")), Named("a dead key", (.text(""), "")),
  ]

  @Test(arguments: starts)
  func aKeyOpensTheSessionAndThenSendsTheText(_ start: Named<(key: HeldInput.Key, text: String)>) async throws {
    defer { stub.finish() }
    try stub.answerHeld(HeldText.Reply(outcome: .typed))
    stub.hold("open")
    let model = makeModel()

    take(start.value.key, model)
    await settle { stub.ops == ["open"] }
    await pause()
    #expect(stub.ops == ["open"])
    #expect(stub.requests("open").first == ["session": "a"])
    stub.release("open")
    await settle { stub.ops.count == 2 }

    #expect(stub.ops == ["open", "type-held"])
    #expect(stub.requests("type-held").first?["session"] == "a")
    #expect(stub.requests("type-held").first?["text"]?.string == start.value.text)
  }

  @Test func theSecondRequestCarriesTheLaunchAndTheSameExpiry() async throws {
    defer { stub.finish() }
    try stub.answerHeld(HeldText.Reply(outcome: .wait, launch: 77), HeldText.Reply(outcome: .typed))
    let model = makeModel()
    let before = Int(nowMs())

    take(.text("x"), model)
    await settle { stub.requests("type-held").count == 2 }
    let after = Int(nowMs())

    let requests = stub.requests("type-held")
    try #require(requests.count == 2)
    #expect(requests[0]["launch"] == nil)
    #expect(requests[1]["launch"] == 77)
    let expires = try #require(requests[0]["expires"]?.int)
    #expect((before + 30_000...after + 30_000).contains(expires))
    #expect(requests[1]["expires"]?.int == expires)
    #expect(stub.requests("open").count == 1)
  }

  @Test func keysBeforeOpenAnswersGoInOneRequest() async throws {
    defer { stub.finish() }
    try stub.answerHeld(HeldText.Reply(outcome: .typed))
    stub.hold("open")
    let model = makeModel()

    take(.text("a"), model)
    take(.text("b"), model)
    take(.paste("c"), model)
    #expect(model.held.inputs["a"]?.text == "abc")
    stub.release("open")
    await settle { !stub.requests("type-held").isEmpty }
    await pastTheRetry()

    #expect(stub.requests("type-held").map { $0["text"] } == ["abc"])
    #expect(stub.requests("open").count == 1)
  }

  /// `performOnce` drops the second `open`, so the hold must end on the click's answer.
  @Test func aHoldThatStartsWhileAClicksOpenIsInFlightGetsItsAnswer() async throws {
    defer { stub.finish() }
    try stub.answerHeld(HeldText.Reply(outcome: .typed))
    stub.hold("open")
    let model = makeModel()

    model.wake("a")
    await settle { stub.ops == ["open"] }
    take(.text("x"), model)
    stub.release("open")
    await settle { !stub.requests("type-held").isEmpty }

    #expect(stub.ops == ["open", "type-held"])
    #expect(stub.requests("type-held").first?["text"] == "x")
  }

  @Test func aHoldThatStartsWhileAClicksOpenIsInFlightGetsItsFailure() async {
    defer { stub.finish() }
    stub.answer("open", .failure(APIError("the host is asleep")))
    stub.hold("open")
    let model = makeModel()

    model.wake("a")
    take(.text("x"), model)
    stub.release("open")
    await settle { model.held.notices["a"] != nil }

    #expect(model.held.notices["a"]?.contains("the host is asleep") == true)
    #expect(model.actionError == nil)
    #expect(stub.requests("type-held").isEmpty)
  }

  /// The board lists claude as running before sbd types, so the pane has no `wake` in the middle of the hold.
  @Test func aHoldGoesOnWhenTheListShowsClaudeRunning() async throws {
    defer { stub.finish() }
    try stub.answerHeld(HeldText.Reply(outcome: .typed))
    stub.hold("open")
    let model = makeModel()
    take(.text("x"), model)

    model.apply(.success([needsItem("a", state: .waiting)]), followups: nil)
    #expect(model.terminalCapture(for: "a").captures())
    take(.text("y"), model)
    stub.release("open")
    await settle { !stub.requests("type-held").isEmpty }

    #expect(stub.ops == ["open", "type-held"])
    #expect(stub.requests("type-held").first?["text"] == "xy")
  }

  @Test func twoSessionsHoldTheirOwnText() async throws {
    defer { stub.finish() }
    try stub.answerHeld(HeldText.Reply(outcome: .typed))
    let model = makeModel([stoppedSession("a"), stoppedSession("b")])

    take(.text("x"), model, "a")
    take(.text("y"), model, "b")
    await settle { stub.requests("type-held").count == 2 }

    let sent = stub.requests("type-held").map { "\($0["session"]?.string ?? "") \($0["text"]?.string ?? "")" }
    #expect(Set(sent) == ["a x", "b y"])
  }

  // MARK: Failures

  @Test func aFailedOpenSetsTheNoticeAndNotTheErrorBanner() async {
    defer { stub.finish() }
    stub.answer("open", .failure(APIError("the host is asleep")))
    let model = makeModel()

    take(.text("x"), model)
    await settle { model.held.notices["a"] != nil }
    await pastTheRetry()

    #expect(model.held.notices["a"]?.contains("the host is asleep") == true)
    #expect(model.actionError == nil)
    #expect(stub.ops == ["open"])
  }

  @Test func aWakeWithoutAHoldShowsItsErrorInTheBannerAndClearsItAfterASuccess() async {
    defer { stub.finish() }
    stub.answer("open", .failure(APIError("the host is asleep")), .success(.null))
    let model = makeModel()

    model.wake("a")
    await settle { model.actionError != nil }
    #expect(model.actionError == "open: the host is asleep")
    #expect(model.held.notices["a"] == nil)
    await settle { model.waking.isEmpty }
    model.wake("a")
    await settle { model.actionError == nil }

    #expect(model.actionError == nil)
    #expect(stub.ops == ["open", "open"])
  }

  @Test func aRefusalSetsTheNoticeAndIsNotSentAgain() async throws {
    defer { stub.finish() }
    try stub.answerHeld(HeldText.Reply(outcome: .refused, reason: "claude shows a dialog"))
    let model = makeModel()

    take(.text("x"), model)
    await settle { model.held.notices["a"] != nil }
    await pastTheRetry()

    #expect(model.held.notices["a"]?.contains("claude shows a dialog") == true)
    #expect(model.actionError == nil)
    #expect(stub.ops == ["open", "type-held"])
  }

  nonisolated static let failures: [Named<(error: any Error, notice: String)>] = [
    Named("sbd's error", (APIError("tmux went away"), "tmux went away")),
    Named(
      "a connection that broke", (SbdUnreachable(description: "sbd closed the connection"), "may be in the prompt")),
    Named("no answer", (SbdUnanswered(description: "timed out"), "may be in the prompt")),
  ]

  @Test(arguments: failures)
  func nothingIsSentAgainAfterAnError(_ failure: Named<(error: any Error, notice: String)>) async {
    defer { stub.finish() }
    stub.answer("type-held", .failure(failure.value.error))
    let model = makeModel()

    take(.text("x"), model)
    await settle { model.held.notices["a"] != nil }
    await pastTheRetry()

    #expect(model.held.notices["a"]?.contains(failure.value.notice) == true)
    #expect(model.actionError == nil)
    #expect(stub.ops == ["open", "type-held"])
  }

  @Test func keysAreSwallowedAfterADiscardUntilTheUserPauses() async throws {
    defer { stub.finish() }
    try stub.answerHeld(HeldText.Reply(outcome: .refused, reason: "claude shows a dialog"))
    let model = makeModel()
    take(.text("x"), model)
    await settle { model.held.notices["a"] != nil }

    take(.text("y"), model)
    #expect(model.terminalCapture(for: "a").captures())
    await settle { !model.terminalCapture(for: "a").captures() }

    #expect(!model.terminalCapture(for: "a").captures())
    #expect(stub.ops == ["open", "type-held"])
  }

  @Test func aNewHoldRemovesTheNotice() async {
    defer { stub.finish() }
    stub.answer("open", .failure(APIError("the host is asleep")), .success(.null))
    stub.hold("type-held")
    let model = makeModel()
    take(.text("x"), model)
    await settle { model.held.notices["a"] != nil }
    await settle { !model.terminalCapture(for: "a").captures() }

    take(.text("y"), model)

    #expect(model.held.notices["a"] == nil)
    #expect(model.held.inputs["a"]?.text == "y")
  }

  /// The held text can be a password.
  @Test func theActivityLogsErrorRecordHoldsNoText() async throws {
    defer { stub.finish() }
    stub.answer("type-held", .failure(APIError("can't type hunter2")))
    let model = makeModel()
    model.activity.enabled = true
    // A refresh sends the buffer to sbd when the last time is long ago.
    model.activity.lastFlush = Date()

    take(.text("hunter2"), model)
    await settle { model.activity.buffer.contains { $0.kind == "error" } }

    #expect(model.activity.buffer.contains { $0.kind == "error" })
    let logged = String(decoding: try JSONEncoder().encode(model.activity.buffer), as: UTF8.self)
    #expect(!logged.contains("hunter2"))
  }

  /// The reply of a hold that the app gave up on can come during a newer hold. That hold's text is not typed yet.
  @Test(arguments: [HeldText.Outcome.typed, .wait, .refused])
  func aLateReplyDoesNotReachANewHold(_ outcome: HeldText.Outcome) async throws {
    defer { stub.finish() }
    try stub.answerHeld(HeldText.Reply(outcome: outcome, launch: 77, reason: "too late"))
    stub.hold("type-held")
    let model = makeModel()
    take(.text("x"), model)
    await settle { !stub.requests("type-held").isEmpty }
    // The session leaves the list and comes back, which forgets the first hold while its request is in flight.
    model.apply(.success([]), followups: nil)
    model.apply(.success([stoppedSession()]), followups: nil)
    stub.hold("open")
    take(.text("y"), model)

    stub.release("type-held")
    await pause()

    #expect(model.held.inputs["a"]?.text == "y")
    #expect(model.held.inputs["a"]?.isOpening == true)
    #expect(model.held.notices["a"] == nil)
    #expect(!model.terminalCapture(for: "a").keysReachClaude())
    #expect(stub.requests("type-held").count == 1)
  }

  /// A click during a hold still wakes the session, and that `open` can fail.
  @Test func aFailedWakeInTheMiddleOfAHoldShowsInTheBannerAndKeepsTheHold() async throws {
    defer { stub.finish() }
    stub.answer("open", .success(.null), .failure(APIError("the host is asleep")))
    stub.hold("type-held")
    let model = makeModel()
    take(.text("x"), model)
    await settle { !stub.requests("type-held").isEmpty && model.waking.isEmpty }

    model.wake("a")
    await settle { model.actionError != nil }

    #expect(model.actionError == "open: the host is asleep")
    #expect(model.held.inputs["a"]?.text == "x")
    #expect(model.held.notices["a"] == nil)
  }

  @Test func aReplyThatTheAppCantReadCountsAsLost() async {
    defer { stub.finish() }
    stub.answer("type-held", .success("typed"))
    let model = makeModel()

    take(.text("x"), model)
    await settle { model.held.notices["a"] != nil }
    await pastTheRetry()

    #expect(model.held.notices["a"]?.contains("may be in the prompt") == true)
    #expect(stub.requests("type-held").count == 1)
  }

  // MARK: Inserts

  private func operatorChat(live: Bool) -> SessionSummary {
    var s = needsItem("oc", manager: true, state: .waiting)
    s.kind = .operatorChat
    s.triage = nil
    s.live = live
    return s
  }

  @Test func anExampleIsNotInsertedDuringAHold() {
    defer { stub.finish() }
    stub.hold("open")
    let model = makeModel([operatorChat(live: false)])
    take(.text("x"), model, "oc")

    model.insertOperatorExample("What needs me right now?")

    #expect(model.terminalInserts["oc"] == nil)
    #expect(model.held.inputs["oc"]?.text == "x")
  }

  /// The example waits for claude to start when the user types. Its paste must not land in front of the held text.
  @Test func aPendingInsertIsNotOfferedDuringAHold() {
    defer { stub.finish() }
    stub.hold("open")
    let model = makeModel([operatorChat(live: false)])
    model.insertOperatorExample("What needs me right now?")
    #expect(model.terminalInsert(in: operatorChat(live: true)) != nil)

    take(.text("x"), model, "oc")
    model.apply(.success([operatorChat(live: true)]), followups: nil)

    #expect(model.terminalInsert(in: operatorChat(live: true)) == nil)
    #expect(model.terminalInsert(for: "oc") == nil)
  }

  // MARK: A session that goes away

  @Test func theHoldOfARemovedSessionGoesAwayAndSendsNothingMore() async throws {
    defer { stub.finish() }
    try stub.answerHeld(HeldText.Reply(outcome: .wait, launch: 77))
    stub.hold("type-held")
    let model = makeModel()
    take(.text("x"), model)
    await settle { !stub.requests("type-held").isEmpty }

    model.apply(.success([]), followups: nil)
    #expect(model.held.inputs["a"] == nil)
    stub.release("type-held")
    await pastTheRetry()

    #expect(model.held.inputs["a"] == nil)
    #expect(model.held.notices["a"] == nil)
    #expect(stub.requests("type-held").count == 1)
  }

  @Test func theNoticeOfARemovedSessionGoesAway() async {
    defer { stub.finish() }
    stub.answer("open", .failure(APIError("the host is asleep")))
    let model = makeModel()
    take(.text("x"), model)
    await settle { model.held.notices["a"] != nil }

    model.apply(.success([]), followups: nil)

    #expect(model.held.notices["a"] == nil)
  }

  // MARK: After typed

  /// A model whose hold sbd has typed, while its list still says that claude is stopped.
  private func typedModel() async throws -> BoardModel {
    try stub.answerHeld(HeldText.Reply(outcome: .typed))
    let model = makeModel()
    take(.text("x"), model)
    await settle { !stub.requests("type-held").isEmpty && !model.terminalCapture(for: "a").captures() }
    return model
  }

  @Test func afterTypedTheSessionIsProvenLiveAndTheHoldIsOver() async throws {
    defer { stub.finish() }
    let model = try await typedModel()

    #expect(model.terminalCapture(for: "a").keysReachClaude())
    #expect(!model.terminalCapture(for: "a").captures())
    #expect(model.held.notices["a"] == nil)
    #expect(model.actionError == nil)
  }

  /// The view's closure can be older than the mark, so the model itself must start no second hold.
  @Test func aKeyRightAfterTypedStartsNoSecondHold() async throws {
    defer { stub.finish() }
    let model = try await typedModel()

    take(.text("y"), model)
    await pastTheRetry()

    #expect(!model.terminalCapture(for: "a").captures())
    #expect(stub.ops == ["open", "type-held"])
  }

  /// sbd types, claude stops, and the app shows a list from after the stop before it gets the reply. `asked` is when
  /// the app asked for that list, counted from sbd's check of the pane.
  @Test(arguments: [(asked: Int64(-1_000), live: true), (asked: 0, live: true), (asked: 1, live: false)])
  func aTypedReplyProvesNothingAgainstAListAskedAfterSbdsCheck(asked: Int64, live: Bool) async throws {
    defer { stub.finish() }
    let checked = nowMs()
    try stub.answerHeld(HeldText.Reply(outcome: .typed, at: checked))
    stub.hold("type-held")
    let model = makeModel()
    take(.text("x"), model)
    await settle { !stub.requests("type-held").isEmpty }

    model.apply(.success([stoppedSession()]), followups: nil, askedAt: checked + asked)
    stub.release("type-held")
    await settle { !model.terminalCapture(for: "a").captures() }

    try #require(!model.terminalCapture(for: "a").captures())
    #expect(model.terminalCapture(for: "a").keysReachClaude() == live)
  }

  @Test func aListRequestedBeforeTheReplyKeepsTheMark() async throws {
    defer { stub.finish() }
    let model = try await typedModel()

    model.apply(.success([stoppedSession()]), followups: nil, askedAt: nowMs() - 10_000)

    #expect(model.terminalCapture(for: "a").keysReachClaude())
  }

  /// claude can stop again right after sbd typed. The next key must then start a new hold.
  @Test func aListRequestedAfterTheReplyClearsTheMarkAndAKeyHoldsAgain() async throws {
    defer { stub.finish() }
    let model = try await typedModel()

    model.apply(.success([stoppedSession()]), followups: nil, askedAt: nowMs() + 10_000)
    #expect(!model.terminalCapture(for: "a").keysReachClaude())
    stub.hold("open")
    take(.text("y"), model)
    await settle { stub.requests("open").count == 2 }

    #expect(model.terminalCapture(for: "a").captures())
    #expect(stub.requests("open").count == 2)
  }

  /// A pane keeps its `wake` for a moment after the list shows that claude runs.
  @Test func aKeyAfterTheListShowsClaudeRunningStartsNoHold() async throws {
    defer { stub.finish() }
    let model = try await typedModel()
    model.apply(.success([needsItem("a", state: .waiting)]), followups: nil, askedAt: nowMs() + 10_000)

    #expect(model.terminalCapture(for: "a").keysReachClaude())
    take(.text("y"), model)

    #expect(model.held.inputs["a"] == nil)
    #expect(stub.ops == ["open", "type-held"])
  }

  /// What the app's last list says about the session when a `typed` reply for claude 42 arrives with keys after it.
  /// `asked` is when the app asked for that list, counted from sbd's check. sbd's own stop and open put another
  /// program in the same pane, so the keys go to the terminal only when the newer of the two says that claude 42 runs.
  struct Tail: CustomTestStringConvertible, Sendable {
    var testDescription: String
    var asked: Int64 = 1
    var live = true
    var listed: Int? = 42
    var checked: Int? = 42
    var replays: Bool
  }

  @Test(arguments: [
    Tail(testDescription: "an older list says stopped", asked: -1_000, live: false, listed: nil, replays: true),
    Tail(testDescription: "a list of the same time says stopped", asked: 0, live: false, listed: nil, replays: true),
    Tail(testDescription: "a newer list shows the same claude", replays: true),
    Tail(testDescription: "a newer list says stopped", live: false, listed: nil, replays: false),
    Tail(testDescription: "a newer list shows a claude that exits", live: false, replays: false),
    Tail(testDescription: "a newer list shows another claude", listed: 43, replays: false),
    Tail(testDescription: "a newer list shows a claude without a pid", listed: nil, checked: nil, replays: false),
  ])
  func theTailGoesToTheTerminalOnlyWhileTheCheckedClaudeRuns(_ row: Tail) async throws {
    defer { stub.finish() }
    let checked = nowMs()
    try stub.answerHeld(HeldText.Reply(outcome: .typed, launch: 7, at: checked, pid: row.checked))
    stub.hold("type-held")
    let model = makeModel()
    take(.text("x"), model)
    await settle { !stub.requests("type-held").isEmpty }
    take(.text("y"), model)
    var listed = needsItem("a", state: .waiting)
    listed.live = row.live
    listed.claudePid = row.listed

    model.apply(.success([listed]), followups: nil, askedAt: checked + row.asked)
    stub.release("type-held")
    await settle { model.held.notices["a"] != nil }

    // No pane shows the session here, so a replay ends in the notice of a terminal that isn't ready.
    let notice = try #require(model.held.notices["a"])
    #expect(notice.contains("terminal wasn't ready") == row.replays, "\(notice)")
    #expect(notice.contains("the same claude still runs") == !row.replays, "\(notice)")
    #expect(!model.terminalCapture(for: "a").captures())
    #expect(stub.requests("type-held").count == 1)
  }

  /// The replay goes through the pane that shows the session.
  @Test func aTailWithNoPaneToTypeItIsDiscardedWithANotice() async throws {
    defer { stub.finish() }
    try stub.answerHeld(HeldText.Reply(outcome: .typed))
    stub.hold("type-held")
    let model = makeModel()
    take(.text("x"), model)
    await settle { !stub.requests("type-held").isEmpty }
    take(.text("y"), model)

    stub.release("type-held")
    await settle { model.held.notices["a"] != nil }

    #expect(model.held.notices["a"]?.lowercased().contains("discarded") == true)
    #expect(stub.requests("type-held").count == 1)
  }

  // MARK: A dialog before claude's first SessionStart

  /// sbd lists a claude at its trust dialog as not live until it reports its start.
  static func atADialog(pid: Int? = 42, deferred: Bool = false) -> SessionSummary {
    var card = bashCard("ls")
    card.deferred = deferred
    var s = stoppedSession()
    s.claudePid = pid
    s.cards = [card]
    return s
  }

  @Test func theUserCanAnswerADialogThatShowsBeforeTheStart() {
    let model = makeModel([Self.atADialog()])

    #expect(model.terminalCapture(for: "a").keysReachClaude())
  }

  @Test func aDialogOfAClaudeThatIsGoneOrADeferredCardLeavesThePaneStopped() {
    for session in [Self.atADialog(pid: nil), Self.atADialog(deferred: true)] {
      #expect(!makeModel([session]).terminalCapture(for: "a").keysReachClaude())
    }
  }

  @Test func aHoldKeepsItsKeysWhenADialogShows() async {
    defer { stub.finish() }
    stub.hold("open")
    let model = makeModel()
    take(.text("x"), model)

    model.apply(.success([Self.atADialog()]), followups: nil, askedAt: nowMs())
    take(.text("y"), model)

    #expect(model.terminalCapture(for: "a").captures())
    #expect(model.held.inputs["a"]?.text == "xy")
  }
}
