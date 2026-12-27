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
      return try answer?.get() ?? .null
    }
  }
}

func stoppedSession(_ id: String = "a") -> SessionSummary {
  var s = needsItem(id, state: .waiting)
  s.live = false
  s.claudePid = nil
  return s
}

/// A stopped session whose next start waits behind the live cap.
func queuedSession(_ id: String = "a") -> SessionSummary {
  var s = stoppedSession(id)
  s.queued = true
  s.queuedSince = 900
  s.reason = "queued: 1 of 1 live, 2nd in line"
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
    Named("text", (.text("x"), "x")), Named("a paste", (.paste("x\ny"), "x\ny")),
  ]

  /// What sbd answers when it typed a request.
  nonisolated static let typed = HeldText.Reply(outcome: .typed, launch: 7, pane: "%1 42")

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
    #expect(stub.requests("open").first == ["session": "a", "keepsQueue": true])
    stub.release("open")
    await settle { stub.ops.count == 2 }

    #expect(stub.ops == ["open", "type-held"])
    #expect(stub.requests("type-held").first?["session"] == "a")
    #expect(stub.requests("type-held").first?["text"]?.string == start.value.text)
    #expect(stub.requests("type-held").first?["fromQueue"] == nil)
  }

  /// A dead key starts a hold with no text. sbd proves nothing for an empty request, so the app sends none.
  @Test func aDeadKeyOpensTheSessionAndSendsNoText() async throws {
    defer { stub.finish() }
    let model = makeModel()

    take(.text(""), model)
    await settle { stub.ops == ["open"] && model.waking.isEmpty }
    await pastTheRetry()

    #expect(stub.ops == ["open"])
    #expect(model.terminalCapture(for: "a").captures())
  }

  @Test func theSecondRequestCarriesTheLaunchAndTheSameExpiry() async throws {
    defer { stub.finish() }
    try stub.answerHeld(HeldText.Reply(outcome: .wait, launch: 77), Self.typed)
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
    await settle { model.held.kept["a"] != nil }

    #expect(model.held.kept["a"]?.reason.contains("the host is asleep") == true)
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

  // MARK: A queued start

  @Test func aKeyInAQueuedSessionIsHeldAndLeavesTheQueueAlone() async {
    defer { stub.finish() }
    let model = makeModel([queuedSession()])

    take(.text("x"), model)
    await pastTheRetry()

    #expect(model.held.inputs["a"]?.text == "x")
    #expect(model.held.inputs["a"]?.isQueued == true)
    #expect(model.held.timers["a"] == nil)
    #expect(model.held.notices["a"] == nil)
    #expect(stub.ops == [])
  }

  @Test func aQueuedHoldSendsItsTextOnceAListShowsThatTheStartRan() async throws {
    defer { stub.finish() }
    try stub.answerHeld(Self.typed)
    let model = makeModel([queuedSession()])
    take(.text("x"), model)
    model.apply(.success([queuedSession()]), followups: nil)
    await pause()
    #expect(stub.ops == [])

    model.apply(.success([live]), followups: nil)
    await settle { model.held.inputs["a"]?.isSettled == true }

    #expect(stub.ops == ["type-held"])
    let request = try #require(stub.requests("type-held").first)
    #expect(request["text"] == "x")
    #expect(request["fromQueue"] == 900)
    #expect(request["launch"] == nil)
    #expect(model.held.kept["a"] == nil)
  }

  /// The app's list can be older than the queue. sbd's reply then says that the start waits.
  @Test func aQueuedReplyHoldsTheTextUntilAListShowsThatTheStartRan() async throws {
    defer { stub.finish() }
    try stub.answerHeld(HeldText.Reply(outcome: .wait, queued: 900), Self.typed)
    let model = makeModel()
    take(.text("x"), model)
    await settle { model.held.inputs["a"]?.isQueued == true }
    try #require(model.held.inputs["a"]?.isQueued == true)
    #expect(model.held.timers["a"] == nil)

    model.apply(.success([queuedSession()]), followups: nil)
    await pastTheRetry()
    #expect(stub.ops == ["open", "type-held"])
    #expect(model.held.inputs["a"]?.isQueued == true)
    stub.hold("type-held")
    model.apply(.success([live]), followups: nil)
    #expect(model.held.timers["a"] != nil)
    stub.release("type-held")
    await settle { model.held.inputs["a"]?.isSettled == true }

    #expect(stub.ops == ["open", "type-held", "type-held"])
    #expect(stub.requests("type-held").last?["fromQueue"] == 900)
    #expect(stub.requests("type-held").last?["launch"] == nil)
  }

  /// sbd answers `open` with the session's summary, which names the start that the live cap queued.
  @Test func anOpenThatQueuesTheStartHoldsTheTextForThatStart() async throws {
    defer { stub.finish() }
    stub.answer("open", .success(try JSON(encoding: queuedSession())))
    try stub.answerHeld(Self.typed)
    let model = makeModel()

    take(.text("x"), model)
    await settle { model.held.inputs["a"]?.isQueued == true }
    await pastTheRetry()
    #expect(model.held.inputs["a"]?.isQueued == true)
    #expect(model.held.timers["a"] == nil)
    #expect(stub.ops == ["open"])
    model.apply(.success([live]), followups: nil)
    await settle { model.held.inputs["a"]?.isSettled == true }

    #expect(stub.ops == ["open", "type-held"])
    #expect(stub.requests("type-held").first?["fromQueue"] == 900)
    #expect(stub.requests("type-held").first?["launch"] == nil)
  }

  /// A pause can drop the queued start before the app asks sbd to type.
  @Test func aRefusalAfterAnOpenThatQueuedTheStartKeepsTheText() async throws {
    defer { stub.finish() }
    stub.answer("open", .success(try JSON(encoding: queuedSession())))
    try stub.answerHeld(Self.refused)
    let model = makeModel()
    take(.text("x"), model)
    await settle { model.held.inputs["a"]?.isQueued == true }

    model.apply(.success([stoppedSession()]), followups: nil)
    await settle { model.held.kept["a"] != nil }

    #expect(model.held.kept["a"]?.text == "x")
    #expect(model.held.notices["a"] == nil)
    #expect(stub.requests("type-held").first?["fromQueue"] == 900)
  }

  /// What the next list shows of the queue to a hold that waits for the start of `queuedSession`.
  enum NextList: CaseIterable {
    case theSameStart, anotherStart

    var since: Int64 { self == .theSameStart ? 900 : 905 }
  }

  /// sbd refuses the text of a start that another one replaced, so the app asks it at once and names the old start.
  @Test(arguments: NextList.allCases)
  func aListWithAnotherQueuedStartAsksSbdAndKeepsTheRefusedText(_ next: NextList) async throws {
    defer { stub.finish() }
    try stub.answerHeld(
      HeldText.Reply(outcome: .refused, reason: "claude's start is not the one that your text waited for"))
    let model = makeModel([queuedSession()])
    take(.text("x"), model)
    var listed = queuedSession()
    listed.queuedSince = next.since

    model.apply(.success([listed]), followups: nil)
    if next == .theSameStart { await pause() } else { await settle { model.held.kept["a"] != nil } }

    guard next == .anotherStart else {
      #expect(stub.ops == [])
      #expect(model.held.inputs["a"]?.isQueued == true)
      return
    }
    #expect(stub.ops == ["type-held"])
    #expect(stub.requests("type-held").first?["fromQueue"] == 900)
    #expect(model.held.kept["a"]?.text == "x")
    #expect(model.held.kept["a"]?.reason.contains("not the one that your text waited for") == true)
  }

  /// Such a list can show the session before its start queued.
  @Test func aListRequestedBeforeAQueuedReplyDoesNotTakeTheHoldOutOfTheQueue() async throws {
    defer { stub.finish() }
    try stub.answerHeld(HeldText.Reply(outcome: .wait, queued: 900))
    stub.hold("type-held")
    let model = makeModel()
    take(.text("x"), model)
    await settle { !stub.requests("type-held").isEmpty }
    let before = model.beginRefresh()
    stub.release("type-held")
    await settle { model.held.inputs["a"]?.isQueued == true }

    model.apply(.success([stoppedSession()]), followups: nil, began: before)

    #expect(model.held.inputs["a"]?.isQueued == true)
    #expect(stub.requests("type-held").count == 1)
  }

  @Test func aListRequestedBeforeAnOpenThatQueuedTheStartDoesNotTakeTheHoldOutOfTheQueue() async throws {
    defer { stub.finish() }
    stub.answer("open", .success(try JSON(encoding: queuedSession())))
    stub.hold("open")
    let model = makeModel()
    take(.text("x"), model)
    await settle { stub.ops == ["open"] }
    let before = model.beginRefresh()
    stub.release("open")
    await settle { model.held.inputs["a"]?.isQueued == true }

    model.apply(.success([stoppedSession()]), followups: nil, began: before)

    #expect(model.held.inputs["a"]?.isQueued == true)
    #expect(stub.ops == ["open"])
  }

  // MARK: An open that answered before the first key

  /// A model whose `open` of the session answered before any key. A pane click sends one that keeps the queue, and an
  /// example of the Operator chat sends one that goes ahead.
  private func openedModel(keepsQueue: Bool) async throws -> BoardModel {
    stub.answer("open", .success(try JSON(encoding: queuedSession())))
    let model = makeModel()
    model.wake("a", keepsQueue: keepsQueue)
    await settle { stub.ops == ["open"] && model.waking.isEmpty && model.wakingAhead.isEmpty }
    try #require(stub.ops == ["open"] && model.waking.isEmpty && model.wakingAhead.isEmpty)
    return model
  }

  /// The list still shows the session as it was before that `open`, so the first key sends another one.
  @Test(arguments: [true, false], [OpenEnd.queues, .starts, .fails("the session is paused")])
  func textTypedAfterAnOpenAnsweredWaitsOrIsKept(keepsQueue: Bool, _ next: OpenEnd) async throws {
    defer { stub.finish() }
    try stub.answerHeld(Self.refused)
    let model = try await openedModel(keepsQueue: keepsQueue)
    stub.answer("open", try next.answer)

    take(.text("x"), model)
    await settle { model.held.kept["a"] != nil || model.held.inputs["a"]?.isQueued == true }

    if case .queues = next {
      #expect(model.held.inputs["a"]?.isQueued == true)
      #expect(model.held.inputs["a"]?.text == "x")
      model.apply(.success([live]), followups: nil)
      await settle { model.held.kept["a"] != nil }
      #expect(stub.requests("type-held").first?["fromQueue"] == 900)
    }
    #expect(model.held.kept["a"]?.text == "x")
    #expect(model.held.notices["a"] == nil)
  }

  /// An `open` that goes ahead can answer that no start waits while the list still names one. The hold waits for
  /// that start, and the next list makes it ask sbd at once.
  @Test func aHoldAfterAnOpenThatNamedNoStartIsHeldForTheStartThatTheListNames() async throws {
    defer { stub.finish() }
    try stub.answerHeld(Self.refused)
    let model = makeModel([queuedSession()])
    model.wake("a", keepsQueue: false)
    await settle { stub.ops == ["open"] && model.wakingAhead.isEmpty }

    take(.text("x"), model)
    #expect(model.held.inputs["a"]?.isQueued == true)
    model.apply(.success([live]), followups: nil)
    await settle { model.held.kept["a"] != nil }

    #expect(stub.ops == ["open", "type-held"])
    #expect(stub.requests("type-held").first?["fromQueue"] == 900)
    #expect(model.held.kept["a"]?.text == "x")
  }

  // MARK: Two opens in flight

  /// How an `open` ends.
  enum OpenEnd: Sendable {
    case fails(String)
    case queues, starts

    var answer: Result<JSON, any Error> {
      get throws {
        switch self {
        case .fails(let reason): .failure(APIError(reason))
        case .queues: .success(try JSON(encoding: queuedSession()))
        case .starts: .success(.null)
        }
      }
    }
  }

  /// What becomes of a hold that waits for `open`.
  enum Opening: Equatable {
    case kept(String)
    case queued, goesOn
  }

  /// A pane click's `open` and an example's `open` can both be in flight. The hold waits for the last answer.
  @Test(arguments: [
    Named("the first fails, the second queues", ([OpenEnd.fails("asleep"), .queues], Opening.queued, String?.none)),
    Named("the first fails, the second starts claude", ([.fails("asleep"), .starts], .goesOn, nil)),
    Named("both fail", ([.fails("asleep"), .fails("offline")], .kept("offline"), nil)),
    Named("the first queues, the second fails", ([.queues, .fails("offline")], .queued, "open: offline")),
    Named("only one, which fails", ([.fails("asleep")], .kept("asleep"), nil)),
  ])
  func aFailedOpenEndsTheHoldOnlyWhenNoOtherOpenIsInFlight(_ row: Named<([OpenEnd], Opening, String?)>) async throws {
    defer { stub.finish() }
    let (ends, expected, banner) = row.value
    let answers = try ends.map { try $0.answer }
    stub.answer("open", answers[0], answers.last!)
    stub.hold("open")
    stub.hold("type-held")
    let model = makeModel()
    model.wake("a")
    if ends.count == 2 { model.wake("a", keepsQueue: false) }
    take(.text("x"), model)
    try #require(model.held.inputs["a"]?.isOpening == true)

    stub.release("open")
    await settle { model.waking.isEmpty && model.wakingAhead.isEmpty }
    await pause()

    #expect(stub.requests("open").count == ends.count)
    #expect(model.actionError == banner)
    switch expected {
    case .kept(let reason):
      #expect(model.held.kept["a"]?.text == "x")
      #expect(model.held.kept["a"]?.reason.contains(reason) == true)
      #expect(model.held.inputs["a"]?.isQuiet != false)
    case .queued:
      #expect(model.held.inputs["a"]?.isQueued == true)
      #expect(model.held.inputs["a"]?.text == "x")
      #expect(model.held.notices["a"] == nil)
    case .goesOn:
      #expect(model.held.inputs["a"]?.text == "x")
      #expect(model.held.notices["a"] == nil)
      #expect(stub.requests("type-held").count == 1)
    }
  }

  /// A quiet hold without a timer would swallow the pane's keys for good.
  @Test func escInAQueuedHoldDiscardsAndThenFreesThePane() async throws {
    defer { stub.finish() }
    let model = makeModel([queuedSession()])
    take(.text("x"), model)

    take(.cancel, model)

    #expect(model.held.notices["a"] == "Your text was discarded.")
    #expect(model.held.kept["a"] == nil)
    #expect(model.held.timers["a"] != nil)
    try await quietEnds(model)
    #expect(!model.terminalCapture(for: "a").captures())
    #expect(model.held.timers["a"] == nil)
    #expect(stub.ops == [])
  }

  @Test func textTypedAfterEscGoesToTheKeptTextAndNeverToSbd() async throws {
    defer { stub.finish() }
    try stub.answerHeld(Self.typed)
    stub.hold("type-held")
    let model = makeModel()
    take(.text("x"), model)
    await settle { !stub.requests("type-held").isEmpty }

    take(.cancel, model)
    take(.text("y"), model)
    stub.release("type-held")
    await settle { model.held.inputs["a"]?.isQuiet == true }
    take(.text("z"), model)
    await pastTheRetry()

    #expect(model.held.kept["a"]?.text == "yz")
    #expect(model.held.kept["a"]?.failures == 1)
    #expect(model.held.notices["a"] == "The text is already in the prompt.")
    #expect(stub.requests("type-held").map { $0["text"] } == ["x"])
  }

  /// A dropped file that arrives after the discard finds another count and is not pasted, also once the hold ended.
  @Test(arguments: [true, false])
  func onlyTheCancelThatDiscardsCountsADiscard(inFlight: Bool) async throws {
    defer { stub.finish() }
    try stub.answerHeld(Self.typed)
    stub.hold("type-held")
    let model = inFlight ? makeModel() : makeModel([queuedSession()])
    let capture = model.terminalCapture(for: "a")
    let atDrop = capture.discards()
    take(.text("x"), model)
    if inFlight { await settle { !stub.requests("type-held").isEmpty } }
    let hold = try #require(capture.hold())
    #expect(capture.discards() == atDrop)

    take(.cancel, model)
    #expect(capture.discards() == atDrop + 1)
    #expect(capture.hold() == hold)
    #expect(model.held.inputs["a"]?.isCancelling == inFlight)

    take(.text("y"), model)
    take(.cancel, model)
    #expect(capture.discards() == atDrop + 1)

    stub.release("type-held")
    await settle { model.held.inputs["a"]?.isQuiet == true }
    model.handleHeld(.key(.click), "a")
    model.apply(.success(model.allSessions), followups: nil)
    await settle { model.held.inputs["a"] == nil }
    #expect(capture.hold() == nil)
    #expect(capture.discards() == atDrop + 1)
  }

  /// A hold that gives its text up discards nothing, so a file dropped before it still pastes.
  @Test func aRefusedHoldCountsNoDiscard() async throws {
    defer { stub.finish() }
    try stub.answerHeld(Self.refused)
    let model = makeModel()
    let capture = model.terminalCapture(for: "a")

    take(.text("x"), model)
    await settle { model.held.kept["a"] != nil }

    #expect(capture.discards() == 0)
  }

  // MARK: Kept text

  nonisolated static let refused = HeldText.Reply(outcome: .refused, reason: "claude shows a dialog")

  /// A model that kept `text` of a queued session, because sbd refused to type it. The hold is still quiet.
  private func keptModel(_ text: String = "x") async throws -> BoardModel {
    let model = makeModel([queuedSession()])
    take(.text(text), model)
    model.apply(.success([live]), followups: nil)
    await settle { model.held.kept["a"] != nil }
    try #require(model.held.kept["a"] != nil)
    return model
  }

  /// The app asks for a new list when a hold goes quiet, and the hold lasts until it arrives.
  private func quietEnds(_ model: BoardModel) async throws {
    model.apply(.success(model.allSessions), followups: nil)
    await settle { !model.terminalCapture(for: "a").captures() }
    try #require(!model.terminalCapture(for: "a").captures())
  }

  @Test func aRefusalKeepsTheTextOfAQueuedStartWithItsReason() async throws {
    defer { stub.finish() }
    try stub.answerHeld(Self.refused)

    let model = try await keptModel()
    await pastTheRetry()

    let kept = try #require(model.held.kept["a"])
    #expect(kept.text == "x")
    #expect(kept.reason.hasPrefix("sbd didn't type your text:"))
    #expect(kept.reason.contains("claude shows a dialog"))
    #expect(model.held.notices["a"] == nil)
    #expect(model.actionError == nil)
    #expect(stub.ops == ["type-held"])
  }

  @Test func keptTextSurvivesTheNextKeyANewHoldAndItsNotice() async throws {
    defer { stub.finish() }
    try stub.answerHeld(Self.refused)
    let model = try await keptModel()
    take(.delete, model)
    take(.other, model)
    try await quietEnds(model)
    model.apply(.success([queuedSession()]), followups: nil)
    let kept = model.held.kept["a"]

    take(.text("z"), model)
    #expect(model.held.inputs["a"]?.text == "z")
    #expect(model.held.kept["a"] == kept)
    take(.cancel, model)
    #expect(model.held.notices["a"] != nil)
    #expect(model.held.kept["a"] == kept)
    model.held.notices["a"] = nil

    #expect(kept?.text == "x")
    #expect(model.held.kept["a"] == kept)
  }

  @Test func textTypedInQuietGoesOnFromTheKeptTextWithoutASeparator() async throws {
    defer { stub.finish() }
    try stub.answerHeld(Self.refused)
    let model = try await keptModel()

    take(.text("y"), model)
    take(.paste("z"), model)

    #expect(model.held.kept["a"]?.text == "xyz")
    #expect(model.held.kept["a"]?.failures == 1)
    #expect(model.held.notices["a"] == nil)
    #expect(stub.requests("type-held").count == 1)
  }

  @Test func aSecondFailureGoesOnANewLineAndItsReasonShows() async throws {
    defer { stub.finish() }
    try stub.answerHeld(Self.refused, HeldText.Reply(outcome: .refused, reason: "claude is working"))
    let model = try await keptModel()
    try await quietEnds(model)
    model.apply(.success([queuedSession()]), followups: nil)
    take(.text("z"), model)

    model.apply(.success([live]), followups: nil)
    await settle { stub.requests("type-held").count == 2 && model.held.inputs["a"]?.isQuiet == true }

    #expect(model.held.kept["a"]?.text == "x\nz")
    #expect(model.held.kept["a"]?.failures == 2)
    #expect(model.held.kept["a"]?.reason.contains("claude is working") == true)
    #expect(model.held.kept["a"]?.reason.contains("claude shows a dialog") == false)
  }

  /// Text typed at a dialog is new text, so it starts a line after what an earlier hold kept.
  @Test func textTypedAtADialogStartsANewLineAfterEarlierKeptText() async throws {
    defer { stub.finish() }
    try stub.answerHeld(Self.typed)
    let model = makeModel([queuedSession()])
    model.held.kept["a"] = KeptText(text: "old", reason: "claude is working")
    take(.text("x"), model)
    model.apply(.success([live]), followups: nil)
    await settle { model.held.inputs["a"]?.isSettled == true }
    model.apply(.success([Self.atADialog()]), followups: nil)
    try #require(model.held.inputs["a"]?.isQuiet == true)

    take(.text("y"), model)
    take(.text("z"), model)

    #expect(model.held.kept["a"]?.text == "old\nyz")
  }

  /// The app forgets the text only with the session or by Dismiss. Here nothing but kept text is left.
  @Test func theKeptTextOfARemovedSessionGoesAwayAndAnothersStays() {
    defer { stub.finish() }
    let model = makeModel([stoppedSession("a"), stoppedSession("b")])
    let kept = KeptText(text: "x", reason: "claude is working")
    model.held.kept = ["a": kept, "b": kept]
    model.apply(.success([stoppedSession("a"), stoppedSession("b")]), followups: nil)
    #expect(model.held.kept == ["a": kept, "b": kept])

    model.apply(.success([stoppedSession("b")]), followups: nil)

    #expect(model.held.kept == ["b": kept])
  }

  /// Kept text can be a password, as held text can.
  @Test func theActivityLogHoldsNoKeptText() async throws {
    defer { stub.finish() }
    stub.answer("type-held", .failure(APIError("tmux went away")))
    let model = makeModel([queuedSession()])
    model.activity.enabled = true
    // A refresh sends the buffer to sbd when the last time is long ago.
    model.activity.lastFlush = Date()
    take(.text("hunter2"), model)

    model.apply(.success([live]), followups: nil)
    await settle { model.held.kept["a"] != nil }

    #expect(model.held.kept["a"]?.text == "hunter2")
    #expect(model.held.kept["a"]?.reason.contains("hunter2") == false)
    let logged = String(decoding: try JSONEncoder().encode(model.activity.buffer), as: UTF8.self)
    #expect(!logged.contains("hunter2"))
  }

  // MARK: Failures

  @Test func aFailedOpenKeepsTheTextAndSetsNoErrorBanner() async {
    defer { stub.finish() }
    stub.answer("open", .failure(APIError("the host is asleep")))
    let model = makeModel()

    take(.text("x"), model)
    await settle { model.held.kept["a"] != nil }
    await pastTheRetry()

    #expect(model.held.kept["a"]?.reason.contains("the host is asleep") == true)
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

  @Test func aRefusalKeepsTheTextAndIsNotSentAgain() async throws {
    defer { stub.finish() }
    try stub.answerHeld(HeldText.Reply(outcome: .refused, reason: "claude shows a dialog"))
    let model = makeModel()

    take(.text("x"), model)
    await settle { model.held.kept["a"] != nil }
    await pastTheRetry()

    #expect(model.held.kept["a"]?.reason.contains("claude shows a dialog") == true)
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
    await settle { model.held.kept["a"] != nil }
    await pastTheRetry()

    #expect(model.held.kept["a"]?.reason.contains(failure.value.notice) == true)
    #expect(model.actionError == nil)
    #expect(stub.ops == ["open", "type-held"])
  }

  @Test func keysAfterARefusalGoToTheKeptTextUntilTheUserPauses() async throws {
    defer { stub.finish() }
    try stub.answerHeld(HeldText.Reply(outcome: .refused, reason: "claude shows a dialog"))
    let model = makeModel()
    take(.text("x"), model)
    await settle { model.held.kept["a"] != nil }

    take(.text("y"), model)
    #expect(model.terminalCapture(for: "a").captures())
    try await quietEnds(model)

    #expect(!model.terminalCapture(for: "a").captures())
    #expect(model.held.kept["a"]?.text == "xy")
    #expect(stub.ops == ["open", "type-held"])
  }

  /// The card can lie over the dialog that made sbd refuse the text, and the user's next key answers that dialog.
  @Test func theKeyAfterADismissGoesToTheDialog() async throws {
    defer { stub.finish() }
    try stub.answerHeld(HeldText.Reply(outcome: .refused, reason: "claude shows a dialog"))
    stub.hold("type-held")
    let model = makeModel()
    take(.text("x"), model)
    await settle { stub.ops.count == 2 }
    let before = model.held.refreshes
    stub.release("type-held")
    await settle { model.held.kept["a"] != nil }
    #expect(model.held.refreshes > before, "the app must learn of the dialog before the next key")
    try #require(model.held.inputs["a"]?.isQuiet == true)
    var dialog = stoppedSession()
    dialog.live = true
    model.apply(.success([dialog]), followups: nil)
    #expect(model.terminalCapture(for: "a").captures())

    model.dismissKeptText("a")

    #expect(model.held.kept["a"] == nil)
    #expect(!model.terminalCapture(for: "a").captures())
    #expect(model.terminalCapture(for: "a").keysReachClaude())
  }

  @Test func dismissingTheNoticeOfADiscardFreesTheKeys() throws {
    defer { stub.finish() }
    stub.hold("open")
    let model = makeModel()
    take(.text("x"), model)
    take(.cancel, model)
    try #require(model.held.notices["a"] != nil && model.held.inputs["a"]?.isQuiet == true)

    model.dismissHeldNotice("a")
    #expect(model.terminalCapture(for: "a").captures())
    model.apply(.success([stoppedSession()]), followups: nil)

    #expect(model.held.notices["a"] == nil)
    #expect(!model.terminalCapture(for: "a").captures())
  }

  /// The card can show the text of an earlier hold while a new one still has text to type.
  @Test(arguments: [true, false])
  func aDismissLeavesTheTextOfANewHoldAlone(queued: Bool) {
    defer { stub.finish() }
    stub.hold("open")
    let model = makeModel([queued ? queuedSession() : stoppedSession()])
    model.held.kept["a"] = KeptText(text: "old", reason: "claude is working")
    take(.text("new"), model)

    model.dismissKeptText("a")
    model.dismissHeldNotice("a")

    #expect(model.held.kept["a"] == nil)
    #expect(model.held.inputs["a"]?.text == "new")
  }

  @Test func aNewHoldRemovesTheNotice() async throws {
    defer { stub.finish() }
    stub.hold("open")
    let model = makeModel()
    take(.text("x"), model)
    take(.cancel, model)
    try #require(model.held.notices["a"] != nil)
    try await quietEnds(model)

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
    await settle { model.held.kept["a"] != nil }
    await pastTheRetry()

    #expect(model.held.kept["a"]?.reason.contains("may be in the prompt") == true)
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

  @Test func theNoticeOfARemovedSessionGoesAway() throws {
    defer { stub.finish() }
    stub.hold("open")
    let model = makeModel()
    take(.text("x"), model)
    take(.cancel, model)
    try #require(model.held.notices["a"] != nil)

    model.apply(.success([]), followups: nil)

    #expect(model.held.notices["a"] == nil)
  }

  // MARK: After typed

  private var live: SessionSummary { needsItem("a", state: .waiting) }

  /// A model whose hold sbd has typed, while its list still says that claude is stopped.
  private func typedModel() async throws -> BoardModel {
    try stub.answerHeld(Self.typed)
    let model = makeModel()
    take(.text("x"), model)
    await settle { model.held.inputs["a"]?.isSettled == true }
    try #require(model.held.inputs["a"]?.isSettled == true)
    return model
  }

  /// The list can be older than the reply, so it proves nothing yet about who reads the keys.
  @Test func afterTypedTheHoldStillTakesTheKeys() async throws {
    defer { stub.finish() }
    let model = try await typedModel()

    #expect(model.terminalCapture(for: "a").captures())
    #expect(!model.terminalCapture(for: "a").keysReachClaude())
    #expect(model.held.notices["a"] == nil)
    #expect(model.actionError == nil)
  }

  /// The app never types held keys itself. The keys after a reply go to sbd, which names the
  /// pane and the launch that got the first part.
  nonisolated static let laterKeys: [Named<(HeldInput.Key, [String: JSON])>] = [
    Named("text", (.text("y"), ["text": "y"])),
    Named("a paste", (.paste("y\nz"), ["text": "y\nz"])),
    Named("Shift+Return", (.newline, ["text": "\n"])),
    Named("Delete", (.delete, ["deletes": 1])),
  ]

  @Test(arguments: laterKeys)
  func aKeyAfterTypedGoesThroughSbd(_ row: Named<(HeldInput.Key, [String: JSON])>) async throws {
    defer { stub.finish() }
    let model = try await typedModel()
    let before = Int(nowMs())

    take(row.value.0, model)
    await settle { stub.requests("type-held").count == 2 }

    var request = try #require(stub.requests("type-held").last)
    let expires = try #require(request.removeValue(forKey: "expires")?.int)
    #expect(request == row.value.1.merging(["session": "a", "launch": 7, "pane": "%1 42"]) { $1 })
    #expect((before + 30_000...Int(nowMs()) + 30_000).contains(expires))
    #expect(stub.requests("open").count == 1)
    #expect(model.terminalCapture(for: "a").captures())
  }

  /// What a list shows of the session.
  enum Listed: CaseIterable {
    case running, stopped, dialog

    @MainActor var session: SessionSummary {
      switch self {
      case .running: needsItem("a", state: .waiting)
      case .stopped: stoppedSession()
      case .dialog: BoardModelHeldInputTests.atADialog()
      }
    }
  }

  /// sbd can type, and claude can stop or show a dialog, after sbd
  /// answered a list that reaches the app after the reply. Only a list that the app asked for after the reply says
  /// who reads the keys now. The count has no ties as a time in ms has.
  @Test(arguments: Listed.allCases)
  func aListRequestedBeforeTheReplyDoesNotEndTheHold(_ listed: Listed) async throws {
    defer { stub.finish() }
    try stub.answerHeld(Self.typed)
    stub.hold("type-held")
    let model = makeModel()
    take(.text("x"), model)
    await settle { !stub.requests("type-held").isEmpty }
    let before = model.beginRefresh()
    stub.release("type-held")
    await settle { model.held.inputs["a"]?.isSettled == true }

    var older = listed.session
    older.launch = 6
    model.apply(.success([older]), followups: nil, began: before)

    #expect(model.held.inputs["a"]?.isSettled == true)
    #expect(model.held.kept["a"] == nil)
    #expect(model.held.notices["a"] == nil)
    take(.text("y"), model)
    await settle { stub.requests("type-held").count == 2 }
    #expect(stub.requests("type-held").last?["pane"] == "%1 42")
  }

  /// The model's own refresh must give each list the number of its request. A list that the app asked for before
  /// the reply arrives after it here, and only the list that the hold asked for ends the hold.
  @Test func aRefreshThatBeganBeforeTheReplyDoesNotEndTheHold() async throws {
    defer { stub.finish() }
    try stub.answerHeld(Self.typed)
    stub.hold("type-held")
    let model = makeModel()
    let reads = DispatchSemaphore(value: 0)
    let list = [live]
    model.readSessions = {
      reads.wait()
      return list
    }
    defer { for _ in 0..<8 { reads.signal() } }
    let before = model.held.refreshes
    take(.text("x"), model)
    await settle { !stub.requests("type-held").isEmpty }
    model.refresh()
    stub.release("type-held")
    await settle { model.held.inputs["a"]?.isSettled == true }
    let asked = model.held.refreshes - before
    try #require(asked >= 2)

    for _ in 1..<asked { reads.signal() }
    await settle { model.allSessions.first?.live == true }
    try #require(model.allSessions.first?.live == true, "no list arrived")
    await TerminalDropTests.drainMainQueue()

    #expect(model.held.inputs["a"]?.isSettled == true)
    reads.signal()
    await settle { model.held.inputs["a"] == nil }
    #expect(!model.terminalCapture(for: "a").captures())
  }

  // MARK: The hint for a key that did nothing

  /// The hint lies over the text that the hold shows, so it goes away once the hold has something to type again or
  /// ends. `stays` says whether the key leaves the hint.
  @Test(arguments: [
    Named("text", (HeldInput.Key.text("y"), false)), Named("a paste", (.paste("y"), false)),
    Named("Delete", (.delete, false)), Named("Return again", (.other, true)), Named("a dead key", (.text(""), true)),
  ])
  func theHintGoesAwayOnceTheHoldHasTextToType(_ row: Named<(HeldInput.Key, Bool)>) async throws {
    defer { stub.finish() }
    let model = try await typedModel()
    take(.other, model)
    try #require(model.held.notices["a"] == HeldInput.keyDidNothing)
    stub.hold("type-held")

    let (key, stays) = row.value
    take(key, model)

    #expect(model.held.notices["a"] == (stays ? HeldInput.keyDidNothing : nil))
    let input = try #require(model.held.inputs["a"])
    #expect(HeldInputOverlay.shows(input) == !stays)
  }

  @Test func theHintGoesAwayWhenTheHoldEnds() async throws {
    defer { stub.finish() }
    let model = try await typedModel()
    take(.other, model)
    try #require(model.held.notices["a"] == HeldInput.keyDidNothing)

    model.apply(.success([live]), followups: nil)

    #expect(model.held.inputs["a"] == nil)
    #expect(model.held.notices["a"] == nil)
  }

  @Test func aListRequestedAfterTheReplyThatShowsClaudeRunningEndsTheHold() async throws {
    defer { stub.finish() }
    let model = try await typedModel()
    var same = live
    same.launch = 7

    model.apply(.success([same]), followups: nil)

    #expect(!model.terminalCapture(for: "a").captures())
    #expect(model.terminalCapture(for: "a").keysReachClaude())
    #expect(model.held.kept["a"] == nil)
    #expect(model.held.notices["a"] == nil)
    #expect(stub.ops == ["open", "type-held"])
  }

  /// claude can stop again right after sbd typed. The next key must then start a new hold.
  @Test func aListRequestedAfterTheReplyThatShowsClaudeStoppedKeepsTheText() async throws {
    defer { stub.finish() }
    let model = try await typedModel()

    model.apply(.success([stoppedSession()]), followups: nil)
    #expect(!model.terminalCapture(for: "a").captures())
    #expect(model.held.kept["a"]?.reason.contains("may be lost") == true)
    stub.hold("open")
    take(.text("y"), model)
    await settle { stub.requests("open").count == 2 }

    #expect(model.terminalCapture(for: "a").captures())
    #expect(model.held.inputs["a"]?.isOpening == true)
    #expect(stub.requests("open").count == 2)
  }

  /// claude can start again right after sbd typed into launch 7, and the new prompt is then empty.
  @Test(arguments: Listed.allCases)
  func aListRequestedAfterTheReplyThatNamesAnotherLaunchKeepsTheText(_ listed: Listed) async throws {
    defer { stub.finish() }
    let model = try await typedModel()
    var restarted = listed.session
    restarted.launch = 8

    model.apply(.success([restarted]), followups: nil)

    let kept = try #require(model.held.kept["a"])
    #expect(kept.text == "x")
    #expect(kept.reason.contains("started again"))
    #expect(model.terminalCapture(for: "a").captures() == (listed == .dialog))
    #expect(model.held.notices["a"] == nil)
    #expect(stub.requests("type-held").count == 1)
  }

  /// The card is one text, so what the user types at the new claude's dialog starts no new line.
  @Test func textTypedAtTheDialogOfAnotherLaunchJoinsTheKeptText() async throws {
    defer { stub.finish() }
    let model = try await typedModel()
    var restarted = Self.atADialog()
    restarted.launch = 8
    model.apply(.success([restarted]), followups: nil)

    take(.text("y"), model)

    #expect(model.held.kept["a"]?.text == "xy")
    #expect(model.held.kept["a"]?.failures == 1)
    #expect(stub.requests("type-held").count == 1)
  }

  /// The keys that the user still types must not answer the dialog, through sbd or the terminal.
  @Test func aListRequestedAfterTheReplyThatShowsADialogSwallowsTheKeysUntilTheUserPauses() async throws {
    defer { stub.finish() }
    let model = try await typedModel()

    model.apply(.success([Self.atADialog()]), followups: nil)
    take(.text("y"), model)

    #expect(model.terminalCapture(for: "a").captures())
    #expect(model.held.inputs["a"]?.isQuiet == true)
    #expect(model.held.notices["a"] == nil)
    try await quietEnds(model)
    #expect(!model.terminalCapture(for: "a").captures())
    #expect(model.terminalCapture(for: "a").keysReachClaude())
    #expect(stub.ops == ["open", "type-held"])
  }

  /// A pane keeps its `wake` for a moment after the list shows that claude runs.
  @Test func aKeyAfterTheListShowsClaudeRunningStartsNoHold() async throws {
    defer { stub.finish() }
    let model = try await typedModel()
    model.apply(.success([live]), followups: nil)

    #expect(model.terminalCapture(for: "a").keysReachClaude())
    #expect(!model.terminalCapture(for: "a").captures())
  }

  /// A request for the rest can be in flight when the list arrives. Its reply is newer than that list.
  @Test func aListThatArrivesDuringTheNextRequestDoesNotEndTheHold() async throws {
    defer { stub.finish() }
    let model = try await typedModel()
    stub.hold("type-held")
    take(.text("y"), model)
    await settle { stub.requests("type-held").count == 2 }
    let during = model.beginRefresh()

    model.apply(.success([live]), followups: nil, began: during)
    stub.release("type-held")
    await settle { model.held.inputs["a"]?.isSettled == true }
    model.apply(.success([live]), followups: nil, began: during)

    #expect(model.held.inputs["a"]?.isSettled == true)
    model.apply(.success([live]), followups: nil)
    #expect(!model.terminalCapture(for: "a").captures())
  }

  /// The hold of a dead key that typed nothing ends when the list shows who reads the keys.
  @Test(arguments: Listed.allCases)
  func aHoldWithNoTextEndsByWhatTheListShows(_ listed: Listed) async throws {
    defer { stub.finish() }
    let model = makeModel()
    take(.text(""), model)

    model.apply(.success([listed.session]), followups: nil)

    let input = model.held.inputs["a"]
    switch listed {
    case .running: #expect(input == nil)
    case .stopped: #expect(input?.isQuiet == false)
    case .dialog: #expect(input?.isQuiet == true)
    }
    #expect(model.held.notices["a"] == nil)
    #expect(stub.requests("type-held").isEmpty)
  }

  /// A refusal leaves the hold quiet, so a Return right after it reaches nothing.
  @Test func aRefusedRequestForTheRestLeavesTheHoldQuiet() async throws {
    defer { stub.finish() }
    try stub.answerHeld(Self.typed, HeldText.Reply(outcome: .refused, reason: "claude shows a dialog"))
    let model = makeModel()
    take(.text("x"), model)
    await settle { model.held.inputs["a"]?.isSettled == true }

    take(.text("b"), model)
    await settle { model.held.kept["a"] != nil }
    take(.other, model)

    #expect(model.held.inputs["a"]?.isQuiet == true)
    #expect(model.held.kept["a"]?.reason.contains("claude shows a dialog") == true)
    #expect(model.held.kept["a"]?.reason.contains("may already hold some of it") == true)
    #expect(stub.requests("type-held").count == 2)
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

    model.apply(.success([Self.atADialog()]), followups: nil)
    take(.text("y"), model)

    #expect(model.terminalCapture(for: "a").captures())
    #expect(model.held.inputs["a"]?.text == "xy")
  }
}
