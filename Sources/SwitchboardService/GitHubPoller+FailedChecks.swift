import Foundation
import SwitchboardCore

/// A read of a PR's failed checks, with the head commit and rollup state it belongs to and when the poller read it.
struct CachedFailedChecks {
  var head: String
  var checks: String?
  var read: Int64
  var value: FailedChecks
  /// The mark of the checks in the response that `value` came from.
  var mark: CheckMark?
  /// The PR's base branch in that response, which GitHub decides each check's `required` against. nil for a read
  /// that came from the event log.
  var base: String?

  /// Whether the read belongs to `pr`'s head commit and rollup state.
  func matches(_ pr: PullRequest) -> Bool { head == pr.headSha && checks == pr.checks }

  /// Whether the response named another base branch than `pr` has. Only each check's `required` depends on it.
  func namesAnotherBase(than pr: PullRequest) -> Bool { base.map { $0 != pr.base } ?? false }

  /// Whether the poller read the PR's status after this, and that read doesn't show that the same checks fail.
  func isOutdated(by status: GitHubPoller.CachedPR) -> Bool { read < status.polled && !showsSameChecks(status) }

  /// Whether `status` shows that the same checks still fail with the same text. A missing mark shows nothing. A mark
  /// does not show the text of a check, which names the owners that approved, so the verdicts must have settled too.
  /// It does not show which checks the base branch requires either, so the base branch must be the same.
  private func showsSameChecks(_ status: GitHubPoller.CachedPR) -> Bool {
    guard matches(status.pr), base == status.pr.base, let mark, let seen = status.checkMark else { return false }
    return mark == seen && read >= status.verdictsSettled
  }
}

extension GitHubPoller {
  /// Reads the failed checks of each open PR whose rollup failed, when no read matches the PR's head, rollup state,
  /// and base branch, or once per idle interval besides. A read that saw a newer head than the status read waits for
  /// the next status read. A rerun at the same head can change which checks fail without moving the head or the
  /// rollup. In a repo with approval checks, a PR gets a read after each status read whose `CheckMark`, verdicts, and
  /// base branch don't show that the same checks fail with the same text. An old read there could hide a new failure,
  /// or show one that a rerun fixed. `all` reads every such PR. A request reads one PR, because `isRequired` needs the
  /// PR. A commit with 101 to 200 suites takes a second request, for the suites at both ends of its list, while only
  /// an approval check may fail. That response replaces the first. In a repo with approval checks, a response with
  /// errors is a failed read, because a field that an error left null could hide a check. A failed read keeps the last
  /// one without its mark. Returns the first failure.
  func readFailedChecks(all: Bool, now: Int64, stats: inout Stats) -> String? {
    let due = prs.filter { id, read in
      guard read.pr.state == .open, ChecksRollup(read.pr.checks) == .failed else { return false }
      guard let cached = failedChecks[id] else { return true }
      guard cached.matches(read.pr), !cached.namesAnotherBase(than: read.pr) else { return cached.isOutdated(by: read) }
      if cached.isOutdated(by: read), !settings.approvalChecks(of: read.pr.repo).isEmpty { return true }
      return all || GitHub.elapsed(since: cached.read, settings.idleMs, now: now)
    }
    var failure: String?
    for id in due.keys.sorted() {
      // Equal marks may vouch for the checks again only after a read that succeeds.
      failedChecks[id]?.mark = nil
      let approvalChecks = settings.approvalChecks(of: due[id]!.pr.repo)
      let variables: [String: JSON] = ["id": .string(id), "approval": .bool(!approvalChecks.isEmpty)]
      readNodes(
        [id], GitHub.failedChecksQuery, with: variables, what: "failed checks", stats: &stats, failure: &failure
      ) { id, node, response, stats in
        let hasErrors = { (response: JSON) in !approvalChecks.isEmpty && response["errors"]?.array?.isEmpty == false }
        var node = node
        var response = response
        if !hasErrors(response), GitHub.needsBothEnds(node, approvalChecks: approvalChecks) {
          let bothEnds = variables.merging(["bothEnds": true]) { $1 }
          response = try client.request(GitHub.failedChecksQuery, idsVariable([id], with: bothEnds), stats: &stats)
          node = response["data"]?["nodes"]?.array?.first ?? .null
        }
        guard !hasErrors(response),
          let (head, checks, base, value, mark) = GitHub.parseFailedChecks(node, approvalChecks: approvalChecks)
        else {
          throw APIError("GitHub failed to read the failed checks of \(id): \(GitHub.message(response))")
        }
        let cached = CachedFailedChecks(head: head, checks: checks, read: now, value: value, mark: mark, base: base)
        failedChecks[id] = cached
        // The checks or the base branch moved after the status read. Until the next status read, the PR shows a
        // failure that may be the approval check's alone, or its old base branch.
        let pr = due[id]!.pr
        if (!approvalChecks.isEmpty && !cached.matches(pr)) || cached.namesAnotherBase(than: pr) {
          readRequests.readAtNextPoll([id], trigger: .pending)
        }
      }
    }
    return failure
  }

  /// Whether the PR's rollup failed and an approval check may be the cause. sbd reads no failed checks of a merge
  /// request.
  private func mayFailOnApproval(_ pr: PullRequest) -> Bool {
    pr.state == .open && ChecksRollup(pr.checks) == .failed && !GitLab.isMR(pr.id)
      && !settings.approvalChecks(of: pr.repo).isEmpty
  }

  /// Whether the next status read of the PR should ask for its `CheckMark`. The mark is of use only when the last
  /// read of the failed checks has a mark too and came after the verdicts settled.
  func wantsCheckMark(_ read: CachedPR) -> Bool {
    guard mayFailOnApproval(read.pr), let cached = failedChecks[read.pr.id] else { return false }
    return cached.mark != nil && cached.read >= read.verdictsSettled
  }

  /// Sets each PR's failed checks from the read that matches it. A status read rebuilds the PR without them. A read
  /// that the PR's last status read leaves out of date can't show that the other checks still pass, so the approval
  /// gap is marked as old. A PR that ended keeps its last read, because sbd reads the failed checks of open PRs only.
  func applyFailedChecks() {
    for (id, read) in prs {
      guard let cached = failedChecks[id], cached.matches(read.pr) else { continue }
      var value = cached.value
      if read.pr.state == .open, cached.isOutdated(by: read) { value.approval?.isOld = true }
      prs[id]!.pr.failedChecks = Box(value)
    }
  }

  /// Whether `read` shows a failed rollup that an approval check may fail alone, because no failed checks read is as
  /// new as `read`. A failed Depot job is a failure of its own.
  func mayFailOnlyOnApproval(_ read: CachedPR) -> Bool {
    let pr = read.pr
    guard mayFailOnApproval(pr), pr.depotFailure == nil else { return false }
    guard let cached = failedChecks[pr.id], cached.matches(pr) else { return true }
    return cached.isOutdated(by: read)
  }

  /// Caches the failed checks that the event log holds for `pr`, which this sbd has not read yet. They are older than
  /// any read, so an open PR's checks are read again. A PR that ended while sbd was stopped keeps them.
  func restoreFailedChecks(_ pr: PullRequest) {
    guard failedChecks[pr.id] == nil, var value = pr.failedChecks?.value else { return }
    value.approval?.isOld = nil
    failedChecks[pr.id] = CachedFailedChecks(head: pr.headSha, checks: pr.checks, read: 0, value: value)
  }

  /// Keeps the reads that match a PR in `prs`, the reads newer than the PR's last status read, and the reads of the
  /// `named` PRs that have no status read yet.
  func pruneFailedChecks(keeping named: Set<String>) {
    failedChecks = failedChecks.filter { id, cached in
      prs[id].map { cached.matches($0.pr) || !cached.isOutdated(by: $0) } ?? named.contains(id)
    }
  }
}
