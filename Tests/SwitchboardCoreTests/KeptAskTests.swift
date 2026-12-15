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

/// The ask, then a report's turn whose reply asks nothing.
private let reported = asked + turn(jobReport, 5, "The job finished.")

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
    #expect(typed.askReply == "The job finished.")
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

private func reconciled(_ t: Int64, _ reply: String) -> Event {
  event("reconciled", t, ["lastReply": .string(reply), "lastActivity": .number(Double(t))])
}

/// Stands for the `reconciled` event that `Service.applyTail` records for a transcript tail with newer activity and no
/// reply. `applyTail` fills that event's reply from the session's facts, so `folded` does the same.
private func activityOnly(_ t: Int64) -> Event { event("test-activity-only", t) }

private func folded(_ events: [Event]) -> SessionFacts {
  var f = SessionFacts()
  for e in events {
    guard e.kind == "test-activity-only" else {
      f.apply(e)
      continue
    }
    var data: [String: JSON] = ["lastActivity": .number(Double(e.t))]
    data["lastReply"] = f.lastReply.map(JSON.string) ?? .null
    f.apply(Event(id: e.id, session: e.session, t: e.t, kind: "reconciled", data: .object(data)))
  }
  return f
}

/// A Stop that a subagent sent.
private func subagentStop(_ t: Int64, _ reply: String) -> Event {
  event("Stop", t, ["last_assistant_message": .string(reply), "agent_id": "a1"])
}

private func subagentPrompt(_ t: Int64, _ text: String = "Look up the PR.") -> Event {
  event("UserPromptSubmit", t, ["prompt": .string(text), "agent_id": "a1"])
}

private func ranTool(_ t: Int64) -> Event { event("PreToolUse", t, tool("Bash", ["command": "ls"], id: "t1")) }

private let regionQuestion = "Which region should I deploy to?"
private let testsOffer = "Want me to run the tests?"

/// One sequence of events, and the reply and item ref that the Inbox then reads.
struct KeptAskSequence: CustomTestStringConvertible, Sendable {
  var testDescription: String
  var events: [Event]
  var askReply: String
  var ref: String
  var options: [String]?

  static let all: [KeptAskSequence] = [
    KeptAskSequence(
      testDescription: "a report's Stop that repeats the question is a new ask",
      events: asked + turn(jobReport, 5, proseQuestion) + [triageEvent(5, options: [postgres])],
      askReply: proseQuestion, ref: "stop:5", options: ["Postgres"]),
    KeptAskSequence(
      testDescription: "text reconciled while the report's turn runs replaces nothing",
      events: asked + [prompt(jobReport, 3), reconciled(4, "Next, I'll check the logs."), stop(5, 5, "Done.")],
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "an ask reconciled in a report's turn that ends without a Stop replaces the kept ask",
      events: asked + [prompt(jobReport, 3), reconciled(4, regionQuestion), event("idle", 5)],
      askReply: regionQuestion, ref: "stop:0"),
    KeptAskSequence(
      testDescription: "the kept reply reconciled in a report's turn that ends without a Stop stays",
      events: asked + [prompt(jobReport, 3), reconciled(4, proseQuestion), event("idle", 5)],
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "an ask reconciled after the report's turn replaces the kept ask",
      events: asked + turn(jobReport, 5, "Done.") + [reconciled(6, regionQuestion)],
      askReply: regionQuestion, ref: "stop:5"),
    KeptAskSequence(
      testDescription: "a peer's turn that ends without a Stop drops the ask before a report",
      events: asked + [prompt(peerMessage, 3), event("idle", 4)] + turn(jobReport, 5, "The tests passed."),
      askReply: "The tests passed.", ref: "stop:5"),
    KeptAskSequence(
      testDescription: "sbd's own turn that ends without a Stop drops the ask before a report",
      events: asked + [event("sent", 2, ["by": "sbd", "text": "Continue."]), prompt("Continue.", 3), event("idle", 4)]
        + turn(jobReport, 5, "The tests passed."),
      askReply: "The tests passed.", ref: "stop:5"),
    KeptAskSequence(
      testDescription: "a report's turn that ends without a Stop keeps the ask for the next report",
      events: asked + [prompt(jobReport, 3), event("idle", 4)] + turn(jobReport, 5, "The tests passed."),
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "an ask that no Stop recorded keeps its ref after a report",
      events: [prompt("go", 0), reconciled(1, testsOffer), event("idle", 2)]
        + turn(subagentResult, 5, "The reviewer found nothing."),
      askReply: testsOffer, ref: "stop:0"),
    KeptAskSequence(
      testDescription: "a subagent's ask in a report's turn that ends without a Stop replaces nothing",
      events: asked + [prompt(jobReport, 3), subagentStop(4, regionQuestion), ranTool(5), event("idle", 6)],
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "an ask reconciled before a subagent's Stop, in a turn that ends without a Stop, replaces it",
      events: asked + [
        prompt(jobReport, 3), reconciled(4, regionQuestion), subagentStop(5, testsOffer), ranTool(6), event("idle", 7),
      ],
      askReply: regionQuestion, ref: "stop:0"),
    KeptAskSequence(
      testDescription: "an ask reconciled after a subagent's ask, in a turn that ends without a Stop, replaces it",
      events: asked + [
        prompt(jobReport, 3), subagentStop(4, testsOffer), ranTool(5), reconciled(6, regionQuestion), event("idle", 7),
      ],
      askReply: regionQuestion, ref: "stop:0"),
    KeptAskSequence(
      testDescription: "a subagent's ask as the last hook of a report's turn replaces nothing",
      events: asked + [prompt(jobReport, 3), subagentStop(4, regionQuestion), event("idle", 5)],
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "a subagent's ask, then the report's own Stop that asks nothing, replaces nothing",
      events: asked + [prompt(jobReport, 3), subagentStop(4, regionQuestion), ranTool(5), stop(6, 6, "Done.")],
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "a subagent that repeats an ask reconciled in an earlier report's turn replaces nothing",
      events: asked + [prompt(jobReport, 3), reconciled(4, regionQuestion), stop(5, 5, "Done.")] + [
        prompt(jobReport, 6), subagentStop(7, regionQuestion), ranTool(8), event("idle", 9),
      ],
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "a reconciliation of activity alone after a subagent's ask replaces nothing",
      events: asked + [prompt(jobReport, 3), subagentStop(4, regionQuestion), activityOnly(5), event("idle", 6)],
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "a subagent's ask before the report leaves the parent's ask to keep",
      events: asked + [subagentStop(2, regionQuestion)] + turn(jobReport, 5, "Done."),
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "a subagent's Stop without a kept ask leaves the parent's ask and its late summary",
      events: [
        prompt("go", 0), stop(1, 1, proseQuestion), subagentStop(2, "The reviewer found nothing."),
        triageEvent(1, title: "Pick a database", options: databaseOptions),
      ],
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "a subagent's ask after the user's answer lets no report keep an ask",
      events: asked + [prompt("Use Postgres.", 3), subagentStop(4, regionQuestion), event("idle", 5)]
        + turn(jobReport, 6, "The tests passed."),
      askReply: "The tests passed.", ref: "stop:6"),
    KeptAskSequence(
      testDescription: "activity alone after a subagent's Stop, in a turn with a reconciled offer, replaces nothing",
      events: asked + [
        prompt(jobReport, 3), reconciled(4, testsOffer), subagentStop(5, "Searched."), activityOnly(6),
        stop(7, 7, "The job finished."),
      ],
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "an offer reconciled after a subagent's Stop, while the report's turn runs, replaces nothing",
      events: asked + [
        prompt(jobReport, 3), subagentStop(4, "Searched."), reconciled(5, testsOffer), stop(6, 6, "The job finished."),
      ],
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "a job count and activity alone after a subagent's Stop, before the next tool, replace nothing",
      events: asked + [
        prompt(jobReport, 3), reconciled(4, testsOffer), subagentStop(5, "Searched."), event("job", 6, ["count": 1]),
        activityOnly(7), ranTool(8), stop(9, 9, "The job finished."),
      ],
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription:
        "activity alone after a subagent's StopFailure, in a turn with a reconciled offer, replaces nothing",
      events: asked + [
        prompt(jobReport, 3), reconciled(4, testsOffer),
        event("StopFailure", 5, ["error": "rate_limit", "agent_id": "a1"]), activityOnly(6),
        stop(7, 7, "The job finished."),
      ],
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription:
        "activity alone after a subagent's idle prompt, in a turn with a reconciled offer, replaces nothing",
      events: asked + [
        prompt(jobReport, 3), reconciled(4, testsOffer),
        event("Notification", 5, ["notification_type": "idle_prompt", "agent_id": "a1"]), activityOnly(6),
        stop(7, 7, "The job finished."),
      ],
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "a subagent's prompt leaves the parent's ask and its summary",
      events: asked + [subagentPrompt(2)],
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "a subagent's prompt leaves the kept ask",
      events: asked + turn(jobReport, 5, "The job finished.") + [subagentPrompt(6)],
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "a subagent's prompt that looks like a report keeps no ask of its own",
      events: asked + [prompt("Use Postgres.", 3), event("idle", 4), subagentPrompt(5, jobReport)]
        + turn(jobReport, 6, "The tests passed."),
      askReply: "The tests passed.", ref: "stop:6"),
  ]

  static let userAnswer = prompt("Use Postgres.", 6)
  static let sbdMessage = [event("sent", 6, ["by": "sbd", "text": "Continue."]), prompt("Continue.", 6)]
  static let nextReport = turn(jobReport, 11, "The tests passed.")

  /// A prompt that is no report comes after a report's turn kept the ask.
  static let afterAPrompt: [KeptAskSequence] =
    EndWithoutStop.all.map { end in
      KeptAskSequence(
        testDescription: "a report after the user's prompt and \(end.testDescription) keeps the ask again",
        events: reported + [userAnswer, end.at(7)] + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"])
    } + [
      KeptAskSequence(
        testDescription: "the user's prompt without a reply shows the report's reply",
        events: reported + [userAnswer, event("idle", 7)],
        askReply: "The job finished.", ref: "stop:0"),
      KeptAskSequence(
        testDescription: "a report after a peer's prompt without a reply keeps the ask again",
        events: reported + [prompt(peerMessage, 6), event("idle", 7)] + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "a report after sbd's prompt without a reply keeps the ask again",
        events: reported + sbdMessage + [event("idle", 7)] + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription:
          "a report during the user's turn, which ends without a Stop, leaves the ask to the next report",
        events: reported + [userAnswer, prompt(jobReport, 7), event("idle", 8)] + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "a report during the user's turn, which ends without a Stop, shows the ask",
        events: reported + [userAnswer, prompt(jobReport, 7), event("idle", 8)],
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "two turns without a Stop, the user's and a report's, leave the ask to the next report",
        events: reported + [userAnswer, event("idle", 7), prompt(jobReport, 8), event("idle", 9)] + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "a report's turn without a Stop after the user's turn without a Stop shows the ask",
        events: reported + [userAnswer, event("idle", 7), prompt(jobReport, 8), event("idle", 9)],
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "a reply to the user's prompt drops the kept ask before the next report",
        events: reported + turn("Use Postgres.", 7, "Switched to Postgres.") + nextReport,
        askReply: "The tests passed.", ref: "stop:11"),
      KeptAskSequence(
        testDescription: "a reply to the user's second prompt, after one without a reply, drops the kept ask",
        events: reported + [userAnswer, event("idle", 7)] + turn("Use Postgres.", 9, "Switched to Postgres.")
          + nextReport,
        askReply: "The tests passed.", ref: "stop:11"),
      KeptAskSequence(
        testDescription: "a report's prompt after the user's prompt keeps the ask again before that turn's Stop",
        events: reported + [userAnswer, prompt(jobReport, 7), stop(8, 8, "Switched to Postgres.")],
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "a report's prompt after the user's prompt keeps the ask through the next report",
        events: reported + [userAnswer, prompt(jobReport, 7), stop(8, 8, "Switched to Postgres.")] + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "a Stop that asks, in a turn with the user's prompt and a report, is the new ask",
        events: reported + [userAnswer, prompt(jobReport, 7), stop(8, 8, regionQuestion)],
        askReply: regionQuestion, ref: "stop:8"),
      KeptAskSequence(
        testDescription:
          "an ask reconciled in the user's turn before a report's prompt is the ask that the report keeps",
        events: reported + [userAnswer, reconciled(7, regionQuestion), prompt(jobReport, 8), stop(9, 9, "Done.")],
        askReply: regionQuestion, ref: "stop:0"),
      KeptAskSequence(
        testDescription: "the kept reply reconciled in the user's turn before a report's prompt stays the kept ask",
        events: reported + [userAnswer, reconciled(7, proseQuestion), prompt(jobReport, 8), stop(9, 9, "Done.")],
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "text reconciled in the user's turn before a report's prompt leaves the kept ask",
        events: reported + [
          userAnswer, reconciled(7, "Reading the schema."), prompt(jobReport, 8), stop(9, 9, "Done."),
        ],
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "text reconciled in the user's turn, then that turn's Stop, drops the kept ask",
        events: reported + [userAnswer, reconciled(7, "Reading the schema."), stop(8, 8, "Switched to Postgres.")]
          + nextReport,
        askReply: "The tests passed.", ref: "stop:11"),
      KeptAskSequence(
        testDescription:
          "activity alone after text reconciled in the user's turn, which ends without a Stop, drops nothing",
        events: reported + [userAnswer, reconciled(7, "Reading the schema."), event("idle", 8), activityOnly(9)]
          + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription:
          "a reply reconciled after text reconciled in the user's turn, which ended without a Stop, drops it",
        events: reported + [
          userAnswer, reconciled(7, "Reading the schema."), event("idle", 8), reconciled(9, "Switched to Postgres."),
        ] + nextReport,
        askReply: "The tests passed.", ref: "stop:11"),
      KeptAskSequence(
        testDescription: "a reply reconciled after the user's turn ended without a Stop drops the kept ask",
        events: reported + [userAnswer, event("idle", 7), reconciled(8, "Switched to Postgres.")] + nextReport,
        askReply: "The tests passed.", ref: "stop:11"),
      KeptAskSequence(
        testDescription: "text reconciled in the user's turn, which ends without a Stop, leaves the ask to a report",
        events: reported + [userAnswer, reconciled(7, "Reading the schema."), event("idle", 8)] + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "a reply to the user's prompt that asks is the new ask",
        events: reported + turn("Use Postgres.", 7, regionQuestion),
        askReply: regionQuestion, ref: "stop:7"),
      KeptAskSequence(
        testDescription: "a subagent's Stop in the user's turn, which ends without a Stop, leaves the ask to a report",
        events: reported + [userAnswer, subagentStop(7, "Searched."), event("idle", 8)] + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    ]
}

/// An event that ends the main session's turn and is not a main Stop.
struct EndWithoutStop: CustomTestStringConvertible, Sendable {
  var testDescription: String
  var kind: String
  var fields: [String: JSON] = [:]

  func at(_ t: Int64) -> Event { event(kind, t, fields) }

  static let all: [EndWithoutStop] = [
    EndWithoutStop(testDescription: "Escape", kind: "idle"),
    EndWithoutStop(testDescription: "Interrupt", kind: "Interrupt"),
    EndWithoutStop(testDescription: "StopFailure", kind: "StopFailure", fields: ["error": "rate_limit"]),
    EndWithoutStop(testDescription: "claude's exit", kind: "exited"),
    EndWithoutStop(
      testDescription: "the idle prompt", kind: "Notification", fields: ["notification_type": "idle_prompt"]),
  ]
}

@Suite struct KeptAskSequenceTests {
  @Test(arguments: KeptAskSequence.all + KeptAskSequence.afterAPrompt)
  func theInboxReadsTheAsk(_ row: KeptAskSequence) throws {
    let f = folded(row.events)
    #expect(f.askReply == row.askReply)
    let built = try #require(item(f))
    #expect(built.ref == row.ref)
    if let options = row.options { #expect(built.options.map(\.label) == options) }
  }

  @Test func anAskThatNoStopRecordedHasTheSameRefBeforeTheReport() throws {
    let f = facts([prompt("go", 0), reconciled(1, testsOffer), event("idle", 2)])
    #expect(try #require(item(f)).ref == "stop:0")
  }
}

/// An event that carries `agent_id`, for `SubagentStopTests`.
struct SubagentEvent: CustomTestStringConvertible, Sendable {
  var testDescription: String
  var applied: Event

  static let ends: [SubagentEvent] = [
    SubagentEvent(testDescription: "Stop", applied: subagentStop(9, regionQuestion)),
    SubagentEvent(
      testDescription: "StopFailure", applied: event("StopFailure", 9, ["error": "rate_limit", "agent_id": "a1"])),
    SubagentEvent(
      testDescription: "idle prompt",
      applied: event("Notification", 9, ["notification_type": "idle_prompt", "agent_id": "a1"])),
  ]
  static let all = ends + [SubagentEvent(testDescription: "prompt", applied: subagentPrompt(9))]
}

/// The events before a subagent's Stop, for `aSubagentsStopWritesNoReplyFact`.
struct BeforeSubagentStop: CustomTestStringConvertible, Sendable {
  var testDescription: String
  var events: [Event]

  static let all: [BeforeSubagentStop] = [
    BeforeSubagentStop(testDescription: "nothing", events: []),
    BeforeSubagentStop(testDescription: "a reply and its summary", events: asked),
    BeforeSubagentStop(
      testDescription: "a reply without a summary", events: [prompt("go", 0), stop(1, 1, testsOffer)]),
    BeforeSubagentStop(
      testDescription: "the user's prompt after a reply", events: asked + [prompt("Use Postgres.", 3)]),
    BeforeSubagentStop(testDescription: "a report's prompt after a reply", events: asked + [prompt(jobReport, 3)]),
    BeforeSubagentStop(
      testDescription: "a peer's prompt after a reply", events: asked + [prompt(peerMessage, 3), ranTool(4)]),
    BeforeSubagentStop(
      testDescription: "a reconciled reply", events: [prompt("go", 0), reconciled(1, testsOffer), event("idle", 2)]),
  ]
}

@Suite struct SubagentStopTests {
  @Test(arguments: BeforeSubagentStop.all, SubagentEvent.all)
  func aSubagentsStopWritesNoReplyFact(_ row: BeforeSubagentStop, _ sent: SubagentEvent) {
    let before = facts(row.events)
    var after = before
    after.apply(sent.applied)

    #expect(after.lastReply == before.lastReply)
    #expect(after.promptSinceReply == before.promptSinceReply)
    #expect(after.userPromptSinceReply == before.userPromptSinceReply)
    #expect(after.lastStop == before.lastStop)
    #expect(after.triage == before.triage)
    #expect(after.keptAsk == before.keptAsk)
  }

  /// The user answered, and the turn that their prompt started still runs when a subagent ends.
  @Test(arguments: SubagentEvent.ends)
  func aSubagentsEndLeavesTheMainTurnRunning(_ sent: SubagentEvent) {
    var f = facts(asked + [prompt("Use Postgres.", 3)])
    let before = verdict(f)
    f.apply(sent.applied)

    #expect(f.turnRunning)
    #expect(verdict(f) == before)
  }
}

/// A merge's checks over a session with an approved PR: whether a report's turn kept an ask, whether a second job
/// still runs after the report, whether the next turn runs, and which text the stored approval's digest covers.
struct KeptAskMerge: CustomTestStringConvertible, Sendable {
  enum Approved: Sendable { case nothing, lastReply, bothReplies }
  enum Result: Sendable { case acts, asks, holdsWithMessage, rearms }

  var testDescription: String
  var ask: String?
  var jobRuns = false
  var turnRuns = false
  var approved: Approved
  var result: Result

  static let all: [KeptAskMerge] = [
    KeptAskMerge(testDescription: "no kept ask, the last reply approved", approved: .lastReply, result: .acts),
    KeptAskMerge(testDescription: "no kept ask, nothing approved", approved: .nothing, result: .asks),
    KeptAskMerge(
      testDescription: "a kept question, nothing approved", ask: proseQuestion, approved: .nothing,
      result: .holdsWithMessage),
    KeptAskMerge(
      testDescription: "a kept question, the report approved", ask: proseQuestion, approved: .lastReply,
      result: .holdsWithMessage),
    KeptAskMerge(
      testDescription: "a kept question, both replies approved", ask: proseQuestion, approved: .bothReplies,
      result: .holdsWithMessage),
    KeptAskMerge(
      testDescription: "a kept question and a running job, the report approved", ask: proseQuestion, jobRuns: true,
      approved: .lastReply, result: .holdsWithMessage),
    KeptAskMerge(
      testDescription: "a kept question and a running job, both replies approved", ask: proseQuestion, jobRuns: true,
      approved: .bothReplies, result: .holdsWithMessage),
    KeptAskMerge(
      testDescription: "a kept offer, nothing approved", ask: testsOffer, approved: .nothing,
      result: .holdsWithMessage),
    KeptAskMerge(
      testDescription: "a kept offer, both replies approved", ask: testsOffer, approved: .bothReplies,
      result: .holdsWithMessage),
    KeptAskMerge(
      testDescription: "a kept question while the next report's turn runs", ask: proseQuestion, turnRuns: true,
      approved: .bothReplies, result: .rearms),
  ]
}

/// A prompt after the approved reply, and how its turn ended.
struct UnansweredPrompt: CustomTestStringConvertible, Sendable {
  var testDescription: String
  var ask: String?
  var fromSbd = false
  var prompt: String?
  var end: [Event]
  var acts = false

  static let stopFailure = event("StopFailure", 11, ["error": "rate_limit"])
  static let all: [UnansweredPrompt] = [
    UnansweredPrompt(
      testDescription: "sbd's message about a kept ask, then StopFailure", ask: proseQuestion, fromSbd: true,
      end: [stopFailure]),
    UnansweredPrompt(
      testDescription: "sbd's message about a kept ask, then Escape", ask: proseQuestion, fromSbd: true,
      end: [event("idle", 11)]),
    UnansweredPrompt(
      testDescription: "sbd's message about a kept ask, then Interrupt", ask: proseQuestion, fromSbd: true,
      end: [event("Interrupt", 11)]),
    UnansweredPrompt(
      testDescription: "sbd's message about a kept ask, then claude exits", ask: proseQuestion, fromSbd: true,
      end: [event("exited", 11)]),
    UnansweredPrompt(
      testDescription: "sbd's message about a kept ask, then the idle prompt", ask: proseQuestion, fromSbd: true,
      end: [event("Notification", 11, ["notification_type": "idle_prompt"])]),
    UnansweredPrompt(testDescription: "the user's prompt, then Escape", prompt: "Wait.", end: [event("idle", 11)]),
    UnansweredPrompt(testDescription: "the user's prompt, then StopFailure", prompt: "Wait.", end: [stopFailure]),
    UnansweredPrompt(testDescription: "a peer's prompt, then Escape", prompt: peerMessage, end: [event("idle", 11)]),
    UnansweredPrompt(testDescription: "a job's report, then Escape", prompt: jobReport, end: [event("idle", 11)]),
    UnansweredPrompt(
      testDescription: "a subagent's prompt and its Stop", end: [subagentPrompt(10), subagentStop(11, "Searched.")],
      acts: true),
    UnansweredPrompt(testDescription: "no prompt", end: [], acts: true),
  ]
}

/// A prompt that is neither a job's report nor a subagent's result, sent while an ask is kept, whose turn ends without
/// a main Stop.
struct ReplylessPrompt: CustomTestStringConvertible, Sendable {
  enum Source: String, CaseIterable, Sendable { case sbd, user, peer }

  var source: Source
  /// A report's prompt arrives while the prompt's turn still runs.
  var reportBeforeTheEnd = false
  /// The report after the turn's end ends with a main Stop.
  var nextReportStops = true

  var testDescription: String {
    "\(source.rawValue)'s prompt, \(reportBeforeTheEnd ? "a report before its turn ends, " : "")"
      + "then a report that ends \(nextReportStops ? "with" : "without") a Stop"
  }

  static let all: [ReplylessPrompt] = Source.allCases.flatMap { source in
    [
      ReplylessPrompt(source: source),
      ReplylessPrompt(source: source, reportBeforeTheEnd: true),
      ReplylessPrompt(source: source, nextReportStops: false),
    ]
  }
}

@Suite struct KeptAskMergeTests {
  static let report = "The tests passed."

  static func input(_ row: KeptAskMerge) throws -> MergeGuard.Input {
    var input = try MergeGuardTests.passing()
    var f = try MergeGuardTests.readyFacts(reply: row.ask ?? "Started the jobs.")
    var events = turn(jobReport, 5, report)
    if row.jobRuns { events.append(event("job", 6, ["count": 1])) }
    if row.turnRuns { events.append(prompt(jobReport, 7)) }
    for e in events { f.apply(e) }
    input.facts = f
    input.verdict = Attention.evaluate(session(), f, now: 8)
    let text: String? =
      switch row.approved {
      case .nothing: nil
      case .lastReply: report
      case .bothReplies: (row.ask.map { $0 + "\n\n" } ?? "") + report
      }
    input.approval = text.map {
      MergeGuard.Approval(head: MergeGuardTests.head, replyDigest: MergeGuard.replyDigest($0))
    }
    return input
  }

  /// A reply that asks leaves an approved PR Ready to merge, so the merge's checks reach the kept ask.
  @Test(arguments: KeptAskMerge.all)
  func aMergeHoldsWhileAnAskIsKept(_ row: KeptAskMerge) throws {
    let input = try Self.input(row)
    #expect((input.facts.keptAsk != nil) == (row.ask != nil))
    #expect((input.verdict?.state == .readyToMerge) == !row.turnRuns, "\(String(describing: input.verdict))")

    let verdict = MergeGuard.check(input)

    let result: KeptAskMerge.Result? =
      if verdict.acts {
        .acts
      } else if verdict.asksForJudgment {
        .asks
      } else if verdict.rearms {
        .rearms
      } else if verdict.holdMessage != nil {
        .holdsWithMessage
      } else {
        nil
      }
    #expect(result == row.result, "\(verdict)")
    // The checks that read no live PR give the same hold, so `runMerge` makes no live read for it.
    if row.result == .holdsWithMessage {
      #expect(
        MergeGuard.checkFacts(mergeRepos: input.mergeRepos, verdict: input.verdict, facts: input.facts) == verdict)
      #expect(verdict.holdMessage == MergeGuard.keptAskMessage(42))
      #expect(verdict.holdMessageKey == "kept:5", "\(verdict)")
    }
  }

  /// The last reply is approved, and a later prompt's turn ended without a main Stop, so no reply answers that
  /// prompt. The merge holds and sends nothing.
  @Test(arguments: UnansweredPrompt.all)
  func aMergeHoldsWhileAPromptHasNoReply(_ row: UnansweredPrompt) throws {
    var input = try Self.input(KeptAskMerge(testDescription: "", ask: row.ask, approved: .lastReply, result: .acts))
    var events: [Event] = []
    if row.fromSbd {
      let message = try #require(MergeGuard.check(input).holdMessage)
      events = [event("sent", 9, ["by": "sbd", "text": .string(message)]), prompt(message, 10)]
    } else if let text = row.prompt {
      events = [prompt(text, 10)]
    }
    for e in events + row.end { input.facts.apply(e) }
    input.verdict = Attention.evaluate(session(), input.facts, now: 20)
    #expect(input.facts.lastReply == Self.report)
    #expect(input.verdict?.state == .readyToMerge, "\(String(describing: input.verdict))")

    let verdict = MergeGuard.check(input)

    #expect(verdict.acts == row.acts, "\(verdict)")
    if !row.acts {
      #expect(verdict.holds, "\(verdict)")
      #expect(verdict.holdMessage == nil, "\(verdict)")
      #expect(
        MergeGuard.checkFacts(mergeRepos: input.mergeRepos, verdict: input.verdict, facts: input.facts) == verdict)
    }
  }

  /// The ask is kept and the report approved. A prompt that is no report follows, and its turn ends without a main
  /// Stop. A later report's Stop is no reply to that prompt, so the merge holds on the kept ask again.
  @Test(arguments: ReplylessPrompt.all, EndWithoutStop.all)
  func aReportsReplyAfterAPromptWithoutAReplyHoldsTheMerge(_ row: ReplylessPrompt, _ end: EndWithoutStop) throws {
    var input = try Self.input(
      KeptAskMerge(testDescription: "", ask: proseQuestion, approved: .lastReply, result: .acts))
    let first = MergeGuard.check(input)
    let key = try #require(first.holdMessageKey)
    let message = try #require(first.holdMessage)
    var events = Self.prompted(by: row.source, message)
    if row.reportBeforeTheEnd { events.append(prompt(jobReport, 11)) }
    events.append(end.at(12))
    for e in events { input.facts.apply(e) }
    input.verdict = Attention.evaluate(session(), input.facts, now: 13)
    let unanswered = MergeGuard.check(input)
    #expect(unanswered.holds, "\(unanswered)")
    // The report's prompt keeps the ask again at once, because sbd records an Escape as `idle` only later.
    #expect(unanswered.holdMessage == (row.reportBeforeTheEnd ? message : nil), "\(unanswered)")
    #expect(unanswered.holdMessageKey == (row.reportBeforeTheEnd ? "kept:11" : nil), "\(unanswered)")
    #expect(input.facts.askReply == (row.reportBeforeTheEnd ? proseQuestion : Self.report))

    if row.nextReportStops {
      for e in turn(jobReport, 14, "All tests passed.") { input.facts.apply(e) }
    } else {
      for e in [prompt(jobReport, 14), event("idle", 15)] { input.facts.apply(e) }
    }
    input.verdict = Attention.evaluate(session(), input.facts, now: 16)
    #expect(input.verdict?.state == .readyToMerge, "\(String(describing: input.verdict))")

    let verdict = MergeGuard.check(input)

    #expect(verdict.holdMessage == message, "\(verdict)")
    #expect(key == "kept:5")
    #expect(verdict.holdMessageKey == (row.reportBeforeTheEnd ? "kept:11" : "kept:14"), "\(verdict)")
    #expect(MergeGuard.checkFacts(mergeRepos: input.mergeRepos, verdict: input.verdict, facts: input.facts) == verdict)
    #expect(input.facts.askReply == proseQuestion)
  }

  /// The events of a prompt from `source` that is no report, sent at 10 about the hold's `message`.
  static func prompted(by source: ReplylessPrompt.Source, _ message: String) -> [Event] {
    switch source {
    case .sbd: [event("sent", 9, ["by": "sbd", "text": .string(message)]), prompt(message, 10)]
    case .user: [prompt("Use Postgres.", 10)]
    case .peer: [prompt(peerMessage, 10)]
    }
  }

  /// A main Stop replies to the prompt, so the kept ask goes, and a later report's Stop reaches the reply check.
  @Test(arguments: ReplylessPrompt.Source.allCases)
  func aReplyToAPromptEndsTheHoldOnTheKeptAsk(_ source: ReplylessPrompt.Source) throws {
    var input = try Self.input(
      KeptAskMerge(testDescription: "", ask: proseQuestion, approved: .lastReply, result: .acts))
    let message = try #require(MergeGuard.check(input).holdMessage)
    let events =
      Self.prompted(by: source, message) + [stop(12, 12, "That question no longer applies. Nothing is open.")]
      + turn(jobReport, 14, "All tests passed.")
    for e in events { input.facts.apply(e) }
    input.verdict = Attention.evaluate(session(), input.facts, now: 16)

    let verdict = MergeGuard.check(input)

    #expect(verdict.asksForJudgment, "\(verdict)")
    #expect(input.facts.askReply == "All tests passed.")
  }

  /// Escape ends the prompt's turn, and Claude sends no event for it. sbd records `idle` 10 to 60 s later, so a
  /// report's prompt and its Stop can come first. That Stop is no reply to the prompt.
  @Test(arguments: ReplylessPrompt.Source.allCases)
  func aReportsStopBeforeSbdRecordsAnEscapeHoldsTheMerge(_ source: ReplylessPrompt.Source) throws {
    var input = try Self.input(
      KeptAskMerge(testDescription: "", ask: proseQuestion, approved: .lastReply, result: .acts))
    let message = try #require(MergeGuard.check(input).holdMessage)
    let events = Self.prompted(by: source, message) + [prompt(jobReport, 11), stop(12, 12, "All tests passed.")]
    for e in events { input.facts.apply(e) }
    input.verdict = Attention.evaluate(session(), input.facts, now: 13)
    #expect(input.verdict?.state == .readyToMerge, "\(String(describing: input.verdict))")

    let verdict = MergeGuard.check(input)

    #expect(verdict.holdMessage == message, "\(verdict)")
    #expect(verdict.holdMessageKey == "kept:11", "\(verdict)")
    #expect(MergeGuard.checkFacts(mergeRepos: input.mergeRepos, verdict: input.verdict, facts: input.facts) == verdict)
    #expect(input.facts.askReply == proseQuestion)
  }

  /// Text that a `reconciled` event carries while the prompt's turn runs is no reply to the prompt. The turn ends
  /// without a Stop, so the merge holds, and the next report keeps the ask again.
  @Test(arguments: ReplylessPrompt.Source.allCases, EndWithoutStop.all)
  func textReconciledInAPromptsTurnIsNoReplyToIt(_ source: ReplylessPrompt.Source, _ end: EndWithoutStop) throws {
    var input = try Self.input(
      KeptAskMerge(testDescription: "", ask: proseQuestion, approved: .lastReply, result: .acts))
    let message = try #require(MergeGuard.check(input).holdMessage)
    for e in Self.prompted(by: source, message) + [reconciled(11, "Reading the schema."), end.at(12)] {
      input.facts.apply(e)
    }
    input.verdict = Attention.evaluate(session(), input.facts, now: 13)
    let unanswered = MergeGuard.check(input)
    #expect(unanswered.holds, "\(unanswered)")
    #expect(unanswered.holdMessage == nil, "\(unanswered)")

    for e in turn(jobReport, 14, "All tests passed.") { input.facts.apply(e) }
    input.verdict = Attention.evaluate(session(), input.facts, now: 16)

    let verdict = MergeGuard.check(input)

    #expect(verdict.holdMessage == message, "\(verdict)")
    #expect(verdict.holdMessageKey == "kept:14", "\(verdict)")
    #expect(input.facts.askReply == proseQuestion)
  }

  static let keptQuestion = KeptAskMerge(testDescription: "", ask: proseQuestion, approved: .nothing, result: .acts)

  /// `Service.finish` sends a hold's message when its key differs from the key of the last message sent. The key is
  /// the time of the report's prompt that kept the ask.
  @Test func theMessageHasOneKeyPerKeptAsk() throws {
    var input = try Self.input(Self.keptQuestion)
    let key = try #require(MergeGuard.check(input).holdMessageKey)

    for e in turn(jobReport, 9, "The second job finished.") { input.facts.apply(e) }
    input.verdict = Attention.evaluate(session(), input.facts, now: 10)
    #expect(MergeGuard.check(input).holdMessageKey == key)

    // The user's prompt drops the kept ask, and its turn asks again. The next report keeps that ask.
    for e in turn("Use Postgres.", 11, regionQuestion) + turn(jobReport, 13, Self.report) { input.facts.apply(e) }
    input.verdict = Attention.evaluate(session(), input.facts, now: 14)
    let next = try #require(MergeGuard.check(input).holdMessageKey)
    #expect(next != key)
    #expect(next == "kept:13")
  }

  /// A reconciliation recovers the same offer twice, each time in a turn that ends without a Stop, and a report keeps
  /// each one.
  @Test func twoKeptAsksWithTheSameTextThatNoStopRecordedHaveTwoKeys() throws {
    var input = try Self.input(KeptAskMerge(testDescription: "", approved: .nothing, result: .acts))
    var keys: [String] = []
    for t: Int64 in [20, 40] {
      let events =
        turn("Go on.", t, "Done.") + [prompt("go", t + 2), reconciled(t + 3, testsOffer), event("idle", t + 4)]
        + turn(jobReport, t + 6, Self.report)
      for e in events { input.facts.apply(e) }
      input.verdict = Attention.evaluate(session(), input.facts, now: t + 7)
      #expect(input.facts.keptAsk?.reply == testsOffer)
      #expect(input.facts.keptAsk?.stop == 0)
      keys.append(try #require(MergeGuard.check(input).holdMessageKey))
      #expect(MergeGuard.check(input).holdMessageKey == keys.last)
    }

    #expect(keys == ["kept:26", "kept:46"])
  }

  /// sbd's message starts a turn whose prompt is no job report, so the kept ask goes, and the merge's checks reach the
  /// question about the reply to that message.
  @Test func sbdsMessageDropsTheKeptAskAndTheNextReplyGoesToTheReplyCheck() throws {
    var input = try Self.input(Self.keptQuestion)
    let message = try #require(MergeGuard.check(input).holdMessage)
    #expect(!Attention.isSubagentResult(message))
    #expect(!message.contains("\u{2014}") && !message.contains("\u{2013}"))

    input.facts.apply(event("sent", 9, ["by": "sbd", "text": .string(message)]))
    input.facts.apply(prompt(message, 10))
    #expect(input.facts.askReply == Self.report)
    input.verdict = Attention.evaluate(session(), input.facts, now: 11)
    #expect(MergeGuard.check(input).rearms)

    input.facts.apply(stop(12, 12, "That question no longer applies. Nothing is open."))
    #expect(input.facts.keptAsk == nil)
    input.verdict = Attention.evaluate(session(), input.facts, now: 13)
    #expect(input.verdict?.state == .readyToMerge)
    #expect(MergeGuard.check(input).asksForJudgment)
    #expect(MergeGuard.replyGate(input)?.replyDigest == MergeGuard.replyDigest(input.facts.lastReply))
  }
}
