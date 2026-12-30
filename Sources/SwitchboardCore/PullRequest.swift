import Foundation

public enum PRState: String, Codable, Sendable {
  case open = "OPEN"
  case merged = "MERGED"
  case closed = "CLOSED"

  /// The time that a PR in this state ended: `mergedAt` for a merged PR, `closedAt` for a closed one, nil for an open
  /// one.
  public func endedAt(mergedAt: String?, closedAt: String?) -> String? {
    switch self {
    case .open: nil
    case .merged: mergedAt
    case .closed: closedAt
    }
  }
}

public enum Mergeable: String, Codable, Sendable {
  case mergeable = "MERGEABLE"
  case conflicting = "CONFLICTING"
  /// GitHub hasn't computed the mergeability yet.
  case unknown = "UNKNOWN"
  /// GitLab reports a status that blocks the merge, such as an open discussion.
  case blocked = "BLOCKED"
}

public enum ReviewDecision: String, Codable, Sendable {
  case approved = "APPROVED"
  case changesRequested = "CHANGES_REQUESTED"
  case reviewRequired = "REVIEW_REQUIRED"
}

/// The words of `git pr` for a PR's state and review.
public enum PRStatus: String, Codable, Sendable, CaseIterable {
  case merged = "Merged"
  case closed = "Closed"
  case draft = "Draft"
  case approved = "Approved"
  case changesRequested = "Changes requested"
  case reviewRequired = "Review required"
  case notApproved = "Not approved"
}

/// A review of a PR, or a reviewer's last verdict.
public struct Review: Codable, Equatable, Sendable {
  public var author: String
  /// APPROVED, CHANGES_REQUESTED, COMMENTED, DISMISSED, or PENDING.
  public var state: String
  public var submittedAt: String?
  /// The commit that the review was made on. Only a verdict carries it.
  public var commit: String?
  /// True when a GitHub App wrote the review. nil for a person.
  public var bot: Bool?
  /// The teams, as `org/team`, that the reviewer approved on behalf of. nil
  /// until sbd reads them.
  public var teams: [String]?

  public init(
    author: String, state: String, submittedAt: String? = nil, commit: String? = nil, bot: Bool? = nil
  ) {
    self.author = author
    self.state = state
    self.submittedAt = submittedAt
    self.commit = commit
    self.bot = bot
  }

  public var isApproval: Bool { state == "APPROVED" }
  public var requestsChanges: Bool { state == "CHANGES_REQUESTED" }
  /// Whether the review is the viewer's own draft, which nobody else sees.
  public var isPending: Bool { state == "PENDING" }
}

/// A comment on a PR. A status response carries no body. The poller reads
/// the bodies of the comments that `GitHub.bodyAuthors` wrote.
public struct PRComment: Codable, Equatable, Sendable {
  public var id: String
  /// The login, which ends in [bot] for a GitHub App, as in GitHub's REST API.
  public var author: String
  public var createdAt: String
  public var editedAt: String?
  /// GitHub's includesCreatedEdit: the comment changed after it was posted.
  /// Trunk edits its status comment in place.
  public var edited: Bool
  public var body: String?

  public init(
    id: String, author: String, createdAt: String, editedAt: String? = nil, edited: Bool = false, body: String? = nil
  ) {
    self.id = id
    self.author = author
    self.createdAt = createdAt
    self.editedAt = editedAt
    self.edited = edited
    self.body = body
  }
}

/// A PR as the poller last read it from GitHub.
public struct PullRequest: Codable, Equatable, Sendable, RepoNumbered {
  /// GitHub's node id.
  public var id: String
  public var number: Int
  public var url: String
  /// owner/name.
  public var repo: String
  public var title: String
  /// `PullRequest.hash(body:)` of the description. nil when the poll did not read it, as in events that an older sbd
  /// recorded.
  public var bodyHash: String?
  public var state: PRState
  public var draft: Bool
  public var head: String
  public var headSha: String
  public var base: String
  public var defaultBranch: String?
  public var mergeable: Mergeable?
  /// GitHub leaves it nil when the base branch requires no review.
  public var reviewDecision: ReviewDecision?
  /// Whether the poll read `reviewDecision`, so that a nil there means the
  /// base branch requires no review. nil in events that an older sbd
  /// recorded.
  public var reviewDecisionRead: Bool?
  /// Each reviewer's last approval or change request.
  public var verdicts: [Review]
  /// The last 20 reviews, oldest first.
  public var reviews: [Review]
  public var labels: [String]
  /// The rollup state of the head commit's checks: SUCCESS, FAILURE, ERROR,
  /// PENDING, or EXPECTED. nil when the commit has no checks.
  public var checks: String?
  /// The number of the merged PR whose head branch is this PR's base, while
  /// nothing landed on the base after the merge. GitHub shows it only while
  /// the base branch exists.
  public var mergedBase: Int?
  public var mergedAt: String?
  public var closedAt: String?
  /// The commit that the merge made on the base branch. nil until the PR merges.
  public var mergeCommit: String?
  /// The Trunk queue state that the trunk-io comments show, and nil when no
  /// comment shows one.
  public var queue: TrunkQueueState?
  /// When the comment that gives `queue` last changed, in milliseconds since
  /// the epoch. nil when `queue` is nil or `.unknown`.
  public var queueAt: Int64?
  /// Trunk's name for `queue`, such as "Testing" or "Cancelled", and its
  /// description as markdown. Only `trunk merge status` gives them.
  public var queueLabel: String?
  public var queueText: String?
  /// trunk had no login when sbd asked it about this PR, so `queue` comes
  /// from the comments.
  public var trunkLoginNeeded: Bool?
  /// Whether the user who runs sbd cancelled the PR in Trunk's queue, as Trunk's removal text names the person who
  /// cancelled it. nil when `queue` is not `.removed`, the text names nobody, or sbd does not know the user's name.
  public var queueCancelledByUser: Bool?
  /// The logins or team slugs whose review GitHub still asks for. A reviewer
  /// leaves the list when they submit a review. nil means the poll did not
  /// read the field, as in events that an older sbd recorded. An empty list
  /// means nobody was asked.
  public var reviewRequests: [String]?
  /// The Depot run of a head commit, as the Depot poller last read it. It can
  /// be an earlier head commit's run.
  public var depot: DepotRun?
  /// The PRs that the body's `Depends on` lines name. The poller keeps these
  /// and not the body. nil in events that an older sbd recorded.
  public var dependsOn: [DependencyRef]?
  /// The issues that the body's closing keywords name. The poller keeps
  /// these and not the body. nil when the body names none, and in events
  /// that an older sbd recorded.
  public var closesIssues: [IssueRef]?
  /// Whether the base repository's default branch has a `.trunk` folder,
  /// which a repository that merges through Trunk's queue keeps. nil when the
  /// poll did not read it, as in events that an older sbd recorded.
  public var trunkConfig: Bool?
  /// Whether the base branch merges through GitHub's merge queue. nil when
  /// the poll did not read it.
  public var mergeQueue: Bool?
  /// Whether the GitLab project merges through a merge train. nil for a GitHub
  /// pull request, and for a merge request whose project was not read. The
  /// merge API merges at once on a project that has a train, so the Merge
  /// button stays hidden.
  public var mergeTrain: Bool? = nil
  /// GitLab's `detailed_merge_status`, which says what blocks a merge request. nil for a GitHub pull request.
  public var mergeStatus: String? = nil
  /// Whether the PR is in GitHub's merge queue. nil when the poll did not
  /// read it.
  public var inMergeQueue: Bool?
  /// The PR author's login. nil when the poll did not read it.
  public var author: String?
  /// When the PR was opened, as GitHub sends it. nil when the poll did not read it, as in events that an older sbd
  /// recorded.
  public var createdAt: String?
  /// The login that owns the head branch's repo. nil when GitHub gives none, as for a deleted fork, and in events that
  /// an older sbd recorded.
  public var headOwner: String?
  /// Whether the head branch is in another repo than the PR's. nil when the poll did not read it, as in events that an
  /// older sbd recorded.
  public var crossRepo: Bool?
  /// The number of commits on the PR. nil when the poll did not read it.
  public var commitCount: Int?
  /// The code owner groups that the changed files need. nil when the base
  /// branch requires no code owner review. Also nil when sbd cannot tell.
  public var codeOwners: CodeOwnerRequirement?
  /// The users and teams that GitHub asked to review as code owners, as
  /// `@login` or `@org/team`. nil when the poll did not read every request.
  public var codeOwnerRequests: [String]?
  /// The size, review threads, and description that the merge card shows.
  /// The poller sets them, like `codeOwners`, from a read at the current head
  /// commit. It reads them while the PR is at a merge decision or while a
  /// review nudge can quote them.
  public var mergeDetails: MergeDetails?
  /// The head commit's checks that did not pass. The poller sets them, like `mergeDetails`, from a read at the
  /// current head commit and rollup state, and reads them only while the rollup failed.
  public var failedChecks: Box<FailedChecks>?

  public init(
    id: String, number: Int, url: String, repo: String, title: String = "", state: PRState = .open,
    draft: Bool = false, head: String = "", headSha: String = "", base: String = "main",
    defaultBranch: String? = "main", mergeable: Mergeable? = .mergeable, reviewDecision: ReviewDecision? = nil,
    verdicts: [Review] = [], reviews: [Review] = [], labels: [String] = [], checks: String? = nil,
    mergedBase: Int? = nil, mergedAt: String? = nil, closedAt: String? = nil, queue: TrunkQueueState? = nil,
    reviewRequests: [String]? = nil, mergeCommit: String? = nil, depot: DepotRun? = nil,
    dependsOn: [DependencyRef]? = nil,
    trunkConfig: Bool? = nil, reviewDecisionRead: Bool? = nil, mergeQueue: Bool? = nil, inMergeQueue: Bool? = nil,
    author: String? = nil, codeOwnerRequests: [String]? = nil, closesIssues: [IssueRef]? = nil
  ) {
    self.id = id
    self.number = number
    self.url = url
    self.repo = repo
    self.title = title
    self.state = state
    self.draft = draft
    self.head = head
    self.headSha = headSha
    self.base = base
    self.defaultBranch = defaultBranch
    self.mergeable = mergeable
    self.reviewDecision = reviewDecision
    self.verdicts = verdicts
    self.reviews = reviews
    self.labels = labels
    self.checks = checks
    self.mergedBase = mergedBase
    self.mergedAt = mergedAt
    self.closedAt = closedAt
    self.queue = queue
    self.reviewRequests = reviewRequests
    self.mergeCommit = mergeCommit
    self.depot = depot
    self.dependsOn = dependsOn
    self.trunkConfig = trunkConfig
    self.reviewDecisionRead = reviewDecisionRead
    self.mergeQueue = mergeQueue
    self.inMergeQueue = inMergeQueue
    self.author = author
    self.codeOwnerRequests = codeOwnerRequests
    self.closesIssues = closesIssues
  }

  /// Whether `branch` is the branch that the PR merged into or the repo's default branch. nil when it is neither of
  /// those that the poll read, and the poll did not read both.
  public func isBase(_ branch: String) -> Bool? {
    if !branch.isEmpty, branch == base || branch == defaultBranch { return true }
    return base.isEmpty || defaultBranch?.isEmpty != false ? nil : false
  }

  /// The approval checks that alone fail the head commit's rollup, or nil. A failed Depot job is another failure.
  public var approvalGap: ApprovalGap? {
    guard ChecksRollup(checks) == .failed, depotFailure == nil else { return nil }
    return failedChecks?.value.approval
  }

  /// The state of the head commit's checks that the rules read: the rollup without the approval checks in
  /// `approvalGap`, which are pending while that read is old. `checks` keeps GitHub's own state.
  public var ciChecks: String? {
    guard let gap = approvalGap else { return checks }
    return gap.isOld == true ? "PENDING" : gap.others
  }

  /// The review decision that the rules read. While an open PR has an `approvalGap`, an owner's review is missing,
  /// whatever GitHub decided. `reviewDecision` keeps GitHub's own decision.
  public var effectiveReviewDecision: ReviewDecision? {
    guard state == .open, approvalGap != nil else { return reviewDecision }
    let changesRequested =
      reviewDecision == .changesRequested || (reviewDecision == nil && !changesRequestedBy.isEmpty)
    return changesRequested ? .changesRequested : .reviewRequired
  }

  /// The PR's `git pr` words. The review decision picks them, or the
  /// reviewers' verdicts do when the base branch requires no review.
  public var status: PRStatus {
    switch state {
    case .merged: return .merged
    case .closed: return .closed
    case .open: break
    }
    if draft { return .draft }
    switch effectiveReviewDecision {
    case .approved: return .approved
    case .changesRequested: return .changesRequested
    case .reviewRequired: return .reviewRequired
    case nil:
      if !changesRequestedBy.isEmpty { return .changesRequested }
      return approvers.isEmpty ? .notApproved : .approved
    }
  }

  /// Whether the PR still needs a review, from `effectiveReviewDecision`: true for REVIEW_REQUIRED and
  /// CHANGES_REQUESTED, and while an open PR has an `approvalGap`, whatever GitHub decided. Otherwise false for APPROVED and for a
  /// branch that requires no review, and nil when the poll did not read the decision.
  public var needsReview: Bool? {
    switch effectiveReviewDecision {
    case .reviewRequired, .changesRequested: true
    case .approved: false
    case nil: reviewDecisionRead == true ? false : nil
    }
  }

  /// Whether the head commit's checks ended in failure or error for a reason besides cancelled runs.
  public var checksFailed: Bool { ChecksRollup.failed(ciChecks, failedChecks?.value) }
  /// Whether the rollup failed only because check runs were cancelled.
  public var checksCancelled: Bool { ChecksRollup(ciChecks) == .failed && !checksFailed }
  public var checksPassed: Bool { ChecksRollup(ciChecks) == .passed }

  /// Whether the PR is open, not a draft, and approved.
  public var isApproved: Bool { status == .approved }

  /// Open and not a draft.
  public var ready: Bool { state == .open && !draft }

  /// Whether the PR is submitted to Trunk while GitHub's rules still ask
  /// for a review. Trunk adds a submitted PR to its queue only once the base
  /// branch's rules pass. Such a PR therefore waits on its reviewers and not on Trunk.
  var trunkWaitsOnReview: Bool { queue == .submitted && needsReview == true }

  /// Whether the PR waits on Trunk: Trunk queued it, or it is submitted and
  /// a missing review does not keep it out of Trunk's queue.
  var waitsOnTrunk: Bool { queue?.isHeld == true && !trunkWaitsOnReview }

  /// Whether the next step is a reviewer's and not Trunk's: Trunk shows no
  /// state for the PR, or it waits on the PR's review.
  var queueLeavesItToReview: Bool { queue == nil || trunkWaitsOnReview }

  /// Whether review lets the PR merge: nobody's last verdict requests
  /// changes, GitHub needs no review, and GitHub approved the PR or no review
  /// request is open. GitHub's approval already counts the required reviews,
  /// so other open requests don't hold an approved PR. A decision that the
  /// poll did not read never satisfies it.
  public var reviewSatisfied: Bool {
    guard changesRequestedBy.isEmpty, needsReview == false else { return false }
    return reviewDecision == .approved || (reviewRequests?.isEmpty ?? true)
  }

  /// When the PR merged or closed, in ms, or nil while it is open or when GitHub gave no time.
  public var endedAt: Int64? {
    state.endedAt(mergedAt: mergedAt, closedAt: closedAt).flatMap(Transcript.milliseconds)
  }

  /// When the newest approval was submitted.
  public var approvedAt: String? {
    verdicts.filter(\.isApproval).compactMap(\.submittedAt).max()
  }

  public var approvers: [String] { verdicts.filter(\.isApproval).map(\.author).sorted() }

  /// Whether the PR has approvals and every one is on a commit before the head, as after a push that followed the
  /// last approval. An approval without a commit counts as on the head, as `isOnHead` counts it.
  public var approvedOnlyBeforeHead: Bool {
    let approvals = verdicts.filter(\.isApproval)
    return !approvals.isEmpty && !approvals.contains(where: isOnHead)
  }

  /// The change request that holds the PR on its author, as `Attention.openPR`
  /// counts it: "changes requested by X and Y" for a request on the head
  /// commit, or "changes requested" when GitHub's decision requests changes
  /// that no verdict names. nil when only requests on older commits remain,
  /// because the PR then waits for those reviewers.
  var changesRequestedLine: String? { changesRequestedText(by: changesRequestedOnHead) }

  /// "changes requested by X and Y" for a non-empty `requesters`, or "changes
  /// requested" when GitHub's decision requests changes that no verdict names.
  func changesRequestedText(by requesters: [String]) -> String? {
    if !requesters.isEmpty { return "changes requested by \(Attention.names(requesters))" }
    return changesRequestedUnnamed ? "changes requested" : nil
  }

  /// Whether GitHub's decision requests changes that no verdict names.
  var changesRequestedUnnamed: Bool {
    reviewDecision == .changesRequested && !verdicts.contains(where: \.requestsChanges)
  }

  /// "CI failed", "conflicts with <base>", or the change request on the head
  /// commit, whichever comes first. nil when none of them holds the PR.
  var holdLine: String? {
    if ciFailed { return "CI failed" }
    if mergeable == .conflicting { return "conflicts with \(base)" }
    return changesRequestedLine
  }

  /// The reviewers whose last verdict requests changes.
  public var changesRequestedBy: [String] {
    verdicts.filter(\.requestsChanges).map(\.author).sorted()
  }

  /// Whether the review is on the head commit. A review without a commit
  /// counts, because the poll read no commit to compare. A push after the
  /// review moves the head commit, and the PR then waits for the reviewer.
  func isOnHead(_ review: Review) -> Bool { review.commit == nil || review.commit == headSha }

  /// The reviewers whose last verdict requests changes on the head commit.
  var changesRequestedOnHead: [String] {
    verdicts.filter { $0.requestsChanges && isOnHead($0) }.map(\.author).sorted()
  }

  /// The people whose last verdict requests changes on a commit before the
  /// head, so the PR waits on them to review again. A bot is left out,
  /// because nobody can ask a bot to review again.
  var staleChangeRequesters: [String] {
    verdicts.filter { $0.requestsChanges && $0.bot != true && !isOnHead($0) }.map(\.author).sorted()
  }

  /// Whether the PR asks again for a review from each reviewer whose change
  /// request is on the head commit. GitHub removes a reviewer from
  /// `reviewRequests` when they submit a review. A requester in the list was
  /// therefore asked after their newest review. False when no verdict on the
  /// head commit requests changes or when the poll did not read the review
  /// requests. False when the poll read a full page of verdicts, because the
  /// page can leave out a requester who was not asked again.
  var changeRequestersAskedAgain: Bool {
    let requested = changesRequestedOnHead
    guard !requested.isEmpty, !verdictsPageIsFull, let asked = reviewRequests else { return false }
    return requested.allSatisfy { r in asked.contains { Wait.sameLogin($0, r) } }
  }

  /// Whether the poll read a full page of verdicts. GitHub gives no total, so the page can leave out a reviewer's
  /// verdict.
  public var verdictsPageIsFull: Bool { verdicts.count >= GitHub.verdictsRead }

  /// The change requests that the author answered, or nil unless the PR
  /// author replied after each requester's newest review and the PR would be
  /// In review without its change requests on the head commit. A bot's change
  /// request gives nil.
  /// A reply is a review by the author, which is what a reply in a review
  /// thread makes. A time that does not parse gives nil.
  public var rereview: Rereview? {
    let requested = changesRequestedBy
    // A person's re-review does not clear a bot's change request.
    guard let author = author?.lowercased(), !requested.isEmpty,
      !verdicts.contains(where: { $0.requestsChanges && $0.bot == true })
    else { return nil }
    let requesters = Set(requested.map { $0.lowercased() })
    var newest: [String: Int64] = [:]
    for review in verdicts + reviews where !review.isPending {
      let login = review.author.lowercased()
      guard login == author || requesters.contains(login) else { continue }
      guard let at = review.submittedAt.flatMap(Transcript.milliseconds) else { return nil }
      newest[login] = max(newest[login] ?? at, at)
    }
    guard let repliedAt = newest[author], requesters.allSatisfy({ (newest[$0] ?? .max) < repliedAt }) else {
      return nil
    }
    var answered = self
    answered.verdicts.removeAll { $0.requestsChanges && isOnHead($0) }
    if answered.reviewDecision == .changesRequested { answered.reviewDecision = .reviewRequired }
    guard BoardColumn.prColumn(answered) == .inReview else { return nil }
    return Rereview(reviewers: requested, repliedAt: repliedAt)
  }

  /// Whether something about the PR will change soon: its checks run, or
  /// GitHub hasn't computed its mergeability yet. A merged or closed PR is
  /// never pending.
  public var isPending: Bool {
    state == .open && (checksRunning || mergeable == .unknown)
  }

  /// Whether an open PR that is not a draft waits on a review: review does
  /// not yet satisfy it. A PR whose review decision the poll did not read
  /// awaits a review.
  public var awaitsReview: Bool { ready && !reviewSatisfied }

  /// Whether the PR polls at the pending rate. `needed` says whether an open wait or a queue needs the pending rate.
  public func pollsAtPendingRate(needed: Bool) -> Bool { needed || isPending || awaitsReview }

  /// Whether the head commit's checks have not finished.
  public var checksRunning: Bool { ChecksRollup(ciChecks) == .running }

  /// The GitLab host of a merge request page, lowercased, or nil for a GitHub pull request.
  public var gitlabHost: String? { GitLab.ref(id)?.host.lowercased() }

  /// Where the user merges this pull request when sbd can't tell the method.
  public var mergeElsewhere: String {
    GitLab.isMR(id) ? "merge !\(number) on GitLab" : "merge it on GitHub"
  }
}

/// What a commit's `statusCheckRollup.state` from GitHub says about its checks.
public enum ChecksRollup: Equatable, Sendable {
  case passed
  case failed
  case running

  /// nil for a state that says none of these, and for no state.
  public init?(_ state: String?) {
    switch state {
    case "SUCCESS"?: self = .passed
    case "FAILURE"?, "ERROR"?: self = .failed
    case "PENDING"?, "EXPECTED"?: self = .running
    default: return nil
    }
  }

  /// One state for a list of check runs and statuses: failed when any failed or has a state that `ChecksRollup`
  /// does not know, running when any still runs, and passed when all passed. A check run carries `status` and
  /// `conclusion`, and a status carries `state`. An empty list has no state.
  public init?(contexts: [JSON]) {
    guard !contexts.isEmpty else { return nil }
    let states = contexts.map { c -> ChecksRollup in
      if let state = c["state"]?.string?.uppercased() { return ChecksRollup(state) ?? .failed }
      if c["status"]?.string?.uppercased() != "COMPLETED" { return .running }
      let conclusion = c["conclusion"]?.string?.uppercased() ?? ""
      return GitHub.passingConclusions.contains(conclusion) ? .passed : .failed
    }
    self = states.contains(.failed) ? .failed : states.contains(.running) ? .running : .passed
  }

  /// "checks success" for the rollup state `checks`, or nil when the commit has no checks. A `gap` adds "except" and
  /// the approval checks that `checks` leaves out.
  static func text(_ checks: String?, except gap: ApprovalGap? = nil) -> String? {
    let text = checks.map { "checks \($0.lowercased())" }
    return gap.map { "\(text ?? "no checks") except \($0.names)" } ?? text
  }

  /// Whether the rollup `checks` failed for a reason besides cancelled runs, as `read` shows them.
  static func failed(_ checks: String?, _ read: FailedChecks?) -> Bool {
    ChecksRollup(checks) == .failed && read?.onlyCancelled != true
  }
}

/// The change requests that a PR's author answered.
public struct Rereview: Codable, Equatable, Sendable {
  /// The logins whose last verdict requests changes, sorted, without `@`.
  public var reviewers: [String]
  /// The author's newest reply, in milliseconds since the epoch.
  public var repliedAt: Int64
}

/// What `sb ls` and the GUI show of a session's PR. The app asks for every
/// session each second, so the summary leaves out the reviews and labels.
/// It carries the description's gist and the PR's size, which a review
/// nudge quotes.
public struct PRSummary: Codable, Equatable, Sendable {
  public var number: Int
  public var url: String
  public var repo: String
  /// The GitLab host of a merge request, read from `url`, or nil for a GitHub pull request.
  public var gitlabHost: String? { GitLab.ref(url)?.host }
  public var title: String
  public var state: PRState
  public var status: PRStatus
  /// The branch that the PR merges into.
  public var base: String?
  /// The PR's own branch. nil in a summary from before sbd recorded it.
  public var head: String?
  /// `PullRequest.ciChecks`: the rollup state without a failed approval check, which `failedChecks` names.
  public var checks: String?
  /// The head commit's checks that did not pass, when sbd read them.
  public var failedChecks: FailedChecks?
  public var mergeable: Mergeable?
  public var queue: TrunkQueueState?
  /// The Depot run of the head commit.
  public var depot: DepotRun?
  /// Trunk's name for the queue state, such as "Testing" or "Cancelled", when
  /// sbd read it from trunk.
  public var queueLabel: String?
  public var trunkLoginNeeded: Bool?
  /// The logins or team slugs whose review GitHub still asks for.
  public var reviewRequests: [String]?
  /// nil when GitHub has no review decision, as when the base branch
  /// requires no review.
  public var reviewDecision: ReviewDecision?
  public var approvers: [String]?
  /// When the newest approval was submitted.
  public var approvedAt: String?
  public var inMergeQueue: Bool?
  /// How sbd merges the PR. sbd sets it from the session's facts, so a
  /// summary made from the PR alone leaves it nil.
  public var mergeMethod: MergeMethod?
  /// nil when the PR has no known code owner requirement.
  public var codeOwners: CodeOwnerStatus?
  /// The description's first sentences. nil until sbd reads the PR's details.
  public var gist: String?
  /// Lines added and deleted. nil until sbd reads the PR's details.
  public var additions: Int?
  public var deletions: Int?
  public var rereview: Rereview?
  /// The number of commits on the PR. nil until sbd reads it.
  public var commitCount: Int?
  /// How sbd learns of the PR's changes: `events` when a source of PR changes covers it, else `polling`. nil when
  /// sbd runs no source.
  public var source: String?
  /// The source as `sb get` and the session header print it after the PR's line, or "" without one.
  public var sourceSuffix: String { source.map { " (\($0))" } ?? "" }
  /// When sbd last read the PR from GitHub, set only when that read is older than three poll intervals.
  public var lateRead: Int64?

  /// "read 12m ago" when the PR has a late read, as Details shows it beside the PR's line.
  public func lateReadText(now: Int64 = nowMs()) -> String? { lateRead.map { "read \(ago($0, now: now)) ago" } }

  public init(_ pr: PullRequest) {
    number = pr.number
    url = pr.url
    repo = pr.repo
    title = pr.title
    state = pr.state
    status = pr.status
    base = pr.base
    head = pr.head.isEmpty ? nil : pr.head
    checks = pr.ciChecks
    failedChecks = pr.failedChecks?.value
    failedChecks?.approval = pr.approvalGap
    mergeable = pr.mergeable
    queue = pr.queue
    depot = pr.headDepot
    queueLabel = pr.queueLabel
    trunkLoginNeeded = pr.trunkLoginNeeded
    reviewRequests = pr.reviewRequests
    reviewDecision = pr.reviewDecision
    approvers = pr.approvers
    approvedAt = pr.approvedAt
    inMergeQueue = pr.inMergeQueue
    codeOwners = CodeOwnerStatus(pr)
    gist = pr.mergeDetails?.gist
    additions = pr.mergeDetails?.additions
    deletions = pr.mergeDetails?.deletions
    rereview = pr.rereview
    commitCount = pr.commitCount
  }

  /// The PR's branch when it differs from `branch`, the folder's branch.
  public func otherBranch(than branch: String?) -> String? {
    guard let head, let branch, head != branch else { return nil }
    return head
  }

  /// Where a merge queue holds the PR, for the session's tiles, or nil when
  /// no queue holds it. A merged or closed PR keeps its last queue state.
  /// Trunk drops a draft from its queue. Neither shows a state here.
  public var queueWord: String? {
    guard state == .open, status != .draft else { return nil }
    return queue?.word ?? (inMergeQueue == true ? "Queued" : nil)
  }

  /// The queue state for `line` and the PR tooltip, such as "Trunk testing".
  public var queuePhrase: String? {
    TrunkQueueState.phrase(queue, label: queueLabel, inMergeQueue: inMergeQueue)
  }

  /// The PR's page, or nil unless `url` is https. Any local process can
  /// record a `pr` event, and the app opens this link when the user clicks it.
  public var link: URL? { URL(httpsOnly: url) }

  /// The PR in one line, such as "#18303 Approved, checks success, Trunk
  /// testing".
  public var line: String {
    var line =
      "#\(number) \(status.rawValue)\(ChecksRollup.text(checks, except: failedChecks?.approval).map { ", \($0)" } ?? "")"
    if let queuePhrase { line += ", \(queuePhrase)" }
    if trunkLoginNeeded == true { line += "; trunk login needed" }
    return line
  }
}

extension URL {
  /// The URL in `string`, or nil unless its scheme is https. The app opens a
  /// PR link with NSWorkspace, which would also run a file or app URL.
  public init?(httpsOnly string: String) {
    guard let url = URL(string: string), url.scheme?.lowercased() == "https" else { return nil }
    self = url
  }
}
