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

/// What sbd recorded, and whether the terminal can show text of the agent that `lastReply` lacks.
private let awaitedReplies: [(name: String, events: [Event], awaits: Bool)] = {
  let prompt = event("UserPromptSubmit", 0, ["prompt": "go"])
  let job = event("UserPromptSubmit", 2, ["prompt": "<task-notification>done</task-notification>"])
  return [
    ("a finished turn", [prompt, stop(1, 1, "Done.")], false),
    ("a running turn", [prompt], true),
    ("a second turn", [prompt, stop(1, 1, "Done."), prompt], true),
    ("a turn that a background job starts", [prompt, stop(1, 1, "Done."), job], true),
    ("a turn that the user interrupted", [prompt, stop(1, 1, "Done."), prompt, event("idle", 3)], true),
    (
      "a turn that goes on after its reply",
      [prompt, stop(1, 1, "Done."), event("PreToolUse", 2, tool("Bash", ["command": "ls"]))], true
    ),
    ("an agent that has sent no hook since its launch", [], true),
    ("a claude that just started", [event("SessionStart", 1)], false),
  ]
}()

@Suite struct AwaitedReplyTests {
  @Test(arguments: awaitedReplies)
  func aSessionAwaitsAReplyFromAPromptUntilItsAnswer(_ row: (name: String, events: [Event], awaits: Bool)) {
    #expect(facts(row.events).awaitsReply == row.awaits)
  }
}
