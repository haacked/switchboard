import Foundation

/// The `github` object in config.json.
public struct GitHubSettings: Codable, Equatable, Sendable {
  /// The gh that `gh auth token` runs from. A name without a slash is looked
  /// up on PATH, then in Homebrew's and the system's bin folders.
  public var gh: String = "gh"
  /// The API base. The GraphQL endpoint is <url>/graphql.
  public var url: String = "https://api.github.com"
  /// How often a pending PR or a PR that awaits a review polls, and how
  /// often sbd polls. 0 turns off the timer. Each `sb poll` then reads every
  /// such PR.
  public var pollSeconds: Double = 30
  /// How often any other PR polls, and how often sbd looks up a branch that
  /// had no PR.
  public var idlePollSeconds: Double = 300
  /// How often a named service's deploy state is read while a deploy wait
  /// names the service.
  public var deployPollSeconds: Double = 120
  /// The GitHub Event Streams source of PR changes.
  public var events = EventSettings()
  /// The names of the checks that stand for a required review, by `owner/name`. Such a check fails until an owner of
  /// the changed files approves the PR.
  public var approvalChecks: [String: [String]] = [:]

  /// The approval checks of `repository`, an `owner/name` compared without case.
  public func approvalChecks(of repository: String) -> [String] {
    approvalChecks.filter { Dependencies.sameRepo($0.key, repository) }.flatMap(\.value)
  }

  /// A timer cycle can start a few ms less than one period after the last
  /// one. Each interval therefore ends half a timer period early, so a PR
  /// that is due at a tick polls at that tick and not at the next one.
  var slackMs: Int64 { Int64(pollSeconds * 500) }
  public var pendingMs: Int64 { Int64(pollSeconds * 1000) - slackMs }
  /// The seconds between two reads of a PR that only awaits a review: four poll intervals, or the idle interval when
  /// that is shorter.
  var reviewPollSeconds: Double { min(pollSeconds * 4, idlePollSeconds) }
  public var reviewMs: Int64 { Int64(reviewPollSeconds * 1000) - slackMs }
  public var idleMs: Int64 { Int64(idlePollSeconds * 1000) - slackMs }
  public var deployMs: Int64 { Int64(deployPollSeconds * 1000) - slackMs }

  /// The seconds between two reads of the PR at `now`, as `GitHub.dueReads` schedules them. Each poll tries a PR that
  /// was never read, or that has a wait, finished turn, or expired acknowledgment newer than its last read.
  public func pollSeconds(of c: ReadCandidate, now: Int64) -> Double {
    guard let pr = c.pr, (c.waitedAt ?? 0) <= (c.lastPolled ?? 0) else { return pollSeconds }
    if GitHub.pollsAtReviewRate(c, now: now) { return reviewPollSeconds }
    return pr.pollsAtPendingRate(needed: !c.needs.isEmpty) ? pollSeconds : idlePollSeconds
  }

  /// `readAt` when it is more than three of the intervals that `pr` polls at before `now`, or else nil. `seconds` is
  /// that interval as the poller gave it with its last read of the PR. It is nil for a PR that the poller has not
  /// read, which each poll tries. The timer polls no PR more often than every `pollSeconds`. A PR that isn't open,
  /// and every PR while the timer is off, has no late read, because no poll is due for it.
  public func lateRead(of pr: PullRequest, readAt: Int64, every seconds: Double?, now: Int64) -> Int64? {
    guard pollSeconds > 0, pr.state == .open else { return nil }
    return now - readAt > Int64(max(seconds ?? pollSeconds, pollSeconds) * 3000) ? readAt : nil
  }

  public init() {}

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = GitHubSettings()
    gh = try c.decodeIfPresent(String.self, forKey: .gh) ?? d.gh
    url = try c.decodeIfPresent(String.self, forKey: .url) ?? d.url
    pollSeconds = try c.decodeIfPresent(Double.self, forKey: .pollSeconds) ?? d.pollSeconds
    idlePollSeconds = try c.decodeIfPresent(Double.self, forKey: .idlePollSeconds) ?? d.idlePollSeconds
    deployPollSeconds = try c.decodeIfPresent(Double.self, forKey: .deployPollSeconds) ?? d.deployPollSeconds
    events = try c.decodeIfPresent(EventSettings.self, forKey: .events) ?? d.events
    let checks = SettingsSection(
      try c.decodeIfPresent(JSON.self, forKey: .approvalChecks), name: "github.approvalChecks")
    for repository in checks?.fields.keys.sorted() ?? [] {
      guard Issues.validRepo(repository) else {
        logLine("skipping github.approvalChecks.\(repository): its key must be an owner/name")
        continue
      }
      approvalChecks[repository] = checks?.field(repository, must: "a list of check names") { value in
        value.strings.flatMap { $0.contains { $0.allSatisfy(\.isWhitespace) } ? nil : $0 }
      }
    }
  }
}

/// The settings of the GitHub Event Streams source of PR changes, `github.events` in config.json.
public struct EventSettings: Codable, Equatable, Sendable {
  public enum Mode: String, Codable, Sendable {
    /// sbd doesn't subscribe.
    case off
    /// sbd subscribes and counts what the streams report, but a signal causes no read and changes no poll rate.
    case shadow
    /// Each signal causes a read of the PR, and so does each stream that opens. The poll rates stay as they are with
    /// the source off.
    case read

    /// A mode that this sbd doesn't know, such as one that a later sbd added, turns the source off, so the rest of
    /// the config still applies.
    public init(from decoder: Decoder) throws {
      self = Mode(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .off
    }
  }

  public var mode: Mode = .off
  /// The most subscriptions that sbd keeps. GitHub allows 100 for each account, and the rest are left for
  /// `gh event listen`.
  public var maxSubscriptions = 80

  public init() {}

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = EventSettings()
    mode = try c.decodeIfPresent(Mode.self, forKey: .mode) ?? d.mode
    maxSubscriptions = max(0, try c.decodeIfPresent(Int.self, forKey: .maxSubscriptions) ?? d.maxSubscriptions)
  }
}

/// What the poller looks a session's PR up by.
public enum PRKey: Hashable, Sendable {
  /// The PR from `branch` in `repo` (owner/name) whose head repository
  /// belongs to `owner`, the owner of the branch's push remote.
  case branch(repo: String, branch: String, owner: String)
  case number(repo: String, number: Int)
  /// A GitLab merge request from `branch` in `project` (`group/name`, or
  /// `group/sub/name`) on `host`. `source` is the project the branch is
  /// pushed to. A fork's merge request is looked up in `project` and kept
  /// only when it comes from `source`.
  case gitlabBranch(host: String, project: String, branch: String, source: String)
  case gitlabNumber(host: String, project: String, number: Int)

  /// The repo (owner/name, or a GitLab project path) that the lookup reads.
  public var repo: String {
    switch self {
    case .branch(let repo, _, _), .number(let repo, _): repo
    case .gitlabBranch(_, let project, _, _), .gitlabNumber(_, let project, _): project
    }
  }

  /// The GitLab host, lowercased, or nil for a GitHub pull request.
  public var gitlabHost: String? {
    switch self {
    case .gitlabBranch(let host, _, _, _), .gitlabNumber(let host, _, _): host.lowercased()
    case .branch, .number: nil
    }
  }

  /// Whether the lookup reads GitLab rather than GitHub.
  public var isGitLab: Bool {
    switch self {
    case .gitlabBranch, .gitlabNumber: true
    case .branch, .number: false
    }
  }

  /// The repository and branch a branch lookup names.
  public var branchIdentity: (repo: String, branch: String)? {
    switch self {
    case .branch(let repo, let branch, _): (repo, branch)
    case .gitlabBranch(_, let project, let branch, _): (project, branch)
    case .number, .gitlabNumber: nil
    }
  }
}

/// One read of a stack walk in `repo` (owner/name).
public enum StackRead: Hashable, Sendable {
  /// The PRs whose head is `branch`.
  case up(repo: String, branch: String)
  /// The PRs whose base is `branch`.
  case down(repo: String, branch: String)

  public var repo: String {
    switch self {
    case .up(let repo, _), .down(let repo, _): repo
    }
  }
}

/// The GraphQL queries and the pure parts of the GitHub poller. Phase 0 test
/// 6 measured the query: a chunk of 20 PRs costs 1 point and answers in
/// about 3 s, and 100 PRs in one request pass GitHub's 10 s limit.
public enum GitHub {
  public static let chunkSize = 20
  /// The chunk size of the lookup and body queries, which ask for little per
  /// item. Phase 0 test 6 looked up 100 branches for 1 point in under 2 s.
  /// `nodes(ids:)` takes at most 100 ids.
  public static let lightChunkSize = 100

  /// The authors whose comment bodies the poller reads: Trunk's queue status
  /// and PostHog's deploy table. Only a GitHub App's login ends in [bot], so
  /// no user can pass for either.
  public static let bodyAuthors: Set<String> = [TrunkComments.author, DeployComment.author]

  /// How a response limits the next request. `limited` means that GitHub
  /// refused the request for a rate limit: a 403 or 429 with `retry-after` or
  /// a rate limit message, or a 200 with a RATE_LIMITED error. `pause` is the
  /// number of seconds before the next request may go out: `retry-after`, the
  /// time until `x-ratelimit-reset` once no points are left, or 60 without
  /// either. A request that spent the last point succeeds, and only the next
  /// one waits. `headers` has lowercase names.
  public static func rateLimit(status: Int, headers: [String: String], response: JSON?, now: Double) -> (
    limited: Bool, pause: Double?
  ) {
    let message = (response?["message"]?.string ?? "").lowercased()
    let spent = headers["x-ratelimit-remaining"] == "0"
    let reset = spent ? headers["x-ratelimit-reset"].flatMap(Double.init).map { max(0, $0 - now) } : nil
    let retry = [headers["retry-after"].flatMap(Double.init), reset].compactMap { $0 }.max()
    let refused = status == 403 || status == 429
    let limited =
      response?["errors"]?.array?.contains { $0["type"]?.string == "RATE_LIMITED" } == true
      || (refused && (retry != nil || message.contains("rate limit")))
    return (limited, (limited || spent) ? (retry ?? 60) : nil)
  }

  /// The error message of a response, on one line.
  public static func message(_ response: JSON?) -> String {
    oneLine(response?["message"]?.string ?? response?["errors"]?.array?.first?["message"]?.string ?? "", max: 120)
  }

  public static func chunks<T>(_ items: [T], size: Int = chunkSize) -> [[T]] {
    stride(from: 0, to: items.count, by: size).map { Array(items[$0..<min($0 + size, items.count)]) }
  }

  /// The PR as its session shows it, with the queue state that its comments
  /// give. GitHub answers UNKNOWN while it computes mergeability again, as
  /// after the base branch moved. The PR then keeps the mergeability that
  /// `last` showed for the same head commit, so a conflict doesn't leave
  /// Needs you and come back.
  ///
  /// `trunk` is what `trunk merge status` printed about the PR. A timeline
  /// gives an open PR's queue state in place of the comments while the
  /// comments show that Trunk holds the PR, show a state that didn't load, or
  /// show the state that the timeline ends in. trunk reads the queue itself.
  /// The comments lag it. Comments that show another final state, or none,
  /// changed after trunk printed the timeline.
  ///
  /// `viewer` is the user who runs sbd. When a removal's text names the person who cancelled the PR,
  /// `queueCancelledByUser` says whether that person is the viewer. The text comes from the newer of the removal
  /// comment and the timeline's last entry, because a timeline that sbd read earlier can describe an older removal.
  public static func shown(
    _ pr: PullRequest, _ comments: [PRComment], trunk: TrunkTimeline.Result? = nil, last: PullRequest?,
    viewer: GitHubViewer? = nil
  ) -> PullRequest {
    var shown = pr
    let change = TrunkComments.change(of: pr, comments)
    shown.queue = change?.state
    shown.queueAt = change?.at.flatMap(Transcript.milliseconds)
    if pr.state == .open {
      switch trunk {
      case .found(let timeline)?:
        if let entry = timeline.entries.last,
          let comments = change?.state, comments.isHeld || comments == .unknown || comments == entry.state
        {
          shown.queue = entry.state
          shown.queueAt = entry.time
          shown.queueLabel = entry.label
          shown.queueText = entry.text
        }
      case .notLoggedIn?:
        shown.trunkLoginNeeded = true
      default:
        break
      }
    }
    let commentAt = change?.at.flatMap(Transcript.milliseconds)
    let newerComment = change?.state == .removed && (commentAt ?? .min) > (shown.queueAt ?? .min)
    let timelineText = newerComment ? nil : shown.queueText
    if shown.queue == .removed, let viewer,
      let canceller = (timelineText ?? change?.line).flatMap(TrunkComments.canceller)
    {
      shown.queueCancelledByUser = viewer.isNamed(canceller)
    }
    if pr.mergeable == .unknown, let last, last.id == pr.id, last.headSha == pr.headSha, let kept = last.mergeable {
      shown.mergeable = kept
    }
    return shown
  }

  /// Why the poller reads a PR at `now`, or nil when the PR isn't due. `all` reads every PR. `waitedAt` is the
  /// newest wait, finished turn, or expired acknowledgment that needs a read after it. `requested` reads the PR
  /// whether or not it is due, with that trigger. `pendingRate` makes the PR poll at `pendingMs` whatever its state.
  /// A PR that was never read is due. A pending PR, or one that awaits a review, is due after `pendingMs`. Any
  /// other PR is due after `idleMs`.
  public static func readTrigger(
    _ pr: PullRequest?, lastPolled: Int64?, waitedAt: Int64?, requested: ReadTrigger? = nil, all: Bool,
    pendingRate: Bool, now: Int64, pendingMs: Int64, idleMs: Int64
  ) -> ReadTrigger? {
    if all { return .poll }
    if (waitedAt ?? 0) > (lastPolled ?? 0) { return .wait }
    if let requested { return requested }
    guard let pr else { return .first }
    let pending = pr.pollsAtPendingRate(needed: pendingRate)
    guard elapsed(since: lastPolled, pending ? pendingMs : idleMs, now: now) else { return nil }
    return pending ? .pending : .idle
  }

  static let prLinkMarker = Data(#""pr-link""#.utf8)

  /// The PR of the last `pr-link` line among the complete lines of `data`,
  /// and the number of bytes up to the end of the last complete line. A
  /// reader that keeps an offset reads the rest again once the line ends.
  public static func lastPRLink(in data: Data) -> (key: PRKey?, consumed: Int) {
    guard let end = data.lastIndex(of: 0x0A) else { return (nil, 0) }
    let complete = data[data.startIndex...end]
    // A transcript reaches 24 MB, so the search runs backwards from its end
    // and parses only the lines that hold the marker.
    var searchEnd = complete.endIndex
    while let marker = complete.range(of: prLinkMarker, options: .backwards, in: complete.startIndex..<searchEnd) {
      let start = complete[..<marker.lowerBound].lastIndex(of: 0x0A).map { $0 + 1 } ?? complete.startIndex
      let stop = complete[marker.upperBound...].firstIndex(of: 0x0A) ?? complete.endIndex
      if let json = try? JSONCoding.decoder.decode(JSON.self, from: Data(complete[start..<stop])),
        json["type"]?.string == "pr-link", let repo = json["prRepository"]?.string, let number = json["prNumber"]?.int
      {
        return (.number(repo: repo, number: number), complete.count)
      }
      searchEnd = start
    }
    return (nil, complete.count)
  }
}
