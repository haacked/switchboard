import Foundation
import SwitchboardCore
import Testing
import os

@testable import SwitchboardService

private let signOff = "Team sign-off"

/// A poller whose one PR, acme/widgets#7 at head1, has a failed rollup. GitHub answers the failed checks query with
/// `answer`, and a request for both ends of the suites with `bothEnds`. It answers 502 in place of one that is nil. A
/// response in `errors`, which names a request by whether it asks for both ends, also has GraphQL errors.
private final class FailedChecksReads {
  let h: PollerHarness
  private let sent = OSAllocatedUnfairLock(initialState: [Bool]())

  init(
    configured: Bool = true, polled: Int64, answer: JSON? = nil, bothEnds: JSON? = nil, errors: [Bool] = []
  ) throws {
    h = try PollerHarness(approvalChecks: configured ? ["acme/widgets": [signOff]] : [:])
    var pr = cachePR()
    pr.checks = "FAILURE"
    h.poller.store(pr, comments: [], polled: polled)
    h.poller.client.transport = { [sent] req in
      let body = JSON.parse(String(decoding: req.httpBody ?? Data(), as: UTF8.self))
      if body?["query"]?.string == GitHub.failedChecksQuery {
        let asksBothEnds = body?["variables"]?["bothEnds"]?.bool == true
        sent.withLock { $0.append(asksBothEnds) }
        if let node = asksBothEnds ? bothEnds : answer {
          var response: [String: JSON] = ["data": ["rateLimit": ["cost": 1], "nodes": [node]]]
          if errors.contains(asksBothEnds) { response["errors"] = [["message": "Something went wrong"]] }
          return (200, [:], Data(JSON.object(response).text.utf8))
        }
      }
      return (502, [:], Data(#"{"message":"bad gateway"}"#.utf8))
    }
  }

  var poller: GitHubPoller { h.poller }
  /// Whether each request for the failed checks asked for both ends, in order.
  var requests: [Bool] { sent.withLock { $0 } }
  var count: Int { requests.count }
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
  func poll(now: Int64, all: Bool = false) {
    poller.queue.sync {
      var stats = GitHubPoller.Stats()
      _ = poller.readFailedChecks(all: all, now: now, stats: &stats)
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

  /// A suite of `workflow` with `runs`, given as names and conclusions.
  static func suite(
    _ id: Int, workflow: Int = 1, _ runs: [(name: String, conclusion: String)], status: String = "COMPLETED",
    conclusion: JSON = .null
  ) -> JSON {
    func nodes(_ runs: [(name: String, conclusion: String)]) -> JSON {
      .array(runs.map { ["name": .string($0.name), "conclusion": .string($0.conclusion), "isRequired": true] })
    }
    return [
      "databaseId": .number(Double(id)), "app": ["databaseId": 1], "status": .string(status),
      "conclusion": conclusion,
      "workflowRun": ["event": "pull_request", "workflow": ["databaseId": .number(Double(workflow))]],
      "all": ["pageInfo": ["hasNextPage": false], "nodes": nodes(runs)],
      "checkRuns": ["nodes": nodes(runs.filter { $0.conclusion == "FAILURE" })],
    ]
  }

  static let signOffSuite = suite(1, [(signOff, "FAILURE"), ("Lint", "SUCCESS")])

  /// The PR node of a response that lists `suites`, and `last` when the request asked for both ends. By default the
  /// approval check is the only failure and one other check passed. The counts are those
  /// of `commit`, every suite of the commit, or of the listed suites when it is nil.
  static func answer(
    head: String = "head1", rollup: String = "FAILURE", suites: [JSON] = [signOffSuite], last: [JSON]? = nil,
    commit counted: [JSON]? = nil
  ) -> JSON {
    let counted = counted ?? suites
    let conclusions = counted.flatMap { $0["all"]?["nodes"]?.array ?? [] }.compactMap {
      $0["conclusion"]?.string
    }
    let counts = Dictionary(conclusions.map { ($0, 1) }, uniquingKeysWith: +).sorted { $0.key < $1.key }
    var commit: [String: JSON] = [
      "oid": .string(head), "status": .null,
      "statusCheckRollup": [
        "state": .string(rollup),
        "contexts": [
          "checkRunCountsByState": .array(
            counts.map { ["state": .string($0.key), "count": .number(Double($0.value))] }),
          "statusContextCountsByState": [],
        ],
      ],
      "checkSuites": ["totalCount": .number(Double(counted.count)), "nodes": .array(suites)],
    ]
    if let last { commit["lastSuites"] = ["nodes": .array(last)] }
    return ["id": "PR_7", "commits": ["nodes": [["commit": .object(commit)]]]]
  }

  /// A response for a commit with the suites `ids`, which lists the first 100, and the last 100 when `bothEnds`. Suite
  /// 1 is `signOffSuite`, and each other suite is of its own workflow and passed, unless `changed` has a suite with
  /// its id.
  static func large(_ ids: [Int], bothEnds: Bool, changed: [JSON] = []) -> JSON {
    let all = ids.map { id in
      changed.first { $0["databaseId"]?.int == id }
        ?? (id == 1 ? signOffSuite : suite(id, workflow: 1000 + id, [("Unit tests", "SUCCESS")]))
    }
    return answer(suites: Array(all.prefix(100)), last: bothEnds ? Array(all.suffix(100)) : nil, commit: all)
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

  // MARK: Commits with more than 100 suites

  @Test func aCommitWithMoreThan100SuitesTakesARequestForBothEnds() throws {
    let ids = Array(1...101)
    let r = try FailedChecksReads(
      polled: 5, answer: FailedChecksReads.large(ids, bothEnds: false),
      bothEnds: FailedChecksReads.large(ids, bothEnds: true))

    r.poll(now: 5)

    #expect(r.requests == [false, true])
    #expect(r.shown == FailedChecksReads.failed("SUCCESS"))
  }

  @Test(
    arguments: [
      ("100 suites", true, 100, ApprovalGap(checks: [signOff], others: "SUCCESS")),
      ("more suites than both ends hold", true, 201, nil),
      ("a repo without approval checks", false, 101, nil),
    ] as [(String, Bool, Int, ApprovalGap?)])
  func oneRequestReadsACommitWhoseEndsCannotChangeTheGap(
    _ label: String, _ configured: Bool, _ suites: Int, _ gap: ApprovalGap?
  ) throws {
    let ids = Array(1...suites)
    let r = try FailedChecksReads(
      configured: configured, polled: 5, answer: FailedChecksReads.large(ids, bothEnds: false),
      bothEnds: FailedChecksReads.large(ids, bothEnds: true))

    r.poll(now: 5)

    #expect(r.requests == [false], "\(label)")
    #expect(r.poller.failedChecks["PR_7"]?.read == 5, "\(label)")
    #expect(r.shown?.approval == gap, "\(label)")
  }

  /// In the first response, a workflow run that is still going replaces the cancelled one. It has failed by the second
  /// response, without a check run, so the counts stay the same.
  @Test func aSuiteThatChangedBetweenTheRequestsIsReadFromTheSecondResponseOnly() throws {
    func response(bothEnds: Bool, _ status: String, _ conclusion: JSON) -> JSON {
      let cancelled = FailedChecksReads.suite(50, [("Lint", "CANCELLED")])
      let replacement = FailedChecksReads.suite(60, [], status: status, conclusion: conclusion)
      return FailedChecksReads.large(Self.large, bothEnds: bothEnds, changed: [cancelled, replacement])
    }
    let r = try FailedChecksReads(
      polled: 5, answer: response(bothEnds: false, "IN_PROGRESS", .null),
      bothEnds: response(bothEnds: true, "COMPLETED", "FAILURE"))

    r.poll(now: 5)

    try #require(r.requests == [false, true])
    #expect(r.shown?.failed.map(\.name) == [signOff])
    #expect(r.shown?.approval == nil)
  }

  /// The control for the test above.
  @Test func aReplacementThatIsStillGoingInTheSecondResponseGivesAGap() throws {
    let changed = [
      FailedChecksReads.suite(50, [("Lint", "CANCELLED")]), FailedChecksReads.suite(60, [], status: "IN_PROGRESS"),
    ]
    let r = try FailedChecksReads(
      polled: 5, answer: FailedChecksReads.large(Self.large, bothEnds: false, changed: changed),
      bothEnds: FailedChecksReads.large(Self.large, bothEnds: true, changed: changed))

    r.poll(now: 5)

    #expect(r.shown?.approval == ApprovalGap(checks: [signOff], others: "PENDING"))
  }

  /// The first response of a commit with two suites. An error left the approval check's failed runs null, so the
  /// response lists only the failure of Lint.
  static let partial: JSON = {
    var approval = FailedChecksReads.signOffSuite.object ?? [:]
    approval["checkRuns"] = .null
    return FailedChecksReads.answer(suites: [.object(approval), FailedChecksReads.suite(2, [("Lint", "FAILURE")])])
  }()
  static let large = Array(1...101)

  @Test(
    arguments: [
      ("the first response has errors", true, partial, nil, [false], [false], true),
      (
        "the first response has errors, and a second one would have none", true,
        FailedChecksReads.large(large, bothEnds: false), FailedChecksReads.large(large, bothEnds: true), [false],
        [false], true
      ),
      (
        "the response for both ends has errors", true, FailedChecksReads.large(large, bothEnds: false),
        FailedChecksReads.large(large, bothEnds: true), [true], [false, true], true
      ),
      (
        "GitHub answers the request for both ends with a 502", true, FailedChecksReads.large(large, bothEnds: false),
        nil, [], [false, true], true
      ),
      (
        "the first response has errors, in a repo without approval checks", false, partial, nil, [false], [false], false
      ),
    ] as [(String, Bool, JSON, JSON?, [Bool], [Bool], Bool)])
  func aResponseWithErrorsKeepsTheLastReadInARepoWithApprovalChecks(
    _ label: String, _ configured: Bool, _ answer: JSON, _ bothEnds: JSON?, _ errors: [Bool], _ requests: [Bool],
    _ keeps: Bool
  ) throws {
    let r = try FailedChecksReads(
      configured: configured, polled: 5, answer: answer, bothEnds: bothEnds, errors: errors)
    r.cache(read: 4, FailedChecksReads.lintFailed)

    r.poll(now: 5, all: true)

    #expect(r.requests == requests, "\(label)")
    #expect(r.poller.failedChecks["PR_7"]?.read == (keeps ? 4 : 5), "\(label)")
    #expect(r.shown?.failed.map(\.name) == (keeps ? ["Lint", signOff] : ["Lint"]), "\(label)")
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
