import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let head = "abc123"
/// A reply that asks for decisions without a question mark, so only the model's summary says that it asks.
private let quietAsk = "Both caches pass the tests.\n\nTell me which cache to keep and how large it may grow."
private let stopId: Int64 = 2

/// A rule whose own card has a dismiss request, which leads the decisions of the turn's summary.
enum DismissedRule: String, CaseIterable, Sendable {
  case merge, review

  var state: AttentionState { self == .merge ? .readyToMerge : .needsYou }

  func pr() -> PullRequest {
    var pr = PullRequest(
      id: "PR_42", number: 42, url: "https://github.com/acme/widgets/pull/42", repo: "acme/widgets", head: "feature",
      headSha: head, reviewDecision: self == .merge ? .approved : .reviewRequired,
      verdicts:
        self == .merge
        ? [Review(author: "alice", state: "APPROVED", submittedAt: "2026-10-25T00:00:00Z", commit: head)] : [],
      checks: "SUCCESS", reviewRequests: [], trunkConfig: false, reviewDecisionRead: true, mergeQueue: false)
    pr.codeOwnerRequests = []
    pr.mergeDetails = MergeDetails()
    return pr
  }

  /// The request that the rule's card sends for its Acknowledge option.
  var dismissal: Request { Request(op: rawValue, args: ["session": "s1", "dismiss": true]) }
}

private let decisions = [1, 2].map {
  PendingDecision(
    number: $0, header: "Choice \($0)", question: "Which one?", options: [.init(label: "A"), .init(label: "B")])
}

extension Service {
  /// A session whose turn ended a minute ago with `quietAsk`. Its summary asks for two decisions, and `rule` leads.
  fileprivate func addDecisionsBehind(_ rule: DismissedRule) throws {
    try addLive("s1", name: "s1")
    let t = nowMs() - 60_000
    let triage: JSON = [
      "stop": .number(Double(stopId)), "title": "Pick a cache and its size", "kind": "decision",
      "summary": "Both caches pass the tests.", "options": [], "decisions": try JSON(encoding: decisions),
    ]
    let events = [
      Event(session: "s1", t: t, kind: "UserPromptSubmit", data: ["prompt": "go"]),
      Event(id: stopId, session: "s1", t: t + 1, kind: "Stop", data: ["last_assistant_message": .string(quietAsk)]),
      Event(session: "s1", t: t + 2, kind: "pr", data: ["pr": try JSON(encoding: rule.pr()), "comments": []]),
      Event(id: stopId + 1, session: "s1", t: t + 3, kind: "triage", data: triage),
    ]
    queue.sync { for e in events { entries["s1"]!.facts.apply(e) } }
    let item = try shownItem("s1")
    try #require(item.source == .rule && item.askBehind, "\(item.source): \(item.title)")
    try #require(queue.sync { summary("s1") }.state == rule.state)
  }

  fileprivate func send(_ request: Request) throws {
    let response = handleOnLargeStack(request)
    try #require(response.ok, "\(response.error ?? "")")
  }

  fileprivate var ack: Request { Request(op: "ack", args: ["session": "s1"]) }

  fileprivate func snooze() {
    let until = Double(nowMs() + 3_600_000)
    queue.sync {
      entries["s1"]!.facts.apply(Event(session: "s1", t: nowMs(), kind: "snooze", data: ["until": .number(until)]))
    }
  }

  fileprivate func acks() throws -> Int {
    try queue.sync { try store.events(session: "s1", kinds: ["ack"]) }.count
  }
}

/// Requests on a session whose rule leads the decisions that the model's summary found in the turn's reply.
@Suite struct AskBehindRuleServiceTests {
  private func expectTheDecisions(_ service: Service, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let s = service.queue.sync { service.summary("s1") }
    #expect(s.state == .needsYou, "\(s.reason)", sourceLocation: sourceLocation)
    #expect(s.acknowledged != true, sourceLocation: sourceLocation)
    #expect(s.triage?.source == .summary, sourceLocation: sourceLocation)
    #expect(s.triage?.decisions.map(\.number) == [1, 2], sourceLocation: sourceLocation)
  }

  /// The card's request names the rule, so only `ack` acknowledges the decisions that show after it.
  @Test(arguments: DismissedRule.allCases, [1, 2, 3])
  func aRepeatedDismissalOfTheRulesCardLeavesTheDecisions(_ rule: DismissedRule, _ times: Int) throws {
    try withService { service, _ in
      try service.addDecisionsBehind(rule)

      for _ in 0..<times { try service.send(rule.dismissal) }

      try expectTheDecisions(service)
      #expect(try service.acks() == 1)
    }
  }

  /// After the recheck time the decisions' item offers the rule's dismissal beside them.
  @Test(arguments: DismissedRule.allCases)
  func aDismissalAfterTheRecheckTimeLeavesTheDecisions(_ rule: DismissedRule) throws {
    try withService { service, _ in
      try service.addDecisionsBehind(rule)
      try service.send(rule.dismissal)
      service.queue.sync {
        service.entries["s1"]!.facts.acknowledgment!.at = nowMs() - RecheckSettings().acknowledgedMs
      }

      try service.send(rule.dismissal)

      try expectTheDecisions(service)
      #expect(try service.acks() == 2)
    }
  }

  @Test(arguments: DismissedRule.allCases)
  func anAckAfterTheDismissalCoversTheDecisions(_ rule: DismissedRule) throws {
    try withService { service, _ in
      try service.addDecisionsBehind(rule)
      try service.send(rule.dismissal)

      try service.send(service.ack)

      let s = service.queue.sync { service.summary("s1") }
      #expect(s.state == .waiting, "\(s.reason)")
      #expect(s.acknowledged == true)
      #expect(try service.acks() == 2)
    }
  }

  @Test(arguments: DismissedRule.allCases)
  func aDismissalAfterBothAcksRecordsNothing(_ rule: DismissedRule) throws {
    try withService { service, _ in
      try service.addDecisionsBehind(rule)
      try service.send(service.ack)
      try service.send(service.ack)

      try service.send(rule.dismissal)

      #expect(service.queue.sync { service.summary("s1") }.acknowledged == true)
      #expect(try service.acks() == 2)
    }
  }

  /// What the session shows when the user asks about a decision.
  enum Shown: String, CaseIterable, Sendable {
    case rule, askInPlaceOfTheRule, askBesideTheRule
  }

  /// `decision_asked` saves the verdict and the item that the decision list comes from.
  @Test(arguments: DismissedRule.allCases, Shown.allCases)
  func anAskAboutADecisionSavesTheItemThatShowsTheList(_ rule: DismissedRule, _ shown: Shown) throws {
    try withService { service, _ in
      try service.addDecisionsBehind(rule)
      if shown != .rule { try service.send(service.ack) }
      let now = nowMs() + (shown == .askBesideTheRule ? RecheckSettings().acknowledgedMs : 0)

      let verdict = service.queue.sync { service.verdictAtAsk("s1", now: now) }

      let facts = try #require(service.queue.sync { service.entries["s1"]?.facts })
      let item = try #require(Triage.item(facts, verdict, kind: .work))
      if shown == .rule {
        #expect(item.source == .rule)
        #expect(item.decisions.isEmpty)
      } else {
        #expect(item.source == .summary)
        #expect(item.decisions.map(\.number) == [1, 2])
      }
    }
  }

  @Test func aSnoozeDoesNotChangeTheItemThatAnAskSaves() throws {
    try withService { service, _ in
      try service.addDecisionsBehind(.merge)
      try service.send(service.ack)
      service.snooze()

      let verdict = service.queue.sync { service.verdictAtAsk("s1", now: nowMs()) }

      let facts = try #require(service.queue.sync { service.entries["s1"]?.facts })
      #expect(Triage.item(facts, verdict, kind: .work)?.decisions.map(\.number) == [1, 2])
    }
  }

  /// A snoozed session shows no item, so an `ack` could only cover an item that the user hasn't seen.
  @Test(arguments: DismissedRule.allCases, [true, false])
  func sbdRefusesToAcknowledgeASnoozedSession(_ rule: DismissedRule, _ dismissal: Bool) throws {
    try withService { service, _ in
      try service.addDecisionsBehind(rule)
      service.snooze()

      let response = service.handleOnLargeStack(dismissal ? rule.dismissal : service.ack)

      #expect(response.error?.contains("while it is snoozed") == true, "\(response.error ?? "no error")")
      #expect(try service.acks() == 0)
    }
  }

  /// An `ack` from before the snooze stands, so a second one changes nothing.
  @Test func anAckOfAnAcknowledgedSnoozedSessionRecordsNothing() throws {
    try withService { service, _ in
      try service.addDecisionsBehind(.merge)
      try service.send(service.ack)
      try service.send(service.ack)
      service.snooze()

      try service.send(service.ack)

      #expect(try service.acks() == 2)
    }
  }

  /// Records what `decision-ask` and the start of its clarifying turn record.
  private func startClarifying(_ service: Service) throws {
    let list = try #require(service.queue.sync { service.summary("s1") }.shownDecisions)
    let verdict = service.queue.sync { service.verdictAtAsk("s1", now: nowMs()) }
    let facts = try #require(service.queue.sync { service.entries["s1"]?.facts })
    let item = try #require(Triage.item(facts, verdict, kind: .work))
    let message = "About decision 1: Why?"
    let ask = DecisionAsk(
      ref: list.ref, number: 1, askId: "q1", text: "Why?", message: message,
      verdict: service.queue.sync { service.savedVerdict("s1", verdict, now: nowMs()) }, item: item)

    try service.queue.sync {
      try service.recordStored(
        "s1", "decisions_opened", ["decisions": try JSON(encoding: list.decisions), "ref": .string(list.ref)])
      try service.recordStored("s1", "decision_asked", try JSON(encoding: ask))
      try service.recordStored("s1", "UserPromptSubmit", ["prompt": .string(message)])
    }
  }

  /// The clarifying turn keeps the decisions that the user asked about. sbd's own waits and
  /// merges keep reading the rule's state.
  @Test(arguments: DismissedRule.allCases)
  func theHoldOfAnAskKeepsTheDecisionsThatShowedInPlaceOfTheRule(_ rule: DismissedRule) throws {
    try withService { service, _ in
      try service.addDecisionsBehind(rule)
      try service.send(service.ack)
      try startClarifying(service)

      let s = service.queue.sync { service.summary("s1") }
      #expect(s.state == .needsYou, "\(s.state): \(s.reason)")
      let e = service.queue.sync { service.entries["s1"]! }
      #expect(service.queue.sync { service.evaluate(e.session, e.facts, now: nowMs()) }.state == rule.state)
      #expect(s.triage?.title == "Pick a cache and its size")
      #expect(s.triage?.decisions.map(\.number) == [1, 2])
      #expect(s.triage?.options.contains { $0.action == .merge } != true)
    }
  }

  @Test(arguments: DismissedRule.allCases)
  func aDismissalDuringTheClarifyingTurnLeavesTheDecisions(_ rule: DismissedRule) throws {
    try withService { service, _ in
      try service.addDecisionsBehind(rule)
      try service.send(rule.dismissal)
      try startClarifying(service)

      // sbd refuses the review card's request, because no review rule leads during the hold.
      #expect(service.handleOnLargeStack(rule.dismissal).ok == (rule == .merge))

      try expectTheDecisions(service)
      #expect(try service.acks() == 1)
    }
  }

  /// An `ack` after the last hook must not stand for the time of a reply that only the transcript has.
  @Test func aReconcileRecordsTheTranscriptsOwnTime() throws {
    try withService { service, _ in
      try service.addDecisionsBehind(.merge)
      try service.send(service.ack)
      let written = nowMs() - 30_000

      service.queue.sync {
        service.applyTail(TranscriptTail(lastReply: "Want me to push?", lastActivity: written), to: "s1", offset: 0)
      }

      let facts = try #require(service.queue.sync { service.entries["s1"]?.facts })
      #expect(facts.lastReply == "Want me to push?")
      #expect(facts.lastActivityBesidesAck == written)
      #expect(facts.lastActivity > written)
    }
  }
}
