import Foundation
import Testing

@testable import SwitchboardCore

/// Which PRs a poll reads, at the rates that a policy gives each PR.
@Suite struct DueReadsTests {
  static let now: Int64 = 1_000_000_000
  static let rates = PollRates(pendingMs: 30_000, reviewMs: 120_000, idleMs: 300_000)
  static let slow = PollRates(pendingMs: 600_000, reviewMs: 1_200_000, idleMs: 1_800_000)

  static let pending = samplePR(checks: "PENDING")
  static let settled = samplePR(reviewDecision: .approved, checks: "SUCCESS", reviewDecisionRead: true)

  static func inRepo(_ pr: PullRequest, _ repo: String) -> PullRequest {
    var pr = pr
    pr.repo = repo
    return pr
  }

  static func candidate(
    _ pr: PullRequest?, polledAgo: Int64?, waitedAgo: Int64? = nil, pendingRate: Bool = false
  ) -> ReadCandidate {
    ReadCandidate(
      pr: pr, lastPolled: polledAgo.map { now - $0 }, waitedAt: waitedAgo.map { now - $0 },
      needs: pendingRate ? Wait.Kind.ci.needs : [])
  }

  /// The policy of `GitHubSettings` gives every PR the settings' rates.
  @Test func theSettingsPolicyGivesEveryPRTheSettingsRates() {
    var settings = GitHubSettings()
    settings.pollSeconds = 20
    settings.idlePollSeconds = 200
    let expected = PollRates(
      pendingMs: settings.pendingMs, reviewMs: settings.reviewMs, idleMs: settings.idleMs)
    for pr in [nil, Self.pending, Self.inRepo(Self.settled, "haacked/switchboard")] as [PullRequest?] {
      for needs in [[], Wait.Kind.ci.needs, .all] as [ChangeSignals] {
        #expect(settings.pollPolicy().rates(pr, needs) == expected)
      }
    }
  }

  /// With one policy for every PR, a PR that does more than await a review is due exactly when `readTrigger` says so
  /// at those rates.
  @Test(
    arguments: [nil, DueReadsTests.pending, DueReadsTests.settled] as [PullRequest?],
    [nil, 0, 29_999, 30_000, 299_999, 300_000] as [Int64?])
  func aUniformPolicyMatchesReadTrigger(_ pr: PullRequest?, _ polledAgo: Int64?) {
    for all in [false, true] {
      for pendingRate in [false, true] {
        for waitedAgo in [nil, 0, 5, 10_000_000] as [Int64?] {
          let c = Self.candidate(pr, polledAgo: polledAgo, waitedAgo: waitedAgo, pendingRate: pendingRate)
          let expected = GitHub.readTrigger(
            c.pr, lastPolled: c.lastPolled, waitedAt: c.waitedAt, all: all, pendingRate: pendingRate, now: Self.now,
            pendingMs: Self.rates.pendingMs, idleMs: Self.rates.idleMs)
          let due = GitHub.dueReads(["PR_42": c], all: all, now: Self.now, policy: .uniform(Self.rates))
          #expect(
            due["PR_42"] == expected,
            "all \(all), pendingRate \(pendingRate), waitedAgo \(String(describing: waitedAgo))")
        }
      }
    }
  }

  /// A policy that slows one repo's PRs leaves the other repo's PRs at their own rates.
  @Test func eachPRPollsAtTheRatesThatThePolicyGivesIt() {
    let policy = PollPolicy { pr, _ in pr?.repo == "haacked/switchboard" ? Self.slow : Self.rates }
    let candidates = [
      "fast-pending": Self.candidate(Self.inRepo(Self.pending, "acme/widgets"), polledAgo: Self.rates.pendingMs),
      "slow-pending": Self.candidate(Self.inRepo(Self.pending, "haacked/switchboard"), polledAgo: Self.rates.pendingMs),
      "fast-idle": Self.candidate(Self.inRepo(Self.settled, "acme/widgets"), polledAgo: Self.rates.idleMs),
      "slow-idle": Self.candidate(Self.inRepo(Self.settled, "haacked/switchboard"), polledAgo: Self.rates.idleMs),
      "slow-pending-due": Self.candidate(
        Self.inRepo(Self.pending, "haacked/switchboard"), polledAgo: Self.slow.pendingMs),
      "slow-idle-due": Self.candidate(Self.inRepo(Self.settled, "haacked/switchboard"), polledAgo: Self.slow.idleMs),
    ]
    #expect(
      GitHub.dueReads(candidates, all: false, now: Self.now, policy: policy)
        == ["fast-pending": .pending, "fast-idle": .idle, "slow-pending-due": .pending, "slow-idle-due": .idle])
  }

  /// A slow policy never delays a PR that a newer wait, `sb poll --all`, or a first read needs.
  @Test func aSlowPolicyStillReadsWaitedFirstAndAllReads() {
    let policy = PollPolicy.uniform(Self.slow)
    let candidates = [
      "waited": Self.candidate(Self.settled, polledAgo: 10, waitedAgo: 5),
      "never": Self.candidate(nil, polledAgo: nil),
      "recent": Self.candidate(Self.pending, polledAgo: 10),
    ]
    #expect(
      GitHub.dueReads(candidates, all: false, now: Self.now, policy: policy) == ["waited": .wait, "never": .first])
    #expect(
      GitHub.dueReads(candidates, all: true, now: Self.now, policy: policy)
        == ["waited": .poll, "never": .poll, "recent": .poll])
  }

  /// `pendingRate` applies to its own PR only.
  @Test func thePendingRateAppliesToItsOwnPROnly() {
    let candidates = [
      "held": Self.candidate(Self.settled, polledAgo: Self.rates.pendingMs, pendingRate: true),
      "free": Self.candidate(Self.settled, polledAgo: Self.rates.pendingMs),
    ]
    #expect(GitHub.dueReads(candidates, all: false, now: Self.now, policy: .uniform(Self.rates)) == ["held": .pending])
  }
}

/// The slower rate of the PRs that only await a review.
@Suite struct ReviewRateTests {
  static let now: Int64 = 1_000_000_000
  static let rates = DueReadsTests.rates
  static let window: Int64 = 15 * 60_000

  static let awaiting = samplePR(reviewDecision: .reviewRequired, checks: "SUCCESS", reviewDecisionRead: true)
  static let approved = samplePR(reviewDecision: .approved, checks: "SUCCESS", reviewDecisionRead: true)

  /// A PR that awaits a review with a failed rollup. `gap` is what a read of its failed checks found when approval
  /// checks alone fail.
  static func failing(_ rollup: String = "FAILURE", gap: ApprovalGap? = nil, depotFailed: Bool = false) -> PullRequest {
    var pr = samplePR(reviewDecision: .reviewRequired, checks: rollup, reviewDecisionRead: true)
    if let gap {
      let signOff = FailedCheck(name: "Team sign-off", conclusion: "FAILURE", required: true)
      pr.failedChecks = Box(FailedChecks(failed: [signOff], onlyCancelled: false, approval: gap))
    }
    if depotFailed {
      pr.depot = DepotRun(id: "run1", headSha: samplePRHead, status: "failed", errors: ["ci.yml does not compile"])
    }
    return pr
  }

  static func gap(others: String?, isOld: Bool? = nil) -> ApprovalGap {
    ApprovalGap(checks: ["Team sign-off"], others: others, isOld: isOld)
  }

  func trigger(
    _ pr: PullRequest, polledAgo: Int64, waitedAgo: Int64? = nil, requested: ReadTrigger? = nil,
    needs: ChangeSignals = [], turnEndedAgo: Int64? = nil, partial: Bool = false, all: Bool = false
  ) -> ReadTrigger? {
    let c = ReadCandidate(
      pr: pr, lastPolled: Self.now - polledAgo, waitedAt: waitedAgo.map { Self.now - $0 }, requested: requested,
      needs: needs, turnEndedAt: turnEndedAgo.map { Self.now - $0 }, partial: partial)
    return GitHub.dueReads(["PR_42": c], all: all, now: Self.now, policy: .uniform(Self.rates))["PR_42"]
  }

  // MARK: The interval

  @Test(
    arguments: [
      ("the default intervals", 30, 300, 105_000), ("a short poll interval", 10, 300, 35_000),
      ("four poll intervals are longer than the idle interval", 120, 300, 240_000), ("no timer", 0, 300, 0),
      ("the idle interval equals the poll interval", 30, 30, 15_000),
      ("the idle interval is shorter than the poll interval", 30, 20, 5_000),
    ] as [(String, Double, Double, Int64)])
  func theReviewIntervalIsFourPollIntervalsAndAtMostTheIdleInterval(
    _ label: String, _ pollSeconds: Double, _ idlePollSeconds: Double, _ reviewMs: Int64
  ) {
    var settings = GitHubSettings()
    settings.pollSeconds = pollSeconds
    settings.idlePollSeconds = idlePollSeconds

    #expect(settings.reviewMs == reviewMs, "\(label)")
    #expect(settings.reviewMs <= settings.idleMs, "\(label)")
  }

  @Test(arguments: [(30_000, nil), (119_999, nil), (120_000, .review)] as [(Int64, ReadTrigger?)])
  func aPRThatOnlyAwaitsReviewIsDueAfterTheReviewInterval(_ polledAgo: Int64, _ expected: ReadTrigger?) {
    #expect(trigger(Self.awaiting, polledAgo: polledAgo) == expected)
  }

  /// A merge can follow at once when the PR no longer awaits a review.
  @Test(
    arguments: [
      ("awaits review, no wait", awaiting, [], .review),
      ("awaits review, review wait", awaiting, [.reviews], .review),
      ("awaits review, merge wait", awaiting, [.state], .review),
      ("awaits review, review and merge waits", awaiting, [.reviews, .state], .review),
      ("approved, review wait", approved, [.reviews], .review),
      ("approved, merge wait", approved, [.state], .pending),
      ("approved, review and merge waits", approved, [.reviews, .state], .pending),
      ("awaits review, ci wait", awaiting, Wait.Kind.ci.needs, .pending),
      ("awaits review, queued by Trunk", awaiting, .trunkQueue, .pending),
      ("approved draft with a merge wait", samplePR(draft: true, reviewDecision: .approved), [.state], .pending),
      (
        "running checks", samplePR(reviewDecision: .reviewRequired, checks: "PENDING", reviewDecisionRead: true), [],
        .pending
      ),
      (
        "unknown mergeability",
        samplePR(mergeable: .unknown, reviewDecision: .reviewRequired, reviewDecisionRead: true), [.reviews], .pending
      ),
      ("a failed rollup, which can hide a running check", failing(), [], .pending),
      ("a failed rollup with a review wait", failing(), [.reviews], .pending),
      ("an ERROR rollup", failing("ERROR"), [], .pending),
      (
        "an approved PR with a failed rollup and a review wait",
        samplePR(reviewDecision: .approved, checks: "FAILURE", reviewDecisionRead: true), [.reviews], .pending
      ),
      ("only approval checks fail and the others passed", failing(gap: gap(others: "SUCCESS")), [], .review),
      ("only approval checks fail and no other check exists", failing(gap: gap(others: nil)), [], .review),
      ("only approval checks fail and the others run", failing(gap: gap(others: "PENDING")), [], .pending),
      ("only approval checks failed in an old read", failing(gap: gap(others: "SUCCESS", isOld: true)), [], .pending),
      (
        "approval checks and a Depot job fail", failing(gap: gap(others: "SUCCESS"), depotFailed: true), [], .pending
      ),
    ] as [(String, PullRequest, ChangeSignals, ReadTrigger)])
  func aPRPollsAtTheReviewRateOnlyWhileNothingElseCanChange(
    _ label: String, _ pr: PullRequest, _ needs: ChangeSignals, _ rate: ReadTrigger
  ) {
    let interval = rate == .review ? Self.rates.reviewMs : Self.rates.pendingMs

    #expect(trigger(pr, polledAgo: interval - 1, needs: needs) == nil, "\(label)")
    #expect(trigger(pr, polledAgo: interval, needs: needs) == rate, "\(label)")
  }

  /// GitHub answered the PR's last read with an error. A field that it left null reads as no checks.
  @Test(
    arguments: [
      ("awaits a review, no checks read", samplePR(reviewDecision: .reviewRequired, reviewDecisionRead: true), []),
      ("awaits a review", awaiting, []), ("approved with a review wait", approved, [.reviews]),
    ] as [(String, PullRequest, ChangeSignals)])
  func aReadWithAnErrorKeepsThePendingRate(_ label: String, _ pr: PullRequest, _ needs: ChangeSignals) {
    #expect(trigger(pr, polledAgo: Self.rates.pendingMs - 1, needs: needs, partial: true) == nil, "\(label)")
    #expect(trigger(pr, polledAgo: Self.rates.pendingMs, needs: needs, partial: true) == .pending, "\(label)")
    #expect(trigger(pr, polledAgo: Self.rates.reviewMs, needs: needs) == .review, "\(label)")
  }

  // MARK: The interval that the audit compares a read's age with

  /// The poller gives the audit `pollSeconds(of:now:)`, so it must be the interval that `dueReads` waits.
  @Test(
    arguments: [
      ("never read", nil, [], nil, false, 30), ("awaits a review", awaiting, [], nil, false, 120),
      ("awaits a review, with a merge wait", awaiting, [.state], nil, false, 120),
      ("approved with a review wait", approved, [.reviews], nil, false, 120),
      ("approved with a merge wait", approved, [.state], nil, false, 30),
      ("awaits a review, with a ci wait", awaiting, Wait.Kind.ci.needs, nil, false, 30),
      ("a turn that ended a minute ago", awaiting, [], 60_000, false, 30),
      ("a turn that ended just under 15 minutes ago", awaiting, [], window - 1, false, 30),
      ("a turn that ended 15 minutes ago", awaiting, [], window, false, 120),
      ("a failed rollup", failing(), [], nil, false, 30),
      ("only approval checks fail", failing(gap: gap(others: "SUCCESS")), [], nil, false, 120),
      ("awaits a review, read with an error", awaiting, [], nil, true, 30),
      (
        "unknown mergeability",
        samplePR(mergeable: .unknown, reviewDecision: .reviewRequired, checks: "SUCCESS", reviewDecisionRead: true),
        [], nil, false, 30
      ),
      ("running checks", DueReadsTests.pending, [], nil, false, 30),
      ("approved without a wait", approved, [], nil, false, 300),
      ("approved without a wait, read with an error", approved, [], nil, true, 300),
    ] as [(String, PullRequest?, ChangeSignals, Int64?, Bool, Double)])
  func theIntervalForTheAuditIsTheOneThatDueReadsWaits(
    _ label: String, _ pr: PullRequest?, _ needs: ChangeSignals, _ turnEndedAgo: Int64?, _ partial: Bool,
    _ seconds: Double
  ) {
    let settings = GitHubSettings()
    func candidate(polledAgo: Int64?) -> ReadCandidate {
      ReadCandidate(
        pr: pr, lastPolled: polledAgo.map { Self.now - $0 }, waitedAt: nil, needs: needs,
        turnEndedAt: turnEndedAgo.map { Self.now - $0 }, partial: partial)
    }
    func isDue(_ c: ReadCandidate) -> Bool {
      GitHub.dueReads(["PR_42": c], all: false, now: Self.now, policy: settings.pollPolicy())["PR_42"] != nil
    }

    #expect(settings.pollSeconds(of: candidate(polledAgo: 0), now: Self.now) == seconds, "\(label)")
    let waits = Int64(seconds * 1000) - settings.slackMs
    #expect(isDue(candidate(polledAgo: waits)), "\(label)")
    #expect(isDue(candidate(polledAgo: waits - 1)) == (pr == nil), "\(label)")
  }

  /// Each poll tries such a PR until a read succeeds, whatever its state.
  @Test func aPRWithAnExpiredAcknowledgmentSinceItsReadHasThePollInterval() {
    func candidate(waitedAgo: Int64) -> ReadCandidate {
      ReadCandidate(pr: Self.approved, lastPolled: Self.now - 1_000, waitedAt: Self.now - waitedAgo, needs: [])
    }

    #expect(GitHubSettings().pollSeconds(of: candidate(waitedAgo: 500), now: Self.now) == 30)
    #expect(GitHubSettings().pollSeconds(of: candidate(waitedAgo: 1_500), now: Self.now) == 300)
  }

  // MARK: The 15 minutes after something new

  @Test(
    arguments: [
      ("just inside", window - 1, 30_000, .pending), ("inside, before the pending interval", window - 1, 29_999, nil),
      ("just outside", window + 1, 30_000, nil), ("outside, at the review interval", window + 1, 120_000, .review),
    ] as [(String, Int64, Int64, ReadTrigger?)])
  func aPRKeepsThePendingRateFor15MinutesAfterANewWait(
    _ label: String, _ waitedAgo: Int64, _ polledAgo: Int64, _ expected: ReadTrigger?
  ) {
    #expect(trigger(Self.awaiting, polledAgo: polledAgo, waitedAgo: waitedAgo) == expected, "\(label)")
  }

  @Test(
    arguments: [
      ("just inside", nil, window - 1, 30_000, .pending), ("just outside", nil, window, 30_000, nil),
      ("outside, at the review interval", nil, window, 120_000, .review),
      ("after an old wait", window, 60_000, 30_000, .pending),
      ("a turn that ended after the last read", nil, 5, 10, nil),
    ] as [(String, Int64?, Int64, Int64, ReadTrigger?)])
  func aTurnEndKeepsThePendingRateFor15MinutesAndDoesNotMakeThePRDue(
    _ label: String, _ waitedAgo: Int64?, _ turnEndedAgo: Int64, _ polledAgo: Int64, _ expected: ReadTrigger?
  ) {
    let found = trigger(Self.awaiting, polledAgo: polledAgo, waitedAgo: waitedAgo, turnEndedAgo: turnEndedAgo)
    #expect(found == expected, "\(label)")
  }

  // MARK: Reads that the review rate must not delay

  @Test func aNewerWaitStillReadsAtOnce() {
    #expect(trigger(Self.awaiting, polledAgo: 10, waitedAgo: 5, needs: [.reviews]) == .wait)
  }

  @Test func sbPollAllStillReadsAtOnce() {
    #expect(trigger(Self.awaiting, polledAgo: 10, all: true) == .poll)
  }

  @Test(arguments: ReadTrigger.allCases, [10, 120_000] as [Int64])
  func aRequestedReadKeepsItsTrigger(_ requested: ReadTrigger, _ polledAgo: Int64) {
    #expect(trigger(Self.awaiting, polledAgo: polledAgo, requested: requested) == requested)
  }
}

/// Which PRs poll faster than the idle rate only because they await a review.
@Suite struct OnlyAwaitsReviewTests {
  static let awaiting = samplePR(reviewDecision: .reviewRequired, reviewDecisionRead: true)
  static let approved = samplePR(reviewDecision: .approved, checks: "SUCCESS", reviewDecisionRead: true)

  @Test func anOpenPRThatAwaitsReviewOnlyAwaitsReview() {
    #expect(GitHub.onlyAwaitsReview(Self.awaiting, needs: []))
  }

  @Test(arguments: [[.reviews], [.state], [.reviews, .state]] as [ChangeSignals])
  func aWaitThatNeedsOnlyReviewsOrStateOnlyAwaitsReview(_ needs: ChangeSignals) {
    #expect(GitHub.onlyAwaitsReview(Self.awaiting, needs: needs))
  }

  @Test(arguments: [nil, "SUCCESS"] as [String?])
  func aPRWhoseChecksAreNotRunningOnlyAwaitsReview(_ checks: String?) {
    #expect(GitHub.onlyAwaitsReview(samplePR(reviewDecision: .reviewRequired, checks: checks), needs: []))
  }

  /// GitHub reports a failed rollup while other checks still run.
  @Test(
    arguments: [
      ("a failed rollup", ReviewRateTests.failing(), false),
      ("an ERROR rollup", ReviewRateTests.failing("ERROR"), false),
      ("only approval checks fail", ReviewRateTests.failing(gap: ReviewRateTests.gap(others: "SUCCESS")), true),
      (
        "only approval checks fail and the others run",
        ReviewRateTests.failing(gap: ReviewRateTests.gap(others: "PENDING")), false
      ),
    ] as [(String, PullRequest, Bool)])
  func aPRWithAFailedRollupOnlyAwaitsReviewWhenApprovalChecksAloneFail(
    _ label: String, _ pr: PullRequest, _ expected: Bool
  ) {
    #expect(GitHub.onlyAwaitsReview(pr, needs: []) == expected, "\(label)")
  }

  /// GitHub answered the PR's last read with an error, so the read does not show whether a check runs.
  @Test(arguments: [(false, true), (true, false)])
  func aPRWhoseLastReadHadAnErrorDoesNotOnlyAwaitReview(_ partial: Bool, _ expected: Bool) {
    let c = ReadCandidate(pr: Self.awaiting, lastPolled: 1, waitedAt: nil, needs: [], partial: partial)

    #expect(c.onlyAwaitsReview == expected)
  }

  /// An approved PR that a `merge` or `review` wait reads at the pending rate only awaits that review or merge.
  @Test(arguments: [[.state], [.reviews]] as [ChangeSignals])
  func anApprovedPRWithAReviewOrMergeWaitOnlyAwaitsReview(_ needs: ChangeSignals) {
    #expect(GitHub.onlyAwaitsReview(Self.approved, needs: needs))
  }

  @Test func anApprovedPRWithoutAWaitDoesNotPollAtThePendingRate() {
    #expect(!GitHub.onlyAwaitsReview(Self.approved, needs: []))
  }

  @Test(arguments: ["PENDING", "EXPECTED"])
  func aPRWithRunningChecksDoesNotOnlyAwaitReview(_ checks: String) {
    #expect(!GitHub.onlyAwaitsReview(samplePR(reviewDecision: .reviewRequired, checks: checks), needs: [.reviews]))
  }

  @Test func aPRWhoseMergeabilityIsUnknownDoesNotOnlyAwaitReview() {
    #expect(!GitHub.onlyAwaitsReview(samplePR(mergeable: .unknown, reviewDecision: .reviewRequired), needs: []))
  }

  @Test(arguments: [.merged, .closed] as [PRState])
  func aPRThatIsNotOpenDoesNotOnlyAwaitReview(_ state: PRState) {
    #expect(!GitHub.onlyAwaitsReview(samplePR(state: state, reviewDecision: .reviewRequired), needs: [.state]))
  }

  @Test(
    arguments: [
      Wait.Kind.ci.needs, Wait.Kind.queue.needs, Wait.Kind.deploy.needs, [.reviews, .comments], [.head], .all,
    ] as [ChangeSignals])
  func aWaitThatNeedsMoreThanReviewsAndStateDoesNotOnlyAwaitReview(_ needs: ChangeSignals) {
    #expect(!GitHub.onlyAwaitsReview(Self.awaiting, needs: needs))
  }

  /// A draft doesn't await review, so only a wait can put it at the pending rate.
  @Test func aDraftWithoutAWaitDoesNotOnlyAwaitReview() {
    #expect(!GitHub.onlyAwaitsReview(samplePR(draft: true, reviewDecision: .reviewRequired), needs: []))
  }

  @Test func aDraftWithAReviewWaitOnlyAwaitsReview() {
    #expect(GitHub.onlyAwaitsReview(samplePR(draft: true, reviewDecision: .reviewRequired), needs: [.reviews]))
  }

  /// Only UNKNOWN keeps a PR pending. A PR that GitHub gave no mergeability for is not pending.
  @Test func aPRWithoutAMergeabilityOnlyAwaitsReview() {
    #expect(GitHub.onlyAwaitsReview(samplePR(mergeable: nil, reviewDecision: .reviewRequired), needs: []))
  }

  @Test(arguments: [[], [.reviews], .all] as [ChangeSignals])
  func aPRThatWasNeverReadDoesNotOnlyAwaitReview(_ needs: ChangeSignals) {
    #expect(!GitHub.onlyAwaitsReview(nil, needs: needs))
  }
}
