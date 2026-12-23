import Foundation

/// The head commit's checks that did not pass, as a read after the rollup failed shows them.
public struct FailedChecks: Codable, Equatable, Sendable {
  /// The check runs that failed, timed out, went stale, or need action. A cancelled run is left out. The list can
  /// miss a run when the commit has more suites or failed runs than the read's pages hold.
  public var failed: [FailedCheck]
  /// Whether at least one check run was cancelled and nothing else failed: no check run ended another way that
  /// fails the rollup, and no status failed. GitHub's rollup counts a cancelled run as a failure.
  public var onlyCancelled: Bool
  /// Set when only approval checks, which `github.approvalChecks` names, fail the rollup.
  public var approval: ApprovalGap?

  public init(failed: [FailedCheck], onlyCancelled: Bool, approval: ApprovalGap? = nil) {
    self.failed = failed
    self.onlyCancelled = onlyCancelled
    self.approval = approval
  }

  /// The failed checks that the base branch requires to pass.
  public var required: [FailedCheck] { failed.filter(\.required) }
}

public struct FailedCheck: Codable, Equatable, Sendable {
  public var name: String
  /// GitHub's conclusion, such as FAILURE or TIMED_OUT.
  public var conclusion: String
  /// Whether the PR's base branch requires the check to pass.
  public var required: Bool

  public init(name: String, conclusion: String, required: Bool) {
    self.name = name
    self.conclusion = conclusion
    self.required = required
  }
}

/// The approval checks that alone fail a PR's rollup. The PR then waits on a review and not on its author.
public struct ApprovalGap: Codable, Equatable, Sendable {
  /// The names of the failed approval checks, sorted, once each.
  public var checks: [String]
  /// The rollup state of the other checks: SUCCESS or PENDING. nil when the commit has no other check.
  public var others: String?

  public init(checks: [String], others: String?) {
    self.checks = checks
    self.others = others
  }

  /// "Team sign-off", or the names joined as an English list.
  public var names: String { englishList(checks) }
}

extension GitHub {
  /// The check run conclusions other than CANCELLED that make GitHub's rollup fail.
  static let failingConclusions = ["ACTION_REQUIRED", "FAILURE", "STALE", "STARTUP_FAILURE", "TIMED_OUT"]
  /// The check run conclusions that pass.
  static let passingConclusions = ["NEUTRAL", "SKIPPED", "SUCCESS"]
  /// The commit status states that make GitHub's rollup fail.
  static let failingStatuses = ["ERROR", "FAILURE"]

  /// The checks of a PR's head commit that did not pass. `isRequired` needs the PR, so a request reads one PR:
  /// `$ids` holds only `$id`. The counts cover every check run and status. The suites list names only the failed
  /// runs, up to 100 in each suite. A PostHog/posthog commit has about 60 to 100 suites and about 300 check runs.
  /// `$approval` adds what `ApprovalGap` needs: the failed statuses' names, and every run with its suite's workflow.
  public static let failedChecksQuery = """
    query FailedChecks($ids: [ID!]!, $id: ID!, $approval: Boolean!) {
      rateLimit { cost }
      nodes(ids: $ids) {
        ... on PullRequest {
          id
          commits(last: 1) {
            nodes {
              commit {
                oid
                status @include(if: $approval) { contexts { context state } }
                statusCheckRollup {
                  state
                  contexts(first: 1) {
                    checkRunCountsByState { state count }
                    statusContextCountsByState { state count }
                  }
                }
                checkSuites(first: 100) {
                  pageInfo @include(if: $approval) { hasNextPage }
                  nodes {
                    databaseId @include(if: $approval)
                    app @include(if: $approval) { databaseId }
                    workflowRun @include(if: $approval) { workflow { databaseId } }
                    all: checkRuns(first: 100) @include(if: $approval) {
                      pageInfo { hasNextPage }
                      nodes { name conclusion }
                    }
                    checkRuns(first: 100, filterBy: {conclusions: [\(failingConclusions.joined(separator: ", "))]}) {
                      nodes { name conclusion isRequired(pullRequestId: $id) }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
    """

  /// One node of a failed checks response: the head commit and rollup state that the read saw, and the checks. nil
  /// when the node isn't a PR or lacks the counts. `approvalChecks` names the repo's approval checks.
  public static func parseFailedChecks(
    _ node: JSON, approvalChecks: [String] = []
  ) -> (head: String, checks: String?, read: FailedChecks)? {
    guard node["id"]?.string != nil, let commit = nodes(node["commits"]).first?["commit"],
      let head = commit["oid"]?.string, let contexts = commit["statusCheckRollup"]?["contexts"],
      let runs = contexts["checkRunCountsByState"]?.array, let statuses = contexts["statusContextCountsByState"]?.array
    else { return nil }
    func count(_ counts: [JSON], _ states: [String]) -> Int {
      counts.filter { states.contains($0["state"]?.string ?? "") }.reduce(0) { $0 + ($1["count"]?.int ?? 0) }
    }
    let listed = nodes(commit["checkSuites"]).flatMap { nodes($0["checkRuns"]) }
    let failed = listed.compactMap { run -> FailedCheck? in
      guard let name = run["name"]?.string, let conclusion = run["conclusion"]?.string else { return nil }
      return FailedCheck(name: name, conclusion: conclusion, required: run["isRequired"]?.bool == true)
    }
    let onlyCancelled =
      count(runs, ["CANCELLED"]) > 0 && count(runs, failingConclusions) == 0
      && count(statuses, failingStatuses) == 0
    let checks = commit["statusCheckRollup"]?["state"]?.string
    let approval = ApprovalGap(
      commit, rollup: checks, listed: listed.count, failed: failed, approvalChecks: approvalChecks)
    return (head, checks, FailedChecks(failed: failed, onlyCancelled: onlyCancelled, approval: approval))
  }
}

extension ApprovalGap {
  /// The conclusions of an approval check that say an approval is missing. With another one, such as TIMED_OUT, the
  /// check broke.
  private static let missingConclusions = ["ACTION_REQUIRED", "FAILURE"]
  private static let runningStates = ["EXPECTED", "IN_PROGRESS", "PENDING", "QUEUED", "WAITING"]

  /// The gap of `commit`, a head commit of a failed checks response, or nil unless the response proves that only
  /// checks in `approvalChecks` fail its rollup. The response lists `listed` failed check runs, and `failed` holds those
  /// that sbd could read. The response's counts cover every check run and status, so a count above what the response
  /// lists gives nil, as does a state that sbd does not know. The gap leaves out an approval check that passed again,
  /// and it is nil when no other approval check failed.
  init?(_ commit: JSON, rollup: String?, listed: Int, failed: [FailedCheck], approvalChecks: [String]) {
    guard ChecksRollup(rollup) == .failed, let contexts = commit["statusCheckRollup"]?["contexts"],
      let runs = Self.counts(contexts["checkRunCountsByState"]),
      let statuses = Self.counts(contexts["statusContextCountsByState"])
    else { return nil }
    let failedStatuses = (commit["status"]?["contexts"]?.array ?? []).filter {
      GitHub.failingStatuses.contains($0["state"]?.string ?? "")
    }
    func total(_ counts: [String: Int], _ states: [String]) -> Int { states.reduce(0) { $0 + counts[$1, default: 0] } }
    let names = failed.map(\.name) + failedStatuses.compactMap { $0["context"]?.string }
    guard !names.isEmpty, names.allSatisfy(approvalChecks.contains),
      failed.allSatisfy({ Self.missingConclusions.contains($0.conclusion) }),
      failedStatuses.allSatisfy({ $0["state"]?.string == "FAILURE" && $0["context"]?.string != nil }),
      failed.count == listed, listed == total(runs, GitHub.failingConclusions),
      failedStatuses.count == total(statuses, GitHub.failingStatuses),
      let listing = Self.runs(commit), Self.replacedCancelledRuns(listing) == total(runs, ["CANCELLED"])
    else { return nil }
    let missing = Self.unreplacedFailures(listing) + failedStatuses.compactMap { $0["context"]?.string }
    guard !missing.isEmpty else { return nil }
    let settled = GitHub.failingConclusions + GitHub.failingStatuses + ["CANCELLED"]
    let others = Set(runs.keys).union(statuses.keys).subtracting(settled)
    guard others.allSatisfy({ (GitHub.passingConclusions + Self.runningStates).contains($0) }) else { return nil }
    self.init(
      checks: Set(missing).sorted(),
      others: others.isEmpty ? nil : others.contains(where: Self.runningStates.contains) ? "PENDING" : "SUCCESS")
  }

  /// The states with a count above 0, or nil when `json` is not a list of counts.
  private static func counts(_ json: JSON?) -> [String: Int]? {
    guard let list = json?.array else { return nil }
    var out: [String: Int] = [:]
    for item in list {
      guard let state = item["state"]?.string, let count = item["count"]?.int else { return nil }
      if count > 0 { out[state, default: 0] += count }
    }
    return out
  }

  /// A check that can run again on the same commit, in a later suite of its workflow. A suite without a workflow, as an
  /// app other than GitHub Actions makes, compares by its app.
  private struct Check: Hashable {
    var workflow: Int?
    var app: Int?
    var name: String
  }

  private struct Run {
    /// nil when the response lacks the run's name, or its suite's id, or both the workflow and the app.
    var check: Check?
    var name: String?
    /// The suite's id, or 0 when the response lacks it. A later suite has a higher id.
    var suite: Int
    /// nil while the run hasn't ended.
    var conclusion: String?
  }

  /// Every check run of the commit, or nil when the response leaves out a suite or a run. A missing one could be the
  /// later run that passed.
  private static func runs(_ commit: JSON) -> [Run]? {
    func isCut(_ connection: JSON?) -> Bool { connection?["pageInfo"]?["hasNextPage"]?.bool == true }
    guard !isCut(commit["checkSuites"]) else { return nil }
    var out: [Run] = []
    for suite in GitHub.nodes(commit["checkSuites"]) {
      guard !isCut(suite["all"]) else { return nil }
      let id = suite["databaseId"]?.int
      let workflow = suite["workflowRun"]?["workflow"]?["databaseId"]?.int
      let app = suite["app"]?["databaseId"]?.int
      let isKnown = id != nil && (workflow != nil || app != nil)
      for run in GitHub.nodes(suite["all"]) {
        let name = run["name"]?.string
        let check = isKnown ? name.map { Check(workflow: workflow, app: app, name: $0) } : nil
        out.append(Run(check: check, name: name, suite: id ?? 0, conclusion: run["conclusion"]?.string))
      }
    }
    return out
  }

  /// The id of the newest suite that holds a run of each check, among the `runs` that `isIncluded` accepts.
  private static func newestSuites(_ runs: [Run], where isIncluded: (Run) -> Bool) -> [Check: Int] {
    var newest: [Check: Int] = [:]
    for run in runs where isIncluded(run) {
      guard let check = run.check else { continue }
      newest[check] = max(newest[check] ?? run.suite, run.suite)
    }
    return newest
  }

  /// How many of `runs` were cancelled, or nil when one was not replaced. A workflow that starts again on the same
  /// commit can cancel its earlier run, whose cancelled check runs still fail the rollup. A cancelled run was replaced
  /// when a later suite has a run of the same check that is not cancelled.
  private static func replacedCancelledRuns(_ runs: [Run]) -> Int? {
    let cancelled = runs.filter { $0.conclusion == "CANCELLED" }
    let newest = newestSuites(runs) { $0.conclusion != "CANCELLED" }
    let allReplaced = cancelled.allSatisfy { run in
      run.check.flatMap { newest[$0] }.map { $0 > run.suite } ?? false
    }
    return allReplaced ? cancelled.count : nil
  }

  /// The names of the failed `runs`, without those of a check that succeeded in a later suite than its newest failure.
  /// The rollup keeps counting a failed run after a later suite passes the check. A skipped or neutral run doesn't
  /// replace a failure, because it doesn't show that anyone approved.
  private static func unreplacedFailures(_ runs: [Run]) -> [String] {
    func isFailed(_ run: Run) -> Bool { missingConclusions.contains(run.conclusion ?? "") }
    let failed = newestSuites(runs, where: isFailed)
    let succeeded = newestSuites(runs) { $0.conclusion == "SUCCESS" }
    return runs.filter(isFailed).filter { run in
      guard let check = run.check, let failure = failed[check], let success = succeeded[check] else { return true }
      return success <= failure
    }.compactMap(\.name)
  }
}
