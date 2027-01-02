import Foundation
import SwitchboardCore

extension Service {
  /// Refuses to launch claude or open terminals for a session with no
  /// folder, which is a follow-up that hasn't started or a docket row.
  func refuseNotStarted(_ session: Session) throws {
    guard session.cwd.isEmpty else { return }
    if let docket = session.docket {
      throw APIError("\(session.id) is a docket review of \(docket.pullRequest). It has no terminal. Open it in docket")
    }
    throw APIError("\(session.id) is a follow-up that hasn't started. Start it with: sb followup start \(session.id)")
  }

  // MARK: Adding

  /// `exactParent` says that `parent` is an id from `parentOfNew`. This then throws when that session is gone, and never
  /// takes another one that the id also finds.
  func addFollowup(_ args: JSON, exactParent: Bool = false) throws -> SessionSummary {
    guard let prompt = args["prompt"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty else {
      throw APIError("a follow-up needs a prompt")
    }
    var repository = args["repository"]?.string
    var sourceBranch: String?
    if let repository, !Followup.isRepository(repository) {
      throw APIError("\(repository) isn't a repository. Use owner/name")
    }
    if repository == nil, let cwd = args["cwd"]?.string {
      // The folder is the one that the session that adds the follow-up runs in.
      let parent: (any SessionSite)? = queue.sync {
        args["parent"]?.string.flatMap { try? lookup(["session": .string($0)]) }.flatMap { try? site(of: $0) }
      }
      (repository, sourceBranch) = gitContext(cwd, at: parent ?? mac)
    }
    let now = nowMs()
    let trigger = try makeTrigger(on: args["on"]?.string, after: args["after"]?.string, repository, now: now)
    var followup = Followup(
      prompt: prompt, repository: repository, sourceBranch: sourceBranch,
      link: args["link"]?.string ?? Followup.firstLink(prompt), trigger: trigger)
    let author = Self.promptAuthor(args)
    if author.by == .claude { (followup.by, followup.from) = (.claude, author.from) }
    return try queue.sync {
      if exactParent, let parent = args["parent"]?.string, entries[parent] == nil {
        throw APIError("no session \(parent)")
      }
      return try insertFollowup(
        followup, title: args["title"]?.string, branch: args["branch"]?.string, model: args["model"]?.string,
        parent: args["parent"]?.string, group: args["group"]?.string, account: args["account"]?.string,
        autoMode: args["autoMode"]?.bool, planMode: args["planMode"]?.bool, manualMode: args["manualMode"]?.bool)
    }
  }

  /// Saves a new follow-up. `parent`, `group`, and `account` are references
  /// that sbd resolves. It runs on the state queue.
  func insertFollowup(
    _ followup: Followup, title: String? = nil, branch: String? = nil, model: String? = nil, parent ref: String? = nil,
    group: String? = nil, account: String? = nil, autoMode: Bool? = nil, planMode: Bool? = nil,
    manualMode: Bool? = nil
  ) throws -> SessionSummary {
    let parent = try ref.map { try lookup(["session": .string($0)]) }
    var session = Session(
      id: newSessionID(), name: title ?? Followup.title(followup.prompt), cwd: "",
      branch: branch.flatMap { $0.isEmpty ? nil : $0 }, claudeSessionId: UUID().uuidString.lowercased(),
      model: model, created: nowMs())
    try refuseReservedName(session.name)
    session.parent = parent
    session.group = try groupOfNew(group, parent: parent)
    // Without a group account, a named account, or a parent, the follow-up
    // takes the active account when it starts.
    let account = try accountForNew(named: account, parent: parent, for: session)
    session.claudeConfigDir = account?.folder
    session.followup = followup
    session.setStartModes(auto: autoMode, plan: planMode, manual: manualMode, defaultAuto: defaultAutoMode)
    if case .codex = account { try makeCodex(&session, model: model) }
    try save(session)
    return summary(session.id)
  }

  private func save(_ session: Session) throws {
    try addEntry(session)
    record(session.id, "followup", try JSON(encoding: session.followup))
  }

  /// The repository and branch of a folder: the `owner/name` of its
  /// `upstream` remote, else its `origin` remote, on github.com.
  private func gitContext(_ cwd: String, at site: any SessionSite) -> (String?, String?) {
    guard let repository = githubRepository(cwd, at: site) else { return (nil, nil) }
    let branch = try? gitOutput(cwd, ["branch", "--show-current"], at: site)
    return (repository, branch?.isEmpty == false ? branch : nil)
  }

  /// The `owner/name` of the folder's `upstream` remote, else its `origin` remote, on github.com.
  func githubRepository(_ cwd: String, at site: any SessionSite) -> String? {
    ["upstream", "origin"].lazy.compactMap({ try? self.gitOutput(cwd, ["remote", "get-url", $0], at: site) })
      .compactMap(Followup.repository(remote:)).first
  }

  private func makeTrigger(on: String?, after: String?, _ repository: String?, now: Int64) throws
    -> Followup.Trigger
  {
    switch (on, after) {
    case (nil, nil):
      return .manual
    case (let on?, nil):
      guard let at = Wait.parseTime(on, now: now) else { throw APIError("can't read the time \(on)") }
      guard at > now else { throw APIError("\(on) has passed") }
      return .date(at)
    case (nil, let after?):
      guard var pr = Wait.PullRequest(parsing: after), let named = pr.repository ?? repository else {
        throw APIError("can't read the PR \(after). Use owner/name#12, a PR URL, or #12 with a repository")
      }
      pr.repository = named
      return .merge(pr)
    case (_?, _?):
      throw APIError("a follow-up takes --on or --after, not both")
    }
  }

  // MARK: Starting

  /// Makes the follow-up's worktree and launches claude there with its
  /// prompt. git and the wait for shared MCP servers run off the state queue.
  /// The session keeps its id. Until claude launches, `starting` holds the id,
  /// so `rm`, `followup rm`, another start, and the trigger leave the
  /// follow-up alone.
  func startFollowup(_ args: JSON) throws -> SessionSummary {
    let (session, account): (Session, String) = try queue.sync {
      let id = try lookup(args)
      let s = entries[id]!.session
      guard s.waitsToStart else { throw APIError("\(mention(id)) isn't a follow-up that waits to start") }
      let account = followupAccount(s)
      // The agent that the follow-up stored wins over the kind of its account folder now.
      if s.agent == .codex {
        if let refusal = codexAccountRefusal(s, folder: account) { throw APIError(refusal) }
      } else if let name = codexName(account) {
        throw APIError(Self.codexRefusal(name))
      }
      guard starting.insert(id).inserted else { throw APIError("\(mention(id)) is starting") }
      return (s, account)
    }
    defer { _ = queue.sync { starting.remove(session.id) } }
    return try start(session, account: account, args)
  }

  /// Starts the follow-up under `account`, which `startFollowup` checked.
  private func start(_ session: Session, account: String, _ args: JSON) throws -> SessionSummary {
    let repo =
      try args["path"]?.string.map { ($0.expandingTilde as NSString).standardizingPath }
      ?? checkout(of: session.followup?.repository)
    let codexProject = session.agent == .codex ? (try? mainCheckout(of: repo)) ?? realFolder(repo) : nil
    if let codexProject, let refusal = codexConfigRefusal(folder: account, project: codexProject, cwd: nil) {
      throw APIError(refusal)
    }
    let named = [args["branch"]?.string, session.branch].compactMap { $0 }.first { !$0.isEmpty }
    let branch = named ?? config.branchPrefix + Followup.slug(session.name)
    var base = args["base"]?.string
    if named == nil {
      guard branch != config.branchPrefix else {
        throw APIError("can't make a branch name from \"\(session.name)\". Pass --branch")
      }
      guard try !branchExists(repo, branch, at: mac) else {
        throw APIError("branch \(branch) exists in \(repo). Pass --branch to use it or to name another")
      }
      if base == nil, let remote = try remoteHolding(branch, of: repo, at: mac) {
        throw APIError("branch \(branch) exists on \(remote) of \(repo). Pass --branch to use it or to name another")
      }
      // `prepareFolder` then doesn't ask the remote again.
      base = base ?? "HEAD"
    }
    let folder = try prepareFolder(NewSession(path: repo, branch: branch, base: base), at: mac, mustBeNew: false) {
      cwd, existing in
      self.queue.sync { self.startRefusal(folder: cwd, existing: existing) }?.description
        ?? codexProject.flatMap { self.codexConfigRefusal(folder: account, project: $0, cwd: cwd) }
    }
    rememberRepo(folder.cwd, used: nowMs())
    awaitMCPServers()
    return try queue.sync {
      // A reclaim or a recreate can start in the folder while the servers start, and the removal of a Done session's
      // worktree can finish. The launch would refuse only after this saves the follow-up as started.
      try requireStartFolder(folder.cwd)
      try update(session.id) { s in
        s.cwd = folder.cwd
        s.branch = folder.branch
        s.repo = folder.repo
        s.model = startModel(of: s, requested: s.model)
        s.claudeConfigDir = account
        s.done = false
        s.followup?.started = nowMs()
        applyOpenShellSetting(to: &s)
      }
      record(session.id, "followup-started", ["cwd": .string(folder.cwd), "branch": .string(branch)])
      try launch(
        session.id, prompt: session.followup?.prompt, by: session.followup?.by ?? .you, from: session.followup?.from,
        trigger: .followup)
      queueSessionName(session.id, prompt: session.followup?.prompt, worktree: true, named: true)
      return summary(session.id)
    }
  }

  /// Removes a follow-up that hasn't started. It has no panes, folder, or
  /// worktree, so only its row and events go.
  func removeFollowup(_ args: JSON) throws -> JSON {
    let resolving = try resolveArgument(args)
    return try queue.sync {
      let id = try lookup(args)
      guard entries[id]!.session.waitsToStart else {
        throw APIError("\(mention(id)) has started. sb rm removes a session")
      }
      guard !starting.contains(id) else { throw APIError("\(mention(id)) is starting") }
      try forgetSession(id, resolving: resolving)
      try detachPlans { $0.session == id }
      return ["removed": .string(id)]
    }
  }

  /// The top folder of a local checkout of `owner/name`: the `repos`
  /// setting, else <root>/<owner>/<name> under the first root in `repoRoots`
  /// that has that folder. The checkout needs a remote on github.com for the
  /// repository, so a folder that only shares the name is refused.
  func checkout(of repository: String?, hint: String = "Pass --path") throws -> String {
    guard let repository else { throw APIError("the follow-up has no repository. \(hint)") }
    let configured = Self.configuredCheckout(repository, in: config.repos)
    let candidates = configured.map { [$0] } ?? config.repoRoots.map { "\($0)/\(repository)" }
    for path in candidates.map({ ($0.expandingTilde as NSString).standardizingPath }) {
      var isDir: ObjCBool = false
      guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { continue }
      guard hasRemote(path, for: repository, at: mac) else {
        throw APIError("\(path) has no remote on github.com for \(repository)")
      }
      return try topFolder(of: path, at: mac)
    }
    if let configured { throw APIError("repos sets \(repository) to \(configured), which isn't a folder") }
    throw APIError(
      "\(Followup.missingCheckout) \(repository) under \(config.repoRoots.joined(separator: ", ")). \(hint), or add it to repos in \(home.config)"
    )
  }

  /// Whether the folder at the site has a remote on github.com for `owner/name`.
  func hasRemote(_ path: String, for repository: String, at site: any SessionSite) -> Bool {
    (try? githubRemotes(path, at: site))?.contains(repository.lowercased()) == true
  }

  /// The `owner/name`, in lower case, of each github.com remote of the folder at the site. It is empty when git fails,
  /// as in a folder that is no checkout, and it throws when git gave no answer.
  func githubRemotes(_ path: String, at site: any SessionSite) throws -> Set<String> {
    let r = try runGit(path, ["remote", "-v"], at: site)
    guard r.status == 0 else { return [] }
    return Set(
      r.stdout.split(separator: "\n").compactMap { line in
        line.split(whereSeparator: \.isWhitespace).dropFirst().first
          .flatMap { Followup.repository(remote: String($0)) }?.lowercased()
      })
  }

  // MARK: Triggers

  /// Marks each follow-up whose date trigger has passed as ready. `tick`
  /// calls it on the state queue.
  func readyDueFollowups(now: Int64) {
    for (id, e) in entries where waitsToFire(e.session) {
      if let at = e.session.followup?.trigger.at, at <= now { markReady(id, now: now) }
    }
  }

  /// The PRs that open merge triggers wait for. github-poller adds them to
  /// its query.
  func followupPullRequests() -> [Wait.PullRequest] {
    queue.sync {
      entries.values.map(\.session).filter(waitsToFire).compactMap { $0.followup?.trigger.pr }
    }
  }

  /// Marks the follow-ups that wait for this PR to merge as ready, and returns
  /// how many it marked. github-poller calls it when it sees the merge.
  func pullRequestMerged(_ pr: Wait.PullRequest) -> Int {
    queue.sync {
      let now = nowMs()
      let ids = entries.keys.sorted().filter { id in
        guard let s = entries[id]?.session, waitsToFire(s), let waiting = s.followup?.trigger.pr else { return false }
        return waiting.same(as: pr)
      }
      for id in ids { markReady(id, now: now) }
      return ids.count
    }
  }

  private func waitsToFire(_ session: Session) -> Bool {
    session.waitsToStart && !session.done && session.followup?.ready == nil && !starting.contains(session.id)
  }

  private func markReady(_ id: String, now: Int64) {
    let marked = logFailure("can't mark \(id) ready") { try update(id) { $0.followup?.ready = now } }
    guard marked else { return }
    let trigger = entries[id]?.session.followup?.trigger
    record(id, "followup-ready", ["trigger": (try? JSON(encoding: trigger)) ?? .null])
  }

  // MARK: Importing

  /// Adds a follow-up for each open item of a Followups.md file that no
  /// earlier import read. The file stays as it is.
  func importFollowups(_ args: JSON) throws -> JSON {
    let file = args["file"]?.string ?? config.followupsFile.expandingTilde
    let text: String
    do {
      text = try String(contentsOfFile: file, encoding: .utf8)
    } catch {
      throw APIError("can't read \(file): \(error.localizedDescription)")
    }
    let now = nowMs()
    let items = Followup.openItems(text).map { item in
      (
        item, Followup.title(item.prompt),
        Followup(
          prompt: item.prompt, repository: item.repository, sourceBranch: item.sourceBranch,
          link: Followup.firstLink(item.prompt))
      )
    }
    return try queue.sync {
      var seen = try store.importedLines()
      let new = items.filter { item, _, _ in seen.insert(item.key).inserted }
      // sbd checks every line before it saves any, so a refused import saves nothing.
      for (_, title, _) in new { try refuseReservedName(title) }
      var imported: [SessionSummary] = []
      for (item, title, followup) in new {
        var session = Session(
          id: newSessionID(), name: title, cwd: "", claudeSessionId: UUID().uuidString.lowercased(),
          created: item.added ?? now)
        session.followup = followup
        session.autoMode = defaultAutoMode
        try save(session)
        try store.recordImport(item.key)
        imported.append(summary(session.id))
      }
      return [
        "file": .string(file), "imported": try JSON(encoding: imported),
        "skipped": .number(Double(items.count - imported.count)),
      ]
    }
  }
}
