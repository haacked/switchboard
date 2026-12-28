import Foundation
import SwitchboardCore

/// A read of a PR's failed checks, with the head commit and rollup state it belongs to and when the poller read it.
struct CachedFailedChecks {
  var head: String
  var checks: String?
  var read: Int64
  var value: FailedChecks

  /// Whether the read belongs to `pr`'s head commit and rollup state.
  func matches(_ pr: PullRequest) -> Bool { head == pr.headSha && checks == pr.checks }

  /// Whether the poller read the PR's status after this.
  func isOlder(than status: GitHubPoller.CachedPR) -> Bool { read < status.polled }
}

extension GitHubPoller {
  /// Reads the failed checks of each open PR whose rollup failed, when no read matches the PR's head and rollup
  /// state, or once per idle interval besides. A read that saw a newer head than the status read waits for the next
  /// status read. A rerun at the same head can change which checks fail without moving the head or the rollup. In a
  /// repo with approval checks, a PR gets a read after each status read. An old read there could hide a new failure, or
  /// show one that a rerun fixed. `all` reads every such PR. A request reads one PR, because `isRequired` needs the PR.
  /// A commit with more than 100 suites takes a request for each page that could change whether only an approval check
  /// fails. A failed read of any page keeps the last read. Returns the first failure.
  func readFailedChecks(all: Bool, now: Int64, stats: inout Stats) -> String? {
    let due = prs.filter { id, read in
      guard read.pr.state == .open, ChecksRollup(read.pr.checks) == .failed else { return false }
      guard let cached = failedChecks[id] else { return true }
      guard cached.matches(read.pr) else { return cached.isOlder(than: read) }
      if cached.isOlder(than: read), !settings.approvalChecks(of: read.pr.repo).isEmpty { return true }
      return all || GitHub.elapsed(since: cached.read, settings.idleMs, now: now)
    }
    var failure: String?
    for id in due.keys.sorted() {
      let approvalChecks = settings.approvalChecks(of: due[id]!.pr.repo)
      let variables: [String: JSON] = ["id": .string(id), "approval": .bool(!approvalChecks.isEmpty)]
      readNodes(
        [id], GitHub.failedChecksQuery, with: variables, what: "failed checks", stats: &stats, failure: &failure
      ) { id, node, response, stats in
        var pages = [node]
        var response = response
        while let after = GitHub.nextSuites(pages, approvalChecks: approvalChecks) {
          let next = variables.merging(["after": .string(after)]) { $1 }
          response = try client.request(GitHub.failedChecksQuery, idsVariable([id], with: next), stats: &stats)
          pages.append(response["data"]?["nodes"]?.array?.first ?? .null)
        }
        guard let (head, checks, value) = GitHub.parseFailedChecks(pages, approvalChecks: approvalChecks) else {
          throw APIError("GitHub failed to read the failed checks of \(id): \(GitHub.message(response))")
        }
        let cached = CachedFailedChecks(head: head, checks: checks, read: now, value: value)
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

  /// Sets each PR's failed checks from the read that matches it. A status read rebuilds the PR without them. A read
  /// from before the PR's last status read can't show that the other checks still pass, so the approval gap is marked as old.
  /// A PR that ended keeps its last read, because sbd reads the failed checks of open PRs only.
  func applyFailedChecks() {
    for (id, read) in prs {
      guard let cached = failedChecks[id], cached.matches(read.pr) else { continue }
      var value = cached.value
      if read.pr.state == .open, cached.isOlder(than: read) { value.approval?.isOld = true }
      prs[id]!.pr.failedChecks = Box(value)
    }
  }

  /// Whether `read` shows a failed rollup that an approval check may fail alone, because no failed checks read is as
  /// new as `read`. A failed Depot job is a failure of its own, and sbd reads no failed checks of a merge request.
  func mayFailOnlyOnApproval(_ read: CachedPR) -> Bool {
    let pr = read.pr
    guard pr.state == .open, ChecksRollup(pr.checks) == .failed, pr.depotFailure == nil, !GitLab.isMR(pr.id),
      !settings.approvalChecks(of: pr.repo).isEmpty
    else { return false }
    guard let cached = failedChecks[pr.id], cached.matches(pr) else { return true }
    return cached.isOlder(than: read)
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
      prs[id].map { cached.matches($0.pr) || !cached.isOlder(than: $0) } ?? named.contains(id)
    }
  }
}
