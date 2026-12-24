import Foundation
import SwitchboardCore
import Testing

private let dayMs: Int64 = 24 * 3_600_000
let slackReason = "waiting on Slack"

extension Instance {
  /// The session's pause condition. The test fails when the session has no pause or no condition.
  func slackCondition(_ id: String) throws -> JSON {
    let until = try #require(try pauseField(id)?["until"], "the session has no pause condition")
    try #require(until != .null, "the session has no pause condition")
    return until
  }

  /// When the condition was set, on sbd's clock.
  func conditionCreated(_ id: String) throws -> Int64 {
    Int64(try #require(try slackCondition(id)["created"]?.int))
  }

  /// A session that you paused after its first turn on the fixture's Slack thread, once its claude exited.
  func pausedOnSlack(_ name: String = "t", _ more: [String] = []) throws -> SessionSummary {
    try pausedStopped(name, ["--until", SlackExample.root, "--reason", slackReason] + more)
  }

  /// Waits until the session needs you, and returns it.
  @discardableResult
  func waitForAnswer(_ id: String) throws -> SessionSummary {
    try waitFor(id, "Needs you on the answer", timeout: 30) { $0.state == .needsYou }
  }

  func pauseEvents(_ id: String, _ kind: String, after mark: Int64 = 0) throws -> [Event] {
    try events(id, after: mark).filter { $0.kind == kind }
  }

  /// The `<slack-threads>` asks for the fixture's root thread, oldest first.
  fileprivate func rootAsks() -> [JSON] {
    slackAsks().flatMap { $0.filter { $0["message_ts"]?.string == SlackExample.rootTs } }
  }

  /// Checks that the session stays paused and Waiting for 2 s, with no answer and with its held messages.
  func staysWaiting(_ id: String, after mark: Int64, held: Int = 0) throws {
    try stays("the session stays Waiting") { try get(id).state == .waiting }
    #expect(try pauseField(id)?["answer"] == nil)
    #expect(try pauseEvents(id, "pause-answer", after: mark).isEmpty)
    try expectStillPaused(id, after: mark)
    #expect(try heldCount(id) == held)
  }
}

/// The answer line of D5 of the plan for a reply by `name` at `ts` in the fixture's thread.
func answerLine(_ ts: String, name: String = "Other") -> String {
  "\(name) answered in Slack: \(ReplyWaitTests.replyLink(ts)) (paused by you: \(slackReason))"
}

/// `sb pause --until <slack thread link>`: sbd checks at set time that the Slack connector can read the thread,
/// watches the thread while the session stays paused, and moves the session to Needs you with the answer's link
/// when someone other than you or a bot replies. The session never resumes on its own. Reply waits get the same
/// set-time check.
///
/// On a fresh sbd, sbd refuses every Slack call once at init and retries it, so the tests wait on the stored row, the
/// events, and the summary, never on raw run counts.
@Suite(.blocking(timeLimit: .seconds(240))) struct PauseSlackTests {
  // MARK: Setting the condition

  @Test func aSlackThreadLinkPausesTheSessionWithAReplyCondition() throws {
    let sbd = try Instance(config: SlackFixtures.config)

    let s = try sbd.pausedOnSlack()

    let until = try sbd.slackCondition(s.id)
    #expect(until["kind"] == "reply", "\(until)")
    #expect(until["url"]?.string == SlackExample.root, "\(until)")
    #expect(!s.live)
    #expect(
      try sbd.get(s.id).reason == "Paused by you: waiting on Slack; waits for an answer in Slack thread in C0EXAMPLE01")
  }

  /// D8 of the plan: the check reads the thread with no `oldest`, as the poll's first read does.
  @Test func settingTheConditionReadsTheThread() throws {
    let sbd = try Instance(config: SlackFixtures.config)

    _ = try sbd.pausedOnSlack()

    let asks = sbd.rootAsks()
    #expect(!asks.isEmpty)
    #expect(asks.first?["oldest"] == nil, "\(asks)")
    #expect(asks.first?["channel_id"]?.string == SlackExample.channel, "\(asks)")
  }

  /// D8 of the plan: the check applies its read to the thread's row, so the first scheduled poll has an `oldest`.
  /// The test reads the row as soon as `sb pause` returns, before a scheduled poll is likely to have written it.
  @Test func theCheckStoresTheThreadsRow() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let before = try sbd.now()
    try sbd.writeSlackThread([
      SlackReply(ts: SlackFixtures.ts(before - 60_000), user: SlackFixtures.other, name: "Other")
    ])
    let s = try sbd.liveIdle()

    try sbd.pauseJSON(s.id, ["--until", SlackExample.root, "--reason", slackReason])

    let row = try #require(try sbd.slackThreadRow())
    #expect(row["lastOther"]?["ts"]?.string == SlackFixtures.ts(before - 60_000), "\(row)")
  }

  // MARK: The reply decision

  /// The feature's case: someone else answers after the pause. The session needs you with the answer's link, claude
  /// stays stopped, and the held message stays held. The pause stores the answer, and a `pause-answer` event
  /// records it (D16 of the plan).
  @Test func aReplyFromSomeoneElseMovesTheSessionToNeedsYouWithTheLink() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.pausedOnSlack()
    try sbd.sb("send", s.id, "check the logs")
    let mark = try sbd.lastEventId(s.id)
    let other = SlackFixtures.ts(try sbd.conditionCreated(s.id) + 60_000)
    try sbd.writeSlackThread([SlackReply(ts: other, user: SlackFixtures.other, name: "Other", text: "Use v2.")])

    try sbd.pollThenTick()

    let due = try sbd.waitForAnswer(s.id)
    #expect(due.reason == answerLine(other))
    #expect(due.pauseDue == .answer)
    try sbd.expectStillPaused(s.id, after: mark)
    #expect(try sbd.heldCount(s.id) == 1)
    #expect(try sbd.triage().contains { $0.id == s.id })

    let answer = try #require(try sbd.pauseField(s.id)?["answer"])
    #expect(answer["ts"]?.string == other, "\(answer)")
    #expect(answer["user"]?.string == SlackFixtures.other, "\(answer)")
    #expect(answer["name"]?.string == "Other", "\(answer)")
    #expect(answer["link"]?.string == ReplyWaitTests.replyLink(other), "\(answer)")
    #expect(answer["judged"] == true, "\(answer)")

    let events = try sbd.pauseEvents(s.id, "pause-answer", after: mark)
    #expect(events.count == 1)
    #expect(events.first?.data.text.contains(other) == true, "\(events.map(\.data))")
  }

  enum NotAnAnswer: String, CaseIterable, Sendable { case yours, aBots, beforeThePause }

  /// Your own reply, a bot's reply, and a reply from before the pause leave the session Waiting. Each test first
  /// requires that a poll after the pause read the reply, so it can't pass because the poll never ran.
  @Test(arguments: NotAnAnswer.allCases)
  func aReplyThatIsNotAnAnswerLeavesTheSessionWaiting(_ shape: NotAnAnswer) throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let early = SlackFixtures.ts(try sbd.now() - 60_000)
    if shape == .beforeThePause {
      try sbd.writeSlackThread([SlackReply(ts: early, user: SlackFixtures.other, name: "Other")])
    }
    let s = try sbd.pausedOnSlack()
    let mark = try sbd.lastEventId(s.id)
    let later = SlackFixtures.ts(try sbd.conditionCreated(s.id) + 60_000)
    let reply: SlackReply
    switch shape {
    case .yours: reply = SlackReply(ts: later, user: SlackFixtures.selfId, name: "Me")
    case .aBots: reply = SlackReply(ts: later, user: "B0EXAMPLEBOT", name: "Deploy Bot")
    case .beforeThePause: reply = SlackReply(ts: early, user: SlackFixtures.other, name: "Other")
    }
    try sbd.writeSlackThread([reply])

    try sbd.pollThenTick()
    try sbd.advanceClock(1000)

    let row = try #require(try sbd.slackThreadRow())
    try #require(row["lastReplyTs"]?.string == reply.ts, "the poll stored the reply: \(row)")
    try sbd.staysWaiting(s.id, after: mark)
  }

  /// D13 of the plan: someone else replies after the pause, then you reply before the poll. The session still needs
  /// you, and the line names the other reply.
  @Test func someoneElsesReplyThenYoursStillMovesTheSessionToNeedsYou() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.pausedOnSlack()
    let t = try sbd.conditionCreated(s.id)
    let other = SlackFixtures.ts(t + 60_000)
    try sbd.writeSlackThread([
      SlackReply(ts: other, user: SlackFixtures.other, name: "Other"),
      SlackReply(ts: SlackFixtures.ts(t + 120_000), user: SlackFixtures.selfId, name: "Me"),
    ])

    try sbd.pollThenTick()

    #expect(try sbd.waitForAnswer(s.id).reason == answerLine(other))
  }

  /// Risk 2 of the plan: a met Slack condition never resumes the session, however many ticks pass.
  @Test func aQualifyingReplyNeverResumesTheSession() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.pausedOnSlack()
    try sbd.sb("send", s.id, "check the logs")
    let mark = try sbd.lastEventId(s.id)
    let other = SlackFixtures.ts(try sbd.conditionCreated(s.id) + 60_000)
    try sbd.writeSlackThread([SlackReply(ts: other, user: SlackFixtures.other, name: "Other")])
    try sbd.pollThenTick()
    try sbd.waitForAnswer(s.id)

    for _ in 0..<5 { try sbd.advanceClock(6_000) }
    usleep(500_000)

    try sbd.expectStillPaused(s.id, after: mark)
    #expect(try sbd.heldCount(s.id) == 1)
    #expect(try sbd.pauseEvents(s.id, "wait-resolved", after: mark).isEmpty)
    #expect(try sbd.get(s.id).state == .needsYou)
  }

  /// Risk 2 of the plan: sbd refuses `resolve-wait` with the condition's id, so it can't resume the session either.
  @Test func resolvingTheSlackConditionByItsIdIsRefused() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.pausedOnSlack()
    let id = try #require(try sbd.slackCondition(s.id)["id"]?.string)
    let mark = try sbd.lastEventId(s.id)

    let r = try sbd.run(["wait", s.id, "--resolve", "Other answered", "--id", id])

    #expect(r.status != 0, "\(r.stdout)")
    #expect(try sbd.slackCondition(s.id)["id"]?.string == id)
    try sbd.tickThrice()
    try sbd.expectStillPaused(s.id, after: mark)
  }

  /// With no answer, the reminder still comes, and the session stays paused.
  @Test func theReminderComesWhenNoAnswerArrives() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.pausedOnSlack("t", ["--remind-after", "5d"])
    let mark = try sbd.lastEventId(s.id)

    try sbd.advanceClock(5 * dayMs)
    try sbd.tickThrice()

    let due = try sbd.waitFor(s.id, "the reminder", timeout: 30) { $0.state == .needsYou }
    #expect(
      due.reason
        == "Reminder: no answer after 5d: paused by you: waiting on Slack; waits for an answer in Slack thread in "
        + "C0EXAMPLE01")
    try sbd.expectStillPaused(s.id, after: mark)
  }

  // MARK: Keep Waiting

  /// D14 of the plan: Keep Waiting drops the answer and keeps the pause. The answered reply doesn't surface the
  /// session again, and a later reply does. The `pause-keep-waiting` request that the app sends drops that answer
  /// too.
  @Test func keepWaitingReturnsTheSessionToWaitingUntilALaterReply() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.pausedOnSlack()
    let first = SlackReply(
      ts: SlackFixtures.ts(try sbd.conditionCreated(s.id) + 60_000), user: SlackFixtures.other, name: "Other")
    try sbd.writeSlackThread([first])
    try sbd.pollThenTick()
    try sbd.waitForAnswer(s.id)
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("pause", s.id, "--keep-waiting")

    let waiting = try sbd.waitFor(s.id, "Waiting after Keep Waiting") { $0.state == .waiting }
    #expect(
      waiting.reason == "Paused by you: waiting on Slack; waits for an answer in Slack thread in C0EXAMPLE01")
    #expect(try sbd.pauseField(s.id)?["answer"] == nil)
    #expect(try sbd.pauseEvents(s.id, "pause-keep-waiting", after: mark).count == 1)
    try sbd.pollThenTick()
    try sbd.staysWaiting(s.id, after: mark)

    let second = SlackFixtures.ts(try sbd.now() + 1000)
    try sbd.writeSlackThread([first, SlackReply(ts: second, user: "U0CAROL", name: "Carol")])
    try sbd.pollThenTick()

    #expect(try sbd.waitForAnswer(s.id).reason == answerLine(second, name: "Carol"))
    try sbd.expectStillPaused(s.id, after: mark)

    _ = try sbd.client.call("pause-keep-waiting", ["session": .string(s.id)])

    #expect(try sbd.pauseField(s.id)?["answer"] == nil)
    #expect(try sbd.slackCondition(s.id)["kind"] == "reply")
  }

  /// `sb pause --keep-waiting` and the `pause-keep-waiting` request each refuse a session that isn't paused.
  @Test func keepWaitingOnASessionThatIsNotPausedIsRefusedAndPausesNothing() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.liveIdle()
    let pid = try #require(s.claudePid)

    let r = try sbd.run(["pause", s.id, "--keep-waiting"])
    let text = failure(sbd, "pause-keep-waiting", ["session": .string(s.id)])

    #expect(r.status != 0, "\(r.stdout)")
    #expect(text != "no error")
    #expect(!text.contains("unknown request"), "sbd has no pause-keep-waiting op: \(text)")
    #expect(try sbd.pauseField(s.id) == nil)
    #expect(try !sbd.events(s.id).contains { $0.kind == "paused" })
    #expect(sbd.runs(pid))
  }

  /// `--keep-waiting` changes only the answer, so it refuses any other `pause` flag and leaves the pause as it was.
  @Test(arguments: [["--reason", "two"], ["--until", "3d"], ["--remind-after", "2d"], ["--clear-reminder"]])
  func keepWaitingWithAnotherFlagIsRefusedAndLeavesThePause(_ more: [String]) throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.pausedOnSlack()
    let before = try #require(try sbd.pauseField(s.id))

    let r = try sbd.run(["pause", s.id, "--keep-waiting"] + more)

    #expect(r.status != 0, "\(r.stdout)")
    #expect(try sbd.pauseField(s.id) == before)
    #expect(try sbd.events(s.id).filter { $0.kind == "paused" }.count == 1)
  }

  // MARK: Resume

  /// D15 of the plan: `sb resume` after an answer ends the pause, says why in the resume message, and delivers the
  /// held message after it.
  @Test func resumeAfterAnAnswerSendsTheAnswersLinkAndTheHeldMessage() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.pausedOnSlack()
    try sbd.sb("send", s.id, "check the logs")
    let other = SlackFixtures.ts(try sbd.conditionCreated(s.id) + 60_000)
    try sbd.writeSlackThread([SlackReply(ts: other, user: SlackFixtures.other, name: "Other")])
    try sbd.pollThenTick()
    try sbd.waitForAnswer(s.id)
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("resume", s.id)

    let prompts = try sbd.waitForPrompts(s.id, after: mark, count: 2)
    let because = "You resume because Other answered in Slack: \(ReplyWaitTests.replyLink(other))"
    #expect(prompts.first?.contains(because) == true, "\(prompts)")
    #expect(prompts.last == "check the logs")
    #expect(try sbd.pauseField(s.id) == nil)
    #expect(try sbd.heldCount(s.id) == nil)
  }

  // MARK: Refusals at set time (D7, D8)

  /// D7 of the plan: each member would surface on its own, so a group pause refuses a Slack `--until` before it
  /// reads the thread or pauses any member.
  @Test func aGroupPauseWithASlackConditionIsRefusedBeforeAnyRead() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let a = try sbd.liveIdle("alpha")
    let b = try sbd.liveIdle("bravo")
    _ = try sbd.sb("group", "add", "--json", "Flags", a.id, b.id)

    let r = try sbd.run(["pause", "--group", "Flags", "--until", SlackExample.root, "--json"])

    #expect(r.status != 0, "\(r.stdout)")
    #expect(r.stderr.contains("a Slack --until works on one session, not a project"), "\(r.stderr)")
    for id in [a.id, b.id] {
      #expect(try sbd.pauseField(id) == nil, "\(id)")
      #expect(try sbd.get(id).live, "\(id)")
    }
    #expect(sbd.rootAsks().isEmpty, "\(sbd.slackAsks())")
  }

  enum Setting: String, CaseIterable, Sendable { case pause, replyWait }

  enum ProbeFailure: String, CaseIterable, Sendable { case denied, skipped, callFails, disconnected, pollOff }

  /// The text that the refusal must hold for each failure, from D8 of the plan.
  static func expected(_ failure: ProbeFailure) -> [String] {
    switch failure {
    case .denied:
      ["can't read the Slack thread \(SlackExample.root)", "channel_not_found", "sbd would never see a reply"]
    case .skipped: ["can't read the Slack thread \(SlackExample.root)", "sbd would never see a reply"]
    case .callFails: ["can't read Slack threads with the claude.ai Slack connector of"]
    case .disconnected: ["can't read Slack threads with the claude.ai Slack connector of", "needs-auth"]
    case .pollOff: ["slack.pollSeconds is 0"]
    }
  }

  static func instance(for failure: ProbeFailure) throws -> Instance {
    let sbd = failure == .pollOff ? try Instance() : try Instance(config: SlackFixtures.config)
    let thread = "\(SlackExample.channel)/\(SlackExample.rootTs)\n"
    switch failure {
    case .denied: try sbd.writeSlackSwitch("slack-deny", thread)
    case .skipped: try sbd.writeSlackSwitch("slack-skip", thread)
    case .callFails: try sbd.writeSlackSwitch("slack-fail")
    case .disconnected: try sbd.writeSlackSwitch("slack-status", "needs-auth")
    case .pollOff: break
    }
    return sbd
  }

  /// Requirement 2: when the connector can't read the thread, setting the condition or the wait fails at once with
  /// the reason, and sbd pauses and stores nothing. Each case checks the refusal's text, so a refusal for another
  /// reason, such as "isn't a PR", fails the test.
  @Test(arguments: Setting.allCases, ProbeFailure.allCases)
  func aThreadThatCantBeReadIsRefusedAtSetTime(_ setting: Setting, _ failure: ProbeFailure) throws {
    let sbd = try Self.instance(for: failure)
    let s = try sbd.liveIdle()
    let pid = try #require(s.claudePid)
    let args =
      setting == .pause
      ? ["pause", s.id, "--until", SlackExample.root, "--reason", slackReason]
      : ["wait", s.id, "--kind", "reply", "--target", SlackExample.root]

    let r = try sbd.run(args)

    #expect(r.status != 0, "\(r.stdout)")
    for text in Self.expected(failure) {
      #expect(r.stderr.contains(text), "\(text) is not in: \(r.stderr)")
    }
    #expect(try sbd.pauseField(s.id) == nil)
    #expect(try !sbd.events(s.id).contains { $0.kind == "paused" })
    #expect(try sbd.get(s.id).waits.isEmpty)
    #expect(try !sbd.events(s.id).contains { $0.kind == "wait" })
    #expect(sbd.runs(pid))
  }

  /// D8 of the plan: a reply wait without `--target` takes the session's one Slack thread, and the check reads it.
  @Test func aReplyWaitWithoutATargetChecksTheLinkedThread() throws {
    let sbd = try Self.instance(for: .denied)
    let s = try sbd.idleSession(name: "flags-cache")
    _ = try sbd.addLink(s.id, SlackExample.root)

    let r = try sbd.run(["wait", s.id, "--kind", "reply"])

    #expect(r.status != 0, "\(r.stdout)")
    #expect(r.stderr.contains("can't read the Slack thread"), "\(r.stderr)")
    #expect(try sbd.get(s.id).waits.isEmpty)
  }

  /// D8 of the plan: the Inbox's wait option builds a `wait` request inside sbd, and the check still reads the
  /// thread.
  @Test func anInboxWaitOptionOnAThreadThatCantBeReadIsRefused() throws {
    let sbd = try Self.instance(for: .denied)
    let wait: JSON = ["kind": "reply", "target": .string(SlackExample.root)]
    try sbd.writeCard(
      "c1",
      JSON.object([
        "summary": "I asked in Slack.",
        "options": [
          ["label": "Go on", "action": "send"],
          ["label": "Wait for a reply", "action": "wait", "wait": wait],
        ],
      ]).text)
    let worker = try sbd.new(prompt: "card c1", name: "worker")
    try sbd.waitFor(worker.id, "the worker's card with the reply wait option", timeout: 30) {
      $0.triage?.options.contains { $0.action == .wait } == true
    }

    let r = try sbd.run(["choose", worker.id, "Wait for a reply"])

    #expect(r.status != 0, "\(r.stdout)")
    #expect(r.stderr.contains("can't read the Slack thread"), "\(r.stderr)")
    #expect(try sbd.client.sessions().allSatisfy { $0.waits.isEmpty })
  }

  // MARK: The Inbox's pause option

  static let pauseLabel = "Pause until Ana replies"

  /// A session whose card offers one pause option with the fields.
  private func offerPause(_ sbd: Instance, _ fields: [String: JSON] = [:]) throws -> SessionSummary {
    let option: [String: JSON] = ["label": .string(Self.pauseLabel), "action": "pause"]
    try sbd.writeCard(
      "c1",
      JSON.object(["summary": "I wait on Ana in Slack.", "options": [.object(option.merging(fields) { $1 })]]).text)
    let worker = try sbd.new(prompt: "card c1", name: "worker")
    return try sbd.waitFor(worker.id, "the worker's card with the pause option", timeout: 30) {
      $0.triage?.options.contains { $0.action == .pause } == true && $0.state == .needsYou && $0.claudePid != nil
    }
  }

  private func expectNeverPaused(_ sbd: Instance, _ id: String) throws {
    #expect(try sbd.pauseField(id) == nil)
    #expect(try sbd.pauseEvents(id, "paused").isEmpty)
    #expect(try sbd.get(id).live)
  }

  /// The option's link decides the thread, so a text that names another thread changes nothing.
  @Test(arguments: [[], ["--text", SlackFixtures.secondThread]] as [[String]])
  func choosingAPauseOptionWithALinkPausesOnThatThreadWithItsReason(_ more: [String]) throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let worker = try offerPause(sbd, ["until": .string(SlackExample.root), "reason": "Does Ana agree to v2?"])

    let r = try sbd.run(["choose", worker.id, Self.pauseLabel] + more)

    #expect(r.status == 0, "\(r.stderr)")
    let until = try sbd.slackCondition(worker.id)
    #expect(until["kind"] == "reply", "\(until)")
    #expect(until["url"]?.string == SlackExample.root, "\(until)")
    #expect(try sbd.pauseField(worker.id)?["reason"]?.string == "Does Ana agree to v2?")
  }

  @Test func aPauseOptionWithoutALinkTakesTheLinkFromText() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let worker = try offerPause(sbd, ["reason": "Does Ana agree to v2?"])
    #expect(try sbd.sb("next").contains("--text"))

    let r = try sbd.run(["choose", worker.id, Self.pauseLabel, "--text", SlackExample.root])

    #expect(r.status == 0, "\(r.stderr)")
    let until = try sbd.slackCondition(worker.id)
    #expect(until["kind"] == "reply", "\(until)")
    #expect(until["url"]?.string == SlackExample.root, "\(until)")
    #expect(try sbd.pauseField(worker.id)?["reason"]?.string == "Does Ana agree to v2?")
  }

  @Test func aPauseOptionOnAThreadThatCantBeReadIsRefused() throws {
    let sbd = try Self.instance(for: .denied)
    let worker = try offerPause(sbd, ["until": .string(SlackExample.root)])

    let r = try sbd.run(["choose", worker.id, Self.pauseLabel])

    #expect(r.status != 0, "\(r.stdout)")
    #expect(r.stderr.contains("can't read the Slack thread"), "\(r.stderr)")
    try expectNeverPaused(sbd, worker.id)
  }

  // MARK: A client that gives up during the read

  enum PausingRequest: String, CaseIterable, Sendable { case pause, choose }

  /// sbd sets no pause for a client that closed its connection before the read ended. A pause of another session
  /// runs to its end after that read, so a pause from the cancelled request would show by then.
  @Test(arguments: PausingRequest.allCases)
  func aRequestCancelledDuringTheReadSetsNoPause(_ op: PausingRequest) throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let link = JSON.string(SlackExample.root)
    let s = try op == .pause ? sbd.liveIdle() : offerPause(sbd, ["until": link])
    let next = try sbd.liveIdle("next")
    let args: [String: JSON] =
      op == .pause
      ? ["session": .string(s.id), "until": link] : ["session": .string(s.id), "option": .string(Self.pauseLabel)]
    let token = CallCancel()
    let client = sbd.client
    try sbd.writeSlackSwitch("slack-hold")
    defer { sbd.removeSlackSwitch("slack-hold") }
    let call = Outcome.detached { try client.call(op.rawValue, args, timeout: 200, cancel: token) }
    try sbd.waitFor("the check's read of the thread", timeout: 30) { !sbd.rootAsks().isEmpty }

    token.cancel()
    try #require(call.done.wait(timeout: .now() + 15 * Instance.timeoutScale) == .success)
    #expect(throws: CancellationError.self) { try call.result?.get() }
    // The stub holds the read, so only the cancel can end it.
    try sbd.waitFor("the cancel to end the read", timeout: 30) {
      try sbd.headlessUsageRows().contains {
        $0["kind"]?.string == "slackThreads" && ($0["errors"]?.int ?? 0) > 0
      }
    }
    sbd.removeSlackSwitch("slack-hold")
    try sbd.pauseJSON(next.id, ["--until", SlackExample.root])

    try expectNeverPaused(sbd, s.id)
  }

  /// sbd doesn't look for the reply of a session that is marked done, so a pause until one would never end.
  @Test(arguments: PausingRequest.allCases)
  func aSessionMarkedDoneDuringTheReadIsNotPaused(_ op: PausingRequest) throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let link = JSON.string(SlackExample.root)
    let s = try op == .pause ? sbd.liveIdle() : offerPause(sbd, ["until": link])
    let args: [String: JSON] =
      op == .pause
      ? ["session": .string(s.id), "until": link] : ["session": .string(s.id), "option": .string(Self.pauseLabel)]
    let client = sbd.client
    try sbd.writeSlackSwitch("slack-hold")
    defer { sbd.removeSlackSwitch("slack-hold") }
    let call = Outcome.detached { try client.call(op.rawValue, args, timeout: 200) }
    try sbd.waitFor("the check's read of the thread", timeout: 30) { !sbd.rootAsks().isEmpty }

    try sbd.sb(["done", s.id])
    sbd.removeSlackSwitch("slack-hold")

    try #require(call.done.wait(timeout: .now() + 60 * Instance.timeoutScale) == .success)
    let error = #expect(throws: (any Error).self) { try call.result?.get() }
    #expect("\(error.map { "\($0)" } ?? "")".contains("is marked done"), "\(String(describing: error))")
    try expectNeverPaused(sbd, s.id)
  }

  // MARK: The check and the poll agree (Risk 3)

  enum ThreadShape: String, CaseIterable, Sendable {
    case noReplies, oneReply, skipped, denied

    var readable: Bool { self == .noReplies || self == .oneReply }
  }

  /// Risk 3 of the plan: the set-time check accepts a thread exactly when the poll reads it.
  @Test(arguments: ThreadShape.allCases)
  func theCheckAcceptsAThreadExactlyWhenThePollReadsIt(_ shape: ThreadShape) throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.idleSession(name: "flags-cache")
    let thread = "\(SlackExample.channel)/\(SlackExample.rootTs)\n"
    switch shape {
    case .noReplies: break
    case .oneReply:
      try sbd.writeSlackThread([
        SlackReply(ts: SlackFixtures.ts(try sbd.now() - 60_000), user: SlackFixtures.other, name: "Other")
      ])
    case .skipped: try sbd.writeSlackSwitch("slack-skip", thread)
    case .denied: try sbd.writeSlackSwitch("slack-deny", thread)
    }
    _ = try sbd.addLink(s.id, SlackExample.root)
    let due = try sbd.advanceToPoll()
    let status = try sbd.waitFor(
      "the poll's read or error", timeout: 30,
      fetch: { try sbd.sessionLinks(s.id)?.first { $0["url"]?.string == SlackExample.root }?["status"] },
      until: { Int64($0["read"]?.int ?? 0) >= due || $0["error"]?.string != nil })
    let pollRead = status["error"] == nil
    try #require(pollRead == shape.readable, "the fixture didn't read as expected: \(status)")

    let r = try sbd.run(["wait", s.id, "--kind", "reply", "--target", SlackExample.root])

    #expect((r.status == 0) == pollRead, "\(r.stderr)")
  }

  /// Risk 3 of the plan: the check runs outside the state queue, so sbd answers other requests while a read is slow.
  @Test func sbdAnswersOtherRequestsWhileTheCheckReads() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.liveIdle()
    try sbd.writeSlackSwitch("slack-hold")
    let pause = try BackgroundSb(sbd, ["pause", s.id, "--until", SlackExample.root, "--reason", slackReason])
    try sbd.waitFor("the check's read of the thread", timeout: 30) { !sbd.rootAsks().isEmpty }

    let started = Date()
    _ = try sbd.sb("ls")
    let seconds = Date().timeIntervalSince(started)

    #expect(seconds < 20, "sb ls took \(seconds) s")
    #expect(pause.isRunning)
    #expect(try sbd.pauseField(s.id) == nil)
    sbd.removeSlackSwitch("slack-hold")
    let r = try pause.finish(within: 60)
    #expect(r.status == 0, "\(r.stderr)")
    #expect(try sbd.slackCondition(s.id)["kind"] == "reply")
  }

  // MARK: Help

  @Test func theHelpAndTheMCPToolNameASlackThreadLink() throws {
    let sbd = try Instance(config: SlackFixtures.config)

    let help = try sbd.sb("help")
    let mcp = try MCPClient(sbd)
    let tool = try #require(try mcp.tools().first { $0["name"] == "pause" })

    #expect(help.contains("--keep-waiting"), "\(help)")
    let until = tool["inputSchema"]?["properties"]?["until"]?["description"]?.string ?? ""
    #expect(until.contains("Slack"), "\(until)")
  }
}
