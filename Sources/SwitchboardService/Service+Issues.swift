import Foundation
import SwitchboardCore

/// The Issues view: open issues from the configured sources, which the GitHub poller caches in issues.json.
extension Service {
  /// The requests that change only sbd's state. They run on the state queue.
  func issuesRequest(_ op: String, _ args: JSON) throws -> JSON {
    switch op {
    case "issues":
      return try JSON(encoding: issueList())
    case "issues-source-add":
      // `sources` adds several in one write. A refusal of any one adds none of them. A host on the request itself
      // refuses them all.
      let refusal = APIError("sbd can't add a GitLab source yet")
      guard try Self.issueHost(args) == nil else { throw refusal }
      let sources = try (args["sources"]?.array ?? [args]).map {
        guard try Self.issueHost($0) == nil else { throw refusal }
        return try IssueSource.parse(
          $0["source"]?.string ?? "", label: $0["label"]?.string, person: $0["person"]?.string)
      }
      try updateIssueSettings { settings in
        for source in sources {
          guard !settings.sources.contains(where: { $0.key == source.key }) else {
            throw APIError("\(source.key) is already a source")
          }
          settings.sources.append(source)
        }
      }
      return try JSON(encoding: issueSettings.sources)
    case "issues-source-rm":
      let source = try issueSource(args)
      try updateIssueSettings { $0.sources.removeAll { $0 == source } }
      issueCache.remove(source: source.key)
      // With no sources, no poll runs to replace the last poll's error.
      if issueSettings.sources.isEmpty {
        issueCache.error = nil
        issueCache.pausedUntil = nil
      }
      saveIssueCache()
      return try JSON(encoding: issueSettings.sources)
    case "issues-settings":
      try updateIssueSettings { settings in
        if let labels = args["labels"]?.array { settings.team.labels = labels.compactMap(\.string) }
        if let people = args["people"]?.array { settings.team.people = people.compactMap(\.string) }
        if let backlog = args["backlog"]?.array {
          settings.team.backlog = IssueTeam.backlogLabels(backlog.compactMap(\.string))
        }
        if let preset = args["defaultPreset"]?.string {
          _ = try IssuePreset.named(preset, in: settings.allPresets)
          settings.defaultPreset = preset
        }
      }
      return try JSON(encoding: issueList())
    case "issues-dismiss":
      let issue = try cachedIssue(args["issue"]?.string ?? "")
      dismissIssue(issue)
      return try JSON(encoding: issueList())
    default:
      throw APIError("unknown request \(op)")
    }
  }

  /// The requests that wait on GitHub, gh, or git. They run off the state queue.
  func issueWorkRequest(_ op: String, _ args: JSON) throws -> JSON {
    switch op {
    case "issues-refresh":
      refreshIssues(olderThan: Self.maxAgeMs(args))
      return try queue.sync { try JSON(encoding: issueList()) }
    case "issues-start":
      return try JSON(encoding: startIssue(args))
    case "issues-clone":
      return ["path": .string(try cloneRepository(args["repo"]?.string ?? ""))]
    default:
      throw APIError("unknown request \(op)")
    }
  }

  /// Polls the sources unless the last poll is younger than `age` ms. It runs off the state queue.
  func refreshIssues(olderThan age: Int64) {
    // The Issues view asks for a refresh as it opens. Presets edited in config.json then show without a restart.
    reloadIssueSettings()
    // A refresh waits for a running poll, so its caller then reads that poll's issues.
    if GitHub.elapsed(since: queue.sync(execute: { issueCache.polledAt }), age, now: nowMs()) {
      github?.refreshIssues(olderThan: age)
    }
  }

  /// "Not mine": hides the issue until it changes on GitHub. It runs on the state queue.
  func dismissIssue(_ issue: InboxIssue) {
    issueCache.dismissed[issue.id] = issue.updatedAt
    saveIssueCache()
  }

  /// The cached issues with their buckets. It runs on the state queue.
  func issueList() -> IssueList {
    let inbox = issueCache.inbox(team: issueSettings.team)
    let issues = inbox.list(
      issueCache.issues, sessions: summaries(), marks: issueCache.marks, dismissed: issueCache.dismissed)
    return IssueList(
      viewer: issueCache.viewer, gitlabViewers: issueCache.gitlabViewers, issues: issues,
      sources: issueSettings.sources, team: issueSettings.team,
      presets: issueSettings.allPresets, defaultPreset: issueSettings.defaultPreset,
      branchPrefix: config.branchPrefix, polledAt: issueCache.polledAt,
      error: issueCache.error, sourceErrors: issueCache.sourceErrors,
      pausedUntil: issueCache.pausedUntil.flatMap { $0 > nowMs() ? $0 : nil })
  }

  /// Stores an "addressed by merged #N" mark for each of the removed session's issues that is still open, when its
  /// PR merged. `forgetSession` calls it on the state queue.
  func markAddressedIssues(_ removed: SessionSummary) {
    let marks = IssueMark.marks(removing: removed, open: issueCache.issues)
    guard !marks.isEmpty else { return }
    issueCache.marks += marks.filter { mark in !issueCache.marks.contains { $0.id == mark.id } }
    saveIssueCache()
  }

  /// Folds in a poll of the sources and saves the cache. The poller calls it on the state queue.
  func applyIssuePoll(_ poll: IssuePoll) {
    var cache = issueCache
    cache.apply(poll, sources: Set(issueSettings.sources.map(\.key)))
    guard cache != issueCache else { return }
    issueCache = cache
    saveIssueCache()
  }

  func loadIssueCache() {
    guard let text = try? String(contentsOfFile: home.issues, encoding: .utf8) else { return }
    logFailure("ignoring \(home.issues)") { issueCache = try JSONCoding.decode(IssueCache.self, from: text) }
  }

  func saveIssueCache() {
    logFailure("can't save \(home.issues)") {
      try (JSONCoding.encode(issueCache) + "\n").write(toFile: home.issues, atomically: true, encoding: .utf8)
    }
  }

  /// The source that `args` names on its forge: by its name and filters when it has a label or a person, else by a
  /// name that only one source on that forge has. A request without a `host` names a GitHub source.
  private func issueSource(_ args: JSON) throws -> IssueSource {
    let name = args["source"]?.string ?? ""
    let label = args["label"]?.string
    let person = args["person"]?.string
    let host = try Self.issueHost(args)
    let onForge = { (source: IssueSource) in source.host.map(GitLab.hostKey) == host.map(GitLab.hostKey) }
    if label != nil || person != nil {
      // A key starts with a GitLab source's host, which a request without a host can put in its name.
      let key = IssueSource(name: name, label: label, person: person, host: host).key
      guard let source = issueSettings.sources.first(where: { $0.key == key && onForge($0) }) else {
        throw APIError("no source \(key)")
      }
      return source
    }
    let named = issueSettings.sources.filter { $0.name.lowercased() == name.lowercased() && onForge($0) }
    guard named.count == 1 else {
      throw APIError(
        named.isEmpty ? "no source \(name)" : "\(name) names \(named.count) sources. Pass --label or --person")
    }
    return named[0]
  }

  /// The GitLab host that a source request names, or nil when `host` is missing or null. It refuses a host that
  /// `GitLab.validHost` rejects, because `GitLab.hostKey` could read it as another, valid host.
  private static func issueHost(_ args: JSON) throws -> String? {
    guard let value = args["host"], value != .null else { return nil }
    guard let host = value.string, GitLab.validHost(host) else {
      throw APIError("can't read \(value) as a GitLab host")
    }
    return host
  }

  /// Changes config.json's `issues` with one read and one write, then keeps the result as `issueSettings`. It starts
  /// from the file, so edits made there by hand, such as new presets, come along.
  private func updateIssueSettings(_ change: (inout IssueSettings) throws -> Void) throws {
    var updated = IssueSettings()
    try updateSettings { settings in
      updated = try settings["issues"].map { try JSONCoding.convert($0, to: IssueSettings.self) } ?? IssueSettings()
      try change(&updated)
      settings["issues"] = try JSON(encoding: updated)
    }
    issueSettings = updated
  }

  /// Reads config.json's `issues` into `issueSettings`. A file that doesn't read keeps the current settings. It runs
  /// off the state queue.
  private func reloadIssueSettings() {
    guard let text = try? String(contentsOfFile: home.config, encoding: .utf8), let object = JSON.parse(text)?.object,
      let settings = try? object["issues"].map({ try JSONCoding.convert($0, to: IssueSettings.self) })
        ?? IssueSettings()
    else { return }
    queue.sync { issueSettings = settings }
  }

  /// The cached issue that `text` names as owner/name#N or an issue URL.
  private func cachedIssue(_ text: String) throws -> InboxIssue {
    let ref = try IssueRef.parse(text)
    guard let repo = ref.repo else { throw APIError("name the issue as owner/name#N or by its URL") }
    guard let issue = issueCache.issues.first(where: { $0.id == InboxIssue.id(repo, ref.number, host: ref.host) })
    else {
      throw APIError("\(text) isn't among the open issues from the sources. sb poll --all reads them")
    }
    return issue
  }

  /// Starts a session on the cached issue that `args` names.
  private func startIssue(_ args: JSON) throws -> SessionSummary {
    let (issue, presets, startPreset) = try queue.sync {
      (try cachedIssue(args["issue"]?.string ?? ""), issueSettings.allPresets, issueSettings.startPreset)
    }
    let preset = try args["preset"]?.string.map { try IssuePreset.named($0, in: presets) } ?? startPreset
    return try startIssue(issue, preset: preset, group: args["group"]?.string, on: StartTarget(args))
  }

  /// Starts a session on the issue: a worktree on `<branchPrefix><number>-<slug>` in the repository's checkout, the
  /// session's issue set to the issue, and the preset's prompt as its first message. An issue that the viewer or a
  /// teammate didn't write starts its session in manual mode. It runs off the state queue.
  func startIssue(
    _ issue: InboxIssue, preset: IssuePreset, group: String?, on target: StartTarget
  ) throws -> SessionSummary {
    let trusted = queue.sync { trustsIssue(issue) }
    return try startIssueSession(
      issue, prompt: preset.prompt(for: issue), from: "the preset \(preset.name)", group: group, on: target,
      manualMode: !trusted)
  }

  /// Whether the viewer or a teammate wrote the issue. It runs on the state queue.
  func trustsIssue(_ issue: InboxIssue) -> Bool { issueCache.inbox(team: issueSettings.team).trusts(issue) }

  /// Makes a session on `issue`: a worktree on `<branchPrefix><number>-<slug>` in the target's checkout, with
  /// `prompt` as its first message and the session's issue set to the issue. `blamed` names what made the prompt, for
  /// the error of a prompt that is too long. It runs off the state queue.
  func startIssueSession(
    _ issue: InboxIssue, prompt: String, from blamed: String, group: String?, on target: StartTarget, manualMode: Bool
  ) throws -> SessionSummary {
    guard issue.host == nil else { throw APIError(Issues.gitlabStartRefusal) }
    return try itemSlots.hold("issue\n\n\(issue.id)", busy: "a start of this issue is already in flight") {
      // The check for a free branch reads one machine, so it misses a session on another one.
      let (worker, unread) = queue.sync {
        let sessions = summaries().filter { target.host != nil || $0.host != nil }
        let unread = IssueInbox.unreadWorkers(of: issue, sessions) { s in
          entries[s.id].map { repositoryKnown($0.session, checkout: s.checkout) } ?? false
        }
        return (IssueInbox.workers(sessions)[issue.id].map(mention), unread.first.map(mention))
      }
      if let worker {
        throw APIError(
          "\(worker) already works on this issue. Remove the session and its branch to start the issue again")
      }
      if let unread {
        throw APIError(
          "\(unread) names issue #\(issue.number) without a repository, and sbd hasn't read the repository of its folder, so sbd can't tell whether it works on this issue. Start the issue again in a moment. If sbd still refuses, remove the session"
        )
      }
      return try makeIssueSession(
        issue, prompt: prompt, from: blamed, group: group, on: target, manualMode: manualMode)
    }
  }

  /// The caller holds the issue's slot.
  private func makeIssueSession(
    _ issue: InboxIssue, prompt: String, from blamed: String, group: String?, on target: StartTarget, manualMode: Bool
  ) throws -> SessionSummary {
    try refuseLongPrompt(prompt, from: blamed, noun: "issue", on: target)
    var request = NewSession(
      path: "", branch: issue.branch(prefix: config.branchPrefix), name: issueSessionName(issue), worktree: true,
      prompt: prompt, group: group, manualMode: manualMode ? true : nil, issue: issue.issueRef)
    var use: SiteKey?
    defer { endSiteUse(use) }
    try place(&request, on: target, of: issue.repo, noun: "issue", use: &use)
    var id: String?
    let made: (session: SessionSummary, unanswered: HostUnread?)
    do {
      made = try newItemSession(request) { id = $0.id }
    } catch {
      let left = queue.sync { id.flatMap { entries[$0] == nil ? nil : mention($0) } }
      guard let left else { throw error }
      throw failedStartError(
        of: left, noun: "issue", error, undo: "Remove the session and its branch to start the issue again")
    }
    if let unanswered = made.unanswered {
      throw unansweredStartError(
        of: made.session, noun: "issue", unanswered, keeps: nil,
        undo: "remove the session and its branch to start the issue again")
    }
    return made.session
  }

  /// The checkout that a new worktree on `branch` starts from: `path` when it has a remote on github.com for
  /// `repository`, else the repository's checkout. Without a repository, `path` only has to be in a git checkout,
  /// and a missing `path` fails. It refuses a branch or worktree folder that exists. It runs off the state queue.
  func worktreeCheckout(of repository: String?, path: String?, branch: String) throws -> String {
    let repo: String
    if let path {
      repo = (path.expandingTilde as NSString).standardizingPath
      if let repository {
        guard hasRemote(repo, for: repository, at: mac) else {
          throw APIError("\(repo) has no remote on github.com for \(repository)")
        }
      } else {
        _ = try mainCheckout(of: repo)
      }
    } else if let repository {
      repo = try checkout(of: repository, hint: "Clone it or choose its folder")
    } else {
      throw APIError("no repository names the checkout, so choose its folder")
    }
    guard try !branchOrFolderTaken(repo, branch, at: mac) else {
      throw APIError("branch \(branch) or its worktree exists in \(repo)")
    }
    return repo
  }

  /// A slug of the title, or `issue-<N>` for a title with no ASCII letters or digits.
  private func issueSessionName(_ issue: InboxIssue) -> String {
    let slug = Followup.slug(issue.title, max: 30)
    return slug.isEmpty ? "issue-\(issue.number)" : slug
  }

  /// Clones `owner/name` with gh into the first folder of `repoRoots`, and returns the checkout's path.
  private func cloneRepository(_ repo: String) throws -> String {
    guard Issues.validRepo(repo) else { throw APIError("can't read \"\(repo)\" as owner/name") }
    guard let root = config.repoRoots.first else { throw APIError("repoRoots in \(home.config) lists no folder") }
    let path = ("\(root)/\(repo)".expandingTilde as NSString).standardizingPath
    guard !FileManager.default.fileExists(atPath: path) else { throw APIError("\(path) exists") }
    // A clone of a large repository takes minutes. `sb issues start` waits as long.
    _ = try runGh(["repo", "clone", repo, path], timeout: 300)
    return path
  }
}
