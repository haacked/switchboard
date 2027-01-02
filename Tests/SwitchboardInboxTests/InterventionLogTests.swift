import Foundation
import Testing

@testable import SwitchboardCore

/// `InterventionLog` finds the times that the user acted to move a session on after its first prompt.
@Suite struct InterventionLogTests {
  private struct Step {
    var kind: String
    var data: JSON
  }

  private func prompt(_ text: String) -> Step { Step(kind: "UserPromptSubmit", data: ["prompt": .string(text)]) }
  private func sent(_ text: String, by: String) -> Step {
    Step(kind: "sent", data: ["text": .string(text), "by": .string(by)])
  }
  private func tool(_ kind: String, _ name: String, _ input: JSON) -> Step {
    Step(kind: kind, data: ["tool_name": .string(name), "tool_input": input])
  }

  /// Each step's event has its place as its id and time. The first is 1.
  private func log(_ steps: [Step]) -> InterventionLog {
    var log = InterventionLog()
    for (i, step) in steps.enumerated() {
      log.apply(Event(id: Int64(i + 1), session: "s1", t: Int64(i + 1), kind: step.kind, data: step.data))
    }
    return log
  }

  private func kinds(_ steps: Step...) -> [Intervention.Kind] { log(steps).all.map(\.kind) }

  @Test func theFirstPromptIsTheTaskAndEachLaterOneCounts() {
    #expect(
      log([prompt("Build it"), prompt("Yes."), sent("Go on", by: "you"), prompt("Go on")]).all
        == [Intervention(t: 2, kind: .prompt), Intervention(t: 4, kind: .prompt)])
  }

  /// A host's late prompt is of an older turn, so the newer turn's open request stays.
  @Test func aLatePromptCountsAndLeavesTheOpenRequest() {
    let request = tool("PermissionRequest", "Bash", ["command": "make"])
    var open = log([prompt("Build it"), request])
    open.applyLatePrompt("Yes.", at: 3)
    open.apply(Event(id: 4, session: "s1", t: 4, kind: "PostToolUse", data: request.data))
    #expect(open.all.map(\.kind) == [.permission, .prompt])

    var messages = log([prompt("Build it"), sent("CI passed", by: "sbd")])
    messages.applyLatePrompt("CI passed", at: 3)
    #expect(messages.all.isEmpty)
    messages.apply(Event(id: 4, session: "s1", t: 4, kind: "UserPromptSubmit", data: prompt("CI passed").data))
    #expect(messages.all.map(\.kind) == [.prompt])
  }

  @Test(arguments: ["sbd", "claude"]) func aMessageThatTheUserDidNotWriteCountsOnlyWhenTheUserRepeatsIt(_ by: String) {
    #expect(kinds(prompt("Build it"), sent("CI passed", by: by), prompt("CI passed")).isEmpty)
    #expect(
      kinds(prompt("Build it"), sent("CI passed", by: by), prompt("CI passed"), prompt("CI passed")) == [.prompt])
  }

  @Test func aLongMessageCountsForItsAuthorInsideThePasteBlock() {
    let wrapped = "<pasted_content id=\"e6a8\">\nThe spec\nchanged > see\n</pasted_content>"
    #expect(kinds(prompt("Build it"), sent("The spec\nchanged > see", by: "claude"), prompt(wrapped)).isEmpty)
    #expect(kinds(prompt("Build it"), prompt(wrapped)) == [.prompt])
  }

  @Test func theMessageThatStartedTheSessionIsItsFirstPrompt() {
    #expect(kinds(sent("Build it", by: "claude"), prompt("Build it"), prompt("Yes.")) == [.prompt])
  }

  @Test func subagentResultsAndPeerMessagesAreNoPrompts() {
    #expect(
      kinds(
        prompt("<task-notification>x</task-notification>"), prompt("Build it"),
        prompt("<task-notification>x</task-notification>"), prompt("<agent-message from=\"a\">x</agent-message>"),
        prompt("<cross-session-message from=\"b\">x</cross-session-message>")
      ).isEmpty)
  }

  @Test(arguments: ["ScheduleWakeup", "CronCreate"]) func aPromptThatClaudeScheduledNeverCounts(_ name: String) {
    let schedule = tool("PreToolUse", name, ["prompt": "Check the\ntests"])
    #expect(
      kinds(prompt("Build it"), schedule, prompt("Check the tests"), prompt("Check the tests"), prompt("Stop"))
        == [.prompt])
  }

  @Test func anAnswerInTheAppCountsOnceThoughItsCallThenRuns() {
    #expect(
      kinds(
        prompt("Build it"), tool("PermissionRequest", "AskUserQuestion", ["questions": ["a"]]),
        Step(kind: "answered", data: ["card": 2, "answers": ["Yes"]]),
        tool("PostToolUse", "AskUserQuestion", ["questions": ["a"], "answers": ["a": "Yes"]])) == [.question])
  }

  /// sbd sends the answer to a deferred question as its own message.
  @Test func anAnswerToADeferredQuestionCountsOnce() {
    #expect(
      kinds(
        prompt("Build it"), tool("PermissionRequest", "AskUserQuestion", ["questions": ["a"]]),
        Step(kind: "Stop", data: [:]), Step(kind: "answered", data: ["card": 2, "answers": ["Yes"]]),
        sent("Answer: Yes", by: "sbd"), prompt("Answer: Yes")) == [.question])
  }

  @Test func anAnswerInTheTerminalCountsWhenItsCallRuns() {
    #expect(
      kinds(
        prompt("Build it"), tool("PermissionRequest", "AskUserQuestion", ["questions": ["a"]]),
        tool("PostToolUse", "AskUserQuestion", ["questions": ["a"], "answers": ["a": "Yes"]]),
        tool("PermissionRequest", "Bash", ["command": "rm x"]), tool("PostToolUse", "Bash", ["command": "ls"]),
        tool("PostToolUseFailure", "Bash", ["command": "rm x"])) == [.question, .permission])
  }

  /// A call can end long after the user allowed it, such as after the PR merged.
  @Test func anAllowInTheTerminalHasTheTimeOfItsRequest() {
    let (a, b): (JSON, JSON) = (["command": "a"], ["command": "b"])
    let question = tool("PermissionRequest", "AskUserQuestion", ["questions": ["q"]])
    let start = [prompt("Build it"), tool("PermissionRequest", "Bash", a)]
    let ended = tool("PostToolUse", "Bash", a)
    func times(_ steps: [Step]) -> [Int64] { log(start + steps).all.map(\.t) }

    #expect(times([ended]) == [2])
    #expect(times([tool("PostToolUseFailure", "Bash", a)]) == [2])
    #expect(times([Step(kind: "answered", data: ["card": 2, "behavior": "allow"]), ended]) == [3])
    #expect(times([question, tool("PostToolUse", "AskUserQuestion", ["questions": ["q"]]), ended]) == [2, 4])
    #expect(times([question, Step(kind: "answered", data: ["card": 3, "answers": ["Yes"]]), ended]) == [2, 4])
    #expect(times([tool("PermissionRequest", "Bash", b), tool("PostToolUse", "Bash", b), ended]) == [2, 3])
  }

  @Test func aCallThatNeededNoPermissionDoesNotCount() {
    #expect(kinds(prompt("Build it"), tool("PostToolUse", "Bash", ["command": "ls"])).isEmpty)
  }

  @Test func aPromptInsteadOfAnAnswerCountsOnlyAsAPrompt() {
    #expect(
      kinds(
        prompt("Build it"), tool("PermissionRequest", "Bash", ["command": "ls"]), prompt("Use find"),
        tool("PostToolUse", "Bash", ["command": "ls"])) == [.prompt])
  }

  /// Codex's own reviewer decides a released request.
  @Test func aReleasedRequestDoesNotCount() {
    let released = Step(
      kind: "PermissionRequest",
      data: ["tool_name": "Bash", "tool_input": ["command": "ls"], Card.releasedKey: true])
    #expect(kinds(prompt("Build it"), released, tool("PostToolUse", "Bash", ["command": "ls"])).isEmpty)
  }

  @Test func aMessageThatTheUserSentToTheWholeProjectCounts() {
    let sent = Step(kind: "sent", data: ["text": "Rebase", "by": "sbd", MessageAuthor.userWroteKey: true])
    #expect(kinds(prompt("Build it"), sent, prompt("Rebase")) == [.prompt])
  }

  /// Before 2026-11-15, sbd recorded no `by` on these messages.
  @Test func aMessageWithoutAnAuthorIsTheUsersUnlessItNamesASession() {
    let users = Step(kind: "sent", data: ["text": "Go on"])
    let sessions = Step(kind: "sent", data: ["text": "Go on", "from": "swb_aaaaa"])
    #expect(kinds(prompt("Build it"), users, prompt("Go on")) == [.prompt])
    #expect(kinds(prompt("Build it"), sessions, prompt("Go on")).isEmpty)
  }

  /// Claude Code reports a launch prompt in plan mode with the command in front.
  @Test func aMessageInPlanModeCountsForItsAuthor() {
    #expect(kinds(prompt("Build it"), sent("Go on", by: "claude"), prompt("/plan Go on")).isEmpty)
  }

  @Test(arguments: [
    ("send_decided", "sent", true), ("send_decided", "cancelled", true), ("send_decided", "expired", false),
    ("mcp_decided", "allowed", true), ("mcp_decided", "denied", true),
    ("script_decided", "approved", true), ("script_decided", "denied", true), ("script_decided", "expired", false),
    ("script_decided", "stale", false),
    ("local_start_decided", "approved", true), ("local_start_decided", "denied", true),
    ("local_start_decided", "expired", false), ("local_start_decided", "failed", false),
  ])
  func aCardThatTheUserDecidedCounts(_ kind: String, _ decision: String, _ counts: Bool) {
    let decided = Step(kind: kind, data: ["card": 2, "decision": .string(decision)])
    #expect(kinds(prompt("Build it"), decided) == (counts ? [.permission] : []))
  }

  @Test func anIdleNoticeIsNoPrompt() {
    #expect(
      kinds(prompt("Build it"), prompt("[Cross-session idle notice] \"x\", which you asked about, is idle")).isEmpty)
  }

  /// A launch event names its prompt. A pause that holds the unread prompt records a `sent` with `first` for it too.
  @Test(arguments: [
    (["launch"], 1), (["launch", "requeue"], 1), (["requeue"], 1), (["plain"], 1), (["held"], 1),
    (["held", "held"], 2), (["plain", "held"], 2), (["launch", "held"], 2), (["launch", "requeue", "held"], 2),
    (["held", "held", "held"], 3),
  ])
  func eachMessageFromClaudeExcusesOnePrompt(_ sources: [String], _ messages: Int) {
    let steps: [String: Step] = [
      "launch": Step(kind: "resumed", data: ["prompt": "Go on", "promptBy": "claude"]),
      "requeue": Step(kind: "sent", data: ["text": "Go on", "by": "claude", "held": true, "first": true]),
      "held": Step(kind: "sent", data: ["text": "Go on", "by": "claude", "held": true]),
      "plain": sent("Go on", by: "claude"),
    ]
    let sends = [prompt("Build it")] + sources.map { steps[$0]! }
    let prompts = Array(repeating: prompt("Go on"), count: messages)
    #expect(log(sends + prompts).all.isEmpty)
    #expect(log(sends + prompts + [prompt("Go on")]).all.count == 1)
  }

  @Test func theFirstPromptAfterAnImportCountsWhenTheConversationHadOne() {
    #expect(kinds(Step(kind: "imported", data: ["hasReplies": true]), prompt("Yes.")) == [.prompt])
    #expect(kinds(Step(kind: "imported", data: ["hasReplies": false]), prompt("Build it")).isEmpty)
  }

  @Test func trustingTheFolderBeforeTheFirstPromptDoesNotCount() {
    #expect(kinds(Step(kind: "answered", data: ["card": 1, "behavior": "allow"]), prompt("Build it")).isEmpty)
  }

  @Test func theFactsKeepTheLogOverASnapshot() throws {
    var facts = SessionFacts()
    for (i, text) in ["Build it", "Yes."].enumerated() {
      facts.apply(
        Event(id: Int64(i + 1), session: "s1", t: Int64(i), kind: "UserPromptSubmit", data: ["prompt": .string(text)]))
    }
    var restored = try JSONCoding.convert(facts, to: SessionFacts.self)
    #expect(restored.interventions == facts.interventions)
    restored.apply(Event(id: 3, session: "s1", t: 9, kind: "UserPromptSubmit", data: ["prompt": "Go"]))
    #expect(restored.interventions.all.map(\.t) == [1, 9])
  }
}
