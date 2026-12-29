import Foundation
import SwitchboardCore
import Testing
import os

@testable import SwitchboardService

private let signOff = "Team sign-off"

/// A poller whose one PR, acme/widgets#7 at head1, has a failed rollup. GitHub answers the failed checks query with
/// `answer`, and a later page with the entry of `laterPages` for its cursor. It answers a page that has neither with a
/// 502.
private final class FailedChecksReads {
  let h: PollerHarness
  private let requests = OSAllocatedUnfairLock(initialState: [String?]())

  init(configured: Bool = true, polled: Int64, answer: JSON? = nil, laterPages: [String: JSON] = [:]) throws {
    h = try PollerHarness(approvalChecks: configured ? ["acme/widgets": [signOff]] : [:])
    var pr = cachePR()
    pr.checks = "FAILURE"
    h.poller.store(pr, comments: [], polled: polled)
    h.poller.client.transport = { [requests] req in
      let body = JSON.parse(String(decoding: req.httpBody ?? Data(), as: UTF8.self))
      if body?["query"]?.string == GitHub.failedChecksQuery {
        let cursor = body?["variables"]?["after"]?.string
        requests.withLock { $0.append(cursor) }
        let page = if let cursor { laterPages[cursor] } else { answer }
        if let page {
          let response: JSON = ["data": ["rateLimit": ["cost": 1], "nodes": [page]]]
          return (200, [:], Data(response.text.utf8))
        }
      }
      return (502, [:], Data(#"{"message":"bad gateway"}"#.utf8))
    }
  }

  var poller: GitHubPoller { h.poller }
  /// The cursor of each request for the failed checks, in order. The first page has none.
  var cursors: [String?] { requests.withLock { $0 } }
  var count: Int { cursors.count }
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

  /// A suite of workflow 1 with `runs`, given as names and conclusions.
  static func suite(_ id: Int, _ runs: [(name: String, conclusion: String)]) -> JSON {
    func nodes(_ runs: [(name: String, conclusion: String)]) -> JSON {
      .array(
        runs.map { ["name": .string($0.name), "conclusion": .string($0.conclusion), "isRequired": true] })
    }
    return [
      "databaseId": .number(Double(id)), "app": ["databaseId": 1], "status": "COMPLETED", "conclusion": .null,
      "workflowRun": ["event": "pull_request", "workflow": ["databaseId": 1]],
      "all": ["pageInfo": ["hasNextPage": false], "nodes": nodes(runs)],
      "checkRuns": ["nodes": nodes(runs.filter { ["FAILURE", "TIMED_OUT"].contains($0.conclusion) })],
    ]
  }

  static let signOffSuite = suite(1, [(signOff, "FAILURE"), ("Lint", "SUCCESS")])
  static let passingSuite = suite(2, [("Unit tests", "SUCCESS")])

  /// A page of a response, by default the only one, in which the approval check is the only failure and one other check
  /// passed. `next` is the cursor of the page after it. Without `suites`, the page's suites are null, as after a field
  /// error.
  static func answer(
    head: String = "head1", rollup: String = "FAILURE", suites: [JSON]? = [signOffSuite],
    counts: [String: Int] = ["FAILURE": 1, "SUCCESS": 1], failedStatus: String? = nil, next: String? = nil,
    suiteCount: Int = 1
  ) -> JSON {
    let runCounts = counts.sorted { $0.key < $1.key }.map { count -> JSON in
      ["state": .string(count.key), "count": .number(Double(count.value))]
    }
    let status: JSON =
      failedStatus.map { ["contexts": [["context": .string($0), "state": "FAILURE"]]] } ?? .null
    let commit: JSON = [
      "oid": .string(head), "status": status,
      "statusCheckRollup": [
        "state": .string(rollup),
        "contexts": [
          "checkRunCountsByState": .array(runCounts),
          "statusContextCountsByState": failedStatus == nil ? [] : [["state": "FAILURE", "count": 1]],
        ],
      ],
      "checkSuites": suites.map { suites -> JSON in
        [
          "totalCount": .number(Double(suiteCount)),
          "pageInfo": ["hasNextPage": .bool(next != nil), "endCursor": next.map(JSON.string) ?? .null],
          "nodes": .array(suites),
        ]
      } ?? .null,
    ]
    return ["id": "PR_7", "commits": ["nodes": [["commit": commit]]]]
  }

  /// Pages 2 to `last`, by cursor. Each lists a suite that passed, and the last one points to a page after it when
  /// `isCut`.
  static func passingPages(to last: Int, isCut: Bool) -> [String: JSON] {
    Dictionary(
      uniqueKeysWithValues: (2...last).map { page -> (String, JSON) in
        let next = page < last || isCut ? "page\(page + 1)" : nil
        return ("page\(page)", answer(suites: [suite(page, [("Unit tests", "SUCCESS")])], next: next))
      })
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

  // MARK: Commits with more suites than one page lists

  /// A first page after which a gap is still possible, or not.
  struct FirstPage: Sendable, CustomTestStringConvertible {
    let testDescription: String
    var configured = true
    let answer: JSON
  }

  static let openFirstPages: [FirstPage] = [
    FirstPage(
      testDescription: "the approval check's failed run",
      answer: FailedChecksReads.answer(next: "page2", suiteCount: 500)),
    FirstPage(
      testDescription: "the approval check's failed status",
      answer: FailedChecksReads.answer(
        suites: [FailedChecksReads.passingSuite], counts: ["SUCCESS": 1], failedStatus: signOff, next: "page2")),
    FirstPage(
      testDescription: "a failed run counted and not listed",
      answer: FailedChecksReads.answer(suites: [FailedChecksReads.passingSuite], next: "page2")),
  ]

  @Test(arguments: ApprovalCheckPollerTests.openFirstPages)
  func theNextPageIsReadWhileAGapIsPossible(_ page: FirstPage) throws {
    let r = try FailedChecksReads(
      polled: 5, answer: page.answer, laterPages: FailedChecksReads.passingPages(to: 2, isCut: false))

    r.poll(now: 5)

    #expect(r.cursors == [nil, "page2"])
  }

  static let settledFirstPages: [FirstPage] = [
    FirstPage(
      testDescription: "a repo without approval checks", configured: false,
      answer: FailedChecksReads.answer(next: "page2")),
    FirstPage(
      testDescription: "another failed run",
      answer: FailedChecksReads.answer(
        suites: [FailedChecksReads.suite(1, [(signOff, "FAILURE"), ("Lint", "FAILURE")])], counts: ["FAILURE": 2],
        next: "page2")),
    FirstPage(
      testDescription: "another failed status",
      answer: FailedChecksReads.answer(failedStatus: "coverage", next: "page2")),
    FirstPage(
      testDescription: "only a cancelled run",
      answer: FailedChecksReads.answer(
        suites: [FailedChecksReads.suite(1, [("Lint", "CANCELLED")])], counts: ["CANCELLED": 1], next: "page2")),
    FirstPage(
      testDescription: "an approval check that timed out",
      answer: FailedChecksReads.answer(
        suites: [FailedChecksReads.suite(1, [(signOff, "TIMED_OUT")])], counts: ["TIMED_OUT": 1], next: "page2")),
    FirstPage(
      testDescription: "more suites than five pages hold",
      answer: FailedChecksReads.answer(next: "page2", suiteCount: 501)),
    FirstPage(
      testDescription: "a rollup that no longer fails",
      answer: FailedChecksReads.answer(rollup: "PENDING", next: "page2")),
  ]

  @Test(arguments: ApprovalCheckPollerTests.settledFirstPages)
  func noOtherPageIsReadWhenThereCanBeNoGap(_ page: FirstPage) throws {
    let r = try FailedChecksReads(
      configured: page.configured, polled: 5, answer: page.answer,
      laterPages: FailedChecksReads.passingPages(to: 2, isCut: false))

    r.poll(now: 5)

    #expect(r.cursors == [nil])
    #expect(r.poller.failedChecks["PR_7"]?.value.approval == nil)
  }

  @Test func aLastPageWithoutAnotherFailureGivesTheGap() throws {
    let r = try FailedChecksReads(
      polled: 5, answer: FailedChecksReads.answer(next: "page2"),
      laterPages: FailedChecksReads.passingPages(to: 2, isCut: false))

    r.poll(now: 5)

    #expect(r.shown == FailedChecksReads.failed("SUCCESS"))
  }

  @Test func aPassOfTheApprovalCheckOnTheNextPageGivesNoGap() throws {
    let r = try FailedChecksReads(
      polled: 5, answer: FailedChecksReads.answer(next: "page2"),
      laterPages: ["page2": FailedChecksReads.answer(suites: [FailedChecksReads.suite(2, [(signOff, "SUCCESS")])])])

    r.poll(now: 5)

    try #require(r.cursors == [nil, "page2"])
    try #require(r.shown != nil)
    #expect(r.shown?.approval == nil)
  }

  @Test func anotherFailureOnTheNextPageStopsTheReadAndIsShown() throws {
    let counts = ["FAILURE": 2, "SUCCESS": 1]
    let lint = FailedChecksReads.answer(
      suites: [FailedChecksReads.suite(2, [("Lint", "FAILURE")])], counts: counts, next: "page3")
    let r = try FailedChecksReads(
      polled: 5, answer: FailedChecksReads.answer(counts: counts, next: "page2"), laterPages: ["page2": lint])

    r.poll(now: 5)

    #expect(r.cursors == [nil, "page2"])
    #expect(r.shown?.failed.map(\.name).sorted() == ["Lint", signOff])
    #expect(r.shown?.approval == nil)
  }

  @Test(
    arguments: [
      ("a 502", [:]),
      (
        "another head",
        ["page2": FailedChecksReads.answer(head: "head2", suites: [FailedChecksReads.passingSuite])]
      ),
      (
        "another rollup state",
        ["page2": FailedChecksReads.answer(rollup: "PENDING", suites: [FailedChecksReads.passingSuite])]
      ),
      (
        "other counts",
        [
          "page2": FailedChecksReads.answer(
            suites: [FailedChecksReads.passingSuite], counts: ["FAILURE": 1, "SUCCESS": 2])
        ]
      ),
      ("no suites, after a field error", ["page2": FailedChecksReads.answer(suites: nil)]),
      (
        "another number of suites",
        ["page2": FailedChecksReads.answer(suites: [FailedChecksReads.passingSuite], suiteCount: 2)]
      ),
    ] as [(String, [String: JSON])])
  func aNextPageThatCannotBeUsedKeepsTheLastRead(_ label: String, _ laterPages: [String: JSON]) throws {
    let r = try FailedChecksReads(
      polled: 5, answer: FailedChecksReads.answer(next: "page2"), laterPages: laterPages)
    r.cache(read: 4, FailedChecksReads.failed("PENDING"))

    r.poll(now: 5)

    try #require(r.cursors.contains("page2"), "\(label)")
    #expect(r.poller.failedChecks["PR_7"]?.read == 4, "\(label)")
    #expect(r.shown == FailedChecksReads.failed("PENDING", isOld: true), "\(label)")
  }

  @Test(arguments: [("the last page", false), ("a page with more after it", true)])
  func aReadStopsAfterTheFifthPage(_ label: String, _ isCut: Bool) throws {
    let r = try FailedChecksReads(
      polled: 5, answer: FailedChecksReads.answer(next: "page2"),
      laterPages: FailedChecksReads.passingPages(to: isCut ? 9 : 5, isCut: isCut))

    r.poll(now: 5)

    #expect(r.cursors == [nil, "page2", "page3", "page4", "page5"], "\(label)")
    #expect(r.shown?.failed.map(\.name) == [signOff], "\(label)")
    #expect(r.shown?.approval == (isCut ? nil : ApprovalGap(checks: [signOff], others: "SUCCESS")), "\(label)")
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
