import Foundation
import SwitchboardCore

/// What the PR kinds of waits and the merge triggers of follow-ups need from a
/// poll.
extension GitHubPoller {
  static let waitKinds: Set<Wait.Kind> = [.ci, .review, .botReview, .approval, .merge, .queue, .deploy]

  /// The open waits that the poller resolves, the PRs that follow-ups wait to
  /// see merge, and the lookup key of each PR they name.
  struct Interest {
    var waits: [(session: Session, wait: Wait)]
    var merges: [Wait.PullRequest]
    var keys: Set<PRKey>
  }

  /// Reads the open waits and the follow-up PRs from the service. A PR with no
  /// repository belongs to the session's own repository, which the session's
  /// branch, transcript link, or PR names. When none does, the wait stays open.
  func interests() -> Interest {
    let waits = service.openWaits(GitHubPoller.waitKinds)
    var seen: Set<String> = []
    let merges = service.followupPullRequests().filter { seen.insert(Self.mergeKey($0)).inserted }
    let named =
      waits.compactMap { w in w.wait.pr.map { (pr: $0, session: Optional(w.session)) } }
      + merges.map { (pr: $0, session: nil) }
    return Interest(waits: waits, merges: merges, keys: Set(named.compactMap { key(of: $0.pr, session: $0.session) }))
  }

  /// The host and the path, so a GitHub pull request and a GitLab merge request with the same path and number
  /// both stay. `text` has no host.
  private static func mergeKey(_ pr: Wait.PullRequest) -> String {
    "\(pr.host?.lowercased() ?? "github.com")\n\(pr.text.lowercased())"
  }

  /// The key of the PR, or nil when `mayRead` refuses its repo for the session's host. A PR without a repo takes
  /// the session's repo, which the box can change at any time. The check therefore runs at each poll. A remote
  /// host cannot name a GitLab host yet, so its session does not look up a merge request.
  private func key(of pr: Wait.PullRequest, session: Session?) -> PRKey? {
    if let host = pr.host {
      guard session?.host == nil, let repo = pr.repository, mayRead(repo, for: nil) else { return nil }
      return .gitlabNumber(host: host, project: repo, number: pr.number)
    }
    if pr.repository == nil, let session, session.host == nil {
      if case .gitlabBranch(let host, let project, _, _) = tracked[session.id]?.branch.key {
        return .gitlabNumber(host: host, project: project, number: pr.number)
      }
      if let id = tracked[session.id]?.prId, let ref = GitLab.ref(id) {
        return .gitlabNumber(host: ref.host, project: ref.project, number: pr.number)
      }
    }
    guard let repo = pr.repository ?? session.flatMap({ ownRepository($0.id) }), mayRead(repo, for: session?.host)
    else { return nil }
    return .number(repo: repo, number: pr.number)
  }

  /// The session's GitHub repository, for a bare `#N` that names no repo. A GitLab branch key or a stored merge
  /// request is not that repository, even when a remote host may read the same owner/name on GitHub.
  private func ownRepository(_ session: String) -> String? {
    guard let t = tracked[session] else { return nil }
    if let key = t.branch.key { return key.isGitLab ? nil : key.repo }
    if let id = t.prId, GitLab.isMR(id) { return nil }
    return t.transcript.link?.repo ?? t.prId.flatMap { prs[$0]?.pr.repo }
  }

  /// The node id of the PR that a wait is about.
  func prId(of wait: Wait, session: Session) -> String? {
    guard let pr = wait.pr else { return tracked[session.id]?.prId }
    return key(of: pr, session: session).flatMap { targets[$0]?.prId }
  }

  /// For each PR that an open wait is about, when the newest such wait was
  /// set, and the changes that those waits need the poller to see at the
  /// pending rate.
  struct Waited {
    var created: [String: Int64] = [:]
    var needs: [String: ChangeSignals] = [:]
    /// When a turn of one of the PR's sessions last ended, whether or not a wait is about the PR.
    var turnEnded: [String: Int64] = [:]
    /// For each PR that an open `review` or `bot-review` wait is about, the earliest time after which one of
    /// those waits counts a review. A merge request among them reads its notes back to that time, because the
    /// notes give the reviews' times.
    var reviewed: [String: Int64] = [:]

    /// What the PR's open waits need, and what Trunk's queue needs when `queued` holds the PR.
    func needs(of id: String, queued: Set<String>) -> ChangeSignals {
      needs[id, default: []].union(queued.contains(id) ? .trunkQueue : [])
    }

    /// The PR's newest wait, turn end, or expired acknowledgment.
    func changedAt(of id: String) -> Int64? { [created[id], turnEnded[id]].compactMap { $0 }.max() }
  }

  /// `waitedOn(interest)` with what the sessions add for their own PRs. A request's hold ends `readMs` after a turn
  /// ends. The PR reads once after each such turn, so the hold sees a push that the turn made even when the PR polls
  /// at the idle rate. The PR also reads once after an acknowledgment expires, so the item that returns to the Inbox
  /// shows what GitHub shows now.
  func waitedOn(_ interest: Interest, _ sessions: [Watched], now: Int64) -> Waited {
    var waited = waitedOn(interest)
    let acknowledgedMs = service.config.recheck.acknowledgedMs
    for s in sessions {
      guard let id = s.facts.pr?.id else { continue }
      if let ended = s.facts.request?.ended { waited.created[id] = max(waited.created[id] ?? 0, ended) }
      if let ended = s.facts.lastTurnEnd { waited.turnEnded[id] = max(waited.turnEnded[id] ?? 0, ended) }
      if let at = s.facts.acknowledgment?.at, at + acknowledgedMs <= now {
        waited.created[id] = max(waited.created[id] ?? 0, at + acknowledgedMs)
      }
    }
    return waited
  }

  func waitedOn(_ interest: Interest) -> Waited {
    var waited = Waited()
    for (session, wait) in interest.waits {
      guard let id = prId(of: wait, session: session) else { continue }
      waited.created[id] = max(waited.created[id] ?? 0, wait.created)
      waited.needs[id, default: []].formUnion(wait.needs(for: prs[id]?.pr))
      if wait.kind == .review || wait.kind == .botReview {
        waited.reviewed[id] = min(waited.reviewed[id] ?? .max, wait.countsAfter)
      }
    }
    return waited
  }

  /// Resolves each wait that its PR's last read settles, then tells the service
  /// about the follow-up PRs that merged. This runs on the poller's queue, as
  /// `resolveWait` requires. A wait doesn't resolve from:
  /// - a read from before the wait was set;
  /// - a session marked done since the poll began;
  /// - the session's own PR when it finished before the wait was set, which is
  ///   an earlier PR of a reused branch;
  /// - a `ci` outcome that only one read showed, since a read just after a
  ///   push can show the old head commit, or a status that reports before CI
  ///   queues. Two reads that both show a failure agree. One read is enough
  ///   when `Settled.mayResolveOnOneRead` holds and an Actions read of the
  ///   head commit shows a finished run (`ActionsRead.showsFinishedRun`).
  /// - a failed rollup, for a `ci` wait, while the approval check may be its
  ///   only failure (`mayFailOnlyOnApproval`).
  /// - a GitHub merge queue removal that only one read showed, since a read
  ///   while GitHub merges the PR can show it outside the queue before it
  ///   shows it merged.
  func resolveWaits(_ interest: Interest, stats: inout Stats) {
    confirming = confirming.filter { id, _ in interest.waits.contains { $0.wait.id == id } }
    queuedWaits = queuedWaits.filter { id in interest.waits.contains { $0.wait.id == id } }
    let settled = interest.waits.compactMap { session, wait -> Settled? in
      guard let id = prId(of: wait, session: session), let read = prs[id], read.polled >= wait.created,
        !((wait.kind == .review || wait.kind == .botReview) && gitlabNotesUnread.contains(id)),
        !(wait.kind == .ci && mayFailOnlyOnApproval(read)),
        case let comments = keptComments(read.comments), let pr = shown(id, last: nil),
        let settlement =
          (wait.kind == .deploy
            ? deployOutcome(wait, pr, comments, host: session.host)
            : wait.settlement(of: pr) ?? githubQueueOutcome(wait, pr)),
        !(wait.pr == nil && wait.finishedBeforeItCounts(pr))
      else { return nil }
      return Settled(session: session.id, wait: wait, prId: id, pr: pr, settlement: settlement, polled: read.polled)
    }
    let actions = readActions(settled, stats: &stats)
    for s in settled {
      guard confirmed(s, actions: actions[s.prId]),
        !service.queue.sync(execute: { service.entries[s.session]?.session.done ?? true })
      else { continue }
      logFailure("github: can't resolve wait \(s.wait.id) of \(s.session)") {
        let summary = try service.resolveWait(
          session: s.session, wait: s.wait.id, outcome: s.settlement.outcome, changedAt: s.settlement.changedAt,
          met: s.settlement.met)
        stats.resolved += 1
        // A wait with an action stays open while the action runs, and its time to `wait-resolved` would include the
        // action's run. Only a wait that this call closed gives the hub a time.
        if !summary.waits.contains(where: { $0.id == s.wait.id }) {
          hub.waitResolved(s.prId, kind: s.wait.kind, created: s.wait.created)
        }
      }
    }
    for pr in interest.merges {
      guard let key = key(of: pr, session: nil), let id = targets[key]?.prId, prs[id]?.pr.state == .merged else {
        continue
      }
      stats.merged += service.pullRequestMerged(pr)
    }
  }

  /// A wait that its PR's last read settles, before `confirmed` checks it.
  private struct Settled {
    var session: String
    var wait: Wait
    var prId: String
    var pr: PullRequest
    var settlement: Wait.Settlement
    var polled: Int64

    /// Whether the PR's head is the commit that the `ci` wait recorded, and
    /// the read came at least `window` after the wait was set. GitHub adds an
    /// event's Actions suites a few seconds after the event, so a read soon
    /// after marking a draft ready can show only an earlier run's suites.
    func mayResolveOnOneRead(window: Int64) -> Bool {
      wait.kind == .ci && wait.headSha == pr.headSha && GitHub.elapsed(since: wait.created, window, now: polled)
    }
  }

  /// Reads the GitHub Actions suites of each PR on which a settled `ci` wait
  /// may resolve on one read. A wait that `confirming` holds at that head
  /// had its Actions read on an earlier poll, so the two-read rule settles it
  /// without another. A PR whose read fails is left out, so its waits need two
  /// reads.
  private func readActions(_ settled: [Settled], stats: inout Stats) -> [String: ActionsRead] {
    let ids = Set(
      settled.filter {
        $0.mayResolveOnOneRead(window: settings.pendingMs) && confirming[$0.wait.id]?.sha != $0.pr.headSha
          && !GitLab.isMR($0.prId)
      }.map(\.prId))
    var reads: [String: ActionsRead] = [:]
    for chunk in GitHub.chunks(ids.sorted()) {
      logFailure("github: can't read the Actions suites") {
        let response = try client.request(GitHub.actionsQuery, idsVariable(chunk), stats: &stats)
        for (id, read) in (response["data"]?["nodes"]?.array ?? []).compactMap(GitHub.parseActions) {
          reads[id] = read
        }
      }
    }
    return reads
  }

  static let leftGitHubQueue = "GitHub removed it from the merge queue"

  /// `leftGitHubQueue` for a `queue` wait whose open PR an earlier read showed
  /// in GitHub's merge queue and this read shows outside it. A PR that the
  /// queue has not taken yet keeps the wait open.
  private func githubQueueOutcome(_ wait: Wait, _ pr: PullRequest) -> Wait.Settlement? {
    guard wait.kind == .queue, pr.state == .open, pr.queue == nil else { return nil }
    if pr.inMergeQueue == true { queuedWaits.insert(wait.id) }
    guard pr.inMergeQueue == false, queuedWaits.contains(wait.id) else { return nil }
    return Wait.Settlement(Self.leftGitHubQueue, met: false)
  }

  private func confirmed(_ s: Settled, actions: ActionsRead?) -> Bool {
    let (wait, pr, outcome) = (s.wait, s.pr, s.settlement.outcome)
    guard wait.kind == .ci || outcome == Self.leftGitHubQueue else { return true }
    if s.mayResolveOnOneRead(window: settings.pendingMs), actions?.showsFinishedRun(of: pr) == true { return true }
    // More Depot jobs can fail between the two reads. That changes the
    // outcome's words but not the fact that the checks failed.
    let verdict = wait.kind == .ci && pr.ciFailed ? "failed" : outcome
    guard let first = confirming[wait.id], first.sha == pr.headSha, first.outcome == verdict else {
      confirming[wait.id] = (pr.headSha, verdict, s.polled)
      if let after = confirmReadAfter ?? hub.confirmDelay(s.prId, kind: wait.kind) {
        requestRead([s.prId], after: after, trigger: .confirm)
      }
      return false
    }
    return s.polled > first.polled
  }
}
