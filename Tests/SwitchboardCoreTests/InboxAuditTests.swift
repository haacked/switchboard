import Foundation
import Testing

@testable import SwitchboardCore

/// The summary that sbd builds for a work session, as far as `InboxAudit` reads it.
func auditSummary(_ f: SessionFacts, session s: Session = session(), now: Int64 = 10) -> SessionSummary {
  let verdict = Attention.shown(
    Attention.evaluate(s, f, now: now), f, now: now, acknowledgedMs: RecheckSettings().acknowledgedMs)
  var out = SessionSummary(
    id: s.id, name: s.name, cwd: s.cwd, repo: nil, branch: nil, claudeSessionId: s.claudeSessionId,
    state: verdict.state, reason: verdict.reason, since: f.stateSince, lastActivity: f.lastActivity, live: f.live,
    claudePid: nil, attached: false, lastReply: f.shownReply, waits: s.waits ?? [], notes: [], cards: f.cards,
    openPrompt: f.openPermission != nil || f.openQuestion != nil, pr: f.pr.map(PRSummary.init), markedDone: s.done)
  out.triage = Triage.item(f, verdict, kind: s.kind)
  if !f.dependencies.isEmpty { out.dependencies = f.dependencies }
  if verdict.acknowledged { out.acknowledged = true }
  if verdict.requested { out.requested = true }
  if verdict.busyHold == .ended { out.busyHoldEnded = true }
  if f.userPromptSinceReply == true { out.replyAnswered = true }
  if f.jobs > 0 { out.backgroundJobs = f.jobs }
  if f.subagentsRunning(now: now) { out.subagents = f.subagents.count }
  out.pause = s.pause
  out.board = BoardColumn.place(
    state: verdict.state, setAside: verdict.setAside, stateSince: f.stateSince, waits: s.waits ?? [], facts: f,
    created: s.created, pause: s.pause)
  return out
}

func auditChecks(_ f: SessionFacts, session s: Session = session(), now: Int64 = 10) -> [InboxAudit.Check] {
  InboxAudit.check(auditSummary(f, session: s, now: now)).map(\.check)
}

private func summary(
  state: AttentionState, reason: String = "", reply: String? = nil, item: TriageItem? = nil,
  board: BoardPlacement? = nil, edit: (inout SessionSummary) -> Void = { _ in }
) -> SessionSummary {
  var s = SessionSummary(
    id: "s1", name: "test", cwd: "/tmp", repo: nil, branch: nil, claudeSessionId: "uuid", state: state,
    reason: reason, since: 0, lastActivity: 0, live: false, claudePid: nil, attached: false, lastReply: reply,
    waits: [], notes: [])
  s.triage = item
  s.board = board
  edit(&s)
  return s
}

private let fixChecks = TriageOption(label: "Fix the checks", action: .send, message: "Fix the failing checks.")
private let question = "I compared both.\n\nWhich database should I use?"

private func ruleItem(summary: String = "Fix Depot CI on #42: tests.", callouts: [Callout] = []) -> TriageItem {
  TriageItem(
    title: "Fix Depot CI on #42: tests", kind: .action, summary: summary, options: [fixChecks], callouts: callouts,
    source: .rule)
}

private func checks(_ s: SessionSummary) -> [InboxAudit.Check] { InboxAudit.check(s).map(\.check) }

@Suite struct InboxAuditTests {
  /// A prompt answered the reply, so the rule's item leaves the reply out on purpose.
  @Test func aRuleItemWhoseReplyAPromptAnsweredIsNoRepeatedTitleFinding() {
    let item = ruleItem(summary: "Fix Depot CI on #42: tests.")
    let s = summary(state: .needsYou, reply: "Done.", item: item) { $0.replyAnswered = true }

    #expect(!checks(s).contains(.summaryRepeatsTitle))
  }

  /// An Operator's reply gets no item of its own, so its rule item leads by design.
  @Test func anOperatorsRuleItemWhileItsReplyAsksIsNoFinding() {
    let s = summary(state: .needsYou, reply: question, item: ruleItem()) { $0.kind = .operator }

    #expect(!checks(s).contains(.mixedButtons))
  }

  @Test func aQuestionWithoutAnItemIsAFindingUnlessTheUserSetItAside() {
    #expect(checks(summary(state: .waiting, reply: question)) == [.unansweredQuestion])
    #expect(checks(summary(state: .readyForReview, reply: question)) == [.unansweredQuestion])
    #expect(checks(summary(state: .waiting, reply: question) { $0.acknowledged = true }).isEmpty)
    #expect(checks(summary(state: .waiting, reply: question) { $0.snoozedUntil = 5 }).isEmpty)
    #expect(checks(summary(state: .waiting, reply: question) { $0.pause = pauseOf() }).isEmpty)
    #expect(checks(summary(state: .waiting, reply: question) { $0.requested = true }).isEmpty)
    #expect(checks(summary(state: .waiting, reply: question) { $0.replyAnswered = true }).isEmpty)
    #expect(checks(summary(state: .working, reply: question)).isEmpty)
    #expect(checks(summary(state: .done, reply: question)).isEmpty)
  }

  @Test func anOfferOrAPlainReplyWithoutAnItemIsNotAFinding() {
    #expect(checks(summary(state: .waiting, reply: "Pushed.\n\nWant me to merge it?")).isEmpty)
    #expect(checks(summary(state: .waiting, reply: "Pushed.")).isEmpty)
  }

  @Test func aConversationsQuestionIsNotAFinding() {
    #expect(checks(summary(state: .waiting, reply: question) { $0.kind = .manager }).isEmpty)
  }

  @Test func aRuleSummaryThatRepeatsItsTitleIsAFindingWhenTheSessionReplied() {
    #expect(checks(summary(state: .needsYou, reply: "Pushed.", item: ruleItem())) == [.summaryRepeatsTitle])
    #expect(checks(summary(state: .needsYou, item: ruleItem())).isEmpty)
    let conflict = TriageItem(
      title: "Merge main in: #42 conflicts with main", kind: .action,
      summary: "Merge main in; #42 conflicts with main.",
      options: [fixChecks], source: .rule)
    #expect(checks(summary(state: .needsYou, reply: "Pushed.", item: conflict)) == [.summaryRepeatsTitle])
    let told = ruleItem(summary: "Last reply: the review found 1 blocking issue.")
    #expect(checks(summary(state: .needsYou, reply: "Pushed.", item: told)).isEmpty)
  }

  /// A conversation's and the Operator's blocked-claude item is a bare rule item, because their replies stay out of
  /// the Inbox (#647).
  @Test(arguments: [SessionKind.manager, .chat, .operatorChat, .operator])
  func aBlockedClaudesItemWithoutTheReplyIsNoFindingOnAConversation(_ kind: SessionKind) {
    let verdict = Attention.trustExitVerdict
    let s = summary(state: .needsYou, reason: verdict.reason, reply: "Pushed.", item: Triage.ruleItem(verdict)) {
      $0.kind = kind
      $0.claudeBlocked = true
    }

    #expect(!checks(s).contains(.summaryRepeatsTitle))
  }

  /// A work session's rule item carries the last reply, so the same bare item is still a finding there.
  @Test func aBareRuleItemWithAReplyIsAFindingOnAWorkSession() {
    let verdict = Attention.trustExitVerdict
    let s = summary(state: .needsYou, reason: verdict.reason, reply: "Pushed.", item: Triage.ruleItem(verdict))

    #expect(checks(s).contains(.summaryRepeatsTitle))
  }

  /// The reply asks, so its item should come from the turn. A rule item leads in its place.
  @Test func aRuleItemWhileTheReplyAsksIsAFinding() {
    let item = ruleItem(summary: "Last reply: The review is done.")
    let asks = "Done.\n\nWant me to start?"
    #expect(checks(summary(state: .needsYou, reply: asks, item: item)) == [.mixedButtons])
    #expect(checks(summary(state: .needsYou, reply: asks, item: item) { $0.replyAnswered = true }).isEmpty)
    #expect(checks(summary(state: .needsYou, reply: "The review is done.", item: item)).isEmpty)
  }

  /// The item from the turn carries the rule's button under the rule's one callout.
  @Test func aTurnItemWithARulesCalloutAndButtonIsNotAFinding() {
    let item = TriageItem(
      title: "Start on the fixes?", kind: .approval, summary: "The review is done.",
      options: [
        TriageOption(label: "Yes", action: .send, message: "Yes"),
        TriageOption(label: "No", action: .send, message: "No"),
        fixChecks,
      ],
      callouts: [Callout(kind: .warning, title: "Fix Depot CI on #42: tests", body: "tests")], source: .fallback)
    #expect(checks(summary(state: .needsYou, reply: "Done.\n\nWant me to start?", item: item)).isEmpty)
  }

  @Test func aRuleButtonWhileBackgroundWorkRunsIsAFinding() {
    let item = ruleItem(summary: "The fixes are in.")
    #expect(checks(summary(state: .needsYou, item: item) { $0.backgroundJobs = 1 }) == [.sendWhileBusy])
    #expect(checks(summary(state: .needsYou, item: item) { $0.subagents = 2 }) == [.sendWhileBusy])
    #expect(checks(summary(state: .needsYou, item: item)).isEmpty)
  }

  @Test func anItemAndAnInboxStateGoTogether() {
    let item = ruleItem(summary: "The fixes are in.")
    #expect(checks(summary(state: .waiting, item: item)) == [.itemState])
    #expect(checks(summary(state: .needsYou)) == [.itemState])
    #expect(checks(summary(state: .needsYou) { $0.kind = .manager }).isEmpty)
    #expect(checks(summary(state: .waiting)).isEmpty)
  }

  @Test func aBoardCardThatYouHoldDoesNotNameAnotherHold() {
    let item = ruleItem(summary: "The fixes are in.")
    let yours = BoardPlacement(column: .waiting, since: 0, line: "waits on #41", holder: .you)
    let held: (inout SessionSummary) -> Void = {
      $0.dependencies = [Dependency(via: .stack, repo: "acme/widgets", number: 41, state: .open)]
    }
    #expect(checks(summary(state: .needsYou, item: item, board: yours, edit: held)) == [.boardLine])
    let job = BoardPlacement(column: .waiting, since: 0, line: "a background job", holder: .you)
    #expect(
      checks(summary(state: .needsYou, item: item, board: job) { $0.backgroundJobs = 1 }) == [
        .sendWhileBusy, .boardLine,
      ])
    let failed = BoardPlacement(column: .waiting, since: 0, line: "CI failed", holder: .you)
    #expect(checks(summary(state: .needsYou, item: item, board: failed)).isEmpty)
    let machine = BoardPlacement(column: .waiting, since: 0, line: "waits on #41", holder: .machine)
    #expect(checks(summary(state: .waiting, board: machine, edit: held)).isEmpty)
    #expect(
      checks(
        summary(state: .waiting, board: yours) {
          held(&$0)
          $0.acknowledged = true
        }
      ).isEmpty)
  }

  @Test func aPausedSessionBelongsInTheWaitingColumn() {
    let review = BoardPlacement(column: .inReview, since: 0, line: "waits on alice")
    #expect(checks(summary(state: .waiting, board: review) { $0.pause = pauseOf() }) == [.pausedColumn])
    let waiting = BoardPlacement(column: .waiting, since: 0, line: "Paused by you", holder: .you)
    #expect(checks(summary(state: .waiting, board: waiting) { $0.pause = pauseOf() }).isEmpty)
  }

  @Test func aFindingEncodesItsChecksName() throws {
    let json = try JSON(encoding: InboxAudit.Finding(.boardLine, "text"))
    #expect(json["check"]?.string == "board-line")
  }
}
