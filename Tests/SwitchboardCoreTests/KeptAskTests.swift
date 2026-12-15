import Foundation
import Testing

@testable import SwitchboardCore

private let jobReport = "<task-notification>\n<status>completed</status>\n</task-notification>"
private let subagentResult = "<agent-message from=\"reviewer\">\nNo findings.\n</agent-message>"
private let databaseOptions: [JSON] = [postgres, ["label": "SQLite", "message": "Use SQLite."]]

private func prompt(_ text: String, _ t: Int64) -> Event { event("UserPromptSubmit", t, ["prompt": .string(text)]) }

/// A turn that asks which database to use, with the model's summary of it.
private let asked: [Event] = [
  prompt("go", 0), stop(1, 1, proseQuestion),
  triageEvent(1, title: "Pick a database", options: databaseOptions),
]

/// A turn that `starter` starts and that ends at Stop `id` with `reply`.
private func turn(_ starter: String, _ id: Int64, _ reply: String) -> [Event] {
  [prompt(starter, id), stop(id, id, reply)]
}

private func verdict(_ f: SessionFacts) -> Verdict { Attention.evaluate(session(), f, now: 1000) }

@Suite struct KeptAskTests {
  @Test func aJobReportTurnKeepsTheQuestionAndShowsItsReplyAsTheSummary() throws {
    let f = facts(
      asked + turn(jobReport, 5, "The job finished.")
        + [triageEvent(5, title: "Read the reply", summary: "The job finished cleanly.")])
    #expect(f.lastReply == "The job finished.")
    #expect(f.askReply == proseQuestion)
    let v = verdict(f)
    #expect(v.state == .needsYou)
    #expect(v.reason == "answer: Which database should I use, Postgres or SQLite?")
    let built = try #require(item(f))
    #expect(built.title == "Pick a database")
    #expect(built.options.map(\.label) == ["Postgres", "SQLite"])
    #expect(built.summary == "The job finished cleanly.")
    #expect(built.ref == "stop:1")
  }

  @Test func aSubagentsResultKeepsTheQuestionToo() throws {
    let f = facts(asked + turn(subagentResult, 5, "The reviewer found nothing."))
    #expect(f.askReply == proseQuestion)
    let built = try #require(item(f))
    #expect(built.title == "Pick a database")
    #expect(built.summary == "The reviewer found nothing.")
  }

  @Test func anOfferIsKeptLikeAQuestion() {
    let offer = "I wrote the parser.\n\nWant me to run the tests?"
    let f = facts([prompt("go", 0), stop(1, 1, offer)] + turn(jobReport, 5, "The job finished."))
    #expect(f.askReply == offer)
    #expect(verdict(f).reason == "offered: Want me to run the tests?")
  }

  @Test func theFirstAskStaysAcrossTwoReportTurns() throws {
    let f = facts(
      asked + turn(jobReport, 5, "The first job finished.") + turn(jobReport, 7, "The second job finished."))
    #expect(f.askReply == proseQuestion)
    let built = try #require(item(f))
    #expect(built.title == "Pick a database")
    #expect(built.summary == "The second job finished.")
  }

  @Test func aSummaryOfTheAskThatArrivesAfterTheReportStartedIsKept() throws {
    let f = facts(
      [prompt("go", 0), stop(1, 1, proseQuestion), prompt(jobReport, 3)]
        + [triageEvent(1, title: "Pick a database", options: databaseOptions), stop(5, 5, "The job finished.")])
    let built = try #require(item(f))
    #expect(built.title == "Pick a database")
    #expect(built.options.map(\.label) == ["Postgres", "SQLite"])
  }

  @Test func withoutASummaryTheItemFallsBackToTheKeptReply() throws {
    let f = facts([prompt("go", 0), stop(1, 1, proseQuestion)] + turn(jobReport, 5, "The job finished."))
    let built = try #require(item(f))
    #expect(built.kind == .question)
    #expect(built.title.hasPrefix("Answer: Which database"))
    #expect(built.summary == "The job finished.")
  }

  @Test func aPromptTheUserSendsDropsTheKeptAsk() {
    let reported = asked + turn(jobReport, 5, "The job finished.")
    let typed = facts(reported + [prompt("Use Postgres.", 6)])
    #expect(typed.keptAsk == nil)
    let answered = facts(reported + turn("Use Postgres.", 7, "Switched to Postgres."))
    #expect(answered.keptAsk == nil)
    #expect(verdict(answered).reason == "read its last reply and decide what's next")
  }

  @Test func aNewerReplyThatAsksReplacesTheKeptAsk() throws {
    let newer = "The job finished.\n\nWant me to deploy it?"
    let f = facts(asked + turn(jobReport, 5, newer))
    #expect(f.keptAsk == nil)
    #expect(f.askReply == newer)
    #expect(verdict(f).reason == "offered: Want me to deploy it?")
    #expect(try #require(item(f)).title != "Pick a database")
  }

  @Test func aReportAfterTheUserAnsweredKeepsNothing() {
    // The user's prompt ends without a Stop, as Escape does. The question is still the last reply.
    let f = facts(asked + [prompt("Use Postgres.", 3), event("idle", 4)] + turn(jobReport, 5, "The job finished."))
    #expect(f.keptAsk == nil)
    #expect(f.askReply == "The job finished.")
  }

  @Test func aMessageFromAnotherSessionKeepsNothing() {
    let f = facts(asked + turn(peerMessage, 5, "Rebased."))
    #expect(f.keptAsk == nil)
  }

  @Test func aMessageFromAnotherSessionDropsTheKeptAsk() throws {
    let reported = asked + turn(jobReport, 5, "The job finished.")
    try #require(facts(reported).keptAsk != nil)
    #expect(facts(reported + turn(peerMessage, 7, "Rebased.")).keptAsk == nil)
  }

  /// The second job still runs, so the busy hold would hide a reply that asks nothing.
  @Test func aJobThatStillRunsAfterTheReportLeavesTheQuestionLeading() {
    let f = facts(asked + turn(jobReport, 5, "The first job finished.") + [event("job", 6, ["count": 1])])
    let v = verdict(f)
    #expect(v.state == .needsYou)
    #expect(v.reason == "answer: Which database should I use, Postgres or SQLite?")
  }

  /// A reconnected host's transcript can still end at the question while the report's turn runs.
  @Test func aReconciledEventWithTheKeptReplyKeepsTheAsk() {
    let reconciled = event("reconciled", 4, ["lastReply": .string(proseQuestion), "lastActivity": 4])
    let f = facts(asked + [prompt(jobReport, 3), reconciled, stop(5, 5, "The job finished.")])
    #expect(f.askReply == proseQuestion)
  }

  /// The kept item keeps the ref of the ask's Stop, so the list that the user opened on it gets no newer decisions.
  @Test func anOpenListOfTheKeptAskGetsNoNewerDecisionsFromAReport() throws {
    var summary = try #require(decisionSummaryJSON.object)
    summary["stop"] = 1
    let summarized = Event(id: 2, session: "s1", t: 100, kind: "triage", data: .object(summary))
    let f = facts(
      [prompt("go", 0), stop(1, 1, proseQuestion), summarized, decisionsOpened(3, ref: "stop:1")]
        + turn(jobReport, 5, "The job finished."))
    let list = try #require(Triage.itemAndDecisions(f, verdict(f), kind: .work).decisions)
    #expect(list.newer.isEmpty, "\(list.newer.map(\.header))")
  }

  @Test func aReplyThatAskedNothingIsNotKept() {
    let f = facts([prompt("go", 0), stop(1, 1, "Started the job.")] + turn(jobReport, 5, "The job finished."))
    #expect(f.keptAsk == nil)
  }

  @Test func theKeptAskEncodesAndDecodes() throws {
    let f = facts(asked + turn(jobReport, 5, "The job finished."))
    try #require(f.keptAsk != nil)
    #expect(try JSONCoding.convert(f, to: SessionFacts.self) == f)
  }
}
