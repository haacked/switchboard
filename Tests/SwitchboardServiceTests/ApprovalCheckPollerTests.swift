import Foundation
import SwitchboardCore
import Testing
import os

@testable import SwitchboardService

private let signOff = "Team sign-off"

/// A poller whose one PR, acme/widgets#7 at head1, has a failed rollup. GitHub answers the failed checks query with
/// `answer`, or with a 502 when it is nil, and `count` counts those requests.
private final class FailedChecksReads {
  let h: PollerHarness
  private let requests = OSAllocatedUnfairLock(initialState: 0)

  init(configured: Bool = true, polled: Int64, answer: JSON? = nil) throws {
    h = try PollerHarness(approvalChecks: configured ? ["acme/widgets": [signOff]] : [:])
    var pr = cachePR()
    pr.checks = "FAILURE"
    h.poller.store(pr, comments: [], polled: polled)
    h.poller.client.transport = { [requests] req in
      let body = JSON.parse(String(decoding: req.httpBody ?? Data(), as: UTF8.self))
      if body?["query"]?.string == GitHub.failedChecksQuery {
        requests.withLock { $0 += 1 }
        if let answer {
          let response: JSON = ["data": ["rateLimit": ["cost": 1], "nodes": [answer]]]
          return (200, [:], Data(response.text.utf8))
        }
      }
      return (502, [:], Data(#"{"message":"bad gateway"}"#.utf8))
    }
  }

  var poller: GitHubPoller { h.poller }
  var count: Int { requests.withLock { $0 } }
  /// The failed checks that the rules see.
  var shown: FailedChecks? { poller.prs["PR_7"]?.pr.failedChecks?.value }

  func mayFailOnlyOnApproval() throws -> Bool {
    poller.mayFailOnlyOnApproval(try #require(poller.prs["PR_7"]))
  }

  /// Puts a read of the failed checks from `read` in the poller's cache.
  func cache(read: Int64, _ value: FailedChecks) {
    poller.failedChecks["PR_7"] = CachedFailedChecks(head: "head1", checks: "FAILURE", read: read, value: value)
  }

  /// The failed checks part of a poll at `now`.
  func poll(now: Int64) {
    poller.queue.sync {
      var stats = GitHubPoller.Stats()
      _ = poller.readFailedChecks(all: false, now: now, stats: &stats)
      poller.applyFailedChecks()
    }
  }

  static let lintFailed = FailedChecks(
    failed: [
      FailedCheck(name: "Lint", conclusion: "FAILURE", required: true),
      FailedCheck(name: signOff, conclusion: "FAILURE", required: true),
    ], onlyCancelled: false)

  static func failed(_ others: String?, isOld: Bool? = nil) -> FailedChecks {
    FailedChecks(
      failed: [FailedCheck(name: signOff, conclusion: "FAILURE", required: true)], onlyCancelled: false,
      approval: ApprovalGap(checks: [signOff], others: others, isOld: isOld))
  }

  /// A response in which the approval check is the only failure and one other check passed.
  static func answer(head: String = "head1", rollup: String = "FAILURE") -> JSON {
    let run: JSON = ["name": .string(signOff), "conclusion": "FAILURE", "isRequired": true]
    let commit: JSON = [
      "oid": .string(head), "status": .null,
      "statusCheckRollup": [
        "state": .string(rollup),
        "contexts": [
          "checkRunCountsByState": [["state": "FAILURE", "count": 1], ["state": "SUCCESS", "count": 1]],
          "statusContextCountsByState": [],
        ],
      ],
      "checkSuites": [
        "nodes": [
          [
            "databaseId": 1, "app": ["databaseId": 1], "workflowRun": ["workflow": ["databaseId": 1]],
            "all": ["nodes": [run, ["name": "Lint", "conclusion": "SUCCESS"]]], "checkRuns": ["nodes": [run]],
          ]
        ]
      ],
    ]
    return ["id": "PR_7", "commits": ["nodes": [["commit": commit]]]]
  }
}

/// How the poller keeps the approval gap no older than the PR's last status read.
@Suite struct ApprovalCheckPollerTests {
  // MARK: Applying a cached read

  @Test(
    arguments: [("before the status read", 4, true), ("with it", 5, nil), ("after it", 6, nil)]
      as [(String, Int, Bool?)])
  func aReadIsOldOnlyWhenTheStatusReadIsNewer(_ label: String, _ read: Int, _ isOld: Bool?) throws {
    let r = try FailedChecksReads(polled: 5)
    r.cache(read: Int64(read), FailedChecksReads.failed("SUCCESS"))

    r.poller.applyFailedChecks()

    #expect(r.shown == FailedChecksReads.failed("SUCCESS", isOld: isOld), "\(label)")
    #expect(r.poller.prs["PR_7"]?.pr.ciChecks == (isOld == true ? "PENDING" : "SUCCESS"), "\(label)")
  }

  /// A check can start after a read that saw none.
  @Test func anOlderReadThatSawNoOtherCheckShowsThemAsPending() throws {
    let r = try FailedChecksReads(polled: 5)
    r.cache(read: 4, FailedChecksReads.failed(nil))

    r.poller.applyFailedChecks()

    #expect(r.poller.prs["PR_7"]?.pr.ciChecks == "PENDING")
  }

  /// sbd reads the failed checks of open PRs only, so nothing would replace a state set after the PR ended.
  @Test(arguments: [PRState.closed, .merged], ["SUCCESS", nil])
  func aPRThatEndedKeepsTheLastReadOfItsOtherChecks(_ state: PRState, _ others: String?) throws {
    let r = try FailedChecksReads(polled: 5)
    r.poller.prs["PR_7"]?.pr.state = state
    r.cache(read: 4, FailedChecksReads.failed(others))

    r.poller.applyFailedChecks()

    #expect(r.shown == FailedChecksReads.failed(others))
  }

  @Test func anOlderReadStaysAsItWasInTheCache() throws {
    let r = try FailedChecksReads(polled: 5)
    r.cache(read: 4, FailedChecksReads.failed("SUCCESS"))

    r.poller.applyFailedChecks()

    #expect(r.poller.failedChecks["PR_7"]?.value == FailedChecksReads.failed("SUCCESS"))
  }

  @Test func anOlderReadWithoutAGapIsShownAsItIs() throws {
    let r = try FailedChecksReads(polled: 5)
    let read = FailedChecks(
      failed: [FailedCheck(name: "Lint", conclusion: "FAILURE", required: true)], onlyCancelled: false)
    r.cache(read: 4, read)

    r.poller.applyFailedChecks()

    #expect(r.shown == read)
  }

  // MARK: Reading again

  @Test(arguments: [
    ("a gap, after a newer status read", true, true, 4, 1),
    ("a gap, after no newer status read", true, true, 5, 0),
    ("no gap, after a newer status read", true, false, 4, 1),
    ("no gap, after no newer status read", true, false, 5, 0),
    ("a repo without approval checks, after a newer status read", false, false, 4, 0),
  ])
  func aMatchingReadIsReadAgainOnlyInAConfiguredRepoAndAfterANewerStatusRead(
    _ label: String, _ configured: Bool, _ gap: Bool, _ read: Int, _ requests: Int
  ) throws {
    let r = try FailedChecksReads(configured: configured, polled: 5, answer: FailedChecksReads.answer())
    var value = FailedChecksReads.failed("SUCCESS")
    if !gap { value.approval = nil }
    r.cache(read: Int64(read), value)

    r.poll(now: 5)

    #expect(r.count == requests, "\(label)")
  }

  @Test func theReadThatFollowsTheStatusReadShowsTheOtherChecks() throws {
    let r = try FailedChecksReads(polled: 5, answer: FailedChecksReads.answer())
    r.cache(read: 4, FailedChecksReads.failed("PENDING"))

    r.poll(now: 5)

    #expect(r.shown == FailedChecksReads.failed("SUCCESS"))
  }

  /// Lint failed beside the approval check, then a rerun passed it. The rollup never moved.
  @Test func aReadAfterARerunFindsThatOnlyTheApprovalCheckStillFails() throws {
    let r = try FailedChecksReads(polled: 5, answer: FailedChecksReads.answer())
    r.cache(read: 4, FailedChecksReads.lintFailed)

    r.poll(now: 5)

    #expect(r.shown == FailedChecksReads.failed("SUCCESS"))
  }

  // MARK: Settling a `ci` wait

  @Test(
    arguments: [
      ("no read", true, nil, true), ("an old read", true, 4, true),
      ("a read as new as the status read", true, 5, false),
      ("a repo without approval checks and no read", false, nil, false),
    ] as [(String, Bool, Int?, Bool)])
  func aFailedRollupNeedsAReadAsNewAsItself(
    _ label: String, _ configured: Bool, _ read: Int?, _ mayBeApproval: Bool
  ) throws {
    let r = try FailedChecksReads(configured: configured, polled: 5)
    if let read { r.cache(read: Int64(read), FailedChecksReads.lintFailed) }

    #expect(try r.mayFailOnlyOnApproval() == mayBeApproval, "\(label)")
  }

  /// GitHub answers each request for the failed checks with a 502.
  @Test func aFailedRequestLeavesTheCauseUnknown() throws {
    let r = try FailedChecksReads(polled: 5)

    r.poll(now: 5)

    try #require(r.count > 0)
    #expect(try r.mayFailOnlyOnApproval())
  }

  @Test func aReadOfAnotherHeadLeavesTheCauseUnknown() throws {
    let r = try FailedChecksReads(polled: 5, answer: FailedChecksReads.answer(head: "head2"))

    r.poll(now: 5)

    #expect(try r.mayFailOnlyOnApproval())
  }

  @Test func aFailedDepotJobIsAKnownCause() throws {
    let r = try FailedChecksReads(polled: 5)
    r.poller.prs["PR_7"]?.pr.depot = DepotRun(
      id: "run1", headSha: "head1", status: "failed", errors: ["ci.yml does not compile"])

    #expect(try !r.mayFailOnlyOnApproval())
  }

  @Test(arguments: ["PENDING", "SUCCESS", nil] as [String?])
  func aRollupThatDidNotFailHasNoCauseToFind(_ checks: String?) throws {
    let r = try FailedChecksReads(polled: 5)
    r.poller.prs["PR_7"]?.pr.checks = checks

    #expect(try !r.mayFailOnlyOnApproval())
  }

  // MARK: Failed requests

  @Test func aFailedReadKeepsTheApprovalCheckAndShowsTheOthersAsPending() throws {
    let r = try FailedChecksReads(polled: 5)
    r.cache(read: 4, FailedChecksReads.failed("SUCCESS"))

    r.poll(now: 5)

    try #require(r.count > 0)
    #expect(r.shown == FailedChecksReads.failed("SUCCESS", isOld: true))
  }

  @Test func aRepoWithoutApprovalChecksGetsNoGap() throws {
    let r = try FailedChecksReads(configured: false, polled: 5, answer: FailedChecksReads.answer())

    r.poll(now: 5)

    try #require(r.shown != nil)
    #expect(r.shown?.approval == nil)
  }

  // MARK: A read that the status read doesn't match

  @Test(arguments: [("head2", "FAILURE"), ("head1", "PENDING"), ("head1", "SUCCESS")])
  func aReadOfAnotherHeadOrRollupRequestsThePRAtTheNextPoll(_ head: String, _ rollup: String) throws {
    let r = try FailedChecksReads(polled: 5, answer: FailedChecksReads.answer(head: head, rollup: rollup))

    r.poll(now: 5)

    #expect(r.poller.queue.sync { r.poller.readRequests.nextPoll } == ["PR_7": .pending])
  }

  @Test(arguments: [
    ("a read that matches", true, "head1"), ("a repo without approval checks", false, "head2"),
  ])
  func otherReadsRequestNothing(_ label: String, _ configured: Bool, _ head: String) throws {
    let r = try FailedChecksReads(
      configured: configured, polled: 5, answer: FailedChecksReads.answer(head: head))

    r.poll(now: 5)

    try #require(r.count == 1)
    #expect(r.poller.queue.sync { r.poller.readRequests.nextPoll }.isEmpty, "\(label)")
  }
}
