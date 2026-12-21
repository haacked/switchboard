import Foundation
import Testing

@testable import SwitchboardCore

private let loginMessage = "Login reached its time limit · Please run /login"
private let failedFolder = "/accounts/.claude-orchid"
private let otherFolder = "/accounts/.claude-personal"
private let readTheReply = "read its last reply and decide what's next"
private let acknowledgedMs = RecheckSettings().acknowledgedMs

/// The StopFailure event that sbd records for claude's hook. sbd stamps the session's account folder on it,
/// because the facts see only the event, and replay must rebuild the account that failed.
private func stopFailure(
  _ t: Int64, error: String = "authentication_failed", message: String? = loginMessage,
  account: String? = failedFolder, agent: String? = nil
) -> Event {
  var fields: [String: JSON] = ["error": .string(error)]
  if let message { fields["last_assistant_message"] = .string(message) }
  if let account { fields["account"] = .string(account) }
  if let agent { fields["agent_id"] = .string(agent) }
  return event("StopFailure", t, fields)
}

/// A first turn that ended with a plain reply, then a second turn that failed with `failure`.
private func failedTurn(_ failure: Event) -> [Event] {
  [
    event("SessionStart", 0), event("UserPromptSubmit", 1, ["prompt": "go"]),
    event("Stop", 2, ["last_assistant_message": "Done: go"]),
    event("UserPromptSubmit", 3, ["prompt": "next"]), failure,
  ]
}

private func onAccount(_ folder: String) -> Session {
  var s = session()
  s.claudeConfigDir = folder
  return s
}

private func ackEvent(_ t: Int64, _ verdict: Verdict, _ facts: SessionFacts) throws -> Event {
  let data = try JSON(encoding: Acknowledgment(verdict, facts))
  return event("ack", t, data.object ?? [:])
}

private func shown(_ s: Session, _ f: SessionFacts, at t: Int64) -> Verdict {
  Attention.shown(Attention.evaluate(s, f, now: t), f, now: t, acknowledgedMs: acknowledgedMs)
}

/// The suites nest under one name, so `--filter LoginFailureTests` runs them all.
@Suite struct LoginFailureTests {}

extension LoginFailureTests {
  @Suite struct Recording {
    @Test func aMainStopFailureRecordsTheErrorKind() throws {
      let f = facts(failedTurn(stopFailure(4)))

      #expect(try #require(f.turnFailure).error == "authentication_failed")
    }

    @Test func aMainStopFailureRecordsTheFailureMessage() throws {
      let f = facts(failedTurn(stopFailure(4)))

      #expect(try #require(f.turnFailure).message == loginMessage)
    }

    @Test func aMainStopFailureRecordsTheAccountThatFailed() throws {
      let f = facts(failedTurn(stopFailure(4)))

      #expect(try #require(f.turnFailure).account == failedFolder)
    }

    @Test func aMainStopFailureRecordsItsTime() throws {
      let f = facts(failedTurn(stopFailure(4)))

      #expect(try #require(f.turnFailure).at == 4)
    }

    @Test func aRateLimitStopFailureRecordsItsKind() throws {
      let f = facts(failedTurn(stopFailure(4, error: "rate_limit", message: nil)))

      #expect(try #require(f.turnFailure).error == "rate_limit")
    }

    @Test func aSubagentStopFailureRecordsNothing() {
      let f = facts(failedTurn(stopFailure(4, agent: "a1")))

      #expect(f.turnFailure == nil)
    }

    @Test func aSubagentStopFailureLeavesTheMainFailureAsItWas() throws {
      let f = facts(failedTurn(stopFailure(4)) + [stopFailure(5, error: "rate_limit", agent: "a1")])

      #expect(try #require(f.turnFailure).at == 4)
    }

    @Test func aMainUserPromptSubmitClearsTheFailure() {
      let f = facts(failedTurn(stopFailure(4)) + [event("UserPromptSubmit", 5, ["prompt": "try again"])])

      #expect(f.turnFailure == nil)
    }

    @Test func aMainStopClearsTheFailure() {
      let f = facts(failedTurn(stopFailure(4)) + [event("Stop", 5, ["last_assistant_message": "Back at it."])])

      #expect(f.turnFailure == nil)
    }

    @Test func aSubagentStopLeavesTheFailure() {
      let f = facts(
        failedTurn(stopFailure(4)) + [event("Stop", 5, ["last_assistant_message": "sub done", "agent_id": "a1"])])

      #expect(f.turnFailure != nil)
    }

    /// The resume trigger reads the failure after sbd stops the idle claude, moves the session, and starts claude
    /// again without a prompt. None of those events may clear it.
    @Test func theFailureSurvivesAStopAMoveAndAResumeWithoutAPrompt() {
      let f = facts(
        failedTurn(stopFailure(4)) + [
          event("stopped", 10),
          event("account-moved", 11, ["from": .string(failedFolder), "to": .string(otherFolder)]),
          event("resumed", 12), event("SessionStart", 13),
        ])

      #expect(f.turnFailure?.account == failedFolder)
    }

    @Test(arguments: [
      event("idle", 5), event("Notification", 5, ["notification_type": "idle_prompt"]),
      event("SessionEnd", 5, ["reason": "other"]), event("exited", 5),
    ])
    func anEndWithoutAStopLeavesTheFailure(_ end: Event) {
      let f = facts(failedTurn(stopFailure(4)) + [end])

      #expect(f.turnFailure != nil)
    }
  }
}

extension LoginFailureTests {
  @Suite struct Verdicts {
    /// A finished PR with a clean worktree reads Done, which would hide a later turn that the login stopped.
    @Test func aFinishedPRDoesNotHideAnExpiredLogin() throws {
      let f = try prFacts(
        samplePR(state: .merged), dirty: 0,
        then: [event("UserPromptSubmit", 10, ["prompt": "next"]), stopFailure(11)])

      let verdict = Attention.evaluate(onAccount(failedFolder), f, now: 12)

      #expect(verdict.state == .needsYou)
      #expect(verdict.loginFailed)
    }

    @Test func anExpiredLoginNeedsYou() {
      let f = facts(failedTurn(stopFailure(4)))

      #expect(Attention.evaluate(onAccount(failedFolder), f, now: 5).state == .needsYou)
    }

    /// The turn that a queued message starts can't run until the login works, so the item stays in the Inbox.
    @Test func aQueuedMessageLeavesAnExpiredLoginInTheInbox() {
      let f = facts(failedTurn(stopFailure(4)))
      let verdict = Attention.evaluate(onAccount(failedFolder), f, now: 5)

      let shown = Attention.shown(
        verdict, f, now: 5, acknowledgedMs: RecheckSettings().acknowledgedMs, messageStartsTurn: true)

      #expect(shown.state == .needsYou)
      #expect(!shown.queuedTurn)
    }

    @Test func theReasonSaysTheLoginExpiredAndToRunLogin() {
      let f = facts(failedTurn(stopFailure(4)))

      let reason = Attention.evaluate(onAccount(failedFolder), f, now: 5).reason

      #expect(reason.contains("login"))
      #expect(reason.contains("expired"))
      #expect(reason.contains("/login"))
    }

    /// The reason names the account that failed, which may differ from the session's account after a move.
    @Test func theReasonNamesTheAccountThatFailed() {
      let f = facts(failedTurn(stopFailure(4)))

      let reason = Attention.evaluate(onAccount(otherFolder), f, now: 5).reason

      #expect(reason.contains(ClaudeAccount(folder: failedFolder).name))
    }

    @Test(arguments: [
      "~/.claude-orchid", "~/.claude-orchid/", "\(NSHomeDirectory())/.claude-orchid",
      "\(NSHomeDirectory())/.claude-orchid/",
    ])
    func theReasonNamesTheAccountHoweverItsFolderIsWritten(_ folder: String) {
      let f = facts(failedTurn(stopFailure(4, account: folder)))

      let reason = Attention.evaluate(onAccount(folder), f, now: 5).reason

      #expect(reason.contains("orchid"))
      #expect(!reason.contains(folder))
    }

    @Test func theReasonIsNotTheGenericReplyLine() {
      let f = facts(failedTurn(stopFailure(4)))

      #expect(Attention.evaluate(onAccount(failedFolder), f, now: 5).reason != readTheReply)
    }

    /// A rule verdict, not the stale reply, decides the item. The Inbox would otherwise summarize the older reply.
    @Test func theVerdictDoesNotComeFromTheStaleReply() {
      let f = facts(failedTurn(stopFailure(4)))

      #expect(Attention.evaluate(onAccount(failedFolder), f, now: 5).source != .reply)
    }

    @Test func anExpiredLoginWithoutAMessageStillNeedsYouWithTheLoginReason() {
      let f = facts(failedTurn(stopFailure(4, message: nil)))

      let v = Attention.evaluate(onAccount(failedFolder), f, now: 5)

      #expect(v.state == .needsYou)
      #expect(v.reason.contains("expired"))
    }

    @Test func aNewPromptAfterTheFailureReadsWorking() {
      let f = facts(failedTurn(stopFailure(4)) + [event("UserPromptSubmit", 5, ["prompt": "go on"])])

      #expect(Attention.evaluate(onAccount(failedFolder), f, now: 6).state == .working)
    }

    @Test func aStopAfterTheFailureDropsTheLoginReason() {
      let f = facts(
        failedTurn(stopFailure(4)) + [
          event("UserPromptSubmit", 5, ["prompt": "go on"]), event("Stop", 6, ["last_assistant_message": "Done."]),
        ])

      #expect(Attention.evaluate(onAccount(failedFolder), f, now: 7) == Verdict(state: .needsYou, reason: readTheReply))
    }

    @Test func aRateLimitFailureDoesNotGetTheLoginReason() {
      let f = facts(failedTurn(stopFailure(4, error: "rate_limit", message: nil)))

      let reason = Attention.evaluate(onAccount(failedFolder), f, now: 5).reason

      #expect(!reason.contains("login"))
    }

    @Test func aSubagentLoginFailureDoesNotGetTheLoginReason() {
      let f = facts(failedTurn(stopFailure(4, agent: "a1")))

      #expect(!Attention.evaluate(onAccount(failedFolder), f, now: 5).reason.contains("expired"))
    }
  }
}

extension LoginFailureTests {
  /// A main `rate_limit` StopFailure gives its own Needs you verdict, so a usage limit no longer reads as a plain
  /// reply.
  @Suite struct UsageLimits {
    static let message = "You've hit your weekly limit · resets Dec 13 at 7pm (UTC)"
    static let reason = "its Claude account orchid hit a usage limit"

    private func limit(
      _ t: Int64 = 4, message: String? = Self.message, account: String? = failedFolder, agent: String? = nil
    )
      -> Event
    {
      stopFailure(t, error: "rate_limit", message: message, account: account, agent: agent)
    }

    private func verdict(_ events: [Event], now: Int64 = 20) -> Verdict {
      Attention.evaluate(onAccount(failedFolder), facts(events), now: now)
    }

    /// The failed turn, then sbd stopped claude and moved the session from `from` to `to`.
    private func movedAfter(_ failure: Event, from: String = failedFolder, to: String = otherFolder) -> [Event] {
      failedTurn(failure) + [
        event("stopped", 10), event("account-moved", 11, ["from": .string(from), "to": .string(to)]),
      ]
    }

    @Test func aMainUsageLimitNeedsYou() {
      #expect(verdict(failedTurn(limit())).state == .needsYou)
    }

    @Test func theReasonNamesTheAccountThatHitTheLimit() {
      #expect(verdict(failedTurn(limit())).reason == Self.reason)
    }

    /// An acknowledgment and `Verdict ==` compare reasons, so the reason must not change as time passes.
    @Test func theReasonHoldsNoDigit() {
      let reason = verdict(failedTurn(limit())).reason
      #expect(!reason.contains { $0.isNumber })
    }

    @Test func aFailureThatNamesNoAccountGivesTheReasonWithoutAName() {
      #expect(verdict(failedTurn(limit(account: nil))).reason == "its Claude account hit a usage limit")
    }

    /// `rate_limit` may mean more than one kind of limit, so the summary quotes what Claude said.
    @Test func theSummaryQuotesClaudesMessage() {
      #expect(verdict(failedTurn(limit())).summary?.contains("\u{201C}\(Self.message)\u{201D}") == true)
    }

    @Test func withoutAMoveTheSummarySaysToWaitForTheResetOrMove() {
      let summary = verdict(failedTurn(limit())).summary ?? ""

      #expect(summary.contains("Send it a message once the limit resets, or move it to another account."))
    }

    @Test func aMoveToAnotherAccountAfterTheFailureNamesTheNewAccount() {
      let summary = verdict(movedAfter(limit())).summary ?? ""

      #expect(
        summary.contains(
          "Switchboard moved the session to \(TurnFailure.accountName(otherFolder)) since then. "
            + "Send it a message to continue the turn there."))
    }

    @Test func aMoveToAnotherAccountAfterTheFailureDropsTheWaitSentence() {
      #expect(verdict(movedAfter(limit())).summary?.contains("once the limit resets") == false)
    }

    @Test(arguments: [(otherFolder, failedFolder), (failedFolder, otherFolder)])
    func aMoveBeforeTheFailureAddsNoMovedSentence(_ from: String, _ to: String) {
      let events = [event("account-moved", 0, ["from": .string(from), "to": .string(to)])] + failedTurn(limit())

      #expect(verdict(events).summary?.contains("moved") == false)
    }

    /// The account keys are folders, which sbd and the event may write in different ways.
    @Test(arguments: [
      (failedFolder, failedFolder), ("~/.claude-orchid", "\(NSHomeDirectory())/.claude-orchid/"),
      ("\(NSHomeDirectory())/.claude-orchid", "~/.claude-orchid"),
    ])
    func aMoveBackToTheAccountThatHitTheLimitAddsNoMovedSentence(_ stamped: String, _ movedTo: String) {
      let events = movedAfter(limit(account: stamped), from: otherFolder, to: movedTo)

      #expect(verdict(events).summary?.contains("moved") == false)
    }

    @Test func aUsageLimitWithoutAMessageStillNeedsYouWithTheUsageLimitReason() {
      let v = verdict(failedTurn(limit(message: nil)))

      #expect(v.state == .needsYou)
      #expect(v.reason == Self.reason)
    }

    @Test func aSubagentsUsageLimitGivesNoUsageLimitVerdict() {
      #expect(verdict(failedTurn(limit(agent: "a1"))).reason != Self.reason)
    }

    @Test func aLaterMainPromptReadsWorking() {
      #expect(verdict(failedTurn(limit()) + [event("UserPromptSubmit", 5, ["prompt": "go on"])]).state == .working)
    }

    /// The Stop follows the failure with no prompt between them, so only the Stop can clear the limit.
    @Test func aLaterMainStopDropsTheUsageLimitReason() {
      let events = failedTurn(limit()) + [event("Stop", 5, ["last_assistant_message": "Done."])]

      #expect(facts(events).turnFailure == nil)
      #expect(verdict(events) == Verdict(state: .needsYou, reason: readTheReply))
    }

    /// The log of an older sbd names no account on the failure. The session then failed under the account that
    /// the move left, so a move back to it reaches no other account.
    @Test func aMoveAwayAndBackAfterAnUnstampedLimitAddsNoMovedSentence() {
      let events =
        movedAfter(limit(account: nil))
        + [event("account-moved", 12, ["from": .string(otherFolder), "to": .string(failedFolder)])]

      #expect(verdict(events).summary?.contains("moved") == false)
    }

    @Test func aMoveToAnotherAccountAfterAnUnstampedLimitNamesTheNewAccount() {
      #expect(verdict(movedAfter(limit(account: nil))).summary?.contains("Switchboard moved the session") == true)
    }

    /// `sb account move` refuses a session on a host, which runs under the host's login.
    @Test func aHostSessionsSummaryOffersNoMove() {
      let summary = verdict(failedTurn(limit(account: Account.key(ofHost: "mini")))).summary ?? ""

      #expect(summary.contains("Send it a message once the limit resets."))
      #expect(!summary.contains("move"))
    }

    /// The log of an older sbd names no account on the failure, and the session still names its host.
    @Test func aHostSessionsSummaryOffersNoMoveAfterAnUnstampedLimit() {
      var s = session()
      s.host = "mini"

      let summary = Attention.evaluate(s, facts(failedTurn(limit(account: nil))), now: 20).summary ?? ""

      #expect(summary.contains("Send it a message once the limit resets."))
      #expect(!summary.contains("move"))
    }

    /// Copy gives the conversation to the account that the session moved to. A turn that claude starts without a
    /// prompt then fails under that account, and a move away and back reaches no other account.
    @Test func aMoveAwayAndBackAfterACopyAndAnUnstampedLimitAddsNoMovedSentence() throws {
      let third = "/accounts/.claude-third"
      let events = [
        event("account-moved", 0, ["from": .string(otherFolder), "to": .string(failedFolder)]), event("resumed", 1),
        event("SessionStart", 2, ["source": "resume"]), event("SessionEnd", 3, ["reason": "resume"]),
        event("SessionStart", 4, ["source": "fork"]), limit(5, account: nil), event("stopped", 10),
        event("account-moved", 11, ["from": .string(failedFolder), "to": .string(third)]),
        event("account-moved", 12, ["from": .string(third), "to": .string(failedFolder)]),
      ]
      try #require(facts(events).turnFailure != nil)

      #expect(verdict(events).summary?.contains("moved") == false)
    }

    /// The session's own summary leads the item, so the rule's callout must carry the reset time and what to do.
    @Test func aSessionSummaryKeepsTheLimitsMessageInTheCallout() throws {
      var f = facts(movedAfter(limit()))
      f.sessionSummary = Box(sessionCard)
      let v = Attention.evaluate(onAccount(failedFolder), f, now: 20)
      try #require(v.reason == Self.reason)

      let item = try #require(Triage.item(f, v, kind: .work))

      try #require(item.source == .session)
      let callout = try #require(item.callouts.first { $0.title == Triage.ruleTitle(Self.reason) })
      #expect(callout.body.contains(Self.message))
      #expect(callout.body.contains("Switchboard moved the session"))
    }

    /// A main PreToolUse starts a turn and leaves the failure open.
    @Test func aRunningTurnHidesIt() throws {
      let events = failedTurn(limit()) + [event("PreToolUse", 5, tool("Bash", ["command": "make"], id: "m1"))]
      try #require(facts(events).turnFailure != nil)

      #expect(verdict(events).state == .working)
    }

    @Test func anOpenCardOutranksIt() {
      let events = failedTurn(limit()) + [event("PermissionRequest", 5, touch)]

      #expect(verdict(events).reason == "approve `touch x`")
    }

    @Test func theVerdictDoesNotComeFromTheStaleReply() {
      #expect(verdict(failedTurn(limit())).source != .reply)
    }

    @Test func itIsNoLoginFailure() {
      #expect(!verdict(failedTurn(limit())).loginFailed)
    }

    @Test func anAckMovesItToWaiting() throws {
      let s = onAccount(failedFolder)
      var f = facts(failedTurn(limit()))
      let v = Attention.evaluate(s, f, now: 5)
      try #require(v.reason == Self.reason)

      f.apply(try ackEvent(6, v, f))

      #expect(shown(s, f, at: 7).state == .waiting)
    }

    @Test func aRateLimitIsAUsageLimit() throws {
      #expect(try #require(facts(failedTurn(limit())).turnFailure).isUsageLimit)
    }

    @Test func anExpiredLoginIsNoUsageLimit() throws {
      #expect(!(try #require(facts(failedTurn(stopFailure(4))).turnFailure).isUsageLimit))
    }

    /// A finished PR with a clean worktree reads Done, which would hide a later turn that a usage limit stopped.
    @Test func aFinishedPRDoesNotHideAUsageLimit() throws {
      let f = try prFacts(
        samplePR(state: .merged), dirty: 0,
        then: [event("UserPromptSubmit", 10, ["prompt": "next"]), limit(11)])

      let verdict = Attention.evaluate(onAccount(failedFolder), f, now: 12)

      #expect(verdict.state == .needsYou)
      #expect(verdict.reason == Self.reason)
    }
  }
}

extension LoginFailureTests {
  /// What the login item's summary tells the user to do, by the failed account and the session's send cards.
  struct NextStepShape: CustomTestStringConvertible, Sendable {
    var name: String
    var account: String?
    var sends = 0
    var next: String
    var testDescription: String { name }
  }

  static let continues = "Run /login in the session. Switchboard continues the turn once the login works again."
  static let sendAMessage = "Run /login in the session, then send it a message to continue the turn."

  @Suite struct NextStep {
    @Test(arguments: [
      NextStepShape(name: "a local account", account: failedFolder, next: continues),
      NextStepShape(name: "a local account and a send card", account: failedFolder, sends: 1, next: continues),
      NextStepShape(name: "a local account and two send cards", account: failedFolder, sends: 2, next: continues),
      NextStepShape(name: "a host's account", account: Account.key(ofHost: "devbox"), next: sendAMessage),
      NextStepShape(
        name: "a host's account and a send card", account: Account.key(ofHost: "devbox"), sends: 1,
        next: sendAMessage),
      NextStepShape(name: "no account", account: nil, next: sendAMessage),
    ])
    func theSummaryPromisesOnlyWhatLoginResumeDoes(_ shape: NextStepShape) throws {
      let sends = Array([TriageConversations.earlySend, sendPending()].prefix(shape.sends))
      let f = facts(sends + failedTurn(stopFailure(4, account: shape.account)))
      var input = LoginResumeInput(session: onAccount(otherFolder), facts: f, now: 1000)
      input.live = 1
      input.account = otherFolder

      let v = Attention.evaluate(session(), f, now: 1000)

      #expect(v.loginFailed)
      #expect(try #require(v.summary).hasSuffix(shape.next), "\(v.summary ?? "")")
      #expect(f.cards.count == shape.sends)
      #expect((LoginResume.blocker(input) == nil) == (shape.next == continues))
    }
  }

  @Suite struct Acknowledging {
    @Test func anAckDoesNotDropAnExpiredLoginOutOfNeedsYou() throws {
      let s = onAccount(failedFolder)
      var f = facts(failedTurn(stopFailure(4)))
      let v = Attention.evaluate(s, f, now: 5)
      try #require(v.state == .needsYou)

      f.apply(try ackEvent(6, v, f))

      #expect(shown(s, f, at: 7).state == .needsYou)
    }

    @Test func anAckOfTheLoginReasonStillShowsTheLoginReason() throws {
      let s = onAccount(failedFolder)
      var f = facts(failedTurn(stopFailure(4)))
      let v = Attention.evaluate(s, f, now: 5)

      f.apply(try ackEvent(6, v, f))

      #expect(shown(s, f, at: 7).reason.contains("expired"))
    }

    /// The pair of the test above: once a Stop clears the failure, an ack sets the item aside as before.
    @Test func anAckMovesTheReplyVerdictToWaitingOnceTheFailureClears() throws {
      let s = onAccount(failedFolder)
      var f = facts(
        failedTurn(stopFailure(4)) + [
          event("UserPromptSubmit", 5, ["prompt": "go on"]), event("Stop", 6, ["last_assistant_message": "Done."]),
        ])
      let v = Attention.evaluate(s, f, now: 7)
      try #require(v.state == .needsYou)

      f.apply(try ackEvent(8, v, f))

      #expect(shown(s, f, at: 9).state == .waiting)
    }

    @Test func anAckMovesARateLimitFailureToWaitingAsBefore() throws {
      let s = onAccount(failedFolder)
      var f = facts(failedTurn(stopFailure(4, error: "rate_limit", message: nil)))
      let v = Attention.evaluate(s, f, now: 5)
      try #require(v.state == .needsYou)

      f.apply(try ackEvent(6, v, f))

      #expect(shown(s, f, at: 7).state == .waiting)
    }
  }
}

extension LoginFailureTests {
  /// `LoginResume.blocker` decides on each tick whether sbd continues a session whose turn failed on an expired
  /// login. Nil means the tick continues it.
  @Suite struct Resume {
    /// A live, idle session whose turn failed on `failedFolder` and that now runs under `account`.
    private func input(
      _ f: SessionFacts = facts(failedTurn(stopFailure(4))), account: String = otherFolder, loginWorks: Bool = false
    ) -> LoginResumeInput {
      var input = LoginResumeInput(session: onAccount(account), facts: f, now: 100)
      input.live = 1
      input.account = account
      input.loginWorks = loginWorks
      return input
    }

    @Test func aSessionMovedToAnotherAccountIsContinued() {
      #expect(LoginResume.blocker(input()) == nil)
    }

    @Test func aSessionOnTheFailedAccountWhoseLoginStillFailsIsHeldBack() {
      #expect(LoginResume.blocker(input(account: failedFolder)) != nil)
    }

    @Test func aSessionOnTheFailedAccountWhoseLoginWorksAgainIsContinued() {
      #expect(LoginResume.blocker(input(account: failedFolder, loginWorks: true)) == nil)
    }

    /// The failure keeps the folder as sbd stamped it, and the tick reads the session's account again. A guard that
    /// compares the two strings as written would take the same account, written another way, for a move.
    @Test(arguments: [
      ("~/.claude-orchid", "\(NSHomeDirectory())/.claude-orchid"),
      ("~/.claude-orchid/", "~/.claude-orchid"),
      ("\(NSHomeDirectory())/.claude-orchid/", "~/.claude-orchid"),
      ("\(NSHomeDirectory())/.claude-orchid", "\(NSHomeDirectory())/.claude-orchid/"),
    ])
    func theSameAccountWrittenAnotherWayIsNotAMove(_ stamped: String, _ current: String) {
      let f = facts(failedTurn(stopFailure(4, account: stamped)))

      #expect(LoginResume.blocker(input(f, account: current)) != nil)
    }

    @Test func aSessionWithNoFailureIsHeldBack() {
      let f = facts(Array(failedTurn(stopFailure(4)).prefix(3)))

      #expect(LoginResume.blocker(input(f, loginWorks: true)) != nil)
    }

    @Test func aRateLimitFailureIsHeldBackAfterAMove() {
      let f = facts(failedTurn(stopFailure(4, error: "rate_limit", message: nil)))

      #expect(LoginResume.blocker(input(f, loginWorks: true)) != nil)
    }

    @Test func aSubagentLoginFailureIsHeldBack() {
      let f = facts(failedTurn(stopFailure(4, agent: "a1")))

      #expect(LoginResume.blocker(input(f, loginWorks: true)) != nil)
    }

    /// An event that an older sbd recorded names no account, so neither trigger can show that the login works.
    @Test func aFailureThatNamesNoAccountIsHeldBack() {
      let f = facts(failedTurn(stopFailure(4, account: nil)))

      #expect(LoginResume.blocker(input(f, loginWorks: true)) != nil)
    }

    @Test func aHostSessionsFailureIsHeldBack() {
      let f = facts(failedTurn(stopFailure(4, account: Account.key(ofHost: "mini"))))

      #expect(LoginResume.blocker(input(f, loginWorks: true)) != nil)
    }

    @Test func aFailureThatAPromptClearedIsHeldBack() {
      let f = facts(failedTurn(stopFailure(4)) + [event("UserPromptSubmit", 5, ["prompt": "go on"])])

      #expect(LoginResume.blocker(input(f, loginWorks: true)) != nil)
    }

    /// Ticks run between the continue and the UserPromptSubmit that clears the failure. One failure gets one
    /// continue.
    @Test func aFailureThatSbdAlreadyContinuedIsHeldBack() {
      let f = facts(
        failedTurn(stopFailure(4)) + [
          event(LoginResume.eventKind, 10, ["text": .string(LoginResume.message), "delivery": "pasted"])
        ])

      #expect(LoginResume.blocker(input(f, loginWorks: true)) != nil)
    }

    /// A send that threw delivered nothing, so the next tick tries again.
    @Test func aContinueWhoseSendFailedIsTriedAgain() {
      let f = facts(
        failedTurn(stopFailure(4)) + [
          event(LoginResume.eventKind, 10, ["text": .string(LoginResume.message), "error": "claude is gone"])
        ])

      #expect(LoginResume.blocker(input(f, loginWorks: true)) == nil)
    }

    @Test func aNewFailureAfterAContinueIsContinuedAgain() {
      let f = facts(
        failedTurn(stopFailure(4)) + [
          event(LoginResume.eventKind, 10, ["text": .string(LoginResume.message), "delivery": "pasted"]),
          event("UserPromptSubmit", 11, ["prompt": .string(LoginResume.message)]),
          stopFailure(12, account: otherFolder),
        ])

      #expect(LoginResume.blocker(input(f, account: failedFolder)) == nil)
    }

    /// An open prompt of the session, and whether it holds back the continue.
    struct OpenPrompt: CustomTestStringConvertible, Sendable {
      var name: String
      var cards: [Card] = []
      var permission = false
      var question = false
      var holds: Bool
      var testDescription: String { name }

      static let all =
        [
          OpenPrompt(name: "none", holds: false),
          OpenPrompt(name: "one send card", cards: [TriageConversations.card(.send)], holds: false),
          OpenPrompt(
            name: "two send cards", cards: [TriageConversations.card(.send), TriageConversations.card(.send)],
            holds: false),
          OpenPrompt(name: "an open permission", permission: true, holds: true),
          OpenPrompt(name: "an open question", question: true, holds: true),
        ]
        + [Card.Kind.permission, .question, .trust, .mcp, .script].flatMap { kind in
          [
            OpenPrompt(name: "a \(kind) card", cards: [TriageConversations.card(kind)], holds: true),
            OpenPrompt(
              name: "a \(kind) card and a send card",
              cards: [TriageConversations.card(.send), TriageConversations.card(kind)], holds: true),
          ]
        }
    }

    @Test(arguments: OpenPrompt.all, [true, false])
    func onlyAPromptThatBlocksHoldsBackTheContinue(_ prompt: OpenPrompt, _ resumable: Bool) {
      var f = facts(failedTurn(stopFailure(4, account: resumable ? failedFolder : Account.key(ofHost: "mini"))))
      f.cards = prompt.cards
      if prompt.permission { f.openPermission = ToolCall(tool: "Bash", summary: "ls", since: 5) }
      if prompt.question { f.openQuestion = ToolCall(tool: "AskUserQuestion", summary: "Which fruit?", since: 5) }

      let blocker = LoginResume.blocker(input(f))

      #expect(f.turnFailure?.resumable == resumable)
      #expect((blocker == nil) == (resumable && !prompt.holds), "\(blocker ?? "continues")")
      if resumable, prompt.holds { #expect(blocker == "an open card") }
    }

    @Test func aSessionMarkedDoneIsHeldBack() {
      var i = input()
      i.session.done = true

      #expect(LoginResume.blocker(i) != nil)
    }

    @Test func aSessionWithAMessageOnItsWayIsHeldBack() {
      var i = input()
      i.busy = true

      #expect(LoginResume.blocker(i) != nil)
    }

    @Test func aStoppedClaudeWithTheLiveCapFullIsHeldBack() {
      var i = input()
      i.process = .stopped
      i.live = 12
      i.liveCap = 12

      #expect(LoginResume.blocker(i) == "the live cap of 12 is full")
    }

    @Test func aStoppedClaudeGoesWithNoLiveCap() {
      var i = input()
      i.process = .stopped
      i.live = 500
      i.liveCap = nil

      #expect(LoginResume.blocker(i) == nil)
    }

    /// A login that still fails after a continue fails the next turn too. The hourly cap ends that loop.
    @Test func continuesPastTheHourlyCapAreHeldBack() {
      var events = failedTurn(stopFailure(4))
      for n in 0..<Int64(LoginResume.perHour) {
        let t = 10 + n * 3
        events += [
          event(LoginResume.eventKind, t, ["text": .string(LoginResume.message), "delivery": "pasted"]),
          event("UserPromptSubmit", t + 1, ["prompt": .string(LoginResume.message)]),
          stopFailure(t + 2, account: failedFolder),
        ]
      }
      var i = input(facts(events), account: failedFolder, loginWorks: true)
      i.now = 100

      #expect(LoginResume.blocker(i)?.contains("in the last hour") == true)
    }

    @Test func aHostKeyNamesTheHost() {
      #expect(TurnFailure.accountName("mini:~/.claude") == "mini")
      #expect(TurnFailure.sameAccount("mini:~/.claude", "mini:~/.claude"))
      #expect(!TurnFailure.sameAccount("mini:~/.claude", "studio:~/.claude"))
    }

    @Test func theMessageSaysThePreviousTurnFailedOnAnExpiredLogin() {
      #expect(LoginResume.message.lowercased().contains("login"))
    }

    @Test func theMessageAsksClaudeToContinueWhereItLeftOff() {
      #expect(LoginResume.message.lowercased().contains("continue where you left off"))
    }
  }
}
