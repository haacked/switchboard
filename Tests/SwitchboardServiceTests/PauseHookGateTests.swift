import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// sbd denies each new tool call of a paused session whose PreToolUse waits on sbd's answer, so the session reaches
/// its stopping point when the current call finishes.
@Suite struct PauseHookGateTests {
  static let stamp = HostEventStamp(
    id: HostEventID("00000001700000000000-4242-0001")!, site: .host("mini"), t: 2_000)

  /// Adds the session to the service and to the store, paused by you when `paused` is true.
  static func add(
    _ service: Service, paused: Bool, host: String? = nil, agent: Agent? = nil
  ) throws {
    var s = Session(id: "s1", name: "t", cwd: "/tmp", claudeSessionId: "c-s1", created: 0)
    s.started = true
    s.host = host
    s.agent = agent
    if paused { s.pause = Pause(by: .you, since: 1) }
    try service.store.save(s)
    service.queue.sync { service.entries["s1"] = Service.Entry(session: s) }
  }

  static func preToolUse(id: String = "t1", agent: String? = nil) -> JSON {
    var payload: [String: JSON] = [
      "hook_event_name": "PreToolUse", "session_id": "c-s1", "tool_name": "Bash",
      "tool_input": ["command": "make test"], "tool_use_id": .string(id),
    ]
    if let agent { payload["agent_id"] = .string(agent) }
    return ["session": "s1", "payload": .object(payload)]
  }

  static func hook(_ kind: String, _ fields: [String: JSON] = [:]) -> JSON {
    let payload = fields.merging(["hook_event_name": .string(kind), "session_id": "c-s1"]) { $1 }
    return ["session": "s1", "payload": .object(payload)]
  }

  static func confirmed(_ service: Service) -> Bool? {
    service.queue.sync { service.entries["s1"]?.callsConfirmed }
  }

  static func answer(_ service: Service, _ args: JSON, stamp: HostEventStamp? = nil) throws -> JSON {
    try service.queue.sync { try #require(try service.hook(args, stamp: stamp)).answer }
  }

  static func decision(_ answer: JSON) -> String? {
    answer["hookSpecificOutput"]?["permissionDecision"]?.string
  }

  static func pauseDenied(_ service: Service) throws -> [Event] {
    try service.store.events(session: "s1", kinds: ["pause-denied"])
  }

  @Test(.timeLimit(.minutes(1)))
  func aPausedSessionsPreToolUseGetsADeny() throws {
    try withService { service, _ in
      try Self.add(service, paused: true)

      let answer = try Self.answer(service, Self.preToolUse())

      #expect(Self.decision(answer) == "deny", "\(answer.text)")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func thePauseDenyTellsClaudeThatTheSessionIsPaused() throws {
    try withService { service, _ in
      try Self.add(service, paused: true)

      let answer = try Self.answer(service, Self.preToolUse())

      let reason = answer["hookSpecificOutput"]?["permissionDecisionReason"]?.string ?? ""
      #expect(reason.lowercased().contains("paused"), "\(answer.text)")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aPausedSessionsDeniedCallIsRecordedAsPauseDeniedWithItsId() throws {
    try withService { service, _ in
      try Self.add(service, paused: true)

      _ = try Self.answer(service, Self.preToolUse(id: "t1"))

      #expect(try Self.pauseDenied(service).map { $0.data["tool_use_id"]?.string } == ["t1"])
    }
  }

  /// The deny and its `pause-denied` event leave no open call that would hold the stop.
  @Test(.timeLimit(.minutes(1)))
  func aPausedSessionsDeniedCallIsNotOpen() throws {
    try withService { service, _ in
      try Self.add(service, paused: true)

      _ = try Self.answer(service, Self.preToolUse(id: "t1"))

      #expect(service.queue.sync { service.entries["s1"]?.facts.openCalls.isEmpty } == true)
    }
  }

  /// A background subagent's call would otherwise keep the paused session from its stopping point.
  @Test(.timeLimit(.minutes(1)))
  func aSubagentsPreToolUseInAPausedSessionGetsADenyRecordedWithItsId() throws {
    try withService { service, _ in
      try Self.add(service, paused: true)

      let answer = try Self.answer(service, Self.preToolUse(id: "a1", agent: "agent-1"))

      #expect(Self.decision(answer) == "deny", "\(answer.text)")
      #expect(try Self.pauseDenied(service).map { $0.data["tool_use_id"]?.string } == ["a1"])
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func anUnpausedSessionsPreToolUseGetsNoDenyAndRecordsNoPauseDenied() throws {
    try withService { service, _ in
      try Self.add(service, paused: false)

      let answer = try Self.answer(service, Self.preToolUse())

      #expect(Self.decision(answer) != "deny", "\(answer.text)")
      #expect(try Self.pauseDenied(service).isEmpty)
    }
  }

  /// A host's PreToolUse hook doesn't wait for sbd, so its answer never reaches claude.
  @Test(.timeLimit(.minutes(1)))
  func aHostStampedPreToolUseOfAPausedSessionGetsNoDenyAndRecordsNoPauseDenied() throws {
    try withService { service, _ in
      try Self.add(service, paused: true, host: "mini")

      let answer = try Self.answer(service, Self.preToolUse(), stamp: Self.stamp)

      #expect(Self.decision(answer) != "deny", "\(answer.text)")
      #expect(try Self.pauseDenied(service).isEmpty)
    }
  }

  /// A Codex session pauses only at the end of its turn, so its calls run on.
  @Test(.timeLimit(.minutes(1)))
  func aCodexSessionsPreToolUseOfAPausedSessionGetsNoDenyAndRecordsNoPauseDenied() throws {
    try withService { service, _ in
      try Self.add(service, paused: true, agent: .codex)

      let answer = try Self.answer(service, Self.preToolUse())

      #expect(Self.decision(answer) != "deny", "\(answer.text)")
      #expect(try Self.pauseDenied(service).isEmpty)
    }
  }

  /// A claude that outlived sbd's restart starts a long call after it, and the user pauses it. sbd folded the call's
  /// PreToolUse, so the pause waits for the call past `unconfirmedPauseMs`.
  @Test(.timeLimit(.minutes(1)))
  func anUnconfirmedClaudesCallThatSbdFoldedHoldsThePausePastUnconfirmedPauseMs() throws {
    try withService { service, _ in
      try Self.add(service, paused: false)
      // Without this event, sbd reads the claude as exiting and tries no stop.
      service.queue.sync { _ = service.record("s1", "running") }
      _ = try Self.answer(service, Self.preToolUse(id: "t1"))
      service.queue.sync { service.entries["s1"]?.session.pause = Pause(by: .you, since: 1) }

      // No claude runs here, so a stop that is due fails. `pauseStopTriedAt` shows the try.
      let triesStop = {
        service.queue.sync {
          service.enforcePause("s1", now: nowMs() + StopPolicy.unconfirmedPauseMs + 1000)
          return service.entries["s1"]?.pauseStopTriedAt != nil
        }
      }

      #expect(Self.confirmed(service) == false)
      #expect(!triesStop())
      _ = try Self.answer(
        service,
        Self.hook("PostToolUse", ["tool_name": "Bash", "tool_input": ["command": "make test"], "tool_use_id": "t1"]))
      #expect(triesStop())
    }
  }

  /// The events that end the call "t1" of a claude that keeps running. Card 0 stands for the call's permission card.
  static let callEnds: [(String, JSON)] = [
    ("PostToolUse", ["tool_name": "Bash", "tool_use_id": "t1"]),
    ("PostToolUseFailure", ["tool_name": "Bash", "tool_use_id": "t1"]),
    ("pause-denied", ["tool_use_id": "t1"]), ("skill_blocked", ["skill": "go", "tool_use_id": "t1"]),
    ("answered", ["card": 0, "behavior": "deny", "message": "not now", "continues": true]),
  ]

  /// Claude saves the call's result only after sbd answers the hook, so the stop waits however the call ended.
  @Test(.timeLimit(.minutes(1)), arguments: callEnds)
  func theStopWaitsForTheResultHoweverTheCallEnded(_ kind: String, _ data: JSON) throws {
    try withService { service, _ in
      try Self.add(service, paused: false)
      let tried = service.queue.sync {
        _ = service.record("s1", "running")
        service.entries["s1"]?.callsConfirmed = true
        let call: JSON = ["tool_name": "Bash", "tool_input": ["command": "make test"]]
        _ = service.record("s1", "PreToolUse", .object((call.object ?? [:]).merging(["tool_use_id": "t1"]) { $1 }))
        var end = data.object ?? [:]
        if end["card"] != nil {
          end["card"] = .number(Double(service.record("s1", "PermissionRequest", call).id))
        }
        service.entries["s1"]?.session.pause = Pause(by: .you, since: 1)
        _ = service.record("s1", kind, .object(end))
        // No claude runs here, so a stop that is due fails. `pauseStopTriedAt` shows the try.
        return [0, Service.toolResultMs].map { wait in
          service.enforcePause("s1", now: nowMs() + wait)
          return service.entries["s1"]?.pauseStopTriedAt != nil
        }
      }

      #expect(tried == [false, true])
    }
  }

  /// The tick reads its time before its other work, so a slow tick stops claude seconds after that time.
  @Test(.timeLimit(.minutes(1)))
  func theNextStopWaitsFiveSecondsFromTheEndOfTheLastTry() throws {
    try withService { service, _ in
      try Self.add(service, paused: true)
      try service.queue.sync {
        // Without this event, sbd reads the claude as exiting and tries no stop.
        _ = service.record("s1", "running")
        service.entries["s1"]?.pauseStopIssued = true
        // No claude runs here, so each stop fails. `pauseStopTriedAt` shows the try.
        let tried = { (now: Int64) in
          service.enforcePause("s1", now: now)
          return service.entries["s1"]?.pauseStopTriedAt
        }
        let before = nowMs()

        let first = try #require(tried(before - 3_000))
        #expect(first >= before)
        #expect(tried(before + Service.pauseStopMs - 1) == first)

        let old = before - 60_000
        service.entries["s1"]?.pauseStopTriedAt = old
        #expect(tried(old + Service.pauseStopMs - 1) == old)
        #expect(try #require(tried(old + Service.pauseStopMs)) >= before)
      }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theTimeOfASlowStopIsNotBeforeItsStoppedEvent() throws {
    try ResumeBeforeStopTests.withRunningClaude { service, _ in
      let (recorded, tried) = service.queue.sync {
        var recorded: Int64 = 0
        // sbd calls this closure inside `stop`, after it records `stopped`, because no card 7 is listed.
        service.held[7] = HeldRequest(session: "s1") {
          Thread.sleep(forTimeInterval: 0.05)
          recorded = nowMs()
          return true
        }
        service.entries["s1"]?.pauseStopIssued = true
        service.enforcePause("s1", now: nowMs() - 3_000)
        return (recorded, service.entries["s1"]?.pauseStopTriedAt)
      }

      let stops = try service.store.events(session: "s1", kinds: ["stopped"])
      #expect(stops.count == 1)
      #expect(recorded > 0)
      #expect(try #require(tried) >= recorded)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func eachHookMovesTheClaudesLastHook() throws {
    try withService { service, _ in
      try Self.add(service, paused: false)
      let before = nowMs()

      _ = try Self.answer(service, Self.hook("UserPromptSubmit", ["prompt": "go"]))

      let lastHook = try #require(service.queue.sync { service.entries["s1"]?.lastHook })
      #expect(lastHook >= before)
    }
  }

  /// The type of the running task that a main Stop lists, "none" for an empty list, or nil for a Stop without the
  /// list, and whether the Stop confirms the claude. Shell jobs and monitors make no tool calls. A listed subagent can
  /// run a call that sbd lost, and a Stop without the list can't show that none runs.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [("none", true), ("shell", true), ("monitor", true), ("subagent", false), (nil, false)]
      as [(String?, Bool)])
  func aMainStopConfirmsTheClaudeWhenItListsNoTaskThatMakesCalls(_ listed: String?, _ confirms: Bool) throws {
    try withService { service, _ in
      try Self.add(service, paused: false)
      var fields: [String: JSON] = ["last_assistant_message": "ok"]
      if let listed {
        let task: JSON = ["id": "x1", "status": "running", "type": .string(listed)]
        fields["background_tasks"] = .array(listed == "none" ? [] : [task])
      }

      _ = try Self.answer(service, Self.hook("Stop", fields))

      #expect(Self.confirmed(service) == confirms)
    }
  }

  /// The subagent can run a call whose PreToolUse sbd lost while it was down.
  @Test(.timeLimit(.minutes(1)))
  func aMainStopWhileASubagentRunsLeavesTheClaudeUnconfirmed() throws {
    try withService { service, _ in
      try Self.add(service, paused: false)
      _ = try Self.answer(service, Self.hook("SubagentStart", ["agent_id": "agent-1"]))

      _ = try Self.answer(service, Self.hook("Stop", ["last_assistant_message": "ok", "background_tasks": []]))

      #expect(Self.confirmed(service) == false)
    }
  }

  /// The idle prompt carries no background tasks, so it can't show that the listed subagent ended.
  @Test(.timeLimit(.minutes(1)))
  func anIdlePromptAfterAStopThatListsARunningSubagentLeavesTheClaudeUnconfirmed() throws {
    try withService { service, _ in
      try Self.add(service, paused: false)
      let task: JSON = ["id": "agent-1", "status": "running", "type": "subagent"]
      _ = try Self.answer(
        service, Self.hook("Stop", ["last_assistant_message": "ok", "background_tasks": [task]]))

      _ = try Self.answer(service, Self.hook("Notification", ["notification_type": "idle_prompt"]))

      #expect(Self.confirmed(service) == false)
    }
  }

  /// These SessionStarts can come from a claude that keeps running, with its background subagents. A typed `/resume`
  /// sends `resume` too.
  @Test(.timeLimit(.minutes(1)), arguments: ["compact", "clear", "fork", "resume"])
  func aSessionStartFromARunningClaudeLeavesTheClaudeUnconfirmed(source: String) throws {
    try withService { service, _ in
      try Self.add(service, paused: false)

      _ = try Self.answer(service, Self.hook("SessionStart", ["source": .string(source)]))

      #expect(Self.confirmed(service) == false)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["compact", "startup"])
  func aSubagentsSessionStartLeavesTheClaudeUnconfirmed(source: String) throws {
    try withService { service, _ in
      try Self.add(service, paused: false)

      _ = try Self.answer(
        service, Self.hook("SessionStart", ["source": .string(source), "agent_id": "agent-1"]))

      #expect(Self.confirmed(service) == false)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aSessionStartWithoutASourceLeavesTheClaudeUnconfirmed() throws {
    try withService { service, _ in
      try Self.add(service, paused: false)

      _ = try Self.answer(service, Self.hook("SessionStart"))

      #expect(Self.confirmed(service) == false)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["startup"])
  func aNewClaudesSessionStartConfirmsTheClaude(source: String) throws {
    try withService { service, _ in
      try Self.add(service, paused: false)

      _ = try Self.answer(service, Self.hook("SessionStart", ["source": .string(source)]))

      #expect(Self.confirmed(service) == true)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func anIdlePromptWhileASubagentRunsLeavesTheClaudeUnconfirmed() throws {
    try withService { service, _ in
      try Self.add(service, paused: false)
      _ = try Self.answer(service, Self.hook("SubagentStart", ["agent_id": "agent-1"]))

      _ = try Self.answer(service, Self.hook("Notification", ["notification_type": "idle_prompt"]))

      #expect(Self.confirmed(service) == false)
    }
  }
}
