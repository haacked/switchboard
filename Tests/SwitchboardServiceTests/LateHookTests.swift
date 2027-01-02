import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let id = "s1"

/// A host can deliver a hook of a turn after the prompt of the next turn. That hook must not count for the newer prompt
/// (#821, #1410).
@Suite(.timeLimit(.minutes(1))) struct LateHookTests {
  /// A session on the host mini. Every clock below counts ms from `start`.
  private struct Bench {
    let service: Service
    let home: Home
    let start = nowMs() - 600_000

    /// Applies a hook that claude ran `clock` ms after `start`, and returns whether sbd recorded it.
    @discardableResult
    func hook(_ kind: String, _ fields: [String: JSON], clock: Int64, ns: Int64 = 0) throws -> Bool {
      let hookId = try hostEventID(at: start + clock, ns: ns)
      let payload = JSON.object(["hook_event_name": .string(kind), "session_id": "u-s1"].merging(fields) { $1 })
      return try onQueue(service) { try service.applyHostEvent(id, hookId, payload) != nil }
    }

    func prompt(_ text: String, _ promptId: JSON?, clock: Int64, ns: Int64 = 0) throws {
      var fields: [String: JSON] = ["prompt": .string(text)]
      fields["prompt_id"] = promptId
      try hook("UserPromptSubmit", fields, clock: clock, ns: ns)
    }

    /// The prompt of the report's turn, which the host's spool held until after the follow-up prompt.
    func latePrompt(_ text: String) throws {
      try whileRecordingSpool(service) { try prompt(text, "report", clock: 2_000) }
    }

    @discardableResult
    func stop(_ reply: String, _ promptId: JSON?, clock: Int64, tasks: JSON? = nil) throws -> Bool {
      var fields: [String: JSON] = ["last_assistant_message": .string(reply)]
      fields["prompt_id"] = promptId
      fields["background_tasks"] = tasks
      return try hook("Stop", fields, clock: clock)
    }

    func record(_ kind: String, _ data: JSON = [:]) { service.queue.sync { _ = service.record(id, kind, data) } }

    func idle() { record("idle") }

    /// Reads a transcript whose last reply claude wrote `clock` ms after `start`. `activity` is the clock of its last
    /// line. Without one, that line is newer than everything that sbd recorded.
    func applyTail(_ reply: String, clock: Int64?, activity: Int64? = nil, known: Service.KnownReply? = nil) {
      let tail = TranscriptTail(
        lastReply: reply, lastReplyAt: clock.map { start + $0 },
        lastActivity: activity.map { start + $0 } ?? nowMs() + 60_000)
      service.queue.sync { service.applyTail(tail, to: id, offset: 0, known: known) }
    }

    /// What sbd holds when it starts to read the transcript.
    func startRead() throws -> Service.KnownReply {
      try onQueue(service) { service.knownReply(try #require(service.entries[id])) }
    }

    /// What a restarted sbd reads from the log.
    func replayed() throws -> SessionFacts {
      try onQueue(service) { try service.replayedLog(try #require(service.entries[id]).session).facts }
    }

    func facts() throws -> SessionFacts { try #require(service.queue.sync { service.entries[id]?.facts }) }

    func events(_ kind: String) throws -> [Event] {
      try service.queue.sync { try service.store.events(session: id, kinds: [kind]) }
    }

    /// The report's turn of #821 before any of its hooks arrived.
    func askThenFollowUp() throws {
      try prompt("Fix it.", "p1", clock: 0)
      try stop("Should I merge?", "p1", clock: 1_000)
      try prompt("Is it ready?", "follow-up", clock: 30_000)
    }

    /// The report's turn of #821, up to the follow-up prompt that sbd sends after `idle` ended the turn.
    func askThenReportThenFollowUp() throws {
      try prompt("Fix it.", "p1", clock: 0)
      try stop("Should I merge?", "p1", clock: 1_000)
      try prompt("<task-notification>done</task-notification>", "report", clock: 2_000)
      idle()
      try prompt("Is it ready?", "follow-up", clock: 30_000)
    }
  }

  private func withSession(_ body: (Bench) throws -> Void) throws {
    try withHostService { service, home in
      let s = remoteSession(id)
      try service.store.save(s)
      let b = Bench(service: service, home: home)
      service.queue.sync { service.entries[id] = Service.Entry(session: s) }
      try b.hook("SessionStart", ["source": "startup"], clock: -1_000)
      try body(b)
    }
  }

  // MARK: A late end

  @Test func aLateStopIsNoReplyToTheNewerPrompt() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()
      let job: JSON = [["id": "b1", "status": "running", "type": "shell"]]

      try b.stop("The job finished.", "report", clock: 5_000, tasks: job)

      let late = try b.facts()
      #expect(late.turnRunning)
      #expect(late.promptSinceReply)
      #expect(late.lastReply == "Should I merge?")
      #expect(late.jobs == 0)

      try b.stop("Yes, it is ready.", "follow-up", clock: 40_000)

      let replied = try b.facts()
      #expect(!replied.turnRunning)
      #expect(!replied.promptSinceReply)
      #expect(replied.lastReply == "Yes, it is ready.")
    }
  }

  /// The user can change the permission mode between the two turns.
  @Test func aLateStopLeavesTheNewerPermissionMode() throws {
    try withSession { b in
      try b.hook("UserPromptSubmit", ["prompt": "Go.", "prompt_id": "p2", "permission_mode": "plan"], clock: 9_000)

      try b.hook("Stop", ["prompt_id": "p1", "permission_mode": "acceptEdits"], clock: 5_000)

      #expect(try b.facts().permissionMode == "plan")
    }
  }

  @Test func aLateStopAfterTheNewerReplyLeavesThatReplyTheLast() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()
      try b.stop("Yes, it is ready.", "follow-up", clock: 40_000)

      try b.stop("The job finished.", "report", clock: 5_000)

      #expect(try b.facts().lastReply == "Yes, it is ready.")
    }
  }

  @Test(
    arguments: [
      Named("StopFailure", ("StopFailure", ["error": "authentication_failed"])),
      Named("the idle prompt", ("Notification", ["notification_type": "idle_prompt"])),
    ] as [Named<(String, [String: JSON])>])
  func aLateEndWithoutAReplyLeavesTheNewerTurnRunning(_ end: Named<(String, [String: JSON])>) throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()

      try b.hook(end.value.0, end.value.1.merging(["prompt_id": "report"]) { $1 }, clock: 5_000)

      let facts = try b.facts()
      #expect(facts.turnRunning)
      #expect(facts.turnFailure == nil)
    }
  }

  /// How the newer turn ended before a late hook came, or nil while it runs.
  enum NewerEnd: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case stop, idle, denial
  }

  /// No hook of the newer turn is left to close what a late hook would open.
  @Test(arguments: ["PreToolUse", "PermissionRequest"], NewerEnd.allCases)
  func aLateToolHookOpensNothingAfterTheNewerTurnEnded(_ kind: String, _ end: NewerEnd) throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()
      switch end {
      case .stop: try b.stop("Yes, it is ready.", "follow-up", clock: 40_000)
      case .idle: b.idle()
      case .denial:
        try b.hook("PermissionRequest", Self.call("follow-up"), clock: 35_000)
        let card = try #require(try b.facts().cards.first).id
        b.record("answered", ["card": .number(Double(card)), "behavior": "deny"])
      }
      // It closes a call, so sbd still applies it.
      try b.hook("PostToolUse", Self.call("follow-up"), clock: 34_000)

      try b.hook(kind, Self.call("report"), clock: 4_000)
      try b.stop("The job finished.", "report", clock: 5_000)

      let facts = try b.facts()
      #expect(!facts.turnRunning)
      #expect(facts.openPermission == nil)
      #expect(facts.cards.isEmpty)
      let replayed = try b.replayed()
      #expect(!replayed.turnRunning)
      #expect(replayed.cards.isEmpty)
      // One ended the report's turn, and the other is the newer turn's own end.
      #expect(try b.events("idle").count == (end == .idle ? 2 : 1))
    }
  }

  /// What sbd recorded of the older turn's end before it read the transcript.
  enum OlderEnd: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case stop, failure, nothing
  }

  /// The transcript still ends with the older turn's text when the newer turn wrote none.
  @Test(arguments: OlderEnd.allCases, [(5_000, true), (30_000, false), (35_000, false)] as [(Int64, Bool)])
  func theTranscriptsTextCountsOnlyWhenItWasWrittenAfterThePrompt(
    _ end: OlderEnd, _ written: (clock: Int64, awaitsReply: Bool)
  ) throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()
      switch end {
      case .stop: try b.stop("Done.", "report", clock: 5_000)
      case .failure:
        try b.hook(
          "StopFailure", ["error": "rate_limit", "last_assistant_message": "Done.", "prompt_id": "report"],
          clock: 5_000)
      case .nothing: break
      }
      b.idle()

      b.applyTail("Done.", clock: written.clock)

      let facts = try b.facts()
      #expect(facts.promptSinceReply == written.awaitsReply)
      #expect(facts.lastReply == (written.awaitsReply ? "Should I merge?" : "Done."))
    }
  }

  @Test func theOlderTextStaysOutAfterAStopWithoutText() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()
      try b.stop("The job finished.", "report", clock: 5_000)
      try b.hook("Stop", ["prompt_id": "follow-up"], clock: 40_000)

      b.applyTail("The job finished.", clock: 5_000)

      #expect(try b.facts().lastReply != "The job finished.")
    }
  }

  @Test func theOlderTextIsNoReplyToAThirdPromptEither() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()
      try b.stop("The job finished.", "report", clock: 5_000)
      b.idle()
      try b.prompt("Go on.", "third", clock: 50_000)
      b.idle()

      b.applyTail("The job finished.", clock: 5_000)

      #expect(try b.facts().promptSinceReply)
    }
  }

  /// sbd then can't tell whether the text is older than the prompt.
  @Test func theTranscriptsTextIsNoReplyWhenTheLogCantBeRead() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()
      b.idle()
      try changeSchema(b.home, "ALTER TABLE events RENAME COLUMN data TO payload")

      b.applyTail("The job finished.", clock: 5_000)

      #expect(try b.facts().promptSinceReply)
    }
  }

  /// A `/resume` in the pane opens another conversation, whose last reply can be older than every prompt here.
  @Test func theLastReplyOfAResumedConversationCountsWhateverItsAge() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()
      try b.stop("Yes, it is ready.", "follow-up", clock: 40_000)
      try b.hook("SessionStart", ["source": "resume", "session_id": "u-older"], clock: 50_000)

      b.applyTail("From last week.", clock: -500_000)

      #expect(try b.facts().lastReply == "From last week.")
    }
  }

  // MARK: A reply with the text of the one before it

  /// Claude answers a later prompt with the text of its last reply, and that Stop is lost (#1417).
  @Test(arguments: ["OK", "Should I merge?"])
  func aRepeatedReplyAnswersTheNewerPrompt(_ reply: String) throws {
    try withSession { b in
      try b.prompt("Fix it.", "p1", clock: 0)
      try b.stop(reply + "\n", "p1", clock: 1_000)
      let first = try b.facts().lastReplyEvent
      try b.prompt("Now the docs.", "p2", clock: 30_000)
      b.idle()

      b.applyTail(reply, clock: 35_000, activity: 35_000)
      b.applyTail(reply, clock: 35_000, activity: 35_000)

      let facts = try b.facts()
      #expect(!facts.promptSinceReply)
      #expect(facts.lastReplyEvent != first)
      #expect(facts.lastReply == reply)
      #expect((facts.lastAsk?.value.stop == facts.lastReplyEvent) == (reply != "OK"))
      let marked = try b.events("reconciled").filter { $0.data[SessionFacts.repeatedReplyKey]?.bool == true }
      #expect(marked.map(\.id) == [facts.lastReplyEvent])
      let replayed = try b.replayed()
      #expect(!replayed.promptSinceReply)
      #expect(replayed.lastReplyEvent == facts.lastReplyEvent)
      #expect(replayed.lastAsk == facts.lastAsk)
    }
  }

  @Test(arguments: [1_000, 29_999, nil] as [Int64?])
  func theOldReplyIsNoReplyToTheNewerPrompt(_ written: Int64?) throws {
    try withSession { b in
      try b.askThenFollowUp()
      b.idle()

      b.applyTail("Should I merge?", clock: written)

      #expect(try b.facts().promptSinceReply)
      #expect(try b.replayed().promptSinceReply)
    }
  }

  @Test func aRepeatedReplyOfAnotherConversationIsNoReplyToThePrompt() throws {
    try withSession { b in
      try b.askThenFollowUp()
      b.idle()
      try b.hook("SessionStart", ["source": "resume", "session_id": "u-older"], clock: 40_000)

      b.applyTail("Should I merge?", clock: 45_000)

      #expect(try b.facts().promptSinceReply)
    }
  }

  /// What sbd recorded after the newer prompt before it read the transcript.
  enum RecordedEnd: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case nothing, idle, stopWithoutText, stopThenStopWithoutText
  }

  /// Text with a time at or after the newer prompt answers it, whether or not it repeats the last reply. A transcript
  /// is read once per connection, so the text must count also while the turn still runs. After a Stop without text,
  /// sbd can't tell a repeat from the text that an earlier Stop of the same turn reported, so the repeat counts as read.
  @Test(
    arguments: RecordedEnd.allCases,
    [("OK", 35_000, true), ("Done.", 35_000, true), ("OK", 1_000, false), ("OK", nil, false)]
      as [(String, Int64?, Bool)])
  func textWrittenAfterThePromptAnswersItWhateverSbdRecordedOfTheTurn(
    _ end: RecordedEnd, _ tail: (reply: String, clock: Int64?, isNew: Bool)
  ) throws {
    try withSession { b in
      try b.prompt("Fix it.", "p1", clock: 0)
      try b.stop("OK", "p1", clock: 1_000)
      try b.prompt("Now the docs.", "p2", clock: 30_000)
      switch end {
      case .nothing: break
      case .idle: b.idle()
      case .stopWithoutText: try b.hook("Stop", ["prompt_id": "p2"], clock: 40_000)
      case .stopThenStopWithoutText:
        try b.stop("OK", "p2", clock: 35_000)
        try b.hook("Stop", ["prompt_id": "p2"], clock: 36_000)
      }
      let stopped = end == .stopWithoutText || end == .stopThenStopWithoutText
      let isNew = tail.isNew && !(stopped && tail.reply == "OK")
      let before = try b.facts()

      b.applyTail(tail.reply, clock: tail.clock)
      if end == .nothing { b.idle() }

      let facts = try b.facts()
      #expect(!facts.turnRunning)
      #expect((facts.lastReplyEvent != before.lastReplyEvent) == isNew)
      #expect(facts.lastReply == (isNew ? tail.reply : before.lastReply))
      #expect(facts.promptSinceReply == (!stopped && !isNew))
      let replayed = try b.replayed()
      #expect(replayed.lastReplyEvent == facts.lastReplyEvent)
      #expect(replayed.promptSinceReply == facts.promptSinceReply)
    }
  }

  /// While a turn runs, sbd records the transcript's text only with newer activity, whatever the text.
  @Test(arguments: ["OK", "Done."])
  func textReadWhileATurnRunsNeedsNewerActivity(_ reply: String) throws {
    try withSession { b in
      try b.prompt("Fix it.", "p1", clock: 0)
      try b.stop("OK", "p1", clock: 1_000)
      try b.prompt("Now the docs.", "p2", clock: 30_000)

      b.applyTail(reply, clock: 35_000, activity: 0)

      #expect(try b.events("reconciled").isEmpty)
      #expect(try b.facts().promptSinceReply)
    }
  }

  /// The session wrote a card in the second turn. sbd then missed that turn's Stop, and maybe the next turn's prompt.
  @Test(arguments: [true, false])
  func aRepeatedReplyEndsTheCardOfAnEarlierTurn(_ missedPrompt: Bool) throws {
    try withSession { b in
      try b.prompt("Fix it.", "p1", clock: 0)
      try b.stop("OK", "p1", clock: 1_000)
      try b.prompt("Now the docs.", "p2", clock: 30_000)
      b.record(Triage.sessionEvent, ["title": "Pick", "kind": "question", "summary": "It asks.", "options": []])
      b.idle()
      try #require(try b.facts().sessionSummary != nil)

      // sbd records the card at the real time, which is 600,000 ms after `start`.
      func line(_ role: String, _ content: String, clock: Int64) -> String {
        let time = Date(timeIntervalSince1970: Double(b.start + clock) / 1000).ISO8601Format()
        return #"{"type":"\#(role)","message":{"role":"\#(role)","content":\#(content)},"timestamp":"\#(time)"}"#
      }
      var lines = [line("assistant", #"[{"type":"text","text":"OK"}]"#, clock: 665_000)]
      if missedPrompt { lines.insert(line("user", #""Go on.""#, clock: 660_000), at: 0) }
      let dir = try tempFolder()
      defer { try? FileManager.default.removeItem(atPath: dir) }
      let path = "\(dir)/t.jsonl"
      try (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
      let transcript = ClaudeTranscript(path: path, machine: LocalMachine())

      let known = try b.startRead()
      let tail = transcript.tail()
      let card = known.endedCard(tail, in: transcript, offset: 0)
      b.service.queue.sync { b.service.applyTail(tail, to: id, offset: 0, endedCard: card, known: known) }

      let facts = try b.facts()
      #expect(!facts.promptSinceReply)
      #expect((facts.sessionSummary == nil) == missedPrompt)
    }
  }

  // MARK: A `/resume` during the read of the transcript

  @Test func aReadOfTheConversationBeforeAResumeChangesNothing() throws {
    try withSession { b in
      try b.askThenFollowUp()
      b.idle()
      let known = try b.startRead()
      try b.hook("SessionStart", ["source": "resume", "session_id": "u-other"], clock: 40_000)
      let before = try b.facts()

      b.applyTail("Yes, it is ready.", clock: 35_000, known: known)

      #expect(try b.events("reconciled").isEmpty)
      let after = try b.facts()
      #expect(after.lastReply == before.lastReply)
      #expect(after.lastActivity == before.lastActivity)
    }
  }

  /// A live SessionStart waits for the reconcile, so sbd applies the read before it. The facts are then those of a Stop
  /// that arrived before the `/resume`.
  @Test(arguments: [true, false])
  func aReplyReadBeforeAResumeStaysAsAfterAnOnTimeStop(_ onTime: Bool) throws {
    try withSession { b in
      try b.askThenFollowUp()
      if onTime {
        try b.stop("Yes, it is ready.", "follow-up", clock: 35_000)
      } else {
        b.idle()
        b.applyTail("Yes, it is ready.", clock: 35_000, known: try b.startRead())
      }

      try b.hook("SessionStart", ["source": "resume", "session_id": "u-other"], clock: 40_000)

      let facts = try b.facts()
      #expect(facts.lastReply == "Yes, it is ready.")
      #expect(!facts.promptSinceReply)
    }
  }

  @Test func aReadOfTheSameConversationCountsAfterAResumeOfIt() throws {
    try withSession { b in
      try b.askThenFollowUp()
      b.idle()
      let known = try b.startRead()
      try b.hook("SessionStart", ["source": "resume"], clock: 40_000)

      b.applyTail("Yes, it is ready.", clock: 35_000, known: known)

      #expect(try b.facts().lastReply == "Yes, it is ready.")
    }
  }

  // MARK: A late end of a conversation

  /// A `/clear` or a relaunch starts another conversation, whose prompt can arrive before the end of the older one.
  @Test(arguments: ["clear", "other"])
  func aLateSessionEndLeavesTheNewerTurnRunning(_ reason: String) throws {
    try withSession { b in
      try b.prompt("Fix it.", "p2", clock: 10_000)

      try b.hook("SessionEnd", ["reason": .string(reason), "prompt_id": "p1"], clock: 5_000)

      let facts = try b.facts()
      #expect(facts.turnRunning)
      #expect(facts.live)
    }
  }

  @Test func aLatePermissionNotificationOpensNoPromptInTheNewerTurn() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()

      try b.hook(
        "Notification", ["notification_type": "permission_prompt", "prompt_id": "report"], clock: 5_000)

      #expect(try b.facts().openPermission == nil)
    }
  }

  @Test func aPermissionRequestOfTheNewestPromptKeepsItsCardWhateverTheClockSays() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()

      // A Stop hook can continue the turn after its Stop.
      try b.stop("Yes, it is ready.", "follow-up", clock: 29_000)
      try b.hook("PermissionRequest", Self.call("follow-up"), clock: 29_500)
      try b.stop("The job finished.", "report", clock: 5_000)

      #expect(try b.facts().cards.count == 1)
    }
  }

  /// sbd measures the host's clock again on each connection, and then gives the older Stop the later time.
  @Test func aStopIsLateByTheHostsClockWhateverTimeSbdGivesIt() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()
      let stamp = HostEventStamp(id: try hostEventID(at: b.start + 29_900), site: .host("mini"), t: nowMs())

      try onQueue(b.service) {
        _ = try b.service.hook(
          [
            "session": .string(id),
            "payload": ["hook_event_name": "Stop", "prompt_id": "report", "last_assistant_message": "Old."],
          ], stamp: stamp)
      }

      #expect(try b.facts().turnRunning)
    }
  }

  @Test func aStopInTheMillisecondBeforeThePromptIsLate() throws {
    try withSession { b in
      try b.prompt("Fix it.", "p2", clock: 2_000, ns: 900_000)

      try b.stop("Old.", "p1", clock: 2_000)

      #expect(try b.facts().turnRunning)
    }
  }

  /// A turn can start without a prompt.
  @Test func aLateStopLeavesATurnThatStartedAfterTheNewestReply() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()
      try b.stop("Yes, it is ready.", "follow-up", clock: 40_000)
      try b.hook("PermissionRequest", Self.call("other"), clock: 41_000)

      try b.stop("The job finished.", "report", clock: 5_000)

      #expect(try b.facts().cards.count == 1)
    }
  }

  private static func call(_ promptId: JSON, _ extra: [String: JSON] = [:]) -> [String: JSON] {
    ["tool_name": "Bash", "tool_input": ["command": "make"], "prompt_id": promptId].merging(extra) { $1 }
  }

  /// The prompt of the late Stop never reached sbd.
  @Test func aStopOfAnUnknownPromptThatRanBeforeTheNewestPromptIsLate() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()

      try b.stop("Lost.", "unknown", clock: 5_000)

      #expect(try b.facts().turnRunning)
    }
  }

  /// The host's spool keeps a line until sbd recorded its event, so sbd records a late Stop too.
  @Test func aLateStopIsRecordedOnceUnderItsOwnKind() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()

      #expect(try b.stop("The job finished.", "report", clock: 5_000))
      #expect(try !b.stop("The job finished.", "report", clock: 5_000))

      let late = try b.events(Event.lateHook)
      #expect(late.count == 1)
      #expect(late.first?.data["hook"]?["last_assistant_message"] == "The job finished.")
      #expect(try b.events("Stop").count == 1)
    }
  }

  @Test func aRestartReadsALateStopTheSameWay() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()
      try b.stop("The job finished.", "report", clock: 5_000)

      let replayed = try b.replayed()

      #expect(replayed.turnRunning)
      #expect(replayed.promptSinceReply)
      #expect(replayed.lastReply == "Should I merge?")
    }
  }

  // MARK: An end that is not late

  /// sbd can miss a prompt, so a Stop can name one that the log doesn't hold.
  @Test func aStopOfAnUnknownPromptThatRanLaterEndsTheTurn() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()

      try b.stop("Done.", "unknown", clock: 40_000)

      let facts = try b.facts()
      #expect(!facts.turnRunning)
      #expect(facts.lastReply == "Done.")
    }
  }

  /// sbd measures the host's clock again on each connection, so a Stop can seem to run before its own prompt.
  @Test func aStopOfTheNewestPromptEndsTheTurnWhateverTheClockSays() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()

      try b.stop("Done.", "follow-up", clock: 29_000)

      #expect(try b.facts().lastReply == "Done.")
    }
  }

  /// Older Claude versions send no `prompt_id`, so only the host's clock tells their turns apart.
  @Test(arguments: [(1_000, false), (3_000, true)] as [(Int64, Bool)])
  func aStopWithoutAPromptIdCountsWhenItRanAfterThePrompt(_ clock: Int64, _ counts: Bool) throws {
    try withSession { b in
      try b.prompt("Fix it.", nil, clock: 2_000)

      try b.stop("Done.", nil, clock: clock)

      #expect(try b.facts().lastReply == (counts ? "Done." : nil))
    }
  }

  /// An sbd from before this build recorded no host id with the prompt.
  @Test func aStopAfterAPromptWithoutAHostIdEndsTheTurn() throws {
    try withSession { b in
      b.record("UserPromptSubmit", ["prompt": "Fix it.", "prompt_id": "p2"])

      try b.stop("Done.", "p1", clock: 1_000)

      #expect(try b.facts().lastReply == "Done.")
    }
  }

  /// A background subagent outlives the turn that started it, and its hooks name that turn.
  @Test func aSubagentsToolHookIsNotLate() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()

      try b.hook("PreToolUse", Self.call("report", ["agent_id": "a1"]), clock: 5_000)

      #expect(try b.events(Event.lateHook).isEmpty)
      #expect(try b.events("PreToolUse").count == 1)
    }
  }

  @Test func aSubagentsPromptMakesNoStopLate() throws {
    try withSession { b in
      try b.prompt("Fix it.", "p1", clock: 0)
      try b.hook("UserPromptSubmit", ["prompt": "Look.", "prompt_id": "sub", "agent_id": "a1"], clock: 5_000)

      try b.stop("Done.", "p1", clock: 4_000)

      #expect(try b.facts().lastReply == "Done.")
    }
  }

  // MARK: A late prompt

  @Test func aTurnThatArrivesWholeAfterTheNewerPromptIsNoReplyToIt() throws {
    try withSession { b in
      try b.askThenFollowUp()
      let before = try b.facts()

      try b.latePrompt("Check the job.")
      try b.hook("PreToolUse", Self.call("report"), clock: 3_000)
      try b.hook("PostToolUse", Self.call("report"), clock: 4_000)
      try b.stop("The job finished.", "report", clock: 5_000)

      for facts in [try b.facts(), try b.replayed()] {
        #expect(facts.turnRunning)
        #expect(facts.turnStarted == before.turnStarted)
        #expect(facts.promptSinceReply)
        #expect(facts.lastReply == "Should I merge?")
      }
      #expect(try b.events(Event.lateHook).count == 4)

      try b.stop("Yes, it is ready.", "follow-up", clock: 40_000)

      #expect(try b.facts().lastReply == "Yes, it is ready.")
      #expect(try !b.facts().promptSinceReply)
    }
  }

  @Test func aLatePromptStartsNoTurnAfterTheNewerReply() throws {
    try withSession { b in
      try b.askThenFollowUp()
      try b.stop("Yes, it is ready.", "follow-up", clock: 40_000)

      try b.latePrompt("Check the job.")

      let facts = try b.facts()
      #expect(!facts.turnRunning)
      #expect(!facts.promptSinceReply)
      #expect(facts.lastReply == "Yes, it is ready.")
    }
  }

  @Test func aLatePromptLeavesTheNewerCardAndPermissionMode() throws {
    try withSession { b in
      try b.askThenFollowUp()
      try b.hook(
        "PermissionRequest", Self.call("follow-up", ["permission_mode": "plan"]), clock: 31_000)

      try whileRecordingSpool(b.service) {
        try b.hook(
          "UserPromptSubmit", ["prompt": "Go.", "prompt_id": "report", "permission_mode": "acceptEdits"], clock: 2_000)
      }

      let facts = try b.facts()
      #expect(facts.cards.count == 1)
      #expect(facts.openPermission != nil)
      #expect(facts.permissionMode == "plan")
    }
  }

  @Test func aLatePromptIsRecordedOnceAndKeepsItsLinks() throws {
    try withSession { b in
      try b.askThenFollowUp()

      try b.latePrompt("See https://example.slack.com/archives/C0123456789/p1700000000000100")
      try b.latePrompt("See https://example.slack.com/archives/C0123456789/p1700000000000100")

      #expect(try b.events(Event.lateHook).count == 1)
      #expect(try b.events("UserPromptSubmit").count == 2)
      #expect(try b.facts().links.map(\.url) == ["https://example.slack.com/archives/C0123456789/p1700000000000100"])
    }
  }

  /// The message of a wait is sbd's own, and the user can send the same text later.
  @Test func aLatePromptOfSbdsMessageLeavesTheUsersSameTextToTheUser() throws {
    try withSession { b in
      try b.prompt("Fix it.", "p1", clock: 0)
      b.record("sent", ["text": "CI passed", "by": "sbd"])
      try b.prompt("Is it ready?", "follow-up", clock: 30_000)
      let prompts = try b.facts().prompts

      try b.latePrompt("CI passed")
      #expect(try b.facts().prompts == prompts)
      try b.prompt("CI passed", "p3", clock: 50_000)

      #expect(try b.facts().prompts == prompts + 1)
      #expect(try b.facts().interventions.all.map(\.kind) == [.prompt, .prompt])
    }
  }

  /// The paste of a message, as the log holds it.
  private func paste(_ text: String, at t: Int64, _ b: Bench) throws {
    try b.service.queue.sync {
      let event = try b.service.store.append(
        Event(session: id, t: t, kind: "pasting", data: ["text": .string(text)]))
      var entry = try #require(b.service.entries[id])
      entry.unconfirmedPastes.apply(event, with: &entry.facts, now: nowMs())
      b.service.entries[id] = entry
    }
  }

  @Test func aLatePromptConfirmsItsOwnPasteAndLeavesALaterOne() throws {
    try withSession { b in
      try b.prompt("Fix it.", "p1", clock: 0)
      try paste("Go on.", at: b.start + 1_500, b)
      try b.prompt("Is it ready?", "follow-up", clock: 30_000)
      try paste("Go on.", at: b.start + 31_000, b)
      let flight = Service.InFlight(b.start + 31_000, startsTurn: true)
      b.service.queue.sync { b.service.entries[id]?.inFlight = flight }

      try b.latePrompt("Go on.")

      let entry = try #require(b.service.queue.sync { b.service.entries[id] })
      #expect(entry.unconfirmedPastes.pastes.map(\.at) == [b.start + 31_000])
      #expect(entry.inFlight?.sent == b.start + 31_000)
      #expect(entry.facts.promptOnItsWaySince != nil)

      // The user typed the same text before the second paste, so that paste stays.
      try whileRecordingSpool(b.service) { try b.prompt("Go on.", "other", clock: 2_500) }

      #expect(b.service.queue.sync { b.service.entries[id]?.unconfirmedPastes.pastes.count } == 1)
    }
  }

  // MARK: A prompt after the host's clock went back

  /// claude waits for the hook of a prompt, so the prompts on the socket arrive in order.
  @Test func aPromptOnTheSocketStartsATurnWhateverTheClockSays() throws {
    try withSession { b in
      try b.askThenFollowUp()
      try b.stop("Yes, it is ready.", "follow-up", clock: 40_000)

      try b.prompt("Merge it.", "new", clock: 5_000)
      #expect(try b.facts().turnRunning)
      try b.hook("PermissionRequest", Self.call("new"), clock: 6_000)
      #expect(try b.facts().cards.count == 1)
      try b.stop("Merged.", "new", clock: 7_000)

      #expect(try b.facts().lastReply == "Merged.")
    }
  }

  /// sbd measures the host's clock on the new connection, so its own clock has the order of the two prompts.
  /// sbd raises the prompt's time when the session already has a later event.
  @Test(arguments: [nil, 50_000] as [Int64?])
  func aPromptFromTheSpoolStartsATurnWhenItRanLaterOnSbdsClock(_ raisedFrom: Int64?) throws {
    try withSession { b in
      try b.askThenFollowUp()
      try b.stop("Yes, it is ready.", "follow-up", clock: 40_000)
      let stamp = HostEventStamp(
        id: try hostEventID(at: b.start + 5_000), site: .host("mini"), t: nowMs(),
        raisedFrom: raisedFrom.map { b.start + $0 })

      try whileRecordingSpool(b.service) {
        try onQueue(b.service) {
          _ = try b.service.hook(
            [
              "session": .string(id),
              "payload": ["hook_event_name": "UserPromptSubmit", "prompt": "Merge it.", "prompt_id": "new"],
            ], stamp: stamp)
        }
      }

      #expect(try b.facts().turnRunning)
      #expect(try b.events(Event.lateHook).isEmpty)
    }
  }

  // MARK: A late end of a call

  private static let finished = ["PostToolUse", "PostToolUseFailure"]

  @Test(arguments: finished)
  func aLateFinishedCallLeavesTheSameCallsCardOfTheNewerTurn(_ kind: String) throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()
      try b.hook("PermissionRequest", Self.call("follow-up"), clock: 31_000)

      try b.hook(kind, Self.call("report"), clock: 4_000)

      for facts in [try b.facts(), try b.replayed()] {
        #expect(facts.cards.count == 1)
        #expect(facts.openPermission != nil)
      }

      try b.hook(kind, Self.call("follow-up"), clock: 32_000)

      #expect(try b.facts().cards.isEmpty)
      #expect(try b.facts().openPermission == nil)
    }
  }

  @Test(arguments: finished)
  func aLateAnsweredQuestionLeavesTheNewerTurnsQuestion(_ kind: String) throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()
      let question: [String: JSON] = ["tool_name": "AskUserQuestion", "tool_input": ["questions": []]]
      try b.hook("PreToolUse", question.merging(["prompt_id": "follow-up", "tool_use_id": "q2"]) { $1 }, clock: 31_000)

      try b.hook(kind, question.merging(["prompt_id": "report", "tool_use_id": "q1"]) { $1 }, clock: 4_000)

      #expect(try b.facts().openQuestion != nil)
    }
  }

  @Test(arguments: finished)
  func aLateFinishedCallClosesItsOwnCall(_ kind: String) throws {
    try withSession { b in
      try b.prompt("Fix it.", "report", clock: 0)
      try b.hook("PreToolUse", Self.call("report", ["tool_use_id": "t1"]), clock: 1_000)
      try b.prompt("Is it ready?", "follow-up", clock: 30_000)
      try b.hook("PreToolUse", Self.call("follow-up", ["tool_use_id": "t2"]), clock: 31_000)
      #expect(try Set(b.facts().openCalls.keys) == ["t1", "t2"])

      try b.hook(kind, Self.call("report", ["tool_use_id": "t1"]), clock: 2_000)

      #expect(try Set(b.facts().openCalls.keys) == ["t2"])
      #expect(try b.facts().runningTool?.id == "t2")
      #expect(try b.replayed().openCalls == b.facts().openCalls)
    }
  }

  /// The id of the running call, the id that the finished call's hook names, and whether the hook ends the running
  /// call.
  private static let runningCalls: [Named<(running: String?, finished: String?, ends: Bool)>] = [
    Named("the running call's id (#1424 finding 5)", ("t1", "t1", true)),
    Named("another call's id", ("t1", "t0", false)),
    Named("no id", ("t1", nil, false)),
    Named("an id, while the running call has none", (nil, "t1", false)),
  ]

  /// Someone set the host's clock back during the call, and an older claude sends no `prompt_id`. So the call's end
  /// has a lower id than its own prompt.
  @Test(arguments: finished, runningCalls)
  func aLateFinishedCallEndsTheRunningToolWithItsId(
    _ kind: String, _ row: Named<(running: String?, finished: String?, ends: Bool)>
  ) throws {
    try withSession { b in
      let call = { (id: String?) in
        var fields: [String: JSON] = ["tool_name": "Bash", "tool_input": ["command": "make"]]
        fields["tool_use_id"] = id.map(JSON.string)
        return fields
      }
      try b.prompt("Fix it.", nil, clock: 10_000)
      try b.hook("PreToolUse", call(row.value.running), clock: 11_000)
      try #require(try b.facts().runningTool?.tool == "Bash")

      try b.hook(kind, call(row.value.finished), clock: 5_000)

      #expect(try b.events(Event.lateHook).count == 1)
      for facts in [try b.facts(), try b.replayed()] {
        #expect((facts.runningTool == nil) == row.value.ends)
        #expect(facts.turnRunning)
      }
    }
  }

  @Test func theSlimmedEventLeavesOutALateCallsOutput() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()
      try b.hook(
        "PostToolUse", Self.call("report", ["tool_response": ["stdout": "hello"]]), clock: 4_000)

      let slim = try #require(try b.events(Event.lateHook).first).slimmed

      #expect(slim.data["hook"]?["tool_response"]?.string?.contains("bytes left out") == true)
      #expect(slim.data["hook"]?["tool_name"] == "Bash")
    }
  }

  @Test func aLateFinishedCallKeepsItsArtifactAndItsSlackLink() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()
      let page = "https://claude.ai/artifact/AbCdEfGhIjKlMnOpQrStUv"
      let message = "https://example.slack.com/archives/C0123456789/p1700000000000100"

      try b.hook(
        "PostToolUse",
        [
          "prompt_id": "report", "tool_name": "Artifact", "tool_input": ["file_path": "/tmp/report.html"],
          "tool_response": ["url": .string(page), "title": "Report"],
        ], clock: 4_000)
      try b.hook(
        "PostToolUse",
        [
          "prompt_id": "report", "tool_name": "mcp__claude_ai_Slack__slack_send_message", "tool_input": [:],
          "tool_response": ["message_link": .string(message)],
        ], clock: 4_500)

      for facts in [try b.facts(), try b.replayed()] {
        #expect(facts.artifacts.count == 1)
        #expect(facts.links.map(\.url) == [message])
      }
    }
  }
}
