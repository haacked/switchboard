import Foundation
import Testing

@testable import SwitchboardCore

/// A message that waits for a start that the live cap queued will start the session's next turn. The verdicts that
/// the turn replaces show in Waiting, and the ones that outlast a turn stay in the Inbox.
@Suite struct QueuedTurnTests {
  private let acknowledgedMs = RecheckSettings().acknowledgedMs

  private func shown(_ f: SessionFacts, session s: Session = session(), messageStartsTurn: Bool = true) -> Verdict {
    Attention.shown(
      Attention.evaluate(s, f, now: 10), f, now: 10, acknowledgedMs: acknowledgedMs,
      messageStartsTurn: messageStartsTurn)
  }

  private func turn(_ reply: String) -> [Event] {
    [event("UserPromptSubmit", 0, ["prompt": "go"]), event("Stop", 1, ["last_assistant_message": .string(reply)])]
  }

  @Test func aNewSessionWhoseFirstPromptIsQueuedWaits() {
    let v = shown(facts([event("sent", 1, ["text": "hello", "delivery": "queued"])]))

    #expect(v.state == .waiting)
    #expect(v.queuedTurn)
  }

  @Test(arguments: ["Should I push?", "Want me to open the PR?"])
  func aReplyVerdictWaits(_ reply: String) {
    let v = shown(facts(turn(reply)))

    #expect(v.state == .waiting)
    #expect(v.queuedTurn)
  }

  @Test func aMergedPRWithUncommittedChangesWaits() throws {
    let v = shown(try LeadingRule.uncommittedChanges.endedTurn("Done."))

    #expect(v.state == .waiting)
    #expect(v.queuedTurn)
  }

  @Test func withoutAQueuedMessageTheVerdictStays() {
    let f = facts(turn("Should I push?"))

    #expect(shown(f, messageStartsTurn: false) == Attention.evaluate(session(), f, now: 10))
    #expect(!shown(f, messageStartsTurn: false).queuedTurn)
  }

  @Test func aPermissionPromptStaysInTheInbox() {
    let f = facts([
      event("UserPromptSubmit", 0, ["prompt": "go"]),
      event("PreToolUse", 1, tool("Bash", ["command": "make"], id: "x")),
      event("PermissionRequest", 2, tool("Bash", ["command": "make"])),
    ])

    #expect(shown(f).state == .needsYou)
    #expect(!shown(f).queuedTurn)
  }

  @Test func anOpenQuestionStaysInTheInbox() {
    let input: [String: JSON] = ["questions": [["question": "Which fruit?"]]]
    let f = facts([
      event("UserPromptSubmit", 0, ["prompt": "go"]),
      event("PreToolUse", 1, tool("AskUserQuestion", input, id: "q")),
    ])

    #expect(shown(f) == Verdict(state: .needsYou, reason: "answer: Which fruit?"))
  }

  @Test func anExitAtTheTrustPromptStaysInTheInbox() {
    var f = facts([event("SessionStart", 1)])
    f.exitedAtTrust = true

    #expect(shown(f).state == .needsYou)
    #expect(!shown(f).queuedTurn)
  }

  @Test func aFailedRemovalStaysInTheInbox() throws {
    let s = try RemovalAttentionTests.session(removal: "failed")

    #expect(shown(facts(turn("Done.")), session: s).state == .needsYou)
    #expect(!shown(facts(turn("Done.")), session: s).queuedTurn)
  }

  @Test func aSessionMarkedDoneStaysDone() {
    #expect(shown(facts(turn("Should I push?")), session: session(done: true)).state == .done)
  }

  @Test func aRunningTurnStaysWorking() {
    let f = facts([event("UserPromptSubmit", 0, ["prompt": "go"])])

    #expect(shown(f).state == .working)
    #expect(!shown(f).queuedTurn)
  }
}

/// What sbd recorded, and the id of the reply that ended the session's last turn.
private let finishedReplies: [(name: String, events: [Event], finished: Int64?)] = {
  let prompt = event("UserPromptSubmit", 0, ["prompt": "go"])
  let job = event("UserPromptSubmit", 2, ["prompt": "<task-notification>done</task-notification>"])
  let done = stop(7, 1, "Done.")
  let read = event("reconciled", 3, ["lastReply": "Reading files."], id: 9)
  return [
    ("a finished turn", [prompt, done], 7),
    ("a second finished turn with the same reply", [prompt, done, prompt, stop(8, 3, "Done.")], 8),
    ("a running turn", [prompt], nil),
    ("a second turn", [prompt, done, prompt], nil),
    ("a turn that a background job starts", [prompt, done, job], nil),
    ("a turn that the user interrupted", [prompt, done, prompt, event("idle", 3)], nil),
    ("a turn that ends without text", [prompt, done, prompt, stop(8, 3, "")], nil),
    ("text that sbd read in the middle of a turn", [prompt, done, prompt, read], nil),
    ("text of a turn that sbd missed", [prompt, done, read], nil),
    ("an interrupted turn whose text sbd read", [prompt, done, prompt, read, event("idle", 4)], nil),
    ("the same reply read again", [prompt, done, event("reconciled", 3, ["lastReply": "Done."], id: 9)], 7),
    (
      "a turn that goes on after its reply",
      [prompt, done, event("PreToolUse", 2, tool("Bash", ["command": "ls"])), event("idle", 3)], nil
    ),
    (
      "another conversation that `/resume` opened", [prompt, done, event("SessionStart", 2, ["source": "resume"])], nil
    ),
    ("a conversation that `/compact` shortened", [prompt, done, event("SessionStart", 2, ["source": "compact"])], 7),
    (
      "a fresh conversation",
      [prompt, done, event(ConversationReset.event, 2), event("started", 3), event("SessionStart", 4)], nil
    ),
    ("a turn that went on after its reply and failed", [prompt, done, event("StopFailure", 2, ["error": "x"])], nil),
    ("a turn that ended, and then sbd saw claude idle", [prompt, done, event("idle", 2)], 7),
    (
      "a fresh conversation without a reset event",
      [prompt, done, event("started", 2), event("SessionStart", 3, ["source": "startup"])], nil
    ),
    ("a fresh claude whose startup hook sbd missed", [prompt, done, event("started", 2), event("SessionEnd", 3)], nil),
    (
      "a subagent that starts before the resume hook of its claude",
      [
        prompt, done, event("resumed", 2), event("SessionStart", 3, ["source": "startup", "agent_id": "a1"]),
        event("SessionStart", 4, ["source": "resume"]),
      ], 7
    ),
    ("an interrupt whose prompt sbd missed", [prompt, done, event("Interrupt", 2)], nil),
    (
      "another conversation whose first hook is the first one that sbd got after a launch",
      [
        event("SessionStart", 0, ["source": "startup", "transcript_path": "/a.jsonl"]), prompt, done,
        event("resumed", 2),
        event("SessionStart", 3, ["source": "resume", "transcript_path": "/b.jsonl"]),
      ], nil
    ),
    (
      "a claude that started again with its transcript in the folder of another account",
      [
        event("SessionStart", 0, ["source": "startup", "transcript_path": "/a.jsonl"]), prompt, done,
        event("resumed", 2),
        event("SessionStart", 3, ["source": "resume", "transcript_path": "/moved/a.jsonl"]),
      ], 7
    ),
    ("a claude that just started", [event("SessionStart", 1)], nil),
    ("a claude that sent no hook since its launch", [prompt, done, event("resumed", 2)], nil),
    (
      "a claude that started again with its conversation",
      [prompt, done, event("resumed", 2), event("SessionStart", 3, ["source": "resume"])], 7
    ),
  ]
}()

@Suite struct FinishedReplyTests {
  @Test(arguments: finishedReplies)
  func aReplyIsFinishedFromItsStopUntilTheNextTurn(_ row: (name: String, events: [Event], finished: Int64?)) {
    #expect(facts(row.events).finishedReply == row.finished)
  }
}
