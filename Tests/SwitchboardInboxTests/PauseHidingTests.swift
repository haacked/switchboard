import Foundation
import Testing

@testable import SwitchboardCore

/// The time of the pause in `PausableItem`. Every event of an item comes before it.
private let pausedAt: Int64 = 20
/// A time after every event of an item, and after its overdue wait's recheck.
private let later: Int64 = 500_000

/// Each Inbox verdict that a pause can hide, built from events.
enum PausableItem: String, CaseIterable, Sendable {
  case reply, question, offer, readyToMerge, permissionPrompt, prRule, card, overdueWait

  private var pr: PullRequest? {
    switch self {
    case .readyToMerge: readyPR()
    case .prRule: readyPR(mergeable: .conflicting)
    default: nil
    }
  }

  private func turn(_ reply: String) -> [Event] {
    [event("UserPromptSubmit", 0, ["prompt": "go"]), event("Stop", 1, ["last_assistant_message": .string(reply)])]
  }

  private func itemEvents() throws -> [Event] {
    switch self {
    case .reply, .overdueWait: turn("Done.")
    case .question: turn("Which database, Postgres or SQLite?")
    case .offer: turn("Want me to push?")
    case .readyToMerge, .prRule: turn("Pushed.") + [try prEvent(2, pr)]
    case .permissionPrompt: promptTurn(touchCall, touch)
    case .card: turn("Done.") + [sendPending()]
    }
  }

  func session(_ pause: Pause?, done: Bool = false) -> Session {
    var s = SwitchboardInboxTests.session(done: done)
    s.pause = pause
    if self == .overdueWait {
      var wait = waitOn(.ci, pr: Wait.PullRequest(number: 1))
      wait.recheck = 100
      s.waits = [wait]
    }
    return s
  }

  /// The facts after the pause, with no wake.
  func hiddenFacts() throws -> SessionFacts { facts(try itemEvents() + [pausedEvent(pausedAt)]) }

  /// The facts after the PR's checks failed during the pause and the PR then went back to what it was, so the item
  /// is the one from before the pause.
  func wokenFacts() throws -> SessionFacts {
    var failing = pr ?? readyPR()
    failing.checks = "FAILURE"
    return facts(
      try itemEvents() + [
        pausedEvent(pausedAt), try prEvent(pausedAt + 1, failing), try prEvent(pausedAt + 2, pr),
      ])
  }
}

/// A paused session shows nothing in the Inbox until its reminder or its answer comes, or until it wakes.
@Suite struct PauseHidingTests {
  static let pause = pauseOf(since: pausedAt)

  static func duePause(_ due: PauseDue) -> Pause {
    var pause = pauseOf(since: pausedAt, remindAt: due == .reminder ? later - 1 : nil)
    if due == .answer {
      pause.answer = Pause.Answer(
        ts: "1700000001.000200", user: "U2", name: "Ana", link: "https://acme.slack.com/archives/C1/p1700000001000200",
        judged: true)
    }
    return pause
  }

  @Test(arguments: PausableItem.allCases)
  func theItemIsInTheInboxWithoutThePause(_ item: PausableItem) throws {
    let s = auditSummary(try item.hiddenFacts(), session: item.session(nil), now: later)

    #expect(AttentionState.inbox.contains(s.state))
    #expect(Triage.order([s]).map(\.id) == ["s1"])
  }

  @Test(arguments: PausableItem.allCases)
  func aPausedItemShowsWaitingWithThePausesLine(_ item: PausableItem) throws {
    let v = pauseShown(item.session(Self.pause), try item.hiddenFacts(), at: later)

    #expect(v == Verdict(state: .waiting, reason: "Paused by you"))
    #expect(v.pauseWake == nil)
  }

  @Test(arguments: PausableItem.allCases)
  func aPausedItemIsLeftOutOfTheInbox(_ item: PausableItem) throws {
    let s = auditSummary(try item.hiddenFacts(), session: item.session(Self.pause), now: later)

    #expect(s.triage == nil)
    #expect(Triage.order([s]).isEmpty)
  }

  @Test(arguments: PausableItem.allCases)
  func aPausedItemIsInThePausedGroup(_ item: PausableItem) throws {
    #expect(auditSummary(try item.hiddenFacts(), session: item.session(Self.pause), now: later).inPausedGroup)
  }

  @Test func aSessionThatIsNotPausedIsNotInThePausedGroup() throws {
    let s = auditSummary(facts([]), session: withWaits([waitOn(.manual, note: "ask Alex")]), now: 0)
    try #require(s.state == .waiting)

    #expect(!s.inPausedGroup)
  }

  @Test func aSessionPausedDuringItsTurnIsInThePausedGroup() {
    let f = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), pausedEvent(pausedAt)])

    let s = auditSummary(f, session: pausedSession(Self.pause), now: later)

    #expect(s.state == .waiting)
    #expect(s.inPausedGroup)
  }

  @Test(arguments: PausableItem.allCases, [PauseDue.reminder, .answer])
  func aDuePauseNeedsYouAndIsNotInThePausedGroup(_ item: PausableItem, _ due: PauseDue) throws {
    let pause = Self.duePause(due)

    let s = auditSummary(try item.hiddenFacts(), session: item.session(pause), now: later)

    #expect(s.state == .needsYou)
    #expect(s.reason == pause.line(due: due))
    #expect(!s.inPausedGroup)
    #expect(Triage.order([s]).map(\.id) == ["s1"])
  }

  /// The due line and `PauseDueActions` say what to do, so a wake adds nothing to a due pause.
  @Test(arguments: PausableItem.allCases, [PauseDue.reminder, .answer])
  func aDuePauseOutranksAWake(_ item: PausableItem, _ due: PauseDue) throws {
    let pause = Self.duePause(due)
    let f = try item.wokenFacts()
    try #require(f.pauseWatch?.woke != nil)

    let s = auditSummary(f, session: item.session(pause), now: later)

    #expect(s.state == .needsYou)
    #expect(s.reason == pause.line(due: due))
    #expect(s.pauseDue == due)
    #expect(s.pauseWake == nil)
    #expect(!s.inPausedGroup)
  }

  @Test(arguments: PausableItem.allCases)
  func aPausedSessionMarkedDoneIsDoneAndNotInThePausedGroup(_ item: PausableItem) throws {
    let s = auditSummary(try item.hiddenFacts(), session: item.session(Self.pause, done: true), now: later)

    #expect(s.state == .done)
    #expect(s.reason == "marked done")
    #expect(!s.inPausedGroup)
  }
}
