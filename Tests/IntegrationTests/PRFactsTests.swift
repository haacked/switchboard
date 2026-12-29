import Foundation
import SwitchboardCore
import Testing

/// The facts that the PR rules read beside the status query: the failed checks, the person who cancelled a PR in
/// Trunk's queue, and the commits that the branch's remote has and the folder lacks.
@Suite(.blocking(timeLimit: .seconds(120))) struct PRFactsTests {
  /// A session on #18303's branch, which stamphog approved.
  func chartsSession(_ github: FakeGitHub, _ sbd: Instance) throws -> SessionSummary {
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)
    try sbd.poll(all: true)
    try sbd.waitFor(s.id, "the PR") { $0.pr?.number == MergeTests.number }
    return s
  }

  func failChecks(_ github: FakeGitHub) {
    github.change(MergeTests.number) { pr in
      let head = pr["headRefOid"] ?? .null
      pr["commits"] = ["nodes": [["commit": ["oid": head, "statusCheckRollup": ["state": "FAILURE"]]]]]
    }
  }

  /// PostHog/posthog #146117: GitHub's rollup failed although every check that did not pass was cancelled. A rerun
  /// at the same head that fails a check makes the next read find it.
  @Test func cancelledChecksAreNotFailedChecks() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github)
    let s = try chartsSession(github, sbd)
    failChecks(github)
    github.checkRuns(MergeTests.number, failed: [], cancelled: 3)

    try sbd.poll(all: true)

    let cancelled = try sbd.waitFor(s.id, "the cancelled checks") { $0.pr?.failedChecks != nil }
    #expect(cancelled.pr?.failedChecks == FailedChecks(failed: [], onlyCancelled: true))
    #expect(cancelled.pr?.blockers.contains("checks failed") == false)
    #expect(cancelled.reason.hasPrefix("rerun the cancelled checks on #18303"))

    github.checkRuns(MergeTests.number, failed: [("Django Tests", "FAILURE", true)], cancelled: 2)
    try sbd.poll(all: true)

    let failed = try sbd.waitFor(s.id, "the failed check") { $0.pr?.failedChecks?.onlyCancelled == false }
    #expect(
      failed.pr?.failedChecks?.failed == [FailedCheck(name: "Django Tests", conclusion: "FAILURE", required: true)])
    #expect(failed.reason.hasPrefix("fix the checks on #18303"))
  }

  static let signOff = "Team sign-off"

  /// Asks team-widgets to review #18303, which stamphog approved, and fails its rollup.
  func requestTeamReview(_ github: FakeGitHub) {
    github.change(MergeTests.number) {
      $0["title"] = "Fix"
      $0["reviewRequests"] = [
        "totalCount": 1,
        "nodes": [
          ["requestedReviewer": ["__typename": "Team", "slug": "team-widgets", "combinedSlug": "acme/team-widgets"]]
        ],
      ]
    }
    failChecks(github)
  }

  /// How the approval check fails, and the checks beside it.
  enum SignOff: String, CaseIterable, Sendable {
    case checkRun, status, besideAReplacedRun

    func fail(_ github: FakeGitHub) {
      let run = (name: PRFactsTests.signOff, conclusion: "FAILURE", required: true)
      switch self {
      case .checkRun: github.checkRuns(MergeTests.number, failed: [run], passed: 3)
      case .status:
        github.checkRuns(
          MergeTests.number, failed: [], passed: 3, statuses: [(context: PRFactsTests.signOff, state: "FAILURE")])
      case .besideAReplacedRun: github.checkRuns(MergeTests.number, failed: [run], replaced: ["Lint"])
      }
    }
  }

  /// The PR is in review while only its approval check fails. A second failure at the same head doesn't move the
  /// rollup, and a plain poll still finds it.
  @Test(arguments: SignOff.allCases)
  func aFailedApprovalCheckWaitsOnAReviewUntilAnotherCheckFails(_ signOff: SignOff) throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github, approvalChecks: [MergeTests.charts: [Self.signOff]])
    requestTeamReview(github)
    signOff.fail(github)
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)

    try sbd.poll()

    let inReview = try sbd.waitFor(s.id, "the missing review") { $0.pr?.failedChecks?.approval != nil }
    #expect(inReview.state == .readyForReview)
    #expect(
      inReview.reason
        == "#18303 Fix; review required by Team sign-off; approved by stamphog; "
        + "review requested from team-widgets, checks success")
    #expect(inReview.pr?.line == "#18303 Review required, checks success except Team sign-off")
    #expect(inReview.board?.column == .inReview)
    #expect(inReview.board?.line == "waits on team-widgets")

    github.checkRuns(
      MergeTests.number, failed: [(Self.signOff, "FAILURE", true), ("Lint", "FAILURE", true)], passed: 2)
    // `poll(all: true)` reads the failed checks whatever the last read showed.
    try sbd.poll()

    let failed = try sbd.waitFor(s.id, "the second failure") { $0.reason.hasPrefix("fix the checks on #18303") }
    #expect(failed.state == .needsYou)
    #expect(failed.pr?.failedChecks?.approval == nil)
    #expect(failed.board?.column == .waiting)

    github.checks(MergeTests.number, "SUCCESS")
    // An approved PR with failed checks polls at the idle rate, so a plain poll would not read it.
    try sbd.poll(all: true)

    try sbd.waitFor(s.id, "the merge") { $0.state == .readyToMerge }
  }

  /// GitHub approved #18303, and the approval check waits for a team that GitHub does not request.
  @Test func anApprovalCheckThatNamesItsOwnersShowsThemAsCodeOwners() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github, approvalChecks: [MergeTests.charts: [Self.signOff]])
    requestTeamReview(github)
    let summary = """
      | Owner | Approval | Why |
      | --- | --- | --- |
      | `@acme/platform` | Required, waiting | `owners.yaml` marks `src/a.py` as needing this owner's approval. |
      | `@acme/security` | Required, approved by `@alice` | Owns the sensitive path `src/b.py`. |

      Every required owner must approve.
      """
    github.checkRuns(
      MergeTests.number, failed: [(Self.signOff, "FAILURE", true)], passed: 1,
      text: [Self.signOff: ("Needs approval from @acme/platform (required in owners.yaml)", summary)])
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)

    try sbd.poll()

    let inReview = try sbd.waitFor(s.id, "the missing review") { $0.pr?.failedChecks?.approval != nil }
    #expect(inReview.pr?.reviewDecision == .approved)
    #expect(
      inReview.pr?.codeOwners?.text(separator: "; ")
        == "Code owner review required (1 of 2 approved); @acme/platform: waiting; @acme/security: approved")
    #expect(inReview.board?.line == "waits on @acme/platform and team-widgets")
  }

  @Test func aPRWhoseApprovalCheckPassesReachesReadyToMerge() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github, approvalChecks: [MergeTests.charts: [Self.signOff]])
    requestTeamReview(github)
    github.checkRuns(MergeTests.number, failed: [(Self.signOff, "FAILURE", true)], passed: 2, running: 1)
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)
    try sbd.poll()
    let inReview = try sbd.waitFor(s.id, "the missing review") { $0.state == .readyForReview }
    #expect(inReview.pr?.line == "#18303 Review required, checks pending except Team sign-off")
    #expect(inReview.board?.line == "waits on team-widgets, CI running")

    github.checks(MergeTests.number, "SUCCESS")
    try sbd.poll()

    let ready = try sbd.waitFor(s.id, "the merge") { $0.state == .readyToMerge }
    #expect(ready.pr?.failedChecks == nil)
  }

  /// The approval check keeps the rollup at FAILURE from start to end, so only the failed checks read shows what moved.
  @Test func aCIWaitResolvesOnceOnlyTheApprovalCheckFails() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github, approvalChecks: [MergeTests.charts: [Self.signOff]])
    requestTeamReview(github)
    github.checkRuns(
      MergeTests.number, failed: [(Self.signOff, "FAILURE", true), ("Lint", "FAILURE", true)], passed: 2)
    let s = try chartsSession(github, sbd)
    try sbd.sb("wait", s.id, "--kind", "ci")

    // The rerun of Lint runs.
    github.checkRuns(MergeTests.number, failed: [(Self.signOff, "FAILURE", true)], passed: 2, running: 1)
    #expect(try sbd.poll()["resolved"]?.int == 0)
    #expect(try sbd.poll()["resolved"]?.int == 0)
    #expect(try sbd.get(s.id).waits.count == 1)

    // The rerun passed.
    github.checkRuns(MergeTests.number, failed: [(Self.signOff, "FAILURE", true)], passed: 3)
    #expect(try sbd.poll()["resolved"]?.int == 0)
    #expect(try sbd.poll()["resolved"]?.int == 1)
    try resumed(
      sbd, s, with: "CI on the session's PR: every check passed except Team sign-off, which waits on a review.")
  }

  /// A failed read can't show whether another check failed beside the approval check.
  @Test func aCIWaitStaysOpenWhileTheFailedChecksCannotBeRead() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github, approvalChecks: [MergeTests.charts: [Self.signOff]])
    requestTeamReview(github)
    SignOff.checkRun.fail(github)
    github.fail(MergeTests.number, in: .failedChecks)
    let s = try chartsSession(github, sbd)
    try sbd.sb("wait", s.id, "--kind", "ci")

    #expect(try sbd.poll()["resolved"]?.int == 0)
    #expect(try sbd.poll()["resolved"]?.int == 0)
    #expect(try sbd.get(s.id).waits.count == 1)

    github.recover(MergeTests.number, in: .failedChecks)
    #expect(try sbd.poll()["resolved"]?.int == 0)
    #expect(try sbd.poll()["resolved"]?.int == 1)
  }

  enum FailedRead: String, CaseIterable, Sendable { case none, checksBeforeTheStop, statusAfterTheStart }

  /// sbd reads the failed checks of open PRs only, so after a restart only the event log holds those of a closed PR.
  @Test(arguments: [false, true], FailedRead.allCases)
  func aClosedPRKeepsItsFailedApprovalCheckThroughARestart(closesFirst: Bool, failedRead: FailedRead) throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github, approvalChecks: [MergeTests.charts: [Self.signOff]])
    requestTeamReview(github)
    SignOff.checkRun.fail(github)
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)
    try sbd.poll()
    try sbd.waitFor(s.id, "the missing review") { $0.state == .readyForReview }

    if failedRead == .checksBeforeTheStop {
      github.fail(MergeTests.number, in: .failedChecks)
      try sbd.poll(all: true)
      #expect(try sbd.get(s.id).pr?.line == "#18303 Review required, checks pending except Team sign-off")
    }
    if closesFirst {
      github.change(MergeTests.number) { $0["state"] = "CLOSED" }
      try sbd.poll(all: true)
    }
    sbd.stopSbd()
    github.change(MergeTests.number) { $0["state"] = "CLOSED" }
    if failedRead == .statusAfterTheStart { github.fail(MergeTests.number) }
    try sbd.startSbd()
    try sbd.poll(all: true)
    github.recover(MergeTests.number)
    try sbd.poll(all: true)

    let closed = try sbd.get(s.id)
    #expect(closed.pr?.line == "#18303 Closed, checks success except Team sign-off")
    #expect(closed.board?.back == nil)
  }

  /// A review nudge quotes the PR's size, which the first poll reads for a PR in review.
  @Test(arguments: [
    ("the approval check", signOff, true, 1), ("another check", "Lint", true, 0),
    ("the approval check, in a repo that does not name it", signOff, false, 0),
  ])
  func onlyAPRThatWaitsOnItsApprovalCheckReadsTheNudgesDetails(
    _ label: String, _ check: String, _ configured: Bool, _ reads: Int
  ) throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(
      github, approvalChecks: configured ? [MergeTests.charts: [Self.signOff]] : [:])
    requestTeamReview(github)
    github.checkRuns(MergeTests.number, failed: [(check, "FAILURE", true)], passed: 2)
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)

    try sbd.poll()

    #expect(try sbd.get(s.id).pr?.additions == (reads == 0 ? nil : 12), "\(label)")
    try sbd.poll()
    #expect(github.requests.filter { $0.kind == "mergeDetails" }.count == reads, "\(label)")
  }

  @Test func aRepoWithoutApprovalChecksAsksToFixTheChecks() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github, approvalChecks: ["acme/widgets": [Self.signOff]])
    requestTeamReview(github)
    SignOff.checkRun.fail(github)
    let s = try sbd.session(in: MergeTests.charts, branch: MergeTests.branch)

    try sbd.poll()

    let failed = try sbd.waitFor(s.id, "the failed checks") { $0.pr?.failedChecks != nil }
    #expect(failed.state == .needsYou)
    #expect(failed.reason == "fix the checks on #18303; approved by stamphog")
    #expect(failed.pr?.failedChecks?.approval == nil)
    #expect(failed.pr?.line == "#18303 Approved, checks failure")
  }

  @Test func passingChecksAreNotRead() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github)
    let s = try chartsSession(github, sbd)

    try sbd.poll(all: true)

    #expect(try sbd.get(s.id).pr?.failedChecks == nil)
    #expect(!github.requests.contains { $0.kind == "failedChecks" })
  }

  /// PostHog/posthog #144914: "merge and push" fails while the PR's branch on the remote has commits that the folder
  /// lacks, so the conflict's option asks the session to pull them first.
  @Test func aConflictAsksToPullTheCommitsThatTheRemoteBranchHas() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github)
    github.change(MergeTests.number) { $0["mergeable"] = "CONFLICTING" }
    let s = try chartsSession(github, sbd)
    let remote = "refs/remotes/origin/\(MergeTests.branch)"
    _ = try sbd.git(s.cwd, "update-ref", remote, "HEAD")
    try BranchDivergenceTests().advance(remote, in: s.cwd)

    try sbd.poll()

    let pull =
      "Pull origin/\(MergeTests.branch) first, because it has 1 commit that this branch lacks. Then merge origin/main into this branch, resolve the conflicts, run the tests, and push."
    let item = try #require(
      try sbd.waitFor(s.id, "the pull") { $0.triage?.options.contains { $0.message == pull } == true }.triage)
    #expect(item.callouts.first?.body.contains("lacks, so a push fails until the session pulls them.") == true)

    _ = try sbd.git(s.cwd, "merge", "--ff-only", remote)
    try sbd.poll()

    try sbd.waitFor(s.id, "the merge message") {
      $0.triage?.options.contains { $0.message == InboxRequestTests.message } == true
    }
  }

  /// PostHog/posthog #141718: the user cancelled the PR in Trunk's queue, so nothing is left to find out.
  @Test(arguments: [("Phil Haack", false), ("Someone Else", true)])
  func aRemovalAsksWhyOnlyWhenSomeoneElseCancelledIt(viewer name: String, asks: Bool) throws {
    let github = try FakeGitHub()
    github.setViewer("haacked", name: name)
    let sbd = try Instance.withTrunk(github)
    let s = try TrunkPollerTests().posthogSession(sbd)
    try sbd.poll(all: true)
    github.edit(
      comment: try TrunkPollerTests().trunkComment(github),
      body:
        "🚫 This pull request was removed from the merge queue because it was cancelled by Phil Haack (a GitHub user). See more details [here](https://app.trunk.io/x).\n- [ ] <!-- End PR Submit Checkbox -->",
      at: stamp(-30))

    try sbd.poll(all: true)

    let summary = try sbd.waitFor(s.id, "the removal") { $0.pr?.queue == .removed }
    let pr = try #require(summary.pr)
    #expect(pr.queue == .removed)
    try sbd.poll(all: true)
    #expect(try sbd.get(s.id).reason.hasPrefix("find out why Trunk removed") == asks)
  }
}
