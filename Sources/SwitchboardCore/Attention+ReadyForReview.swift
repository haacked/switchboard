import Foundation

extension Attention {
  /// Ready for review when the other rules leave the session Waiting and its
  /// PR is open, not a draft, not in Trunk's queue, not merged by sbd, and
  /// needs a review that the base branch's rules ask for. A session therefore
  /// stays in Needs you, Ready to merge, Claude can continue, or Working. The
  /// reason keeps a wait's or a dependency's line after the PR's. A Waiting
  /// session whose PR needs no review stays Waiting, and its reason says why. A busy hold stays as it is, as the
  /// request hold does, because the session works on a PR rule.
  static func readyForReview(_ verdict: Verdict, _ facts: SessionFacts) -> Verdict? {
    guard verdict.state == .waiting, verdict.busyHold != .holds, let pr = readyPR(facts) else { return nil }
    guard let line = readyPRLine(facts) else {
      var out = verdict
      out.reason = oneLine("\(verdict.reason); \(whyNotReadyForReview(pr))", max: 200)
      return out
    }
    return Verdict(state: .readyForReview, reason: oneLine("\(line); \(verdict.reason)", max: 200), kind: verdict.kind)
  }

  /// The PR when it is open, not a draft, not in Trunk's queue, and not
  /// merged by sbd.
  static func readyPR(_ facts: SessionFacts) -> PullRequest? {
    guard let pr = facts.pr, pr.ready, pr.queue?.isQueued != true, facts.currentMerge?.result != .merged
    else { return nil }
    return pr
  }

  /// "#N title; review state, checks" for a PR that can be in Ready for
  /// review: a ready PR that needs a review. Nil for any other PR.
  static func readyPRLine(_ facts: SessionFacts) -> String? {
    guard let pr = readyPR(facts), pr.needsReview == true else { return nil }
    let checks = ChecksRollup.text(pr.ciChecks) ?? (pr.approvalGap == nil ? "no checks" : "no other checks")
    let title = pr.title.isEmpty ? "" : " \(pr.title)"
    return "#\(pr.number)\(title); \(reviewState(pr, requested: facts.requestedReviewers)), \(checks)"
  }

  /// Whether GitHub requires a review, then who approved, who requested
  /// changes, and whose review is asked for, which `requested` names.
  static func reviewState(_ pr: PullRequest, requested: [String]?) -> String {
    var parts: [String] = []
    if let gap = pr.approvalGap {
      parts.append("review required by \(gap.names)")
    } else if pr.reviewDecision == .reviewRequired {
      parts.append("review required")
    }
    if let approval = approvalLine(pr) { parts.append(approval) }
    if let changes = pr.changesRequestedText(by: pr.changesRequestedBy) { parts.append(changes) }
    if let requested, !requested.isEmpty {
      parts.append("review requested from \(names(requested))")
    }
    return parts.joined(separator: "; ")
  }

  /// Why a ready PR is not in Ready for review.
  static func whyNotReadyForReview(_ pr: PullRequest) -> String {
    if pr.needsReview == nil { return "#\(pr.number): GitHub's review rule not read yet" }
    return pr.reviewDecision == .approved ? "#\(pr.number) approved" : "#\(pr.number) needs no review"
  }
}
