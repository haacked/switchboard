import Foundation
import Testing

@testable import SwitchboardCore

private let mergeCondition = Wait(id: "w9", kind: .merge, pr: Wait.PullRequest(number: 123), created: 0)
private let sessionCondition = Wait(
  id: "w9", kind: .session, session: Wait.SessionTarget(id: "k3x9p", name: "flag-cache"), state: .done, created: 0)
private let nineAM = epochMs(2026, 11, 15, 9, 0, zone: .current)
private let dateCondition = Wait(id: "w9", kind: .date, until: nineAM, created: 0)

/// The suites nest under one name, so `--filter PauseCoreTests` runs them all.
@Suite struct PauseCoreTests {}

extension PauseCoreTests {
  @Suite struct ByText {
    @Test(arguments: [nil, managerPauser, flagsChatPauser, workPauser] as [Pause.Pauser?])
    func theUserIsYouWhateverTheSession(_ from: Pause.Pauser?) {
      #expect(pauseOf(by: .you, from: from).byText == "you")
    }

    @Test func claudeInTheManagerIsManager() {
      #expect(pauseOf(by: .claude, from: managerPauser).byText == "Manager")
    }

    @Test func claudeInAGroupChatIsThatGroupsChat() {
      #expect(pauseOf(by: .claude, from: flagsChatPauser).byText == "the Flags chat")
    }

    /// A conversation with its own name reads as `Triage.inboxName` names it.
    @Test func claudeInAGroupChatWithItsOwnNameIsTheGroupsChatAndThatName() {
      let billing = Pause.Pauser(id: "c2", name: "Flags", kind: .chat, conversation: "Billing")

      #expect(pauseOf(by: .claude, from: billing).byText == "the Flags chat: Billing")
    }

    /// A pause that an sbd from before several conversations per group stored has no `conversation` key.
    @Test func aStoredChatPauserWithNoConversationIsTheGroupsChat() throws {
      let stored: JSON = ["by": "claude", "from": ["id": "c1", "name": "Flags", "kind": "chat"], "since": 42]

      let pause = try JSONCoding.convert(stored, to: Pause.self)

      #expect(pause.from?.conversation == nil)
      #expect(pause.byText == "the Flags chat")
    }

    @Test func claudeInAWorkSessionIsThatSessionsName() {
      #expect(pauseOf(by: .claude, from: workPauser).byText == "flag-cache")
    }

    @Test func claudeWithNoSessionIsClaude() {
      #expect(pauseOf(by: .claude, from: nil).byText == "Claude")
    }
  }
}

extension PauseCoreTests {
  @Suite struct Line {
    @Test func withoutAReasonOrAConditionNamesWhoPaused() {
      #expect(pauseOf().line == "Paused by you")
    }

    @Test func aReasonFollowsAColon() {
      #expect(
        pauseOf(by: .claude, from: managerPauser, reason: "free CPU for flags").line
          == "Paused by Manager: free CPU for flags")
    }

    @Test(arguments: [
      (mergeCondition, "#123 merges"), (sessionCondition, "flag-cache reaches Done"),
      (dateCondition, "at 2026-11-15 09:00"),
    ])
    func aConditionSaysWhenItResumes(_ until: Wait, _ phrase: String) {
      #expect(pauseOf(until: until).line == "Paused by you; resumes when \(phrase)")
    }

    @Test func aReasonComesBeforeTheCondition() {
      #expect(
        pauseOf(reason: "wait for the fix", until: mergeCondition).line
          == "Paused by you: wait for the fix; resumes when #123 merges")
    }

    @Test func aSessionConditionNamesTheStateItWaitsFor() {
      var until = sessionCondition
      until.state = .readyToMerge

      #expect(pauseOf(until: until).line == "Paused by you; resumes when flag-cache reaches Ready to merge")
    }
  }
}

extension PauseCoreTests {
  @Suite struct ResumeText {
    @Test func theOverrideIsSentVerbatim() {
      let p = pauseOf(reason: "free CPU", message: "stored")

      #expect(p.resumeText(outcome: "#123 merged", override: "  go on\n") == "  go on\n")
    }

    @Test func theStoredMessageIsSentVerbatimWithoutAnOverride() {
      let p = pauseOf(reason: "free CPU", message: "Rebase on main, then continue.")

      #expect(p.resumeText(outcome: "#123 merged", override: nil) == "Rebase on main, then continue.")
    }

    @Test func theDefaultNamesWhoPaused() {
      #expect(
        pauseOf().resumeText(outcome: nil, override: nil)
          == "Switchboard: You were paused by you. Continue where you left off.")
    }

    @Test func theDefaultAddsTheReasonInParentheses() {
      let p = pauseOf(by: .claude, from: managerPauser, reason: "free CPU for flags")

      #expect(
        p.resumeText(outcome: nil, override: nil)
          == "Switchboard: You were paused by Manager (free CPU for flags). Continue where you left off.")
    }

    @Test func theDefaultSaysWhyItResumes() {
      let p = pauseOf(until: mergeCondition)

      #expect(
        p.resumeText(outcome: "#123 merged", override: nil)
          == "Switchboard: You were paused by you. You resume because #123 merged. Continue where you left off.")
    }

    @Test func theDefaultHasTheReasonAndTheOutcome() {
      let p = pauseOf(by: .claude, from: workPauser, reason: "wait for the fix", until: mergeCondition)

      #expect(
        p.resumeText(outcome: "#123 merged", override: nil)
          == "Switchboard: You were paused by flag-cache (wait for the fix). You resume because #123 merged. "
          + "Continue where you left off.")
    }
  }
}

extension PauseCoreTests {
  @Suite struct Blocker {
    @Test func aSessionThatIsNotPausedHasNone() {
      #expect(Pause.blocker(session()) == nil)
    }

    @Test(arguments: [
      (pauseOf(), "paused by you"), (pauseOf(by: .claude, from: managerPauser), "paused by Manager"),
      (pauseOf(by: .claude, from: flagsChatPauser), "paused by the Flags chat"),
      (pauseOf(by: .claude, from: workPauser), "paused by flag-cache"), (pauseOf(by: .claude), "paused by Claude"),
    ])
    func aPausedSessionNamesWhoPausedIt(_ pause: Pause, _ text: String) {
      #expect(Pause.blocker(pausedSession(pause)) == text)
    }

    @Test func aPausedSessionMarkedDoneStillHasOne() {
      #expect(Pause.blocker(pausedSession(done: true)) == "paused by you")
    }
  }
}

extension PauseCoreTests {
  @Suite struct Storage {
    @Test func aSessionThatAnOlderSbdStoredDecodesWithNoPause() throws {
      var stored = try #require(try JSON(encoding: session()).object)
      stored["pause"] = nil

      let decoded = try JSONCoding.convert(JSON.object(stored), to: Session.self)

      #expect(decoded.pause == nil)
    }

    @Test(arguments: [
      pauseOf(),
      pauseOf(by: .claude, from: flagsChatPauser, reason: "free CPU", since: 42, until: mergeCondition, message: "go"),
      pauseOf(by: .claude, from: workPauser, until: sessionCondition),
      pauseOf(by: .claude, until: dateCondition),
      pauseOf(reason: "waiting on the deploy", remindAt: reminderAt, remindAfter: 5 * reminderDayMs),
      pauseOf(by: .claude, from: managerPauser, until: mergeCondition, remindAt: reminderAt),
    ])
    func aPausedSessionRoundTrips(_ pause: Pause) throws {
      let s = pausedSession(pause)

      let decoded = try JSONCoding.decode(Session.self, from: try JSONCoding.encode(s))

      #expect(decoded == s)
      #expect(decoded.pause == pause)
    }

    @Test func aSessionThatIsNotPausedEncodesNoPauseKey() throws {
      #expect(try JSON(encoding: session())["pause"] == nil)
    }

    /// A pause that an sbd from before reminders stored has no `remindAt` or `remindAfter` key.
    @Test func aStoredPauseWithoutReminderKeysHasNoReminder() throws {
      let stored: JSON = ["by": "you", "reason": "free CPU", "since": 42]

      let pause = try JSONCoding.convert(stored, to: Pause.self)

      #expect(pause.remindAt == nil)
      #expect(pause.remindAfter == nil)
      #expect(pause.reason == "free CPU")
    }

    @Test func aPauseWithoutAReminderEncodesNoReminderKeys() throws {
      let json = try JSON(encoding: pauseOf(reason: "free CPU"))

      #expect(json["remindAt"] == nil)
      #expect(json["remindAfter"] == nil)
    }

    @Test func aReminderEncodesUnderItsWireNamesInMilliseconds() throws {
      let json = try JSON(encoding: pauseOf(remindAt: reminderAt, remindAfter: 5 * reminderDayMs))

      #expect(json["remindAt"]?.int == Int(reminderAt))
      #expect(json["remindAfter"]?.int == Int(5 * reminderDayMs))
    }

    @Test func aPauseEncodesWhoPausedByTheirWireNames() throws {
      let json = try JSON(encoding: pauseOf(by: .claude, from: flagsChatPauser))

      #expect(json["by"] == "claude")
      #expect(json["from"]?["id"] == "c1")
      #expect(json["from"]?["name"] == "Flags")
      #expect(json["from"]?["kind"] == "chat")
    }
  }
}

extension PauseCoreTests {
  /// A pause that the session asked for. A pause doesn't know its own session, so `itself` says so.
  @Suite struct Itself {
    static func ownPause(reason: String? = nil, until: Wait? = nil, message: String? = nil) -> Pause {
      var pause = pauseOf(by: .claude, from: workPauser, reason: reason, until: until, message: message)
      pause.itself = true
      return pause
    }

    @Test func theTextsNameItselfAndNotTheSession() {
      let pause = Self.ownPause(reason: "wait for the fix", until: mergeCondition)

      #expect(pause.byText == "itself")
      #expect(pause.line == "Paused by itself: wait for the fix; resumes when #123 merges")
      #expect(Pause.blocker(pausedSession(pause)) == "paused by itself")
    }

    @Test func theDefaultResumeTextSaysYouPausedYourself() {
      let bare = Self.ownPause().resumeText(outcome: nil, override: nil)
      let full = Self.ownPause(reason: "wait for the fix", until: mergeCondition)
        .resumeText(outcome: "#123 merged", override: nil)

      #expect(bare == "Switchboard: You paused yourself. Continue where you left off.")
      #expect(
        full
          == "Switchboard: You paused yourself (wait for the fix). You resume because #123 merged. "
          + "Continue where you left off.")
    }

    @Test func itsOwnMessageAndTheOverrideStillWin() {
      let pause = Self.ownPause(message: "Rebase on main.")

      #expect(pause.resumeText(outcome: "#123 merged", override: nil) == "Rebase on main.")
      #expect(pause.resumeText(outcome: "#123 merged", override: "go on") == "go on")
    }

    @Test func aSessionWithItsOwnPauseRoundTrips() throws {
      let s = pausedSession(Self.ownPause(reason: "wait for the fix", until: mergeCondition))

      #expect(try JSONCoding.decode(Session.self, from: try JSONCoding.encode(s)) == s)
    }

    @Test func aPauseBySomeoneElseHasNoItself() throws {
      #expect(try JSON(encoding: pauseOf(by: .claude, from: workPauser))["itself"] == nil)
      let stored: JSON = ["by": "claude", "since": 42]
      #expect(try JSONCoding.convert(stored, to: Pause.self).itself == nil)
    }
  }
}

/// The time that the `parseUntil` tests read their conditions at.
private let parseNow = epochMs(2026, 11, 14, 12, 0, zone: .current)
private let hourMs: Int64 = 3_600_000

extension PauseCoreTests {
  @Suite struct ParseUntil {
    /// The condition that a pause of `waiter` builds from the text. A session ref finds a session whose id and name
    /// are the ref, so every refusal comes from the parser or from `makeWait`, never from the lookup.
    func condition(_ text: String, waiter: String = "s1") throws -> Wait {
      try Pause.parseUntil(text, now: parseNow).makeWait(id: "w1", waiter: waiter, now: parseNow) { ref in
        Wait.SessionTarget(id: ref, name: ref)
      }
    }

    @Test(arguments: [("2h", 2 * hourMs), ("30m", 30 * 60_000), ("1d", 24 * hourMs)] as [(String, Int64)])
    func aDurationIsADateThatLongFromNow(_ text: String, _ ms: Int64) throws {
      let wait = try condition(text)

      #expect(wait.kind == .date)
      #expect(wait.until == parseNow + ms)
    }

    @Test(arguments: [
      ("2026-11-15 09:00", epochMs(2026, 11, 15, 9, 0, zone: .current)),
      ("2026-11-15T09:00", epochMs(2026, 11, 15, 9, 0, zone: .current)),
      ("2026-11-15T09:00:00Z", epochMs(2026, 11, 15, 9, 0, zone: .gmt)),
      ("2026-11-15", epochMs(2026, 11, 15, zone: .current)),
    ])
    func aTimeIsADate(_ text: String, _ at: Int64) throws {
      let wait = try condition(text)

      #expect(wait.kind == .date)
      #expect(wait.until == at)
    }

    @Test(arguments: [
      ("#123", Wait.PullRequest(number: 123)), ("pr:123", Wait.PullRequest(number: 123)),
      ("pr:#123", Wait.PullRequest(number: 123)),
      ("owner/name#123", Wait.PullRequest(repository: "owner/name", number: 123)),
      ("pr:owner/name#123", Wait.PullRequest(repository: "owner/name", number: 123)),
      ("https://github.com/owner/name/pull/123", Wait.PullRequest(repository: "owner/name", number: 123)),
      ("https://github.com/owner/name/pull/123/files", Wait.PullRequest(repository: "owner/name", number: 123)),
    ])
    func aPRIsAMergeCondition(_ text: String, _ pr: Wait.PullRequest) throws {
      let wait = try condition(text)

      #expect(wait.kind == .merge)
      #expect(wait.pr == pr)
    }

    /// A PR without a repository means the paused session's repository, so the condition keeps the repository nil
    /// rather than leaving out the PR, which would mean the session's own PR.
    @Test func aPRWithoutARepositoryKeepsItsNumber() throws {
      let wait = try condition("#123")

      #expect(wait.pr?.repository == nil)
      #expect(wait.pr?.number == 123)
    }

    @Test func aSessionWaitsForDoneByDefault() throws {
      var looked: [String] = []

      let wait = try Pause.parseUntil("session:fix-cache", now: parseNow).makeWait(
        id: "w1", waiter: "s1", now: parseNow
      ) { ref in
        looked.append(ref)
        return Wait.SessionTarget(id: "k3x9p", name: "fix-cache")
      }

      #expect(looked == ["fix-cache"])
      #expect(wait.kind == .session)
      #expect(wait.session == Wait.SessionTarget(id: "k3x9p", name: "fix-cache"))
      #expect(wait.state == .done)
    }

    @Test(arguments: [
      ("session:fix-cache=needs_you", AttentionState.needsYou), ("session:fix-cache=ready_to_merge", .readyToMerge),
      ("session:fix-cache=done", .done),
    ])
    func aSessionWithAStateWaitsForThatState(_ text: String, _ state: AttentionState) throws {
      let wait = try condition(text)

      #expect(wait.kind == .session)
      #expect(wait.session?.name == "fix-cache")
      #expect(wait.state == state)
    }

    @Test func aBareNumberIsRefusedWithBothReadings() {
      do {
        _ = try condition("30")
        Issue.record("30 was accepted")
      } catch {
        #expect("\(error)".contains("#30"), "\(error)")
        #expect("\(error)".contains("30m"), "\(error)")
      }
    }

    @Test(arguments: [
      "soon", "", "  ", "session:", "session:=done", "session:x=bogus", "pr:abc", "pr:",
      "#", "#abc", "#0", "owner/name#abc", "https://example.com/owner/name/pull/123", "2026-11-14 09:00",
      "2026-11-14 12:00", "2026-11-13T09:00:00Z", "ci:123", "manual",
    ])
    func refusesWhatItCantUse(_ text: String) {
      #expect(throws: (any Error).self, "\(text) was accepted") { try condition(text) }
    }

    /// `makeWait` refuses a session that waits on itself, so the pause can't wait for the session that it pauses.
    @Test func aSessionConditionOnTheSessionItselfIsRefused() {
      #expect(throws: (any Error).self) { try condition("session:s1", waiter: "s1") }
    }

    @Test(arguments: [
      ("#123", "#123 merges"), ("owner/name#123", "owner/name#123 merges"),
      ("session:fix-cache", "fix-cache reaches Done"), ("session:fix-cache=needs_you", "fix-cache reaches Needs you"),
      ("2026-11-15 09:00", "at 2026-11-15 09:00"),
    ])
    func theLineSaysWhenTheParsedConditionResumes(_ text: String, _ phrase: String) throws {
      let pause = pauseOf(until: try condition(text))

      #expect(pause.line == "Paused by you; resumes when \(phrase)")
    }
  }
}

extension PauseCoreTests {
  /// `Pause.due(now:)` is the one rule for "the pause needs you", which the verdict and the Board card share.
  @Suite struct Due {
    @Test(arguments: [0, 1, reminderDayMs, 365 * reminderDayMs] as [Int64])
    func aPauseWithoutAReminderIsNeverDue(_ after: Int64) {
      #expect(pauseOf(reason: "free CPU").due(now: reminderAt + after) == nil)
    }

    @Test func aReminderIsNotDueBeforeItsTime() {
      #expect(pauseOf(remindAt: reminderAt, remindAfter: 5 * reminderDayMs).due(now: reminderAt - 1) == nil)
    }

    @Test(arguments: [0, 1, reminderDayMs, 30 * reminderDayMs] as [Int64])
    func aReminderIsDueFromItsTimeOn(_ after: Int64) {
      #expect(pauseOf(remindAt: reminderAt, remindAfter: 5 * reminderDayMs).due(now: reminderAt + after) == .reminder)
    }

    /// A reminder without the interval, as `--remind-again` with a time can leave it, is due all the same.
    @Test func aReminderWithoutAnIntervalIsDueAtItsTime() {
      #expect(pauseOf(remindAt: reminderAt).due(now: reminderAt) == .reminder)
    }

    @Test func aReminderWithAConditionIsDueAtItsTime() {
      #expect(pauseOf(until: mergeCondition, remindAt: reminderAt).due(now: reminderAt) == .reminder)
    }
  }
}

extension PauseCoreTests {
  /// The Waiting line of a pause with a reminder says when the reminder comes.
  @Suite struct ReminderLine {
    @Test func aReminderFollowsTheReason() {
      let pause = pauseOf(reason: "waiting on the deploy", remindAt: reminderAt, remindAfter: 5 * reminderDayMs)

      #expect(pause.line == "Paused by you: waiting on the deploy; reminds you at 2026-12-06 09:00")
    }

    @Test func aReminderWithoutAReasonFollowsWhoPaused() {
      #expect(pauseOf(remindAt: reminderAt).line == "Paused by you; reminds you at 2026-12-06 09:00")
    }

    @Test func aReminderComesAfterTheCondition() {
      let pause = pauseOf(reason: "wait for the fix", until: mergeCondition, remindAt: reminderAt)

      #expect(
        pause.line == "Paused by you: wait for the fix; resumes when #123 merges; reminds you at 2026-12-06 09:00")
    }

    @Test func aPauseWithoutAReminderKeepsItsLine() {
      #expect(
        pauseOf(reason: "free CPU", until: mergeCondition).line == "Paused by you: free CPU; resumes when #123 merges")
    }
  }
}

/// A pause condition on the fixture's Slack thread, as `parseUntil` builds it from the thread's link.
private let slackCondition: Wait = {
  var wait = Wait(id: "w9", kind: .reply, created: 0)
  wait.url = LinkFixtures.slackRoot
  return wait
}()

private let slackReason = "waiting on Slack"

/// The answer of D3 of the plan under its wire keys.
private func answerJSON(name: String = "Other", judged: Bool = true, note: String? = nil) -> JSON {
  var o: [String: JSON] = [
    "ts": .string(LinkFixtures.replyTs), "user": "U0OTHER", "name": .string(name),
    "link": .string(LinkFixtures.slackReply),
    "judged": .bool(judged),
  ]
  if let note { o["note"] = .string(note) }
  return .object(o)
}

/// The pause with the answer, decoded from the answer's wire keys. The tests build the answer this way, so they
/// name no initializer argument for it.
private func answered(_ pause: Pause, _ answer: JSON = answerJSON()) throws -> Pause {
  var o = try #require(try JSON(encoding: pause).object)
  o["answer"] = answer
  return try JSONCoding.convert(JSON.object(o), to: Pause.self)
}

/// The answer line of D5 for the fixture's answer by `name`.
private func answerLine(name: String = "Other", pausedBy: String = "paused by you: \(slackReason)") -> String {
  "\(name) answered in Slack: \(LinkFixtures.slackReply) (\(pausedBy))"
}

extension PauseCoreTests {
  /// D1 of the plan: a Slack message link is a `reply` condition, and `parseUntil` refuses any other https link
  /// that isn't a PR.
  @Suite struct ParseUntilSlack {
    func condition(_ text: String) throws -> Wait {
      try Pause.parseUntil(text, now: parseNow).makeWait(id: "w1", waiter: "s1", now: parseNow) { ref in
        Wait.SessionTarget(id: ref, name: ref)
      }
    }

    @Test func aSlackThreadLinkIsAReplyCondition() throws {
      let wait = try condition(LinkFixtures.slackRoot)

      #expect(wait.kind == .reply)
      #expect(wait.url == LinkFixtures.slackRoot)
      #expect(wait.replyThread?.key == LinkFixtures.slackRootKey)
    }

    /// A reply's `thread_ts` names the thread, so the condition reads the root's thread.
    @Test func aSlackReplyLinkIsAReplyConditionOnItsRootsThread() throws {
      let wait = try condition(LinkFixtures.slackReply)

      #expect(wait.kind == .reply)
      #expect(wait.replyThread?.thread == LinkFixtures.rootTs)
      #expect(wait.replyThread?.key == LinkFixtures.slackRootKey)
    }

    @Test func aSlackConditionIsNotAPR() throws {
      #expect(try condition(LinkFixtures.slackRoot).pr == nil)
    }

    @Test(arguments: [
      "https://example.slack.com/archives/C0EXAMPLE01", "https://example.slack.com/archives/",
      "https://example.slack.com/",
    ])
    func aSlackLinkWithoutAMessageIsRefused(_ text: String) {
      #expect(throws: (any Error).self, "\(text) was accepted") { try condition(text) }
    }

    @Test(arguments: ["https://example.com/x", LinkFixtures.linear, LinkFixtures.google])
    func aLinkThatIsNeitherAPRNorASlackThreadIsRefused(_ text: String) {
      #expect(throws: (any Error).self, "\(text) was accepted") { try condition(text) }
    }

    /// The refusal lists the forms, which include a Slack thread link.
    @Test func theRefusalOfAnotherLinkNamesTheSlackForm() {
      do {
        _ = try condition("https://example.com/x")
        Issue.record("https://example.com/x was accepted")
      } catch {
        #expect("\(error)".contains("Slack"), "\(error)")
      }
    }

    @Test func aPRLinkIsStillAMergeCondition() throws {
      let wait = try condition(LinkFixtures.githubPR)

      #expect(wait.kind == .merge)
      #expect(wait.pr == Wait.PullRequest(repository: "example/widgets", number: 42))
    }
  }
}

extension PauseCoreTests {
  /// D5 of the plan: the Waiting line of a Slack condition says that it waits for an answer, not that it resumes.
  @Suite struct SlackConditionLine {
    @Test func theLineSaysItWaitsForAnAnswerInTheThread() {
      let pause = pauseOf(reason: slackReason, until: slackCondition)

      #expect(pause.line == "Paused by you: waiting on Slack; waits for an answer in Slack thread in C0EXAMPLE01")
    }

    @Test func aReminderFollowsTheSlackCondition() {
      let pause = pauseOf(
        reason: slackReason, until: slackCondition, remindAt: reminderAt, remindAfter: 5 * reminderDayMs)

      #expect(
        pause.line
          == "Paused by you: waiting on Slack; waits for an answer in Slack thread in C0EXAMPLE01; reminds you at "
          + "2026-12-06 09:00")
    }

    @Test func aDueReminderOfASlackConditionSaysNoAnswerCame() {
      let pause = pauseOf(
        reason: slackReason, until: slackCondition, remindAt: reminderAt, remindAfter: 5 * reminderDayMs)

      #expect(
        pause.line(now: reminderAt)
          == "Reminder: no answer after 5d: paused by you: waiting on Slack; waits for an answer in Slack thread in "
          + "C0EXAMPLE01")
    }

    @Test func aDueReminderWithoutASlackConditionKeepsItsLine() {
      let pause = pauseOf(reason: "waiting on the deploy", remindAt: reminderAt, remindAfter: 5 * reminderDayMs)

      #expect(pause.line(now: reminderAt) == "Reminder: still paused after 5d: paused by you: waiting on the deploy")
    }
  }
}

extension PauseCoreTests {
  /// D3, D4, D5, and D15 of the plan: an answer that sbd found in the thread makes the pause due, and outranks a
  /// reminder. The session stays paused.
  @Suite struct Answer {
    /// `PauseDue` has a case for the reminder and one for the answer, so a due pause that isn't the reminder is the
    /// answer.
    static func isAnswer(_ due: PauseDue?) -> Bool { due != nil && due != .reminder }

    @Test func anAnswerMakesThePauseDue() throws {
      let pause = try answered(pauseOf(reason: slackReason, until: slackCondition))

      #expect(Self.isAnswer(pause.due(now: 0)), "\(String(describing: pause.due(now: 0)))")
    }

    @Test func anAnswerOutranksADueReminder() throws {
      let pause = try answered(
        pauseOf(reason: slackReason, until: slackCondition, remindAt: reminderAt, remindAfter: 5 * reminderDayMs))

      #expect(Self.isAnswer(pause.due(now: reminderAt + 1)), "\(String(describing: pause.due(now: reminderAt + 1)))")
    }

    @Test func aSlackConditionWithoutAnAnswerOrAReminderIsNotDue() {
      #expect(pauseOf(reason: slackReason, until: slackCondition).due(now: reminderAt) == nil)
    }

    @Test func theLineNamesWhoAnsweredAndTheAnswersLink() throws {
      let pause = try answered(pauseOf(reason: slackReason, until: slackCondition))

      #expect(pause.line(now: 0) == answerLine())
    }

    @Test func theAnswerLineOutranksTheReminderLine() throws {
      let pause = try answered(
        pauseOf(reason: slackReason, until: slackCondition, remindAt: reminderAt, remindAfter: 5 * reminderDayMs))

      #expect(pause.line(now: reminderAt + 1) == answerLine())
    }

    @Test func theAnswerLineOfAPauseWithoutAReasonNamesWhoPaused() throws {
      let pause = try answered(pauseOf(until: slackCondition))

      #expect(pause.line(now: 0) == answerLine(pausedBy: "paused by you"))
    }

    /// Slack users pick their names, so the line clips a long one as `SlackThreadStatus` does.
    @Test func aLongNameIsClippedToEightyCharacters() throws {
      let pause = try answered(
        pauseOf(reason: slackReason, until: slackCondition), answerJSON(name: String(repeating: "n", count: 200)))

      let line = pause.line(now: 0)

      // The 80 characters end with an ellipsis.
      #expect(line.contains(String(repeating: "n", count: 79) + "…"), "\(line)")
      #expect(!line.contains(String(repeating: "n", count: 80)), "\(line)")
    }

    @Test func theVerdictNeedsYouWithTheAnswerLine() throws {
      let pause = try answered(pauseOf(reason: slackReason, until: slackCondition))

      let v = Attention.evaluate(pausedSession(pause), facts([]), now: 10)

      #expect(v.state == .needsYou)
      #expect(v.reason == answerLine())
      #expect(Self.isAnswer(v.pauseDue), "\(String(describing: v.pauseDue))")
    }

    @Test func theAnswerVerdictIsAnInfoRuleVerdict() throws {
      let pause = try answered(pauseOf(reason: slackReason, until: slackCondition))

      let v = Attention.evaluate(pausedSession(pause), facts([]), now: 10)

      try #require(v.state == .needsYou, "\(v.state): \(v.reason)")
      #expect(v.kind == .info)
      #expect(v.source == .rule)
    }

    @Test func theAnswerVerdictOutranksADueReminder() throws {
      let pause = try answered(
        pauseOf(reason: slackReason, until: slackCondition, remindAt: reminderAt, remindAfter: 5 * reminderDayMs))

      let v = Attention.evaluate(pausedSession(pause), facts([]), now: reminderAt + reminderDayMs)

      #expect(v.reason == answerLine())
      #expect(Self.isAnswer(v.pauseDue), "\(String(describing: v.pauseDue))")
    }

    /// `Verdict ==` compares the reason, so the answer's reason must not change as time passes.
    @Test(arguments: [1, reminderDayMs, 30 * reminderDayMs] as [Int64])
    func theAnswerReasonStaysTheSameAsTimePasses(_ later: Int64) throws {
      let pause = try answered(pauseOf(reason: slackReason, until: slackCondition))

      let first = Attention.evaluate(pausedSession(pause), facts([]), now: 10)
      let afterIt = Attention.evaluate(pausedSession(pause), facts([]), now: 10 + later)

      try #require(first.state == .needsYou, "\(first.state): \(first.reason)")
      #expect(afterIt == first)
    }

    @Test func doneOutranksAnAnswer() throws {
      let pause = try answered(pauseOf(reason: slackReason, until: slackCondition))
      try #require(Self.isAnswer(pause.due(now: 10)), "the answer did not decode")
      var s = pausedSession(pause)
      s.done = true

      let v = Attention.evaluate(s, facts([]), now: 10)

      #expect(v.state == .done)
      #expect(v.pauseDue == nil)
    }

    /// D15 of the plan: the default resume message says that the session resumes because of the answer.
    @Test func theDefaultResumeTextNamesTheAnswer() throws {
      let pause = try answered(pauseOf(until: slackCondition))

      let text = pause.resumeText(outcome: nil, override: nil)

      #expect(text.contains("You resume because Other answered in Slack: \(LinkFixtures.slackReply)"), "\(text)")
      #expect(text.hasPrefix("Switchboard: You were paused by you"), "\(text)")
    }

    @Test func anOverrideStillWinsOverTheAnswer() throws {
      let pause = try answered(pauseOf(until: slackCondition))
      try #require(Self.isAnswer(pause.due(now: 10)), "the answer did not decode")

      #expect(pause.resumeText(outcome: nil, override: "go on") == "go on")
    }

    @Test func theStoredMessageStillWinsOverTheAnswer() throws {
      let pause = try answered(pauseOf(until: slackCondition, message: "Read the thread, then continue."))
      try #require(Self.isAnswer(pause.due(now: 10)), "the answer did not decode")

      #expect(pause.resumeText(outcome: nil, override: nil) == "Read the thread, then continue.")
    }
  }
}

extension PauseCoreTests {
  /// D3 of the plan: sbd stores the answer on the session row under its wire keys. An older row has none.
  @Suite struct AnswerStorage {
    @Test func anAnswerRoundTripsUnderItsWireKeys() throws {
      let pause = try answered(pauseOf(reason: slackReason, until: slackCondition))

      #expect(try JSON(encoding: pause)["answer"] == answerJSON())
    }

    @Test func anAnswerWithANoteRoundTrips() throws {
      let answer = answerJSON(judged: false, note: "the judge timed out")
      let pause = try answered(pauseOf(until: slackCondition), answer)

      #expect(try JSON(encoding: pause)["answer"] == answer)
    }

    @Test func anAnsweredPauseRoundTripsOnTheSession() throws {
      let s = pausedSession(try answered(pauseOf(reason: slackReason, until: slackCondition)))

      let decoded = try JSONCoding.decode(Session.self, from: try JSONCoding.encode(s))

      #expect(decoded == s)
      #expect(try JSON(encoding: decoded)["pause"]?["answer"] == answerJSON())
    }

    @Test func aPauseWithoutAnAnswerEncodesNoAnswerKey() throws {
      #expect(try JSON(encoding: pauseOf(reason: slackReason, until: slackCondition))["answer"] == nil)
    }

    @Test func aStoredPauseWithoutAnAnswerKeyHasNoAnswer() throws {
      let stored: JSON = ["by": "you", "reason": "free CPU", "since": 42]

      let pause = try JSONCoding.convert(stored, to: Pause.self)

      #expect(pause.due(now: 42) == nil)
      #expect(try JSON(encoding: pause)["answer"] == nil)
    }

    @Test func aSlackConditionRoundTripsAsAReplyWait() throws {
      let s = pausedSession(pauseOf(reason: slackReason, until: slackCondition))

      let decoded = try JSONCoding.decode(Session.self, from: try JSONCoding.encode(s))

      #expect(decoded.pause?.until?.kind == .reply)
      #expect(decoded.pause?.until?.url == LinkFixtures.slackRoot)
    }
  }
}

extension PauseCoreTests {
  /// D11 of the plan: after 3 failed judgments sbd surfaces the reply without a judgment, and the line says so.
  @Suite struct UnjudgedAnswer {
    static let unjudged = answerJSON(judged: false, note: "the judge timed out")

    @Test func theLineSaysThatSbdCouldNotCheckTheReply() throws {
      let pause = try answered(pauseOf(reason: slackReason, until: slackCondition), Self.unjudged)

      let line = pause.line(now: 0)

      #expect(
        line.hasPrefix(
          "Other replied in Slack, and sbd couldn't check whether it answers: "
            + LinkFixtures.slackReply),
        "\(line)")
    }

    /// sbd copies the line into events, digests, and the resume message, and a host can read those.
    @Test(arguments: [(true, "the reply agrees"), (false, "claude failed: SECRET")])
    func theNoteStaysOutOfTheLineAndTheResumeText(_ judged: Bool, _ note: String) throws {
      let pause = try answered(
        pauseOf(reason: slackReason, until: slackCondition), answerJSON(judged: judged, note: note))
      let action = judged ? "answered in Slack" : "replied in Slack, and sbd couldn't check whether it answers"
      let said = "Other \(action): \(LinkFixtures.slackReply)"

      let line = pause.line(now: 0)
      let resume = pause.resumeText(outcome: nil, override: nil)

      #expect(line.hasPrefix(said), "\(line)")
      #expect(!line.contains(note), "\(line)")
      #expect(resume.contains("You resume because \(said)"), "\(resume)")
      #expect(!resume.contains(note), "\(resume)")
    }

    @Test func anUnjudgedAnswerMakesThePauseDue() throws {
      let pause = try answered(pauseOf(reason: slackReason, until: slackCondition), Self.unjudged)

      #expect(Answer.isAnswer(pause.due(now: 0)), "\(String(describing: pause.due(now: 0)))")
    }

    @Test func theVerdictNeedsYouWithTheUnjudgedLine() throws {
      let pause = try answered(pauseOf(reason: slackReason, until: slackCondition), Self.unjudged)

      let v = Attention.evaluate(pausedSession(pause), facts([]), now: 10)

      #expect(v.state == .needsYou)
      #expect(v.reason == pause.line(now: 10))
    }

    /// A judged answer keeps the judge's reason. The line of D5 doesn't show it.
    @Test func aJudgedAnswersNoteKeepsTheAnswerLine() throws {
      let pause = try answered(
        pauseOf(reason: slackReason, until: slackCondition), answerJSON(note: "It names the v2 endpoint."))

      #expect(pause.line(now: 0) == answerLine())
    }
  }
}

extension PauseCoreTests {
  /// The interval that Remind Me Again's first item names, "In <interval>".
  @Suite struct Interval {
    @Test(arguments: [(Int64(432_000_000), "5d"), (129_600_000, "36h"), (5_400_000, "90m"), (90_000, "90s")])
    func anIntervalReadsInTheLargestWholeUnit(_ ms: Int64, _ text: String) {
      #expect(Pause.interval(ms) == text)
    }
  }

  /// `Pause.parseReminder` refuses a reminder that can't be used, and sbd refuses the pause before it pauses anything.
  @Suite struct ParseReminder {
    static let hourMs: Int64 = 3_600_000

    @Test(arguments: ["soon", "2020-01-01 09:00"])
    func anUnreadableOrPastReminderIsRefused(_ text: String) {
      #expect(throws: (any Error).self) {
        try Pause.parseReminder(text, flag: "--remind-after", until: nil, now: reminderAt)
      }
    }

    /// A time condition that resumes the session at or before the reminder leaves the reminder nothing to do.
    @Test(arguments: [2 * hourMs, 3 * hourMs])
    func aTimeConditionAtOrBeforeTheReminderIsRefused(_ resumesIn: Int64) {
      let until = Wait(id: "w9", kind: .date, until: reminderAt + resumesIn, created: reminderAt)

      let error = #expect(throws: APIError.self) {
        try Pause.parseReminder("3h", flag: "--remind-after", until: until, now: reminderAt)
      }

      #expect(error?.description.contains("before the reminder") == true, "\(String(describing: error))")
    }

    @Test func aTimeConditionAfterTheReminderIsAccepted() throws {
      let until = Wait(id: "w9", kind: .date, until: reminderAt + 3 * Self.hourMs, created: reminderAt)

      let reminder = try Pause.parseReminder("2h", flag: "--remind-after", until: until, now: reminderAt)

      #expect(reminder.at == reminderAt + 2 * Self.hourMs)
      #expect(reminder.after == 2 * Self.hourMs)
    }
  }
}
