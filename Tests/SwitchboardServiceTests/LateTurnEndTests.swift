import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let id = "s1"

/// A host can deliver the end of a turn after the prompt of the next turn. That end must not count for the newer prompt
/// (#821).
@Suite(.timeLimit(.minutes(1))) struct LateTurnEndTests {
  /// A session on the host mini. Every clock below counts ms from `start`.
  private struct Bench {
    let service: Service
    let start = nowMs() - 600_000

    /// Applies a hook that claude ran `clock` ms after `start`, and returns whether sbd recorded it.
    @discardableResult
    func hook(_ kind: String, _ fields: [String: JSON], clock: Int64) throws -> Bool {
      let hookId = try hostEventID(at: start + clock)
      let payload = JSON.object(["hook_event_name": .string(kind), "session_id": "u-s1"].merging(fields) { $1 })
      return try onQueue(service) { try service.applyHostEvent(id, hookId, payload) != nil }
    }

    func prompt(_ text: String, _ promptId: JSON?, clock: Int64) throws {
      var fields: [String: JSON] = ["prompt": .string(text)]
      fields["prompt_id"] = promptId
      try hook("UserPromptSubmit", fields, clock: clock)
    }

    @discardableResult
    func stop(_ reply: String, _ promptId: JSON?, clock: Int64, tasks: JSON? = nil) throws -> Bool {
      var fields: [String: JSON] = ["last_assistant_message": .string(reply)]
      fields["prompt_id"] = promptId
      fields["background_tasks"] = tasks
      return try hook("Stop", fields, clock: clock)
    }

    func idle() { service.queue.sync { _ = service.record(id, "idle") } }

    func facts() throws -> SessionFacts { try #require(service.queue.sync { service.entries[id]?.facts }) }

    func events(_ kind: String) throws -> [Event] {
      try service.queue.sync { try service.store.events(session: id, kinds: [kind]) }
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
    try withHostService { service, _ in
      let s = remoteSession(id)
      try service.store.save(s)
      let b = Bench(service: service)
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

  /// The late hooks of the older turn come after the newer turn ended, so no hook of the newer turn closes what they
  /// open.
  @Test(arguments: ["PreToolUse", "PermissionRequest"])
  func aLateStopEndsWhatTheLateHooksOfItsTurnStarted(_ kind: String) throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()
      try b.stop("Yes, it is ready.", "follow-up", clock: 40_000)
      try b.hook(kind, Self.call("report"), clock: 4_000)

      try b.stop("The job finished.", "report", clock: 5_000)

      let facts = try b.facts()
      #expect(!facts.turnRunning)
      #expect(facts.openPermission == nil)
      #expect(facts.cards.isEmpty)
      #expect(facts.lastReply == "Yes, it is ready.")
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

  private static func call(_ promptId: JSON) -> [String: JSON] {
    ["tool_name": "Bash", "tool_input": ["command": "make"], "prompt_id": promptId]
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

      let late = try b.events(Event.lateTurnEnd)
      #expect(late.count == 1)
      #expect(late.first?.data["hook"]?["last_assistant_message"] == "The job finished.")
      #expect(try b.events("Stop").count == 1)
    }
  }

  @Test func aRestartReadsALateStopTheSameWay() throws {
    try withSession { b in
      try b.askThenReportThenFollowUp()
      try b.stop("The job finished.", "report", clock: 5_000)

      let replayed = try onQueue(b.service) {
        try b.service.replayedLog(try #require(b.service.entries[id]).session).facts
      }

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

  /// Older Claude versions send no `prompt_id`, and sbd can't tell their turns apart.
  @Test func aStopWithoutAPromptIdEndsTheTurnOfAPromptWithoutOne() throws {
    try withSession { b in
      try b.prompt("Fix it.", nil, clock: 2_000)

      try b.stop("Done.", nil, clock: 1_000)

      #expect(try b.facts().lastReply == "Done.")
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
}
