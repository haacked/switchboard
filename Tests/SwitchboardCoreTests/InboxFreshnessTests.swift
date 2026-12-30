import Foundation
import Testing

@testable import SwitchboardCore

// Stage 5 of the plan `inbox-status-alignment.md` in the notes repo: an Inbox item says when its facts are old.

private let offer = "Pushed. CI is running.\n\nWant me to merge it when CI is green?"
private let pendingPR = samplePR(checks: "PENDING")
private let failedPR = samplePR(checks: "FAILURE")
private let prChangedWording = "PR changed since this summary: "

private func line(_ pr: PullRequest) -> String { PRSummary(pr).line }

private func isPRChanged(_ callout: Callout) -> Bool { callout.title.hasPrefix(prChangedWording) }

private func prChangedCallouts(_ item: TriageItem) -> [Callout] { item.callouts.filter(isPRChanged) }

/// A turn that ended in an offer while the session's PR was `before` (nil for no PR), with the model's summary of
/// that turn, then `after`. `summary` replaces the summary event, which defaults to one that saw `before`.
private func summarized(
  _ before: PullRequest?, summary: Event? = nil, then after: [Event] = []
) throws -> SessionFacts {
  let summary = summary ?? triageEvent(1, seen: TriageSeen(pr: before.map(line)))
  return facts(
    [event("UserPromptSubmit", 0, ["prompt": "go"]), try prEvent(1, before), stop(1, 2, offer), summary] + after)
}

/// A turn whose session wrote `card` with `sb summary set` while its PR was `before`, then `after`. A card
/// without `seen` gets the line of `before`, as sbd records it.
private func carded(_ before: PullRequest?, card: TriageSummary = sessionCard, then after: [Event] = []) throws
  -> SessionFacts
{
  var card = card
  card.seen = card.seen ?? TriageSeen(pr: before.map(line))
  return facts(
    [
      event("UserPromptSubmit", 0, ["prompt": "go"]), try prEvent(1, before), try summaryEvent(2, 1, card),
      stop(3, 2, proseQuestion),
    ] + after)
}

// MARK: - D11: the PR changed after the summary

@Suite struct FreshnessPRChangedCallout {
  @Test func aPREventWithFailedChecksAfterTheSummaryAddsAnInfoCalloutWithTheCurrentLine() throws {
    let f = try summarized(pendingPR, then: [try prEvent(101, failedPR)])

    let built = try #require(item(f, now: 200))

    #expect(prChangedCallouts(built) == [Callout(kind: .info, title: prChangedWording + line(failedPR))])
  }

  @Test func theCalloutPrefixIsTheSpecsWording() {
    #expect(Triage.prChangedPrefix == prChangedWording)
  }

  @Test func aSummaryWhosePRDidNotChangeHasNoCallout() throws {
    let f = try summarized(pendingPR, then: [try prEvent(101, pendingPR)])

    let built = try #require(item(f, now: 200))

    #expect(prChangedCallouts(built).isEmpty)
  }

  @Test func aPRThatChangesAndChangesBackHasNoCallout() throws {
    let f = try summarized(pendingPR, then: [try prEvent(101, failedPR), try prEvent(102, pendingPR)])

    let built = try #require(item(f, now: 200))

    #expect(prChangedCallouts(built).isEmpty)
  }

  @Test func severalChangesGiveOneCalloutWithTheNewestLine() throws {
    // An approved PR with failed checks would start a rule, and a rule item carries no callout.
    let errored = samplePR(checks: "ERROR")
    let f = try summarized(pendingPR, then: [try prEvent(101, failedPR), try prEvent(102, errored)])

    let built = try #require(item(f, now: 200))

    #expect(prChangedCallouts(built).map(\.title) == [prChangedWording + line(errored)])
  }

  @Test func aPRThatOpensAfterASummaryWithoutOneAddsTheCallout() throws {
    let f = try summarized(nil, then: [try prEvent(101, pendingPR)])

    let built = try #require(item(f, now: 200))

    #expect(prChangedCallouts(built).map(\.title) == [prChangedWording + line(pendingPR)])
  }

  @Test func aPRThatGoesAwayAfterTheSummaryAddsNoCallout() throws {
    let f = try summarized(pendingPR, then: [try prEvent(101, nil)])

    let built = try #require(item(f, now: 200))

    #expect(prChangedCallouts(built).isEmpty)
  }

  @Test func aSessionsCardAddsTheCalloutWhenThePRChangesAfterIt() throws {
    let f = try carded(pendingPR, then: [try prEvent(101, failedPR)])

    let built = try #require(item(f, now: 200))
    try #require(built.source == .session)

    #expect(built.callouts.first?.title == prChangedWording + line(failedPR))
  }

  @Test func aSessionsCardWhosePRDidNotChangeHasNoCallout() throws {
    let f = try carded(pendingPR, then: [try prEvent(101, pendingPR)])

    let built = try #require(item(f, now: 200))
    try #require(built.source == .session)

    #expect(prChangedCallouts(built).isEmpty)
  }

  /// The model reads the PR at the Stop, and sbd records its summary later. The PR can change in between, so the
  /// line that the event records wins over the line at the event's place in the log.
  @Test func theRecordedLineWinsOverThePRAtTheEvent() throws {
    let late = triageEvent(1, seen: TriageSeen(pr: line(pendingPR), state: .needsYou))
    let f = facts([
      event("UserPromptSubmit", 0, ["prompt": "go"]), try prEvent(1, pendingPR), stop(1, 2, offer),
      try prEvent(50, failedPR), late,
    ])

    let built = try #require(item(f, now: 200))

    #expect(prChangedCallouts(built).map(\.title) == [prChangedWording + line(failedPR)])
  }

  @Test func aSessionsCardKeepsTheLineThatSbdRecordedWithIt() throws {
    var card = sessionCard
    card.seen = TriageSeen(pr: line(pendingPR), state: .working)
    let f = try carded(failedPR, card: card)

    let built = try #require(item(f, now: 200))
    try #require(built.source == .session)

    #expect(prChangedCallouts(built).map(\.title) == [prChangedWording + line(failedPR)])
  }

  @Test func theItemCarriesTheRecordedLineAndState() throws {
    let seen = TriageSeen(pr: line(pendingPR), state: .needsYou)
    let f = try summarized(pendingPR, summary: triageEvent(1, seen: seen))

    let built = try #require(item(f, now: 200))

    #expect(built.seen == seen)
  }

  @Test func aNewTurnsSummaryReadsTheNewLine() throws {
    let f = try summarized(
      pendingPR,
      then: [
        try prEvent(101, failedPR), event("UserPromptSubmit", 150, ["prompt": "Fix the checks."]),
        stop(5, 160, offer), triageEvent(5, seen: TriageSeen(pr: line(failedPR))),
      ])

    let built = try #require(item(f, now: 200))
    try #require(built.ref == "stop:5")

    #expect(prChangedCallouts(built).isEmpty)
  }

  @Test func aRuleItemHasNoCallout() throws {
    let depot = withDepot(samplePR(checks: "PENDING"), sampleDepot(["tests"]))
    let more = withDepot(samplePR(checks: "PENDING"), sampleDepot(["tests", "lint"]))
    let f = try prFacts(depot, then: [try prEvent(101, more)])

    let built = try #require(item(f, now: 200))
    try #require(built.source == .rule)

    #expect(prChangedCallouts(built).isEmpty)
  }
}

// MARK: - Events without what the writer saw

/// The PR shapes whose lines differ: checks, review, draft, a queue, and a Trunk login.
private let prShapes: [PullRequest?] = [
  nil,
  samplePR(),
  pendingPR,
  failedPR,
  samplePR(draft: true, checks: "SUCCESS"),
  samplePR(reviewDecision: .approved, checks: "SUCCESS", reviewDecisionRead: true),
  samplePR(reviewDecision: .changesRequested, checks: "SUCCESS", reviewDecisionRead: true),
  samplePR(reviewDecision: .approved, checks: "SUCCESS", queue: .testing, reviewDecisionRead: true),
  {
    var pr = samplePR(reviewDecision: .approved, checks: "SUCCESS", reviewDecisionRead: true)
    pr.trunkLoginNeeded = true
    return pr
  }(),
  samplePR(state: .merged, reviewDecision: .approved, checks: "SUCCESS"),
]

@Suite struct FreshnessSeenParity {
  /// An event that sbd recorded before it saved `seen` can't say which PR its writer saw, so it adds no callout.
  @Test func anEventWithoutWhatItsWriterSawAddsNoCallout() throws {
    let f = try summarized(pendingPR, summary: triageEvent(1), then: [try prEvent(101, failedPR)])

    #expect((item(f, now: 200).map(prChangedCallouts) ?? []).isEmpty)
  }

  @Test(arguments: prShapes)
  func anUnchangedPRNeverAddsTheCallout(_ pr: PullRequest?) throws {
    let recorded = triageEvent(1, seen: TriageSeen(pr: pr.map(line)))
    let f = try summarized(pr, summary: recorded, then: [try prEvent(101, pr)])

    #expect((item(f, now: 200).map(prChangedCallouts) ?? []).isEmpty)
  }
}

// MARK: - Guards: only sbd writes what the writer saw

@Suite struct FreshnessSeenGuards {
  @Test func aSessionsCardCannotSetWhatTheWriterSaw() throws {
    let raw: JSON = ["summary": "Pushed.", "seen": ["pr": "#42 Approved, checks success", "state": "needs_you"]]

    let result = try cleaned(raw)

    #expect(result.card.seen == nil)
  }

  @Test func anItemKeepsWhatItsWriterSawThroughJSON() throws {
    let f = try summarized(pendingPR, then: [try prEvent(101, failedPR)])
    let built = try #require(item(f, now: 200))
    try #require(built.seen != nil)

    let decoded = try JSONCoding.convert(try JSON(encoding: built), to: TriageItem.self)

    #expect(decoded.seen == built.seen)
  }
}

// MARK: - I6 in the audit

@Suite struct FreshnessPRChangedAudit {
  private func changed() throws -> SessionSummary {
    auditSummary(try summarized(pendingPR, then: [try prEvent(101, failedPR)]), now: 200)
  }

  @Test func anItemThatSaysThePRChangedIsNotAFinding() throws {
    let s = try changed()

    #expect(!InboxAudit.check(s).map(\.check).contains(.prChanged))
  }

  @Test func anItemWithoutThePRChangedCalloutIsAFinding() throws {
    var s = try changed()
    s.triage?.callouts.removeAll(where: isPRChanged)

    #expect(InboxAudit.check(s).map(\.check).contains(.prChanged))
  }

  /// I5: a callout that states a PR fact states the fact now.
  @Test func aPRChangedCalloutThatNamesAnOlderLineIsAFinding() throws {
    var s = try changed()
    s.triage?.callouts.removeAll(where: isPRChanged)
    s.triage?.callouts.append(Callout(kind: .info, title: prChangedWording + line(pendingPR)))

    #expect(InboxAudit.check(s).map(\.check).contains(.prChanged))
  }

  @Test func anItemThatSurvivesTheSummarysJSONStillFindsAHiddenChange() throws {
    var s = try changed()
    s.triage?.callouts.removeAll(where: isPRChanged)

    let decoded = try JSONCoding.convert(try JSON(encoding: s), to: SessionSummary.self)

    #expect(InboxAudit.check(decoded).map(\.check).contains(.prChanged))
  }

  @Test func aRuleItemIsNotAPRChangedFinding() throws {
    let depot = withDepot(samplePR(checks: "PENDING"), sampleDepot(["tests"]))
    let more = withDepot(samplePR(checks: "PENDING"), sampleDepot(["tests", "lint"]))

    let checks = auditChecks(try prFacts(depot, then: [try prEvent(101, more)]), now: 200)

    #expect(!checks.contains(.prChanged))
  }

  @Test func theFindingEncodesItsName() throws {
    let json = try JSON(encoding: InboxAudit.Finding(.prChanged, "text"))

    #expect(json["check"]?.string == "pr-changed")
  }
}

// MARK: - D13: a PR read that is older than three poll intervals

@Suite struct FreshnessLateRead {
  private let now: Int64 = 10_000_000
  private static let idlePR = samplePR(reviewDecision: .approved, checks: "SUCCESS", reviewDecisionRead: true)
  private static let awaitingPR = samplePR(
    reviewDecision: .reviewRequired, checks: "SUCCESS", reviewDecisionRead: true)

  @Test(arguments: [(Int64(90_000), false), (90_001, true), (10_000, false), (3_600_000, true)])
  func aPendingPRIsLateAfterThreeOfItsIntervals(_ age: Int64, _ late: Bool) throws {
    try #require(pendingPR.pollsAtPendingRate(needed: false))

    let read = GitHubSettings().lateRead(of: pendingPR, readAt: now - age, needs: [], now: now)

    #expect((read != nil) == late)
  }

  @Test(arguments: [(Int64(120_000), false), (900_000, false), (900_001, true)])
  func anIdlePRIsLateAfterThreeOfTheIdleIntervals(_ age: Int64, _ late: Bool) throws {
    try #require(!Self.idlePR.pollsAtPendingRate(needed: false))

    let read = GitHubSettings().lateRead(of: Self.idlePR, readAt: now - age, needs: [], now: now)

    #expect((read != nil) == late)
  }

  @Test(arguments: [(Int64(90_000), false), (90_001, true)])
  func anIdlePRThatAWaitNeedsIsLateAfterThreePendingIntervals(_ age: Int64, _ late: Bool) {
    let read = GitHubSettings().lateRead(of: Self.idlePR, readAt: now - age, needs: Wait.Kind.ci.needs, now: now)

    #expect((read != nil) == late)
  }

  private static let failedPR = samplePR(reviewDecision: .reviewRequired, checks: "FAILURE", reviewDecisionRead: true)
  private static let window: Int64 = 15 * 60_000

  /// The PR polls every 2 minutes, so a read between two polls is not late. An approved PR with a `merge` wait still
  /// polls every 30 s, because it can merge at once. So does a PR in the 15 minutes after its newest wait, turn end,
  /// or expired acknowledgment, and a PR whose failed rollup can hide a running check.
  @Test(
    arguments: [
      ("a PR that awaits a review", FreshnessLateRead.awaitingPR, [], nil, 360_000),
      ("a PR that awaits a review, with a merge wait", FreshnessLateRead.awaitingPR, [.state], nil, 360_000),
      ("an approved PR with a review wait", FreshnessLateRead.idlePR, [.reviews], nil, 360_000),
      ("an approved PR with a merge wait", FreshnessLateRead.idlePR, [.state], nil, 90_000),
      ("a PR that awaits a review, with a ci wait", FreshnessLateRead.awaitingPR, Wait.Kind.ci.needs, nil, 90_000),
      ("a review wait from a minute ago", FreshnessLateRead.awaitingPR, [.reviews], 60_000, 90_000),
      ("a turn that ended just under 15 minutes ago", FreshnessLateRead.awaitingPR, [], window - 1, 90_000),
      ("a review wait from 15 minutes ago", FreshnessLateRead.awaitingPR, [.reviews], window, 360_000),
      ("an approved PR with a new merge wait", FreshnessLateRead.idlePR, [.state], 60_000, 90_000),
      ("a PR that awaits a review with a failed rollup", FreshnessLateRead.failedPR, [], nil, 90_000),
    ] as [(String, PullRequest, ChangeSignals, Int64?, Int64)])
  func aPRThatOnlyAwaitsReviewIsLateAfterThreeReviewIntervals(
    _ label: String, _ pr: PullRequest, _ needs: ChangeSignals, _ changedAgo: Int64?, _ limit: Int64
  ) {
    let settings = GitHubSettings()
    let changedAt = changedAgo.map { now - $0 }
    func lateRead(age: Int64) -> Int64? {
      settings.lateRead(of: pr, readAt: now - age, needs: needs, changedAt: changedAt, now: now)
    }

    #expect(lateRead(age: limit) == nil, "\(label)")
    #expect(lateRead(age: limit + 1) != nil, "\(label)")
  }

  /// The timer polls every 2 minutes, so no PR can be read every 30 s.
  @Test(
    arguments: [("a PR that awaits a review", FreshnessLateRead.awaitingPR), ("an idle PR", FreshnessLateRead.idlePR)])
  func anIdleIntervalBelowThePollIntervalMakesNoReadLateBetweenPolls(_ label: String, _ pr: PullRequest) {
    var settings = GitHubSettings()
    settings.pollSeconds = 120
    settings.idlePollSeconds = 30

    #expect(settings.lateRead(of: pr, readAt: now - 360_000, needs: [], now: now) == nil, "\(label)")
    #expect(settings.lateRead(of: pr, readAt: now - 360_001, needs: [], now: now) != nil, "\(label)")
  }

  @Test func theLateReadIsTheTimeOfTheRead() {
    #expect(GitHubSettings().lateRead(of: pendingPR, readAt: now - 600_000, needs: [], now: now) == now - 600_000)
  }

  @Test func aShorterPollIntervalMakesAReadLateSooner() {
    var settings = GitHubSettings()
    settings.pollSeconds = 10

    #expect(settings.lateRead(of: pendingPR, readAt: now - 31_000, needs: [], now: now) != nil)
  }

  @Test func noReadIsLateWhileThePollTimerIsOff() {
    var settings = GitHubSettings()
    settings.pollSeconds = 0

    #expect(settings.lateRead(of: pendingPR, readAt: now - 86_400_000, needs: [], now: now) == nil)
  }

  @Test(arguments: [PRState.merged, .closed])
  func aFinishedPRIsNeverLate(_ state: PRState) {
    let pr = samplePR(state: state, reviewDecision: .approved, checks: "SUCCESS")

    #expect(GitHubSettings().lateRead(of: pr, readAt: now - 86_400_000, needs: [], now: now) == nil)
  }

  @Test func detailsSaysHowLongAgoSbdReadThePR() throws {
    var pr = PRSummary(pendingPR)
    pr.lateRead = now - 12 * 60_000

    let text = try #require(pr.lateReadText(now: now))

    #expect(text.hasPrefix("read 12"))
    #expect(text.hasSuffix(" ago"))
  }

  @Test func detailsSaysNothingAboutARecentRead() {
    #expect(PRSummary(pendingPR).lateReadText(now: now) == nil)
  }

  @Test func aLateReadIsAnAuditFinding() throws {
    var s = auditSummary(try prFacts(pendingPR))
    s.pr?.lateRead = now - 600_000

    #expect(InboxAudit.check(s).map(\.check).contains(.lateRead))
  }

  @Test func aCurrentReadIsNotAnAuditFinding() throws {
    let s = auditSummary(try prFacts(pendingPR))

    #expect(!InboxAudit.check(s).map(\.check).contains(.lateRead))
  }

  /// Details and the audit read the same field, so the user sees "read … ago" exactly when the audit reports it.
  @Test(arguments: [nil, Int64(1), 9_000_000])
  func detailsShowsTheReadAgeExactlyWhenTheAuditReportsIt(_ lateRead: Int64?) throws {
    var s = auditSummary(try prFacts(pendingPR))
    s.pr?.lateRead = lateRead

    let shown = s.pr?.lateReadText(now: now) != nil

    #expect(shown == InboxAudit.check(s).map(\.check).contains(.lateRead))
  }

  @Test func theFindingEncodesItsName() throws {
    let json = try JSON(encoding: InboxAudit.Finding(.lateRead, "text"))

    #expect(json["check"]?.string == "late-pr-read")
  }
}

// MARK: - sb audit --fresh: the transcript's last reply

@Suite struct FreshnessTranscriptReply {
  private let prompt = event("UserPromptSubmit", 0, ["prompt": "go"])

  @Test func theSameReplyIsNotAFinding() {
    let s = auditSummary(facts([prompt, stop(1, 1, "Pushed.")]))

    #expect(InboxAudit.transcriptFinding(s, transcriptReply: "Pushed.") == nil)
  }

  @Test func aReplyThatDiffersOnlyInWhiteSpaceIsNotAFinding() {
    let s = auditSummary(facts([prompt, stop(1, 1, "Pushed.\n\nWant me to merge it?")]))

    #expect(InboxAudit.transcriptFinding(s, transcriptReply: "  Pushed.\nWant me to merge it?\n") == nil)
  }

  @Test func aNewerReplyInTheTranscriptIsAFinding() {
    let s = auditSummary(facts([prompt, stop(1, 1, "Pushed.")]))

    #expect(InboxAudit.transcriptFinding(s, transcriptReply: "Merged. The branch is gone.")?.check == .transcriptReply)
  }

  /// The Stop hook of the second turn never reached sbd, and the idle notice did.
  @Test func aMissedStopIsAFinding() throws {
    let s = auditSummary(
      facts([
        prompt, stop(1, 1, "Pushed."), event("UserPromptSubmit", 2, ["prompt": "Merge it."]), event("idle", 3),
      ]))
    try #require(s.state != .working)

    #expect(InboxAudit.transcriptFinding(s, transcriptReply: "Merged.")?.check == .transcriptReply)
  }

  @Test func aSessionWithoutARecordedReplyIsAFindingWhenTheTranscriptHasOne() throws {
    let s = auditSummary(facts([prompt, event("idle", 3)]))
    try #require(s.state != .working)

    #expect(InboxAudit.transcriptFinding(s, transcriptReply: "Done.")?.check == .transcriptReply)
  }

  @Test func aWorkingSessionIsNotAFinding() throws {
    let s = auditSummary(facts([prompt]))
    try #require(s.state == .working)

    #expect(InboxAudit.transcriptFinding(s, transcriptReply: "Halfway there.") == nil)
  }
}

// MARK: - The scenarios of this stage give no finding

@Suite struct FreshnessAuditIsClean {
  @Test func aSummaryWhosePRChangedHasNoFreshnessFinding() throws {
    let checks = auditChecks(try summarized(pendingPR, then: [try prEvent(101, failedPR)]), now: 200)

    #expect(!checks.contains(.prChanged))
    #expect(!checks.contains(.lateRead))
  }

  @Test func aSessionsCardWhosePRChangedHasNoFreshnessFinding() throws {
    let checks = auditChecks(try carded(pendingPR, then: [try prEvent(101, failedPR)]), now: 200)

    #expect(!checks.contains(.prChanged))
  }

  @Test(arguments: prShapes)
  func anUnchangedPRHasNoFreshnessFinding(_ pr: PullRequest?) throws {
    let checks = auditChecks(try summarized(pr, then: [try prEvent(101, pr)]), now: 200)

    #expect(!checks.contains(.prChanged))
    #expect(!checks.contains(.lateRead))
  }
}
