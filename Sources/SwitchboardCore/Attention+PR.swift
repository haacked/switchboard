import Foundation

extension Attention {
  /// Done when the PR merged or closed and the folder is clean or gone. A
  /// folder whose count failed for another reason is not known to be clean,
  /// so it fires no rule. Needs you
  /// when the folder has uncommitted changes and no turn runs. An open wait
  /// or a wait's outcome comes first, because a session can wait on its
  /// merged PR's deploy.
  static func finishedPR(_ session: Session, _ facts: SessionFacts, now: Int64) -> Verdict? {
    guard let pr = facts.pr, pr.state != .open, waitVerdict(session.waits ?? [], facts, now: now) == nil else {
      return nil
    }
    let what = "#\(pr.number) \(pr.state == .merged ? "merged" : "closed")"
    if let cleanup = facts.cleanup, cleanup.state == .removed {
      let removed = cleanup.reason.map { "worktree removed, \($0)" } ?? "worktree and branch removed"
      return Verdict(state: .done, reason: "\(what); \(removed)")
    }
    if facts.folderGone { return Verdict(state: .done, reason: "\(what); its folder is gone") }
    guard let dirty = facts.dirty else { return nil }
    if dirty == 0 {
      let next = facts.cleanup?.state == .ready ? "ready for `sb cleanup`" : "archive the worktree"
      return Verdict(state: .done, reason: "\(what); \(next)\(facts.turnRunning ? " once it stops" : "")")
    }
    if facts.turnRunning { return nil }
    var v = Verdict(state: .needsYou, reason: "\(what); commit or discard the uncommitted changes", kind: .review)
    v.replacedByTurn = true
    return v
  }

  /// Done for a work session that never had a PR, once the user acknowledged the item of a last reply that asks
  /// nothing and the poller found the folder clean with HEAD on a remote's default branch. A fresh worktree has the
  /// same folder state, so the acknowledgment is the signal that the session finished. The folder check makes sure
  /// that removing the worktree loses nothing. The wait rule and the first-prompt rule run before this one.
  public static func finishedWithoutPR(kind: SessionKind, _ facts: SessionFacts, now: Int64) -> Verdict? {
    guard awaitsFolderCheck(kind: kind, facts, now: now), facts.dirty == 0, !facts.folderGone,
      facts.headOnDefault
    else { return nil }
    return Verdict(state: .done, reason: "finished without a PR; nothing to commit or push")
  }

  /// Whether every condition of `finishedWithoutPR` except the folder's holds. The poller checks the folder only
  /// for such a session.
  public static func awaitsFolderCheck(kind: SessionKind, _ facts: SessionFacts, now: Int64) -> Bool {
    guard kind == .work, facts.pr == nil, facts.prNumbers.isEmpty, !facts.turnRunning, facts.prompts > 0,
      !facts.subagentsRunning(now: now), !facts.jobsRunning(now: now),
      case .other = classify(facts.askReply ?? ""), let ack = facts.acknowledgment?.value, !facts.summaryAskWaits
    else { return false }
    return ack.stands(for: replyVerdict(facts.askReply ?? ""), facts, kind: kind)
  }

  /// The rules for an open PR of a session whose turn has ended: a merged
  /// base, a conflict, requested changes, a removal from Trunk's queue, a
  /// failed Depot job outside Trunk's queue, a PR ready to merge, and what
  /// keeps an approved PR from merging. Only Ready to merge asks the user to
  /// merge or enqueue the PR.
  static func openPR(_ facts: SessionFacts) -> Verdict? {
    guard let pr = facts.pr, pr.state == .open else { return nil }
    let n = "#\(pr.number)"
    // sbd merged the PR, and the poller has not read the merge yet.
    if facts.currentMerge?.result == .merged {
      return Verdict(state: .waiting, reason: "\(n) merged; GitHub has not reported it yet")
    }
    if let base = pr.mergedBase {
      return Verdict(
        state: .needsYou, reason: "retarget \(n); its base #\(base) merged",
        options: [ask("Retarget", "Retarget \(n); its base #\(base) merged.")])
    }
    if pr.mergeable == .conflicting {
      // A push fails while the remote branch has commits that the folder lacks.
      let remote = facts.remoteBranch.flatMap { $0.behind > 0 ? $0.value : nil }
      let behind = remote.map {
        " \($0.base) has \(commits($0.behind)) that this folder lacks, so a push fails until the session pulls them."
      }
      return Verdict(
        state: .needsYou, reason: oneLine("merge \(pr.base) in; \(n) conflicts with \(pr.base)"),
        options: [ask("Merge \(pr.base)", mergeBaseMessage(base: pr.base, remote: remote))],
        callouts: [
          Callout(
            kind: .warning, title: oneLine("\(n) conflicts with \(pr.base)", max: TriageCard.labelLength),
            body: "GitHub can't merge it until the conflicts are resolved.\(behind ?? "")")
        ])
    }
    let current = pr.changesRequestedOnHead
    if !current.isEmpty {
      return Verdict(
        state: .needsYou, reason: oneLine("address the changes that \(names(current)) requested on \(n)"),
        options: [
          ask(
            "Address the review",
            Prompts.library.review(
              .changesRequested,
              ReviewPrompt.values(repo: pr.repo, number: pr.number, url: pr.url, names: names(current))))
        ])
    }
    if pr.changesRequestedUnnamed {
      return Verdict(
        state: .needsYou, reason: "address the requested changes on \(n)",
        options: [
          ask(
            "Address the review",
            Prompts.library.review(
              .changesRequestedUnnamed, ReviewPrompt.values(repo: pr.repo, number: pr.number, url: pr.url)))
        ])
    }
    if pr.queue == .removed, pr.queueCancelledByUser != true {
      let label = pr.queueLabel.map { " (\($0))" } ?? ""
      return Verdict(
        state: .needsYou, reason: "find out why Trunk removed \(n) from its queue\(label)",
        options: [ask("Find out why", "Find out why Trunk removed \(n) from its queue\(label), and tell me.")])
    }
    if let run = pr.blockingDepotFailure {
      let reason = "fix Depot CI on \(n): "
      let failure = run.failureSummary(max: TriageCard.lineLength)
      return Verdict(
        state: .needsYou, reason: reason + run.failureSummary(max: 70 - reason.count),
        options: [ask("Fix the checks", "Fix the failing Depot CI on \(n): \(failure)")],
        callouts: [
          Callout(kind: .warning, title: "Depot CI failed on \(n)", body: MarkdownText.withoutHiddenLinks(failure))
        ])
    }
    if pr.inMergeQueue == true { return Verdict(state: .waiting, reason: "\(n) is in the merge queue") }
    guard let blocker = mergeBlocker(pr, facts) else { return readyToMerge(pr, facts) }
    if case .blocked = blocker {} else { guard pr.isApproved else { return nil } }
    return approvedNotReady(blocker, pr, facts)
  }

  /// The verdict for an approved PR that `blocker` keeps out of Ready to
  /// merge. The reason names the blocker, then the approvers, except for
  /// running checks, mergeability, and Trunk's queue. A blocker that ends
  /// without the user, such as running checks or a reviewer, keeps the
  /// session Waiting. A PR that waits on another PR or that Trunk queued gets
  /// no verdict here.
  static func approvedNotReady(_ blocker: MergeBlocker, _ pr: PullRequest, _ facts: SessionFacts) -> Verdict? {
    let n = "#\(pr.number)"
    let approvers = approvedBy(pr, after: ";")
    switch blocker {
    case .queue(.unknown):
      return Verdict(state: .needsYou, reason: "check whether Trunk queued \(n); its queue status did not load")
    // Trunk starts testing a submitted PR only after its required checks pass, so a failed one holds the PR there.
    case .queue(.submitted) where pr.checksFailed && pr.failedChecks?.required.isEmpty == false:
      let failed = pr.failedChecks?.failed.map(\.name) ?? []
      let list = failed.joined(separator: ", ")
      return Verdict(
        state: .needsYou, reason: oneLine("fix \(checkNames(failed)) on \(n)\(approvers)"),
        options: [
          ask(
            "Fix the checks",
            "Fix the failing checks on \(n): \(list). Trunk holds it as submitted until its required checks pass.")
        ],
        callouts: [
          Callout(
            kind: .warning, title: oneLine("Trunk holds \(n) until its checks pass", max: TriageCard.labelLength),
            body: "Failed: \(MarkdownText.withoutHiddenLinks(list)).")
        ])
    // `isApproved` excludes a draft, and `openPR` returns on a conflict first.
    // A dependency or Trunk's queue holds the PR, so other rules report it.
    case .draft, .conflict, .dependency, .queue:
      return nil
    case .checksFailed:
      return Verdict(
        state: .needsYou,
        reason: oneLine("fix the checks on \(n)\(approvers)"),
        options: [ask("Fix the checks", "Fix the failing checks on \(n).")])
    case .checksCancelled:
      return Verdict(
        state: .needsYou, reason: oneLine("rerun the cancelled checks on \(n)\(approvers)"),
        options: [ask("Rerun the checks", "Rerun the cancelled checks on \(n).")])
    case .base(let base, let defaultBranch):
      return Verdict(state: .needsYou, reason: oneLine("\(n) targets \(base), not \(defaultBranch)\(approvers)"))
    case .review(.changesRequested):
      return Verdict(
        state: .waiting, reason: oneLine("\(n) waits on \(names(pr.changesRequestedBy)) to review again\(approvers)"))
    // The reason does not name GitHub's review rule, because `readyForReview`
    // appends that the rule was not read.
    case .review(.decisionUnread):
      return Verdict(state: .waiting, reason: oneLine("can't merge \(n) yet\(approvers)"))
    case .review(.required):
      return Verdict(state: .waiting, reason: oneLine("\(n) waits on a required review\(approvers)"))
    case .review(.requested):
      let reviewers = BoardColumn.reviewers(facts)
      let from = reviewers.isEmpty ? "" : " from \(names(reviewers))"
      return Verdict(state: .waiting, reason: oneLine("review requested\(from) on \(n)\(approvers)"))
    case .checksRunning:
      return Verdict(state: .waiting, reason: "checks running on \(n)")
    case .blocked:
      let why = GitLab.blockReason(pr.mergeStatus).map { " on \($0)" } ?? ""
      return Verdict(state: .needsYou, reason: oneLine("GitLab is blocking \(n)\(why)\(approvers)"))
    case .mergeabilityUnknown:
      let forge = GitLab.isMR(pr.id) ? "GitLab" : "GitHub"
      return Verdict(state: .waiting, reason: "\(forge) is still checking whether \(n) can merge")
    case .mergeabilityUnread:
      return Verdict(state: .waiting, reason: "sbd has not read whether \(n) can merge")
    case .noChecks:
      return Verdict(state: .needsYou, reason: oneLine("no checks ran on \(n)\(approvers)"))
    case .unrecognizedChecks(let checks):
      return Verdict(state: .needsYou, reason: oneLine("checks on \(n) report \(checks.lowercased())\(approvers)"))
    }
  }

  /// Ready for review while an open PR needs only the review that GitHub,
  /// or a request that sbd ran, still asks for. Each condition keeps a case
  /// in Needs you that someone must act on. It does not rely on `openPR`
  /// running first.
  static func awaitingReview(_ facts: SessionFacts) -> Verdict? {
    guard reviewablePR(facts) != nil, let reviewers = facts.requestedReviewers, !reviewers.isEmpty,
      let line = readyPRLine(facts)
    else { return nil }
    return Verdict(state: .readyForReview, reason: oneLine(line, max: 200))
  }

  /// Whether an open, ready PR needs the user after a review wait ended or
  /// when none began: a check failed, or GitHub asks nobody for a review, so
  /// nobody is reviewing it. A PR in Trunk's queue is excluded, because
  /// Trunk acts on it. A PR event does not count as session activity, so
  /// without this the idle time would move the session to Stale.
  static func needsPRAction(_ facts: SessionFacts) -> Bool {
    guard let pr = facts.pr, pr.ready, pr.queue?.isQueued != true else { return false }
    return pr.ciFailed || (facts.requestedReviewers == [] && pr.queueLeavesItToReview)
  }

  static func names(_ logins: [String]) -> String { logins.joined(separator: " and ") }

  /// `separator` followed by " " and `approvalLine`, or nothing when nobody approved the PR.
  static func approvedBy(_ pr: PullRequest, after separator: String = ",") -> String {
    approvalLine(pr).map { "\(separator) \($0)" } ?? ""
  }

  /// "approved by X and Y", followed by " on an older commit" when every approval is on a commit before the head.
  /// nil when nobody approved the PR.
  static func approvalLine(_ pr: PullRequest) -> String? {
    guard !pr.approvers.isEmpty else { return nil }
    return "approved by \(names(pr.approvers))\(pr.approvedOnlyBeforeHead ? " on an older commit" : "")"
  }

  /// The first two names, then how many more.
  static func checkNames(_ names: [String]) -> String {
    englishList(names.count <= 2 ? names : Array(names.prefix(2)) + ["\(names.count - 2) more"])
  }

  /// "1 commit" or "N commits".
  static func commits(_ count: Int) -> String { "\(count) \(count == 1 ? "commit" : "commits")" }
}

extension Attention {
  /// The message that asks a session to bring its base branch into its PR's
  /// branch. It merges rather than rebases, because a rebase needs a force
  /// push, which a session in auto mode can refuse.
  ///
  /// `remote` is the branch that the folder pushes to, when it has commits that the folder lacks. The message then
  /// asks the session to pull them first, because the push would fail.
  public static func mergeBaseMessage(base: String, remote: BranchDivergence? = nil) -> String {
    let merge = "origin/\(base) into this branch, resolve the conflicts, run the tests, and push."
    guard let remote else { return "Merge \(merge)" }
    return
      "Pull \(remote.base) first, because it has \(commits(remote.behind)) that this branch lacks. Then merge \(merge)"
  }

  /// The one option of a rule whose next step the session takes: it sends
  /// `message` to the session.
  static func ask(_ label: String, _ message: String) -> TriageOption {
    TriageOption(label: label, action: .send, message: message, recommended: true)
  }
}
