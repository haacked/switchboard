import Foundation
import Testing

@testable import SwitchboardCore

/// A session whose held message found no prompt box on the screen for a minute (#747).
@Suite struct PromptBoxMissingAttentionTests {
  static let started = [event("started", 1, ["prompt": "go"]), event("SessionStart", 2)]
  static let missing = started + [promptBoxEvent(100, shown: false)]
  static let asked =
    started + [
      event("UserPromptSubmit", 3, ["prompt": "go"]), stop(5, 4, proseQuestion), promptBoxEvent(100, shown: false),
    ]

  // MARK: Facts

  @Test func anEventWithoutABoxSetsTheFact() {
    #expect(facts(Self.missing).promptBoxMissing)
  }

  @Test(arguments: [
    promptBoxEvent(200, shown: true),
    event("UserPromptSubmit", 200, ["prompt": "typed in the terminal"]),
    event("PreToolUse", 200, tool("Bash", ["command": "ls"])),
    event("started", 200, ["prompt": "go"]),
    event("resumed", 200, ["trigger": "send"]),
    event("SessionStart", 200, ["source": "clear"]),
    event("SessionEnd", 200),
    event("stopped", 200),
    event("exited", 200),
  ])
  func aBoxATurnALaunchAndAnExitClearTheFact(_ clearing: Event) {
    #expect(!facts(Self.missing + [clearing]).promptBoxMissing, "\(clearing.kind)")
  }

  @Test(arguments: [
    event("sent", 200, ["text": "another message"]),
    event("Notification", 200, ["notification_type": "idle_prompt"]),
  ])
  func anEventThatShowsNoBoxKeepsTheFact(_ other: Event) {
    #expect(facts(Self.missing + [other]).promptBoxMissing, "\(other.kind)")
  }

  // MARK: Verdict

  @Test(arguments: everyKind)
  func aMissingPromptBoxNeedsYou(_ kind: SessionKind) {
    let v = Attention.evaluate(kindSession(kind), facts(Self.missing), now: 1000)

    #expect(v == Attention.promptBoxMissingVerdict)
  }

  /// A dialog hides the prompt box too, and its own verdict says what to do.
  @Test(
    arguments: everyKind,
    [
      Named("a permission card", permissionTurn()),
      Named("a question card", questionTurn()),
      Named(
        "a permission dialog without a card",
        [
          event("UserPromptSubmit", 0, ["prompt": "go"]),
          event("Notification", 1, ["notification_type": "permission_prompt", "message": "Allow Bash?"]),
        ]),
      Named(
        "a question dialog without a card",
        [event("UserPromptSubmit", 0, ["prompt": "go"]), event("PreToolUse", 1, ask())]),
    ])
  func aPromptThatBlocksLeads(_ kind: SessionKind, _ prompt: Named<[Event]>) {
    let alone = Attention.evaluate(kindSession(kind), facts(prompt.value), now: 1000)
    let f = facts(prompt.value + [promptBoxEvent(100, shown: false)])

    let v = Attention.evaluate(kindSession(kind), f, now: 1000)

    #expect(f.promptBoxMissing)
    #expect(v.reason == alone.reason)
    #expect(!v.claudeBlocked)
  }

  // MARK: Inbox item

  @Test(arguments: everyKind)
  func theItemIsTheRulesOwnAfterAReplyThatAsks(_ kind: SessionKind) throws {
    let f = facts(Self.asked)
    let verdict = Attention.evaluate(kindSession(kind), f, now: 1000)

    let item = try #require(Triage.inboxItem(f, verdict, kind: kind))

    #expect(item.source == .rule)
    #expect(item.title == Triage.ruleTitle(Attention.promptBoxMissingVerdict.reason))
    #expect(item.options.isEmpty)
    #expect(Triage.rulesBesideAsk(f, verdict).isEmpty)
  }

  @Test func theReplysQuestionIsTheItemAgainOnceTheBoxIsBack() throws {
    let before = facts(Array(Self.asked.dropLast()))
    let f = facts(Self.asked + [promptBoxEvent(200, shown: true)])
    let expected = Triage.item(before, Attention.evaluate(session(), before, now: 1000), kind: .work)

    let item = try #require(Triage.item(f, Attention.evaluate(session(), f, now: 1000), kind: .work))

    #expect(item.source == .fallback)
    #expect(item == expected)
  }
}
