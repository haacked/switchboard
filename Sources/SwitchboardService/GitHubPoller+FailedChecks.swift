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
  /// The PR's verdicts at its last status read before this. nil when sbd did not record them.
  var verdicts: [Review]?
  /// The time from which a read holds the text that an approval check wrote for `verdicts`, in ms.
  var textSettles: Int64 = 0

  /// Whether the read belongs to `pr`'s head commit and rollup state.
  func matches(_ pr: PullRequest) -> Bool { head == pr.headSha && checks == pr.checks }

  /// Whether the poller read the PR's status after this, and that read doesn't show that the same checks fail.
  func isOutdated(by status: GitHubPoller.CachedPR) -> Bool { read < status.polled && !showsSameChecks(status) }

  /// Whether `status` shows that the same checks still fail with the same text. A missing mark shows nothing. A mark
  /// does not show the text of a check, which names the owners that approved, so the verdicts must be the same too.
  private func showsSameChecks(_ status: GitHubPoller.CachedPR) -> Bool {
    guard matches(status.pr), let mark, let seen = status.checkMark else { return false }
    return mark == seen && verdicts == status.pr.verdicts && read >= textSettles
  }

  /// When an approval check has put `verdicts` in its text, for a read at `now` that follows `previous`. GitHub gives
  /// no time for a dismissed review, so a change since `previous` counts from `now`.
  static func textSettles(_ verdicts: [Review], after previous: CachedFailedChecks?, now: Int64) -> Int64 {
    let settleMs: Int64 = 120_000
    if let previous, let known = previous.verdicts {
      return known == verdicts ? previous.textSettles : now + settleMs
    }
    return verdicts.map { $0.submittedAt.flatMap(Transcript.milliseconds) ?? now }.max().map { $0 + settleMs } ?? 0
  }
}

extension GitHubPoller {
  /// Reads the failed checks of each open PR whose rollup failed, when no read matches the PR's head and rollup
  /// state, or once per idle interval besides. A read that saw a newer head than the status read waits for the next
  /// status read. A rerun at the same head can change which checks fail without moving the head or the rollup. In a
  /// repo with approval checks, a PR gets a read after each status read whose `CheckMark` and verdicts don't show
  /// that the same checks fail with the same text. An old read there could hide a new failure, or show one that a
  /// rerun fixed. `all` reads every such PR. A request reads one PR, because `isRequired` needs the PR. A commit with
  /// 101 to 200 suites takes a second request, for the suites at both ends of its list, while only an approval check
  /// may fail. That response replaces the first. In a repo with approval checks, a response with errors is a failed
  /// read, because a field that an error left null could hide a check. A failed read keeps the last one without its
  /// mark. Returns the first failure.
  func readFailedChecks(all: Bool, now: Int64, stats: inout Stats) -> String? {
    let due = prs.filter { id, read in
      guard read.pr.state == .open, ChecksRollup(read.pr.checks) == .failed else { return false }
      guard let cached = failedChecks[id] else { return true }
      guard cached.matches(read.pr) else { return cached.isOutdated(by: read) }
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
          let (head, checks, value, mark) = GitHub.parseFailedChecks(node, approvalChecks: approvalChecks)
        else {
          throw APIError("GitHub failed to read the failed checks of \(id): \(GitHub.message(response))")
        }
        let verdicts = due[id]!.pr.verdicts
        let cached = CachedFailedChecks(
          head: head, checks: checks, read: now, value: value, mark: mark, verdicts: verdicts,
          textSettles: CachedFailedChecks.textSettles(verdicts, after: failedChecks[id], now: now))
        failedChecks[id] = cached
        // The checks moved after the status read. Until the next status read, the PR shows a failure that may be the
        // approval check's alone.
        if !approvalChecks.isEmpty, !cached.matches(due[id]!.pr) {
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

  /// Whether the next status read of the PR should ask for its `CheckMark`. Without a mark in the last read of the
  /// failed checks, there is nothing to compare it with.
  func wantsCheckMark(_ read: CachedPR) -> Bool {
    mayFailOnApproval(read.pr) && failedChecks[read.pr.id]?.mark != nil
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
