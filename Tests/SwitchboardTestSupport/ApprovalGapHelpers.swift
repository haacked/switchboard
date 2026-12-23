@testable import SwitchboardCore

public let signOff = "Team sign-off"

/// `pr` whose rollup failed only on the approval `checks`, while its other checks are in the rollup state `others`.
public func withApprovalGap(
  _ pr: PullRequest, others: String? = "SUCCESS", checks: [String] = [signOff]
) -> PullRequest {
  var pr = pr
  pr.checks = "FAILURE"
  pr.failedChecks = Box(
    FailedChecks(
      failed: checks.map { FailedCheck(name: $0, conclusion: "FAILURE", required: true) }, onlyCancelled: false,
      approval: ApprovalGap(checks: checks, others: others)))
  return pr
}

/// `pr` as a repo that names no approval check reads it.
public func withoutApprovalGap(_ pr: PullRequest) -> PullRequest {
  var pr = pr
  pr.failedChecks = pr.failedChecks.map { read in
    var value = read.value
    value.approval = nil
    return Box(value)
  }
  return pr
}
