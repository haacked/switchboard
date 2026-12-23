@testable import SwitchboardCore

public let samplePRHead = "head1"

public func samplePR(
  state: PRState = .open, draft: Bool = false, headSha: String = samplePRHead, base: String = "main",
  defaultBranch: String? = "main", mergeable: Mergeable? = .mergeable, reviewDecision: ReviewDecision? = nil,
  verdicts: [Review] = [], reviews: [Review] = [], checks: String? = nil, mergedBase: Int? = nil,
  queue: TrunkQueueState? = nil, reviewRequests: [String]? = nil, reviewDecisionRead: Bool? = nil
) -> PullRequest {
  PullRequest(
    id: "PR_42", number: 42, url: "https://github.com/acme/widgets/pull/42", repo: "acme/widgets", state: state,
    draft: draft, head: "feature", headSha: headSha, base: base, defaultBranch: defaultBranch, mergeable: mergeable,
    reviewDecision: reviewDecision, verdicts: verdicts, reviews: reviews, checks: checks, mergedBase: mergedBase,
    queue: queue, reviewRequests: reviewRequests, reviewDecisionRead: reviewDecisionRead)
}

/// What `Attention.evaluate` gives for samplePR's session, whose PR #42 has
/// no title, when its other rules give Waiting. `waiting` is that verdict's
/// reason, and nil when the review request gave it.
public func sampleReadyForReview(
  _ waiting: String? = nil, review: String = "review required", checks: String = "no checks"
) -> Verdict {
  Verdict(state: .readyForReview, reason: "#42; \(review), \(checks)" + (waiting.map { "; \($0)" } ?? ""))
}

public func sampleVerdict(_ author: String, _ state: String, on commit: String? = nil, bot: Bool? = nil) -> Review {
  Review(author: author, state: state, submittedAt: "2026-10-25T00:00:00Z", commit: commit, bot: bot)
}
