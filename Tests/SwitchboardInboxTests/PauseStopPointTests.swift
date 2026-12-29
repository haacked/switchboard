import Foundation
import Testing

@testable import SwitchboardCore

/// The tool calls that `SessionFacts` counts as started and unfinished, and the stop point that
/// `StopPolicy.pauseStopDue` reads from them.
enum PauseStopPointTests {
  static let bash = ["command": JSON.string("make test")]

  static func prompt(_ t: Int64 = 2) -> Event { event("UserPromptSubmit", t, ["prompt": "go"]) }

  static func pre(_ id: String?, _ t: Int64, agent: String? = nil, input: [String: JSON] = bash) -> Event {
    event("PreToolUse", t, tool("Bash", input, id: id, agent: agent))
  }

  static func post(
    _ id: String?, _ t: Int64, agent: String? = nil, kind: String = "PostToolUse", input: [String: JSON] = bash
  ) -> Event {
    event(kind, t, tool("Bash", input, id: id, agent: agent))
  }

  static func mainStop(_ t: Int64) -> Event { event("Stop", t, ["last_assistant_message": "ok"]) }

  /// A main Stop whose background tasks list a running task of the type.
  static func stopListing(_ type: JSON, _ t: Int64) -> Event {
    let task: JSON = ["agent_type": "general-purpose", "id": "agent-1", "status": "running", "type": type]
    return event("Stop", t, ["last_assistant_message": "ok", "background_tasks": [task]])
  }

  /// A turn whose main call `m1` and subagent call `a1` both run.
  static func mainAndSubagentCalls() -> [Event] {
    [
      event("SessionStart", 1), prompt(), event("SubagentStart", 3, ["agent_id": "agent-1"]),
      pre("a1", 4, agent: "agent-1"), pre("m1", 5),
    ]
  }

  @Test(
    arguments: [
      (nil, nil, "stops after the current tool call"), ("mini", nil, "stops when its turn ends"),
      (nil, .codex, "stops when its turn ends"),
    ] as [(String?, Agent?, String)])
  static func aPausedSessionWhoseAgentRunsSaysWhenItStops(_ host: String?, _ agent: Agent?, _ note: String) {
    var s = auditSummary(facts([]), session: pausedSession())
    s.host = host
    s.agent = agent
    #expect(s.pauseStopNote == nil)

    s.claudePid = 42

    #expect(s.pauseStopNote == note)
  }

  @Suite struct OpenCalls {
    @Test func aPreToolUseOpensItsCall() {
      let f = facts([event("SessionStart", 1), prompt(), pre("t1", 3)])

      #expect(f.openCalls.count == 1)
    }

    @Test func aPostToolUseClosesItsCall() {
      let f = facts([event("SessionStart", 1), prompt(), pre("t1", 3), post("t1", 4)])

      #expect(f.openCalls.isEmpty)
    }

    @Test func aPostToolUseFailureClosesItsCall() {
      let f = facts([event("SessionStart", 1), prompt(), pre("t1", 3), post("t1", 4, kind: "PostToolUseFailure")])

      #expect(f.openCalls.isEmpty)
    }

    /// `runningTool` holds one call, so it can't show that the first of two parallel calls still runs.
    @Test func theSecondOfTwoParallelCallsFinishingFirstLeavesTheFirstOpen() {
      let f = facts([event("SessionStart", 1), prompt(), pre("t1", 3), pre("t2", 4), post("t2", 5)])

      #expect(f.openCalls.count == 1)
    }

    @Test func aSubagentsPreToolUseOpensItsCall() {
      let f = facts([
        event("SessionStart", 1), prompt(), event("SubagentStart", 3, ["agent_id": "agent-1"]),
        pre("a1", 4, agent: "agent-1"),
      ])

      #expect(f.openCalls.count == 1)
    }

    @Test func aSubagentsPostToolUseClosesItsCall() {
      let f = facts(Self.subagentCall() + [post("a1", 5, agent: "agent-1")])

      #expect(f.openCalls.isEmpty)
    }

    /// sbd denies the PreToolUse of a paused session. Claude Code sends no PostToolUse for a denied call.
    @Test func aPauseDeniedEventClosesItsCall() {
      let f = facts([event("SessionStart", 1), prompt(), pre("t1", 3), event("pause-denied", 4, ["tool_use_id": "t1"])])

      #expect(f.openCalls.isEmpty)
      #expect(f.runningTool == nil)
    }

    @Test func aPauseDeniedEventForAnotherCallLeavesTheCallOpen() {
      let f = facts([event("SessionStart", 1), prompt(), pre("t1", 3), event("pause-denied", 4, ["tool_use_id": "t9"])])

      #expect(f.openCalls.count == 1)
      #expect(f.runningTool != nil)
    }

    /// sbd's skill gate denies the PreToolUse, so no PostToolUse closes the call.
    @Test func aBlockedSkillCallClosesOnlyItsOwnCall() {
      let f = facts([
        event("SessionStart", 1), prompt(), pre("t1", 3),
        event("PreToolUse", 4, tool("Skill", ["skill": "go"], id: "s1")),
        event("skill_blocked", 5, ["skill": "go", "via": "tool", "by": "haiku", "tool_use_id": "s1"]),
      ])

      #expect(Array(f.openCalls.keys) == ["t1"])
    }

    /// A deny with a message keeps the turn running, so only the deny itself can close the call.
    @Test func aCardDenyWithAMessageClosesOnlyItsOwnCall() {
      let f = facts(
        permissionTurn() + [
          pre("m2", 4), event("SubagentStart", 5, ["agent_id": "agent-1"]),
          pre("a1", 6, agent: "agent-1", input: ["command": "touch x"]),
          event("answered", 7, ["card": 3, "behavior": "deny", "message": "not now", "continues": true]),
        ])

      #expect(f.turnRunning)
      #expect(Set(f.openCalls.keys) == ["m2", "a1"])
    }

    @Test(arguments: ["Stop", "StopFailure", "Interrupt"])
    func theMainSessionsTurnEndClosesTheMainCallsAndLeavesTheSubagentsCall(_ kind: String) {
      let f = facts(mainAndSubagentCalls() + [event(kind, 6, kind == "Stop" ? ["last_assistant_message": "ok"] : [:])])

      #expect(f.openCalls.count == 1)
    }

    @Test(
      arguments: [
        ("SessionEnd", [:]), ("SessionEnd", ["reason": "other"]), ("SessionEnd", ["reason": "logout"]),
        ("stopped", [:]), ("exited", [:]),
      ] as [(String, [String: JSON])])
    func claudesExitClosesEveryCall(_ kind: String, _ data: [String: JSON]) {
      let f = facts(mainAndSubagentCalls() + [event(kind, 6, data)])

      #expect(f.openCalls.isEmpty)
    }

    /// A background subagent outlives `/clear` and `/resume`, and its call still runs.
    @Test(arguments: ["clear", "resume"])
    func aClearKeepsTheSubagentsOpenCall(_ reason: String) {
      let events = [
        event("SessionStart", 1), prompt(), event("SubagentStart", 3, ["agent_id": "agent-1"]),
        pre("a1", 4, agent: "agent-1"), mainStop(5), event("SessionEnd", 6, ["reason": .string(reason)]),
        event("SessionStart", 7, ["source": .string(reason)]),
      ]

      #expect(Array(facts(events).openCalls.keys) == ["a1"])
      #expect(
        !StopPolicy.pauseStopDue(
          facts(events), gate: .toolBoundary, confirmed: true, sinceStart: 0, lastHook: 7, now: 8))
    }

    @Test func aMainStopThatListsARunningSubagentSetsCallerListedAt() {
      #expect(facts([event("SessionStart", 1), prompt(), stopListing("subagent", 5)]).callerListedAt == 5)
    }

    /// Claude Code may add task types, and any of them could make tool calls.
    @Test func aMainStopThatListsARunningTaskWithNoTypeSetsCallerListedAt() {
      #expect(facts([event("SessionStart", 1), prompt(), stopListing(.null, 5)]).callerListedAt == 5)
    }

    @Test(arguments: ["shell", "monitor"])
    func aMainStopThatListsOnlyARunningTaskThatMakesNoCallsLeavesCallerListedAtUnset(_ type: String) {
      #expect(facts([event("SessionStart", 1), prompt(), stopListing(.string(type), 5)]).callerListedAt == nil)
    }

    @Test func aLaterMainStopThatListsNoTaskClearsCallerListedAt() {
      let events = [
        event("SessionStart", 1), prompt(), stopListing("subagent", 5), prompt(6),
        event("Stop", 7, ["last_assistant_message": "ok", "background_tasks": []]),
      ]

      #expect(facts(events).callerListedAt == nil)
    }

    /// sbd can't tell from a Stop without the list that the task ended.
    @Test func aLaterMainStopWithoutBackgroundTasksKeepsCallerListedAt() {
      #expect(
        facts([event("SessionStart", 1), prompt(), stopListing("subagent", 5), prompt(6), mainStop(7)]).callerListedAt
          == 5)
    }

    static let running: JSON = ["status": "running", "type": "shell"]

    /// The `background_tasks` of a Stop's payload, or nil for a payload without them, and the jobs that they list.
    static let jobLists: [(JSON?, Int?)] = [
      (nil, nil),
      (.null, nil),
      ("shell", nil),
      ([], 0),
      ([running], 1),
      ([["status": "running", "type": "monitor"]], 1),
      ([running, ["status": "running", "type": "monitor"], ["status": "running", "type": "subagent"]], 2),
      ([["status": "running", "type": "subagent"]], 0),
      ([["status": "running"]], 0),
      ([["status": "completed", "type": "shell"], running], 1),
      ([["type": "shell"]], 0),
    ]

    @Test(arguments: jobLists)
    func listedJobsCountsTheRunningShellsAndMonitors(_ tasks: JSON?, _ jobs: Int?) {
      var payload: [String: JSON] = ["hook_event_name": "Stop", "last_assistant_message": "ok"]
      payload["background_tasks"] = tasks

      #expect(Event.listedJobs(.object(payload)) == jobs)
    }

    @Test func aSubagentsStopLeavesCallerListedAtUnset() {
      let task: JSON = ["id": "agent-2", "status": "running", "type": "subagent"]
      let stop = event("Stop", 5, ["agent_id": "agent-1", "last_assistant_message": "ok", "background_tasks": [task]])

      #expect(facts([event("SessionStart", 1), prompt(), stop]).callerListedAt == nil)
    }

    @Test func aClearKeepsCallerListedAt() {
      let events = [
        event("SessionStart", 1), prompt(), stopListing("subagent", 5), event("SessionEnd", 6, ["reason": "clear"]),
        event("SessionStart", 7, ["source": "clear"]),
      ]

      #expect(facts(events).callerListedAt == 5)
    }

    @Test(
      arguments: [("SessionEnd", ["reason": "other"]), ("stopped", [:]), ("exited", [:])] as [(String, [String: JSON])])
    func claudesExitClearsCallerListedAt(_ kind: String, _ data: [String: JSON]) {
      let events = [event("SessionStart", 1), prompt(), stopListing("subagent", 5), event(kind, 6, data)]

      #expect(facts(events).callerListedAt == nil)
    }

    /// A subagent's Stop ends only the subagent's text. The main session's call still runs.
    @Test func aSubagentsStopLeavesTheMainCallOpen() {
      let f = facts([
        event("SessionStart", 1), prompt(), pre("m1", 3),
        event("Stop", 4, ["agent_id": "agent-1", "last_assistant_message": "sub done"]),
      ])

      #expect(f.openCalls.count == 1)
    }

    @Test func aPreToolUseWithoutAnIdSetsUnpairedCall() {
      let f = facts([event("SessionStart", 1), prompt(), pre(nil, 3)])

      #expect(f.unpairedCall)
    }

    /// sbd can't tell which call a PostToolUse without an id finished.
    @Test func aPostToolUseWithoutAnIdLeavesUnpairedCallSet() {
      let f = facts([event("SessionStart", 1), prompt(), pre(nil, 3), post(nil, 4)])

      #expect(f.unpairedCall)
    }

    @Test func theTurnsStopClearsUnpairedCall() {
      let f = facts([event("SessionStart", 1), prompt(), pre(nil, 3), mainStop(4)])

      #expect(!f.unpairedCall)
    }

    /// A background subagent's call outlives the main turn.
    @Test func aSubagentsPreToolUseWithoutAnIdOutlivesTheMainTurn() {
      let f = facts(Self.unpairedSubagentCall() + [mainStop(5)])

      #expect(!f.unpairedCall)
      #expect(f.unpairedAgents == ["agent-1"])
    }

    @Test func theSubagentsStopClearsItsCallWithoutAnId() {
      let f = facts(
        Self.unpairedSubagentCall() + [
          event("SubagentStart", 5, ["agent_id": "agent-2"]),
          event("PreToolUse", 6, tool("Bash", bash, agent: "agent-2")),
          event("SubagentStop", 7, ["agent_id": "agent-1"]),
        ])

      #expect(f.unpairedAgents == ["agent-2"])
    }

    @Test(arguments: ["clear", "resume"])
    func aClearKeepsTheSubagentsCallWithoutAnId(_ reason: String) {
      let f = facts(
        Self.unpairedSubagentCall() + [
          mainStop(5), event("SessionEnd", 6, ["reason": .string(reason)]),
          event("SessionStart", 7, ["source": .string(reason)]),
        ])

      #expect(f.unpairedAgents == ["agent-1"])
    }

    @Test(arguments: ["SessionEnd", "stopped", "exited"])
    func claudesExitClearsTheSubagentsCallWithoutAnId(_ kind: String) {
      let f = facts(Self.unpairedSubagentCall() + [event(kind, 6)])

      #expect(f.unpairedAgents.isEmpty)
    }

    static func unpairedSubagentCall() -> [Event] {
      [
        event("SessionStart", 1), prompt(), event("SubagentStart", 3, ["agent_id": "agent-1"]),
        event("PreToolUse", 4, tool("Bash", bash, agent: "agent-1")),
      ]
    }

    /// The subagent's PostToolUse can be lost while sbd is down. Its SubagentStop shows that none of its calls run.
    @Test func aSubagentsStopClosesItsCallsAndLeavesAnotherSubagentsCall() {
      let f = facts(
        Self.subagentCall() + [
          event("SubagentStart", 5, ["agent_id": "agent-2"]), pre("b1", 6, agent: "agent-2"),
          event("SubagentStop", 7, ["agent_id": "agent-1"]),
        ])

      #expect(Array(f.openCalls.keys) == ["b1"])
    }

    /// A background subagent's result arrives as a main prompt while its calls still run.
    @Test func aPromptLeavesTheOpenCallsOpen() {
      let f = facts(Self.subagentCall() + [mainStop(5), prompt(6)])

      #expect(f.openCalls.count == 1)
    }

    static func subagentCall() -> [Event] {
      [
        event("SessionStart", 1), prompt(), event("SubagentStart", 3, ["agent_id": "agent-1"]),
        pre("a1", 4, agent: "agent-1"),
      ]
    }
  }

  @Suite struct StopDue {
    /// sbd's start, which an unconfirmed claude's wait counts from.
    static let sbdStart: Int64 = 1_000_000

    func due(
      _ events: [Event], gate: PauseStopGate = .toolBoundary, confirmed: Bool = true, lastHook: Int64? = nil,
      now: Int64 = sbdStart + 1000
    ) -> Bool {
      StopPolicy.pauseStopDue(
        facts(events), gate: gate, confirmed: confirmed, sinceStart: Self.sbdStart, lastHook: lastHook, now: now)
    }

    static func idle() -> [Event] {
      [event("SessionStart", 1), prompt(), pre("t1", 3), post("t1", 4), mainStop(5)]
    }

    @Test(arguments: [PauseStopGate.toolBoundary, .turnEnd])
    func anIdleSessionIsDue(_ gate: PauseStopGate) {
      #expect(due(Self.idle(), gate: gate))
    }

    @Test func aMainCallInFlightIsNotDue() {
      #expect(!due([event("SessionStart", 1), prompt(), pre("t1", 3)]))
    }

    /// The PreToolUse deny keeps the next call from starting, so the gap between two calls is a stopping point.
    @Test func aTurnBetweenToolCallsIsDueAtTheToolBoundary() {
      #expect(due([event("SessionStart", 1), prompt(), pre("t1", 3), post("t1", 4)]))
    }

    @Test func aTurnBetweenToolCallsIsNotDueWhenTheGateIsTheTurnsEnd() {
      #expect(!due([event("SessionStart", 1), prompt(), pre("t1", 3), post("t1", 4)], gate: .turnEnd))
    }

    @Test func twoParallelCallsWhereTheSecondFinishesFirstAreNotDue() {
      #expect(!due([event("SessionStart", 1), prompt(), pre("t1", 3), pre("t2", 4), post("t2", 5)]))
    }

    @Test func twoParallelCallsAreDueOnceBothFinish() {
      #expect(due([event("SessionStart", 1), prompt(), pre("t1", 3), pre("t2", 4), post("t2", 5), post("t1", 6)]))
    }

    @Test func aSubagentCallInFlightIsNotDue() {
      #expect(!due(OpenCalls.subagentCall()))
    }

    @Test func aBackgroundSubagentsCallAfterTheMainStopIsNotDue() {
      #expect(!due(OpenCalls.subagentCall() + [mainStop(5)]))
    }

    @Test func aBackgroundSubagentBetweenCallsAfterTheMainStopIsDueAtTheToolBoundary() {
      #expect(due(OpenCalls.subagentCall() + [mainStop(5), post("a1", 6, agent: "agent-1")]))
    }

    @Test func aBackgroundSubagentThatSentAnEventLatelyHoldsTheTurnEndGate() {
      let events = OpenCalls.subagentCall() + [mainStop(5), post("a1", 6, agent: "agent-1")]

      #expect(!due(events, gate: .turnEnd, now: 6 + Attention.subagentQuietMs))
    }

    /// A subagent that lost its SubagentStop stops holding the session `Attention.subagentQuietMs` after its last
    /// event.
    @Test func aQuietBackgroundSubagentNoLongerHoldsTheTurnEndGate() {
      let events = OpenCalls.subagentCall() + [mainStop(5), post("a1", 6, agent: "agent-1")]

      #expect(due(events, gate: .turnEnd, now: 6 + Attention.subagentQuietMs + 1))
    }

    /// The user can allow the prompt in the terminal, and Claude Code sends sbd no hook for that before the tool runs.
    @Test(arguments: [PauseStopGate.toolBoundary, .turnEnd])
    func anOpenPermissionPromptIsNotDue(_ gate: PauseStopGate) {
      #expect(!due([event("SessionStart", 0)] + permissionTurn(), gate: gate))
    }

    /// The facts after the user allowed a WebFetch prompt in the terminal are the facts of an open prompt.
    @Test(arguments: [PauseStopGate.toolBoundary, .turnEnd])
    func aPermissionPromptThatTheUserAllowedInTheTerminalIsNotDue(_ gate: PauseStopGate) {
      #expect(!due([event("SessionStart", 0)] + fetchTurn(), gate: gate))
    }

    /// Codex's approval dialog sends no hook when the user approves it.
    @Test func aCodexApprovalDialogMidTurnIsNotDue() {
      let events = [event("SessionStart", 1), prompt(), event("action-required", 3, ["shown": true])]

      #expect(!due(events, gate: .turnEnd))
    }

    @Test(arguments: [PauseStopGate.toolBoundary, .turnEnd])
    func anOpenQuestionBesideAnotherOpenCallIsNotDue(_ gate: PauseStopGate) {
      let events = [
        event("SessionStart", 0), prompt(1), pre("r1", 2, input: ["command": "sleep 60"]),
        event("PreToolUse", 3, ask()), event("PermissionRequest", 4, ask(id: nil)),
      ]

      #expect(!due(events, gate: gate))
    }

    @Test(arguments: [PauseStopGate.toolBoundary, .turnEnd])
    func anOpenQuestionBesideASubagentCallIsNotDue(_ gate: PauseStopGate) {
      let events =
        OpenCalls.subagentCall() + [event("PreToolUse", 5, ask()), event("PermissionRequest", 6, ask(id: nil))]

      #expect(!due(events, gate: gate))
    }

    /// A question known only from its PermissionRequest carries no id, so it can't show which call waits on it.
    @Test func aQuestionWithoutAnIdBesideItsOpenCallIsNotDue() {
      let events = [
        event("SessionStart", 0), prompt(1), event("PreToolUse", 2, ask()), prompt(3),
        event("PermissionRequest", 4, ask(id: nil)),
      ]

      #expect(facts(events).openQuestion?.id == nil)
      #expect(!due(events))
    }

    /// A prompt known only from a Notification names no call, so sbd can't tell that its call is the open one.
    @Test func aPromptKnownOnlyFromANotificationBesideAnOpenCallIsNotDue() {
      let events = [
        event("SessionStart", 0), prompt(1), pre("t1", 2),
        event("Notification", 3, ["notification_type": "permission_prompt", "message": "Allow?"]),
      ]

      #expect(!due(events))
    }

    /// No tool runs behind a question, and `stop()` defers its card.
    @Test(arguments: [PauseStopGate.toolBoundary, .turnEnd])
    func anOpenQuestionIsDue(_ gate: PauseStopGate) {
      #expect(due([event("SessionStart", 0)] + questionTurn(), gate: gate))
    }

    @Test func aCallThatSbdDeniedIsDue() {
      #expect(
        due([event("SessionStart", 1), prompt(), pre("t1", 3), event("pause-denied", 4, ["tool_use_id": "t1"])]))
    }

    @Test func aCallThatFailedIsDue() {
      #expect(due([event("SessionStart", 1), prompt(), pre("t1", 3), post("t1", 4, kind: "PostToolUseFailure")]))
    }

    @Test func anInterruptedCallIsDue() {
      #expect(due([event("SessionStart", 1), prompt(), pre("t1", 3), event("Interrupt", 4)]))
    }

    /// The main turn's end leaves a background subagent's call without an id running.
    @Test(arguments: [PauseStopGate.toolBoundary, .turnEnd])
    func aSubagentsCallWithoutAnIdIsNotDueAfterTheMainStop(_ gate: PauseStopGate) {
      let events = OpenCalls.unpairedSubagentCall() + [mainStop(5)]

      #expect(!due(events, gate: gate, now: 6 + Attention.subagentQuietMs + 1))
    }

    @Test func aSubagentsCallWithoutAnIdIsDueOnceTheSubagentStops() {
      let events =
        OpenCalls.unpairedSubagentCall() + [mainStop(5), event("SubagentStop", 6, ["agent_id": "agent-1"])]

      #expect(due(events))
    }

    @Test func aCallWithoutAnIdIsNotDue() {
      #expect(!due([event("SessionStart", 1), prompt(), pre(nil, 3)]))
    }

    @Test func aCallWithoutAnIdIsNotDueAfterAPostToolUseWithoutAnId() {
      #expect(!due([event("SessionStart", 1), prompt(), pre(nil, 3), post(nil, 4)]))
    }

    @Test func aCallWithoutAnIdIsDueOnceTheTurnEnds() {
      #expect(due([event("SessionStart", 1), prompt(), pre(nil, 3), mainStop(4)]))
    }

    /// The PostToolUse arrived while sbd was down, so only the turn's Stop closes the call.
    @Test func aCallWhosePostToolUseWasLostIsDueAtTheTurnsStop() {
      #expect(due([event("SessionStart", 1), prompt(), pre("t1", 3), mainStop(4)]))
    }

    /// Background jobs end with claude, as they do under `sb stop`.
    @Test func aBackgroundJobDoesNotHoldTheStop() {
      #expect(due(Self.idle() + [event("job", 6, ["count": 1])]))
    }

    /// sbd lost the hooks of a claude that kept running while sbd was down, so its replayed facts read idle.
    @Test func anUnconfirmedClaudeWhoseFactsReadIdleIsNotDue() {
      #expect(!due(Self.idle(), confirmed: false))
    }

    @Test func anUnconfirmedClaudeIsNotDueJustBeforeUnconfirmedPauseMs() {
      #expect(!due(Self.idle(), confirmed: false, now: Self.sbdStart + StopPolicy.unconfirmedPauseMs - 1))
    }

    @Test func anUnconfirmedClaudeIsDueOnceUnconfirmedPauseMsPass() {
      #expect(due(Self.idle(), confirmed: false, now: Self.sbdStart + StopPolicy.unconfirmedPauseMs))
    }

    /// The previous sbd folded the PreToolUse of a long call that still runs, and the call sends no hook until it ends.
    @Test func anUnconfirmedClaudeWithAReplayedOpenCallIsNotDueOnceUnconfirmedPauseMsPass() {
      let events = [event("SessionStart", 0), prompt(1), pre("t1", 2)]

      #expect(!due(events, confirmed: false, now: Self.sbdStart + StopPolicy.unconfirmedPauseMs))
    }

    @Test func anUnconfirmedClaudeWithAReplayedOpenCallIsNotDueAnHourAfterSbdsStart() {
      let events = [event("SessionStart", 0), prompt(1), pre("t1", 2)]

      #expect(!due(events, confirmed: false, now: Self.sbdStart + 60 * 60_000))
    }

    @Test func anUnconfirmedClaudeWithAReplayedCallWithoutAnIdIsNotDueOnceUnconfirmedPauseMsPass() {
      let events = [event("SessionStart", 0), prompt(1), pre(nil, 2)]

      #expect(!due(events, confirmed: false, now: Self.sbdStart + StopPolicy.unconfirmedPauseMs))
    }

    @Test func anUnconfirmedClaudeWithAReplayedSubagentCallWithoutAnIdIsNotDueOnceUnconfirmedPauseMsPass() {
      let events = OpenCalls.unpairedSubagentCall() + [mainStop(5)]

      #expect(!due(events, confirmed: false, now: Self.sbdStart + StopPolicy.unconfirmedPauseMs))
    }

    @Test func anUnconfirmedClaudeIsDueOnceItsReplayedCallClosesAndUnconfirmedPauseMsPass() {
      let events = [event("SessionStart", 0), prompt(1), pre("t1", 2), post("t1", 3)]

      #expect(due(events, confirmed: false, now: Self.sbdStart + StopPolicy.unconfirmedPauseMs))
    }

    /// sbd folded the call's PreToolUse after its start, so the call runs, however long it takes.
    @Test func anUnconfirmedClaudeWithACallFoldedSinceSbdsStartIsNotDueOnceUnconfirmedPauseMsPass() {
      let callStart = Self.sbdStart + 10 * 60_000
      let events = Self.idle() + [prompt(callStart - 10), pre("t2", callStart)]

      #expect(!due(events, confirmed: false, lastHook: callStart, now: callStart + StopPolicy.unconfirmedPauseMs))
    }

    @Test func anUnconfirmedClaudeIsDueOnceTheCallFoldedSinceSbdsStartFinishesAndUnconfirmedPauseMsPass() {
      let callStart = Self.sbdStart + 10 * 60_000
      let events = Self.idle() + [prompt(callStart - 10), pre("t2", callStart), post("t2", callStart + 10)]

      #expect(
        due(events, confirmed: false, lastHook: callStart + 10, now: callStart + 10 + StopPolicy.unconfirmedPauseMs))
    }

    /// The subagent started while sbd was down, so sbd lost the PreToolUse of the call that it runs.
    @Test func anUnconfirmedClaudeWhoseStopSinceSbdsStartListedARunningSubagentIsNotDue() {
      let stop = Self.sbdStart + 20
      let events = Self.idle() + [prompt(Self.sbdStart + 10), stopListing("subagent", stop)]

      #expect(
        !due(events, confirmed: false, lastHook: stop, now: stop + StopPolicy.unconfirmedPauseMs + 60_000))
    }

    @Test func aStopListingASubagentBeforeSbdsStartDoesNotHoldTheFallback() {
      let events = Self.idle() + [prompt(6), stopListing("subagent", 7)]

      #expect(due(events, confirmed: false, now: Self.sbdStart + StopPolicy.unconfirmedPauseMs))
    }

    /// The subagent that the Stop listed outlives `/clear`.
    @Test func anUnconfirmedClaudeWhoseListedSubagentOutlivedAClearIsNotDue() {
      let stop = Self.sbdStart + 20
      let events =
        Self.idle() + [
          prompt(Self.sbdStart + 10), stopListing("subagent", stop), event("SessionEnd", stop + 1, ["reason": "clear"]),
          event("SessionStart", stop + 2, ["source": "clear"]),
        ]

      #expect(
        !due(events, confirmed: false, lastHook: stop + 2, now: stop + 2 + StopPolicy.unconfirmedPauseMs + 60_000))
    }

    /// A claude that sends hooks runs a turn, which can hold a call whose PreToolUse sbd lost.
    @Test func anUnconfirmedClaudeIsNotDueWithinUnconfirmedPauseMsOfItsLastHook() {
      let lastHook = Self.sbdStart + 10 * 60_000

      #expect(
        !due(Self.idle(), confirmed: false, lastHook: lastHook, now: lastHook + StopPolicy.unconfirmedPauseMs - 1))
    }

    /// The first Stop after sbd's start confirms the claude, and the turn has ended.
    @Test func theSameClaudeAfterItsFirstStopIsDue() {
      let events = Self.idle() + [prompt(Self.sbdStart + 10), mainStop(Self.sbdStart + 20)]

      #expect(due(events, confirmed: true, now: Self.sbdStart + 30))
    }

    /// The tick stops a claude that this sbd launched and that has not reported SessionStart yet.
    @Test func aLaunchedClaudeThatNeverSentSessionStartIsDue() {
      let events = [event("started", 1, ["prompt": "go"]), event("running", 2)]

      #expect(due(events))
    }

    @Test func aHostSessionMidTurnWithNoCallFoldedIsNotDue() {
      #expect(!due([event("SessionStart", 1), prompt()], gate: .turnEnd))
    }

    @Test func aHostSessionWhoseTurnEndedIsDue() {
      #expect(due([event("SessionStart", 1), prompt(), mainStop(3)], gate: .turnEnd))
    }

    /// A `/clear` empties the facts' subagents, and the listed subagent's next call would not wait on sbd.
    @Test func aHostSessionWhoseLastStopListedARunningSubagentIsNotDueAfterAClear() {
      let events = [
        event("SessionStart", 1), prompt(), stopListing("subagent", 3), event("SessionEnd", 4, ["reason": "clear"]),
        event("SessionStart", 5, ["source": "clear"]),
      ]

      #expect(!due(events, gate: .turnEnd, now: 6 + Attention.subagentQuietMs + 1))
    }

    @Test func aHostSessionIsDueOnceALaterStopListsNoRunningSubagent() {
      let events = [
        event("SessionStart", 1), prompt(), stopListing("subagent", 3), prompt(4),
        event("Stop", 5, ["last_assistant_message": "ok", "background_tasks": []]),
      ]

      #expect(due(events, gate: .turnEnd))
    }

    /// A Codex session that runs no hooks shows its turn only through the prompt that sbd sent, until the rollout
    /// shows that the turn ended.
    @Test func aCodexSessionWithoutHooksIsNotDueWhileItsPromptRuns() {
      let events = [event("started", 1, ["prompt": "run the tests"]), event("hooks-missing", 2)]

      #expect(!due(events, gate: .turnEnd))
    }

    @Test func aCodexSessionWithoutHooksIsDueOnceTheRolloutShowsItsTurnEnded() {
      let events = [
        event("started", 1, ["prompt": "run the tests"]), event("hooks-missing", 2), event("rollout-turn-ended", 3),
      ]

      #expect(due(events, gate: .turnEnd))
    }

    /// Codex never waits on sbd's PreToolUse answer, so its gate is the turn's end, whatever its calls show.
    @Test func aCodexSessionMidTurnIsNotDue() {
      let events = [event("SessionStart", 1), prompt(), pre("t1", 3), post("t1", 4)]

      #expect(!due(events, gate: .turnEnd))
    }
  }
}
