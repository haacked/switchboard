import Foundation
import Testing

@testable import SwitchboardCore

private func suite(
  _ id: Int, status: String = "COMPLETED", conclusion: JSON = "SUCCESS", updatedAt: String = "2026-10-20T08:00:00Z"
) -> JSON {
  [
    "databaseId": .number(Double(id)), "status": .string(status), "conclusion": conclusion,
    "updatedAt": .string(updatedAt),
  ]
}

private func counts(_ pairs: [(String, Int)]) -> JSON {
  .array(pairs.map { ["state": .string($0.0), "count": .number(Double($0.1))] })
}

private func statusContexts(_ pairs: [(String, String)]) -> JSON {
  ["contexts": .array(pairs.map { ["context": .string($0.0), "state": .string($0.1)] })]
}

/// The head commit of a response: "Team sign-off" failed in suite 1, suite 2 passed, and so did one commit status.
private func commit(
  runs: [(String, Int)] = [("FAILURE", 1), ("SUCCESS", 3)], statuses: [(String, Int)] = [("SUCCESS", 1)],
  status: JSON = statusContexts([("Deploy preview", "SUCCESS")]),
  suites: [JSON] = [suite(1, conclusion: "FAILURE"), suite(2)], total: Int? = nil
) -> JSON {
  [
    "oid": .string(samplePRHead),
    "statusCheckRollup": [
      "state": "FAILURE",
      "contexts": ["checkRunCountsByState": counts(runs), "statusContextCountsByState": counts(statuses)],
    ],
    "status": status,
    "checkSuites": ["totalCount": .number(Double(total ?? suites.count)), "nodes": .array(suites)],
  ]
}

/// `json` with the value at `path` replaced, or its key removed when `value` is nil. A number in `path` is an index.
private func setting(_ path: ArraySlice<String>, of json: JSON, to value: JSON?) -> JSON {
  guard let key = path.first else { return value ?? .null }
  let rest = path.dropFirst()
  if let index = Int(key), case .array(var items) = json {
    items[index] = setting(rest, of: items[index], to: value)
    return .array(items)
  }
  var fields = json.object ?? [:]
  fields[key] = rest.isEmpty ? value : setting(rest, of: fields[key] ?? .null, to: value)
  return .object(fields)
}

/// The value that shows whether a commit's checks changed between two reads.
@Suite struct CheckMarkTests {
  // MARK: Commits without a mark

  static let neededFields = [
    "statusCheckRollup", "statusCheckRollup.contexts", "statusCheckRollup.contexts.checkRunCountsByState",
    "statusCheckRollup.contexts.checkRunCountsByState.0.state",
    "statusCheckRollup.contexts.checkRunCountsByState.0.count",
    "statusCheckRollup.contexts.statusContextCountsByState",
    "statusCheckRollup.contexts.statusContextCountsByState.0.state",
    "statusCheckRollup.contexts.statusContextCountsByState.0.count", "status", "status.contexts",
    "status.contexts.0.context", "status.contexts.0.state", "checkSuites", "checkSuites.totalCount",
    "checkSuites.nodes", "checkSuites.nodes.1.databaseId", "checkSuites.nodes.1.status",
    "checkSuites.nodes.1.updatedAt",
  ]

  /// The control for the tests below, which each change one thing about this commit.
  @Test func aCommitWhoseChecksAllEndedHasAMark() {
    #expect(CheckMark(commit: commit()) != nil)
  }

  @Test(arguments: CheckMarkTests.neededFields + ["checkSuites.nodes.1.conclusion"])
  func aMissingFieldGivesNoMark(_ path: String) {
    #expect(CheckMark(commit: setting(path.split(separator: ".").map(String.init)[...], of: commit(), to: nil)) == nil)
  }

  /// GitHub answers null for a field that it could not read. The commit has a status, so a null `status` is one too.
  @Test(arguments: CheckMarkTests.neededFields)
  func aNullFieldGivesNoMark(_ path: String) {
    #expect(
      CheckMark(commit: setting(path.split(separator: ".").map(String.init)[...], of: commit(), to: .null)) == nil)
  }

  @Test(arguments: [.null, [:]] as [JSON])
  func anEmptyCommitGivesNoMark(_ commit: JSON) {
    #expect(CheckMark(commit: commit) == nil)
  }

  @Test func aCommitWithMoreSuitesThanTheResponseListsHasNoMark() {
    #expect(CheckMark(commit: commit(total: 3)) == nil)
  }

  /// One check can fail while another starts again, which leaves the counts equal.
  @Test(arguments: ["IN_PROGRESS", "PENDING", "QUEUED", "REQUESTED", "WAITING", "A_STATE_THAT_SBD_DOES_NOT_KNOW"])
  func aCheckRunThatHasNotEndedGivesNoMark(_ state: String) {
    #expect(CheckMark(commit: commit(runs: [("FAILURE", 1), (state, 1)])) == nil)
  }

  @Test func aSuiteInProgressGivesNoMark() {
    let running = suite(2, status: "IN_PROGRESS", conclusion: .null)

    #expect(CheckMark(commit: commit(suites: [suite(1), running])) == nil)
  }

  // MARK: Commits with a mark

  @Test(arguments: [
    "ACTION_REQUIRED", "CANCELLED", "FAILURE", "NEUTRAL", "SKIPPED", "STALE", "STARTUP_FAILURE", "SUCCESS",
    "TIMED_OUT",
  ])
  func aCheckRunThatEndedKeepsTheMark(_ state: String) {
    #expect(CheckMark(commit: commit(runs: [(state, 1)])) != nil)
  }

  @Test(
    arguments: [
      ("a commit without commit statuses", commit(statuses: [], status: .null)),
      // An app that never reports leaves its suite queued with no check run.
      (
        "a queued suite without a conclusion",
        commit(suites: [suite(1), suite(2, status: "QUEUED", conclusion: .null)])
      ),
      ("a count of 0 for a running state", commit(runs: [("FAILURE", 1), ("IN_PROGRESS", 0)])),
      ("a commit without suites", commit(runs: [], suites: [])),
    ] as [(String, JSON)])
  func aCommitThatGitHubDescribesInFullHasAMark(_ label: String, _ commit: JSON) {
    #expect(CheckMark(commit: commit) != nil, "\(label)")
  }

  // MARK: Equality

  @Test func theOrderOfTheListsDoesNotMatter() throws {
    let names = [("Deploy preview", "SUCCESS"), ("License", "SUCCESS")]
    func mark(_ reversed: Bool) -> CheckMark? {
      func order<T>(_ items: [T]) -> [T] { reversed ? items.reversed() : items }
      return CheckMark(
        commit: commit(
          runs: order([("FAILURE", 1), ("SUCCESS", 3)]), statuses: [("SUCCESS", 2)],
          status: statusContexts(order(names)), suites: order([suite(1, conclusion: "FAILURE"), suite(2)])))
    }

    let listed = try #require(mark(false))
    let reversed = try #require(mark(true))
    #expect(listed == reversed)
  }

  static let later = "2026-10-20T09:00:00Z"

  /// Each commit differs from `commit()` as GitHub shows it after the change.
  @Test(
    arguments: [
      (
        "a new failure",
        commit(
          runs: [("FAILURE", 2), ("SUCCESS", 2)],
          suites: [suite(1, conclusion: "FAILURE"), suite(2, conclusion: "FAILURE", updatedAt: later)])
      ),
      ("a rerun that fixed the check", commit(runs: [("SUCCESS", 4)], suites: [suite(1, updatedAt: later), suite(2)])),
      (
        "one check fixed and another failed, with the same counts",
        commit(suites: [suite(1, updatedAt: later), suite(2, conclusion: "FAILURE", updatedAt: later)])
      ),
      (
        "the failure moves to another suite with no newer time",
        commit(suites: [suite(1), suite(2, conclusion: "FAILURE")])
      ),
      ("a rerun with the same result", commit(suites: [suite(1, conclusion: "FAILURE", updatedAt: later), suite(2)])),
      (
        "a suite that starts again and has no check run yet",
        commit(suites: [suite(1, status: "QUEUED", conclusion: .null, updatedAt: later), suite(2)])
      ),
      (
        "a new suite without a check run",
        commit(suites: [suite(1, conclusion: "FAILURE"), suite(2), suite(3, updatedAt: later)])
      ),
      // An app can post a completed check run without moving its suite's `updatedAt`.
      ("a check run that an app posted", commit(runs: [("FAILURE", 1), ("SUCCESS", 4)])),
      (
        "a commit status that failed",
        commit(
          statuses: [("FAILURE", 1)], status: statusContexts([("Deploy preview", "FAILURE")]))
      ),
      ("a commit status under another name", commit(status: statusContexts([("License", "SUCCESS")]))),
    ] as [(String, JSON)])
  func aChangeToTheChecksChangesTheMark(_ label: String, _ changed: JSON) throws {
    let before = try #require(CheckMark(commit: commit()))
    let after = try #require(CheckMark(commit: changed), "\(label)")

    #expect(before != after, "\(label)")
  }

  /// The counts of the commit statuses stay the same when two of them trade states.
  @Test func twoCommitStatusesThatTradeStatesChangeTheMark() throws {
    func mark(_ preview: String, _ license: String) -> CheckMark? {
      CheckMark(
        commit: commit(
          statuses: [("FAILURE", 1), ("SUCCESS", 1)],
          status: statusContexts([("Deploy preview", preview), ("License", license)])))
    }

    let before = try #require(mark("FAILURE", "SUCCESS"))
    let after = try #require(mark("SUCCESS", "FAILURE"))
    #expect(before != after)
  }

  // MARK: The two queries

  /// A PR that nobody reviewed, unless `reviewChanges` says otherwise.
  private static func node(_ id: String, _ commit: JSON, reviewChanges: JSON? = ["nodes": []]) -> JSON {
    var node: [String: JSON] = ["id": .string(id), "commits": ["nodes": [["commit": commit]]]]
    node["reviewChanges"] = reviewChanges
    return .object(node)
  }

  /// A mark must not take a time that it can't read for the 0 of a PR that nobody reviewed.
  @Test(
    arguments: [
      ("no review or dismissal", ["nodes": []], 0),
      ("a review", ["nodes": [["submittedAt": "2026-10-20T08:00:00Z"]]], 1_792_483_200_000),
      ("a dismissal", ["nodes": [["createdAt": "2026-10-20T08:00:00Z"]]], 1_792_483_200_000),
      ("a review that nobody submitted yet", ["nodes": [["submittedAt": .null]]], nil),
      ("an item of another type", ["nodes": [[:]]], nil), ("a null item", ["nodes": [.null]], nil),
      ("a time that sbd can't read", ["nodes": [["submittedAt": "yesterday"]]], nil),
      ("a list that an error left null", ["nodes": .null], nil), ("a null connection", .null, nil),
      ("no connection", nil, nil),
    ] as [(String, JSON?, Int64?)])
  func aStatusMarkHasTheTimeOfTheNewestReviewChange(_ label: String, _ changes: JSON?, _ time: Int64?) {
    let node = Self.node("PR_42", commit(), reviewChanges: changes)

    let mark = GitHub.parseCheckMarks(["data": ["nodes": [node]]])["PR_42"]

    #expect(mark?.reviewChangedAt == time, "\(label)")
    #expect(mark?.checks == (time == nil ? nil : CheckMark(commit: commit())), "\(label)")
  }

  /// The poller compares the mark of a status read with the mark of a failed checks read.
  @Test(
    arguments: [
      ("a commit with statuses", commit(), true),
      ("a commit without statuses", commit(statuses: [], status: .null), true),
      ("a running check", commit(runs: [("FAILURE", 1), ("IN_PROGRESS", 1)]), false),
    ] as [(String, JSON, Bool)])
  func bothQueriesGiveOneCommitTheSameMark(_ label: String, _ commit: JSON, _ hasMark: Bool) throws {
    let node = Self.node("PR_42", commit)

    let status = GitHub.parseCheckMarks(["data": ["nodes": [node]]])["PR_42"]
    let failed = try #require(GitHub.parseFailedChecks(node, approvalChecks: ["Team sign-off"])).mark

    #expect(status?.checks == failed, "\(label)")
    #expect((status != nil) == hasMark, "\(label)")
  }

  /// GitHub decides `isRequired` against the base branch, so the read that holds the checks names it.
  @Test(arguments: ["main", nil] as [String?])
  func aFailedChecksReadGivesTheBaseBranchOfItsResponse(_ base: String?) throws {
    var node = Self.node("PR_42", commit()).object ?? [:]
    node["baseRefName"] = base.map { JSON.string($0) }

    #expect(GitHub.failedChecksQuery.contains("baseRefName"))
    #expect(try #require(GitHub.parseFailedChecks(.object(node), approvalChecks: ["Team sign-off"])).base == base)
  }

  @Test func eachPROfAStatusResponseGetsItsOwnMark() {
    let other = commit(runs: [("FAILURE", 2)])
    let running = commit(runs: [("IN_PROGRESS", 1)])

    let marks = GitHub.parseCheckMarks([
      "data": ["nodes": [Self.node("PR_1", commit()), .null, Self.node("PR_2", other), Self.node("PR_3", running)]]
    ])

    #expect(
      marks.mapValues(\.checks)
        == ["PR_1": CheckMark(commit: commit()), "PR_2": CheckMark(commit: other)].compactMapValues { $0 })
  }

  /// An error can leave null in place of a field, such as a commit's `status`, which could hide a check.
  @Test(
    arguments: [
      ("another PR's error", ["nodes", 1, "commits"], true),
      ("an unreadable trunkConfig", ["nodes", 0, "repository", "trunkConfig"], true),
      ("an error under the commits", ["nodes", 0, "commits", "nodes", 0, "commit", "status"], false),
      ("an error under the verdicts", ["nodes", 0, "latestOpinionatedReviews"], false),
      ("an error of the whole PR", ["nodes", 0], false), ("an error without a path", .null, false),
    ] as [(String, JSON, Bool)])
  func onlyAnErrorThatCanHideACheckOrAVerdictDropsAPRsMark(_ label: String, _ path: JSON, _ hasMark: Bool) {
    let response: JSON = [
      "data": ["nodes": [Self.node("PR_1", commit()), .null]],
      "errors": [["message": "Something went wrong", "path": path]],
    ]

    #expect((GitHub.parseCheckMarks(response)["PR_1"] != nil) == hasMark, "\(label)")
    #expect(GitHub.partialReads(response) == (hasMark ? [] : ["PR_1"]), "\(label)")
  }

  /// A query that stops asking for a field gives no mark, and no other test would show it.
  @Test(arguments: [
    (GitHub.statusQuery, "$checkMarks: Boolean = false"),
    (GitHub.statusQuery, "@include(if: $checkMarks) { checkRunCountsByState { state count }"),
    (GitHub.statusQuery, "statusContextCountsByState { state count }"),
    (GitHub.statusQuery, "status @include(if: $checkMarks) { contexts { context state } }"),
    (
      GitHub.statusQuery,
      "checkSuites(first: 100) @include(if: $checkMarks) { totalCount nodes { databaseId status conclusion updatedAt } }"
    ),
    (
      GitHub.statusQuery,
      "reviewChanges: timelineItems(last: 1, itemTypes: [PULL_REQUEST_REVIEW, REVIEW_DISMISSED_EVENT]) "
        + "@include(if: $checkMarks) { nodes { ... on PullRequestReview { submittedAt } "
        + "... on ReviewDismissedEvent { createdAt } } }"
    ),
    (GitHub.failedChecksQuery, "updatedAt @include(if: $approval)"),
  ])
  func theQueriesAskForTheMarksFields(_ query: String, _ field: String) {
    #expect(collapsingWhitespace(query).contains(field))
  }
}
