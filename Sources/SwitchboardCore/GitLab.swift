import Foundation

/// The `gitlab` object in config.json.
public struct GitLabSettings: Codable, Equatable, Sendable {
  /// Hosts that count as GitLab besides gitlab.com and any host whose name
  /// contains "gitlab", such as `git.example.com`.
  public var hosts: [String] = []
  /// The glab that `glab config get token` runs from. A name without a slash
  /// is looked up on PATH, then in Homebrew's and the system's bin folders.
  public var glab: String = "glab"

  public init() {}

  /// The hosts from `hosts`, lowercased.
  public var hostSet: Set<String> { Set(hosts.map { GitLab.hostName($0) }) }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = GitLabSettings()
    hosts = try c.decodeIfPresent([String].self, forKey: .hosts) ?? d.hosts
    glab = try c.decodeIfPresent(String.self, forKey: .glab) ?? d.glab
  }
}

/// The repo that a remote URL names on GitHub or GitLab.
public struct ForgeRepo: Equatable, Sendable, CustomStringConvertible {
  /// Lowercased, with the port of an http or https URL unless it is 443, as `PullRequest.gitlabHost` writes it.
  /// nil for GitHub.
  public var gitlabHost: String?
  /// owner/name, or the GitLab project path.
  public var repo: String

  /// nil for a URL on neither forge. `gitlabHosts` adds hosts as `GitLab.remote` takes them. nil also for a URL that
  /// git reads through another transport than https, http, or ssh, such as `file://`, whose host git ignores. An ssh
  /// port says nothing about the web host, so it is dropped. A query or fragment of an http or https URL is no part
  /// of the repo. nil unless the host and the path hold only the characters that a forge allows, so `description`
  /// never holds a secret from the URL.
  public init?(remoteURL: String, gitlabHosts: Set<String>) {
    var url = remoteURL
    var port: String?
    if let scheme = url.range(of: "://") {
      let web = ["https", "http"].contains(String(url[..<scheme.lowerBound]))
      guard web || url[..<scheme.lowerBound] == "ssh" else { return nil }
      if web {
        if let end = url.firstIndex(where: { $0 == "?" || $0 == "#" }) { url = String(url[..<end]) }
        let authority = url[scheme.upperBound...].prefix { $0 != "/" }
        let host = authority.split(separator: "@", omittingEmptySubsequences: false).last ?? ""
        let parts = host.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2, parts[1] != "443" { port = String(parts[1]) }
      }
    }
    if let gitlab = GitLab.remote(remoteURL: url, extraHosts: gitlabHosts) {
      gitlabHost = port.map { "\(gitlab.host):\($0)" } ?? gitlab.host
      repo = gitlab.project
    } else if let github = GitHub.repo(remoteURL: url), port == nil {
      repo = github
    } else {
      return nil
    }
    guard GitLab.validPath(repo), gitlabHost.map(GitLab.validHost) ?? true else { return nil }
  }

  public var description: String { gitlabHost.map { "\($0)/\(repo)" } ?? repo }

  /// Whether this is the repo of `pr`, on the PR's forge and host.
  public func isRepo(of pr: PullRequest) -> Bool {
    gitlabHost == pr.gitlabHost && Dependencies.sameRepo(repo, pr.repo)
  }

  /// The first URL of a remote that does not name the repo of `pr`, or nil when every URL does. `configured` holds
  /// the remote's URLs as git's config has them. `read` is the URL that git reads the remote from, and `pushed` holds
  /// the URLs that git pushes to, each after `insteadOf` and `pushInsteadOf` rewrote it. A rewritten URL that names
  /// no forge repo counts as the PR's repo only when it is `read`.
  public static func firstURL(
    offRepoOf pr: PullRequest, configured: [String], read: String?, pushed: [String], gitlabHosts: Set<String>
  ) -> String? {
    let named = { (url: String) in ForgeRepo(remoteURL: url, gitlabHosts: gitlabHosts)?.isRepo(of: pr) }
    return configured.first { named($0) != true }
      ?? ([read].compactMap { $0 } + pushed).first { url in
        !(named(url) ?? (url == read))
      }
  }

  /// The URLs in `pushed` that may be another repo than the one that git read at `read`: each one that is neither
  /// `read` nor a URL that names the same forge repo.
  public static func pushedElsewhere(_ pushed: [String], read: String?, gitlabHosts: Set<String>) -> [String] {
    let readRepo = read.flatMap { ForgeRepo(remoteURL: $0, gitlabHosts: gitlabHosts) }
    return pushed.filter { url in
      url != read && ForgeRepo(remoteURL: url, gitlabHosts: gitlabHosts).map { $0 != readRepo } ?? true
    }
  }
}

/// The remotes' URLs and the URL rewrites in git's config, as `git config -z --get-regexp` lists them with `pattern`.
public struct RemoteConfig: Equatable, Sendable {
  /// It names no remote, because a branch can track a URL that holds a token in place of a remote's name.
  public static let pattern = #"^(remote\..*\.(url|pushurl)|url\..*\.(insteadof|pushinsteadof))$"#

  private var entries: [Entry] = []

  private struct Entry: Equatable, Sendable {
    var key: String
    var value: String
  }

  /// git ends each entry with a NUL and puts a newline between the key and the value.
  public init(listing: String) {
    for entry in listing.split(separator: "\0") {
      let parts = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
      if parts.count == 2 { entries.append(Entry(key: String(parts[0]), value: String(parts[1]))) }
    }
  }

  /// The `url` values and then the `pushurl` values of the remote `name`, before git rewrites them. It is empty when
  /// the config holds no remote of that name, as when `name` is a URL or a path. It leaves out empty values, which
  /// git contacts nothing for.
  public func urls(of name: String) -> [String] {
    ["url", "pushurl"].flatMap { key in
      entries.filter { $0.key.utf8.elementsEqual("remote.\(name).\(key)".utf8) && !$0.value.isEmpty }
        .map(\.value)
    }
  }

  /// The URL that git contacts for `remote`, which the config doesn't name. git reads from `remote` after the longest
  /// `insteadOf` that starts it replaced that start. It pushes to `remote` after the longest `pushInsteadOf` did, and
  /// to the URL that it reads when no `pushInsteadOf` starts `remote`.
  public func contacted(_ remote: String, push: Bool) -> String {
    let read = rewritten(remote, by: "insteadof") ?? remote
    return push ? rewritten(remote, by: "pushinsteadof") ?? read : read
  }

  /// git takes the first of two rules of the same length.
  private func rewritten(_ url: String, by variable: String) -> String? {
    let suffix = ".\(variable)".utf8
    var longest: (base: Substring.UTF8View, length: Int)?
    for entry in entries {
      let key = entry.key.utf8
      let length = entry.value.utf8.count
      guard key.starts(with: "url.".utf8), key.suffix(suffix.count).elementsEqual(suffix),
        url.utf8.starts(with: entry.value.utf8), longest.map({ $0.length < length }) ?? true
      else { continue }
      longest = (key.dropFirst(4).dropLast(suffix.count), length)
    }
    return longest.map { String(decoding: Array($0.base) + url.utf8.dropFirst($0.length), as: UTF8.self) }
  }
}

/// A GitLab merge request, named by its page URL.
public enum GitLab {
  public struct Ref: Equatable, Sendable {
    public var host: String
    public var project: String
    public var number: Int

    public init(host: String, project: String, number: Int) {
      self.host = host
      self.project = project
      self.number = number
    }
  }

  /// A remote on gitlab.com, on a host whose name contains "gitlab", or on
  /// one of `extraHosts`. The project path keeps every `group/sub/name` part.
  public static func remote(remoteURL: String, extraHosts: Set<String> = []) -> (host: String, project: String)? {
    guard let (remoteHost, path) = GitHub.remoteParts(remoteURL), isHost(remoteHost, extraHosts: extraHosts) else {
      return nil
    }
    let host = remoteHost.lowercased() == "altssh.gitlab.com" ? "gitlab.com" : remoteHost
    let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
    return (host, parts.joined(separator: "/"))
  }

  /// The project path of `remote(remoteURL:extraHosts:)`, or nil.
  public static func project(remoteURL: String, extraHosts: Set<String> = []) -> String? {
    remote(remoteURL: remoteURL, extraHosts: extraHosts)?.project
  }

  /// The bare hostname of a host entry, which may be a hostname, a URL, or a host with a port.
  public static func hostName(_ text: String) -> String {
    var host = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if let parsed = URL(string: host)?.host, host.contains("://") {
      host = parsed
    } else {
      host = host.split(separator: "/").first.map(String.init) ?? host
    }
    host = host.lowercased()
    if let colon = host.firstIndex(of: ":") { host = String(host[..<colon]) }
    return host
  }

  /// The host of a host entry as a merge request page names it: the hostname, plus the port unless it is 443.
  public static func hostKey(_ text: String) -> String {
    var host = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if host.contains("://"), let parsed = URL(string: host), let name = parsed.host {
      host = parsed.port.map { "\(name):\($0)" } ?? name
    } else {
      host = host.split(separator: "/").first.map(String.init) ?? host
    }
    host = host.lowercased()
    return host.hasSuffix(":443") ? String(host.dropLast(4)) : host
  }

  /// Whether `host` is a GitLab host. github.com never is, even when
  /// `extraHosts` names it.
  public static func isHost(_ host: String, extraHosts: Set<String> = []) -> Bool {
    let host = host.lowercased()
    if GitHub.githubHosts.contains(host) { return false }
    if host == "gitlab.com" || host.contains("gitlab") { return true }
    return extraHosts.contains(host)
  }

  /// Whether `id` is a merge request page that `ref(_:)` reads.
  public static func isMR(_ id: String) -> Bool { ref(id) != nil }

  /// Reads an `http` or `https` merge request page, in any case, which may
  /// end in a further path such as `/diffs`, a query, or a fragment. The
  /// project path may hold subgroups. A host is accepted from the URL, so a
  /// self-hosted page doesn't need to be listed in `gitlab.hosts`.
  public static func ref(_ text: String) -> Ref? { pageRef(text, kind: "merge_requests") }

  /// Reads an `http` or `https` issue page the same way `ref(_:)` reads a merge request, with `/-/issues/N`
  /// instead of `/-/merge_requests/N`. GitLab redirects an issue's page to `/-/work_items/N`, which names the same
  /// issue. nil for a host or a project that `Issues.url` can't write back, and for a project path with a percent
  /// escape, because `%2F` decodes to the slash of another project's path. nil for a path with `groups` before its
  /// last part, because GitLab serves group pages such as an epic's `/groups/<group>/-/work_items/N` there, and an
  /// installation under a relative URL root puts that root first. This also refuses a subgroup named `groups`.
  public static func issue(_ text: String) -> Ref? {
    guard let ref = pageRef(text, kind: "issues") ?? pageRef(text, kind: "work_items"), validHost(ref.host),
      validPath(ref.project), !ref.project.lowercased().split(separator: "/").dropLast().contains("groups"),
      let path = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))?.path(percentEncoded: true),
      path.hasPrefix("/\(ref.project)/-/")
    else { return nil }
    return ref
  }

  /// A GitLab project page under `/-/<kind>/<number>`, such as an issue or a merge request.
  private static func pageRef(_ text: String, kind: String) -> Ref? {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
      let host = url.host?.lowercased(), !host.isEmpty
    else { return nil }
    let hostAndPort = url.port.flatMap { $0 == 443 ? nil : $0 }.map { "\(host):\($0)" } ?? host
    let parts = url.path.split(separator: "/").map(String.init)
    guard let marker = parts.firstIndex(of: "-"), marker + 2 < parts.count, parts[marker + 1] == kind,
      let number = Int(parts[marker + 2]), number > 0, String(number) == parts[marker + 2]
    else { return nil }
    let project = parts[..<marker]
    guard project.count >= 2, project.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
    return Ref(host: hostAndPort, project: project.joined(separator: "/"), number: number)
  }

  /// The merge request's page, which is also the id the poller stores.
  public static func page(host: String, project: String, number: Int) -> String {
    pageURL(host: host, project: project, kind: "merge_requests", number: number)
  }

  /// The issue's page.
  public static func issuePage(host: String, project: String, number: Int) -> String {
    pageURL(host: host, project: project, kind: "issues", number: number)
  }

  /// The page that `pageRef(_:kind:)` reads back.
  private static func pageURL(host: String, project: String, kind: String, number: Int) -> String {
    "https://\(host)/\(project)/-/\(kind)/\(number)"
  }

  /// Whether `path` is a group or project path of at least `minParts` parts, such as `group/sub/name`, in the
  /// characters that GitLab allows.
  public static func validPath(_ path: String, minParts: Int = 2) -> Bool {
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    return parts.count >= minParts
      && parts.allSatisfy { part in
        !part.isEmpty && part != "." && part != ".."
          && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_.-".contains($0)) }
      }
  }

  /// Whether `host` is a hostname, with an optional port from 1 to 65535, that a page URL can hold.
  public static func validHost(_ host: String) -> Bool {
    let parts = host.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count <= 2, let name = parts.first, !name.isEmpty,
      name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-".contains($0)) })
    else { return false }
    guard parts.count == 2 else { return true }
    return parts[1].allSatisfy { $0.isASCII && $0.isNumber } && Int(parts[1]).map { (1...65535).contains($0) } == true
  }

  /// `projects/<id>` on the API, or `projects/<id>/merge_requests/<number>` when `number` is set.
  public static func apiPath(project: String, number: Int? = nil) -> String {
    var path = "projects/\(pathID(project))"
    if let number { path += "/merge_requests/\(number)" }
    return path
  }

  /// The project path as a GitLab API project id: each slash is `%2F`.
  public static func pathID(_ project: String) -> String {
    var allowed = CharacterSet.urlPathAllowed
    allowed.remove(charactersIn: "/")
    return project.addingPercentEncoding(withAllowedCharacters: allowed) ?? project
  }

  /// The merge request to keep from a list already ordered newest first. An
  /// open one wins. A merge request from another source project is a different
  /// fork's and doesn't count.
  public static func choose(_ list: [JSON], sourceProjectID: Int) -> JSON? {
    let mine = list.filter { $0["source_project_id"]?.int == sourceProjectID }
    return mine.first { $0["state"]?.string == "opened" } ?? mine.first
  }

  /// The merge request as the poller stores it. `project` is the project the
  /// lookup asked, so the stored repo matches the branch key. `approvals` is
  /// the approvals endpoint, or nil when that read failed. A nil read leaves
  /// the review decision unread, so the next poll tries again. `notes` is the
  /// notes endpoint, which gives the timed reviews that `reviews(of:)` reads.
  public static func pullRequest(
    mr: JSON, approvals: JSON?, notes: JSON? = nil, host: String, project: String, defaultBranch: String? = nil,
    mergeTrain: Bool = false
  ) -> PullRequest? {
    guard let number = mr["iid"]?.int, number > 0 else { return nil }
    let canonical = page(host: host, project: project, number: number)
    let review = review(of: approvals)
    var pr = PullRequest(
      id: canonical, number: number, url: mr["web_url"]?.string ?? canonical, repo: project,
      title: mr["title"]?.string ?? "", state: state(of: mr),
      draft: mr["draft"]?.bool == true || mr["work_in_progress"]?.bool == true,
      head: mr["source_branch"]?.string ?? "", headSha: mr["sha"]?.string ?? "",
      base: mr["target_branch"]?.string ?? "", defaultBranch: defaultBranch, mergeable: mergeable(of: mr),
      reviewDecision: review.decision, verdicts: review.verdicts, reviews: reviews(of: notes), labels: labels(of: mr),
      checks: checks(of: mr),
      mergedAt: mr["merged_at"]?.string, closedAt: mr["closed_at"]?.string,
      mergeCommit: mr["merge_commit_sha"]?.string,
      reviewDecisionRead: review.read, author: mr["author"]?["username"]?.string)
    if mergeTrain { pr.mergeTrain = true }
    if let source = mr["source_project_id"]?.int, let target = mr["target_project_id"]?.int {
      pr.crossRepo = source != target
    }
    pr.mergeStatus = mr["detailed_merge_status"]?.string
    // A reply on the diff after the merge or close is not a review that the merge request got while open.
    if let ended = pr.endedAt {
      pr.reviews.removeAll { review in review.submittedAt.flatMap(Transcript.milliseconds).map { $0 > ended } ?? true }
    }
    return pr
  }

  /// What each blocking `detailed_merge_status` waits on, for the session's reason. The keys are GitLab's documented
  /// values that block a merge until someone acts; `blocked_status` is the older name of `merge_request_blocked`.
  static let blockReasons: [String: String] = [
    "discussions_not_resolved": "unresolved discussions",
    "blocked_status": "another merge request",
    "merge_request_blocked": "another merge request",
    "requested_changes": "requested changes",
    "status_checks_must_pass": "external status checks",
    "security_policy_violations": "a security policy",
    "security_policy_pipeline_check": "security policy pipelines",
    "jira_association_missing": "a missing Jira issue",
    "locked_paths": "locked paths",
    "locked_lfs_files": "locked LFS files",
    "title_regex": "the project's title rule",
    "merge_time": "a merge time not reached yet",
    "commits_status": "a source branch with no commits",
  ]

  /// What a blocking `detailed_merge_status` waits on, or nil for any other status.
  public static func blockReason(_ status: String?) -> String? {
    status.flatMap { blockReasons[$0] }
  }

  /// Whether GitLab can merge the branch. A conflict or a needed rebase is
  /// the conflicting state the board shows. A status GitLab is still
  /// computing is unknown, so the poller reads the merge request again soon.
  /// An open discussion, requested changes, or another block is blocked, so
  /// the session needs the user instead of waiting on a check. A review or a
  /// pipeline shows through the review decision and the checks when the
  /// status itself is `mergeable`.
  public static func mergeable(of mr: JSON) -> Mergeable {
    let status = mr["detailed_merge_status"]?.string
    if blockReason(status) != nil { return .blocked }
    switch status {
    case "mergeable":
      return .mergeable
    case "conflict", "need_rebase":
      return .conflicting
    case "draft_status", "not_approved", "ci_must_pass", "ci_still_running":
      return .mergeable
    case "unchecked", "checking", "preparing", "approvals_syncing":
      return .unknown
    case nil:
      switch mr["merge_status"]?.string {
      case "can_be_merged": return .mergeable
      case "cannot_be_merged": return .conflicting
      default: return .unknown
      }
    default:
      return .unknown
    }
  }

  /// The head pipeline as a GitHub check rollup. A skipped pipeline counts as
  /// passed unless GitLab still says `ci_must_pass`, because the project does
  /// not accept skipped pipelines. A canceled one is neither a pass nor a failure.
  public static func checks(of mr: JSON) -> String? {
    let pipeline = mr["head_pipeline"]
    guard let pipeline, pipeline != .null else { return nil }
    switch pipeline["status"]?.string {
    case "success": return "SUCCESS"
    case "skipped": return mr["detailed_merge_status"]?.string == "ci_must_pass" ? "FAILURE" : "SUCCESS"
    case "failed": return "FAILURE"
    case "created", "waiting_for_resource", "preparing", "pending", "running", "scheduled":
      return "PENDING"
    case "manual":
      return "MANUAL"
    default: return nil
    }
  }

  static func state(of mr: JSON) -> PRState {
    switch mr["state"]?.string {
    case "merged": .merged
    case "closed": .closed
    default: .open
    }
  }

  static func labels(of mr: JSON) -> [String] {
    (mr["labels"]?.array ?? []).compactMap { $0["name"]?.string ?? $0.string }
  }

  /// The review decision from the approvals endpoint. No required approval
  /// and no approval leaves the decision empty and marked as read, which the
  /// board treats as no review needed. An approval that wasn't required still
  /// counts. Approvals still owed, including one approval of two, stay
  /// required: one name in `approved_by` is not enough while `approvals_left`
  /// is above zero. GitLab EE answers `approved: true` with no `approved_by`
  /// for a project with no approval rules, which is no review needed, not an
  /// approval by nobody.
  static func review(of approvals: JSON?) -> (decision: ReviewDecision?, read: Bool?, verdicts: [Review]) {
    guard let approvals, approvals != .null else { return (nil, nil, []) }
    let required = approvals["approvals_required"]?.int ?? 0
    let users = (approvals["approved_by"]?.array ?? []).compactMap { item -> Review? in
      let name = item["user"]?["username"]?.string ?? item["username"]?.string
      guard let name, !name.isEmpty else { return nil }
      return Review(author: name, state: "APPROVED")
    }
    let left: Int
    if let stated = approvals["approvals_left"]?.int {
      left = stated
    } else if approvals["approved"]?.bool == true {
      left = 0
    } else {
      left = max(0, required - users.count)
    }
    if left > 0 { return (.reviewRequired, true, users) }
    if !users.isEmpty { return (.approved, true, users) }
    return (nil, true, [])
  }

  /// The review state of each system note that GitLab writes for a review.
  /// The texts come from GitLab's `SystemNotes::MergeRequestsService`.
  static let reviewNotes = [
    "approved this merge request": "APPROVED",
    "requested changes": "CHANGES_REQUESTED",
    "left review comments": "COMMENTED",
  ]

  /// The reviews in the notes endpoint's list, oldest first, timed by each
  /// note's `created_at`. A system note of a review gives its state. A comment
  /// on the diff is a `COMMENTED` review, as a GitHub inline comment is. A
  /// comment on the conversation is not a review, as on GitHub. An unapproval
  /// is not a review either.
  public static func reviews(of notes: JSON?) -> [Review] {
    let found = (notes?.array ?? []).compactMap { note -> (at: Int64, review: Review)? in
      let state: String?
      if note["system"]?.bool == true {
        state = note["body"]?.string.flatMap { reviewNotes[$0] }
      } else {
        state = note["type"]?.string == "DiffNote" ? "COMMENTED" : nil
      }
      guard let state, let author = note["author"]?["username"]?.string, !author.isEmpty,
        let created = note["created_at"]?.string, let at = Transcript.milliseconds(created)
      else { return nil }
      return (at, Review(author: author, state: state, submittedAt: created))
    }
    // GitLab writes a submitted review's verdict and its diff comments as separate notes. The verdict names the
    // review, so a comment near a verdict by the same author joins the verdict, which takes the later time.
    var merged: [(at: Int64, review: Review)] = found.filter { $0.review.state != "COMMENTED" }
    for comment in found where comment.review.state == "COMMENTED" {
      let verdict = merged.firstIndex { other in
        other.review.author == comment.review.author && abs(other.at - comment.at) <= submissionWindowMs
      }
      guard let verdict else {
        merged.append(comment)
        continue
      }
      if comment.at > merged[verdict].at {
        merged[verdict].at = comment.at
        merged[verdict].review.submittedAt = comment.review.submittedAt
      }
    }
    return merged.sorted { $0.at < $1.at }.map(\.review)
  }

  /// How far apart in time the notes of one submitted review can be.
  static let submissionWindowMs: Int64 = 60_000
}
