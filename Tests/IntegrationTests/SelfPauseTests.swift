import Foundation
import SwitchboardCore
import Testing

private let hourMs: Int64 = 3_600_000
private let yourself = "Switchboard: You paused yourself"
private let note = "The pause applies when this turn ends"

extension Instance {
  /// A session in the middle of a tool call that lasts until `endTurn`.
  func midTurn(_ name: String = "t") throws -> SessionSummary {
    let s = try new(prompt: "slow held", name: name)
    return try waitForTool(s.id)
  }

  @discardableResult
  func waitForTool(_ id: String, after mark: Int64 = 0) throws -> SessionSummary {
    try waitForEvent(id, "PreToolUse", after: mark)
    return try waitFor(id, "claude's pid") { $0.claudePid != nil && $0.state == .working }
  }

  /// Lets every `slow held` call and every held prompt of the stub go on.
  fileprivate func endTurn() { hold("report") }

  @discardableResult
  func waitForEvent(_ id: String, _ kind: String, after mark: Int64 = 0, timeout: Double = 30) throws
    -> Event
  {
    try waitFor(
      "\(kind) of \(id)", timeout: timeout, fetch: { try events(id, after: mark).first { $0.kind == kind } },
      until: { _ in true })
  }

  /// Runs `sb pause` on the session as its own Claude does.
  @discardableResult
  fileprivate func pauseItself(_ id: String, _ more: [String] = []) throws -> JSON {
    try pauseJSON(id, more, env: inside(id))
  }

  /// The pause that waits for the end of the session's turn.
  fileprivate func pending(_ id: String) throws -> JSON? {
    let pause = try summaryJSON(id)["atTurnEnd"]?["pause"]
    return pause == .null ? nil : pause
  }

  /// Checks that the pause still waits: claude runs, and no pause has applied.
  fileprivate func expectPending(_ id: String) throws {
    #expect(try pending(id) != nil)
    #expect(try pauseField(id) == nil)
    #expect(try get(id).live)
    #expect(try count("paused", of: id) == 0)
    #expect(try count("stopped", of: id) == 0)
  }

  /// Waits for the pause and claude's exit. It checks that the log has the turn's Stop, then `paused`, then
  /// `stopped`, each once.
  @discardableResult
  fileprivate func expectPausedAfterTheReply(_ id: String, after mark: Int64 = 0) throws -> SessionSummary {
    try waitForEvent(id, "stopped", after: mark)
    let after = try waitForPausedExit(id)
    let order = try events(id, after: mark).map(\.kind).filter { ["Stop", "paused", "stopped"].contains($0) }
    #expect(order == ["Stop", "paused", "stopped"])
    #expect(try pending(id) == nil)
    return after
  }

  /// Checks that a met condition resumed the session once, after the pause applied.
  fileprivate func expectResumedOnce(_ id: String, after mark: Int64, because outcome: String) throws {
    let unpaused = try waitForEvent(id, "unpaused", after: mark)
    let paused = try waitForEvent(id, "paused", after: mark)
    #expect(paused.id < unpaused.id)
    #expect(unpaused.data["outcome"]?.string == outcome, "\(unpaused.data.text)")
    let prompt = try #require(try waitForPrompts(id, after: paused.id, count: 1).first)
    #expect(prompt.hasPrefix(yourself), "\(prompt)")
    #expect(prompt.contains(outcome), "\(prompt)")
    #expect(try pauseField(id) == nil)
    #expect(try count("unpaused", of: id, after: mark) == 1)
    // A condition that is already met can end the pause before sbd stops claude. The same claude then goes on.
    let stopped = try count("stopped", of: id, after: mark) > 0
    #expect(
      try launchEvents(id, after: mark).compactMap { $0.data["trigger"]?.string } == (stopped ? ["wait"] : []))
  }
}

/// `sb pause` on the session that runs it: sbd stores the pause during the turn and applies it once the turn ends.
@Suite(.blocking(timeLimit: .seconds(180))) struct SelfPauseTests {
  // MARK: The turn ends first

  /// The command runs below the stub claude, so sbd finds the session from the process tree as it does for claude.
  @Test func aPauseFromTheSessionsOwnTurnAppliesAfterTheFinalReply() throws {
    let sbd = try Instance()
    try sbd.writeScript(
      "self-pause", "'\(Instance.bin)/sb' pause \"$SB_SESSION_ID\" --reason 'wait for Alex' --json")
    let script = URL(fileURLWithPath: "\(sbd.home.path)/self-pause.sh")
    let gate = "until [ -e \"$SB_HOME/report\" ]; do sleep 0.05; done\n"
    try (try String(contentsOf: script, encoding: .utf8) + gate).write(to: script, atomically: true, encoding: .utf8)

    let s = try sbd.new(prompt: "run self-pause")
    let r = try sbd.scriptResult("self-pause")

    #expect(r.status == 0, "\(r.stderr)")
    let answer = try #require(JSON.parse(r.stdout), "\(r.stdout)")
    #expect(answer["note"]?.string?.contains(note) == true, "\(answer.text)")
    #expect(answer["note"]?.string?.contains("sb resume \(s.id)") == true, "\(answer.text)")
    #expect(answer["atTurnEnd"]?["pause"]?["reason"] == "wait for Alex", "\(answer.text)")
    // Each clock request runs a tick.
    for _ in 0..<2 { try sbd.advanceClock(1) }
    try sbd.expectPending(s.id)
    let during = try sbd.get(s.id)
    #expect(during.state == .working)
    #expect(!during.reason.contains("Paused"), "\(during.reason)")
    #expect(try sbd.count("pause-requested", of: s.id) == 1)
    let line = try #require(try sbd.sb("get", s.id).split(separator: "\n").first { $0.contains("at turn end:") })
    #expect(line.contains("pauses itself: wait for Alex"), "\(line)")

    sbd.endTurn()

    let after = try sbd.expectPausedAfterTheReply(s.id)
    #expect(after.lastReply == "Ran self-pause.")
    #expect(after.state == .waiting)
    #expect(after.reason == "Paused by itself: wait for Alex")
    let pause = try #require(try sbd.pauseField(s.id))
    #expect(pause["itself"] == true, "\(pause.text)")
    #expect(pause["by"] == "claude", "\(pause.text)")
    try sbd.waitFor("the pause message in the pane") {
      try sbd.screen(s.id).contains("Paused by itself: wait for Alex.")
    }
  }

  /// The stub holds the prompt, so the request comes while the prompt is on its way and the permission prompt comes
  /// after the request.
  @Test func aPermissionPromptAfterTheRequestNeedsYouAndThePauseWaitsForTheTurn() throws {
    let sbd = try Instance()
    sbd.hold("hold")
    let s = try sbd.new(prompt: "perm touch x")
    try sbd.waitForEvent(s.id, "SessionStart")
    try sbd.pauseItself(s.id)
    try sbd.expectPending(s.id)

    sbd.endTurn()

    try sbd.waitFor(s.id, "the card") { !$0.cards.isEmpty && $0.state == .needsYou }
    for _ in 0..<2 { try sbd.advanceClock(1) }
    try sbd.expectPending(s.id)
    #expect(try sbd.triage().contains { $0.id == s.id })

    try sbd.sb("allow", s.id)

    #expect(try sbd.expectPausedAfterTheReply(s.id).lastReply == "Ran touch x")
  }

  // MARK: The conditions

  enum Condition: String, CaseIterable, Sendable {
    case none, date, pullRequest, session, slack

    var flags: [String] {
      switch self {
      case .none: []
      case .date: ["--until", "2036-01-02 09:00"]
      case .pullRequest: ["--until", "#1190"]
      case .session: ["--until", "session:other=ready_to_merge"]
      case .slack: ["--until", SlackExample.root]
      }
    }
  }

  /// What a pause that applied at once and a pause that waited must share. The two always differ in when each
  /// started, who asked, and the condition's id.
  private func shared(_ pause: JSON?) throws -> JSON {
    var fields = try #require(pause?.object, "the session is not paused")
    for key in ["since", "from", "itself"] { fields[key] = nil }
    if var until = fields["until"]?.object {
      for key in ["id", "created"] { until[key] = nil }
      fields["until"] = .object(until)
    }
    return .object(fields)
  }

  @Test(arguments: Condition.allCases)
  func aPauseOfItselfStoresWhatAnImmediatePauseStores(_ condition: Condition) throws {
    let sbd = try Instance(config: condition == .slack ? SlackFixtures.config : [:])
    let other = try sbd.new(name: "other")
    let now = try sbd.liveIdle("now")
    let own = try sbd.midTurn("own")
    let flags =
      condition.flags + [
        "--reason", "wait for Alex", "--message", "go on", "--remind-after", "2036-01-01 09:00",
      ]

    try sbd.pauseJSON(now.id, flags, env: sbd.inside(other.id))
    try sbd.pauseItself(own.id, flags)
    let requested = try #require(try sbd.pending(own.id))
    sbd.endTurn()
    try sbd.waitForPausedExit(now.id)
    try sbd.expectPausedAfterTheReply(own.id)

    let expected = try shared(try sbd.pauseField(now.id))
    let applied = try sbd.pauseField(own.id)
    #expect(try shared(applied) == expected)
    #expect(try shared(try sbd.waitForEvent(own.id, "paused").data) == expected)
    #expect(try shared(try sbd.waitForEvent(now.id, "paused").data) == expected)
    #expect((expected["until"] == nil) == (condition == .none), "\(expected.text)")
    #expect(applied?["until"] == requested["until"])
  }

  enum MetMidTurn: String, CaseIterable, Sendable { case date, session }

  /// Neither condition may cut the turn. The next tick after the pause applies settles it.
  @Test(arguments: MetMidTurn.allCases)
  func aConditionMetMidTurnResumesTheSessionAfterThePauseApplies(_ met: MetMidTurn) throws {
    let sbd = try Instance()
    let other = try sbd.idleSession(name: "other")
    let s = try sbd.midTurn()
    try sbd.pauseItself(s.id, ["--until", met == .date ? "1h" : "session:other"])
    let mark = try sbd.lastEventId(s.id)

    switch met {
    case .date: try sbd.advanceClock(2 * hourMs)
    case .session:
      try sbd.sb("done", other.id)
      try sbd.advanceClock(1)
    }
    try sbd.expectPending(s.id)
    #expect(try sbd.count("unpaused", of: s.id) == 0)
    #expect(try sbd.count("wait-resolved", of: s.id) == 0)
    sbd.endTurn()

    try sbd.expectResumedOnce(s.id, after: mark, because: met == .date ? "the time came" : "it did")
  }

  @Test func aPRThatMergesMidTurnResumesTheSessionAfterThePauseApplies() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github)
    let s = try chartsSession(sbd)
    let mark = try sbd.lastEventId(s.id)
    try sbd.sb("send", s.id, "slow held")
    try sbd.waitForTool(s.id, after: mark)
    try sbd.pauseItself(s.id, ["--until", "#18303"])

    github.change(18303) {
      $0["state"] = "MERGED"
      $0["mergedAt"] = .string(stamp(60))
    }
    try sbd.poll(all: true)
    try #require(try sbd.get(s.id).pr?.state == .merged)
    try sbd.expectPending(s.id)
    sbd.endTurn()
    try sbd.waitForEvent(s.id, "paused", after: mark)
    try sbd.waitFor("the poll that resumes the session", timeout: 30) {
      try sbd.poll()
      return try sbd.count("unpaused", of: s.id, after: mark) > 0
    }

    try sbd.expectResumedOnce(s.id, after: mark, because: "it merged")
  }

  /// The condition counts from the request, so a reply that sbd read during the turn is the answer.
  @Test func aSlackReplyMidTurnIsTheAnswerOnceThePauseApplies() throws {
    let sbd = try Instance(config: SlackFixtures.config)
    let s = try sbd.midTurn()
    try sbd.pauseItself(s.id, ["--until", SlackExample.root, "--reason", slackReason])
    let created = Int64(try #require(try sbd.pending(s.id)?["until"]?["created"]?.int))
    let reply = SlackFixtures.ts(created + 60_000)
    try sbd.writeSlackThread([SlackReply(ts: reply, user: SlackFixtures.other, name: "Other", text: "Use v2.")])

    try sbd.pollThenTick()

    let row = try #require(try sbd.slackThreadRow())
    try #require(row["lastReplyTs"]?.string == reply, "\(row.text)")
    try sbd.expectPending(s.id)
    #expect(try sbd.count("pause-answer", of: s.id) == 0)
    sbd.endTurn()

    try sbd.expectPausedAfterTheReply(s.id)
    let due = try sbd.waitForAnswer(s.id)
    #expect(
      due.reason
        == "Other answered in Slack: \(ReplyWaitTests.replyLink(reply)) (paused by itself: \(slackReason))")
    #expect(try sbd.pauseField(s.id) != nil)
    #expect(try sbd.count("unpaused", of: s.id) == 0)
  }

  @Test func aReminderThatComesDueMidTurnNeedsYouOnceThePauseApplies() throws {
    let sbd = try Instance()
    let s = try sbd.midTurn()
    try sbd.pauseItself(s.id, ["--remind-after", "1h", "--reason", "wait for Alex"])

    try sbd.advanceClock(2 * hourMs)
    try sbd.expectPending(s.id)
    #expect(try sbd.get(s.id).state == .working)
    sbd.endTurn()

    try sbd.expectPausedAfterTheReply(s.id)
    let due = try sbd.waitFor(s.id, "the reminder") { $0.state == .needsYou }
    #expect(due.pauseDue == .reminder)
    #expect(due.reason == "Reminder: still paused after 1h: paused by itself: wait for Alex")
  }

  // MARK: Messages and a restart

  /// One message waits from before the request, and one comes after it. Neither starts a turn or keeps the pause from
  /// applying, and both follow the resume message in order.
  @Test func messagesWaitForTheResumeAndThePendingPauseSurvivesARestart() throws {
    let sbd = try Instance()
    let s = try sbd.midTurn()
    let mark = try sbd.lastEventId(s.id)
    try sbd.sb("send", s.id, "before the request")
    try sbd.pauseItself(s.id, ["--reason", "wait for Alex"])
    let sent = try #require(JSON.parse(try sbd.sb("send", "--json", s.id, "after the request")))
    #expect(sent["delivery"] == "queued")
    #expect(sent["held"]?.string != nil, "\(sent.text)")
    let line = try #require(try sbd.sb("get", s.id).split(separator: "\n").first { $0.contains("queued:") })
    #expect(line.contains("resume"), "\(line)")
    let slot = try sbd.pending(s.id)

    sbd.stopSbd()
    try sbd.startSbd()

    try sbd.advanceClock(1)
    try sbd.expectPending(s.id)
    #expect(try sbd.pending(s.id) == slot)
    sbd.endTurn()
    try sbd.expectPausedAfterTheReply(s.id, after: mark)
    #expect(try sbd.promptsSince(s.id, after: mark).isEmpty)
    #expect(try sbd.heldCount(s.id) == 2)

    try sbd.sb("resume", s.id)

    let prompts = try sbd.waitForPrompts(s.id, after: mark, count: 3)
    #expect(prompts.first?.hasPrefix("\(yourself) (wait for Alex)") == true, "\(prompts)")
    #expect(Array(prompts.dropFirst()) == ["before the request", "after the request"])
    #expect(try sbd.heldCount(s.id) == nil)
  }

  /// `sb stop` ends the turn without a Stop. The queued message would start claude again if the pause didn't apply
  /// first.
  @Test func aClaudeThatExitsMidTurnIsPausedAndNotLaunchedForAQueuedMessage() throws {
    let sbd = try Instance()
    let s = try sbd.midTurn()
    try sbd.pauseItself(s.id)
    try sbd.sb("send", s.id, "check the logs")
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("stop", s.id)

    try sbd.waitForEvent(s.id, "paused", after: mark)
    try sbd.waitForPausedExit(s.id)
    try sbd.tickThrice()
    try sbd.expectStillPaused(s.id, after: mark)
    #expect(try sbd.pending(s.id) == nil)
    #expect(try sbd.heldCount(s.id) == 1)
  }

  @Test func aStoredActionThatSbdCanNotReadDoesNotStopTheLoad() throws {
    let sbd = try Instance()
    let bad = try sbd.new(name: "bad")
    let good = try sbd.new(name: "good")
    sbd.stopSbd()
    let slot = #"{"requested":5,"pause":{"by":"martian","since":1}}"#
    let r = try sbd.sqlite(
      "UPDATE sessions SET json = json_set(json, '$.atTurnEnd', json('\(slot)')) WHERE id = '\(bad.id)'")
    try #require(r.status == 0, "\(r.stderr)")

    try sbd.startSbd()

    #expect(try Set(sbd.client.sessions().map(\.id)).isSuperset(of: [bad.id, good.id]))
    let slotAfter = try sbd.summaryJSON(bad.id)["atTurnEnd"]
    #expect(slotAfter == nil || slotAfter == .null)
    #expect(try sbd.pauseField(bad.id) == nil)
  }

  // MARK: Cancelling and replacing

  @Test(arguments: [(nil, false), ("carry on now", false), (nil, true)] as [(String?, Bool)])
  func aResumeCancelsThePendingPauseAndDeliversTheMessages(_ message: String?, _ byItself: Bool) throws {
    let sbd = try Instance()
    let s = try sbd.midTurn()
    try sbd.pauseItself(s.id)
    try sbd.sb("send", s.id, "held note")
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb(
      ["resume", s.id] + (message.map { ["--message", $0] } ?? []), env: byItself ? sbd.inside(s.id) : [:])

    #expect(try sbd.pending(s.id) == nil)
    let cancelled = try sbd.events(s.id, after: mark).filter { $0.kind == "turn-end-cancelled" }
    #expect(cancelled.count == 1)
    #expect(cancelled.first?.data["reason"]?.string?.isEmpty == false, "\(cancelled.map(\.data.text))")
    sbd.endTurn()

    // Each prompt's turn ends after the turn that was running, so the last Stop shows that no other prompt came.
    let expected = ["held note"] + (message.map { [$0] } ?? [])
    try sbd.waitFor("the turn of each message", timeout: 30) {
      try sbd.count("Stop", of: s.id, after: mark) == expected.count + 1
    }
    #expect(try sbd.promptsSince(s.id, after: mark).sorted() == expected.sorted())
    try sbd.advanceClock(1)
    #expect(try sbd.get(s.id).claudePid == s.claudePid)
    #expect(try sbd.pauseField(s.id) == nil)
    #expect(try sbd.count("paused", of: s.id) == 0)
    #expect(try sbd.launchEvents(s.id, after: mark).isEmpty)
  }

  @Test func aProjectResumeCancelsThePendingPauseOfAMember() throws {
    let sbd = try Instance()
    let s = try sbd.midTurn()
    _ = try sbd.addGroup("Flags", [s.id])
    try sbd.pauseItself(s.id)
    let mark = try sbd.lastEventId(s.id)

    let report = try #require(JSON.parse(try sbd.sb("resume", "--project", "Flags", "--json")))

    #expect(sbd.results(report) == [s.id: "resumed"], "\(report.text)")
    #expect(try sbd.pending(s.id) == nil)
    #expect(try sbd.count("turn-end-cancelled", of: s.id, after: mark) == 1)
    sbd.endTurn()
    try sbd.waitForEvent(s.id, "Stop", after: mark)
    try sbd.advanceClock(1)
    #expect(try sbd.get(s.id).live)
    #expect(try sbd.count("paused", of: s.id) == 0)
  }

  enum Replacer: String, CaseIterable, Sendable { case you, anotherSession, project }

  /// A pause from elsewhere applies at once, and claude stops after its running call, as it does without a pending pause.
  @Test(arguments: Replacer.allCases)
  func anImmediatePauseReplacesThePendingOne(_ replacer: Replacer) throws {
    let sbd = try Instance()
    let s = try sbd.midTurn()
    let other = try sbd.new(name: "other")
    _ = try sbd.addGroup("Flags", [s.id])
    try sbd.pauseItself(s.id, ["--reason", "wait for Alex", "--until", "1h"])
    let expected: String

    switch replacer {
    case .you:
      try sbd.pauseJSON(s.id, ["--reason", "free CPU"])
      expected = "Paused by you: free CPU"
    case .anotherSession:
      try sbd.pauseJSON(s.id, ["--reason", "free CPU"], env: sbd.inside(other.id))
      expected = "Paused by other: free CPU"
    case .project:
      let report = try sbd.pauseJSON("Flags", ["--reason", "free CPU"])
      #expect(sbd.results(report) == [s.id: "paused"], "\(report.text)")
      expected = "Paused by you: free CPU"
    }

    #expect(try sbd.pending(s.id) == nil)
    #expect(try sbd.get(s.id).reason == expected)
    #expect(try sbd.count("paused", of: s.id) == 1)
    #expect(try sbd.count("stopped", of: s.id) == 0)
    #expect(try sbd.count("Stop", of: s.id) == 0)
    sbd.endTurn()
    try sbd.waitForPausedExit(s.id)
    try sbd.advanceClock(1)
    #expect(try sbd.get(s.id).reason == expected)
    #expect(try sbd.pauseField(s.id)?["itself"] != true)
    #expect(try sbd.count("paused", of: s.id) == 1)
  }

  /// sbd checks a condition at the request, so claude can still act on the refusal.
  @Test func aRefusedRequestKeepsTheEarlierOneAndALaterOneReplacesIt() throws {
    let sbd = try Instance()
    let s = try sbd.midTurn()
    try sbd.pauseItself(s.id, ["--reason", "one"])
    let first = try sbd.pending(s.id)
    let refused = [
      ["--until", "session:nosuch"], ["--until", "session:\(s.id)"], ["--until", "30"],
      ["--until", "2020-01-01 09:00"],
      ["--remind-after", "soon"],
    ]
    for flags in refused {
      let r = try sbd.run(["pause", s.id, "--reason", "bad"] + flags, env: sbd.inside(s.id))
      #expect(r.status != 0, "\(flags): \(r.stdout)")
      #expect(try sbd.pending(s.id) == first, "\(flags)")
    }

    let out = try sbd.sb(["pause", s.id, "--reason", "two"], env: sbd.inside(s.id))

    #expect(out.contains(note), "\(out)")
    #expect(try sbd.count("pause-requested", of: s.id) == 2)
    sbd.endTurn()
    #expect(try sbd.expectPausedAfterTheReply(s.id).reason == "Paused by itself: two")
  }

  // MARK: Refusals

  enum Refusal: String, CaseIterable, Sendable { case alreadyPaused, managerConversation, groupChat }

  @Test(arguments: Refusal.allCases)
  func aPauseOfItselfIsRefusedAndStoresNothing(_ refusal: Refusal) throws {
    let sbd = try Instance()
    let id: String
    let says: String
    switch refusal {
    case .alreadyPaused:
      id = try sbd.pausedStopped("t", ["--reason", "one", "--until", "9h"]).id
      says = "Paused by you: one; resumes when"
    case .managerConversation:
      id = try sbd.id(of: try #require(JSON.parse(try sbd.sb("manager", "--json"))))
      says = "only the user can pause"
    case .groupChat:
      _ = try sbd.addGroup("Flags")
      id = try sbd.chatOf("Flags")
      says = "only the user can pause"
    }
    let before = try sbd.pauseField(id)

    let r = try sbd.run(["pause", id, "--reason", "two", "--until", "1h"], env: sbd.inside(id))

    #expect(r.status != 0, "\(r.stdout)")
    #expect(r.stderr.contains(says), "\(r.stderr)")
    #expect(try sbd.pauseField(id) == before)
    #expect(try sbd.pending(id) == nil)
    #expect(try sbd.count("pause-requested", of: id) == 0)
  }
}
