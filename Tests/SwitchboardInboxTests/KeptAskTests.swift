import Foundation
import Testing

@testable import SwitchboardCore

let jobReport = "<task-notification>\n<status>completed</status>\n</task-notification>"
let subagentResult = "<agent-message from=\"reviewer\">\nNo findings.\n</agent-message>"
let databaseOptions: [JSON] = [postgres, ["label": "SQLite", "message": "Use SQLite."]]

/// A main prompt. Its id is `t`, because a kept ask's message key is the id of a report's prompt.
private func prompt(_ text: String, _ t: Int64) -> Event {
  Event(id: t, session: "s1", t: t, kind: "UserPromptSubmit", data: ["prompt": .string(text)])
}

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

  @Test func aReportAfterTheUsersPromptKeepsNothing() {
    // The user's prompt ends without a Stop, as Escape does. The prompt itself settles the question.
    let f = facts(asked + [prompt("Use Postgres.", 3), event("idle", 4)] + turn(jobReport, 5, "The job finished."))
    #expect(f.lastAsk == nil)
    #expect(f.askReply == "The job finished.")
  }

  /// A report's reply is no reply to another session's message or to sbd's message, so the ask stays for it to keep.
  @Test(arguments: [
    [prompt(peerMessage, 3)], [event("sent", 2, ["by": "sbd", "text": "Continue."]), prompt("Continue.", 3)],
  ])
  func aReportAfterAPromptThatIsNotTheUsersKeepsTheAsk(_ sent: [Event]) {
    let f = facts(asked + sent + [event("idle", 4)] + turn(jobReport, 5, "The job finished."))
    #expect(f.keptAsk != nil)
    #expect(f.askReply == proseQuestion)
  }

  @Test func anImportedReplyThatAsksIsKeptAfterAReport() throws {
    let imported = event("imported", 0, ["lastReply": .string(proseQuestion), "hasReplies": true])
    let before = facts([imported])
    let f = facts([imported] + turn(jobReport, 5, "The job finished."))
    #expect(f.askReply == proseQuestion)
    #expect(try #require(item(f)).ref == (try #require(item(before)).ref))
    #expect(
      facts([event("imported", 0, ["lastReply": "Done."])] + turn(jobReport, 5, "The job finished.")).lastAsk == nil)
    #expect(facts(reported + [event("imported", 9, ["lastReply": "Done."])]).lastAsk == nil)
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

/// A reply that sbd read from the transcript. Its id is `t`, because the reply's item takes the event's id as its ref.
private func reconciled(_ t: Int64, _ reply: String) -> Event {
  event("reconciled", t, ["lastReply": .string(reply), "lastActivity": .number(Double(t))], id: t)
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

/// A main Stop that carries no reply text.
struct EmptyStop: CustomTestStringConvertible, Sendable {
  var testDescription: String
  var fields: [String: JSON]

  func at(_ id: Int64) -> Event { Event(id: id, session: "s1", t: id, kind: "Stop", data: .object(fields)) }

  static let all: [EmptyStop] = [
    EmptyStop(testDescription: "no message", fields: [:]),
    EmptyStop(testDescription: "a null message", fields: ["last_assistant_message": .null]),
    EmptyStop(testDescription: "an empty message", fields: ["last_assistant_message": ""]),
    EmptyStop(testDescription: "a blank message", fields: ["last_assistant_message": " \n"]),
  ]
}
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
      testDescription: "the kept reply reconciled in a report's turn that ends without a Stop stays",
      events: asked + [prompt(jobReport, 3), reconciled(4, proseQuestion), event("idle", 5)],
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "an ask reconciled after the report's turn replaces the kept ask",
      events: asked + turn(jobReport, 5, "Done.") + [reconciled(6, regionQuestion)],
      askReply: regionQuestion, ref: "stop:6"),
    KeptAskSequence(
      testDescription: "an ask reconciled with no prompt since the last ask is kept without that ask's summary",
      events: asked + [reconciled(3, testsOffer)] + turn(jobReport, 5, "Done."),
      askReply: testsOffer, ref: "stop:3", options: ["Yes", "No"]),
    KeptAskSequence(
      testDescription: "an ask reconciled after a Stop without text keeps its own summary after a report",
      events: [
        prompt("go", 0), stop(1, 1, ""), reconciled(3, proseQuestion), triageEvent(3, options: databaseOptions),
      ] + turn(jobReport, 5, "Done."),
      askReply: proseQuestion, ref: "stop:3", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "an imported ask keeps its ref after a report",
      events: [
        event("imported", 3, ["lastReply": .string(testsOffer), "hasReplies": true], id: 3)
      ] + turn(jobReport, 5, "Done."),
      askReply: testsOffer, ref: "stop:3", options: ["Yes", "No"]),
    KeptAskSequence(
      testDescription: "a peer's turn that ends without a Stop leaves the ask for a report to keep",
      events: asked + [prompt(peerMessage, 3), event("idle", 4)] + turn(jobReport, 5, "The tests passed."),
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "sbd's own turn that ends without a Stop leaves the ask for a report to keep",
      events: asked + [event("sent", 2, ["by": "sbd", "text": "Continue."]), prompt("Continue.", 3), event("idle", 4)]
        + turn(jobReport, 5, "The tests passed."),
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "a report's turn that ends without a Stop keeps the ask for the next report",
      events: asked + [prompt(jobReport, 3), event("idle", 4)] + turn(jobReport, 5, "The tests passed."),
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "an ask reconciled after a turn ended without a Stop keeps its ref after a report",
      events: [prompt("go", 0), event("idle", 1), reconciled(2, testsOffer)]
        + turn(subagentResult, 5, "The reviewer found nothing."),
      askReply: testsOffer, ref: "stop:2"),
    KeptAskSequence(
      testDescription: "a subagent's ask in a report's turn that ends without a Stop replaces nothing",
      events: asked + [prompt(jobReport, 3), subagentStop(4, regionQuestion), ranTool(5), event("idle", 6)],
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    KeptAskSequence(
      testDescription: "a subagent's ask in a later report's turn that ends without a Stop replaces nothing",
      events: reported + [prompt(jobReport, 7), subagentStop(8, regionQuestion), ranTool(9), event("idle", 10)],
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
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
      testDescription: "a subagent's ask after a peer's prompt is not the ask that a report keeps",
      events: asked + [prompt(peerMessage, 3), subagentStop(4, regionQuestion), event("idle", 5)]
        + turn(jobReport, 6, "The tests passed."),
      askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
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
      testDescription: "a subagent's prompt that looks like a report shows no kept ask after a peer's prompt",
      events: reported + [peerPrompt, subagentPrompt(7, jobReport), event("idle", 8)],
      askReply: "The job finished.", ref: "stop:5"),
  ]

  /// A Stop without text clears `lastReply`, so a reconciliation then carries the transcript's last text again.
  static let readAgain: [KeptAskSequence] =
    EmptyStop.all.flatMap { empty in
      [
        KeptAskSequence(
          testDescription: "the question read again after a report's Stop with \(empty.testDescription) is no new ask",
          events: asked + [prompt(jobReport, 3), empty.at(4), reconciled(5, proseQuestion)],
          askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
        KeptAskSequence(
          testDescription:
            "a report's reply read again after the next report's Stop with \(empty.testDescription) keeps the ask",
          events: reported + [prompt(jobReport, 7), empty.at(8), reconciled(9, "The job finished.")],
          askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
        KeptAskSequence(
          testDescription:
            "a report's reply read again after a peer's Stop with \(empty.testDescription) leaves the ask to keep",
          events: reported + [peerPrompt, empty.at(7), reconciled(8, "The job finished.")] + nextReport,
          askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
        KeptAskSequence(
          testDescription:
            "the question read again after the user's answer and a Stop with \(empty.testDescription) is no ask",
          events: asked + [prompt("Use Postgres.", 3), empty.at(4), reconciled(5, proseQuestion)] + nextReport,
          askReply: "The tests passed.", ref: "stop:11"),
        KeptAskSequence(
          testDescription:
            "a plain question read again after a peer's Stop with \(empty.testDescription) is the ask a report keeps",
          events: asked + [prompt(peerMessage, 3), empty.at(4), reconciled(5, proseQuestion)] + nextReport,
          askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      ]
    } + [
      KeptAskSequence(
        testDescription: "a new reply reconciled after sbd's turn ended without a Stop drops the kept ask",
        events: reported + sbdMessage + [event("idle", 7), reconciled(8, "Nothing is open.")],
        askReply: "Nothing is open.", ref: "stop:8")
    ]

  static let userAnswer = prompt("Use Postgres.", 6)
  static let peerPrompt = prompt(peerMessage, 6)
  static let sbdMessage = [event("sent", 6, ["by": "sbd", "text": "Continue."]), prompt("Continue.", 6)]
  static let nextReport = turn(jobReport, 11, "The tests passed.")

  /// A prompt that is no report comes after a report's turn kept the ask.
  static let afterAPrompt: [KeptAskSequence] =
    EndWithoutStop.all.map { end in
      KeptAskSequence(
        testDescription: "a report after a peer's prompt and \(end.testDescription) keeps the ask again",
        events: reported + [peerPrompt, end.at(7)] + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"])
    }
    + EmptyStop.all.map { empty in
      KeptAskSequence(
        testDescription:
          "a report after a peer's prompt and a Stop with \(empty.testDescription) keeps the ask again",
        events: reported + [peerPrompt, empty.at(7)] + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"])
    }
    + EndWithoutStop.all.map { end in
      KeptAskSequence(
        testDescription: "a report after the user's prompt and \(end.testDescription) keeps nothing",
        events: reported + [userAnswer, end.at(7)] + nextReport,
        askReply: "The tests passed.", ref: "stop:11")
    }
    + EmptyStop.all.map { empty in
      KeptAskSequence(
        testDescription: "a report after the user's prompt and a Stop with \(empty.testDescription) keeps nothing",
        events: reported + [userAnswer, empty.at(7)] + nextReport,
        askReply: "The tests passed.", ref: "stop:11")
    }
    + EmptyStop.all.map { empty in
      KeptAskSequence(
        testDescription: "a report's turn that ends at a Stop with \(empty.testDescription) keeps the ask",
        events: asked + [prompt(jobReport, 3), empty.at(5)],
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"])
    } + [
      KeptAskSequence(
        testDescription: "the user's prompt without a reply shows the report's reply",
        events: reported + [userAnswer, event("idle", 7)],
        askReply: "The job finished.", ref: "stop:5"),
      KeptAskSequence(
        testDescription: "a report's prompt after the user's prompt keeps nothing at that turn's Stop",
        events: reported + [userAnswer, prompt(jobReport, 7), stop(8, 8, "Switched to Postgres.")],
        askReply: "Switched to Postgres.", ref: "stop:8"),
      KeptAskSequence(
        testDescription: "an acknowledgment of the kept ask leaves it for a later report to keep",
        events: reported + [event("ack", 6)] + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "a peer's prompt without a reply shows the report's reply",
        events: reported + [peerPrompt, event("idle", 7)],
        askReply: "The job finished.", ref: "stop:5"),
      KeptAskSequence(
        testDescription: "a report after sbd's prompt without a reply keeps the ask again",
        events: reported + sbdMessage + [event("idle", 7)] + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription:
          "a report during a peer's turn, which ends without a Stop, leaves the ask to the next report",
        events: reported + [peerPrompt, prompt(jobReport, 7), event("idle", 8)] + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "a report during a peer's turn, which ends without a Stop, shows the ask",
        events: reported + [peerPrompt, prompt(jobReport, 7), event("idle", 8)],
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "two turns without a Stop, a peer's and a report's, leave the ask to the next report",
        events: reported + [peerPrompt, event("idle", 7), prompt(jobReport, 8), event("idle", 9)] + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "a report's turn without a Stop after a peer's turn without a Stop shows the ask",
        events: reported + [peerPrompt, event("idle", 7), prompt(jobReport, 8), event("idle", 9)],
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
        testDescription: "a report's prompt after a peer's prompt keeps the ask again before that turn's Stop",
        events: reported + [peerPrompt, prompt(jobReport, 7), stop(8, 8, "Switched to Postgres.")],
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "a report's prompt after a peer's prompt keeps the ask through the next report",
        events: reported + [peerPrompt, prompt(jobReport, 7), stop(8, 8, "Switched to Postgres.")] + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "a Stop that asks, in a turn with a peer's prompt and a report, is the new ask",
        events: reported + [peerPrompt, prompt(jobReport, 7), stop(8, 8, regionQuestion)],
        askReply: regionQuestion, ref: "stop:8"),
      KeptAskSequence(
        testDescription: "the kept reply reconciled in a peer's turn before a report's prompt stays the kept ask",
        events: reported + [peerPrompt, reconciled(7, proseQuestion), prompt(jobReport, 8), stop(9, 9, "Done.")],
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "text reconciled in a peer's turn before a report's prompt leaves the kept ask",
        events: reported + [
          peerPrompt, reconciled(7, "Reading the schema."), prompt(jobReport, 8), stop(9, 9, "Done."),
        ],
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "text reconciled in a peer's turn, then that turn's Stop, drops the kept ask",
        events: reported + [peerPrompt, reconciled(7, "Reading the schema."), stop(8, 8, "Switched to Postgres.")]
          + nextReport,
        askReply: "The tests passed.", ref: "stop:11"),
      KeptAskSequence(
        testDescription:
          "activity alone after text reconciled in a peer's turn, which ends without a Stop, drops nothing",
        events: reported + [peerPrompt, reconciled(7, "Reading the schema."), event("idle", 8), activityOnly(9)]
          + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription:
          "a reply reconciled after text reconciled in a peer's turn, which ended without a Stop, drops it",
        events: reported + [
          peerPrompt, reconciled(7, "Reading the schema."), event("idle", 8), reconciled(9, "Switched to Postgres."),
        ] + nextReport,
        askReply: "The tests passed.", ref: "stop:11"),
      KeptAskSequence(
        testDescription: "a reply reconciled after a peer's turn ended without a Stop drops the kept ask",
        events: reported + [peerPrompt, event("idle", 7), reconciled(8, "Switched to Postgres.")] + nextReport,
        askReply: "The tests passed.", ref: "stop:11"),
      KeptAskSequence(
        testDescription: "text reconciled in a peer's turn, which ends without a Stop, leaves the ask to a report",
        events: reported + [peerPrompt, reconciled(7, "Reading the schema."), event("idle", 8)] + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
      KeptAskSequence(
        testDescription: "a reply to the user's prompt that asks is the new ask",
        events: reported + turn("Use Postgres.", 7, regionQuestion),
        askReply: regionQuestion, ref: "stop:7"),
      KeptAskSequence(
        testDescription: "a subagent's Stop in a peer's turn, which ends without a Stop, leaves the ask to a report",
        events: reported + [peerPrompt, subagentStop(7, "Searched."), event("idle", 8)] + nextReport,
        askReply: proseQuestion, ref: "stop:1", options: ["Postgres", "SQLite"]),
    ]
}

/// An event that ends the main session's turn and is not a main Stop.
struct EndWithoutStop: CustomTestStringConvertible, Sendable {
  var testDescription: String
  var kind: String
  var fields: [String: JSON] = [:]

  func at(_ t: Int64) -> Event { Event(id: t, session: "s1", t: t, kind: kind, data: .object(fields)) }

  static let all: [EndWithoutStop] = [
    EndWithoutStop(testDescription: "Escape", kind: "idle"),
    EndWithoutStop(testDescription: "Interrupt", kind: "Interrupt"),
    EndWithoutStop(testDescription: "StopFailure", kind: "StopFailure", fields: ["error": "server_error"]),
    EndWithoutStop(testDescription: "claude's exit", kind: "exited"),
    EndWithoutStop(
      testDescription: "the idle prompt", kind: "Notification", fields: ["notification_type": "idle_prompt"]),
  ]
}

@Suite struct KeptAskSequenceTests {
  @Test(arguments: KeptAskSequence.all + KeptAskSequence.afterAPrompt + KeptAskSequence.readAgain)
  func theInboxReadsTheAsk(_ row: KeptAskSequence) throws {
    let f = folded(row.events)
    #expect(f.askReply == row.askReply)
    let built = try #require(item(f))
    #expect(built.ref == row.ref)
    if let options = row.options { #expect(built.options.map(\.label) == options) }
  }

  /// No report follows the question, so the facts read as they do without a kept ask.
  @Test(arguments: EmptyStop.all)
  func aStopWithoutTextAfterAPlainQuestionOpensNoAsk(_ empty: EmptyStop) {
    let f = facts(asked + [prompt("Use Postgres.", 3), empty.at(4)])
    #expect(f.openAsk == nil)
    #expect(f.keptAsk == nil)
    #expect(f.askReply == f.lastReply)
    #expect(f.askReply != proseQuestion)
  }

  @Test func anAskThatNoStopRecordedHasTheSameRefBeforeTheReport() throws {
    let f = facts([prompt("go", 0), reconciled(1, testsOffer), event("idle", 2)])
    #expect(try #require(item(f)).ref == "stop:1")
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
    #expect(after.lastAsk == before.lastAsk)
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

  static let stopFailure = event("StopFailure", 11, ["error": "server_error"])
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
  enum Source: String, CaseIterable, Sendable {
    case sbd, user, peer

    /// The user's own prompt drops the ask outright, so only these leave it for a later report.
    static let notTheUser: [Source] = [.sbd, .peer]
  }

  var source: Source
  /// A report's prompt arrives while the prompt's turn still runs.
  var reportBeforeTheEnd = false
  /// The report after the turn's end ends with a main Stop.
  var nextReportStops = true

  var testDescription: String {
    "\(source.rawValue)'s prompt, \(reportBeforeTheEnd ? "a report before its turn ends, " : "")"
      + "then a report that ends \(nextReportStops ? "with" : "without") a Stop"
  }

  static let all: [ReplylessPrompt] = Source.notTheUser.flatMap { source in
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

  /// A usage limit that ends the prompt's turn moves the session to Needs you, so the merge waits for Ready to merge
  /// again. sbd sends no message, because the account can't answer one.
  @Test(arguments: ReplylessPrompt.Source.allCases)
  func aUsageLimitAfterAPromptRearmsTheMerge(_ source: ReplylessPrompt.Source) throws {
    var input = try Self.input(
      KeptAskMerge(testDescription: "", ask: proseQuestion, approved: .lastReply, result: .acts))
    let message = try #require(MergeGuard.check(input).holdMessage)
    for e in Self.prompted(by: source, message) + [event("StopFailure", 12, ["error": "rate_limit"])] {
      input.facts.apply(e)
    }
    input.verdict = Attention.evaluate(session(), input.facts, now: 13)
    #expect(input.verdict?.state == .needsYou, "\(String(describing: input.verdict))")

    let verdict = MergeGuard.check(input)

    #expect(verdict.rearms, "\(verdict)")
    #expect(!verdict.acts, "\(verdict)")
    #expect(verdict.holdMessage == nil, "\(verdict)")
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
    // The report's prompt shows the kept ask again at once, because sbd records an Escape as `idle` only later. The
    // turn's end after a report's prompt keeps the ask, so the message goes again.
    #expect(unanswered.holdMessage == (row.reportBeforeTheEnd ? message : nil), "\(unanswered)")
    #expect(unanswered.holdMessageKey == (row.reportBeforeTheEnd ? "kept:11" : nil), "\(unanswered)")
    #expect(input.facts.askReply == (row.reportBeforeTheEnd ? proseQuestion : Self.report))

    if row.nextReportStops {
      for e in turn(jobReport, 14, "All tests passed.") { input.facts.apply(e) }
    } else {
      for e in [prompt(jobReport, 14), EndWithoutStop.all[0].at(15)] { input.facts.apply(e) }
    }
    input.verdict = Attention.evaluate(session(), input.facts, now: 16)
    #expect(input.verdict?.state == .readyToMerge, "\(String(describing: input.verdict))")

    let verdict = MergeGuard.check(input)

    #expect(verdict.holdMessage == message, "\(verdict)")
    #expect(key == "kept:5")
    #expect(verdict.holdMessageKey == "kept:14", "\(verdict)")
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

  /// A Stop without text is no reply to the prompt, so the kept ask stays. The merge holds and sends nothing until a
  /// report's reply leaves the ask in place again.
  @Test(arguments: ReplylessPrompt.Source.notTheUser, EmptyStop.all)
  func aStopWithoutTextIsNoReplyToAPrompt(_ source: ReplylessPrompt.Source, _ empty: EmptyStop) throws {
    var input = try Self.input(
      KeptAskMerge(testDescription: "", ask: proseQuestion, approved: .lastReply, result: .acts))
    let message = try #require(MergeGuard.check(input).holdMessage)
    for e in Self.prompted(by: source, message) + [empty.at(12)] { input.facts.apply(e) }
    input.verdict = Attention.evaluate(session(), input.facts, now: 13)
    #expect(input.verdict?.state == .readyToMerge, "\(String(describing: input.verdict))")
    let unanswered = MergeGuard.check(input)
    #expect(unanswered.holds, "\(unanswered)")
    #expect(unanswered.holdMessage == nil, "\(unanswered)")

    for e in turn(jobReport, 14, "All tests passed.") { input.facts.apply(e) }
    input.verdict = Attention.evaluate(session(), input.facts, now: 16)

    let verdict = MergeGuard.check(input)

    #expect(verdict.holdMessage == message, "\(verdict)")
    #expect(verdict.holdMessageKey == "kept:14", "\(verdict)")
    #expect(MergeGuard.checkFacts(mergeRepos: input.mergeRepos, verdict: input.verdict, facts: input.facts) == verdict)
    #expect(input.facts.askReply == proseQuestion)
  }

  /// A Stop without text clears `lastReply`. A reconciliation then carries the transcript's last text, which is the
  /// report's reply from before the prompt, so it is no reply to the prompt.
  @Test(arguments: ReplylessPrompt.Source.notTheUser, EmptyStop.all)
  func aReplyReadAgainAfterAStopWithoutTextIsNoReplyToAPrompt(
    _ source: ReplylessPrompt.Source, _ empty: EmptyStop
  ) throws {
    var input = try Self.input(
      KeptAskMerge(testDescription: "", ask: proseQuestion, approved: .lastReply, result: .acts))
    let message = try #require(MergeGuard.check(input).holdMessage)
    for e in Self.prompted(by: source, message) + [empty.at(12), reconciled(13, Self.report)] { input.facts.apply(e) }
    input.verdict = Attention.evaluate(session(), input.facts, now: 14)
    #expect(input.verdict?.state == .readyToMerge, "\(String(describing: input.verdict))")

    let verdict = MergeGuard.check(input)

    #expect(verdict.holds, "\(verdict)")
    #expect(verdict.holdMessage == nil, "\(verdict)")
    #expect(input.facts.keptAsk?.reply == proseQuestion)
  }

  /// Two reports' turns left the ask in place with different replies. The transcript ends at the second one, so its
  /// text read again after a later Stop without text is no reply to the prompt.
  @Test(arguments: ReplylessPrompt.Source.notTheUser, EmptyStop.all)
  func theNewestReplyReadAgainAfterTwoReportsIsNoReplyToAPrompt(
    _ source: ReplylessPrompt.Source, _ empty: EmptyStop
  ) throws {
    var input = try Self.input(
      KeptAskMerge(testDescription: "", ask: proseQuestion, approved: .lastReply, result: .acts))
    let second = "The second job finished."
    let message = try #require(MergeGuard.check(input).holdMessage)
    let events =
      turn(jobReport, 7, second) + Self.prompted(by: source, message) + [empty.at(12), reconciled(13, second)]
    for e in events { input.facts.apply(e) }
    input.verdict = Attention.evaluate(session(), input.facts, now: 14)

    let verdict = MergeGuard.check(input)

    #expect(verdict.holds, "\(verdict)")
    #expect(verdict.holdMessage == nil, "\(verdict)")
    #expect(input.facts.keptAsk?.reply == proseQuestion)
  }

  /// The user's prompt dropped the ask. The question read again after that prompt's Stop without text is no new ask,
  /// so a later report keeps nothing and the merge holds on no kept ask.
  @Test(arguments: EmptyStop.all)
  func theQuestionReadAgainAfterTheUsersAnswerHoldsNoMerge(_ empty: EmptyStop) throws {
    var input = try Self.input(KeptAskMerge(testDescription: "", approved: .nothing, result: .asks))
    input.facts = try MergeGuardTests.readyFacts(reply: proseQuestion)
    let events =
      [prompt("Use Postgres.", 10), empty.at(12), reconciled(13, proseQuestion)]
      + turn(jobReport, 14, "All tests passed.")
    for e in events { input.facts.apply(e) }
    input.verdict = Attention.evaluate(session(), input.facts, now: 16)

    let verdict = MergeGuard.check(input)

    #expect(input.facts.lastAsk == nil)
    #expect(verdict.asksForJudgment, "\(verdict)")
  }

  /// A Stop keeps the whitespace around its text, and the transcript's text has none, so the report's reply read again
  /// differs from it only in whitespace and is no reply to the prompt.
  @Test(arguments: ReplylessPrompt.Source.notTheUser, ["The tests passed.\n", "  The tests passed. \n\n"])
  func aReplyReadAgainWithoutItsWhitespaceIsNoReplyToAPrompt(_ source: ReplylessPrompt.Source, _ stopped: String)
    throws
  {
    var input = try Self.input(
      KeptAskMerge(testDescription: "", ask: proseQuestion, approved: .lastReply, result: .acts))
    for e in turn(jobReport, 7, stopped) { input.facts.apply(e) }
    input.verdict = Attention.evaluate(session(), input.facts, now: 8)
    let message = try #require(MergeGuard.check(input).holdMessage)
    for e in Self.prompted(by: source, message) + [EmptyStop.all[0].at(12), reconciled(13, Self.report)] {
      input.facts.apply(e)
    }
    input.verdict = Attention.evaluate(session(), input.facts, now: 14)

    let verdict = MergeGuard.check(input)

    #expect(verdict.holds, "\(verdict)")
    #expect(verdict.holdMessage == nil, "\(verdict)")
    #expect(input.facts.keptAsk?.reply == proseQuestion)
  }

  /// The approved report is read again after the user's prompt, whose turn ended without a reply. The merge still
  /// waits for a reply to that prompt.
  @Test(arguments: EmptyStop.all)
  func anApprovedReplyReadAgainAfterTheUsersPromptHoldsTheMerge(_ empty: EmptyStop) throws {
    var input = try Self.input(KeptAskMerge(testDescription: "", approved: .lastReply, result: .acts))
    let events = [
      prompt(jobReport, 7), empty.at(8), prompt("Use SQLite. Wait before merging.", 10), event("idle", 11),
      reconciled(12, Self.report),
    ]
    for e in events { input.facts.apply(e) }
    input.verdict = Attention.evaluate(session(), input.facts, now: 14)

    let verdict = MergeGuard.check(input)

    #expect(verdict.holds, "\(verdict)")
    #expect(input.facts.promptSinceReply)
  }

  /// A report's turn that ends at a Stop without text replaces the last reply, and the question before it still holds
  /// the merge.
  @Test(arguments: EmptyStop.all)
  func aReportsStopWithoutTextHoldsTheMergeOnTheQuestion(_ empty: EmptyStop) throws {
    var f = try MergeGuardTests.readyFacts(reply: proseQuestion)
    for e in [prompt(jobReport, 5), empty.at(6)] { f.apply(e) }
    let verdict = Attention.evaluate(session(), f, now: 8)
    #expect(verdict.state == .readyToMerge, "\(verdict)")

    let checked = MergeGuard.checkFacts(
      mergeRepos: try MergeGuardTests.passing().mergeRepos, verdict: verdict, facts: f)

    #expect(checked?.holdMessage == MergeGuard.keptAskMessage(42), "\(String(describing: checked))")
    #expect(checked?.holdMessageKey == "kept:5", "\(String(describing: checked))")
  }

  /// A report's turn that ends without a Stop leaves the question as the last reply, and nobody answered it.
  @Test(arguments: EndWithoutStop.all)
  func aReportsTurnThatEndsWithoutAStopHoldsTheMergeOnTheQuestion(_ end: EndWithoutStop) throws {
    var f = try MergeGuardTests.readyFacts(reply: proseQuestion)
    for e in [prompt(jobReport, 5), end.at(6)] { f.apply(e) }
    let verdict = Attention.evaluate(session(), f, now: 8)
    #expect(verdict.state == .readyToMerge, "\(verdict)")
    #expect(f.openAsk?.reply == proseQuestion)

    let checked = MergeGuard.checkFacts(
      mergeRepos: try MergeGuardTests.passing().mergeRepos, verdict: verdict, facts: f)

    #expect(checked?.holdMessage == MergeGuard.keptAskMessage(42), "\(String(describing: checked))")
    #expect(checked?.holdMessageKey == "kept:5", "\(String(describing: checked))")
  }

  /// A Stop hook blocks the report's Stop, so claude continues and sends a second Stop with `stop_hook_active`. Both
  /// Stops answer one report's prompt, so the key stays and no second message goes.
  @Test func aStopThatAStopHookContinuedLeavesTheKey() throws {
    var input = try Self.input(Self.keptQuestion)
    #expect(MergeGuard.check(input).holdMessageKey == "kept:5")

    let continued = Event(
      id: 8, session: "s1", t: 8, kind: "Stop",
      data: ["last_assistant_message": "The hook passed too.", "stop_hook_active": true])
    input.facts.apply(continued)
    input.verdict = Attention.evaluate(session(), input.facts, now: 9)

    #expect(input.verdict?.state == .readyToMerge, "\(String(describing: input.verdict))")
    #expect(MergeGuard.check(input).holdMessageKey == "kept:5")
    #expect(input.facts.askReply == proseQuestion)
  }

  /// A remote host's `idle` ends the report's turn and keeps the ask. The report's spooled Stop arrives after it.
  @Test func aReportsStopThatArrivesAfterIdleLeavesTheKey() throws {
    var f = try MergeGuardTests.readyFacts(reply: proseQuestion)
    let repos = try MergeGuardTests.passing().mergeRepos
    for e in [prompt(jobReport, 5), EndWithoutStop.all[0].at(6)] { f.apply(e) }
    let first = MergeGuard.checkFacts(mergeRepos: repos, verdict: Attention.evaluate(session(), f, now: 7), facts: f)
    #expect(first?.holdMessageKey == "kept:5", "\(String(describing: first))")

    f.apply(stop(8, 8, Self.report))
    let verdict = Attention.evaluate(session(), f, now: 9)
    #expect(verdict.state == .readyToMerge, "\(verdict)")
    let second = MergeGuard.checkFacts(mergeRepos: repos, verdict: verdict, facts: f)

    #expect(second?.holdMessage == MergeGuard.keptAskMessage(42), "\(String(describing: second))")
    #expect(second?.holdMessageKey == "kept:5", "\(String(describing: second))")
  }

  /// The user's own prompt settles the kept ask, even when its turn ends without a reply. A later report's reply goes
  /// to the reply check.
  @Test(arguments: EndWithoutStop.all)
  func theUsersPromptEndsTheHoldOnTheKeptAsk(_ end: EndWithoutStop) throws {
    var input = try Self.input(
      KeptAskMerge(testDescription: "", ask: proseQuestion, approved: .lastReply, result: .acts))
    for e in [prompt("Use Postgres.", 10), end.at(12)] + turn(jobReport, 14, "All tests passed.") {
      input.facts.apply(e)
    }
    input.verdict = Attention.evaluate(session(), input.facts, now: 16)

    let verdict = MergeGuard.check(input)

    #expect(input.facts.lastAsk == nil)
    #expect(verdict.asksForJudgment, "\(verdict)")
  }

  /// The report's Stop ended the turn and kept the ask. An event that would end a turn, arriving after it, ends none,
  /// so the key stays and no second message goes.
  @Test(arguments: EndWithoutStop.all)
  func aLateEndAfterAReportsStopLeavesTheKey(_ end: EndWithoutStop) throws {
    var input = try Self.input(Self.keptQuestion)
    #expect(MergeGuard.check(input).holdMessageKey == "kept:5")

    input.facts.apply(end.at(7))

    #expect(input.facts.keptAsk?.keptBy == 5)
    #expect(input.facts.askReply == proseQuestion)
  }

  /// Escape ends the prompt's turn, and Claude sends no event for it. sbd records `idle` 10 to 60 s later, so a
  /// report's prompt and its Stop can come first. That Stop is no reply to the prompt.
  @Test(arguments: ReplylessPrompt.Source.notTheUser)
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
  @Test(arguments: ReplylessPrompt.Source.notTheUser, EndWithoutStop.all)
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
  /// the id of the newest report's prompt whose turn left the ask in place.
  @Test func theMessageHasOneKeyPerReplyThatLeavesTheAskInPlace() throws {
    var input = try Self.input(Self.keptQuestion)
    let key = try #require(MergeGuard.check(input).holdMessageKey)
    #expect(key == "kept:5")

    for e in turn(jobReport, 9, "The second job finished.") { input.facts.apply(e) }
    input.verdict = Attention.evaluate(session(), input.facts, now: 10)
    #expect(MergeGuard.check(input).holdMessageKey == "kept:9")

    // The user's prompt drops the kept ask, and its turn asks again. The next report keeps that ask.
    for e in turn("Use Postgres.", 11, regionQuestion) + turn(jobReport, 13, Self.report) { input.facts.apply(e) }
    input.verdict = Attention.evaluate(session(), input.facts, now: 14)
    let next = try #require(MergeGuard.check(input).holdMessageKey)
    #expect(next != key)
    #expect(next == "kept:13")
  }

  /// A reconciliation recovers the same offer twice, each time after a turn that ended without a Stop, and a report
  /// keeps each one.
  @Test func twoKeptAsksWithTheSameTextThatNoStopRecordedHaveTwoKeys() throws {
    var input = try Self.input(KeptAskMerge(testDescription: "", approved: .nothing, result: .acts))
    var keys: [String] = []
    for t: Int64 in [20, 40] {
      let events =
        turn("Go on.", t, "Done.") + [prompt("go", t + 2), event("idle", t + 3), reconciled(t + 4, testsOffer)]
        + turn(jobReport, t + 6, Self.report)
      for e in events { input.facts.apply(e) }
      input.verdict = Attention.evaluate(session(), input.facts, now: t + 7)
      #expect(input.facts.keptAsk?.reply == testsOffer)
      #expect(input.facts.keptAsk?.stop == t + 4)
      keys.append(try #require(MergeGuard.check(input).holdMessageKey))
      #expect(MergeGuard.check(input).holdMessageKey == keys.last)
    }

    #expect(keys == ["kept:26", "kept:46"])
  }

  /// sbd's message starts a turn whose prompt is no job report, so its reply drops the kept ask, and the merge's checks
  /// reach the question about that reply.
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

/// What follows the user's acknowledgment of an item that shows an ask.
struct AcknowledgedAsk: CustomTestStringConvertible, Sendable {
  enum After: String, CaseIterable, Sendable {
    case nothing, undo
    case report = "a report"
  }

  /// The session has an approved PR, so its verdict is Ready to merge.
  var pr: Bool
  /// A report's turn kept the ask before the acknowledgment.
  var kept: Bool
  var after: After

  var testDescription: String {
    "\(kept ? "a kept" : "a plain") question \(pr ? "beside a ready PR" : "without a PR"), then \(after.rawValue)"
  }

  static let all: [AcknowledgedAsk] = [false, true].flatMap { pr in
    [false, true].flatMap { kept in After.allCases.map { AcknowledgedAsk(pr: pr, kept: kept, after: $0) } }
  }
}

@Suite struct AcknowledgedAskTests {
  /// An acknowledgment changes no ask fact, so it covers the verdict that it acknowledged, and Undo shows that
  /// verdict again. A kept ask still holds the merge with its message, and a later report keeps the ask as it does
  /// without the acknowledgment.
  @Test(arguments: AcknowledgedAsk.all)
  func anAcknowledgmentLeavesTheAsk(_ row: AcknowledgedAsk) throws {
    var f =
      row.pr
      ? try MergeGuardTests.readyFacts(reply: proseQuestion) : facts([prompt("go", 0), stop(1, 1, proseQuestion)])
    if row.kept { for e in turn(jobReport, 5, "The job finished.") { f.apply(e) } }
    let before = Attention.evaluate(session(), f, now: 8)
    let askBefore = f.lastAsk
    #expect(AttentionState.inbox.contains(before.state), "\(before)")
    f.apply(Event(id: 9, session: "s1", t: 9, kind: "ack", data: try JSON(encoding: Acknowledgment(before, f))))
    #expect(f.lastAsk == askBefore)
    let later: [Event] =
      switch row.after {
      case .nothing: []
      case .undo: [event("unack", 10)]
      case .report: turn(jobReport, 14, "All tests passed.")
      }
    for e in later { f.apply(e) }
    let now: Int64 = 20
    let verdict = Attention.evaluate(session(), f, now: now)
    let shown = Attention.acknowledged(verdict, f, now: now, acknowledgedMs: 1_000_000, kind: .work)
    let mergeRepos = try MergeGuardTests.passing().mergeRepos
    let checked = MergeGuard.checkFacts(mergeRepos: mergeRepos, verdict: verdict, facts: f)

    #expect(f.askReply == proseQuestion)
    switch row.after {
    case .nothing, .undo:
      #expect(shown.acknowledged == (row.after == .nothing), "\(shown)")
      if row.after == .nothing { #expect(shown.state == .waiting, "\(shown)") }
      #expect(verdict == before)
      #expect(f.lastAsk == askBefore)
      if row.pr {
        #expect(checked?.holdMessageKey == (row.kept ? "kept:5" : nil), "\(String(describing: checked))")
        #expect(
          checked?.holdMessage == (row.kept ? MergeGuard.keptAskMessage(42) : nil), "\(String(describing: checked))")
      }
    case .report:
      #expect(f.keptAsk?.keptBy == 14)
      if row.pr { #expect(checked?.holdMessageKey == "kept:14", "\(String(describing: checked))") }
    }
  }
}

/// The events before a `reconciled` event that carries "The job finished." again.
struct BeforeReread: CustomTestStringConvertible, Sendable {
  var testDescription: String
  var events: [Event]

  static let all: [BeforeReread] =
    EmptyStop.all.flatMap { empty in
      [
        BeforeReread(
          testDescription: "a report's Stop with \(empty.testDescription)",
          events: reported + [prompt(jobReport, 7), empty.at(8)]),
        BeforeReread(
          testDescription: "a report's Stop with \(empty.testDescription), then the user's prompt and Escape",
          events: reported + [prompt(jobReport, 7), empty.at(8), prompt("Use SQLite.", 9), event("idle", 10)]),
        BeforeReread(
          testDescription: "a report's Stop with \(empty.testDescription), then the user's prompt in a running turn",
          events: reported + [prompt(jobReport, 7), empty.at(8), prompt("Use SQLite.", 9)]),
      ]
    } + [
      BeforeReread(
        testDescription: "a Stop whose text ends in a newline, then the user's prompt and Escape",
        events: asked + turn(jobReport, 5, "The job finished.\n") + [prompt("Use SQLite.", 9), event("idle", 10)]),
      BeforeReread(testDescription: "the same reply", events: reported),
    ]
}

@Suite struct RereadReplyTests {
  /// sbd already read the text as the last main reply, so reading it again writes no reply fact.
  @Test(arguments: BeforeReread.all)
  func aReplyReadAgainWritesNoReplyFact(_ row: BeforeReread) {
    let before = facts(row.events)
    var after = before
    after.apply(reconciled(20, "The job finished."))

    #expect(after.lastReply == before.lastReply)
    #expect(after.promptSinceReply == before.promptSinceReply)
    #expect(after.userPromptSinceReply == before.userPromptSinceReply)
    #expect(after.lastAsk == before.lastAsk)
    #expect(after.readReply == before.readReply)
  }

  /// A reconciliation in the middle of the next turn wrote newer text to `lastReply`, so the question, read again
  /// after that turn, is text that the session wrote again.
  @Test func aReplyRepeatedAfterNewerTextIsWritten() {
    let question = "Should I merge?"
    var f = facts([
      prompt("go", 0), stop(1, 1, question), prompt("Run the tests.", 3), reconciled(4, "Running the tests."),
      event("idle", 5),
    ])
    #expect(f.lastReply == "Running the tests.")
    f.apply(reconciled(6, question))

    #expect(f.lastReply == question)
    #expect(!f.promptSinceReply)
    #expect(f.lastAsk?.value.reply == question)
  }

  /// Blank text is never a reply, so reading it writes no reply fact whatever the last Stop carried and whether a
  /// prompt waits for a reply.
  @Test(arguments: ["", " ", " \n"])
  func blankTextIsNoReply(_ text: String) {
    let stops = EmptyStop.all.map { ($0.testDescription, $0.at(1)) } + [("text", stop(1, 1, "Done."))]
    for (described, last) in stops {
      for pending in [true, false] {
        let row = "a Stop with \(described), \(pending ? "a prompt without a reply" : "no prompt")"
        let start = facts(
          [prompt("go", 0), last] + (pending ? [prompt("Wait for my confirmation.", 3), event("idle", 4)] : []))
        var after = start
        after.apply(reconciled(20, text))

        #expect(start.hasRead(text), "\(row)")
        #expect(after.lastReply == start.lastReply, "\(row)")
        #expect(after.promptSinceReply == start.promptSinceReply, "\(row)")
        #expect(after.lastAsk == start.lastAsk, "\(row)")
      }
    }
  }

  /// A space before a combining mark shows a glyph, so the text is a reply.
  @Test func aCombiningMarkAfterASpaceIsText() {
    let glyph = " \u{20DD}"
    var f = facts([prompt("go", 0), stop(1, 1, "Working."), prompt("Draw a circle.", 3), event("idle", 4)])
    #expect(!f.hasRead(glyph))
    f.apply(reconciled(20, glyph))

    #expect(f.lastReply == glyph)
    #expect(!f.promptSinceReply)
  }

  /// Text that sbd has not read is written as the last reply, also while a turn runs.
  @Test(arguments: [true, false])
  func textThatSbdHasNotReadIsWritten(_ turnRuns: Bool) {
    var f = facts(reported + [prompt("Use SQLite.", 9)] + (turnRuns ? [] : [event("idle", 10)]))
    f.apply(reconciled(20, "Switched to SQLite."))

    #expect(f.lastReply == "Switched to SQLite.")
    #expect(!f.promptSinceReply)
    #expect(f.userPromptSinceReply == nil)
  }
}

/// A subagent's event that the reducer counts as the end of the main turn, as on the main branch.
struct SubagentTurnEnd: CustomTestStringConvertible, Sendable {
  var kind: String
  /// The report's own Stop arrives after the subagent's event and carries no text.
  var stopFollows: Bool

  var testDescription: String { "\(kind)\(stopFollows ? ", then the report's Stop without text" : "")" }

  static let all: [SubagentTurnEnd] = ["Interrupt", "SessionEnd"].flatMap { kind in
    [SubagentTurnEnd(kind: kind, stopFollows: false), SubagentTurnEnd(kind: kind, stopFollows: true)]
  }
}

@Suite struct SubagentTurnEndTests {
  /// The ask follows the main turn's state, whichever event ended the turn.
  @Test(arguments: SubagentTurnEnd.all)
  func aReportsTurnThatASubagentsEventEndsKeepsTheAsk(_ row: SubagentTurnEnd) {
    var events = asked + [prompt(jobReport, 5), event(row.kind, 6, ["agent_id": "a1"])]
    if row.stopFollows { events.append(EmptyStop.all[0].at(7)) }
    let f = facts(events)

    #expect(!f.turnRunning)
    #expect(f.keptAsk?.keptBy == 5)
    #expect(f.askReply == proseQuestion)
  }

  /// A subagent's event that ends the turn of a prompt that is no report drops no ask, as a main turn's end without a
  /// reply drops none.
  @Test(arguments: ["Interrupt", "SessionEnd"])
  func aSubagentsEventThatEndsAPeersTurnLeavesTheAsk(_ kind: String) {
    let before = facts(reported + [prompt(peerMessage, 7)])
    var after = before
    after.apply(event(kind, 8, ["agent_id": "a1"]))

    #expect(after.lastAsk == before.lastAsk)
  }
}
