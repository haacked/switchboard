import Foundation
import SwitchboardCore
import Testing
import os

@testable import SwitchboardService

private let signOff = "Team sign-off"

/// A poller whose one PR, acme/widgets#7 at head1, has a failed rollup. GitHub answers the failed checks query with
/// `answer`, and a request for both ends of the suites with `bothEnds`. It answers 502 in place of one that is nil. A
/// response in `errors`, which names a request by whether it asks for both ends, also has GraphQL errors. The read at
/// `polled` follows one from 2 minutes before, so the PR's verdicts are settled, unless `firstRead` is true.
private final class FailedChecksReads {
  let h: PollerHarness
  private let sent = OSAllocatedUnfairLock(initialState: [Bool]())

  init(
    configured: Bool = true, polled: Int64, answer: JSON? = nil, bothEnds: JSON? = nil, errors: [Bool] = [],
    firstRead: Bool = false
  ) throws {
    h = try PollerHarness(approvalChecks: configured ? ["acme/widgets": [signOff]] : [:])
    var pr = cachePR()
    pr.checks = "FAILURE"
    if !firstRead { h.poller.store(pr, comments: [], polled: polled - 120_000) }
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
  func cache(read: Int64, _ value: FailedChecks, mark: CheckMark? = nil, base: String? = "main") {
    poller.failedChecks["PR_7"] = CachedFailedChecks(
      head: "head1", checks: "FAILURE", read: read, value: value, mark: mark, base: base)
  }

  /// Caches a status read of the PR, whose rollup still fails.
  func readStatus(
    at polled: Int64, mark: CheckMark?, head: String = "head1", verdicts: [Review] = [], base: String = "main",
    partial: Bool = false
  ) {
    var pr = cachePR(base: base)
    pr.verdicts = verdicts
    pr.headSha = head
    pr.checks = "FAILURE"
    poller.store(pr, comments: [], polled: polled, checkMark: mark, partial: partial)
  }

  /// The failed checks part of a poll at `now`.
  func poll(now: Int64, all: Bool = false) {
    poller.queue.sync {
      var stats = GitHubPoller.Stats()
      _ = poller.readFailedChecks(all: all, now: now, stats: &stats)
      poller.applyFailedChecks()
    }
  }

  /// A status read at `now`, then the failed checks part of that poll.
  func pollWithStatus(at now: Int64, mark: CheckMark?, verdicts: [Review] = []) {
    readStatus(at: now, mark: mark, verdicts: verdicts)
    poll(now: now)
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

  /// The suites as GitHub gives them to a query that asks for `updatedAt`.
  static func updated(_ suites: [JSON], at time: String = "2026-10-20T08:00:00Z") -> [JSON] {
    suites.map { .object(($0.object ?? [:]).merging(["updatedAt": .string(time)]) { $1 }) }
  }

  static func commit(_ node: JSON) -> JSON { node["commits"]?["nodes"]?.array?.first?["commit"] ?? .null }

  /// The mark of the commit whose suites are `signOffSuite`, last updated at `time`.
  static func mark(at time: String = "2026-10-20T08:00:00Z") -> CheckMark? {
    CheckMark(commit: commit(answer(suites: updated([signOffSuite], at: time))))
  }

  static let signOffSuite = suite(1, [(signOff, "FAILURE"), ("Lint", "SUCCESS")])

  /// The PR node of a response that lists `suites`, and `last` when the request asked for both ends. By default the
  /// approval check is the only failure and one other check passed. The counts are those
  /// of `commit`, every suite of the commit, or of the listed suites when it is nil.
  static func answer(
    head: String = "head1", rollup: String = "FAILURE", suites: [JSON] = [signOffSuite], last: [JSON]? = nil,
    commit counted: [JSON]? = nil, base: String? = "main"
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
    return [
      "id": "PR_7", "baseRefName": base.map { .string($0) } ?? .null,
      "commits": ["nodes": [["commit": .object(commit)]]],
    ]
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

  // MARK: Check marks

  static let mark = FailedChecksReads.mark()
  static let rerunMark = FailedChecksReads.mark(at: "2026-10-20T09:00:00Z")

  @Test(
    arguments: [
      ("equal marks", mark, mark, 0), ("different marks", mark, rerunMark, 1),
      ("no mark in the failed checks read", nil, mark, 1), ("no mark in the status read", mark, nil, 1),
      ("no mark in either", nil, nil, 1),
    ] as [(String, CheckMark?, CheckMark?, Int)])
  func onlyEqualMarksSaveTheReadAfterAStatusRead(
    _ label: String, _ cached: CheckMark?, _ status: CheckMark?, _ requests: Int
  ) throws {
    try #require(Self.mark != nil && Self.rerunMark != nil && Self.mark != Self.rerunMark)
    let r = try FailedChecksReads(polled: 4, answer: FailedChecksReads.answer())
    r.cache(read: 4, FailedChecksReads.failed("SUCCESS"), mark: cached)
    r.readStatus(at: 5, mark: status)

    r.poll(now: 5)

    #expect(r.count == requests, "\(label)")
  }

  /// The approval check still fails after one of two owners approves or an approval is dismissed. It changes the owners
  /// in its text a little later, which no mark shows.
  @Test(
    arguments: [
      ("the same old approval", [approval], [approval], 0), ("a new approval", [], [approval], 1),
      ("a dismissed approval that GitHub drops", [approval], [], 1),
      ("a dismissed approval that GitHub keeps", [approval], [dismissal], 1),
      ("the same page of 19 verdicts", page(19), page(19), 0),
      ("the same full page of verdicts, which can leave one out", page(20), page(20), 1),
    ] as [(String, [Review], [Review], Int)])
  func aChangedVerdictTakesAReadDespiteEqualMarks(
    _ label: String, _ before: [Review], _ after: [Review], _ requests: Int
  ) throws {
    let r = try FailedChecksReads(polled: 1_000, answer: FailedChecksReads.answer())
    r.readStatus(at: 1_000, mark: Self.mark, verdicts: before)
    r.cache(read: 121_000, FailedChecksReads.failed("SUCCESS"), mark: Self.mark)

    r.pollWithStatus(at: 151_000, mark: Self.mark, verdicts: after)

    #expect(r.count == requests, "\(label)")
  }

  static let approval = Review(author: "alice", state: "APPROVED", submittedAt: "2026-10-20T08:00:00Z")
  static func page(_ count: Int) -> [Review] {
    (0..<count).map { Review(author: "reviewer\($0)", state: "APPROVED", submittedAt: "2026-10-20T08:00:00Z") }
  }
  static let dismissal = Review(author: "alice", state: "DISMISSED", submittedAt: "2026-10-20T08:00:00Z")

  /// The answer's text can still be from before the dismissal, so reads go on for 2 minutes after the first one.
  @Test func readsGoOnUntilTheApprovalChecksTextSettles() throws {
    let suites = FailedChecksReads.updated([FailedChecksReads.signOffSuite])
    let r = try FailedChecksReads(polled: 1_000, answer: FailedChecksReads.answer(suites: suites))
    r.readStatus(at: 1_000, mark: Self.mark, verdicts: [Self.approval])
    r.cache(read: 121_000, FailedChecksReads.failed("SUCCESS"), mark: Self.mark)

    for now: Int64 in [151_000, 181_000, 270_999, 271_000] { r.pollWithStatus(at: now, mark: Self.mark) }
    #expect(r.count == 4)
    r.pollWithStatus(at: 301_000, mark: Self.mark)
    #expect(r.count == 4)
  }

  /// The last read was at 1 s and its verdicts settled at 61 s. A read at 31 s that can't show that no verdict changed
  /// settles at 151 s. GitHub gives no time for a dismissal, and a full page can leave out the verdict that changed.
  @Test(
    arguments: [
      ("no last read and no verdict", nil, [], 151_000),
      ("no last read and an old approval", nil, [approval], 151_000),
      ("no last read and a verdict without a time", nil, [undated], 151_000),
      ("no verdicts in both reads", [], [], 61_000), ("the same verdicts", [approval], [approval], 61_000),
      ("the same verdicts with their teams", [withTeams], [approval], 61_000),
      ("a new approval", [], [approval], 151_000),
      ("a dismissed approval that GitHub drops", [approval], [], 151_000),
      ("a dismissed approval that GitHub keeps", [approval], [dismissal], 151_000),
      ("the same page of 19 verdicts", page(19), page(19), 61_000),
      ("the same full page", page(20), page(20), 151_000),
      ("a full page after a page of 19", page(19), page(20), 151_000),
      ("a page of 19 after a full page", page(20), page(19), 151_000),
    ] as [(String, [Review]?, [Review], Int64)])
  func aReadKeepsTheSettledTimeOnlyWhenItShowsThatNoVerdictChanged(
    _ label: String, _ before: [Review]?, _ verdicts: [Review], _ settled: Int64
  ) {
    var pr = cachePR()
    pr.verdicts = verdicts
    let last = before.map { verdicts in
      var pr = cachePR()
      pr.verdicts = verdicts
      return GitHubPoller.CachedPR(pr: pr, comments: [], polled: 1_000, verdictsSettled: 61_000)
    }

    let found = GitHubPoller.CachedPR.verdictsSettled(pr, partial: false, after: last, polled: 31_000)
    #expect(found == settled, "\(label)")
  }

  /// GitHub answered a read with an error for the PR. A verdict list that the error left null reads as empty, so it
  /// equals the empty list of the other read.
  @Test(arguments: [(false, false, 61_000), (true, false, 151_000), (false, true, 151_000)] as [(Bool, Bool, Int64)])
  func aReadWithAnErrorNeverKeepsTheSettledTime(_ partial: Bool, _ lastPartial: Bool, _ settled: Int64) {
    let last = GitHubPoller.CachedPR(
      pr: cachePR(), comments: [], polled: 1_000, verdictsSettled: 61_000, partial: lastPartial)

    let found = GitHubPoller.CachedPR.verdictsSettled(cachePR(), partial: partial, after: last, polled: 31_000)

    #expect(found == settled)
  }

  /// The status read at 121 s had an error, so its empty verdict list can hide an approval. The approval check's text
  /// named that owner in the read that followed. A dismissal before the read at 151 s leaves a real empty list.
  @Test func aReadAfterAStatusReadWithAnErrorTakesAReadDespiteEqualMarks() throws {
    let suites = FailedChecksReads.updated([FailedChecksReads.signOffSuite])
    let r = try FailedChecksReads(polled: 1_000, answer: FailedChecksReads.answer(suites: suites))
    r.readStatus(at: 121_000, mark: nil, partial: true)
    r.poll(now: 121_000)
    try #require(r.count == 1)

    r.pollWithStatus(at: 151_000, mark: Self.mark)

    #expect(r.count == 2)
  }

  /// sbd can start just after a dismissal, when the approval check's text still names the reviewer.
  @Test func theFirstStatusReadOfAPRTrustsNoMarksFor2Minutes() throws {
    let suites = FailedChecksReads.updated([FailedChecksReads.signOffSuite])
    let r = try FailedChecksReads(polled: 1_000, answer: FailedChecksReads.answer(suites: suites), firstRead: true)
    r.poll(now: 1_000)
    try #require(r.count == 1)

    for now: Int64 in [31_000, 61_000, 91_000, 121_000] { r.pollWithStatus(at: now, mark: Self.mark) }
    #expect(r.count == 5)
    r.pollWithStatus(at: 151_000, mark: Self.mark)
    #expect(r.count == 5)
  }

  /// GitHub decides each check's `required` against the base branch, which no mark shows.
  @Test(
    arguments: [
      ("the same base branch", "main", "main", 0), ("another base branch", "stack-1", "main", 1),
      ("no base branch in the cached read", nil, "main", 1),
    ] as [(String, String?, String, Int)])
  func equalMarksSaveTheReadOnlyForTheSameBaseBranch(
    _ label: String, _ cached: String?, _ status: String, _ requests: Int
  ) throws {
    let r = try FailedChecksReads(polled: 4, answer: FailedChecksReads.answer())
    r.cache(read: 4, FailedChecksReads.failed("SUCCESS"), mark: Self.mark, base: cached)
    r.readStatus(at: 5, mark: Self.mark, base: status)

    r.poll(now: 5)

    #expect(r.count == requests, "\(label)")
  }

  @Test func theTeamsOfAVerdictAreNoChange() throws {
    var read = Self.approval
    read.teams = ["acme/platform"]
    let r = try FailedChecksReads(polled: 1_000)
    r.readStatus(at: 1_000, mark: Self.mark, verdicts: [read])
    r.readStatus(at: 31_000, mark: Self.mark, verdicts: [Self.approval])
    #expect(r.poller.prs["PR_7"]?.verdictsSettled == 121_000)
  }

  static let undated = Review(author: "bob", state: "APPROVED")
  static let withTeams: Review = {
    var review = approval
    review.teams = ["acme/platform"]
    return review
  }()

  /// GitHub would answer a request with a 502, which would leave the gap marked as old.
  @Test func equalMarksKeepTheGapCurrent() throws {
    let r = try FailedChecksReads(polled: 4)
    r.cache(read: 4, FailedChecksReads.failed("SUCCESS"), mark: Self.mark)
    r.readStatus(at: 5, mark: Self.mark)

    r.poll(now: 5)

    #expect(r.shown == FailedChecksReads.failed("SUCCESS"))
    #expect(r.poller.prs["PR_7"]?.pr.ciChecks == "SUCCESS")
  }

  @Test(arguments: [("equal marks", mark, false), ("no marks", nil, true)] as [(String, CheckMark?, Bool)])
  func onlyEqualMarksShowThatTheKnownFailureStillHolds(
    _ label: String, _ mark: CheckMark?, _ mayBeApproval: Bool
  ) throws {
    let r = try FailedChecksReads(polled: 4)
    r.cache(read: 4, FailedChecksReads.lintFailed, mark: mark)
    r.readStatus(at: 5, mark: mark)

    r.poll(now: 5)

    #expect(try r.mayFailOnlyOnApproval() == mayBeApproval, "\(label)")
  }

  /// Two commits can have checks that look the same.
  @Test func equalMarksOfAnotherHeadStillTakeARead() throws {
    let r = try FailedChecksReads(polled: 4, answer: FailedChecksReads.answer(head: "head2"))
    r.cache(read: 4, FailedChecksReads.lintFailed, mark: Self.mark)
    r.readStatus(at: 5, mark: Self.mark, head: "head2")

    r.poll(now: 5)

    #expect(r.count == 1)
    #expect(r.shown == FailedChecksReads.failed("SUCCESS"))
  }

  @Test(arguments: [("a changed mark", rerunMark), ("no mark", nil)] as [(String, CheckMark?)])
  func aStatusReadAfterAVerifiedOneCanStillTakeARead(_ label: String, _ mark: CheckMark?) throws {
    let r = try FailedChecksReads(polled: 4, answer: FailedChecksReads.answer())
    r.cache(read: 4, FailedChecksReads.lintFailed, mark: Self.mark)
    r.readStatus(at: 5, mark: Self.mark)
    r.poll(now: 5)
    try #require(r.count == 0)

    r.readStatus(at: 6, mark: mark)
    r.poll(now: 6)

    #expect(r.count == 1, "\(label)")
    #expect(r.shown == FailedChecksReads.failed("SUCCESS"), "\(label)")
  }

  /// Two check runs that an app posts can cancel out, so equal marks alone never keep a read past the idle interval.
  @Test func repeatedEqualMarksStillTakeAReadOnceEachIdleInterval() throws {
    let r = try FailedChecksReads(
      polled: 1_000,
      answer: FailedChecksReads.answer(suites: FailedChecksReads.updated([FailedChecksReads.signOffSuite])))
    let idleMs = r.poller.settings.idleMs
    r.cache(read: 1_000, FailedChecksReads.lintFailed, mark: Self.mark)

    for now in [1_000 + idleMs / 3, 1_000 + idleMs / 3 * 2, 1_000 + idleMs - 1] {
      r.pollWithStatus(at: now, mark: Self.mark)
    }
    #expect(r.count == 0)
    r.pollWithStatus(at: 1_000 + idleMs, mark: Self.mark)
    #expect(r.count == 1)
    #expect(r.shown == FailedChecksReads.failed("SUCCESS"))
    r.pollWithStatus(at: 1_000 + idleMs * 2 - 1, mark: Self.mark)
    #expect(r.count == 1)
  }

  /// GitHub answers each request with a 502, so nothing shows that the gap still holds after the idle interval.
  @Test func aFailedIdleReadEndsTheTrustInEqualMarks() throws {
    let r = try FailedChecksReads(polled: 1_000)
    r.cache(read: 1_000, FailedChecksReads.failed("SUCCESS"), mark: Self.mark)
    let idle = 1_000 + r.poller.settings.idleMs

    r.pollWithStatus(at: idle, mark: Self.mark)
    let requests = r.count
    #expect(requests > 0)
    #expect(r.shown == FailedChecksReads.failed("SUCCESS", isOld: true))

    r.pollWithStatus(at: idle + 1, mark: Self.mark)
    #expect(r.count > requests)
  }

  /// The mark and the base branch come from the same response as the failed checks, so the next status read can match
  /// them. A response without a base branch matches no status read.
  @Test(arguments: [("main", 1), (nil, 2)] as [(String?, Int)])
  func aReadKeepsTheMarkAndTheBaseBranchOfItsOwnResponse(_ base: String?, _ requests: Int) throws {
    let suites = FailedChecksReads.updated([FailedChecksReads.signOffSuite])
    let r = try FailedChecksReads(polled: 5, answer: FailedChecksReads.answer(suites: suites, base: base))
    r.poll(now: 5)
    try #require(r.count == 1)

    r.readStatus(at: 6, mark: Self.mark)
    r.poll(now: 6)

    #expect(r.count == requests)
    #expect(r.shown == FailedChecksReads.failed("SUCCESS"))
  }

  /// The PR's head, rollup, marks, and verdicts stay the same when its base branch changes.
  @Test func aRetargetedPRTakesAReadDespiteEqualMarks() throws {
    let suites = FailedChecksReads.updated([FailedChecksReads.signOffSuite])
    let r = try FailedChecksReads(polled: 5, answer: FailedChecksReads.answer(suites: suites))
    r.poll(now: 5)
    r.pollWithStatus(at: 6, mark: Self.mark)
    try #require(r.count == 1)

    r.readStatus(at: 7, mark: Self.mark, base: "release")
    r.poll(now: 7)

    #expect(r.count == 2)
  }

  /// A status read lists 100 suites, so it can't show whether another suite changed.
  @Test func aCommitWithMoreThan100SuitesIsReadAfterEachStatusRead() throws {
    func response(bothEnds: Bool) -> JSON {
      let suites = Self.large.map { FailedChecksReads.suite($0, workflow: 1000 + $0, [("Unit tests", "SUCCESS")]) }
      let changed = FailedChecksReads.updated([FailedChecksReads.signOffSuite] + suites.dropFirst())
      return FailedChecksReads.large(Self.large, bothEnds: bothEnds, changed: changed)
    }
    let r = try FailedChecksReads(polled: 5, answer: response(bothEnds: false), bothEnds: response(bothEnds: true))
    r.poll(now: 5)
    try #require(r.requests == [false, true])

    r.readStatus(at: 6, mark: CheckMark(commit: FailedChecksReads.commit(response(bothEnds: false))))
    r.poll(now: 6)

    #expect(r.requests == [false, true, false, true])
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

  /// The PR was retargeted between the status read and the failed checks read. The read holds what GitHub shows now,
  /// and the next status read shows the new base branch.
  @Test(arguments: [true, false])
  func aReadAgainstAnotherBaseBranchShowsAndRequestsThePRAtTheNextPoll(_ configured: Bool) throws {
    let r = try FailedChecksReads(
      configured: configured, polled: 5, answer: FailedChecksReads.answer(base: "stack-1"))

    r.poll(now: 5)

    try #require(r.count == 1)
    #expect(r.shown?.failed.map(\.name) == [signOff])
    #expect(r.poller.queue.sync { r.poller.readRequests.nextPoll } == ["PR_7": .pending])
  }

  /// A retarget does not change which runs failed or were cancelled. GitHub answers the read against the new base
  /// branch with a 502, and sbd takes no such read of a PR that ended. The `ci` wait reads this value.
  @Test(arguments: [PRState.open, .merged, .closed])
  func aReadFromBeforeARetargetStaysUntilANewOne(_ state: PRState) throws {
    let r = try FailedChecksReads(configured: false, polled: 5)
    r.poller.prs["PR_7"]?.pr.state = state
    let cancelled = FailedChecks(failed: [], onlyCancelled: true)
    r.cache(read: 4, cancelled, base: "stack-1")

    r.poll(now: 5)
    r.poller.pruneFailedChecks(keeping: [])
    r.poller.applyFailedChecks()

    #expect((r.count > 0) == (state == .open))
    #expect(r.poller.failedChecks["PR_7"]?.value == cancelled)
    #expect(r.shown == cancelled)
  }

  /// The status read shows another base branch than the cached read's, in a repo without approval checks too.
  @Test(arguments: [true, false])
  func aStatusReadWithAnotherBaseBranchTakesARead(_ configured: Bool) throws {
    let r = try FailedChecksReads(configured: configured, polled: 5, answer: FailedChecksReads.answer())
    r.cache(read: 4, FailedChecksReads.lintFailed, base: "stack-1")

    r.poll(now: 5)

    #expect(r.count == 1)
    #expect(r.shown?.failed.map(\.name) == [signOff])
  }

  /// The event log holds no base branch, and its read still shows on the PR.
  @Test func aReadWithoutABaseBranchStillShowsOnThePR() throws {
    let r = try FailedChecksReads(configured: false, polled: 5)
    r.cache(read: 5, FailedChecksReads.lintFailed, base: nil)

    r.poll(now: 5)

    #expect(r.count == 0)
    #expect(r.shown == FailedChecksReads.lintFailed)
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

/// A poller that runs whole polls. Each session names one PR, and GitHub answers a status read with `statusNode` of
/// each PR and a failed checks read with `failedChecks`. It answers any other request with a 502.
private final class MarkedPolls {
  struct StatusRead {
    var ids: [String]
    var asksForMarks: Bool
  }

  let h: PollerHarness
  private let statusLog = OSAllocatedUnfairLock(initialState: [StatusRead]())
  private let failedLog = OSAllocatedUnfairLock(initialState: 0)

  init(
    _ prs: [PullRequest], waits: [Wait] = [], pollSeconds: Double = 0, failedChecks: JSON? = nil,
    statusErrors: JSON? = nil,
    statusNode: @escaping @Sendable (_ id: String, _ read: Int, _ asksForMarks: Bool) -> JSON = { _, _, _ in .null }
  ) throws {
    h = try PollerHarness(pollSeconds: pollSeconds, approvalChecks: ["acme/widgets": [signOff]])
    h.service.queue.sync {
      for pr in prs {
        let id = "s-\(pr.id)"
        var s = Session(id: id, name: id, cwd: h.home.path, claudeSessionId: "uuid-\(id)", created: 0)
        s.started = true
        s.waits = waits
        var entry = Service.Entry(session: s)
        entry.facts.pr = pr
        h.service.entries[id] = entry
      }
    }
    h.poller.client.transport = { [statusLog, failedLog] req in
      let body = JSON.parse(String(decoding: req.httpBody ?? Data(), as: UTF8.self))
      var nodes: [JSON]?
      if body?["query"]?.string == GitHub.statusQuery {
        let ids = body?["variables"]?["ids"]?.array?.compactMap(\.string) ?? []
        let marks = body?["variables"]?["checkMarks"]?.bool == true
        let read = statusLog.withLock {
          $0.append(StatusRead(ids: ids, asksForMarks: marks))
          return $0.count
        }
        nodes = ids.map { statusNode($0, read, marks) }
      } else if body?["query"]?.string == GitHub.failedChecksQuery {
        failedLog.withLock { $0 += 1 }
        nodes = failedChecks.map { [$0] }
      }
      guard let nodes else { return (502, [:], Data(#"{"message":"bad gateway"}"#.utf8)) }
      var response: [String: JSON] = ["data": ["rateLimit": ["cost": 1], "nodes": .array(nodes)]]
      if let statusErrors, body?["query"]?.string == GitHub.statusQuery { response["errors"] = statusErrors }
      return (200, [:], Data(JSON.object(response).text.utf8))
    }
  }

  var statusReads: [StatusRead] { statusLog.withLock { $0 } }
  var failedReads: Int { failedLog.withLock { $0 } }
  /// The seconds between two reads of the PR that the last poll gave the audit.
  func publishedSeconds(_ id: String = "PR_7") -> Double? { h.poller.polledAt.withLock { $0[id]?.pollSeconds } }

  /// A status node of acme/widgets#7 at head1 that awaits a review and has passed its checks, with `fields` besides.
  static func statusNode(_ fields: [String: JSON] = [:]) -> JSON {
    let node: [String: JSON] = [
      "id": "PR_7", "number": 7, "state": "OPEN", "headRefName": "feature", "headRefOid": "head1",
      "baseRefName": "main", "body": "", "mergeCommit": .null, "mergeable": "MERGEABLE",
      "reviewDecision": "REVIEW_REQUIRED",
      "repository": ["nameWithOwner": "acme/widgets", "defaultBranchRef": ["name": "main"]],
      "commits": ["totalCount": 1, "nodes": [["commit": ["statusCheckRollup": ["state": "SUCCESS"]]]]],
    ]
    return .object(node.merging(fields) { $1 })
  }

  /// acme/widgets#7 as `statusNode()` gives it.
  static var awaiting: PullRequest {
    var pr = MarkedPolls.pr("PR_7", checks: "SUCCESS")
    pr.reviewDecision = .reviewRequired
    pr.reviewDecisionRead = true
    pr.mergeable = .mergeable
    return pr
  }

  static func pr(
    _ id: String, repo: String = "acme/widgets", checks: String? = "FAILURE", state: PRState = .open
  ) -> PullRequest {
    var pr = cachePR()
    pr.id = id
    pr.repo = repo
    pr.checks = checks
    pr.state = state
    return pr
  }

  /// Caches a status read of each PR from a second ago, and a read of its failed checks, which has a mark when `marked`.
  /// The status read follows one from 2 minutes before, so the PR's verdicts are settled, unless `firstRead` is true.
  func readBefore(_ prs: [PullRequest], marked: Bool = true, firstRead: Bool = false) throws {
    let mark = marked ? try #require(FailedChecksReads.mark()) : nil
    let polled = nowMs() - 1_000
    for pr in prs {
      if !firstRead { h.poller.store(pr, comments: [], polled: polled - 120_000) }
      h.poller.store(pr, comments: [], polled: polled)
      h.poller.failedChecks[pr.id] = CachedFailedChecks(
        head: pr.headSha, checks: pr.checks, read: polled, value: FailedChecksReads.failed("SUCCESS"), mark: mark,
        base: pr.base)
    }
  }
}

@Suite struct TurnEndPollTests {
  /// An ordinary turn sets no wait. The PR's last read is too recent for the review rate.
  @Test(arguments: [(60_000, 1), (16 * 60_000, 0), (nil, 0)] as [(Int64?, Int)])
  func aPRThatAwaitsAReviewPollsFasterAfterATurnOfItsSession(_ endedAgo: Int64?, _ reads: Int) throws {
    var pr = MarkedPolls.pr("PR_7", checks: "SUCCESS")
    pr.reviewDecision = .reviewRequired
    let p = try MarkedPolls([pr], pollSeconds: 30)
    try #require(GitHub.onlyAwaitsReview(pr, needs: []))
    let now = nowMs()
    p.h.poller.store(pr, comments: [], polled: now - 45_000)
    p.h.service.queue.sync {
      p.h.service.entries["s-PR_7"]!.facts.lastTurnEnd = endedAgo.map { now - $0 }
    }

    _ = p.h.poller.poll(all: false)

    #expect(p.statusReads.count == reads)
    #expect(p.publishedSeconds() == (reads == 1 ? 30 : 120))
  }
}

/// The interval that a poll gives the audit for each PR, which `Service.summary` compares the read's age with.
@Suite struct PublishedIntervalTests {
  /// The poller schedules its reads from the status read as GitHub gave it. The session's PR can show the
  /// mergeability of an earlier read.
  @Test(
    arguments: [
      ("a PR that only awaits a review", .mergeable, "SUCCESS", false, 120),
      ("unknown mergeability", .unknown, "SUCCESS", false, 30), ("a failed rollup", .mergeable, "FAILURE", false, 30),
      ("a read with an error", .mergeable, "SUCCESS", true, 30),
    ] as [(String, Mergeable, String, Bool, Double)])
  func aPollGivesTheIntervalOfThePRAsItReadIt(
    _ label: String, _ mergeable: Mergeable, _ checks: String, _ partial: Bool, _ seconds: Double
  ) throws {
    var pr = MarkedPolls.awaiting
    pr.mergeable = mergeable
    pr.checks = checks
    let p = try MarkedPolls([MarkedPolls.awaiting], pollSeconds: 30)
    p.h.poller.store(pr, comments: [], polled: nowMs() - 1_000, partial: partial)

    _ = p.h.poller.poll(all: false)

    try #require(p.statusReads.isEmpty)
    #expect(p.publishedSeconds() == seconds, "\(label)")
  }

  /// GitHub answers with the PR and an error on one of its fields, which reads as no checks.
  @Test(
    arguments: [
      ("no error", nil, false, 120), ("an error under the commits", ["nodes", 0, "commits"], true, 30),
      ("an unreadable trunkConfig", ["nodes", 0, "repository", "trunkConfig"], false, 120),
    ] as [(String, JSON?, Bool, Double)])
  func aStatusReadWithAnErrorForThePRIsPartial(
    _ label: String, _ path: JSON?, _ partial: Bool, _ seconds: Double
  ) throws {
    let errors: JSON? = path.map { [["message": "Something went wrong", "path": $0]] }
    let p = try MarkedPolls([MarkedPolls.awaiting], pollSeconds: 30, statusErrors: errors) { _, _, _ in
      MarkedPolls.statusNode()
    }

    _ = p.h.poller.poll(all: true)

    try #require(p.statusReads.count == 1)
    #expect(p.h.poller.prs["PR_7"]?.partial == partial, "\(label)")
    #expect(p.publishedSeconds() == seconds, "\(label)")
  }

  /// The poll resolves the PR's only wait, so the approved PR has nothing left that needs a read every 30 s.
  @Test func aWaitThatThePollResolvedNoLongerCounts() throws {
    let wait = Wait(id: "w1", kind: .approval, created: nowMs() - 60_000, then: .notify)
    let p = try MarkedPolls([MarkedPolls.awaiting], waits: [wait], pollSeconds: 30) { _, _, _ in
      MarkedPolls.statusNode(["reviewDecision": "APPROVED"])
    }
    p.h.poller.store(MarkedPolls.awaiting, comments: [], polled: nowMs() - 45_000)

    let poll = p.h.poller.poll(all: false)

    try #require(poll["resolved"]?.int == 1)
    #expect(p.publishedSeconds() == 300)
  }
}

/// Which status reads ask for check marks, and what a poll does with them.
@Suite struct CheckMarkPollTests {
  @Test(
    arguments: [
      ("a failed rollup in a repo with approval checks", MarkedPolls.pr("PR_7"), true),
      ("a passing rollup", MarkedPolls.pr("PR_7", checks: "SUCCESS"), false),
      ("a running rollup", MarkedPolls.pr("PR_7", checks: "PENDING"), false),
      ("a repo without approval checks", MarkedPolls.pr("PR_7", repo: "acme/gadgets"), false),
      ("a closed PR", MarkedPolls.pr("PR_7", state: .closed), false),
    ] as [(String, PullRequest, Bool)])
  func aStatusReadAsksForMarksOnlyWhenAPRNeedsOne(_ label: String, _ pr: PullRequest, _ asks: Bool) throws {
    let p = try MarkedPolls([pr])
    try p.readBefore([pr])

    _ = p.h.poller.poll(all: true)

    #expect(p.statusReads.map(\.asksForMarks) == [asks], "\(label)")
  }

  /// The PR's first status read came a second ago, so its verdicts count as changed then.
  @Test func aStatusReadAsksForNoMarksWhileTheVerdictsSettle() throws {
    let pr = MarkedPolls.pr("PR_7")
    let p = try MarkedPolls([pr])
    try p.readBefore([pr], firstRead: true)

    _ = p.h.poller.poll(all: true)

    #expect(p.statusReads.map(\.asksForMarks) == [false])
  }

  /// A check still ran at the last read of the failed checks, so a mark would have nothing to match.
  @Test func aStatusReadAsksForNoMarksWhenTheLastFailedChecksReadHasNone() throws {
    let pr = MarkedPolls.pr("PR_7")
    let p = try MarkedPolls([pr])
    try p.readBefore([pr], marked: false)

    _ = p.h.poller.poll(all: true)

    #expect(p.statusReads.map(\.asksForMarks) == [false])
  }

  /// The PR that needs a mark sorts last by id. A chunk holds 20 PRs.
  @Test func thePRsThatNeedAMarkShareTheFirstChunk() throws {
    let others = (10..<35).map { MarkedPolls.pr("PR_\($0)", checks: "SUCCESS") }
    let prs = others + [MarkedPolls.pr("PR_99")]
    let p = try MarkedPolls(prs)
    try p.readBefore(prs)

    _ = p.h.poller.poll(all: true)

    try #require(p.statusReads.count == 2)
    #expect(p.statusReads.map(\.asksForMarks) == [true, false])
    #expect(p.statusReads[0].ids.contains("PR_99"))
    #expect(p.statusReads.flatMap(\.ids).sorted() == prs.map(\.id).sorted())
  }

  /// Lint failed, so the approval check is not the only failure. The wait needs two reads that agree, and each needs a
  /// failed checks read as new as itself.
  @Test(
    arguments: [
      ("nothing changed", "2026-10-20T08:00:00Z", 1), ("a suite ran again", "2026-10-20T09:00:00Z", 2),
    ] as [(String, String, Int)])
  func aCIWaitSettlesFromAVerifiedRead(_ label: String, _ secondUpdate: String, _ failedReads: Int) throws {
    let suites = [
      FailedChecksReads.signOffSuite, FailedChecksReads.suite(2, workflow: 2, [("Lint", "FAILURE")]),
    ]
    let answer = FailedChecksReads.answer(suites: FailedChecksReads.updated(suites))
    let wait = Wait(id: "w1", kind: .ci, headSha: "head1", created: nowMs() - 2_000, then: .notify)
    let p = try MarkedPolls(
      [MarkedPolls.pr("PR_7")], waits: [wait], failedChecks: answer
    ) { id, read, asksForMarks in
      let time = read == 1 ? "2026-10-20T08:00:00Z" : secondUpdate
      let marked = FailedChecksReads.commit(
        FailedChecksReads.answer(suites: FailedChecksReads.updated(suites, at: time)))
      let commit: JSON = asksForMarks ? marked : ["statusCheckRollup": ["state": "FAILURE"]]
      return [
        "id": .string(id), "number": 7, "state": "OPEN", "headRefName": "feature", "headRefOid": "head1",
        "baseRefName": "main", "body": "", "mergeCommit": .null,
        "repository": ["nameWithOwner": "acme/widgets", "defaultBranchRef": ["name": "main"]],
        "commits": ["totalCount": 1, "nodes": [["commit": commit]]],
      ]
    }

    // The PR's verdicts settled before these polls.
    p.h.poller.store(MarkedPolls.pr("PR_7"), comments: [], polled: nowMs() - 200_000)

    let first = p.h.poller.poll(all: false)
    Thread.sleep(forTimeInterval: 0.01)
    let second = p.h.poller.poll(all: false)

    #expect(p.statusReads.map(\.asksForMarks) == [false, true], "\(label)")
    #expect(p.failedReads == failedReads, "\(label)")
    #expect(first["resolved"]?.int == 0, "\(label)")
    #expect(second["resolved"]?.int == 1, "\(label)")
  }
}
