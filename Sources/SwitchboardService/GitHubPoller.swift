import Foundation
import SwitchboardCore
import os

/// Finds each session's PR and polls GitHub for its state. One poll runs at
/// a time, on `queue`, from a thread with `LargeStackThread.stackSize` of
/// stack. A poll reads the sessions from the service, asks GitHub off the
/// service's queue, and records a `pr` event for each session whose PR
/// changed, and a `worktree` event when a finished PR's folder changes between
/// clean and dirty.
final class GitHubPoller {
  unowned let service: Service
  let settings: GitHubSettings
  let gitlab: GitLabSettings
  let depot: DepotPoller?
  let trunk: TrunkPoller
  let queue = DispatchQueue(label: "sbd.github")
  private var timer: DispatchSourceTimer?

  /// Sends the poller's requests to GitHub.
  let client: GitHubClient
  /// Sends the poller's requests to GitLab.
  let gitlabClient: GitLabClient
  /// A GitLab project's id and default branch, by `host` and lowercased project path. A read expires after an idle
  /// poll, so a merge train turned on later hides the Merge button. Lookups may run off `queue`.
  struct GitLabProjectInfo {
    var id: Int
    var defaultBranch: String?
    var mergeTrains: Bool
    var readAt: Int64
  }
  let gitlabProjects = OSAllocatedUnfairLock(initialState: [String: GitLabProjectInfo]())
  /// The merge requests whose last read could not read the notes that a review wait needs. Their review waits don't
  /// resolve until a read gets the notes.
  var gitlabNotesUnread: Set<String> = []
  var tracked: [String: Tracked] = [:]
  /// The PRs that this sbd has read, by node id. `store` writes each entry.
  var prs: [String: CachedPR] = [:]
  /// Comment bodies by comment id. A comment whose edit time changed is read again.
  private var bodies: [String: PRComment] = [:]
  /// The Depot run that the event log held for each PR, by node id, until the
  /// first GitHub read of the PR after a restart. A Depot read that fails
  /// then keeps it.
  private var recordedDepot: [String: DepotRun] = [:]

  /// The comments of a read, with the bodies that `bodies` holds.
  func keptComments(_ comments: [PRComment]) -> [PRComment] { comments.map { bodies[$0.id] ?? $0 } }

  /// Whether the PR's last deploy comment shows it deployed to each environment.
  func deployed(_ comments: [PRComment], to environments: [DeployEnvironment] = DeployEnvironment.prod) -> Bool {
    keptComments(comments).compactMap { $0.body.flatMap(DeployComment.parse) }.last?.deployed(to: environments) == true
  }
  /// The PRs that waits and merge triggers name, by the key they were looked up with.
  var targets: [PRKey: Target] = [:]
  /// The `ci` waits whose outcome one read showed, by wait id. The wait resolves
  /// when a later read shows the same head commit and outcome. `outcome` is
  /// "failed" for any failure.
  var confirming: [String: (sha: String, outcome: String, polled: Int64)] = [:]
  /// How long after the poll that records a read in `confirming` the confirming read comes, in ms. With nil, the
  /// hub's delay applies to a PR that a provider is live for, and the PR's next due poll reads any other PR.
  var confirmReadAfter: Int64?
  /// The `queue` waits whose PR a read showed in GitHub's merge queue.
  /// GitHub reports no removal state, so a later read that shows the open PR
  /// outside the queue means the queue dropped it.
  var queuedWaits: Set<String> = []
  var deploys = Deploys()
  /// The PRs that a poll reads whether or not they are due. `requestRead` adds reads at a set time. The PRs of
  /// edges that left a session's list before the poller read their PR again are read at the next poll.
  var readRequests = ReadRequests()
  private var readTimer: DispatchSourceTimer?
  /// Schedules `readWake` at a time in ms, in place of the one scheduled before. Tests replace it.
  lazy var scheduleWake: (Int64) -> Void = { [unowned self] at in armReadTimer(at: at) }
  /// Turns what the sources of PR changes report into reads. Without a provider it does nothing.
  let hub: PRChangeHub
  /// What the poller knows about each plan document, by plan id.
  var trackedPlans: [String: TrackedPlan] = [:]
  var codeOwners = CodeOwnerReads()
  /// Each PR's merge details, by node id, with the head commit they belong
  /// to and when the poller read them.
  var mergeDetails: [String: (head: String, read: Int64, details: MergeDetails)] = [:]
  /// Each PR's failed checks, by node id.
  var failedChecks: [String: CachedFailedChecks] = [:]
  /// The user whose token the poller reads GitHub with. The poller reads it once, when a PR first shows a removal
  /// from Trunk's queue.
  var viewer: GitHubViewer?
  /// When the last issues poll started, in ms.
  var issuesReadAt: Int64?
  /// The stack of each session PR, by node id. `Service.summary` reads it off `queue`, so a lock guards it.
  let stacks = OSAllocatedUnfairLock(initialState: [String: CachedStack]())
  /// Each PR's last read from GitHub, by node id, as of the end of the last poll. `Service.summary` reads it off
  /// `queue`.
  let polledAt = OSAllocatedUnfairLock(initialState: [String: PolledPR]())

  /// When the poller last read a PR from GitHub, in ms, and the seconds between two reads of it as the poll that
  /// published this scheduled them.
  struct PolledPR: Sendable {
    var at: Int64
    var pollSeconds: Double
  }

  /// Each session's `Tracked.divergence` count, which the summaries read off the poller's queue.
  let divergences = OSAllocatedUnfairLock(initialState: [String: CountedDivergence]())

  struct Progress {
    /// When the poll that runs started, or nil between polls.
    var started: Int64?
    /// When the last poll finished.
    var finished: Int64?
    /// The git work that the poll waits on, or nil while it waits on none.
    var step: String?
  }

  /// The poll that runs. `health` reads it off `queue`, which a stalled poll holds.
  let progress = OSAllocatedUnfairLock(initialState: Progress())
  private let createdAt = nowMs()

  /// Whether the poll keeps up: since when no poll has finished, once that is longer than
  /// `PollHealth.stalledAfterMs`, with what the running poll waits on, the repos where git didn't answer, and the
  /// failure of GitHub's requests. With the timer off, no poll is due, so none counts as late.
  func health(now: Int64) -> PollHealth {
    let p = progress.withLock { $0 }
    let since = p.started ?? p.finished ?? createdAt
    let stalled =
      settings.pollSeconds > 0 && now - since > PollHealth.stalledAfterMs(pollSeconds: settings.pollSeconds)
      ? since : nil
    return PollHealth(
      stalledSince: stalled, step: stalled == nil ? nil : p.step, lastPoll: p.finished,
      stalls: service.gitStalls.list(now: now), github: client.failure)
  }

  /// The session's count, unless `pr` calls for another base than the count used. The poller records a PR change
  /// after it counts, so a count can lag the PR by one poll.
  func divergence(of id: String, pr: PullRequest?) -> BranchDivergence? {
    let counted = divergences.withLock { $0[id] }
    return counted.flatMap { $0.base == DivergenceBase(pr) ? $0.value : nil }
  }
  /// How long a PR's stack lasts before a poll walks it again, in ms.
  var stackRefreshMs: Int64 = 600_000

  /// A PR that the poller read, with its comments from `GitHub.bodyAuthors`.
  struct CachedPR {
    var pr: PullRequest
    var comments: [PRComment]
    /// When the poller last read the PR from GitHub, in ms.
    var polled: Int64
    /// The mark of the head commit's checks in that read, when the read asked for it.
    var checkMark: CheckMark?
    /// The time from which an approval check's text names the owners that `pr.verdicts` approve for, in ms. The check
    /// updates its text a little after a review.
    var verdictsSettled: Int64
    /// Whether GitHub reported an error for the PR in that read. A field that the error left null reads as empty, so
    /// the read shows neither the PR's checks nor its verdicts.
    var partial = false
    /// When sbd last applied a fact about the PR that came without a GitHub read, in ms. Nothing sets it yet.
    var factAt: Int64?

    /// The `verdictsSettled` of a read of `pr` at `polled` that follows `last`. The verdicts count as changed at
    /// `polled` unless the read shows that they are the ones that `last` saw. A first read shows nothing, because
    /// GitHub gives no time for a dismissed review. A full page of verdicts shows nothing, because it can leave out
    /// the verdict that changed. A `partial` read shows nothing, and neither does a read that follows one.
    static func verdictsSettled(_ pr: PullRequest, partial: Bool, after last: CachedPR?, polled: Int64) -> Int64 {
      // The status query doesn't read the teams. `applyCodeOwners` adds them later.
      func withoutTeams(_ reviews: [Review]) -> [Review] {
        reviews.map {
          var review = $0
          review.teams = nil
          return review
        }
      }
      guard !partial, let last, !last.partial, !pr.verdictsPageIsFull,
        withoutTeams(pr.verdicts) == withoutTeams(last.pr.verdicts)
      else { return polled + 120_000 }
      return last.verdictsSettled
    }
  }

  /// Caches a status read of a PR. The status query reads neither the merged base nor the Depot run. The PR
  /// therefore keeps the cached merged base while its base branch stays the same. It also keeps the cached Depot
  /// run, or else the one that the event log held.
  func store(
    _ pr: PullRequest, comments: [PRComment], polled: Int64, checkMark: CheckMark? = nil, partial: Bool = false
  ) {
    var pr = pr
    let last = prs[pr.id]
    if let last, last.pr.base == pr.base { pr.mergedBase = last.pr.mergedBase }
    pr.depot = last?.pr.depot ?? recordedDepot.removeValue(forKey: pr.id)
    prs[pr.id] = CachedPR(
      pr: pr, comments: comments, polled: polled, checkMark: checkMark,
      verdictsSettled: CachedPR.verdictsSettled(pr, partial: partial, after: last, polled: polled), partial: partial,
      factAt: last?.factAt)
  }

  /// What the poller knows about one session.
  struct Tracked {
    /// The session's host, or nil on this Mac.
    var host: String?
    var branch = Branch()
    var divergence = DivergenceRead()
    var remoteBranch = RemoteBranchRead()
    /// What `refreshWorktreeHead` compared when sbd last read the worktree's HEAD, and when.
    var worktreeHead: (stamp: [String], at: Int64)?
    var transcript: Transcript
    /// When the poller last counted the folder's uncommitted files, the session's last activity at that time, and
    /// the count's key: the finished PR's id, or "" for a work session without a PR.
    var counted: (at: Int64, activity: Int64, key: String)?
    /// The PR that the event log held when this sbd first saw the session. It
    /// keeps a restart from losing the PR of a session whose HEAD is detached
    /// or whose conversation `/clear` replaced. The poller drops it when the
    /// branch's lookup finds a PR. It also drops it when the lookup finds none
    /// and the recorded PR is the folder's earlier work, as `readPRs` decides.
    var recordedPRId: String?
    /// The linked or recorded PRs that are the folder's open earlier work and
    /// that the folder did not make on its current branch. They do not count,
    /// but the poller keeps reading them, so a later head that the folder
    /// made brings them back.
    var hidden: Set<String> = []

    /// The session's open PR while its branch has a different PR. A session works on one PR, so it keeps the first
    /// one until that PR closes. `record` sets it.
    var pinnedPRId: String?

    /// The PR that the session shows: the pinned PR, else the candidate.
    var prId: String? { pinnedPRId ?? candidatePRId }

    /// The branch's PR comes first, then the transcript's.
    var candidatePRId: String? {
      [branch.prId, transcript.prId, recordedPRId].compactMap { $0 }.first { !hidden.contains($0) }
    }

    /// The PRs that the poller reads for the session, hidden ones included.
    var readIds: [String] { [pinnedPRId, branch.prId, transcript.prId, recordedPRId].compactMap { $0 } }
  }

  /// The folder's branch and its PR.
  struct Branch {
    var gitDir: String?
    var commonDir: String?
    var gitDirRead: Int64?
    /// The text of the HEAD file and the modification time of the repo's
    /// config when git last ran, which change with the branch or a remote.
    var head: String?
    var configStamp: Date?
    /// The branch that HEAD names, kept while HEAD is detached.
    var name: String?
    /// The session's branch in its GitHub repo, or nil outside one.
    var key: PRKey?
    /// The node id of the branch's PR.
    var prId: String?
    /// When the poller last looked the key up. nil until the first lookup.
    var lookedUp: Int64?
    /// The branches that HEAD's reflog shows the folder had checked out, each
    /// by its local name and by the upstream name that its `merge` config
    /// gives. The poller reads it again when HEAD moves to a branch. It keeps
    /// the last value while HEAD is detached. It is empty when the reflog
    /// can't be read.
    var checkedOut: Set<String> = []
    /// The commits that the folder made on its branch since it switched to
    /// it, from HEAD's reflog. nil when the reflog shows no switch.
    var made: Set<String>?
    /// The size of HEAD's reflog when the poller last read it.
    var reflogSize: UInt64?
    /// The remote that `GitHub.prRemote` picks from the repo's config when HEAD was last on a branch.
    var prRemote: String?
    /// The remote that HEAD's branch pushes to, when HEAD was last on a branch.
    var pushRemote: String?
  }

  /// The branch that a session's commit counts compare HEAD with.
  enum DivergenceBase: Equatable, Sendable {
    case defaultBranch
    case prBase(String)

    /// The open PR's base, else the remote's default branch without a PR. Nil for a finished PR, which gets no count.
    init?(_ pr: PullRequest?) {
      guard let pr else {
        self = .defaultBranch
        return
      }
      guard pr.state == .open, !pr.base.isEmpty else { return nil }
      self = .prBase(pr.base)
    }

    var prBranch: String? {
      guard case .prBase(let name) = self else { return nil }
      return name
    }
  }

  /// A count and the base that it was made against, as the summaries read them.
  struct CountedDivergence: Sendable {
    var base: DivergenceBase
    var value: BranchDivergence
  }

  /// A count of the folder's commits ahead of and behind a ref.
  struct CountRead<Counted> {
    /// What the count depends on, as `countStamp` gives it, when git last counted. A change to any of it makes the
    /// poller count again.
    var stamp: [String]?
    var at: Int64?
    var counted: Counted?
    /// The ref and the HEAD that git last counted, as `recount` takes them.
    var against: String?
  }

  /// The folder's count against its base branch.
  typealias DivergenceRead = CountRead<CountedDivergence>
  /// The folder's count against the branch that it pushes to.
  typealias RemoteBranchRead = CountRead<BranchDivergence>

  /// The session's transcript and the PR of its last pr-link line.
  struct Transcript {
    var claudeSessionId: String
    /// The name of the project folder of the session's transcripts. A
    /// conversation that `/clear` starts writes its transcript there too.
    var folder: String?
    var path: String?
    /// The account whose folder `path` is in.
    var configDir: String?
    var offset = 0
    var link: PRKey?
    var prId: String?
    var lookedUp = false
  }

  /// The node id of a PR that an open wait or a merge trigger names, and when
  /// the poller last looked it up.
  struct Target {
    var prId: String?
    var lookedUp: Int64
  }

  /// A session as the poll sees it.
  struct Watched {
    var id: String
    var cwd: String
    var claudeSessionId: String
    var agent: Agent
    /// Nil while the session's host is not ready.
    var configDir: String?
    /// The site that holds the session's folder and transcript.
    var site: any SessionSite
    /// The branch that sbd shows for the session.
    var branch: String?
    var kind: SessionKind
    var facts: SessionFacts
  }

  struct Stats: Encodable, GitHubCost {
    var lookups = 0
    var polled = 0
    var requests = 0
    var points = 0
    var changed = 0
    var resolved = 0
    var merged = 0
    var depotRequests = 0
    var depotRuns = 0
    var trunkRuns = 0
    var resumed = 0
    var planReads = 0
    var planWrites = 0
    var issueReads = 0
  }

  init(
    service: Service, settings: GitHubSettings, depot: DepotSettings, trunk: TrunkSettings,
    gitlab: GitLabSettings = GitLabSettings(),
    providers: [any PRChangeProvider] = []
  ) {
    self.service = service
    self.settings = settings
    self.gitlab = gitlab
    let client = GitHubClient(settings: settings)
    self.client = client
    self.gitlabClient = GitLabClient(service: service, settings: gitlab)
    self.depot = depot.enabled ? DepotPoller(settings: depot) : nil
    self.trunk = TrunkPoller(settings: trunk, intervalMs: settings.pendingMs)
    let events: [any PRChangeProvider] =
      settings.events.mode == .off ? [] : [EventStreamsProvider(client: client, settings: settings.events)]
    let mode: PRChangeHub.Mode =
      switch settings.events.mode {
      case .shadow: .shadow
      // `.off` creates no events provider, so the mode applies only to the providers that a test passes in.
      case .off, .read: .read
      }
    self.hub = PRChangeHub(providers: providers + events, queue: queue, mode: mode)
    hub.reader = self
  }

  /// Starts the providers, and the poll timer unless `pollSeconds` is 0. A provider runs without the timer.
  func start() {
    hub.start()
    guard settings.pollSeconds > 0 else { return }
    let t = DispatchSource.makeTimerSource(queue: queue)
    t.schedule(deadline: .now() + settings.pollSeconds, repeating: settings.pollSeconds)
    // The handler runs on `queue`, so the ticks that come during a cycle merge into one.
    t.setEventHandler { [self] in onCycleThread { [self] in _ = cycle(all: false) } }
    t.resume()
    timer = t
  }

  /// Runs `body` on `queue` from a new thread with `LargeStackThread.stackSize` of stack, and returns at once. A
  /// block on `queue` from a GCD thread or a Swift concurrency thread gets 512 KB of stack. `cycle` can use more
  /// when its events evaluate sessions. `queue.sync` runs the block on the new thread.
  private func onCycleThread(_ body: @escaping @Sendable () -> Void) {
    LargeStackThread.start { [self] in queue.sync(execute: body) }
  }

  /// Reads the PRs, whether or not they are due, at a poll `after` ms from now or later. The requests that come
  /// before that poll share it. A PR that no session, wait, or merge trigger names is not read. `sb poll --stats`
  /// counts each read under `trigger`. It runs on `queue`.
  func requestRead(_ ids: some Sequence<String>, after: Int64, trigger: ReadTrigger) {
    dispatchPrecondition(condition: .onQueue(queue))
    if let at = readRequests.request(ids, at: nowMs() + after, trigger: trigger) { scheduleWake(at) }
  }

  /// Reads the PRs at the next poll, whenever that runs, whether or not they are due. It runs on `queue`.
  func readAtNextPoll(_ ids: some Sequence<String>, trigger: ReadTrigger) {
    dispatchPrecondition(condition: .onQueue(queue))
    readRequests.readAtNextPoll(ids, trigger: trigger)
  }

  /// Withdraws the PR's timed read when it was requested with `trigger`. It runs on `queue`.
  func cancelRead(_ id: String, trigger: ReadTrigger) {
    dispatchPrecondition(condition: .onQueue(queue))
    readRequests.cancel(id, trigger: trigger)
  }

  /// Runs the poll that a request scheduled, unless an earlier poll read every due request. Then it schedules a
  /// wake for the requests that remain.
  func readWake() {
    dispatchPrecondition(condition: .onQueue(queue))
    if readRequests.fire(now: nowMs()) { _ = cycle(all: false) }
    if let at = readRequests.rearm() { scheduleWake(at) }
  }

  private func armReadTimer(at: Int64) {
    let t =
      readTimer
      ?? {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.setEventHandler { [weak self] in
          guard let self else { return }
          onCycleThread { self.readWake() }
        }
        t.resume()
        readTimer = t
        return t
      }()
    t.schedule(deadline: .now() + .milliseconds(Int(max(0, at - nowMs()))))
  }

  /// The PRs that a session, a wait, or a merge trigger names. A poll reads only these.
  private var namedPRIds: Set<String> {
    Set(tracked.values.flatMap(\.readIds)).union(targets.values.compactMap(\.prId))
  }

  /// Whether this Mac's GitHub login may read `repo` for a session on `host`. A session on this Mac reads any repo.
  /// A box chooses the repo of its session through its git remotes, its transcript, its PR's body, and its waits. A
  /// session on a host therefore reads only a repo that `Service.hostMayRead` allows.
  func mayRead(_ repo: String, for host: String?) -> Bool {
    host.map { service.hostMayRead(repo, on: $0) } ?? true
  }

  /// The key when `mayRead` allows its repo for the session's host. A remote host's `repos` name GitHub
  /// repositories. The same owner/name on GitLab is a different project, and a host cannot name a GitLab host yet,
  /// so a session on a remote host does not look up a merge request.
  private func readable(_ key: PRKey?, for host: String?) -> PRKey? {
    guard let key, !(key.isGitLab && host != nil) else { return nil }
    return mayRead(key.repo, for: host) ? key : nil
  }

  /// Runs one poll and returns what it did. With `all`, it reads every PR,
  /// looks up every branch, and counts every finished PR's folder, due or not.
  func poll(all: Bool) -> JSON {
    dispatchPrecondition(condition: .notOnQueue(queue))
    return LargeStackThread.run { [self] in queue.sync { cycle(all: all) } }
  }

  /// The sources of PR changes, for `sb sources`. With `recheck`, each provider first tries again what made it
  /// unavailable.
  func sources(recheck: Bool = false) -> PRSources {
    guard !hub.providers.isEmpty else { return PRSources(providers: [], pollSeconds: settings.pollSeconds) }
    if recheck { hub.providers.forEach { $0.recheck() } }
    var report = queue.sync { hub.report() }
    report.pollSeconds = settings.pollSeconds
    return report
  }

  /// The GitHub requests and points since sbd started, without polling.
  func usageReport() -> JSON {
    (try? JSON(encoding: client.usageReport())) ?? [:]
  }

  private func cycle(all: Bool) -> JSON {
    var stats = Stats()
    var failure: String?
    let sessions: [Watched] = service.queue.sync {
      service.entries.map { id, e in
        Watched(
          id: id, cwd: e.session.cwd, claudeSessionId: e.session.claudeSessionId, agent: e.session.runningAgent,
          configDir: try? service.conversationAccount(of: e.session),
          site: service.site(for: e.session), branch: e.branch, kind: e.session.kind, facts: e.facts)
      }
    }
    let now = nowMs()
    progress.withLock { $0.started = now }
    let requested = readRequests.take(now: now)
    let ids = Set(sessions.map(\.id))
    tracked = tracked.filter { ids.contains($0.key) }
    var shared = Shared()
    for s in sessions {
      refreshLocal(s, all: all, now: now, shared: &shared)
      refreshWorktreeHead(s, all: all, now: now)
    }
    let counted = tracked.compactMapValues(\.divergence.counted)
    divergences.withLock { $0 = counted }
    refreshPlans(all: all, now: now, stats: &stats)
    var interest = interests()
    interest.keys.formUnion(dependencyKeys(sessions))
    interest.keys.formUnion(planKeys())
    targets = targets.filter { interest.keys.contains($0.key) }
    // GitLab lookup and read run inside these catches. The GitHub error is rethrown after them, so a rate limit
    // or a missing gh token still updates the merge requests from this poll. A failed GitHub lookup skips the
    // GitHub reads, so the requested reads go back for the next poll.
    do {
      try lookUp(all: all, now: now, interest: interest, stats: &stats)
    } catch {
      failure = "\(error)"
      logLine("github: \(error)")
    }
    let readGitHub = failure == nil
    do {
      // A requested PR, such as an edge that `recordDependencies` kept, is read at once, as a new wait's PR is.
      try readPRs(
        all: all, now: now, waited: waitedOn(interest, sessions, now: now), requested: requested,
        queued: queuedPRs(), readGitHub: readGitHub, stats: &stats)
      if readGitHub {
        try checkDeploys(
          deployTargets(interest) + edgeDeployTargets(sessions, now: now), all: all, now: now, stats: &stats)
      }
    } catch {
      logLine("github: \(error)")
      if failure == nil { failure = "\(error)" }
    }
    // The next poll reads the requested PRs that a failed poll didn't read and that a session, wait, or merge
    // trigger still names. A timed request would schedule a wake that fails again at once while GitHub keeps failing.
    if failure != nil {
      let named = namedPRIds
      for (id, trigger) in requested where named.contains(id) && prs[id]?.polled != now {
        readRequests.readAtNextPoll([id], trigger: trigger)
      }
    }
    let depotError = refreshDepot(all: all, now: now, stats: &stats)
    let issuesError = refreshIssues(all: all, now: now, stats: &stats)
    // Each status read rebuilds its PR without a requirement. The reads
    // above can throw after they rebuild some PRs, so the apply runs after
    // the catch and before `record` compares each PR.
    let codeOwnersError = readCodeOwners(all: all, now: now, stats: &stats)
    applyCodeOwners()
    stats.trunkRuns = readTrunk(sessions, all: all, now: now)
    let failedChecksError = readFailedChecks(all: all, now: now, stats: &stats)
    applyFailedChecks()
    // Whether a PR's details are read depends on its failed checks, so this follows their apply.
    let mergeDetailsError = readMergeDetails(sessions, now: now, stats: &stats)
    applyMergeDetails()
    let viewerError = readViewer(stats: &stats)
    for s in sessions { stats.changed += record(s, all: all, now: now) ? 1 : 0 }
    resolveWaits(interest, stats: &stats)
    recordDependencies(sessions, now: now, stats: &stats)
    updatePlans(all: all, now: now, stats: &stats)
    // The stack is display only, so its reads follow the state updates and never delay them.
    let stacksError = readStacks(sessions, all: all, now: now, stats: &stats)
    let kept = namedPRIds
    prs = prs.filter { kept.contains($0.key) }
    gitlabNotesUnread.formIntersection(kept)
    // The waits are read again, so a wait that this poll resolved no longer counts.
    var open = interest
    open.waits = service.openWaits(GitHubPoller.waitKinds)
    let (waited, queued) = (waitedOn(open, sessions, now: now), queuedPRs())
    let published = Dictionary(
      uniqueKeysWithValues: prs.map { id, read in
        let seconds = settings.pollSeconds(of: candidate(id, waited: waited, queued: queued), now: now)
        return (id, PolledPR(at: read.polled, pollSeconds: seconds))
      })
    polledAt.withLock { $0 = published }
    recordedDepot = recordedDepot.filter { kept.contains($0.key) }
    pruneCodeOwners()
    pruneMergeDetails()
    pruneFailedChecks(keeping: kept)
    let comments = Set(prs.values.flatMap { $0.comments.map(\.id) })
    bodies = bodies.filter { comments.contains($0.key) }
    feedHub(sessions, interest)
    progress.withLock {
      $0.started = nil
      $0.finished = nowMs()
    }
    var result = (try? JSON(encoding: stats).object) ?? [:]
    if let failure { result["error"] = .string(failure) }
    if let depotError { result["depotError"] = .string(depotError) }
    if let issuesError { result["issuesError"] = .string(issuesError) }
    if let codeOwnersError { result["codeOwnersError"] = .string(codeOwnersError) }
    if let mergeDetailsError { result["mergeDetailsError"] = .string(mergeDetailsError) }
    if let failedChecksError { result["failedChecksError"] = .string(failedChecksError) }
    if let viewerError { result["viewerError"] = .string(viewerError) }
    if let stacksError { result["stacksError"] = .string(stacksError) }
    if let problem = trunk.problem { result["trunkError"] = .string(problem) }
    let paused = client.pausedUntil
    if paused > nowMs() { result["pausedUntil"] = .number(Double(paused)) }
    return .object(result)
  }

  // MARK: Local facts

  /// What one poll reads once for every session: each config dir's project
  /// folders, and each repo's git config. A host can hold the paths that this Mac
  /// holds, so each read belongs to the path and its site.
  struct Shared {
    var projects: [SitePath: [String]] = [:]
    var configs: [SitePath: [String: String]] = [:]
  }

  /// Reads the session's branch and the new lines of its transcript. For a session on a host, it keeps the
  /// last values unless the host answered every read.
  func refreshLocal(_ s: Watched, all: Bool, now: Int64, shared: inout Shared) {
    let before = (tracked[s.id], shared)
    do {
      try s.site.confirmed("the poll of \(s.id)") { machine in
        refreshLocal(s, at: CheckedSite(s.site, machine: machine), all: all, now: now, shared: &shared)
      }
    } catch {
      (tracked[s.id], shared) = before
    }
  }

  private func refreshLocal(_ s: Watched, at site: any SessionSite, all: Bool, now: Int64, shared: inout Shared) {
    if tracked[s.id] == nil, let pr = s.facts.pr, prs[pr.id] == nil {
      if let run = pr.depot { recordedDepot[pr.id] = run }
      restoreFailedChecks(pr)
    }
    let host = s.site.hostName
    var t =
      tracked[s.id]
      ?? Tracked(
        transcript: Transcript(claudeSessionId: s.claudeSessionId),
        recordedPRId: s.facts.pr.flatMap { pr in
          guard mayRead(pr.repo, for: host), !(host != nil && GitLab.isMR(pr.id)) else { return nil }
          return pr.id
        })
    t.host = host
    refreshBranch(
      &t.branch, cwd: s.cwd, at: site, all: all, now: now, watchReflog: !t.hidden.isEmpty, configs: &shared.configs)
    refreshDivergence(&t.divergence, t.branch, s, at: site, all: all, now: now)
    refreshRemoteBranch(&t.remoteBranch, t.branch, s, at: site, all: all, now: now)
    // `/clear` starts another conversation, with its own transcript. The
    // session keeps the PR that the old one linked until the new one links
    // another.
    if t.transcript.claudeSessionId != s.claudeSessionId {
      t.transcript.claudeSessionId = s.claudeSessionId
      t.transcript.path = nil
      t.transcript.offset = 0
    }
    // A move to another account copies the transcript. The new copy is the
    // one that grows.
    if t.transcript.configDir != s.configDir {
      t.transcript.configDir = s.configDir
      t.transcript.folder = nil
      t.transcript.path = nil
    }
    // A Codex rollout holds no pr-link lines, so only the branch lookup finds a Codex session's PR.
    if s.agent == .claude {
      readTranscript(&t.transcript, configDir: s.configDir, cwd: s.cwd, at: site, projects: &shared.projects)
    }
    tracked[s.id] = t
  }

  /// The git config keys that `GitHub.branchKey` reads, as a pattern of `git config --get-regexp`.
  static let branchKeyConfig =
    #"^(remote\..*\.(url|gh-resolved)|remote\.pushdefault|branch\..*\.(pushremote|remote|merge))$"#

  /// Reading the HEAD file and the config's modification time costs less
  /// than running git, so git runs only when either changed. A folder outside
  /// git is checked again once per idle interval. A commit changes HEAD's
  /// reflog but not the HEAD file, so `watchReflog` also checks the reflog's
  /// size. Only a session with a hidden PR needs that.
  private func refreshBranch(
    _ b: inout Branch, cwd: String, at site: any SessionSite, all: Bool, now: Int64, watchReflog: Bool,
    configs: inout [SitePath: [String: String]]
  ) {
    let machine = site.machine
    let read = machine.text
    var head = b.gitDir.flatMap { read("\($0)/HEAD") }
    // A git that didn't answer keeps the last folders and branch, and the next poll asks again.
    if head == nil && (all || GitHub.elapsed(since: b.gitDirRead, settings.idleMs, now: now)) {
      do {
        let dirs = try git(cwd, ["rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir"], at: site)?
          .split(separator: "\n").map(String.init)
        b.gitDir = dirs?.first
        b.commonDir = dirs?.last
        b.gitDirRead = now
        head = b.gitDir.flatMap { read("\($0)/HEAD") }
      } catch {
        b.gitDirRead = nil
        return
      }
    }
    let stamp = b.commonDir.flatMap { machine.modified("\($0)/config") }
    let reflogMoved = watchReflog && b.gitDir.flatMap { machine.size("\($0)/logs/HEAD") } != b.reflogSize
    guard all || head != b.head || stamp != b.configStamp || reflogMoved else { return }
    let branch = head.flatMap { GitHub.branch(head: $0) }
    // The worktrees of a repo share its config, so git reads it once per poll.
    let repo = b.commonDir.map { SitePath($0, at: site) }
    if branch != nil, let repo, configs[repo] == nil {
      // git exits 1 when no key matches. A read that fails in another way keeps the last known remotes.
      do {
        let r = try runGit(cwd, ["config", "--get-regexp", Self.branchKeyConfig], at: site)
        if r.status <= 1 { configs[repo] = GitHub.gitConfig(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) }
      } catch is GitUnanswered {
        // Without the remotes, the branch would lose its PR. The branch stays as it was, and the next poll reads again.
        return
      } catch {}
    }
    b.head = head
    b.configStamp = stamp
    // A rebase or a bisect detaches HEAD for a while, and the session keeps
    // its branch's PR meanwhile.
    var key = head != nil ? b.key : nil
    if let branch { b.name = branch }
    if let branch, let common = b.commonDir, let repo {
      let config = configs[repo] ?? [:]
      b.prRemote = GitHub.prRemote(branch: branch, config: config)
      b.pushRemote = GitHub.pushRemote(branch: branch, config: config)
      key = GitHub.branchKey(branch: branch, config: config, gitlabHosts: gitlab.hostSet) { remote in
        GitHub.defaultBranch(of: remote, common: common, read: read)
      }
      let reflogData = b.gitDir.flatMap { machine.read("\($0)/logs/HEAD", from: 0, count: nil) }
      b.reflogSize = reflogData.map { UInt64($0.count) }
      let reflog = reflogData.map { String(decoding: $0, as: UTF8.self) }
      let local = reflog.map(GitHub.checkedOutBranches) ?? []
      b.checkedOut = local.union(local.compactMap { GitHub.upstreamName(of: $0, config: config) })
      b.made = reflog.flatMap { GitHub.commitsSinceSwitch(reflog: $0, to: branch) }
    }
    if key != b.key {
      b.key = key
      b.prId = nil
      b.lookedUp = nil
    }
  }

  /// Counts the commits between HEAD and the base branch on the remote that `GitHub.prRemote` picks. The base
  /// branch is the open PR's base, else the remote's default branch. A session with a finished PR gets no count. git
  /// runs only when HEAD, its branch, its reflog, or the base ref changed, and once per idle interval besides.
  private func refreshDivergence(
    _ d: inout DivergenceRead, _ b: Branch, _ s: Watched, at site: any SessionSite, all: Bool, now: Int64
  ) {
    let machine = site.machine
    guard s.kind == .work, let target = DivergenceBase(s.facts.pr), let gitDir = b.gitDir, let common = b.commonDir,
      let head = b.head, let remote = b.prRemote,
      let base = target.prBranch
        ?? GitHub.defaultBranch(of: remote, common: common, read: machine.text)
    else {
      d = DivergenceRead()
      return
    }
    let ref = "refs/remotes/\(remote)/\(base)"
    let stamp = ["\(target)"] + countStamp(ref, b, gitDir: gitDir, common: common, head: head, machine)
    recount(
      &d, stamp: stamp, against: "\(ref) \(head)", ref: ref, base: "\(remote)/\(base)", s, at: site, all: all, now: now
    ) {
      CountedDivergence(base: target, value: $0)
    }
  }

  /// Counts the commits between HEAD and the PR's head branch on the remote that HEAD's branch pushes to, while the
  /// session's open PR conflicts. Only the conflict rule reads the count, because a push fails while that branch has
  /// commits that HEAD lacks. git runs under the same conditions as in `refreshDivergence`.
  private func refreshRemoteBranch(
    _ d: inout RemoteBranchRead, _ b: Branch, _ s: Watched, at site: any SessionSite, all: Bool, now: Int64
  ) {
    guard s.kind == .work, let pr = s.facts.pr, pr.state == .open, pr.mergeable == .conflicting,
      let gitDir = b.gitDir, let common = b.commonDir, let head = b.head, let pushRemote = b.pushRemote
    else {
      d = RemoteBranchRead()
      return
    }
    let pushRef = "\(pushRemote)/\(pr.head)"
    let ref = "refs/remotes/\(pushRef)"
    let stamp = countStamp(ref, b, gitDir: gitDir, common: common, head: head, site.machine)
    recount(&d, stamp: stamp, against: "\(ref) \(head)", ref: ref, base: pushRef, s, at: site, all: all, now: now) {
      $0
    }
  }

  /// Runs `git rev-list --left-right --count` against `ref` when `stamp` differs from the last count's, and once
  /// per idle interval besides.
  private func recount<Counted>(
    _ d: inout CountRead<Counted>, stamp: [String], against: String, ref: String, base: String, _ s: Watched,
    at site: any SessionSite, all: Bool, now: Int64, _ counted: (BranchDivergence) -> Counted
  ) {
    guard all || stamp != d.stamp || GitHub.elapsed(since: d.at, settings.idleMs, now: now) else { return }
    let output: String?
    do {
      output = try git(s.cwd, ["rev-list", "--left-right", "--count", "\(ref)...HEAD", "--"], at: site)
    } catch {
      // A git that didn't answer keeps the last count of the same ref and HEAD, and the next poll counts again.
      if d.against != against { d = CountRead() }
      return
    }
    d.against = against
    d.stamp = stamp
    d.at = now
    d.counted = output.flatMap { BranchDivergence(base: base, revListCount: $0).map(counted) }
  }

  /// What a count against `ref` depends on: the ref, its loose file, the folder's `headStamp`, and the packed refs'
  /// modification time.
  private func countStamp(
    _ ref: String, _ b: Branch, gitDir: String, common: String, head: String, _ machine: any Machine
  ) -> [String] {
    [ref, machine.text("\(common)/\(ref)") ?? "", packedStamp(common, machine)]
      + headStamp(b, gitDir: gitDir, common: common, head: head, machine)
  }

  /// What the folder's commit depends on: the HEAD file, the reflog's size, and the loose file of HEAD's branch, or
  /// the packed refs' modification time when the branch has no loose file.
  private func headStamp(
    _ b: Branch, gitDir: String, common: String, head: String, _ machine: any Machine
  ) -> [String] {
    // A repo with reflogs turned off records a commit only in the branch's ref.
    let ref = b.name.flatMap { machine.text("\(common)/refs/heads/\($0)") }
    return [
      head, machine.size("\(gitDir)/logs/HEAD").map { "\($0)" } ?? "", ref ?? packedStamp(common, machine),
    ]
  }

  private func packedStamp(_ common: String, _ machine: any Machine) -> String {
    machine.modified("\(common)/packed-refs").map { "\($0.timeIntervalSince1970)" } ?? ""
  }

  /// Has sbd read what the session's worktree has checked out when HEAD, its reflog, or its branch changed, and once
  /// per idle interval besides. It records at once, because the reads of GitHub that follow can take long.
  private func refreshWorktreeHead(_ s: Watched, all: Bool, now: Int64) {
    guard s.site.hostName == nil, let b = tracked[s.id]?.branch, let gitDir = b.gitDir, let common = b.commonDir,
      let head = b.head
    else { return }
    let stamp = headStamp(b, gitDir: gitDir, common: common, head: head, s.site.machine)
    let last = tracked[s.id]?.worktreeHead
    guard all || stamp != last?.stamp || GitHub.elapsed(since: last?.at, settings.idleMs, now: now) else { return }
    let done = waiting(on: "the last commit of \(s.id) in \(s.cwd)") {
      service.readWorktreeHead(s.id, gitSeconds: Self.gitSeconds)
    }
    if done { tracked[s.id]?.worktreeHead = (stamp, now) }
  }

  /// The folder's count of uncommitted files, or nil when git can't count them, and whether the folder is
  /// gone. It is nil when git didn't answer, and for a session on a host unless the host answered both reads, so
  /// the session keeps its last `worktree` facts.
  func worktreeCount(_ s: Watched) -> (dirty: Int?, gone: Bool)? {
    // Without the optional index lock, the count can't make a git commit
    // in the session fail.
    let count = { (site: any SessionSite) in
      try self.git(s.cwd, ["--no-optional-locks", "status", "--porcelain"], at: site)
        .map { $0.split(separator: "\n").count }
    }
    do {
      let dirty = try s.site.confirmed("the count of \(s.id)'s uncommitted files") { machine in
        try count(CheckedSite(s.site, machine: machine))
      }
      return (dirty, try dirty == nil && s.site.folderGone(s.cwd))
    } catch {
      return nil
    }
  }

  /// Whether some remote's default branch contains the folder's HEAD, or nil when git can't tell.
  func headOnDefault(_ s: Watched) -> Bool? {
    try? s.site.confirmed("whether \(s.id)'s HEAD is on a default branch") { machine in
      try self.git(
        s.cwd, ["for-each-ref", "--contains=HEAD", "--format=%(symref)", "refs/remotes/*/HEAD"],
        at: CheckedSite(s.site, machine: machine)
      ).map(GitHub.namesRemoteHead)
    }
  }

  /// The `worktree` event's fields beyond the count, and whether they differ from the session's facts. A finished
  /// PR adds its cleanup checks. A session without a PR adds whether HEAD is on a default branch. It returns nil when
  /// that read failed, so the poller records nothing.
  private func folderExtra(_ s: Watched, finished pr: PullRequest?, dirty: Int?) -> (
    data: [String: JSON], changed: Bool, answered: Bool
  )? {
    guard let pr else {
      guard let onDefault = dirty == 0 ? headOnDefault(s) : false else { return nil }
      return (["onDefault": .bool(onDefault)], onDefault != s.facts.headOnDefault, true)
    }
    // The checks run 8 git commands, or 9 in a worktree that Supacode locked.
    // `sb cleanup` refuses a running turn, so the poller keeps the last result during one.
    let checked: CleanupStatus?
    var answered = true
    if dirty != 0 || pr.state != .merged {
      checked = nil
    } else if s.facts.turnRunning {
      checked = s.facts.cleanupChecked
    } else {
      do {
        checked = CleanupStatus(blocker: try cleanupBlocker(s, pr: pr))
      } catch {
        // A check that git didn't answer blocks cleanup until a later poll checks again.
        checked = CleanupStatus(blocker: "\(error)")
        answered = false
      }
    }
    return (
      checked.map { ["cleanup": $0.reason.map(JSON.string) ?? .null] } ?? [:], checked != s.facts.cleanupChecked,
      answered
    )
  }

  /// `Service.cleanupBlocker`, which `health` names while it runs.
  private func cleanupBlocker(_ s: Watched, pr: PullRequest) throws -> String? {
    try waiting(on: "the cleanup checks of \(s.id) in \(s.cwd)") {
      try service.cleanupBlocker(s.id, pr: pr, gitSeconds: Self.gitSeconds)
    }
  }

  /// The longest the poll waits for a git command, unless `Config.gitTimeoutSeconds` is shorter.
  private static let gitSeconds: Double = 30

  /// Runs `body` while `health` names `step` as what the poll waits on.
  private func waiting<T>(on step: String, _ body: () throws -> T) rethrows -> T {
    progress.withLock { $0.step = step }
    defer { progress.withLock { $0.step = nil } }
    return try body()
  }

  /// `Service.runGit` with the poll's limit.
  private func runGit(_ cwd: String, _ args: [String], at site: any SessionSite) throws -> CommandResult {
    try waiting(on: "git \(args.joined(separator: " ")) in \(cwd)") {
      try service.runGit(cwd, args, at: CheckedSite(site, machine: site.machine, gitSeconds: Self.gitSeconds))
    }
  }

  /// git's trimmed output, or nil when git failed. It throws `GitUnanswered` when git didn't answer in time, so the
  /// caller can keep what it read before.
  private func git(_ cwd: String, _ args: [String], at site: any SessionSite) throws -> String? {
    do {
      let r = try runGit(cwd, args, at: site)
      return r.status == 0 ? r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    } catch  where !(error is GitUnanswered) {
      return nil
    }
  }

  /// Reads the transcript's lines since the last read. Until the poller knows
  /// the session's project folder, it searches every project folder. Then it
  /// looks only in the cwd's folder and that one.
  private func readTranscript(
    _ t: inout Transcript, configDir: String?, cwd: String, at site: any SessionSite,
    projects: inout [SitePath: [String]]
  ) {
    let machine = site.machine
    if t.path == nil, let configDir {
      let known = t.folder
      t.path =
        ClaudeTranscript.find(t.claudeSessionId, account: configDir, cwd: cwd, on: machine) { root in
          if let known { return [known] }
          let folder = SitePath(root, at: site)
          if projects[folder] == nil { projects[folder] = machine.list(root) }
          return projects[folder]!
        }?.path
      if let path = t.path { t.folder = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent }
    }
    guard let path = t.path else { return }
    let transcript = ClaudeTranscript(path: path, machine: machine)
    guard let size = transcript.size, size != UInt64(t.offset) else { return }
    if size < UInt64(t.offset) { t.offset = 0 }
    guard let (link, consumed) = transcript.lastPRLink(from: UInt64(t.offset)) else { return }
    t.offset += consumed
    if let link, link != t.link {
      t.link = link
      t.prId = nil
      t.lookedUp = false
    }
  }

  // MARK: GitHub

  /// Looks up the node ids of the branches with no known PR, and of new
  /// pr-link lines. A branch with no PR is looked up again after the idle
  /// interval, and so is a branch whose PR closed or merged, because the
  /// branch may have a new PR.
  private func lookUp(all: Bool, now: Int64, interest: Interest, stats: inout Stats) throws {
    var keys: Set<PRKey> = []
    for t in tracked.values {
      if let key = readable(t.branch.key, for: t.host) {
        let ended = t.branch.prId.flatMap { prs[$0]?.pr.state }.map { $0 != .open } ?? false
        if (t.branch.prId == nil || ended)
          && (all || GitHub.elapsed(since: t.branch.lookedUp, settings.idleMs, now: now))
        {
          keys.insert(key)
        }
      }
      if let link = readable(t.transcript.link, for: t.host), !t.transcript.lookedUp { keys.insert(link) }
    }
    for key in interest.keys
    where all
      || targets[key].map({ $0.prId == nil && GitHub.elapsed(since: $0.lookedUp, settings.idleMs, now: now) })
        ?? true
    {
      keys.insert(key)
    }
    guard !keys.isEmpty else { return }
    var found: [PRKey: String?] = [:]
    let gitlabKeys = keys.filter(\.isGitLab)
    if !gitlabKeys.isEmpty { found.merge(lookUpGitLab(Array(gitlabKeys))) { $1 } }
    var githubError: Error?
    for chunk in GitHub.chunks(Array(keys.filter { !$0.isGitLab }), size: GitHub.lightChunkSize) {
      do {
        let (query, variables) = GitHub.lookupQuery(chunk)
        found.merge(GitHub.parseLookup(try client.request(query, variables, stats: &stats), chunk)) { $1 }
      } catch {
        githubError = error
        break
      }
    }
    stats.lookups = keys.count
    for key in interest.keys { if let result = found[key] { targets[key] = Target(prId: result, lookedUp: now) } }
    for (id, var t) in tracked {
      if let key = readable(t.branch.key, for: t.host), let result = found[key] {
        t.branch.prId = result
        t.branch.lookedUp = now
        if result != nil { t.recordedPRId = nil }
      }
      if let link = readable(t.transcript.link, for: t.host), let result = found[link] {
        t.transcript.prId = result
        t.transcript.lookedUp = true
      }
      tracked[id] = t
    }
    if let githubError { throw githubError }
  }

  /// What `GitHub.dueReads` needs to know about the PR, from its last read and its waits.
  private func candidate(
    _ id: String, waited: Waited, queued: Set<String>, requested: ReadTrigger? = nil
  ) -> ReadCandidate {
    ReadCandidate(
      pr: prs[id]?.pr, lastPolled: prs[id]?.polled, waitedAt: waited.created[id], requested: requested,
      needs: waited.needs(of: id, queued: queued), turnEndedAt: waited.turnEnded[id],
      partial: prs[id]?.partial ?? false)
  }

  /// Reads the due PRs in chunks, one request after another, then the
  /// merged base of those whose base isn't the default branch, then the
  /// bodies of the new or edited comments from `GitHub.bodyAuthors`. A PR
  /// that GitHub reports NOT_FOUND, as after a deletion, leaves its sessions,
  /// which look their PR up again after the idle interval. A PR that failed
  /// in another way keeps what the poller last read. Without `readGitHub`, it reads only the due merge requests.
  private func readPRs(
    all: Bool, now: Int64, waited: Waited, requested: [String: ReadTrigger], queued: Set<String>, readGitHub: Bool,
    stats: inout Stats
  ) throws {
    // A PR that Trunk queued polls at the pending rate. One that `waited.needs` names polls at the pending rate, or
    // at the review rate when it only awaits a review. A PR with any open wait also polls at once when the wait is
    // newer than the last read. That read can't show what happened after the wait was set. A requested PR, such as an
    // edge that `recordDependencies` kept, is read at once.
    var candidates: [String: ReadCandidate] = [:]
    for id in namedPRIds {
      candidates[id] = candidate(id, waited: waited, queued: queued, requested: requested[id])
    }
    let triggers = GitHub.dueReads(candidates, all: all, now: now, policy: pollPolicy())
    // Only a chunk with a PR that wants its check mark asks for marks, so those PRs share the first chunks.
    let marked = Set(triggers.keys.filter { prs[$0].map(wantsCheckMark) ?? false })
    let ids = marked.sorted() + triggers.keys.filter { !marked.contains($0) }.sorted()
    let gitlabIDs = ids.filter(GitLab.isMR)
    let githubIDs = readGitHub ? ids.filter { !GitLab.isMR($0) } : []
    if readGitHub, !hub.providers.isEmpty {
      let pending = ids.filter { [.pending, .review].contains(triggers[$0]) && !GitLab.isMR($0) }
      hub.countPendingReads(
        total: pending.count,
        reviewOnly: pending.count { candidates[$0]?.onlyAwaitsReview ?? false })
    }
    // A request's cost goes to its PRs after the request returns, because a PR's repo is known only after its first read.
    func count(_ prIds: [String], from before: Stats, to after: Stats, countsReads: Bool) {
      let served = prIds.map { id in
        GitHubUsage.Read(
          trigger: triggers[id] ?? .retry,
          owner: prs[id].map { GitHub.ownerAndName($0.pr.repo).owner.lowercased() } ?? "unknown")
      }
      let requests = after.requests - before.requests
      let points = after.points - before.points
      client.share(requests: requests, points: points, among: served, countsReads: countsReads)
    }
    var stacked: [String] = []
    var gone: Set<String> = []
    var githubError: Error?
    for chunk in GitHub.chunks(githubIDs) {
      let before = stats
      var parsed = false
      // A request that throws still cost what `send` counted, so the split keeps it.
      defer { count(chunk, from: before, to: stats, countsReads: parsed) }
      do {
        let more: [String: JSON] = marked.isDisjoint(with: chunk) ? [:] : ["checkMarks": true]
        let response = try client.request(GitHub.statusQuery, idsVariable(chunk, with: more), stats: &stats)
        let (read, notFound) = GitHub.parseStatus(response, chunk)
        let (marks, partial) = (GitHub.parseCheckMarks(response), GitHub.partialReads(response))
        gone.formUnion(notFound)
        for (pr, comments) in read {
          // A PR whose base query fails keeps the merged base that `store` carried over.
          store(
            pr, comments: comments.filter { GitHub.bodyAuthors.contains($0.author) }, polled: now,
            checkMark: marks[pr.id], partial: partial.contains(pr.id))
          if pr.base != pr.defaultBranch { stacked.append(pr.id) }
        }
        stats.polled += read.count
        parsed = true
      } catch {
        githubError = error
        break
      }
    }
    // A GitHub failure still reads the merge requests that this poll already found.
    gone.formUnion(readGitLab(gitlabIDs, now: now, reviewed: waited.reviewed))
    for (id, var t) in tracked {
      if let prId = t.branch.prId, gone.contains(prId) {
        t.branch.prId = nil
        t.branch.lookedUp = now
      }
      if let prId = t.transcript.prId, gone.contains(prId) { t.transcript.prId = nil }
      if let prId = t.recordedPRId, gone.contains(prId) { t.recordedPRId = nil }
      // A linked or recorded PR in the branch's repo whose head branch the
      // folder had checked out before belongs to the session's earlier work,
      // unless the folder made the PR's head commit on its current branch.
      // Earlier work stops counting once GitHub answers that the current
      // branch has no PR. A PR whose head another checkout made still counts,
      // in this repo or another, because a session can open its PR from
      // another worktree.
      t.hidden = []
      if t.branch.prId == nil, t.branch.lookedUp != nil, let (repo, branch) = t.branch.key?.branchIdentity {
        for id in [t.transcript.prId, t.recordedPRId].compactMap({ $0 }) {
          guard let pr = prs[id]?.pr else { continue }
          switch GitHub.earlierStanding(
            pr, repo: repo, branch: branch, checkedOut: t.branch.checkedOut, made: t.branch.made)
          {
          case .current: break
          case .hidden: t.hidden.insert(id)
          case .dropped:
            if t.transcript.prId == id { t.transcript.prId = nil }
            if t.recordedPRId == id { t.recordedPRId = nil }
          }
        }
      }
      tracked[id] = t
    }
    for (key, target) in targets {
      if let prId = target.prId, gone.contains(prId) { targets[key] = Target(prId: nil, lookedUp: now) }
    }
    if let githubError { throw githubError }
    guard readGitHub else { return }
    for chunk in GitHub.chunks(stacked) {
      let before = stats
      defer { count(chunk, from: before, to: stats, countsReads: false) }
      let response = try client.request(GitHub.baseQuery, idsVariable(chunk), stats: &stats)
      for (id, base) in (response["data"]?["nodes"]?.array ?? []).compactMap(GitHub.parseMergedBase) {
        prs[id]?.pr.mergedBase = base
      }
    }
    // A body that the poller read after its PR's status can carry a newer
    // edit time. A comment that GitHub reports NOT_FOUND, as after a
    // deletion, keeps the status response's copy, which has no body. The
    // poller reads either again only when a status response shows a newer
    // edit time. A body that failed in another way is read again at the next
    // poll.
    let stale = prs.flatMap { id, read in read.comments.map { (prId: id, comment: $0) } }.filter { s in
      bodies[s.comment.id].map { ($0.editedAt ?? "") < (s.comment.editedAt ?? "") } ?? true
    }
    for chunk in GitHub.chunks(stale, size: GitHub.lightChunkSize) {
      let before = stats
      defer { count(Array(Set(chunk.map(\.prId))), from: before, to: stats, countsReads: false) }
      let ids = chunk.map(\.comment.id)
      let (read, gone) = GitHub.parseBodies(try client.request(GitHub.bodyQuery, idsVariable(ids), stats: &stats), ids)
      for comment in read { bodies[comment.id] = comment }
      for s in chunk where gone.contains(s.comment.id) { bodies[s.comment.id] = s.comment }
    }
  }

  /// Sets the Depot run of each PR that the Depot poller read, and returns
  /// the Depot poller's error.
  private func refreshDepot(all: Bool, now: Int64, stats: inout Stats) -> String? {
    guard let depot else { return nil }
    let result = depot.refresh(
      prs.values.map(\.pr).filter { !GitLab.isMR($0.id) }, all: all, now: now, pendingMs: settings.pendingMs,
      idleMs: settings.idleMs)
    for (id, read) in result.reads { prs[id]?.pr.depot = read.run }
    stats.depotRequests = result.requests
    stats.depotRuns = result.reads.values.count { $0.run != nil }
    return result.error
  }

  func idsVariable(_ ids: [String], with more: [String: JSON] = [:]) -> JSON {
    .object(more.merging(["ids": .array(ids.map(JSON.string))]) { $1 })
  }

  /// Sends `query` for each chunk of `ids`, then passes `body` each id, its node (`.null` when GitHub answered no
  /// node for it), and the response. Sets `failure` to the first failure when it has none: what `body` throws for
  /// an id, or `what` and the error of a request.
  func readNodes(
    _ ids: [String], _ query: String, with more: [String: JSON] = [:], what: String, stats: inout Stats,
    failure: inout String?, _ body: (_ id: String, _ node: JSON, _ response: JSON, inout Stats) throws -> Void
  ) {
    for chunk in GitHub.chunks(ids) {
      do {
        let response = try client.request(query, idsVariable(chunk, with: more), stats: &stats)
        let nodes = response["data"]?["nodes"]?.array ?? []
        for (i, id) in chunk.enumerated() {
          do {
            try body(id, i < nodes.count ? nodes[i] : .null, response, &stats)
          } catch {
            failure = failure ?? "\(error)"
          }
        }
      } catch {
        failure = failure ?? "\(what): \(error)"
      }
    }
  }

  // MARK: Events

  /// Records what changed in the session's branch, folder, and PR. The count comes before the PR, so the attention
  /// rules never judge a finished PR by the count of the session's previous PR. Returns whether it recorded a `pr`
  /// event.
  private func record(_ s: Watched, all: Bool, now: Int64) -> Bool {
    guard var t = tracked[s.id] else { return false }
    defer { tracked[s.id] = t }
    recordBranch(s, &t)
    recordFolderCount(s, &t, all: all, now: now)
    return recordPR(s, t)
  }

  /// Pins the session's open PR while its branch has another PR. Records the branch, its remote count, and a refused PR
  /// when they changed.
  private func recordBranch(_ s: Watched, _ t: inout Tracked) {
    t.pinnedPRId = nil
    if let held = s.facts.pr, held.state == .open, let other = t.branch.prId, other != held.id,
      t.candidatePRId == other
    {
      t.pinnedPRId = held.id
    }
    if t.pinnedPRId != nil {
      if let number = t.branch.prId.flatMap({ prs[$0]?.pr.number }), number != s.facts.refusedPR {
        event(s.id, "pr-refused", ["number": .number(Double(number))])
      }
    } else if s.facts.refusedPR != nil, s.facts.pr?.state != .open || t.branch.prId == s.facts.pr?.id {
      event(s.id, "pr-refused", ["number": .null])
    }
    if let name = t.branch.name, name != s.branch { event(s.id, "branch", ["branch": .string(name)]) }
    if t.remoteBranch.counted != s.facts.remoteBranch?.value {
      event(s.id, "remote-branch", ["divergence": t.remoteBranch.counted.flatMap { try? JSON(encoding: $0) } ?? .null])
    }
  }

  /// Records the folder's count of uncommitted files and whether it is gone, once the PR has merged or closed, or for
  /// a work session without a PR once `Attention.awaitsFolderCheck` holds.
  private func recordFolderCount(_ s: Watched, _ t: inout Tracked, all: Bool, now: Int64) {
    let finished = (t.prId.flatMap({ prs[$0]?.pr }) ?? s.facts.pr).flatMap {
      $0.state != .open && s.facts.cleanedUp == nil ? $0 : nil
    }
    // An empty key marks the count of a session without a PR, so a PR that the session opens later gets its own count.
    let countKey: String? =
      if let finished {
        finished.id
      } else if t.prId == nil, Attention.awaitsFolderCheck(kind: s.kind, s.facts, now: now) {
        ""
      } else { nil }
    if let key = countKey, shouldCount(t, s, key, all, now), let (dirty, gone) = worktreeCount(s),
      let extra = folderExtra(s, finished: finished, dirty: dirty)
    {
      // A count whose checks git didn't answer counts again at the next poll.
      t.counted = extra.answered ? (now, s.facts.lastActivity, key) : nil
      if dirty != s.facts.dirty || gone != s.facts.folderGone || extra.changed {
        let data: [String: JSON] = ["dirty": dirty.map { .number(Double($0)) } ?? .null, "gone": .bool(gone)]
        // A finished PR's count must land before its `pr` event, so only a count without a PR waits for the next poll.
        event(
          s.id, "worktree", .object(data.merging(extra.data) { $1 }),
          ifNoActivitySince: key.isEmpty ? s.facts.lastActivity : nil)
      }
    }
  }

  /// Records the session's PR, or that another session owns it, when it changed. Returns whether it recorded one.
  private func recordPR(_ s: Watched, _ t: Tracked) -> Bool {
    var changed = false
    let branchHasNoPR =
      t.branch.key != nil
      && (t.branch.lookedUp != nil || readable(t.branch.key, for: t.host) == nil)
      && (readable(t.transcript.link, for: t.host) == nil || t.transcript.lookedUp)
    if let id = t.prId {
      if let comments = prs[id]?.comments, let shown = shown(id, last: s.facts.pr) {
        let kept = keptComments(comments)
        if s.facts.pr?.id != shown.id, let owner = service.prOwner(of: shown.id, besides: s.id) {
          // Another live session owns this PR and keeps it. This session shows no PR.
          let dropsPR = s.facts.pr != nil
          if dropsPR { event(s.id, "pr", ["pr": .null, "comments": []]) }
          if dropsPR || s.facts.prOwner != owner {
            event(s.id, "pr-owned", ["owner": .string(owner)])
            changed = true
          }
        } else if shown != s.facts.pr || kept != s.facts.prComments {
          var data: [String: JSON] = ["pr": (try? JSON(encoding: shown)) ?? .null]
          if kept != s.facts.prComments { data["comments"] = (try? JSON(encoding: kept)) ?? [] }
          event(s.id, "pr", .object(data))
          changed = true
        }
      }
    } else if let pr = s.facts.pr, !mayRead(pr.repo, for: t.host) || branchHasNoPR {
      // GitHub answered that the branch has no PR. A branch or link in a repo
      // that `mayRead` refuses counts as one with no PR, because the poller
      // never looks it up. Without a branch, as in a folder outside git, the
      // session keeps the PR that it had. The session also drops a recorded
      // PR in a repo that `mayRead` refuses. An older sbd can record one, and
      // so can sbd while the host's `repos` still listed the repo.
      event(s.id, "pr", ["pr": .null, "comments": []])
      changed = true
    } else if s.facts.pr == nil, s.facts.prOwner != nil, branchHasNoPR {
      // The session left the PR that another session owns, so the owner no longer applies.
      event(s.id, "pr-owned", ["owner": .null])
      changed = true
    }
    return changed
  }

  /// A finished PR's folder is counted when the PR finishes, after the
  /// session's next activity, and once per idle interval while it is dirty.
  /// `git status` takes 0.1 to 0.3 s in a large repo, so a clean or missing
  /// folder isn't counted again on its own. The same rules apply to the empty key of a work session without a PR,
  /// whose folder is also counted once per idle interval while HEAD is off the default branch. A fetch moves no
  /// activity, so only that count sees a default branch that came to contain HEAD.
  private func shouldCount(_ t: Tracked, _ s: Watched, _ key: String, _ all: Bool, _ now: Int64) -> Bool {
    guard !all, let counted = t.counted, counted.key == key else { return true }
    if s.facts.lastActivity > counted.activity { return true }
    let unsettled = (s.facts.dirty ?? 0) > 0 || (key.isEmpty && !s.facts.headOnDefault)
    return unsettled && GitHub.elapsed(since: counted.at, settings.idleMs, now: now)
  }

  /// With `activity`, it records nothing when the session had activity after it, as when a turn started after the
  /// poller read the facts that the event's data came from. `shouldCount` then counts again at the next poll.
  func event(_ id: String, _ kind: String, _ data: JSON, ifNoActivitySince activity: Int64? = nil) {
    service.queue.sync {
      guard let e = service.entries[id], activity.map({ e.facts.lastActivity <= $0 }) ?? true else { return }
      service.record(id, kind, data)
    }
  }
}

extension Service {
  /// Starts the pollers' timers and the first read of each worktree's HEAD. sbd calls it once the server listens.
  public func startPollers() {
    readWorktreeHeads()
    github?.start()
    usageReader?.start()
    selfDriving?.start()
    // It runs whether or not the view shows, so sbd releases claims while Self-driving is off.
    if let selfDriving { selfDrivingLinks?.start(every: min(selfDriving.currentSettings.pollSeconds, 60)) }
    startTokenReads()
  }
}
