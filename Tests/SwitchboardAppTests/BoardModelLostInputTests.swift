import AppKit
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// claude crashed, and the user typed into its pane before a list showed the exit. The pane dropped those keys, so the
/// app puts them on the card of kept text (#1144).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct BoardModelLostInputTests {
  let stub = TypeHeldStub()

  // MARK: Fixtures

  /// The same id for the same number, so a list without an `end` of its own gets one end for each bound.
  private func endId(_ number: Int64) -> UUID? {
    UUID(uuidString: String(format: "00000000-0000-0000-0000-%012llx", number))
  }

  /// A session as a list shows it while its claude runs.
  private func running(_ id: String = "a", launch: Int64 = 1, lostSince: Int64? = nil, end: Int64? = nil)
    -> SessionSummary
  {
    var s = needsItem(id, state: .waiting)
    s.launch = launch
    s.keysLostSince = lostSince
    s.keysLostEnd = (end ?? lostSince).flatMap(endId)
    return s
  }

  /// A session as a list shows it once sbd recorded the exit of its claude.
  private func ended(_ id: String = "a", launch: Int64 = 1, lostSince: Int64?, end: Int64? = nil) -> SessionSummary {
    var s = stoppedSession(id)
    s.launch = launch
    s.keysLostSince = lostSince
    s.keysLostEnd = (end ?? lostSince).flatMap(endId)
    return s
  }

  private func makeModel(_ list: [SessionSummary]) -> BoardModel {
    let model = appliedModel(list)
    model.send = stub.send
    return model
  }

  private func type(_ keys: HeldInput.Key..., in model: BoardModel, _ id: String = "a") {
    for key in keys { model.terminalCapture(for: id).passed(key) }
  }

  private func list(_ sessions: SessionSummary..., in model: BoardModel) {
    model.apply(.success(sessions), followups: nil)
  }

  /// A time after every key so far and at or before every later one.
  private func nextMoment() async throws -> Int64 {
    try await Task.sleep(for: .milliseconds(5))
    return nowMs()
  }

  /// What the tail of the session still holds.
  private func tail(_ model: BoardModel, _ id: String = "a") -> String? { model.held.tails[id]?.text(since: 0) }

  // MARK: Recovery

  @Test func textTypedAfterACrashAndBeforeTheListIsOnTheCardOnce() {
    let model = makeModel([running()])
    let crash = nowMs()
    type(.text("fix the "), .paste("bug"), .newline, .text("nox"), .delete, .text("w"), in: model)
    #expect(model.held.kept["a"] == nil)

    list(ended(lostSince: crash), in: model)

    let kept = model.held.kept["a"]
    #expect(kept?.text == "fix the bug\nnow")
    #expect(kept?.failures == 1)
    #expect(
      kept?.reason
        == "claude stopped while you typed, so this text may be lost. claude may have read some of it, so check before "
        + "you paste.")
  }

  /// A crash and a relaunch can fit between two lists.
  @Test func textTypedAfterACrashIsOnTheCardWhenTheNextListShowsTheNewClaude() {
    let model = makeModel([running(launch: 1)])
    let crash = nowMs()
    type(.text("hello"), in: model)

    list(running(launch: crash + 1, lostSince: crash), in: model)

    #expect(model.held.kept["a"]?.text == "hello")
    #expect(model.held.kept["a"]?.failures == 1)
  }

  @Test func recoveredTextStartsNoClaudeAndNoHold() async {
    defer { stub.finish() }
    let model = makeModel([running()])
    let crash = nowMs()
    type(.text("hello"), in: model)

    list(ended(lostSince: crash), in: model)
    await pause()

    #expect(model.held.inputs["a"] == nil)
    #expect(stub.ops == [])
  }

  @Test func textTypedWellBeforeTheCrashIsNotOnTheCard() async throws {
    let model = makeModel([running()])
    type(.text("old "), in: model)
    let crash = try await nextMoment()
    type(.text("new"), in: model)

    list(ended(lostSince: crash), in: model)

    #expect(model.held.kept["a"]?.text == "new")
  }

  /// claude outlived the text, so it got all of it.
  @Test(arguments: ["/exit", "fix the bug"])
  func textAndReturnBeforeTheBoundGiveNoCard(_ text: String) async throws {
    let model = makeModel([running()])
    type(.text(text), .newline, in: model)
    let end = try await nextMoment()

    list(ended(lostSince: end), in: model)

    #expect(model.held.kept["a"] == nil)
  }

  @Test func blankTextGivesNoCard() {
    let model = makeModel([running()])
    let crash = nowMs()
    type(.newline, .text(" "), in: model)

    list(ended(lostSince: crash), in: model)

    #expect(model.held.kept["a"] == nil)
  }

  // MARK: One card for each exit

  /// claude can look live again after it died, so the user types into the dead pane twice.
  @Test func aLaterExitWithTheSameBoundAddsWhatTheUserTypedSince() {
    let model = makeModel([running()])
    let crash = nowMs()
    type(.text("one"), in: model)
    list(running(lostSince: crash, end: 1), in: model)
    type(.text("two"), in: model)

    list(ended(lostSince: crash, end: 3), in: model)

    #expect(model.held.kept["a"]?.text == "one\ntwo")
    #expect(tail(model) == nil)
  }

  @Test func theSameListAndALaterOneWithTheSameBoundAddNothing() {
    let model = makeModel([running()])
    let crash = nowMs()
    type(.text("hello"), in: model)
    let stopped = ended(lostSince: crash)
    list(stopped, in: model)
    let kept = model.held.kept["a"]

    list(stopped, in: model)
    var later = stopped
    later.reason = "something else"
    list(later, in: model)

    #expect(kept?.text == "hello")
    #expect(model.held.kept["a"] == kept)
  }

  @Test func aDismissedCardStaysAway() {
    let model = makeModel([running()])
    let crash = nowMs()
    type(.text("hello"), in: model)
    list(ended(lostSince: crash), in: model)
    #expect(model.held.kept["a"] != nil)

    model.dismissKeptText("a")
    list(ended(lostSince: crash), in: model)
    list(running(launch: 2, lostSince: crash), in: model)

    #expect(model.held.kept["a"] == nil)
  }

  @Test func anOldBoundRecoversNoTextTypedToTheNewClaude() {
    let crash = nowMs()
    let model = makeModel([running(launch: 2, lostSince: crash)])
    type(.text("hello"), in: model)

    list(running(launch: 2, lostSince: crash), in: model)
    var changed = running(launch: 2, lostSince: crash)
    changed.reason = "something else"
    list(changed, in: model)

    #expect(model.held.kept["a"] == nil)
    #expect(tail(model) == "hello")
  }

  @Test func aSecondCrashAddsItsTextToTheCard() async throws {
    let model = makeModel([running()])
    let first = nowMs()
    type(.text("one"), in: model)
    list(running(launch: 2, lostSince: first), in: model)
    let second = try await nextMoment()
    type(.text("two"), in: model)

    list(ended(launch: 2, lostSince: second), in: model)

    #expect(model.held.kept["a"]?.text == "one\ntwo")
    #expect(model.held.kept["a"]?.failures == 2)
  }

  // MARK: Lists that show no new exit

  @Test func aListWithoutABoundGivesNoCardAndKeepsTheTailForTheNextList() {
    let model = makeModel([running()])
    let crash = nowMs()
    type(.text("hello"), in: model)

    list(ended(lostSince: nil), in: model)
    #expect(model.held.kept["a"] == nil)
    #expect(tail(model) == "hello")
    list(ended(lostSince: crash), in: model)

    #expect(model.held.kept["a"]?.text == "hello")
  }

  /// A refresh, and whether its entry is older than a tail keeps.
  struct Refresh: Sendable, CustomTestStringConvertible {
    var fails: Bool
    var old: Bool
    var kept: Bool

    var testDescription: String { "\(fails ? "a failed" : "a") refresh, \(old ? "old" : "new") text" }
  }

  /// The text can be a secret. While sbd doesn't answer, no list arrives, and no key comes for a session that the user
  /// left.
  @Test(arguments: [
    Refresh(fails: false, old: false, kept: true), Refresh(fails: false, old: true, kept: false),
    Refresh(fails: true, old: false, kept: true), Refresh(fails: true, old: true, kept: false),
  ])
  func eachRefreshForgetsTextOlderThanTheTailKeeps(_ refresh: Refresh) {
    let model = makeModel([running(), running("b")])
    var typed = TypedTail()
    typed.append(.text("secret"), now: nowMs() - (refresh.old ? TypedTail.keepsMs + 1_000 : 1_000))
    model.held.tails["a"] = typed
    type(.text("later"), in: model, "b")

    if refresh.fails {
      model.apply(.failure(APIError("sbd doesn't answer")), followups: nil)
    } else {
      list(running(), running("b"), in: model)
    }

    #expect(tail(model) == (refresh.kept ? "secret" : nil))
    #expect((model.held.tails["a"] != nil) == refresh.kept)
    #expect(tail(model, "b") == "later")
  }

  /// A restart of sbd forgets the bound of an earlier exit.
  @Test func aBoundThatGoesAwayGivesNoCard() {
    let model = makeModel([running(lostSince: 5)])
    type(.text("hello"), in: model)

    list(running(lostSince: nil), in: model)

    #expect(model.held.kept["a"] == nil)
    #expect(tail(model) == "hello")
  }

  /// The SessionEnd of `/clear` ends `live` for a moment, and claude keeps running.
  @Test(arguments: [nil, 5] as [Int64?])
  func aSessionThatStopsBeingLiveWithoutANewBoundGivesNoCard(_ bound: Int64?) {
    let model = makeModel([running(lostSince: bound)])
    type(.text("/clear"), .newline, in: model)

    list(ended(lostSince: bound), in: model)
    list(running(lostSince: bound), in: model)

    #expect(model.held.kept["a"] == nil)
  }

  // MARK: Beside a hold

  /// A list can show the session as stopped before sbd names the bound, and the next key then starts a hold.
  @Test func anExitDuringAHoldPutsTheTailOnTheCardAndTheHoldsTextFollowsWhenItFails() async throws {
    defer { stub.finish() }
    stub.answer("open", .failure(APIError("the host is asleep")))
    stub.hold("open")
    let model = makeModel([running()])
    let crash = nowMs()
    type(.text("one"), in: model)
    list(ended(lostSince: nil), in: model)
    model.terminalCapture(for: "a").take(.text("two"))

    list(ended(lostSince: crash), in: model)

    #expect(model.held.kept["a"]?.text == "one")
    #expect(model.held.inputs["a"]?.text == "two")
    #expect(model.terminalCapture(for: "a").captures())

    stub.release("open")
    await settle { model.held.kept["a"]?.failures == 2 }
    #expect(model.held.kept["a"]?.text == "one\ntwo")
    #expect(model.held.kept["a"]?.reason.contains("the host is asleep") == true)
  }

  /// `showsStopped` sends the next key to a hold, in the same step that recovers the text.
  @Test func theKeyAfterTheListStartsAHoldAndIsNotAlsoInTheTail() {
    defer { stub.finish() }
    stub.hold("open")
    let model = makeModel([running()])
    let crash = nowMs()
    type(.text("one"), in: model)
    #expect(!model.terminalCapture(for: "a").showsStopped())

    list(ended(lostSince: crash), in: model)
    #expect(model.terminalCapture(for: "a").showsStopped())
    #expect(!model.terminalCapture(for: "a").keysReachClaude())
    model.terminalCapture(for: "a").take(.text("two"))

    #expect(model.held.inputs["a"]?.text == "two")
    #expect(model.held.kept["a"]?.text == "one")
    #expect(tail(model) == nil)
  }

  // MARK: Which session

  @Test func onlyTheSessionThatCrashedGetsACardAlsoWhenTheUserLooksAtAnother() {
    let model = makeModel([running("a"), running("b")])
    let crash = nowMs()
    type(.text("for a"), in: model, "a")
    type(.text("for b"), in: model, "b")
    model.selection = "a"

    list(running("a"), ended("b", lostSince: crash), in: model)

    #expect(model.held.kept.mapValues(\.text) == ["b": "for b"])
    #expect(tail(model, "a") == "for a")
    #expect(tail(model, "b") == nil)
  }

  @Test func aRemovedSessionLosesItsTail() {
    let model = makeModel([running("a"), running("b")])
    type(.text("for a"), in: model, "a")
    type(.text("for b"), in: model, "b")

    list(running("b"), in: model)

    #expect(model.held.tails["a"] == nil)
    #expect(tail(model, "b") == "for b")
    #expect(model.held.kept.isEmpty)
  }

  // MARK: What the app records

  /// A dialog shows before SessionStart, so "2" and Return there answer it.
  @Test func keysTypedAtADialogBeforeTheStartAreNotRecorded() {
    let model = makeModel([BoardModelHeldInputTests.atADialog()])
    let crash = nowMs()

    type(.text("2"), .newline, in: model)
    #expect(tail(model) == nil)
    list(ended(lostSince: crash), in: model)

    #expect(model.held.kept["a"] == nil)
  }

  @Test func keysForASessionThatTheListDoesNotShowAreNotRecorded() {
    let model = makeModel([running("b")])

    type(.text("x"), in: model, "a")

    #expect(model.held.tails["a"] == nil)
  }

  /// The text can be a password.
  @Test func theActivityLogHoldsNoTypedOrRecoveredText() throws {
    let model = makeModel([running()])
    model.activity.enabled = true
    // A refresh sends the buffer to sbd when the last time is long ago.
    model.activity.lastFlush = Date()
    let crash = nowMs()
    type(.text("hunter2"), in: model)

    list(ended(lostSince: crash), in: model)

    #expect(model.held.kept["a"]?.text == "hunter2")
    #expect(model.held.kept["a"]?.reason.contains("hunter2") == false)
    let logged = String(decoding: try JSONEncoder().encode(model.activity.buffer), as: UTF8.self)
    #expect(!logged.contains("hunter2"))
  }
}
