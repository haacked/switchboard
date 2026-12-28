import Foundation
import Testing

@testable import SwitchboardCore

@Suite struct SessionFactsLayoutTests {
  /// sbd evaluates `SessionFacts` by value on GCD queue threads, such as the poller's timer, which have 512 KB stacks.
  @Test func sessionFactsStaysSmallEnoughForGCDThreads() {
    #expect(MemoryLayout<SessionFacts>.size <= 2560)
  }

  @Test func theHeldAskEncodesAsTheAskItself() throws {
    let decisions = [1, 2].map {
      PendingDecision(number: $0, header: "D\($0)", question: "Which?", options: [.init(label: "A")])
    }
    let item = TriageItem(
      title: "Pick one", kind: .decision, summary: "Two choices", decisions: decisions, source: .rule, ref: "rule:x")
    let ask = DecisionAsk(
      ref: "rule:x", number: 2, askId: "q1", text: "Why A?", message: "Question about decision 2",
      verdict: .init(state: .needsYou, reason: "Pick one"), item: item)
    var facts = SessionFacts()
    #expect(try JSON(encoding: facts)["heldAsk"] == nil)

    facts.apply(
      Event(
        id: 1, session: "s1", t: 0, kind: "decisions_opened",
        data: ["decisions": try JSON(encoding: decisions), "ref": "rule:x"]))
    facts.apply(Event(id: 2, session: "s1", t: 1, kind: "decision_asked", data: try JSON(encoding: ask)))

    #expect(try JSON(encoding: facts)["heldAsk"] == JSON(encoding: ask))
    let decoded = try JSONCoding.convert(facts, to: SessionFacts.self)
    #expect(decoded == facts)
  }

  @Test func theBoxedAttemptsAndMergeBriefEncodeAsThemselves() throws {
    let attempt = ReviewRequestAttempt(head: "abc", result: .requested, reviewers: ["alice"])
    let merge = MergeAttempt(head: "abc", result: .failed, error: "not mergeable")
    let brief = PRBrief(pr: 42, head: "abc", text: "Ships the fix.")
    var facts = SessionFacts()
    facts.reviewRequest = Box(attempt)
    facts.merge = Box(merge)
    facts.mergeBrief = Box(brief)

    let json = try JSON(encoding: facts)
    #expect(json["reviewRequest"] == (try JSON(encoding: attempt)))
    #expect(json["merge"] == (try JSON(encoding: merge)))
    #expect(json["mergeBrief"] == (try JSON(encoding: brief)))
    #expect(try JSONCoding.convert(facts, to: SessionFacts.self) == facts)
  }
}
