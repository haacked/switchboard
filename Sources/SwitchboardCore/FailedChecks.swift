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
  /// true when sbd read the open PR's status after this, so the other checks can have changed since. nil otherwise.
  public var isOld: Bool?

  public init(checks: [String], others: String?, isOld: Bool? = nil) {
    self.checks = checks
    self.others = others
    self.isOld = isOld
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
  /// `$approval` adds what `ApprovalGap` needs: the failed statuses' names, and up to 100 runs of any conclusion in
  /// each suite with the suite's workflow. `$after` is the cursor of a page of suites, which `nextSuites` gives. Each
  /// page costs 2 points with `$approval`.
  public static let failedChecksQuery = """
    query FailedChecks($ids: [ID!]!, $id: ID!, $approval: Boolean!, $after: String) {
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
                checkSuites(first: 100, after: $after) {
                  totalCount @include(if: $approval)
                  pageInfo @include(if: $approval) { hasNextPage endCursor }
                  nodes {
                    databaseId @include(if: $approval)
                    app @include(if: $approval) { databaseId }
                    status @include(if: $approval)
                    conclusion @include(if: $approval)
                    workflowRun @include(if: $approval) { event workflow { databaseId } }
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

  /// The most pages of suites to read for one PR.
  public static let maxSuitePages = 5

  /// The cursor of the page of suites after `pages`, the failed checks responses so far. nil when the pages hold every
  /// suite or already rule an approval gap out, and when `maxSuitePages` pages can't hold every suite.
  public static func nextSuites(_ pages: [JSON], approvalChecks: [String]) -> String? {
    guard !approvalChecks.isEmpty, pages.count < maxSuitePages, let (commit, suites) = headCommit(pages),
      let connection = commit["checkSuites"], connection["pageInfo"]?["hasNextPage"]?.bool == true,
      (connection["totalCount"]?.int ?? 0) <= maxSuitePages * 100, failureCount(commit) > 0,
      ApprovalGap.listedFailures(commit, suites.map(ApprovalGap.Suite.init), approvalChecks) != nil
    else { return nil }
    return connection["pageInfo"]?["endCursor"]?.string
  }

  /// The PR of a failed checks read: the head commit and rollup state that the read saw, and the checks. `pages` holds
  /// one response's node for each page of suites. The counts and statuses come from the last page. nil when the node
  /// isn't a PR or lacks the counts, and when the pages have different head commits. `approvalChecks` names the repo's
  /// approval checks.
  public static func parseFailedChecks(
    _ pages: [JSON], approvalChecks: [String] = []
  ) -> (head: String, checks: String?, read: FailedChecks)? {
    guard pages.last?["id"]?.string != nil, let (commit, suites) = headCommit(pages),
      let head = commit["oid"]?.string, let contexts = commit["statusCheckRollup"]?["contexts"],
      contexts["checkRunCountsByState"]?.array != nil, contexts["statusContextCountsByState"]?.array != nil
    else { return nil }
    let failed = suites.flatMap { nodes($0["checkRuns"]) }.compactMap { run -> FailedCheck? in
      guard let name = run["name"]?.string, let conclusion = run["conclusion"]?.string else { return nil }
      return FailedCheck(name: name, conclusion: conclusion, required: run["isRequired"]?.bool == true)
    }
    let onlyCancelled = count(contexts["checkRunCountsByState"], ["CANCELLED"]) > 0 && failureCount(commit) == 0
    let approval = ApprovalGap(commit, suites: suites, approvalChecks: approvalChecks)
    return (
      head, commit["statusCheckRollup"]?["state"]?.string,
      FailedChecks(failed: failed, onlyCancelled: onlyCancelled, approval: approval)
    )
  }

  /// The head commit of the last page, and the suites of every page. nil when the pages have different head commits.
  private static func headCommit(_ pages: [JSON]) -> (commit: JSON, suites: [JSON])? {
    let commits = pages.compactMap { nodes($0["commits"]).first?["commit"] }
    guard let last = commits.last, commits.count == pages.count, commits.allSatisfy({ $0["oid"] == last["oid"] })
    else { return nil }
    return (last, commits.flatMap { nodes($0["checkSuites"]) })
  }

  /// How many check runs and statuses GitHub counts as failed, without the cancelled runs.
  private static func failureCount(_ commit: JSON) -> Int {
    let contexts = commit["statusCheckRollup"]?["contexts"]
    return count(contexts?["checkRunCountsByState"], failingConclusions)
      + count(contexts?["statusContextCountsByState"], failingStatuses)
  }

  private static func count(_ counts: JSON?, _ states: [String]) -> Int {
    (counts?.array ?? []).filter { states.contains($0["state"]?.string ?? "") }
      .reduce(0) { $0 + ($1["count"]?.int ?? 0) }
  }
}

extension ApprovalGap {
  /// The conclusions of an approval check that say an approval is missing. With another one, such as TIMED_OUT, the
  /// check broke.
  private static let missingConclusions = ["ACTION_REQUIRED", "FAILURE"]
  private static let runningStates = ["EXPECTED", "IN_PROGRESS", "PENDING", "QUEUED", "WAITING"]

  /// The gap of a head commit, or nil unless the read proves that only checks in `approvalChecks` fail its rollup.
  /// `commit` is the commit in the last page's response, and `suites` holds the suites of every page. The counts cover
  /// every check run and status, so a count above what the pages list gives nil, as does a state that sbd does not
  /// know. The gap leaves out an approval check that passed again, and it is nil when no other approval check failed.
  init?(_ commit: JSON, suites: [JSON], approvalChecks: [String]) {
    let suites = suites.map(Suite.init)
    guard let listed = Self.listedFailures(commit, suites, approvalChecks),
      let contexts = commit["statusCheckRollup"]?["contexts"],
      let runs = Self.counts(contexts["checkRunCountsByState"]),
      let statuses = Self.counts(contexts["statusContextCountsByState"])
    else { return nil }
    func total(_ counts: [String: Int], _ states: [String]) -> Int { states.reduce(0) { $0 + counts[$1, default: 0] } }
    guard listed.runCount == total(runs, GitHub.failingConclusions),
      listed.statusNames.count == total(statuses, GitHub.failingStatuses),
      commit["checkSuites"]?["pageInfo"]?["hasNextPage"]?.bool != true,
      let cancelled = Self.replacedCancelledRuns(suites), cancelled.count == total(runs, ["CANCELLED"]),
      let failures = Self.unreplacedFailures(suites)
    else { return nil }
    let missing = failures + listed.statusNames
    guard !missing.isEmpty else { return nil }
    let settled = GitHub.failingConclusions + GitHub.failingStatuses + ["CANCELLED"]
    let others = Set(runs.keys).union(statuses.keys).subtracting(settled)
    guard others.allSatisfy({ (GitHub.passingConclusions + Self.runningStates).contains($0) }) else { return nil }
    let isPending = cancelled.isPending || others.contains(where: Self.runningStates.contains)
    self.init(checks: Set(missing).sorted(), others: isPending ? "PENDING" : others.isEmpty ? nil : "SUCCESS")
  }

  /// The number of failed runs in `suites`, and the names of the failed statuses of `commit`. nil when the rollup did
  /// not fail, or when one of them is anything but a missing approval, which rules a gap out whatever other suites hold.
  fileprivate static func listedFailures(
    _ commit: JSON, _ suites: [Suite], _ approvalChecks: [String]
  ) -> (runCount: Int, statusNames: [String])? {
    let runs = suites.flatMap(\.failures)
    let statuses = (commit["status"]?["contexts"]?.array ?? []).filter {
      GitHub.failingStatuses.contains($0["state"]?.string ?? "")
    }
    let names = statuses.compactMap { $0["context"]?.string }
    guard ChecksRollup(commit["statusCheckRollup"]?["state"]?.string) == .failed,
      runs.allSatisfy({
        missingConclusions.contains($0.conclusion ?? "") && $0.name.map(approvalChecks.contains) == true
      }),
      statuses.allSatisfy({ $0["state"]?.string == "FAILURE" }), names.count == statuses.count,
      names.allSatisfy(approvalChecks.contains)
    else { return nil }
    return (runs.count, names)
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

  /// A check suite of the commit. A field is nil when the response lacks it.
  fileprivate struct Suite {
    /// A later suite has a higher id.
    var id: Int?
    var workflow: Int?
    var app: Int?
    var event: String?
    var status: String?
    var conclusion: String?
    /// The suite's first 100 runs.
    var runs: [Run]
    /// The suite's first 100 failed runs, which `runs` can miss.
    var failures: [Run]
    /// Whether the suite has runs that `runs` misses.
    var isCut: Bool

    init(_ json: JSON) {
      id = json["databaseId"]?.int
      workflow = json["workflowRun"]?["workflow"]?["databaseId"]?.int
      app = json["app"]?["databaseId"]?.int
      event = json["workflowRun"]?["event"]?.string
      status = json["status"]?.string
      conclusion = json["conclusion"]?.string
      runs = GitHub.nodes(json["all"]).map(Run.init)
      failures = GitHub.nodes(json["checkRuns"]).map(Run.init)
      isCut = json["all"]?["pageInfo"]?["hasNextPage"]?.bool == true
    }

    /// Whether this is a later suite of the same workflow. A suite without a workflow, as an app other than GitHub
    /// Actions makes, compares by its app.
    func isLater(than other: Suite) -> Bool {
      guard let id, let otherId = other.id, workflow != nil || app != nil else { return false }
      return id > otherId && workflow == other.workflow && app == other.app
    }

    /// Whether nothing rules out that this is a later suite of the same workflow or app. An id that the response lacks
    /// rules nothing out.
    func canBeLater(than other: Suite) -> Bool {
      func canMatch(_ a: Int?, _ b: Int?) -> Bool { a == nil || b == nil || a == b }
      if let id, let otherId = other.id, id <= otherId { return false }
      return canMatch(workflow, other.workflow) && canMatch(app, other.app)
    }

    /// Whether this later suite is of a workflow that the same event started again. Another event, such as
    /// workflow_dispatch, can run fewer jobs.
    func repeats(_ other: Suite) -> Bool {
      isLater(than: other) && workflow != nil && event != nil && event == other.event
    }

    var succeeded: Bool { status == "COMPLETED" && conclusion == "SUCCESS" }
    var isRunning: Bool { ["IN_PROGRESS", "PENDING", "QUEUED", "REQUESTED", "WAITING"].contains(status) }
  }

  fileprivate struct Run {
    var name: String?
    /// nil also while the run hasn't ended.
    var conclusion: String?

    init(_ json: JSON) {
      name = json["name"]?.string
      conclusion = json["conclusion"]?.string
    }
  }

  /// How many runs of `suites` were cancelled, or nil when one was not replaced. A workflow that starts again on the
  /// same commit can cancel its earlier run, whose cancelled check runs still fail the rollup. A later suite replaces a
  /// cancelled run when it has a run of the same check that is not cancelled. It also does when the same event started
  /// it and it succeeded or is still running, because the check's later run can have another name. A job that was
  /// cancelled before its matrix expanded keeps the name `Test (${{ matrix.package }})`. A skipped call of a reusable
  /// workflow lists only the calling job. `isPending` is true when a cancelled run waits on a suite that is still
  /// running. GitHub's counts show no running check between two jobs.
  private static func replacedCancelledRuns(_ suites: [Suite]) -> (count: Int, isPending: Bool)? {
    var count = 0
    var isPending = false
    for suite in suites {
      let cancelled = suite.runs.filter { $0.conclusion == "CANCELLED" }
      if cancelled.isEmpty { continue }
      count += cancelled.count
      let later = suites.filter { $0.isLater(than: suite) }
      let ranAgain = Set(later.flatMap(\.runs).filter { $0.conclusion != "CANCELLED" }.compactMap(\.name))
      let repeats = later.filter { $0.repeats(suite) }
      for run in cancelled {
        if run.name.map(ranAgain.contains) == true || repeats.contains(where: \.succeeded) { continue }
        guard repeats.contains(where: \.isRunning) else { return nil }
        isPending = true
      }
    }
    return (count, isPending)
  }

  /// The names of the failed runs whose check did not succeed in a later suite, or nil when a run that the response
  /// leaves out could be the one that succeeded.
  /// The rollup keeps counting a failed run after a later suite passes the check. A skipped or neutral run doesn't
  /// replace a failure, because it doesn't show that anyone approved.
  private static func unreplacedFailures(_ suites: [Suite]) -> [String]? {
    var names: [String] = []
    for suite in suites where !suite.failures.isEmpty {
      let passed = suites.filter { $0.isLater(than: suite) }.flatMap(\.runs).filter { $0.conclusion == "SUCCESS" }
      let failures = suite.failures.compactMap(\.name).filter { name in !passed.contains { $0.name == name } }
      if !failures.isEmpty, suites.contains(where: { $0.isCut && $0.canBeLater(than: suite) }) { return nil }
      names += failures
    }
    return names
  }
}
