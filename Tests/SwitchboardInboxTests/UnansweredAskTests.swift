import Foundation
import Testing

@testable import SwitchboardCore

private let offer = "I wrote the parser.\n\nWant me to run the tests?"
private let nothingAsked = "I wrote the parser."

/// A prompt after the ask, and the event other than a Stop that ends its turn.
struct StoplessTurn: CustomTestStringConvertible, Sendable {
  enum Prompt: CaseIterable, Sendable {
    case report, subagent, peer, user

    var text: String {
      switch self {
      case .report: jobReport
      case .subagent: subagentResult
      case .peer: peerMessage
      case .user: "Use Postgres."
      }
    }

    func at(_ t: Int64) -> Event {
      Event(id: t, session: "s1", t: t, kind: "UserPromptSubmit", data: ["prompt": .string(text)])
    }
  }

  var prompt: Prompt
  var end: EndWithoutStop

  var testDescription: String { "\(prompt), then \(end.testDescription)" }
  var events: [Event] { [prompt.at(4), end.at(5)] }

  static func all(_ prompts: [Prompt] = Prompt.allCases) -> [StoplessTurn] {
    prompts.flatMap { prompt in EndWithoutStop.all.map { StoplessTurn(prompt: prompt, end: $0) } }
  }
}

/// What the session has beside the ask.
enum BesideAsk: String, CaseIterable, Sendable {
  case nothing
  case wait = "an open wait"
  case conflict = "a merge conflict"
  case ready = "a ready PR"

  func session() -> Session { SwitchboardTestSupport.session(wait: self == .wait ? "ask Alex" : nil) }

  /// The facts right after the Stop of `reply`, then after `later`.
  func facts(_ reply: String, summarized: Bool = false, then later: [Event] = []) throws -> SessionFacts {
    var events = [event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, reply)]
    if summarized {
      events.append(triageEvent(1, options: databaseOptions))
    }
    switch self {
    case .nothing, .wait: break
    case .conflict: events.append(try prEvent(2, samplePR(mergeable: .conflicting)))
    case .ready: events.append(try prEvent(2, MergeGuardTests.readyFacts().pr))
    }
    return SwitchboardTestSupport.facts(events + later)
  }

  func verdict(_ f: SessionFacts) -> Verdict { Attention.evaluate(session(), f, now: 1000) }

  func item(_ f: SessionFacts) -> TriageItem? { SwitchboardTestSupport.item(f, session: session()) }
}

@Suite struct UnansweredAskVerdicts {
  @Test(arguments: StoplessTurn.all())
  func aQuestionLeadsAnOpenWait(_ turn: StoplessTurn) throws {
    let beside = BesideAsk.wait
    let wait = beside.verdict(try beside.facts(nothingAsked))
    try #require(wait.state == .waiting)

    let f = try beside.facts(proseQuestion, then: turn.events)
    let v = beside.verdict(f)

    #expect(v == beside.verdict(try beside.facts(proseQuestion)))
    #expect(v.state == .needsYou)
    #expect(v.source == .reply)
    #expect(v.also == [wait])
    #expect(f.userPromptSinceReply == (turn.prompt == .user ? true : nil))
    #expect(beside.item(f)?.title.hasPrefix("Answer: Which database") == true)
  }

  @Test(arguments: StoplessTurn.all(), [proseQuestion, offer])
  func anAskLeadsARuleThatOnlySends(_ turn: StoplessTurn, _ reply: String) throws {
    let beside = BesideAsk.conflict
    let rule = beside.verdict(try beside.facts(nothingAsked))
    try #require(rule.source == .rule && !rule.options.isEmpty)

    let v = beside.verdict(try beside.facts(reply, then: turn.events))

    #expect(v == beside.verdict(try beside.facts(reply)))
    #expect(v.state == .needsYou)
    #expect(v.reason == Attention.replyVerdict(reply).reason)
    #expect(v.also == [rule])
  }

  @Test(arguments: StoplessTurn.all(), [proseQuestion, offer])
  func anAskLeadsTheItemOfAReadyPR(_ turn: StoplessTurn, _ reply: String) throws {
    let beside = BesideAsk.ready
    let f = try beside.facts(reply, then: turn.events)
    let before = try #require(beside.item(try beside.facts(reply)))

    #expect(beside.verdict(f).state == .readyToMerge)
    let built = try #require(beside.item(f))
    #expect(built.title == before.title)
    #expect(built.source == .fallback)
    let merge = try #require(built.options.first { $0.action == .merge })
    #expect(!merge.recommended)
    #expect(built.primary?.action != .merge)
  }

  @Test(arguments: StoplessTurn.all(), [BesideAsk.conflict, .ready])
  func aQuestionKeepsTheLeadOverARunningJob(_ turn: StoplessTurn, _ beside: BesideAsk) throws {
    let job = event("job", 3, ["count": 1])
    try #require(beside.verdict(try beside.facts(nothingAsked, then: [job])).busyHold == .holds)

    let v = beside.verdict(try beside.facts(proseQuestion, then: [job] + turn.events))

    #expect(v == beside.verdict(try beside.facts(proseQuestion, then: [job])))
    #expect(v.state == (beside == .ready ? .readyToMerge : .needsYou))
    #expect(v.busyHold == nil)
  }

  @Test(arguments: BesideAsk.allCases)
  func theSessionIsWorkingWhileThePromptsTurnRuns(_ beside: BesideAsk) throws {
    let f = try beside.facts(proseQuestion, then: [StoplessTurn.Prompt.user.at(4)])

    #expect(beside.verdict(f).state == .working)
  }
}

@Suite struct UnansweredAskItems {
  @Test(arguments: StoplessTurn.all([.report, .subagent]), BesideAsk.allCases)
  func anAutomatedPromptLeavesTheModelsSummary(_ turn: StoplessTurn, _ beside: BesideAsk) throws {
    let built = try #require(beside.item(try beside.facts(proseQuestion, summarized: true, then: turn.events)))

    #expect(built.title == "Pick a database")
    #expect(built.options.prefix(2).map(\.label) == ["Postgres", "SQLite"])
    #expect(built.ref == "stop:1")
  }

  @Test(arguments: StoplessTurn.all([.user, .peer]), BesideAsk.allCases)
  func aUsersOrPeersPromptLeavesTheFallbackFromTheReply(_ turn: StoplessTurn, _ beside: BesideAsk) throws {
    let built = try #require(beside.item(try beside.facts(proseQuestion, summarized: true, then: turn.events)))

    #expect(built.source == .fallback)
    #expect(built.title.hasPrefix("Answer: Which database"))
  }

  @Test(arguments: StoplessTurn.all(), BesideAsk.allCases)
  func oneAcknowledgmentMovesTheSessionOutOfTheInbox(_ turn: StoplessTurn, _ beside: BesideAsk) throws {
    var f = try beside.facts(proseQuestion, summarized: true, then: turn.events)
    let before = beside.verdict(f)
    try #require(AttentionState.inbox.contains(before.state), "\(before)")

    f.apply(Event(id: 1001, session: "s1", t: 1001, kind: "ack", data: try JSON(encoding: Acknowledgment(before, f))))
    let shown = auditSummary(f, session: beside.session(), now: 1002)

    #expect(shown.acknowledged == true)
    #expect(shown.state == .waiting)
    #expect(shown.triage == nil)
  }
}
