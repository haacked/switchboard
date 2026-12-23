@testable import SwitchboardCore

/// A PR that every ready-to-merge condition passes: open, not a draft,
/// mergeable, its checks passed, no review required, and a repository that
/// the poller read has no `.trunk` folder and a base branch without a merge
/// queue.
public func readyPR(
  draft: Bool = false, headSha: String = samplePRHead, base: String = "main", defaultBranch: String? = "main",
  mergeable: Mergeable? = .mergeable, reviewDecision: ReviewDecision? = nil, verdicts: [Review] = [],
  checks: String? = "SUCCESS", mergedBase: Int? = nil, queue: TrunkQueueState? = nil, reviewRequests: [String]? = [],
  trunkConfig: Bool? = false, mergeQueue: Bool? = false, codeOwnerRequests: [String]? = []
) -> PullRequest {
  var pr = samplePR(
    draft: draft, headSha: headSha, base: base, defaultBranch: defaultBranch, mergeable: mergeable,
    reviewDecision: reviewDecision, verdicts: verdicts, checks: checks, mergedBase: mergedBase, queue: queue,
    reviewRequests: reviewRequests)
  pr.trunkConfig = trunkConfig
  pr.mergeQueue = mergeQueue
  pr.codeOwnerRequests = codeOwnerRequests
  pr.reviewDecisionRead = true
  return pr
}

public func mergeEvent(_ t: Int64, head: String, _ result: String, error: String? = nil) -> Event {
  var fields: [String: JSON] = ["head": .string(head), "result": .string(result)]
  if let error { fields["error"] = .string(error) }
  return event("merge", t, fields)
}

public func dependenciesEvent(_ t: Int64, _ deps: [Dependency]) throws -> Event {
  event("dependencies", t, ["dependencies": try JSON(encoding: deps)])
}
