import Foundation

/// The head commit's checks that did not pass, as a read after the rollup failed shows them.
public struct FailedChecks: Codable, Equatable, Sendable {
  /// The check runs that failed, timed out, went stale, or need action. A cancelled run is left out. The list can
  /// miss a run when the commit has more suites or failed runs than the read holds.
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
  /// true when sbd read the open PR's status after this and that read doesn't show that the same checks fail, so the
  /// other checks can have changed since. nil otherwise.
  public var isOld: Bool?
  /// The owners that the checks require, from the text of their check runs. At least one waits. The list lacks the
  /// owners of a check whose text sbd can't read. nil when sbd can't read any owner, and in events that an older sbd
  /// recorded.
  public var owners: [CodeOwnerGroup]?

  public init(checks: [String], others: String?, isOld: Bool? = nil, owners: [CodeOwnerGroup]? = nil) {
    self.checks = checks
    self.others = others
    self.isOld = isOld
    self.owners = owners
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

  /// The states of a list such as `checkRunCountsByState` with a count above 0. nil when `json` is not a list of
  /// counts.
  static func checkCounts(_ json: JSON?) -> [String: Int]? {
    guard let list = json?.array else { return nil }
    var out: [String: Int] = [:]
    for item in list {
      guard let state = item["state"]?.string, let count = item["count"]?.int else { return nil }
      if count > 0 { out[state, default: 0] += count }
    }
    return out
  }

  private static let suiteNodes = """
    nodes {
      databaseId @include(if: $approval)
      app @include(if: $approval) { databaseId }
      status @include(if: $approval)
      conclusion @include(if: $approval)
      updatedAt @include(if: $approval)
      workflowRun @include(if: $approval) { event workflow { databaseId } }
      all: checkRuns(first: 100) @include(if: $approval) {
        pageInfo { hasNextPage }
        nodes { name conclusion }
      }
      checkRuns(first: 100, filterBy: {conclusions: [\(failingConclusions.joined(separator: ", "))]}) {
        nodes {
          name
          conclusion
          isRequired(pullRequestId: $id)
          title @include(if: $approval)
          summary @include(if: $approval)
        }
      }
    }
    """

  /// The checks of a PR's head commit that did not pass. `isRequired` needs the PR, so a request reads one PR:
  /// `$ids` holds only `$id`. The counts cover every check run and status. The suites list names only the failed
  /// runs, up to 100 in each suite. A PostHog/posthog commit has about 60 to 100 suites and about 300 check runs.
  /// `$approval` adds what `ApprovalGap` needs: the failed statuses' names, the number of suites, up to 100 runs
  /// of any conclusion in each suite with the suite's workflow, and the failed runs' text, which can name owners.
  /// `$bothEnds` adds the last 100 suites, for a commit with more than 100. A request costs 2 points with `$approval`,
  /// and 4 with `$bothEnds`.
  public static let failedChecksQuery = """
    query FailedChecks($ids: [ID!]!, $id: ID!, $approval: Boolean!, $bothEnds: Boolean = false) {
      rateLimit { cost }
      nodes(ids: $ids) {
        ... on PullRequest {
          id
          baseRefName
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
                  totalCount @include(if: $approval)
                  \(suiteNodes)
                }
                lastSuites: checkSuites(last: 100) @include(if: $bothEnds) {
                  \(suiteNodes)
                }
              }
            }
          }
        }
      }
    }
    """

  /// Whether `node`, of a response without `$bothEnds`, needs a second request with it: the commit has 101 to 200
  /// suites, and the first 100 leave an approval gap possible. The second response replaces the first.
  public static func needsBothEnds(_ node: JSON, approvalChecks: [String]) -> Bool {
    guard !approvalChecks.isEmpty, let commit = nodes(node["commits"]).first?["commit"],
      let count = commit["checkSuites"]?["totalCount"]?.int, (101...200).contains(count),
      let suites = ApprovalGap.Suite.all(distinctSuites(commit))
    else { return false }
    return ApprovalGap.failures(commit, suites, approvalChecks) != nil
  }

  /// One node of a failed checks response: the head commit, rollup state, and base branch that the read saw, the
  /// checks, and the commit's mark, which only a response with `$approval` can have. GitHub decides each check's
  /// `required` against the base branch. nil when the node isn't a PR or lacks the counts. `approvalChecks` names the
  /// repo's approval checks.
  public static func parseFailedChecks(
    _ node: JSON, approvalChecks: [String] = []
  ) -> (head: String, checks: String?, base: String?, read: FailedChecks, mark: CheckMark?)? {
    guard node["id"]?.string != nil, let commit = nodes(node["commits"]).first?["commit"],
      let head = commit["oid"]?.string, let contexts = commit["statusCheckRollup"]?["contexts"],
      let runs = contexts["checkRunCountsByState"]?.array, let statuses = contexts["statusContextCountsByState"]?.array
    else { return nil }
    func count(_ counts: [JSON], _ states: [String]) -> Int {
      counts.filter { states.contains($0["state"]?.string ?? "") }.reduce(0) { $0 + ($1["count"]?.int ?? 0) }
    }
    let suites = distinctSuites(commit)
    let failed = suites.flatMap { nodes($0["checkRuns"]) }.compactMap { run -> FailedCheck? in
      guard let name = run["name"]?.string, let conclusion = run["conclusion"]?.string else { return nil }
      return FailedCheck(name: name, conclusion: conclusion, required: run["isRequired"]?.bool == true)
    }
    let onlyCancelled =
      count(runs, ["CANCELLED"]) > 0 && count(runs, failingConclusions) == 0
      && count(statuses, failingStatuses) == 0
    let approval = ApprovalGap(commit, suites: suites, approvalChecks: approvalChecks)
    return (
      head, commit["statusCheckRollup"]?["state"]?.string, node["baseRefName"]?.string,
      FailedChecks(failed: failed, onlyCancelled: onlyCancelled, approval: approval), CheckMark(commit: commit)
    )
  }

  /// The first and the last suites that the response lists for `commit`, each suite once. The two lists overlap when
  /// the commit has fewer than 200 suites. A suite without an id, as in a response without `$approval`, stays.
  private static func distinctSuites(_ commit: JSON) -> [JSON] {
    var seen: Set<Int> = []
    return (nodes(commit["checkSuites"]) + nodes(commit["lastSuites"])).filter { suite in
      suite["databaseId"]?.int.map { seen.insert($0).inserted } ?? true
    }
  }
}

extension ApprovalGap {
  /// The conclusions of an approval check that say an approval is missing. With another one, such as TIMED_OUT, the
  /// check broke.
  private static let missingConclusions = ["ACTION_REQUIRED", "FAILURE"]
  private static let runningStates = ["EXPECTED", "IN_PROGRESS", "PENDING", "QUEUED", "WAITING"]

  /// The gap of `commit`, a head commit of a failed checks response, or nil unless the response proves that only
  /// checks in `approvalChecks` fail its rollup. `suites` holds the suites that the response lists, each once. The
  /// counts cover every suite, check run, and status, so a count that differs from what the response lists gives nil,
  /// as does a state that sbd does not know. The gap leaves out an approval check that passed again, and it is nil
  /// when no other approval check failed.
  init?(_ commit: JSON, suites: [JSON], approvalChecks: [String]) {
    guard let suites = Suite.all(suites),
      let (runs, statuses, statusNames) = Self.failures(commit, suites, approvalChecks),
      suites.count == commit["checkSuites"]?["totalCount"]?.int,
      suites.flatMap(\.failures).count == Self.total(runs, GitHub.failingConclusions),
      statusNames.count == Self.total(statuses, GitHub.failingStatuses),
      Self.replacedCancelledRuns(suites) == Self.total(runs, ["CANCELLED"]),
      let missing = Self.missingApprovals(suites, statusNames: statusNames), !missing.isEmpty
    else { return nil }
    let settled = GitHub.failingConclusions + GitHub.failingStatuses + ["CANCELLED"]
    let others = Set(runs.keys).union(statuses.keys).subtracting(settled)
    guard others.allSatisfy({ (GitHub.passingConclusions + Self.runningStates).contains($0) }) else { return nil }
    // GitHub's counts show no running check between two jobs of a workflow run. An app's suite without a workflow run
    // can stay QUEUED with no check run.
    let isRunning = suites.contains { $0.hasWorkflowRun && $0.status != "COMPLETED" }
    let isPending = isRunning || others.contains(where: Self.runningStates.contains)
    self.init(
      checks: missing.sorted(), others: isPending ? "PENDING" : others.isEmpty ? nil : "SUCCESS",
      owners: Self.owners(suites))
  }

  /// The counts of `commit`'s check runs and statuses by state, and the names of its failed statuses. nil when the
  /// rollup did not fail or the counts hold no failure. Also nil when a failed run of `suites` or a failed status is
  /// anything but a missing approval, which rules a gap out whatever other suites hold.
  fileprivate static func failures(
    _ commit: JSON, _ suites: [Suite], _ approvalChecks: [String]
  ) -> (runs: [String: Int], statuses: [String: Int], statusNames: [String])? {
    let failed = (commit["status"]?["contexts"]?.array ?? []).filter {
      GitHub.failingStatuses.contains($0["state"]?.string ?? "")
    }
    let names = failed.compactMap { $0["context"]?.string }
    guard ChecksRollup(commit["statusCheckRollup"]?["state"]?.string) == .failed,
      let contexts = commit["statusCheckRollup"]?["contexts"],
      let runs = GitHub.checkCounts(contexts["checkRunCountsByState"]),
      let statuses = GitHub.checkCounts(contexts["statusContextCountsByState"]),
      total(runs, GitHub.failingConclusions) + total(statuses, GitHub.failingStatuses) > 0,
      suites.flatMap(\.failures).allSatisfy({
        missingConclusions.contains($0.conclusion ?? "") && approvalChecks.contains($0.name)
      }),
      failed.allSatisfy({ $0["state"]?.string == "FAILURE" }), names.count == failed.count,
      names.allSatisfy(approvalChecks.contains)
    else { return nil }
    return (runs, statuses, names)
  }

  private static func total(_ counts: [String: Int], _ states: [String]) -> Int {
    states.reduce(0) { $0 + counts[$1, default: 0] }
  }

  /// A check suite of the commit.
  fileprivate struct Suite {
    /// A later suite has a higher id.
    var id: Int
    /// What made the suite. nil for a suite with no workflow run and no app, of which each commit has one.
    var source: Source?
    var hasWorkflowRun: Bool
    var event: String?
    var status: String?
    var conclusion: String?
    /// The suite's first 100 runs.
    var runs: [Run]
    /// The suite's first 100 failed runs, which `runs` can miss.
    var failures: [Run]
    /// Whether the suite has runs that `runs` misses.
    var isCut: Bool

    enum Source: Equatable {
      case workflow(Int)
      /// An app other than GitHub Actions, whose suites have no workflow run.
      case app(Int)
    }

    /// nil when `json` lacks the suite's id, the id of its workflow run's workflow, or the name of a run.
    init?(_ json: JSON) {
      guard let id = json["databaseId"]?.int else { return nil }
      self.id = id
      let workflowRun = json["workflowRun"]
      hasWorkflowRun = workflowRun?.object != nil
      if hasWorkflowRun {
        guard let workflow = workflowRun?["workflow"]?["databaseId"]?.int else { return nil }
        source = .workflow(workflow)
      } else {
        source = (json["app"]?["databaseId"]?.int).map(Source.app)
      }
      event = workflowRun?["event"]?.string
      status = json["status"]?.string
      conclusion = json["conclusion"]?.string
      let listed = (GitHub.nodes(json["all"]), GitHub.nodes(json["checkRuns"]))
      runs = listed.0.compactMap(Run.init)
      failures = listed.1.compactMap(Run.init)
      guard runs.count == listed.0.count, failures.count == listed.1.count else { return nil }
      isCut = json["all"]?["pageInfo"]?["hasNextPage"]?.bool == true
    }

    /// The suites of `nodes`. nil when one of them can't be read, and when a suite without a source has a failed or
    /// cancelled run, because no later suite can be found for it.
    static func all(_ nodes: [JSON]) -> [Suite]? {
      let suites = nodes.compactMap(Suite.init)
      let isPlaced = suites.allSatisfy { suite in
        suite.source != nil || (suite.failures.isEmpty && !suite.runs.contains { $0.conclusion == "CANCELLED" })
      }
      return suites.count == nodes.count && isPlaced ? suites : nil
    }

    /// Whether this is a later suite of the same workflow or app.
    func isLater(than other: Suite) -> Bool { source != nil && source == other.source && id > other.id }

    func later(in suites: [Suite]) -> [Suite] { suites.filter { $0.isLater(than: self) } }

    /// Whether this later suite is of a workflow that the same event started again. Another event, such as
    /// workflow_dispatch, can run fewer jobs.
    func repeats(_ other: Suite) -> Bool {
      isLater(than: other) && hasWorkflowRun && event != nil && event == other.event
    }

    var succeeded: Bool { status == "COMPLETED" && conclusion == "SUCCESS" }
    var isRunning: Bool { ["IN_PROGRESS", "PENDING", "QUEUED", "REQUESTED", "WAITING"].contains(status) }
  }

  fileprivate struct Run {
    var name: String
    /// nil while the run hasn't ended.
    var conclusion: String?
    /// Only the list of failed runs has the title and the summary.
    var title: String?
    var summary: String?

    init?(_ json: JSON) {
      guard let name = json["name"]?.string else { return nil }
      self.name = name
      conclusion = json["conclusion"]?.string
      title = json["title"]?.string
      summary = json["summary"]?.string
    }
  }

  /// How many runs of `suites` were cancelled, or nil when one was not replaced. A workflow that starts again on the
  /// same commit can cancel its earlier run, whose cancelled check runs still fail the rollup. A later suite replaces a
  /// cancelled run when it has a run of the same check that is not cancelled. It also does when the same event started
  /// it and it succeeded or is still running, because the check's later run can have another name. A job that was
  /// cancelled before its matrix expanded keeps the name `Test (${{ matrix.package }})`. A skipped call of a reusable
  /// workflow lists only the calling job.
  private static func replacedCancelledRuns(_ suites: [Suite]) -> Int? {
    var count = 0
    for suite in suites {
      let cancelled = suite.runs.filter { $0.conclusion == "CANCELLED" }
      if cancelled.isEmpty { continue }
      count += cancelled.count
      let later = suite.later(in: suites)
      if later.contains(where: { $0.repeats(suite) && ($0.succeeded || $0.isRunning) }) { continue }
      // The list of failed runs can name a run that the first 100 runs leave out.
      let ranAgain = Set(later.flatMap { $0.runs + $0.failures }.filter { $0.conclusion != "CANCELLED" }.map(\.name))
      guard cancelled.allSatisfy({ ranAgain.contains($0.name) }) else { return nil }
    }
    return count
  }

  /// The names of the approval checks that still fail: those of the failed statuses, and those with a failed run that
  /// no later suite passed. nil when a later suite has more runs than the response lists, so that one of them could
  /// have passed a check after its failure. Such a suite leaves the check failed when its status failed, or when it
  /// also failed in a suite that no such suite follows. The rollup keeps counting a failed run after a later suite
  /// passes the check. A skipped or neutral run doesn't replace a failure, because it doesn't show that anyone
  /// approved.
  private static func missingApprovals(_ suites: [Suite], statusNames: [String]) -> Set<String>? {
    var standing = Set(statusNames)
    var unsure: Set<String> = []
    for suite in suites where !suite.failures.isEmpty {
      let later = suite.later(in: suites)
      let passed = Set(later.flatMap(\.runs).filter { $0.conclusion == "SUCCESS" }.map(\.name))
      let isHidden = later.contains(where: \.isCut)
      for failure in suite.failures where !passed.contains(failure.name) {
        if isHidden { unsure.insert(failure.name) } else { standing.insert(failure.name) }
      }
    }
    return unsure.isSubset(of: standing) ? standing : nil
  }

  /// The owners that the newest failed run of each approval check requires, or nil when no run names any. Skips a
  /// run that a later suite passed or failed again, and one that a later suite could have run again among the runs that
  /// the response leaves out.
  private static func owners(_ suites: [Suite]) -> [CodeOwnerGroup]? {
    let groups = suites.filter { !$0.failures.isEmpty }.flatMap { suite -> [CodeOwnerGroup] in
      let later = suite.later(in: suites)
      guard !later.contains(where: \.isCut) else { return [] }
      let ranAgain = Set(
        later.flatMap { $0.failures + $0.runs.filter { $0.conclusion == "SUCCESS" } }.map(\.name))
      return suite.failures.filter { !ranAgain.contains($0.name) }.flatMap { run in
        OwnerCheck.groups(title: run.title ?? "", summary: run.summary ?? "") ?? []
      }
    }
    return groups.isEmpty ? nil : CodeOwners.merged(groups)
  }
}
