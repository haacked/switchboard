import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

// The callers of a remote site's guard: the poller, the launch, the caches by path, and the refusals.

/// The path with its links resolved, or the path itself when it names nothing.
func real(_ path: String) -> String { realPath(path) ?? path }

private func sh(_ script: String, in folder: String) throws {
  let p = gitShell(script, in: folder)
  p.standardOutput = FileHandle.nullDevice
  p.standardError = FileHandle.nullDevice
  try p.run()
  p.waitUntilExit()
  guard p.terminationStatus == 0 else { throw APIError("\(script) exited with \(p.terminationStatus)") }
}

/// A repo on the branch `feature` whose origin is github.com/mac/repo.
private func makeRepo(_ path: String) throws {
  try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
  try sh(
    "git init -q -b main . && git commit -q --allow-empty -m first && git checkout -q -b feature"
      + " && git remote add origin https://github.com/mac/repo.git", in: path)
}

/// The box's git. It exits with the status in the home's `git-status` file, prints the home's `box-config` file
/// as the repo's config, and runs git otherwise. A test writes it before setup, which then finds it first.
private func installBoxGit(_ b: SiteBench) throws {
  let path = "\(b.home)/box-bin/git"
  let script = """
    #!/bin/sh
    d=\(shellQuote(b.home))
    if [ -f "$d/git-status" ]; then exit "$(cat "$d/git-status")"; fi
    case " $* " in
    *" config --get-regexp "*) if [ -f "$d/box-config" ]; then cat "$d/box-config"; exit 0; fi ;;
    esac
    exec /usr/bin/git "$@"

    """
  try Data(script.utf8).write(to: URL(fileURLWithPath: path))
  chmod(path, 0o755)
}

private func poller(_ service: Service) -> GitHubPoller {
  GitHubPoller(
    service: service, settings: service.config.github, depot: service.config.depot, trunk: service.config.trunk)
}

private func watched(
  _ id: String, cwd: String, at site: any SessionSite, configDir: String, facts: SessionFacts = SessionFacts()
) -> GitHubPoller.Watched {
  GitHubPoller.Watched(
    id: id, cwd: cwd, claudeSessionId: "u-\(id)", agent: .claude, configDir: configDir, site: site, branch: nil,
    kind: .work,
    facts: facts)
}

private func withBench(scripts: Bool = true, _ body: (SiteBench) throws -> Void) throws {
  let b = try SiteBench(scripts: scripts)
  defer { b.close() }
  try body(b)
}

// MARK: The poller

/// The poller's reads of a session on a host. It keeps what it knew unless the host answered every read.
@Suite struct RemotePollerTests {
  /// A drop of the connection needs a bench without `scripts`, whose host shell is one process.
  private func withPoller(scripts: Bool = true, _ body: (SiteBench, GitHubPoller, String) throws -> Void) throws {
    try withBench(scripts: scripts) { b in
      try installBoxGit(b)
      try b.ready()
      let repo = "\(b.home)/repo"
      try makeRepo(repo)
      try withHostService { service, _ in try body(b, poller(service), repo) }
    }
  }

  private func refresh(_ p: GitHubPoller, _ s: GitHubPoller.Watched, shared: inout GitHubPoller.Shared) {
    p.queue.sync { p.refreshLocal(s, all: false, now: nowMs(), shared: &shared) }
  }

  private func refresh(_ p: GitHubPoller, _ s: GitHubPoller.Watched) {
    var shared = GitHubPoller.Shared()
    refresh(p, s, shared: &shared)
  }

  @Test(.timeLimit(.minutes(1)))
  func theRefreshReadsTheBranchOfAFolderOnTheHost() throws {
    try withPoller { b, p, repo in
      let s = watched("s1", cwd: repo, at: b.site, configDir: "\(b.boxHome)/.claude")

      refresh(p, s)

      #expect(p.tracked["s1"]?.branch.name == "feature")
      #expect(p.tracked["s1"]?.branch.key != nil)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["a file check that its timeout ended", "git that its timeout ended"])
  func theRefreshKeepsTheLastValuesWhenAReadGotNoAnswer(shape: String) throws {
    try withPoller { b, p, repo in
      let s = watched("s1", cwd: repo, at: b.site, configDir: "\(b.boxHome)/.claude")
      refresh(p, s)
      let before = try #require(p.tracked["s1"])
      try sh("git checkout -q -b other && git remote set-url origin https://github.com/mac/moved.git", in: repo)

      if shape.hasPrefix("git") {
        // The poller runs git when the HEAD file changed.
        try b.set("git-status", "143")
      } else {
        try b.set("script-status", "143")
      }
      var shared = GitHubPoller.Shared()
      refresh(p, s, shared: &shared)

      let kept = try #require(p.tracked["s1"])
      #expect(kept.branch.name == "feature")
      #expect(kept.branch.head == before.branch.head)
      #expect(kept.branch.key == before.branch.key)
      #expect(kept.branch.gitDir == before.branch.gitDir)
      #expect(shared.configs.isEmpty && shared.projects.isEmpty, "a poll that got no answer shares nothing")

      try FileManager.default.removeItem(atPath: "\(b.home)/\(shape.hasPrefix("git") ? "git-status" : "script-status")")
      refresh(p, s)

      if shape.hasPrefix("git") {
        // A git that ran past its timeout stalls the repo, so the poller starts no git there until the stall ends.
        #expect(p.tracked["s1"]?.branch.name == "feature")
        let stalls = p.service.gitStalls.list(now: nowMs())
        #expect(stalls.count == 1)
        #expect(stalls.first?.seconds == 30, "the poll's limit, not the 120 s default of gitTimeoutSeconds")
      } else {
        #expect(p.tracked["s1"]?.branch.name == "other")
        #expect(p.tracked["s1"]?.branch.key != before.branch.key)
      }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theRefreshKeepsTheLastValuesWhenTheLinkDropped() throws {
    try withPoller(scripts: false) { b, p, repo in
      let s = watched("s1", cwd: repo, at: b.site, configDir: "\(b.boxHome)/.claude")
      refresh(p, s)
      let before = try #require(p.tracked["s1"])
      try sh("git checkout -q -b other", in: repo)

      try b.reconnect()
      refresh(p, s)

      #expect(p.tracked["s1"]?.branch.name == "feature")
      #expect(p.tracked["s1"]?.branch.head == before.branch.head)
      #expect(p.tracked["s1"]?.branch.key == before.branch.key)
    }
  }

  /// A first poll that got no answer tracks nothing, so the session keeps the PR of the event log.
  @Test(.timeLimit(.minutes(1)))
  func aFirstRefreshThatGotNoAnswerTracksNothing() throws {
    try withPoller { b, p, repo in
      try b.set("script-status", "143")

      refresh(p, watched("s1", cwd: repo, at: b.site, configDir: "\(b.boxHome)/.claude"))

      #expect(p.tracked["s1"] == nil)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theCountOfAFolderOnTheHostIsTheHostsAnswer() throws {
    try withPoller { b, p, repo in
      try Data("x".utf8).write(to: URL(fileURLWithPath: "\(repo)/new-file"))
      let s = watched("s1", cwd: repo, at: b.site, configDir: "\(b.boxHome)/.claude")
      let missing = watched("s2", cwd: "\(b.home)/missing", at: b.site, configDir: "\(b.boxHome)/.claude")

      let count = try #require(p.worktreeCount(s))
      let gone = try #require(p.worktreeCount(missing))

      #expect(count.dirty == 1 && !count.gone)
      #expect(gone.dirty == nil && gone.gone)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [137, 143])
  func theCountIsNilWhenGitsTimeoutEndedIt(status: Int) throws {
    try withPoller { b, p, repo in
      let s = watched("s1", cwd: repo, at: b.site, configDir: "\(b.boxHome)/.claude")
      try b.set("git-status", String(status))

      #expect(p.worktreeCount(s) == nil, "git gave no count, and the folder exists")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theCountIsNilWhenTheLinkDropped() throws {
    try withPoller(scripts: false) { b, p, repo in
      let s = watched("s1", cwd: "\(b.home)/missing", at: b.site, configDir: "\(b.boxHome)/.claude")

      try b.reconnect()

      #expect(p.worktreeCount(s) == nil, "a folder is not gone because the host did not answer")
    }
  }

  /// git answered that it can't count, and the folder exists: the answer is a count of nil and a folder that is not gone.
  @Test(.timeLimit(.minutes(1)))
  func gitsOwnFailureIsAnAnswer() throws {
    try withPoller { b, p, repo in
      let s = watched("s1", cwd: repo, at: b.site, configDir: "\(b.boxHome)/.claude")
      try b.set("git-status", "128")

      let count = try #require(p.worktreeCount(s))

      #expect(count.dirty == nil && !count.gone)
    }
  }
}

// MARK: One path at two sites

/// A host can hold the paths that this Mac holds. What sbd remembers about a path at one site must not answer
/// for the other.
@Suite struct RemoteSessionCacheTests {
  /// The box's git reports another origin for the same repo folder.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func onePollReadsTheGitConfigOfEachSite(macFirst: Bool) throws {
    try withBench { b in
      try installBoxGit(b)
      try b.ready()
      let repo = "\(b.home)/repo"
      try makeRepo(repo)
      try b.set(
        "box-config",
        "remote.origin.url https://github.com/box/repo.git\nbranch.feature.remote origin\n")
      try withHostService { service, _ in
        let p = poller(service)
        let onMac = watched("mac", cwd: repo, at: service.mac, configDir: "\(b.home)/account")
        let onBox = watched("box", cwd: repo, at: b.site, configDir: "\(b.home)/account")
        var shared = GitHubPoller.Shared()

        for s in macFirst ? [onMac, onBox] : [onBox, onMac] {
          p.queue.sync { p.refreshLocal(s, all: false, now: nowMs(), shared: &shared) }
        }

        let mac = try #require(p.tracked["mac"]?.branch.key)
        let box = try #require(p.tracked["box"]?.branch.key)
        #expect("\(mac)".contains("mac/repo"), "\(mac)")
        #expect("\(box)".contains("box/repo"), "\(box)")
      }
    }
  }

  /// The box lists another project folder below the same account folder.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func onePollListsTheProjectFoldersOfEachSite(macFirst: Bool) throws {
    try withBench { b in
      try b.ready()
      let account = "\(b.home)/account"
      let folder = "\(account)/projects/real"
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      for id in ["mac", "box"] { try Data("{}\n".utf8).write(to: URL(fileURLWithPath: "\(folder)/u-\(id).jsonl")) }
      try b.set("box-list", "elsewhere\0")
      try withHostService { service, _ in
        let p = poller(service)
        let cwd = "\(b.home)/work"
        let onMac = watched("mac", cwd: cwd, at: service.mac, configDir: account)
        let onBox = watched("box", cwd: cwd, at: b.site, configDir: account)
        var shared = GitHubPoller.Shared()

        for s in macFirst ? [onMac, onBox] : [onBox, onMac] {
          p.queue.sync { p.refreshLocal(s, all: false, now: nowMs(), shared: &shared) }
        }

        #expect(p.tracked["mac"]?.transcript.path == "\(folder)/u-mac.jsonl")
        #expect(p.tracked["box"] != nil)
        #expect(p.tracked["box"]?.transcript.path == nil, "the box lists no folder that holds the transcript")
      }
    }
  }

  private func localSession(_ id: String, cwd: String) -> Session {
    var s = Session(id: id, name: id, cwd: cwd, claudeSessionId: "u-\(id)", created: 5)
    s.started = true
    return s
  }

  /// `checkout` answers from what an earlier lookup stored, and looks the folder up off the queue otherwise.
  @Test(.timeLimit(.minutes(1)))
  func theCheckoutThatThisMacStoredDoesNotAnswerForTheSameFolderOnAHost() throws {
    try withHostService { service, home in
      let local = localSession("mac", cwd: "\(home.path)/repo")
      let remote = remoteSession("box", cwd: local.cwd)
      service.queue.sync {
        service.checkouts[SitePath(local.cwd, at: service.mac)] = ("/main/checkout", nowMs(), false)

        #expect(service.checkout(local) == "/main/checkout")
        #expect(service.checkout(remote) == nil)
        #expect(service.checkoutLookups == [SitePath(remote.cwd, at: service.site(for: remote))])
      }
    }
  }

  /// A lookup that found no checkout is not repeated for a minute.
  @Test(.timeLimit(.minutes(1)))
  func aFailedLookupOnAHostDoesNotAnswerForTheSameFolderOnThisMac() throws {
    try withHostService { service, home in
      let local = localSession("mac", cwd: "\(home.path)/repo")
      let remote = remoteSession("box", cwd: local.cwd)
      service.queue.sync {
        service.checkouts[SitePath(remote.cwd, at: service.site(for: remote))] = (nil, nowMs(), false)

        #expect(service.checkout(remote) == nil)
        #expect(service.checkoutLookups.isEmpty, "the host's folder was read less than a minute ago")
        #expect(service.checkout(local) == nil)
        #expect(service.checkoutLookups == [SitePath(local.cwd, at: service.mac)])
      }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aSessionSharesItsFolderOnlyWithASessionAtItsSite() throws {
    try withHostService { service, _ in
      service.queue.sync {
        service.entries["mac"] = Service.Entry(session: localSession("mac", cwd: "/srv/repo"))
        service.entries["box"] = Service.Entry(session: remoteSession("box"))

        #expect(service.sharedSession(service.entries["mac"]!.session) == nil)
        #expect(service.sharedSession(service.entries["box"]!.session) == nil)

        service.entries["box2"] = Service.Entry(session: remoteSession("box2"))
        service.entries["mac2"] = Service.Entry(session: localSession("mac2", cwd: "/srv/repo"))

        #expect(service.sharedSession(service.entries["box"]!.session) == "box2")
        #expect(service.sharedSession(service.entries["mac"]!.session) == "mac2")
      }
    }
  }

  /// A follow-up of a host session runs on this Mac. The host's account would give its claude no login.
  @Test(.timeLimit(.minutes(1)))
  func aNewSessionOnThisMacDoesNotTakeTheAccountOfAParentOnAHost() throws {
    try withHostService { service, _ in
      let account = try service.queue.sync {
        service.entries["box"] = Service.Entry(session: remoteSession("box"))
        return try service.accountForNew(named: nil, parent: "box", for: localSession("child", cwd: "/srv/repo"))
      }

      #expect(account == nil)
    }
  }
}

// MARK: The GitHub reads of a host's session

/// A GitHub GraphQL API that the poller's transport calls. A lookup finds the PR of `prs` in the looked-up repo, with
/// the same number when the lookup names one, and a read by node id returns it. It records each lookup and each node
/// id that a request named.
private final class FakeGraphQL: @unchecked Sendable {
  struct PR {
    var id: String
    var repo: String
    var number: Int
    var state = "OPEN"
    var body = ""
    var merge: String?
  }

  private let lock = NSLock()
  private var looked: [String] = []
  private var named: [String] = []
  private var paths: [String] = []
  let prs: [PR]

  init(_ prs: [PR]) { self.prs = prs }

  /// Each lookup, as `owner/name#number` or `owner/name:branch`, lowercased.
  var lookups: [String] { lock.withLock { looked } }

  /// The path of each request.
  var requested: [String] { lock.withLock { paths } }

  /// Whether a lookup named `repo`, or a read by node id named one of its PRs.
  func asked(_ repo: String) -> Bool {
    let ids = Set(prs.filter { $0.repo == repo }.map(\.id))
    return lock.withLock {
      looked.contains { $0.hasPrefix("\(repo)#") || $0.hasPrefix("\(repo):") } || named.contains(where: ids.contains)
    }
  }

  func answer(_ request: URLRequest) -> (Int, [String: String], Data) {
    lock.withLock { paths.append(request.url?.path ?? "") }
    let variables = JSON.parse(String(decoding: request.httpBody ?? Data(), as: UTF8.self))?["variables"]
    var data: [String: JSON] = ["rateLimit": ["cost": 1]]
    if let ids = variables?["ids"]?.array?.compactMap(\.string) {
      lock.withLock { named += ids }
      data["nodes"] = .array(ids.map { id in prs.first { $0.id == id }.map(node) ?? .null })
    }
    var i = 0
    while let owner = variables?["o\(i)"]?.string, let name = variables?["n\(i)"]?.string {
      let repo = "\(owner)/\(name)".lowercased()
      let number = variables?["k\(i)"]?.int
      lock.withLock {
        looked.append(number.map { "\(repo)#\($0)" } ?? "\(repo):\(variables?["b\(i)"]?.string ?? "")")
      }
      let found = prs.first { $0.repo == repo && (number ?? $0.number) == $0.number }
      data["q\(i)"] = [
        "pullRequests": [
          "nodes": .array(
            found.map {
              [["id": .string($0.id), "state": .string($0.state), "headRepositoryOwner": ["login": .string(owner)]]]
            }
              ?? [])
        ],
        "pullRequest": found.map { ["id": .string($0.id)] } ?? .null,
      ]
      i += 1
    }
    return (200, [:], Data(JSON.object(["data": .object(data)]).text.utf8))
  }

  private func node(_ pr: PR) -> JSON {
    [
      "id": .string(pr.id), "number": .number(Double(pr.number)), "state": .string(pr.state), "headRefName": "feature",
      "baseRefName": "main", "body": .string(pr.body), "mergeCommit": pr.merge.map { ["oid": .string($0)] } ?? .null,
      "repository": ["nameWithOwner": .string(pr.repo), "defaultBranchRef": ["name": "main"]],
    ]
  }
}

/// The PR in the repo that mini's `repos` don't list.
private let vaultPR = FakeGraphQL.PR(id: "PR_4242", repo: "secret/vault", number: 4242)
/// The PR in the repo that mini's `repos` list.
private let listedPR = FakeGraphQL.PR(id: "PR_77", repo: "secret/listed", number: 77)

/// This Mac's GitHub login reads a repo for a session on a host only when the host's `repos` list it. A test polls
/// the host's session and checks that no request named `secret/vault`. Most then add a session on this Mac in the
/// same repo and check that the next poll reads it.
@Suite struct HostGitHubReadTests {
  /// A ready service whose mini lists `Secret/Listed`, and a poller whose GitHub is `github`. gh is echo, so the
  /// token is "auth token".
  private func withPoller(
    _ github: FakeGraphQL, _ body: (Service, GitHubPoller, BoxFacts) throws -> Void
  ) throws {
    let config: [String: JSON] = [
      "claude": "/usr/bin/true", "tmux": "/usr/bin/true", "github": ["gh": "/bin/echo", "pollSeconds": 0],
      "depot": ["enabled": false],
    ]
    try withReadyService(host: ["repos": ["Secret/Listed": "~/listed"]], config: config) { _, service, facts in
      let p = poller(service)
      p.client.transport = github.answer
      try body(service, p, facts)
    }
  }

  /// A git repo on the branch `feature` whose origin is `origin`.
  private func makeCheckout(_ path: String, origin: String) throws {
    try makeRepo(path)
    try sh("git remote set-url origin \(shellQuote(origin))", in: path)
  }

  private func add(_ service: Service, _ id: String, host: String?, cwd: String, waits: [Wait]? = nil) {
    var s = remoteSession(id, cwd: cwd, host: host)
    s.waits = waits
    // A session on this Mac would otherwise search ~/.claude for its transcript.
    if host == nil { s.claudeConfigDir = "\(cwd)/claude" }
    service.queue.sync { service.entries[id] = Service.Entry(session: s) }
  }

  private func prEvents(_ service: Service, _ id: String) throws -> [Event] {
    try service.queue.sync { try service.store.events() }.filter { $0.session == id && $0.kind == "pr" }
  }

  private func poll(_ p: GitHubPoller) {
    let result = p.poll(all: true)
    #expect(result["error"] == nil, "\(result)")
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      "https://github.com/secret/vault.git", "https://github.com/Secret/Vault.git", "git@github.com:secret/vault.git",
    ])
  func theOriginRemoteOfAnUnlistedRepoIsNotRead(origin: String) throws {
    let github = FakeGraphQL([vaultPR, listedPR])
    try withPoller(github) { service, p, facts in
      try makeCheckout("\(facts.home)/vault", origin: origin)
      try makeCheckout("\(facts.home)/listed", origin: "https://github.com/secret/listed.git")
      add(service, "m1", host: "mini", cwd: "\(facts.home)/vault")
      add(service, "m2", host: "mini", cwd: "\(facts.home)/listed")

      poll(p)

      #expect(p.queue.sync { p.tracked["m1"]?.branch.key?.repo.lowercased() } == "secret/vault")
      #expect(!github.asked("secret/vault"), "\(github.lookups)")
      #expect(github.asked("secret/listed"), "the host's listed repo is read")
      #expect(try prEvents(service, "m1").isEmpty)
      #expect(try prEvents(service, "m2").count == 1)

      let mac = try makeShortTempFolder()
      defer { try? FileManager.default.removeItem(atPath: mac) }
      try makeCheckout(mac, origin: origin)
      add(service, "l1", host: nil, cwd: mac)
      poll(p)

      #expect(github.asked("secret/vault"), "a session on this Mac reads any repo")
      #expect(try prEvents(service, "l1").count == 1)
      #expect(try prEvents(service, "m1").isEmpty, "the Mac's lookup of the same branch never reaches m1")
      #expect(p.queue.sync { p.tracked["m1"]?.prId } == nil)
    }
  }

  /// gh, and so the poller, takes the PR's repo from an `upstream` remote, or from a remote that `gh repo
  /// set-default` marked, before origin.
  @Test(.timeLimit(.minutes(1)), arguments: ["upstream", "gh-resolved"])
  func aTrackingRemoteInAnUnlistedRepoIsNotRead(shape: String) throws {
    let github = FakeGraphQL([vaultPR, listedPR])
    try withPoller(github) { service, p, facts in
      let repo = "\(facts.home)/repo"
      try makeCheckout(repo, origin: "https://github.com/secret/listed.git")
      if shape == "upstream" {
        try sh("git remote add upstream https://github.com/secret/vault.git", in: repo)
      } else {
        try sh(
          "git remote add base https://github.com/secret/vault.git && git config remote.base.gh-resolved base",
          in: repo)
      }
      add(service, "m1", host: "mini", cwd: repo)

      poll(p)

      #expect(p.queue.sync { p.tracked["m1"]?.branch.key?.repo } == "secret/vault")
      #expect(!github.asked("secret/vault"), "\(github.lookups)")
      #expect(try prEvents(service, "m1").isEmpty)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aTranscriptLinkToAnUnlistedRepoIsNotRead() throws {
    let github = FakeGraphQL([vaultPR, listedPR])
    let link = Data((#"{"type":"pr-link","prRepository":"secret/vault","prNumber":4242}"# + "\n").utf8)
    try withPoller(github) { service, p, facts in
      let folder = "\(facts.home)/.claude/projects/elsewhere"
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      try link.write(to: URL(fileURLWithPath: "\(folder)/u-m1.jsonl"))
      try FileManager.default.createDirectory(atPath: "\(facts.home)/work", withIntermediateDirectories: true)
      add(service, "m1", host: "mini", cwd: "\(facts.home)/work")

      poll(p)

      #expect(p.queue.sync { p.tracked["m1"]?.transcript.link } != nil, "the poll read the transcript")
      #expect(!github.asked("secret/vault"), "\(github.lookups)")
      #expect(try prEvents(service, "m1").isEmpty)

      let mac = try makeShortTempFolder()
      defer { try? FileManager.default.removeItem(atPath: mac) }
      try FileManager.default.createDirectory(atPath: "\(mac)/claude/projects/x", withIntermediateDirectories: true)
      try link.write(to: URL(fileURLWithPath: "\(mac)/claude/projects/x/u-l1.jsonl"))
      add(service, "l1", host: nil, cwd: mac)
      poll(p)

      #expect(github.asked("secret/vault"), "a session on this Mac reads any repo")
      #expect(try prEvents(service, "l1").count == 1)
      #expect(try prEvents(service, "m1").isEmpty)
    }
  }

  /// The box writes the body of its listed PR, so a `Depends on` line there can name a PR in an unlisted repo. The
  /// session also holds a stored edge to that PR, as an older sbd or a host whose `repos` once listed the repo
  /// leaves.
  @Test(.timeLimit(.minutes(1)))
  func aDependsOnLineThatNamesAnUnlistedRepoIsNotRead() throws {
    var listed = listedPR
    listed.body = "Depends on secret/vault#4242\nDepends on secret/listed#76"
    var vault = vaultPR
    vault.state = "MERGED"
    let github = FakeGraphQL([vault, listed])
    try withPoller(github) { service, p, facts in
      try makeCheckout("\(facts.home)/listed", origin: "https://github.com/secret/listed.git")
      add(service, "m1", host: "mini", cwd: "\(facts.home)/listed")
      let held = try JSON(encoding: [Dependency(via: .body, repo: "secret/vault", number: 4242, state: .open)])
      service.queue.sync { _ = service.record("m1", "dependencies", ["dependencies": held]) }

      // The first poll reads the PR's body, and the second reads the PRs it names.
      poll(p)
      poll(p)

      #expect(!github.asked("secret/vault"), "\(github.lookups)")
      #expect(github.lookups.contains("secret/listed#76"), "a dependency in a listed repo is read")
      let edges = service.queue.sync { service.entries["m1"]?.facts.dependencies.map(\.repo) }
      #expect(edges == ["secret/listed"])

      // A session on this Mac reads the merged vault PR, which the next poll of m1 must not reuse.
      let mac = try makeShortTempFolder()
      defer { try? FileManager.default.removeItem(atPath: mac) }
      try makeCheckout(mac, origin: "https://github.com/secret/vault.git")
      add(service, "l1", host: nil, cwd: mac)
      poll(p)

      #expect(github.asked("secret/vault"))
      #expect(service.queue.sync { service.entries["m1"]?.facts.dependencies.map(\.repo) } == ["secret/listed"])
      let sent = try service.queue.sync { try service.store.events() }.filter {
        $0.session == "m1" && $0.kind == "sent"
      }
      #expect(sent.isEmpty, "m1 hears nothing about the vault PR")
    }
  }

  /// A wait on a bare number takes the session's repo at each poll, and a wait with no target follows the session's
  /// own PR. Someone on this Mac can also name an unlisted repo on a host's session.
  @Test(.timeLimit(.minutes(1)))
  func aWaitOnAnUnlistedRepoIsNotRead() throws {
    var vault = vaultPR
    vault.state = "MERGED"
    let github = FakeGraphQL([vault, listedPR])
    try withPoller(github) { service, p, facts in
      try makeCheckout("\(facts.home)/vault", origin: "https://github.com/secret/vault.git")
      let waits = [
        Wait(id: "bare", kind: .merge, pr: Wait.PullRequest(number: 4242), created: 1, then: .notify),
        Wait(id: "own", kind: .merge, created: 1, then: .notify),
        Wait(
          id: "named", kind: .merge, pr: Wait.PullRequest(repository: "secret/vault", number: 4242), created: 1,
          then: .notify),
      ]
      add(service, "m1", host: "mini", cwd: "\(facts.home)/vault", waits: waits)

      poll(p)

      #expect(!github.asked("secret/vault"), "\(github.lookups)")

      let mac = try makeShortTempFolder()
      defer { try? FileManager.default.removeItem(atPath: mac) }
      add(service, "l1", host: nil, cwd: mac, waits: [waits[2]])
      poll(p)
      poll(p)

      #expect(github.asked("secret/vault"), "a wait of a session on this Mac reads any repo")
      #expect(service.queue.sync { service.entries["m1"]?.session.waits?.map(\.id) } == ["bare", "own", "named"])
      let resolved = try service.queue.sync { try service.store.events() }.filter {
        $0.session == "m1" && $0.kind == "wait-resolved"
      }
      #expect(resolved.isEmpty, "the Mac's read of the vault PR never resolves m1's waits")
    }
  }

  /// A deploy edge that names a service reads that service's state file in the charts repo, which mini's `repos`
  /// don't list. A session on this Mac with the same edge reads it.
  @Test(.timeLimit(.minutes(1)))
  func aServiceDeployEdgeOfAHostsSessionDoesNotReadTheChartsRepo() throws {
    var listed = listedPR
    listed.body = "Depends on secret/listed#76 (deployed, service: feature-flags)"
    let merged = FakeGraphQL.PR(id: "PR_76", repo: "secret/listed", number: 76, state: "MERGED", merge: "abc123")
    let github = FakeGraphQL([listed, merged])
    let readsCharts = { github.requested.contains { $0.contains("state/feature-flags.yaml") } }
    try withPoller(github) { service, p, facts in
      try makeCheckout("\(facts.home)/listed", origin: "https://github.com/secret/listed.git")
      add(service, "m1", host: "mini", cwd: "\(facts.home)/listed")

      // The first poll reads the PR's body, the second reads the PR it names, and the third checks its deploy.
      poll(p)
      poll(p)
      poll(p)

      #expect(github.lookups.contains("secret/listed#76"), "the edge's PR is in a listed repo")
      #expect(!readsCharts(), "\(github.requested)")

      let mac = try makeShortTempFolder()
      defer { try? FileManager.default.removeItem(atPath: mac) }
      try makeCheckout(mac, origin: "https://github.com/secret/listed.git")
      add(service, "l1", host: nil, cwd: mac)
      poll(p)
      poll(p)

      #expect(readsCharts(), "a session on this Mac reads the state file: \(github.requested)")
    }
  }

  /// A host's session holds a recorded PR in an unlisted repo. An older sbd can record one, and so can sbd while the
  /// host's `repos` still listed the repo. The poll doesn't read it, and the session drops it.
  @Test(.timeLimit(.minutes(1)))
  func aRecordedPRInAnUnlistedRepoIsNotReadAndIsDropped() throws {
    let github = FakeGraphQL([vaultPR, listedPR])
    try withPoller(github) { service, p, facts in
      try FileManager.default.createDirectory(atPath: "\(facts.home)/work", withIntermediateDirectories: true)
      add(service, "m1", host: "mini", cwd: "\(facts.home)/work")
      let pr = try JSON(
        encoding: PullRequest(id: vaultPR.id, number: vaultPR.number, url: "", repo: vaultPR.repo))
      service.queue.sync { _ = service.record("m1", "pr", ["pr": pr]) }

      poll(p)

      #expect(!github.asked("secret/vault"), "\(github.lookups)")
      #expect(service.queue.sync { service.entries["m1"]?.facts.pr } == nil)
      #expect(try prEvents(service, "m1").last?.data["pr"] == .null)
    }
  }

  /// The poller never looks up a branch in an unlisted repo, so the session drops the listed PR that its branch had.
  @Test(.timeLimit(.minutes(1)))
  func aBranchThatMovesToAnUnlistedRepoDropsItsListedPR() throws {
    let github = FakeGraphQL([vaultPR, listedPR])
    try withPoller(github) { service, p, facts in
      let repo = "\(facts.home)/repo"
      try makeCheckout(repo, origin: "https://github.com/secret/listed.git")
      add(service, "m1", host: "mini", cwd: repo)

      poll(p)

      #expect(service.queue.sync { service.entries["m1"]?.facts.pr?.id } == listedPR.id)

      try sh("git remote set-url origin https://github.com/secret/vault.git", in: repo)
      poll(p)

      #expect(p.queue.sync { p.tracked["m1"]?.branch.key?.repo } == "secret/vault")
      #expect(!github.asked("secret/vault"), "\(github.lookups)")
      #expect(service.queue.sync { service.entries["m1"]?.facts.pr } == nil)
    }
  }

  /// The same waits on a session whose repo the host lists are read.
  @Test(.timeLimit(.minutes(1)))
  func aBareNumberWaitInAListedRepoIsRead() throws {
    let github = FakeGraphQL([vaultPR, listedPR])
    try withPoller(github) { service, p, facts in
      try makeCheckout("\(facts.home)/listed", origin: "https://github.com/secret/listed.git")
      let wait = Wait(id: "bare", kind: .merge, pr: Wait.PullRequest(number: 76), created: 1, then: .notify)
      add(service, "m1", host: "mini", cwd: "\(facts.home)/listed", waits: [wait])

      poll(p)

      #expect(github.lookups.contains("secret/listed#76"), "\(github.lookups)")
    }
  }
}

// MARK: The launch

/// Connects the host and runs its setup.
private func ready(_ host: String, in service: Service) throws -> BoxFacts {
  let link = try #require(service.sites.link(.host(host)))
  link.connect()
  #expect(waitUntil(seconds: 10) { link.status.state == .connected }, "\(link.status)")
  return try #require(service.sites.site(.host(host))).prepare()
}

/// A `Service` whose host mini runs through the bench's ssh wrapper, with setup done. `otherHost` names a second host
/// with the same settings and the same home, which the test connects with `ready`.
func withReadyService(
  host extra: [String: JSON] = [:], otherHost: String? = nil, config: [String: JSON] = [:],
  runtime: ServiceRuntime = ServiceRuntime(),
  _ body: (SiteBench, Service, BoxFacts) throws -> Void
) throws {
  try withBench { b in
    var host: [String: JSON] = [
      "kind": "ssh", "destination": .string(LinkBench.destination), "tmux": .string("\(b.home)/fake-tmux"),
      "claude": "/usr/bin/true",
    ]
    host.merge(extra) { $1 }
    var hosts: [String: JSON] = ["mini": .object(host)]
    if let otherHost {
      hosts[otherHost] = .object(host.merging(["destination": .string("haacked@\(otherHost).local")]) { $1 })
    }
    try withHostService(hosts: hosts, ssh: "\(b.home)/ssh-wrapper", config: config, runtime: runtime) {
      service, home in
      try FileManager.default.createDirectory(
        atPath: "\(home.path)/ssh-stub/home", withIntermediateDirectories: true)
      try body(b, service, try ready("mini", in: service))
    }
  }
}

@Suite struct RemoteSiteWaitTests {
  /// A request that gave up while the host's queue was busy starts no reconcile when its turn comes. A wait without a
  /// limit runs it.
  @Test(.timeLimit(.minutes(1)))
  func aWaitWhoseLimitPassedStartsNoReconcile() throws {
    try withReadyService { _, service, facts in
      let key = SiteKey.host("mini")
      let site = try #require(service.sites.site(key))
      let reconciled = { service.queue.sync { service.isReconciled(key, on: facts.epoch) } }

      let error = #expect(throws: APIError.self) {
        try onLargeStack { try service.awaitSite(site, within: HostReadLimit(seconds: -1)) }
      }

      #expect(error.map { "\($0)" }?.contains("did not finish within") == true)
      #expect(!reconciled())

      try onLargeStack { try service.awaitSite(site) }

      #expect(reconciled())
    }
  }

  /// The host's queue stays busy, as during another reconcile, past the time that a request waits. The request asks the
  /// host about no pane after that, and it starts no reconcile once the queue is free.
  @Test(.timeLimit(.minutes(1)), arguments: ["stop", "screen", "send"])
  func aRequestAnswersWhileTheHostsQueueIsBusy(op: String) throws {
    try withReadyService(config: ["hostReadSeconds": 1]) { b, service, facts in
      service.queue.sync { service.entries["s1"] = Service.Entry(session: remoteSession("s1")) }
      let tmuxLog = "\(b.home)/tmux.log"
      try SiteBench.write("#!/bin/sh\necho \"$*\" >>'\(tmuxLog)'\n", to: "\(b.home)/fake-tmux")
      let reconciles = try #require(service.sites.queue(.host("mini")))
      let release = DispatchSemaphore(value: 0)
      defer { release.signal() }
      reconciles.async { release.wait() }

      let started = Date()
      let response = service.handleOnLargeStack(Request(op: op, args: ["session": "s1", "text": "hi"]))

      #expect(Date().timeIntervalSince(started) < 20)
      if op == "send" {
        #expect(response.ok, "\(response.error ?? "")")
        #expect(service.queue.sync { service.entries["s1"]?.pending.map(\.text) } == ["hi"])
      } else {
        #expect(response.error == "the read of mini's sessions did not finish within 1 s")
      }
      let tmuxCalls = (try? String(contentsOfFile: tmuxLog, encoding: .utf8)) ?? ""
      #expect(!tmuxCalls.contains("display-message"), "\(tmuxCalls)")

      release.signal()
      // The request that gave up joined this queue first, so its turn has ended.
      reconciles.sync {}
      #expect(!service.queue.sync { service.isReconciled(.host("mini"), on: facts.epoch) })
    }
  }

  /// The host is reconciled, and its tmux doesn't answer the read of the panes within the time that a request waits.
  @Test(.timeLimit(.minutes(1)))
  func aStopAnswersWhileTheReadOfThePanesHangs() throws {
    try withReadyService(config: ["hostReadSeconds": 1]) { b, service, _ in
      service.queue.sync { service.entries["s1"] = Service.Entry(session: remoteSession("s1")) }
      let site = try #require(service.sites.site(.host("mini")))
      try onLargeStack { try service.awaitSite(site) }
      let gate = "\(b.home)/tmux-gate"
      try b.set("tmux-gate", "")
      defer { try? FileManager.default.removeItem(atPath: gate) }
      try SiteBench.write(
        "#!/bin/sh\nwhile [ -e '\(gate)' ]; do /bin/sleep 0.02; done\n", to: "\(b.home)/fake-tmux")

      let started = Date()
      let response = service.handleOnLargeStack(Request(op: "stop", args: ["session": "s1"]))

      // The pane read has a timeout of its own after 5 s.
      #expect(Date().timeIntervalSince(started) < 4)
      #expect(response.error == "the read of mini's sessions did not finish within 1 s")
    }
  }

  /// The wait for a starting claude shares the request's limit with the wait for the host. The host's queue is busy for
  /// 2 s of the 5 s, and then the check of the pane gets no answer. The request acts on nothing, although claude is
  /// stopped, and it sends the host no further check.
  @Test(.timeLimit(.minutes(1)), arguments: ["send", "resume", "answer"])
  func aRequestAnswersWhileTheCheckOfAStartingClaudeHangs(op: String) throws {
    try withReadyService(config: ["hostReadSeconds": 5]) { b, service, facts in
      service.queue.sync { service.entries["s1"] = Service.Entry(session: remoteSession("s1")) }
      let key = SiteKey.host("mini")
      let site = try #require(service.sites.site(key))
      try onLargeStack { try service.awaitSite(site) }
      let gate = "\(b.home)/tmux-gate"
      try b.set("tmux-gate", "")
      defer { try? FileManager.default.removeItem(atPath: gate) }
      let hang =
        "case \" $* \" in *display-message*) while [ -e '\(gate)' ]; do /bin/sleep 0.02; done; echo %1:0; exit 0;; esac"
      let tmuxLog = try wrapTmux(b, hang)
      let checks = {
        ((try? String(contentsOfFile: tmuxLog, encoding: .utf8)) ?? "").split(separator: "\n")
          .filter { $0.contains("display-message") }.count
      }
      // The host reads as not reconciled until the queue is free, so the request waits for the queue and then runs no
      // reconcile, whose length would vary.
      let reconciles = try #require(service.sites.queue(key))
      service.queue.sync { service.siteStates[key]?.reconciledOn = nil }
      nonisolated(unsafe) var checksWhileBusy: Int?
      reconciles.async {
        Thread.sleep(forTimeInterval: 2)
        checksWhileBusy = checks()
        service.queue.sync { service.siteStates[key]?.reconciledOn = facts.epoch }
      }

      let started = Date()
      let response = service.handleOnLargeStack(Request(op: op, args: ["session": "s1", "text": "hi"]))

      // A check outside the limit would end after 7 s, because it has a timeout of its own after 5 s.
      #expect(Date().timeIntervalSince(started) < 6.8)
      reconciles.sync {}
      #expect(checksWhileBusy == 0)
      #expect(checks() == 1)
      if op == "send" {
        #expect(response.ok, "\(response.error ?? "")")
        #expect(service.queue.sync { service.entries["s1"]?.pending.map(\.text) } == ["hi"])
      } else {
        #expect(response.error == "the read of mini's sessions did not finish within 5 s")
      }
      #expect(service.queue.sync { service.entries["s1"]?.facts.lastLaunch } == nil)

      try FileManager.default.removeItem(atPath: gate)
      Thread.sleep(forTimeInterval: 1)
      #expect(checks() == 1)
    }
  }

  /// Makes the host's tmux log each call and run `script` before it answers, and returns the path of the log.
  private func wrapTmux(_ b: SiteBench, _ script: String) throws -> String {
    let log = "\(b.home)/tmux.log"
    let tmux = try String(contentsOfFile: "\(b.home)/fake-tmux", encoding: .utf8)
    try SiteBench.write("#!/bin/sh\necho \"$*\" >>'\(log)'\n\(script)\n\(tmux)", to: "\(b.home)/fake-tmux")
    return log
  }

  /// The read of the panes that a stop makes just before its signal answers after the request's limit, or at once.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func aStopWhoseLimitPassesSendsNoSignal(late: Bool) throws {
    try withReadyService(host: ["claude": "sleep"], config: ["hostReadSeconds": late ? 2 : 20]) { b, service, _ in
      service.queue.sync { service.entries["s1"] = Service.Entry(session: remoteSession("s1")) }
      let site = try #require(service.sites.site(.host("mini")))
      let tree = try b.tree()
      try b.setPanes([(name: "s1-claude", pid: tree.pane, dead: false)])
      try onLargeStack { try service.awaitSite(site) }
      let slow = late ? "if [ -e '\(b.home)/read' ]; then /bin/sleep 2.5; fi" : ""
      _ = try wrapTmux(b, "case \" $* \" in *list-panes*) \(slow)\n: >'\(b.home)/read';; esac")

      let response = service.handleOnLargeStack(Request(op: "stop", args: ["session": "s1"]))

      #expect(response.ok == !late, "\(response.error ?? "")")
      if late {
        #expect(response.error?.contains("the request reached its limit of 2 s") == true, "\(response.error ?? "")")
        #expect(b.stillRuns(tree.child))
      } else {
        #expect(waitUntil(seconds: 5) { !b.runs(tree.child) })
      }
      let stops = try service.queue.sync { try service.store.events(kinds: ["stopped"]) }
      #expect(stops.count == (late ? 0 : 1))
    }
  }

  /// Holds a question of s1's claude, whose hook waits for the card's answer.
  private func holdQuestion(_ service: Service) throws -> HeldRequest {
    let question = HeldRequest(session: "s1") { false }
    let card = try service.queue.sync {
      service.record("s1", "SessionStart", ["session_id": "c1"])
      service.record("s1", "PreToolUse", .object(ask()))
      service.record("s1", "PermissionRequest", .object(ask(id: nil)))
      return try #require(service.entries["s1"]?.facts.cards.first { $0.kind == .question })
    }
    service.queue.sync { service.held[card.id] = question }
    return question
  }

  /// A stop defers the held question just before it sends the signal. A stop that sends none leaves the question
  /// with its hook.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      "sent", "the kill got no answer", "the read got no answer", "the limit passed during the read", "claude changed",
    ])
  func aStopDefersTheHeldQuestionOnlyWhenItSendsTheSignal(outcome: String) throws {
    try withReadyService(host: ["claude": "sleep"]) { b, service, _ in
      service.queue.sync { service.entries["s1"] = Service.Entry(session: remoteSession("s1")) }
      let site = try #require(service.sites.site(.host("mini")))
      let tree = try b.tree()
      try b.setPanes([(name: "s1-claude", pid: tree.pane, dead: false)])
      try onLargeStack { try service.awaitSite(site) }
      let read = try service.readSnapshot(onSite: .host("mini"))
      let question = try holdQuestion(service)
      var limit: HostReadLimit?
      var log: String?
      switch outcome {
      case "the kill got no answer": try b.set("after-read", "echo 143 >'\(b.home)/script-status'\n")
      case "the read got no answer": try b.set("script-status", "143")
      case "the limit passed during the read":
        log = try wrapTmux(b, "case \" $* \" in *list-panes*) /bin/sleep 2.5;; esac")
        limit = HostReadLimit(seconds: 2)
      case "claude changed": try b.setPanes([(name: "s1-claude", pid: tree.pane, dead: true)])
      default: break
      }

      let failure = service.queue.sync { () -> (any Error)? in
        service.install(read, onSite: .host("mini"))
        do {
          try HostReadLimit.$request.withValue(limit) { try service.stop("s1", reason: "asked") }
          return nil
        } catch { return error }
      }

      let text = failure.map { "\($0)" } ?? "no error"
      switch outcome {
      case "sent": #expect(failure == nil, "\(text)")
      case "the kill got no answer", "the read got no answer": #expect(failure is HostUnread, "\(text)")
      case "the limit passed during the read": #expect(failure is HostCommandNotSent, "\(text)")
      default: #expect(text.contains("nothing was signalled"), "\(text)")
      }
      if let log {
        #expect(try String(contentsOfFile: log, encoding: .utf8).contains("list-panes"), "the stop read no pane")
      }
      if outcome == "the kill got no answer" {
        #expect(FileManager.default.fileExists(atPath: "\(b.home)/after-read.ran"), "the stop read no process")
      }
      let signals = ["sent", "the kill got no answer"].contains(outcome)
      #expect((service.queue.sync { question.reply } != nil) == signals)
      let kinds = try service.queue.sync { try service.store.events(kinds: ["deferred", "stopped"]).map(\.kind) }
      #expect(kinds == (outcome == "sent" ? ["deferred", "stopped"] : signals ? ["deferred"] : []))
      if outcome == "sent" {
        #expect(waitUntil(seconds: 5) { !b.runs(tree.child) })
      } else {
        #expect(b.stillRuns(tree.child))
      }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aStopThatBeginsAfterItsLimitChangesNothing() throws {
    try withReadyService(host: ["claude": "sleep"]) { b, service, _ in
      service.queue.sync { service.entries["s1"] = Service.Entry(session: remoteSession("s1")) }
      let site = try #require(service.sites.site(.host("mini")))
      let tree = try b.tree()
      try b.setPanes([(name: "s1-claude", pid: tree.pane, dead: false)])
      try onLargeStack { try service.awaitSite(site) }
      let read = try service.readSnapshot(onSite: .host("mini"))
      let question = try holdQuestion(service)

      let error = #expect(throws: HostCommandNotSent.self) {
        try service.queue.sync {
          service.install(read, onSite: .host("mini"))
          try HostReadLimit.$request.withValue(HostReadLimit(seconds: -1)) { try service.stop("s1", reason: "asked") }
        }
      }

      #expect(error.map { "\($0)" }?.contains("sent the host nothing more") == true, "\(String(describing: error))")
      #expect(b.stillRuns(tree.child))
      #expect(service.queue.sync { service.claudeState("s1") } == .running(tree.child))
      #expect(service.queue.sync { question.reply } == nil, "the stop dismissed the question")
      #expect(try service.queue.sync { try service.store.events(kinds: ["deferred"]) }.isEmpty)
    }
  }

  /// A session on a host whose claude shows the dialog of a card, which only the terminal can answer now.
  private func withDialogCard(
    config: [String: JSON] = [:], runtime: ServiceRuntime = ServiceRuntime(),
    _ body: (SiteBench, Service, Card) throws -> Void
  ) throws {
    try withReadyService(host: ["claude": "sleep"], config: config, runtime: runtime) { b, service, _ in
      service.queue.sync { service.entries["s1"] = Service.Entry(session: remoteSession("s1")) }
      let site = try #require(service.sites.site(.host("mini")))
      let tree = try b.tree()
      try b.setPanes([(name: "s1-claude", pid: tree.pane, dead: false)])
      try onLargeStack { try service.awaitSite(site) }
      let call = tool("Bash", ["command": "touch SB800284.txt"], id: "b1")
      let card = try service.queue.sync {
        service.record("s1", "SessionStart", ["session_id": "c1"])
        service.record("s1", "PreToolUse", .object(call))
        let request = call.filter { $0.key != "tool_use_id" }
        let id = service.record("s1", "PermissionRequest", .object(request)).id
        service.record("s1", "card_closed", ["card": .number(Double(id))])
        return try #require(service.entries["s1"]?.facts.cards.first)
      }
      try #require(card.hookClosed)
      try b.set("dialog", screenFixture("perm-open"))
      try body(b, service, card)
    }
  }

  private func denyWithMessage(_ service: Service, _ card: Card) -> Response {
    service.handleOnLargeStack(
      Request(
        op: "answer",
        args: ["session": "s1", "card": .number(Double(card.id)), "behavior": "deny", "message": "use rg"]))
  }

  /// Expects an open card whose message waits nowhere, so the user can answer again.
  private func expectCardKept(_ service: Service, _ card: Card) throws {
    #expect(service.queue.sync { service.entries["s1"]?.facts.cards.map(\.id) } == [card.id])
    #expect(service.queue.sync { service.entries["s1"]?.pending.isEmpty } == true)
    let stored = try service.queue.sync {
      try service.store.events(kinds: ["card_message", "withdrawn", "answered", "sent"]).map(\.kind)
    }
    #expect(stored == ["card_message", "withdrawn"])
  }

  /// The read of the card's dialog answers after the request's limit, so sbd sends neither the Escape nor a read of the
  /// screen after it. The dialog still shows, so the card stays open and the message isn't sent.
  @Test(.timeLimit(.minutes(1)))
  func aDenyWhoseLimitPassesBeforeTheEscapeKeepsTheCard() throws {
    try withDialogCard(config: ["hostReadSeconds": 3]) { b, service, card in
      let log = try wrapTmux(
        b, "case \" $* \" in *capture-pane*) /bin/sleep 3.5; cat '\(b.home)/dialog'; exit 0;; esac")

      let response = denyWithMessage(service, card)

      #expect(response.error?.contains("sent the host nothing more") == true, "\(response.error ?? "no error")")
      #expect(try !String(contentsOfFile: log, encoding: .utf8).contains("Escape"))
      try expectCardKept(service, card)
    }
  }

  /// sbd read the card's dialog and then could not send the Escape. After the link dropped it can't read the screen
  /// either.
  @Test(.timeLimit(.minutes(1)), arguments: Unsent.allCases)
  func aDenyWhoseEscapeWasNotSentKeepsTheCard(unsent: Unsent) throws {
    let ssh = AnswerHookSSH()
    try withDialogCard(runtime: ssh.runtime) { b, service, card in
      let log = try wrapTmux(b, "case \" $* \" in *capture-pane*) cat '\(b.home)/dialog'; exit 0;; esac")
      ssh.beforeSend(where: { $0.contains("Escape") }) { try unsent.refuse(on: $0) }

      let response = denyWithMessage(service, card)

      try #require(ssh.ran, "sbd never reached the Escape: \(response.error ?? "no error")")
      #expect(!response.ok)
      #expect(try !String(contentsOfFile: log, encoding: .utf8).contains("Escape"))
      try expectCardKept(service, card)
    }
  }

  /// A command of the start answers after the request's limit, so the start never reaches claude. The message waits,
  /// and the tick starts claude for it once.
  @Test(.timeLimit(.minutes(1)), arguments: ["send", "resolve-wait"])
  func aMessageWhoseStartIsCutOffWaitsForTheTick(op: String) throws {
    try withReadyService(config: ["hostReadSeconds": 2]) { b, service, facts in
      let cwd = "\(facts.home)/work"
      try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
      var session = remoteSession("s1", cwd: cwd)
      session.waits = [Wait(id: "w1", kind: .manual, created: 1, then: .resume)]
      service.queue.sync { service.entries["s1"] = Service.Entry(session: session) }
      let key = SiteKey.host("mini")
      let site = try #require(service.sites.site(key))
      try b.setPanes([(name: "s1-claude", pid: 999_999, dead: true)])
      try onLargeStack { try service.awaitSite(site) }
      let slow = "\(b.home)/slow"
      try b.set("slow", "")
      let log = try wrapTmux(
        b,
        """
        case " $* " in
        *update-environment*) if [ -e '\(slow)' ]; then /bin/sleep 2.5; fi ;;
        esac
        case " $* " in *display-message*) echo %1:00; exit 0 ;; esac
        """)
      let starts = {
        ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n")
          .filter { $0.contains("respawn-pane") }.count
      }

      let response = service.handleOnLargeStack(
        Request(op: op, args: ["session": "s1", "text": "hi", "wait": "w1", "outcome": "done"]))

      #expect(response.ok, "\(response.error ?? "")")
      if op == "send" { #expect(response.result?["delivery"]?.string == "queued") }
      #expect(starts() == 0)
      #expect(service.queue.sync { service.entries["s1"]?.pending.count } == 1)

      try FileManager.default.removeItem(atPath: slow)
      let read = try service.readSnapshot(onSite: key)
      service.queue.sync {
        service.install(read, onSite: key)
        service.relaunchIfDue("s1", now: nowMs())
        service.relaunchIfDue("s1", now: nowMs())
      }

      #expect(starts() == 1)
      let events = try service.queue.sync { try service.store.events() }
      #expect(events.filter { $0.kind == "sent" }.count == 1)
      let launched = events.filter { ["started", "resumed"].contains($0.kind) }
      #expect(launched.map { $0.data["trigger"]?.string } == [op == "send" ? "send" : "wait"])
    }
  }

  /// These requests don't read the host first. A check of the starting claude that gets no answer holds them no longer
  /// than their own wait.
  @Test(.timeLimit(.minutes(1)), arguments: ["resolve-wait", "dependency-resolved"])
  func aMessageOfAWaitDoesNotWaitForAHangingCheck(op: String) throws {
    try withReadyService(config: ["hostReadSeconds": 2]) { b, service, _ in
      var session = remoteSession("s1")
      session.waits = [Wait(id: "w1", kind: .manual, created: 1, then: .resume)]
      service.queue.sync { service.entries["s1"] = Service.Entry(session: session) }
      let site = try #require(service.sites.site(.host("mini")))
      // A live pane without a claude below it reads as a claude that is starting.
      try b.setPanes([(name: "s1-claude", pid: 999_999, dead: false)])
      try onLargeStack { try service.awaitSite(site) }
      let gate = "\(b.home)/tmux-gate"
      try b.set("tmux-gate", "")
      defer { try? FileManager.default.removeItem(atPath: gate) }
      _ = try wrapTmux(
        b, "case \" $* \" in *display-message*) while [ -e '\(gate)' ]; do /bin/sleep 0.02; done;; esac")

      let started = Date()
      let response = service.handleOnLargeStack(
        Request(op: op, args: ["session": "s1", "wait": "w1", "outcome": "done", "message": "hi", "dependencies": []]))

      // The check has a timeout of its own after 5 s.
      #expect(Date().timeIntervalSince(started) < 4)
      #expect(response.ok, "\(response.error ?? "")")
      // The session's host lists no repos, so the message about a dependency stays on this Mac.
      #expect(service.queue.sync { service.entries["s1"]?.pending.count } == (op == "resolve-wait" ? 1 : 0))
    }
  }

  /// The tick reads the host for a waiting message, although no session of the host ever started, until it finds claude
  /// stopped and can start it.
  @Test(.timeLimit(.minutes(1)), arguments: ["unread", "starting"])
  func theTickReadsTheHostOfAWaitingMessage(state: String) throws {
    try withReadyService { b, service, _ in
      var session = remoteSession("s1")
      session.started = false
      service.queue.sync { service.entries["s1"] = Service.Entry(session: session) }
      let site = try #require(service.sites.site(.host("mini")))
      if state == "starting" {
        // A live pane without a claude below it reads as a claude that is starting.
        try b.setPanes([(name: "s1-claude", pid: 999_999, dead: false)])
      }
      try onLargeStack { try service.awaitSite(site) }
      try b.setPanes([])
      try service.queue.sync {
        let sent = try service.recordSent("s1", "hi", .queued, by: .you, from: nil)
        service.entries["s1"]?.pending = [Service.QueuedMessage(text: "hi", sent: sent)]
        if state == "unread" { service.install(nil, onSite: .host("mini")) }
        #expect(service.claudeState("s1") == (state == "unread" ? .unknown : .starting))
      }

      service.queue.sync { service.superviseSites(now: nowMs()) }

      #expect(waitUntil(seconds: 10) { service.queue.sync { service.claudeState("s1") == .stopped } })
    }
  }
}

/// `--session-id` on a conversation that exists starts it again. The launch picks it only when the host
/// answered that the conversation has no transcript.
@Suite struct RemoteTranscriptLookupTests {
  private func addSession(_ service: Service, _ facts: BoxFacts, transcript: Bool) throws -> Session {
    let cwd = "\(facts.home)/work"
    try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
    let session = remoteSession("s1", cwd: cwd)
    if transcript {
      let folder = "\(facts.home)/.claude/projects/elsewhere"
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      try Data("{}\n".utf8).write(to: URL(fileURLWithPath: "\(folder)/u-s1.jsonl"))
    }
    service.queue.sync {
      service.entries["s1"] = Service.Entry(session: session)
      var read = Service.Snapshot()
      read.taken = nowMs()
      read.connection = facts.epoch
      service.install(read, onSite: .host("mini"))
    }
    return session
  }

  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func theLookupReturnsTheHostsAnswer(transcript: Bool) throws {
    try withReadyService { _, service, facts in
      let session = try addSession(service, facts, transcript: transcript)

      #expect(try service.queue.sync { try service.hasTranscript(session) } == transcript)
    }
  }

  /// A lookup that the request's limit cut off must not read as a missing transcript.
  @Test(.timeLimit(.minutes(1)))
  func aLookupAfterTheRequestsLimitThrows() throws {
    try withReadyService { _, service, facts in
      let session = try addSession(service, facts, transcript: true)

      #expect(throws: HostUnread.self) {
        try service.queue.sync {
          try HostReadLimit.$request.withValue(HostReadLimit(seconds: -1)) { try service.hasTranscript(session) }
        }
      }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theFinderOfASessionOnAHostSearchesTheHostsClaudeFolder() throws {
    try withReadyService { _, service, facts in
      _ = try addSession(service, facts, transcript: true)

      let find = service.queue.sync { service.transcriptFinder("s1") }

      #expect(find()?.path == "\(facts.home)/.claude/projects/elsewhere/u-s1.jsonl")
    }
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: noAnswerShapes)
  func aLookupThatGotNoAnswerThrowsAndTheLaunchStartsNothing(shape: String) throws {
    try withReadyService { b, service, facts in
      let session = try addSession(service, facts, transcript: true)
      let launcher = "\(facts.home)/.sb/sessions/s1/claude.sh"

      try makeUnanswered(shape, b, service)

      #expect { try service.queue.sync { try service.hasTranscript(session) } } throws: { isUnread($0) }
      #expect { try service.queue.sync { try service.startClaude("s1", prompt: nil, trigger: .open) } } throws: {
        isUnread($0)
      }
      #expect(!FileManager.default.fileExists(atPath: launcher), "no launcher names --session-id or --resume")
      #expect(service.queue.sync { service.paneRow("s1", .claude) } == nil)
    }
  }
}

// MARK: The refusals

@Suite struct RemoteRefusalTests {
  private func merged() -> PullRequest {
    var pr = PullRequest(id: "PR_1", number: 7, url: "u", repo: "mac/repo")
    pr.state = .merged
    return pr
  }

  /// The cleanup checks read the folder on the host, and the host answers that it is gone, so cleanup refuses
  /// and records nothing.
  @Test(.timeLimit(.minutes(1)))
  func cleanupRefusesASessionWhoseFolderTheHostReportsGone() throws {
    try withReadyService { _, service, facts in
      var session = remoteSession("s1", cwd: "\(facts.home)/work")
      session.repo = "\(facts.home)/repo"
      session.branch = "feature"
      var entry = Service.Entry(session: session)
      entry.facts.pr = merged()
      service.queue.sync { service.entries["s1"] = entry }
      let gone = "\(facts.home)/work is gone. `sb rm --worktree` removes the session and the worktree's record."

      let blocker = try service.cleanupBlocker("s1", pr: merged())
      #expect(blocker == gone)
      do {
        _ = try service.cleanup(["session": "s1"], caller: .inProcess)
        Issue.record("cleanup ran for a session whose folder is gone on its host")
      } catch {
        #expect("\(error)" == gone, "\(error)")
      }

      #expect(service.queue.sync { service.entries["s1"]?.facts.cleanedUp } == nil)
    }
  }

  /// A session with no host and the same record passes that refusal and fails a later check.
  @Test(.timeLimit(.minutes(1)))
  func cleanupOfALocalSessionReachesTheChecksOfItsFolder() throws {
    try withHostService { service, home in
      var session = Session(id: "s1", name: "s1", cwd: "\(home.path)/missing", claudeSessionId: "u-s1", created: 5)
      session.repo = "\(home.path)/repo"
      service.queue.sync { service.entries["s1"] = Service.Entry(session: session) }

      let blocker = try #require(try service.cleanupBlocker("s1", pr: merged()))

      #expect(blocker.contains("is gone"), "\(blocker)")
    }
  }

  private func canContinue() -> Verdict { Verdict(state: .canContinue, reason: "it can continue") }

  private func blocker(_ service: Service, _ facts: BoxFacts) -> String? {
    service.queue.sync {
      service.entries["s1"] = Service.Entry(session: remoteSession("s1", cwd: "\(facts.home)/work"))
      var read = Service.Snapshot()
      read.taken = nowMs()
      read.connection = facts.epoch
      // A session on a host reads its snapshot only on a connection whose reconcile finished.
      service.siteStates[.host("mini"), default: SiteState()].reconciledOn = facts.epoch
      service.install(read, onSite: .host("mini"))
      return service.autoContinueBlocker("s1", canContinue(), live: 0, now: nowMs())
    }
  }

  private static let noAccount = "mini names no account in config.json, so its quota can't be checked"

  /// A quota that only `account` has spent.
  private struct SpentFor: QuotaBudget {
    let account: String
    func hasBudget(account: String) -> Bool { account != self.account }
    func loginWorks(account: String, since: Int64) -> Bool { false }
  }

  @Test(.timeLimit(.minutes(1)))
  func autoContinueSkipsASessionWhoseHostNamesNoAccount() throws {
    try withReadyService(config: ["claudeConfigDirs": [], "codexHomes": []]) { _, service, facts in
      #expect(blocker(service, facts) == Self.noAccount)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func autoContinueSkipsASessionWhoseHostNamesAnAccountThatDoesNotResolve() throws {
    try withReadyService(host: ["account": "nobody"], config: ["claudeConfigDirs": [], "codexHomes": []]) {
      b, service, facts in
      #expect(blocker(service, facts) == Self.noAccount)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func autoContinueChecksTheQuotaOfTheAccountThatTheHostNames() throws {
    let account = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: account) }
    try Data("{}".utf8).write(to: URL(fileURLWithPath: "\(account)/.claude.json"))
    try withReadyService(
      host: ["account": .string(account)], config: ["claudeConfigDirs": [.string(account)], "codexHomes": []]
    ) { _, service, facts in
      let resolved = try service.queue.sync { try service.resolveAccount(account).folder }
      service.quota = SpentFor(account: resolved)

      #expect(blocker(service, facts) == "no quota left for \(resolved)")
    }
  }

  /// Risk 1: a host session runs under the host's Claude login, so a Codex account's quota never stands in for it.
  @Test(.timeLimit(.minutes(1)))
  func autoContinueSkipsASessionWhoseHostNamesACodexAccount() throws {
    let root = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let codex = "\(root)/.codex-work"
    try FileManager.default.createDirectory(atPath: codex, withIntermediateDirectories: true)
    for ref in ["codex-work", codex] {
      try withReadyService(
        host: ["account": .string(ref)], config: ["claudeConfigDirs": [], "codexHomes": [.string(codex)]]
      ) { _, service, facts in
        #expect(blocker(service, facts) == Self.noAccount, "\(ref)")
      }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func autoContinueSkipsASessionWhoseHostHasNotAnswered() throws {
    try withHostService(config: ["claudeConfigDirs": [], "codexHomes": []]) { service, _ in
      let reason = service.queue.sync {
        service.entries["s1"] = Service.Entry(session: remoteSession("s1"))
        return service.autoContinueBlocker("s1", canContinue(), live: 0, now: nowMs())
      }

      #expect(reason == "mini is not connected")
    }
  }
}

// MARK: The screen and the paste

/// The ways a `/bin/sh -c` command can come back with no answer from the host.
let noAnswerShapes = ["script-status 143", "script-status 127", "script-status 2", "a timeout", "a dropped link"]

func makeUnanswered(_ shape: String, _ b: SiteBench, _ service: Service) throws {
  switch shape {
  case "a timeout":
    try b.set("script-hangs", "")
    try b.set("short-timeouts", "")
  case "a dropped link":
    service.sites.link(.host("mini"))?.disconnect()
  default:
    try b.set("script-status", String(shape.split(separator: " ")[1]))
  }
}

/// A tmux that prints `screen` for `capture-pane`, or fails with `refusal` when that is set. While the folder
/// that `body` gets holds a file named `hang`, a capture runs until its timeout ends it.
private func withScreenTmux(
  _ screen: String, refusal: String? = nil, _ body: (SiteBench, Service, String) throws -> Void
) throws {
  let folder = try makeShortTempFolder()
  defer { try? FileManager.default.removeItem(atPath: folder) }
  try Data(screen.utf8).write(to: URL(fileURLWithPath: "\(folder)/screen"))
  let prints = refusal.map { "printf '%s\\n' \(shellQuote($0)) >&2; exit 1" } ?? "cat \(shellQuote("\(folder)/screen"))"
  let script = """
    #!/bin/sh
    case " $* " in
    *" capture-pane "*)
      if [ -f \(shellQuote("\(folder)/hang")) ]; then exec /bin/sleep 20; fi
      \(prints)
      ;;
    esac
    exit 0

    """
  try Data(script.utf8).write(to: URL(fileURLWithPath: "\(folder)/tmux"))
  chmod("\(folder)/tmux", 0o755)
  try withReadyService(host: ["tmux": .string("\(folder)/tmux")]) { b, service, _ in try body(b, service, folder) }
}

/// A screen of a pane on a host decides whether a dialog closed and whether the prompt box is empty. A tmux
/// command that its timeout ends exits 0 with no output, which must not read as an empty screen.
@Suite struct RemoteScreenGuardTests {
  @Test(
    .timeLimit(.minutes(1)),
    arguments: ["one line", "two\nlines\n", "ends in blank lines\n\n\n", "", "\n", "x", "  spaces  \n", "ünï ✓\n"])
  func theScreenIsTheTextThatTheHostsTmuxPrinted(screen: String) throws {
    try withScreenTmux(screen) { _, service, _ in
      let site = try #require(service.sites.site(.host("mini")))

      #expect(try site.screen("s1-claude") == screen)
      #expect(try site.screen("s1-claude", colors: true) == screen)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["a capture that its timeout ends", "a dropped link"])
  func aScreenReadThatGotNoAnswerThrowsHostUnread(shape: String) throws {
    try withScreenTmux("a screen\n") { b, service, folder in
      let site = try #require(service.sites.site(.host("mini")))
      if shape == "a dropped link" {
        service.sites.link(.host("mini"))?.disconnect()
      } else {
        try Data().write(to: URL(fileURLWithPath: "\(folder)/hang"))
        try b.set("short-timeouts", "")
      }

      #expect { try site.screen("s1-claude") } throws: { isUnread($0) }
    }
  }

  /// The first is what a tmux command gives when its timeout ends it: status 0 and no output.
  @Test(arguments: ["", "0", "0\0", "0\0a screen", "0\0a screen\0", "0\0a screenx", "\0\0", "a screenx\0", "0\0\0"])
  func outputThatIsNotInTheAnsweredFormNeverReadsAsAScreen(output: String) throws {
    let terminals = TerminalHost(
      tmux: "/usr/bin/tmux", socket: "/tmp/s", conf: "/tmp/c", shell: "/bin/sh", baseEnv: [:], timeout: 5,
      machine: CannedMachine(result: CommandResult(status: 0, stdout: "", stderr: "")))
    let machine = CannedMachine(result: CommandResult(status: 0, stdout: output, stderr: ""))

    #expect(throws: (any Error).self) { try terminals.answeredScreen("s1-claude", on: machine) }
  }

  @Test(arguments: [(Int32(0), "0\0a screen\nx\0", "a screen\n"), (0, "0\0x\0", "")])
  func outputInTheAnsweredFormIsTheScreen(status: Int32, output: String, screen: String) throws {
    let machine = CannedMachine(result: CommandResult(status: status, stdout: output, stderr: ""))
    let terminals = TerminalHost(
      tmux: "/usr/bin/tmux", socket: "/tmp/s", conf: "/tmp/c", shell: "/bin/sh", baseEnv: [:], timeout: 5,
      machine: machine)

    #expect(try terminals.answeredScreen("s1-claude", on: machine) == screen)
  }

  @Test(arguments: [(Int32(143), "0\0a screenx\0"), (1, "0\0a screenx\0"), (0, "1\0no serverx\0")])
  func aFailedCaptureThrows(status: Int32, output: String) throws {
    let machine = CannedMachine(result: CommandResult(status: status, stdout: output, stderr: ""))
    let terminals = TerminalHost(
      tmux: "/usr/bin/tmux", socket: "/tmp/s", conf: "/tmp/c", shell: "/bin/sh", baseEnv: [:], timeout: 5,
      machine: machine)

    #expect(throws: (any Error).self) { try terminals.answeredScreen("s1-claude", on: machine) }
  }

  @Test(.timeLimit(.minutes(1)))
  func aCaptureThatTmuxRefusesThrowsTmuxsText() throws {
    try withScreenTmux("", refusal: "can't find session: s1-claude") { _, service, _ in
      let site = try #require(service.sites.site(.host("mini")))

      #expect {
        try site.screen("s1-claude")
      } throws: { "\($0)".contains("can't find session: s1-claude") }
    }
  }

  /// A screen that got no answer shows no dialog, and must not count as a closed one.
  @Test(.timeLimit(.minutes(1)))
  func aDialogDoesNotCountAsClosedFromAScreenThatGotNoAnswer() throws {
    try withScreenTmux("no dialog here\n") { b, service, folder in
      service.queue.sync { service.entries["s1"] = Service.Entry(session: remoteSession("s1")) }
      let card = Card(
        Event(
          id: 1, session: "s1", t: 0, kind: "PermissionRequest",
          data: ["tool_name": "Bash", "tool_input": ["command": "touch x"]]))

      let answered = service.queue.sync { service.screenAfterEscape(card) }
      try Data().write(to: URL(fileURLWithPath: "\(folder)/hang"))
      try b.set("short-timeouts", "")
      let unanswered = service.queue.sync { service.screenAfterEscape(card) }

      #expect(answered == .noDialog)
      #expect(unanswered == .unreadable)
    }
  }
}

/// A paste records the transcript's size first, and a restart looks for the message after that size.
@Suite struct RemotePasteGuardTests {
  private func addSession(_ service: Service, _ facts: BoxFacts) throws {
    let cwd = "\(facts.home)/work"
    let folder = "\(facts.home)/.claude/projects/elsewhere"
    try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    try Data("{}\n".utf8).write(to: URL(fileURLWithPath: "\(folder)/u-s1.jsonl"))
    service.queue.sync { service.entries["s1"] = Service.Entry(session: remoteSession("s1", cwd: cwd)) }
  }

  private func pastings(_ service: Service) throws -> [Event] {
    try service.queue.sync { try service.store.events(session: "s1").filter { $0.kind == "pasting" } }
  }

  @Test(.timeLimit(.minutes(1)))
  func aPasteRecordsTheTranscriptsPathAndSizeThatTheHostAnswered() throws {
    try withReadyService { _, service, facts in
      try addSession(service, facts)
      service.showLivePane("s1")

      let started = service.queue.sync { service.startPaste("s1", Service.QueuedMessage(text: "hello")) != nil }

      #expect(started)
      let pasting = try #require(try pastings(service).first)
      #expect(pasting.data["text"] == "hello")
      #expect(pasting.data["sent"] == JSON.null)
      #expect(pasting.data["transcript"]?.string?.hasSuffix("/u-s1.jsonl") == true)
      #expect(pasting.data["transcript_bytes"] == 3)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["script-status 143", "script-status 127", "a timeout", "a dropped link"])
  func aPasteWhoseTranscriptSizeGotNoAnswerDoesNotStartAndRequeuesItsMessage(shape: String) throws {
    try withReadyService { b, service, facts in
      try addSession(service, facts)
      service.showLivePane("s1")
      try makeUnanswered(shape, b, service)

      let started = service.queue.sync { service.startPaste("s1", Service.QueuedMessage(text: "hello")) != nil }

      #expect(!started)
      #expect(try pastings(service).isEmpty, "a paste started with a transcript size that the host did not answer")
      #expect(service.queue.sync { service.entries["s1"]?.pending.map(\.text) } == ["hello"])
    }
  }
}

// MARK: Setup of the hooks

/// What setup leaves on the host for the hooks of its claudes, and the forward that it asks ssh for.
@Suite struct BoxShimSetupTests {
  private func inode(_ path: String) -> UInt64? {
    var info = stat()
    return lstat(path, &info) == 0 ? UInt64(info.st_ino) : nil
  }

  private func mode(_ path: String) -> Int? {
    (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue
  }

  /// Drops the link, connects it again, and runs setup on the new connection.
  private func reconnect(_ service: Service) throws -> BoxFacts {
    let link = try #require(service.sites.link(.host("mini")))
    let before = link.status.connection
    link.disconnect()
    link.connect()
    #expect(waitUntil(seconds: 10) { link.status.state == .connected && link.status.connection > before })
    return try #require(service.sites.site(.host("mini"))).prepare()
  }

  @Test(.timeLimit(.minutes(1)))
  func setupWritesTheShimAndTheSettingsForTheUserOnly() throws {
    try withReadyService { _, service, facts in
      let shim = "\(facts.home)/.sb/bin/sb-shim"
      let settings = "\(facts.home)/.sb/claude-settings.json"

      let shimText = try String(contentsOfFile: shim, encoding: .utf8)
      let settingsText = try String(contentsOfFile: settings, encoding: .utf8)
      #expect(shimText == BoxShim.source)
      #expect(settingsText == BoxShim.settings(for: facts))
      #expect(mode(shim) == 0o700)
      #expect(mode(settings) == 0o600)
      let command = JSON.parse(BoxShim.settings(for: facts))?["hooks"]?["Stop"]?.array?.first?["hooks"]?.array?.first?[
        "command"]?.string
      #expect(command == "\(shellQuote(facts.python)) \(shellQuote(shim)) hook")
      var info = stat()
      #expect(lstat("\(facts.home)/.sb/sbd.sock", &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK)
    }
  }

  /// Setup writes a file only when its text differs.
  @Test(.timeLimit(.minutes(1)))
  func theNextConnectionKeepsAFileWhoseTextIsTheSameAndReplacesOneThatDiffers() throws {
    try withReadyService { _, service, facts in
      let shim = "\(facts.home)/.sb/bin/sb-shim"
      let settings = "\(facts.home)/.sb/claude-settings.json"
      try "# an older shim\n".write(toFile: shim, atomically: false, encoding: .utf8)
      let (oldShim, oldSettings) = (inode(shim), inode(settings))

      _ = try reconnect(service)

      #expect(try String(contentsOfFile: shim, encoding: .utf8) == BoxShim.source)
      #expect(inode(shim) != oldShim)
      #expect(mode(shim) == 0o700)
      #expect(inode(settings) == oldSettings, "setup wrote a settings file whose text was the same")
      var info = stat()
      #expect(lstat("\(facts.home)/.sb/sbd.sock", &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK)
    }
  }

  /// ssh reads a colon as the end of a path, so a forward of such a path would bind another one.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      ("/tmp/a:b/sbd.sock", "/tmp/x.sock"), ("/tmp/a.sock", "/tmp/x:y.sock"),
      ("relative/a.sock", "/tmp/x.sock"), ("/tmp/a.sock", "x.sock"), ("", "/tmp/x.sock"),
    ])
  func aForwardOfAPathThatSshWouldMisreadIsRefusedBeforeSshRuns(remote: String, local: String) throws {
    try withReadyService { b, service, _ in
      let link = try #require(service.sites.link(.host("mini")))
      let before = b.bench.logText

      #expect(throws: (any Error).self) { try link.forward(remote: remote, local: local) }

      #expect(b.bench.logText == before, "sbd ran ssh for a forward that it refused")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aForwardOnALinkThatIsNotConnectedThrows() throws {
    try withHostService { service, _ in
      let link = try #require(service.sites.link(.host("mini")))

      #expect(throws: (any Error).self) { try link.forward(remote: "/tmp/a.sock", local: "/tmp/b.sock") }
    }
  }
}

// MARK: Removal and cleanup

/// A `Service` like `withReadyService`'s, whose box runs git through a wrapper. The wrapper exits 143 with no output,
/// as a command that its timeout ended does, for a run whose arguments hold the text of the home's `git-end-word`
/// file. It runs git otherwise. Setup finds the wrapper, so it is in place before setup runs.
private func withRemovalService(_ body: (SiteBench, Service, BoxFacts) throws -> Void) throws {
  try withBench { b in
    let path = "\(b.home)/box-bin/git"
    let script = """
      #!/bin/sh
      d=\(shellQuote(b.home))
      if [ -f "$d/git-end-word" ]; then
        case " $* " in *"$(cat "$d/git-end-word")"*) exit 143 ;; esac
      fi
      exec /usr/bin/git "$@"

      """
    try Data(script.utf8).write(to: URL(fileURLWithPath: path))
    chmod(path, 0o755)
    let host: [String: JSON] = [
      "kind": "ssh", "destination": .string(LinkBench.destination), "tmux": .string("\(b.home)/fake-tmux"),
      "claude": "/usr/bin/true",
    ]
    try withHostService(hosts: ["mini": .object(host)], ssh: "\(b.home)/ssh-wrapper") { service, home in
      try FileManager.default.createDirectory(atPath: "\(home.path)/ssh-stub/home", withIntermediateDirectories: true)
      let link = try #require(service.sites.link(.host("mini")))
      link.connect()
      #expect(waitUntil(seconds: 10) { link.status.state == .connected }, "\(link.status)")
      let facts = try #require(service.sites.site(.host("mini"))).prepare()
      #expect(facts.git.hasSuffix("/box-bin/git"), "setup did not find the box's git wrapper: \(facts.git)")
      try body(b, service, facts)
    }
  }
}

/// Holds the session in the service, with the host's snapshot installed on a connection whose reconcile finished,
/// so the session does not read `.unknown`. `facts` are that host's.
private func hold(
  _ entry: Service.Entry, in service: Service, _ facts: BoxFacts, onHost host: String = "mini",
  snapshot: Service.Snapshot = .init()
) {
  let site = SiteKey.host(host)
  service.queue.sync {
    service.entries[entry.session.id] = entry
    var read = snapshot
    read.taken = nowMs()
    read.connection = facts.epoch
    service.siteStates[site, default: SiteState()].reconciledOn = facts.epoch
    service.install(read, onSite: site)
  }
}

/// The cleanup checks of a session on a host run on the host. Each check that gets no answer blocks the cleanup,
/// though its empty output would read as a pass: an empty `git status` reads as a clean folder.
@Suite struct RemoteCleanupCheckTests {
  /// A repo on the box on main, and a linked worktree of it on `topic` with one commit, which a merged PR has at
  /// its head. The commit is on no remote, which the merged PR allows.
  private func addSession(_ service: Service, _ facts: BoxFacts) throws {
    let repo = "\(facts.home)/repo"
    try makeRepo(repo)
    try sh(
      "git checkout -q main && git worktree add -q -b topic ../topic-tree && cd ../topic-tree"
        + " && git commit -q --allow-empty -m work", in: repo)
    let tree = "\(facts.home)/topic-tree"
    let tip = try runCommand("/usr/bin/git", ["-C", tree, "rev-parse", "HEAD"]).stdout
      .trimmingCharacters(in: .whitespacesAndNewlines)
    var session = remoteSession("s1", cwd: tree)
    session.repo = repo
    session.branch = "topic"
    var entry = Service.Entry(session: session)
    entry.facts.pr = PullRequest(
      id: "PR_1", number: 7, url: "https://github.com/mac/repo/pull/7", repo: "mac/repo", state: .merged,
      head: "topic", headSha: tip)
    hold(entry, in: service, facts)
  }

  private func blocker(_ service: Service) throws -> String? {
    guard let pr = service.queue.sync(execute: { service.entries["s1"]?.facts.pr }) else { return "no PR" }
    return try service.cleanupBlocker("s1", pr: pr)
  }

  @Test(.timeLimit(.minutes(1)))
  func aCleanWorktreeOnTheHostWhosePRMergedHasNoBlocker() throws {
    try withRemovalService { _, service, facts in
      try addSession(service, facts)

      let reason = try blocker(service)
      #expect(reason == nil)
    }
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      "status --porcelain", "ls-files -v", "rev-list --count", "worktree list", "branch --show-current",
      "rev-parse HEAD",
    ])
  func aCheckThatGotNoAnswerBlocksTheCleanup(word: String) throws {
    try withRemovalService { b, service, facts in
      try addSession(service, facts)
      try b.set("git-end-word", word)

      // A check that got no answer refuses, or throws so that the poller asks again.
      if case .success(nil) = Result(catching: { try blocker(service) }) {
        Issue.record("cleanup could run though `git \(word)` got no answer")
      }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aDroppedLinkBlocksTheCleanupWithTheHostsName() throws {
    try withRemovalService { _, service, facts in
      try addSession(service, facts)
      service.sites.link(.host("mini"))?.disconnect()

      let reason = try #require(try blocker(service))

      #expect(reason.contains("mini"), "\(reason)")
    }
  }

  /// A host's folder is not gone because a check got no answer.
  @Test(.timeLimit(.minutes(1)))
  func aFolderCheckThatGotNoAnswerDoesNotReportTheFolderGone() throws {
    try withRemovalService { b, service, facts in
      try addSession(service, facts)
      try b.set("script-status", "143")

      let reason = try #require(try blocker(service))

      #expect(!reason.contains("is gone"), "\(reason)")
    }
  }
}

/// The pane stop of a remote session's removal: sbd signals only the session's claude, waits for the session's
/// processes on the host, and refuses when the host does not answer.
@Suite struct RemotePaneStopTests {
  /// A remote session whose Claude pane runs `command` below it, and whose host snapshot names that child as the
  /// session's claude. The host's claude is `/usr/bin/true`, so a `sleep` child is not claude.
  private func addSession(
    _ b: SiteBench, _ service: Service, _ facts: BoxFacts, running command: String = "sleep 300"
  ) throws -> (Session, SiteBench.Tree) {
    let tree = try b.tree(command)
    try b.setPanes([("s1-claude", tree.pane, false)])
    let folder = "\(facts.home)/work"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    let session = remoteSession("s1", cwd: folder)
    var read = Service.Snapshot()
    read.panes["s1-claude"] = PaneRow(pid: tree.pane, dead: false, clients: 0)
    read.claudePids["s1"] = tree.child
    read.processes = ProcessTable.parse("\(tree.child) \(tree.pane) \(tree.pane) \(command)")
    hold(Service.Entry(session: session), in: service, facts, snapshot: read)
    return (session, tree)
  }

  @Test(.timeLimit(.minutes(1)))
  func theStopOfTheRemovalSignalsNoProcessThatIsNotTheSessionsClaude() throws {
    try withReadyService { b, service, facts in
      let (_, tree) = try addSession(b, service, facts)

      #expect {
        try service.queue.sync { try service.beginPaneStop("s1", ancestry: nil, command: "sb rm --worktree") }
      } throws: { "\($0)".contains("the claude process changed") }

      #expect(b.stillRuns(tree.child))
      #expect(b.runs(tree.pane))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theWaitForTheSessionsProcessesThrowsHostUnreadWhenTheLinkDroppedAndSignalsNothing() throws {
    try withReadyService { b, service, facts in
      let (session, tree) = try addSession(b, service, facts)
      service.sites.link(.host("mini"))?.disconnect()

      #expect {
        try service.finishPaneStop(
          session, PaneStop(claudePid: nil, processes: [tree.child: 0]), again: "run `sb rm --worktree` again")
      } throws: { isUnread($0) }

      #expect(b.stillRuns(tree.child))
    }
  }

  /// sbd waits 5 s for the session's processes, then refuses and leaves them running.
  @Test(.timeLimit(.minutes(1)))
  func theWaitRefusesWhileAProcessOfTheSessionStillRunsOnTheHostAndLeavesItRunning() throws {
    try withReadyService { b, service, facts in
      try addLsof(b)
      let (session, tree) = try addSession(b, service, facts)

      #expect {
        try service.finishPaneStop(
          session, PaneStop(claudePid: nil, processes: [tree.child: 0]), again: "run `sb rm --worktree` again")
      } throws: { "\($0)".contains("still run") }

      #expect(b.stillRuns(tree.child))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theWaitReturnsOnceTheSessionsProcessesExitedAndNoProcessUsesTheFolder() throws {
    try withReadyService { b, service, facts in
      try addLsof(b)
      let (session, tree) = try addSession(b, service, facts)
      kill(pid_t(tree.child), SIGKILL)
      try b.bench.waitForExit(Int32(tree.child))

      try service.finishPaneStop(
        session, PaneStop(claudePid: nil, processes: [tree.child: 0]), again: "run `sb rm --worktree` again")
    }
  }

  /// The box has neither /proc nor lsof, so sbd can't tell whether a process still writes to the folder.
  @Test(.timeLimit(.minutes(1)))
  func theWaitRefusesWhenTheHostCantCheckWhichProcessesUseTheFolder() throws {
    try withReadyService { b, service, facts in
      let (session, tree) = try addSession(b, service, facts)
      kill(pid_t(tree.child), SIGKILL)
      try b.bench.waitForExit(Int32(tree.child))

      #expect {
        try service.finishPaneStop(
          session, PaneStop(claudePid: nil, processes: [tree.child: 0]), again: "run `sb rm --worktree` again")
      } throws: { "\($0)".contains("can't check which processes use \(session.cwd) on mini") }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theWaitRefusesWhileAProcessThatTheSessionDidNotStartUsesTheFolderOnTheHost() throws {
    try withReadyService { b, service, facts in
      try addLsof(b)
      let (session, tree) = try addSession(b, service, facts)
      kill(pid_t(tree.child), SIGKILL)
      try b.bench.waitForExit(Int32(tree.child))
      let user = Process()
      user.executableURL = URL(fileURLWithPath: "/bin/sleep")
      user.arguments = ["30"]
      user.currentDirectoryURL = URL(fileURLWithPath: session.cwd)
      try user.run()
      defer { user.terminate() }

      #expect {
        try service.finishPaneStop(
          session, PaneStop(claudePid: nil, processes: [tree.child: 0]), again: "run `sb rm --worktree` again")
      } throws: { "\($0)".contains(String(user.processIdentifier)) }

      #expect(user.isRunning)
    }
  }
}

/// A removal closes a remote session's panes from answers of the host. `TerminalHost.kill` reads a close that got
/// no answer as done, so the removal never uses it for a pane on a host.
@Suite struct RemotePaneCloseTests {
  /// A host whose tmux answers `kill-session` as the file `kill` in the folder says: `gone` prints tmux's own
  /// "can't find session", `ended` exits 143 with no output, as a command that its timeout ended does.
  private func withKillTmux(
    runtime: ServiceRuntime = ServiceRuntime(), _ body: (Service, String) throws -> Void
  ) throws {
    let folder = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let kill = shellQuote("\(folder)/kill")
    let script = """
      #!/bin/sh
      case " $* " in
      *" kill-session "*)
        case $(cat \(kill) 2>/dev/null) in
        gone) echo "can't find session: nope" >&2; exit 1 ;;
        ended) exit 143 ;;
        esac
        ;;
      esac
      exit 0

      """
    try Data(script.utf8).write(to: URL(fileURLWithPath: "\(folder)/tmux"))
    chmod("\(folder)/tmux", 0o755)
    try withReadyService(host: ["tmux": .string("\(folder)/tmux")], runtime: runtime) { _, service, facts in
      service.queue.sync { service.entries["s1"] = Service.Entry(session: remoteSession("s1", cwd: facts.home)) }
      try body(service, folder)
    }
  }

  private func close(_ service: Service) throws {
    try service.queue.sync { try service.closePane("s1", .claude, at: try service.site(of: "s1")) }
  }

  @Test(.timeLimit(.minutes(1)))
  func aPaneThatTmuxClosedOrNeverHadIsClosed() throws {
    try withKillTmux { service, folder in
      try close(service)
      try Data("gone".utf8).write(to: URL(fileURLWithPath: "\(folder)/kill"))
      try close(service)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aCloseThatGotNoAnswerThrows() throws {
    try withKillTmux { service, folder in
      try Data("ended".utf8).write(to: URL(fileURLWithPath: "\(folder)/kill"))

      #expect(throws: (any Error).self) { try close(service) }
    }
  }

  /// Holds s1 with a live shell pane in the host's snapshot.
  private func holdShell(_ service: Service) throws {
    let facts = try #require(service.sites.site(.host("mini"))?.facts)
    var read = Service.Snapshot()
    read.panes["s1-shell"] = PaneRow(pid: 42, dead: false, clients: 0)
    hold(try #require(service.queue.sync { service.entries["s1"] }), in: service, facts, snapshot: read)
    try #require(service.queue.sync { service.paneRow("s1", .shell) } != nil)
  }

  @Test(.timeLimit(.minutes(1)))
  func aShellCloseThatTheHostAnsweredDropsThePane() throws {
    try withKillTmux { service, _ in
      try holdShell(service)

      try service.queue.sync { try service.closeShell("s1") }

      #expect(service.queue.sync { service.paneRow("s1", .shell) } == nil)
    }
  }

  /// sbd records the shell as closed before it sends the close. A close that it did not send puts the record of a
  /// live shell back. A shell that exited stays recorded as closed.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: ["answered", "no answer", "not sent", "not sent, closed before", "not sent, exited"])
  func aShellCloseThatSbdDidNotSendLeavesALiveShellAsRecorded(row: String) throws {
    try withKillTmux { service, folder in
      try holdShell(service)
      let unsent = row.hasPrefix("not sent")
      service.queue.sync {
        if row.hasSuffix("closed before") { service.entries["s1"]?.session.shellClosed = true }
        if row.hasSuffix("exited") {
          service.siteStates[.host("mini")]?.snapshot?.panes["s1-shell"] = PaneRow(pid: 42, dead: true, clients: 0)
        }
      }
      if row == "no answer" { try Data("ended".utf8).write(to: URL(fileURLWithPath: "\(folder)/kill")) }
      let limit = unsent ? HostReadLimit(seconds: -1) : nil

      let failure = service.queue.sync { () -> (any Error)? in
        do {
          try HostReadLimit.$request.withValue(limit) { try service.closeShell("s1") }
          return nil
        } catch { return error }
      }

      #expect((failure == nil) == (row == "answered"), "\(String(describing: failure))")
      #expect((failure?.sentNothingToHost == true) == unsent, "\(String(describing: failure))")
      let closed = service.queue.sync { service.entries["s1"]?.session.shellClosed == true }
      #expect(closed == (row != "not sent"))
      #expect((service.queue.sync { service.paneRow("s1", .shell) } == nil) == (row == "answered"))
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: Unsent.allCases)
  func aShellCloseThatTheHostsShellRefusedLeavesTheShellRecordedAsOpen(unsent: Unsent) throws {
    let ssh = AnswerHookSSH()
    try withKillTmux(runtime: ssh.runtime) { service, _ in
      try holdShell(service)
      ssh.beforeSend(where: { $0.contains("kill-session") }) { try unsent.refuse(on: $0) }

      #expect {
        try service.queue.sync { try service.closeShell("s1") }
      } throws: { $0.sentNothingToHost }

      try #require(ssh.ran)
      #expect(service.queue.sync { service.entries["s1"]?.session.shellClosed } != true)
      let saved = try service.queue.sync { try service.store.sessions().first { $0.id == "s1" } }
      #expect(saved?.shellClosed != true, "a restart would read the live shell as closed")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aShellCloseThatGotNoAnswerThrowsAndKeepsThePane() throws {
    try withKillTmux { service, folder in
      try holdShell(service)
      try Data("ended".utf8).write(to: URL(fileURLWithPath: "\(folder)/kill"))

      #expect(throws: (any Error).self) { try service.queue.sync { try service.closeShell("s1") } }
      #expect(service.queue.sync { service.paneRow("s1", .shell) } != nil)
    }
  }
}

/// A remote session that `rm` stopped and has not forgotten yet. sbd launches nothing for it, because sbd closes no
/// pane on a host after it forgets the session.
@Suite struct RemoteRemovingTests {
  private func addSession(_ service: Service, _ facts: BoxFacts, queuedSince: Int64? = nil) throws {
    let cwd = "\(facts.home)/work"
    try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
    var entry = Service.Entry(session: remoteSession("s1", cwd: cwd))
    entry.queuedSince = queuedSince
    hold(entry, in: service, facts)
  }

  private func launcher(_ facts: BoxFacts) -> String { "\(facts.folder)/sessions/s1/claude.sh" }

  @Test(.timeLimit(.minutes(1)))
  func aMessageToASessionThatRmIsRemovingLaunchesNothingAndStoresNoMessage() throws {
    try withReadyService { _, service, facts in
      try addSession(service, facts)
      service.queue.sync { _ = service.removing.insert("s1") }

      #expect { try service.queue.sync { try service.deliver("s1", "hello", by: .you, trigger: .send) } } throws: {
        "\($0)".contains("is being deleted")
      }

      #expect(!FileManager.default.fileExists(atPath: launcher(facts)))
      let sent = try service.queue.sync { try service.store.events(session: "s1").filter { $0.kind == "sent" } }
      #expect(sent.isEmpty)
      #expect(service.queue.sync { service.entries["s1"]?.pending.isEmpty } == true)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aQueuedStartOfASessionThatRmIsRemovingKeepsItsPlaceAndLaunchesNothing() throws {
    try withReadyService { _, service, facts in
      try addSession(service, facts, queuedSince: 1_000)
      service.queue.sync { _ = service.removing.insert("s1") }

      service.queue.sync { service.runQueuedStarts(now: nowMs()) }

      #expect(!FileManager.default.fileExists(atPath: launcher(facts)))
      #expect(service.queue.sync { service.entries["s1"]?.queuedSince } == 1_000)
    }
  }

  /// The host gives no answer to the start's commands. It may answer later, so the start keeps its place.
  @Test(.timeLimit(.minutes(1)))
  func aQueuedStartThatTheHostGaveNoAnswerKeepsItsPlace() throws {
    try withReadyService { b, service, facts in
      try addSession(service, facts, queuedSince: 1_000)
      try b.set("script-status", "143")

      service.queue.sync { service.runQueuedStarts(now: nowMs()) }

      #expect(!FileManager.default.fileExists(atPath: launcher(facts)))
      #expect(service.queue.sync { service.entries["s1"]?.queuedSince } == 1_000)
    }
  }
}

/// Whether a session on the box has a Claude pane, which decides the tmux command that starts claude.
enum ClaudePane: CaseIterable {
  case missing, dead

  var command: String { self == .missing ? "new-session" : "respawn-pane" }

  var snapshot: Service.Snapshot {
    var read = Service.Snapshot()
    if self == .dead { read.panes["s1-claude"] = PaneRow(pid: 0, dead: true, clients: 0) }
    return read
  }
}

/// What a read of the host shows once s1's claude runs.
private var shownRunning: Service.Snapshot {
  var read = Service.Snapshot()
  read.panes = ["s1-claude": live(4_242)]
  read.claudePids = ["s1": 4_243]
  return read
}

private func entry(_ service: Service) throws -> Service.Entry {
  try #require(service.queue.sync { service.entries["s1"] })
}

/// Makes sbd treat the host as unread, as before the reconcile of a new connection ends.
private func makeUnread(_ service: Service) { service.siteStates[.host("mini")]?.reconciledOn = nil }

/// Whether the tick makes sbd read the host.
private func startsRead(_ service: Service) -> Bool {
  service.queue.sync {
    service.superviseSites(now: nowMs())
    return service.siteStates[.host("mini")]?.reading == true
  }
}

/// A site whose tmux runs `script` for the command of `pane` that starts claude, with the stopped session s1 there.
/// The tmux notes each command that starts claude, of either kind, in `<tmux>.starts`.
private func withStartingPane(
  _ pane: ClaudePane, script: String, otherHost: String? = nil, config: [String: JSON] = [:],
  runtime: ServiceRuntime = ServiceRuntime(),
  _ change: (inout Service.Entry) -> Void,
  _ body: (Service, BoxFacts) throws -> Void
) throws {
  let folder = try makeShortTempFolder()
  defer { try? FileManager.default.removeItem(atPath: folder) }
  let tmux = """
    case " $* " in
    *" new-session "*|*" respawn-pane "*) echo >> "$0.starts" ;;
    esac
    case " $* " in
    *" \(pane.command) "*)
      \(script)
      ;;
    *" display-message "*) echo '%1:00' ;;
    esac
    exit 0
    """
  try writeStub("\(folder)/tmux", tmux)
  let host: [String: JSON] = ["tmux": .string("\(folder)/tmux"), "repos": ["o/r": "~/r"]]
  try withReadyService(host: host, otherHost: otherHost, config: config, runtime: runtime) {
    _, service, facts in
    let cwd = "\(facts.home)/work"
    try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
    var entry = Service.Entry(session: remoteSession("s1", cwd: cwd))
    change(&entry)
    hold(entry, in: service, facts, snapshot: pane.snapshot)
    try body(service, facts)
  }
}

/// How many commands that start claude sbd sent to tmux, answered or not.
private func startCommands(_ facts: BoxFacts) -> Int {
  let noted = try? String(contentsOfFile: "\(facts.tmux).starts", encoding: .utf8)
  return noted?.split(separator: "\n", omittingEmptySubsequences: false).dropLast().count ?? 0
}

/// tmux gives no answer until the test calls `answer`. A status of 143 is what the host's timeout gives.
private let noAnswer = "[ -e \"$0.answers\" ] || exit 143"

private func answer(_ facts: BoxFacts) throws {
  try Data().write(to: URL(fileURLWithPath: "\(facts.tmux).answers"))
}

/// A start that the live cap queued on a host, whose tmux command that starts the pane gets no answer.
@Suite struct RemoteQueuedStartTests {
  /// Makes tmux answer, and waits for a read of the host that finds s1 stopped.
  private func answerAndRead(_ service: Service, _ facts: BoxFacts) throws {
    try answer(facts)
    service.queue.sync { service.superviseSites(now: nowMs()) }
    try #require(waitUntil(seconds: 10) { service.queue.sync { service.claudeState("s1") } == .stopped })
  }

  /// A site whose tmux runs `script` for the command of `pane` that starts claude, with s1's start queued there.
  private func withQueuedStart(
    _ pane: ClaudePane, script: String, config: [String: JSON] = [:], runtime: ServiceRuntime = ServiceRuntime(),
    _ body: (Service, BoxFacts) throws -> Void
  ) throws {
    try withStartingPane(
      pane, script: script, config: config, runtime: runtime,
      {
        $0.session.started = false
        $0.queuedSince = 1_000
        $0.queuedTrigger = .open
        $0.jumpedAt = 2_000
      }, body)
  }

  private func launches(_ service: Service, of id: String = "s1") throws -> Int {
    try service.queue.sync { try service.store.events(session: id).filter { $0.kind == "started" }.count }
  }

  private func recordedStarts(_ service: Service) throws -> [Int64] {
    try service.queue.sync { try service.store.sessionStarts(since: 0, kind: .work) }
  }

  /// A status of 143 is what the host's timeout gives.
  @Test(.timeLimit(.minutes(1)), arguments: ClaudePane.allCases)
  func aStartWhoseTmuxCommandGotNoAnswerKeepsItsPlace(pane: ClaudePane) throws {
    try withQueuedStart(pane, script: "exit 143") { service, _ in
      service.queue.sync { service.runQueuedStarts(now: nowMs()) }

      let e = try entry(service)
      #expect(e.queuedSince == 1_000)
      #expect(e.queuedTrigger == .open)
      #expect(e.jumpedAt == 2_000)
      #expect(try launches(service) == 0)
      #expect(service.queue.sync { service.claudeState("s1") } == .unknown, "sbd would try again on the same read")
    }
  }

  /// No message waits for the session, so only its place in the queue starts it later.
  @Test(.timeLimit(.minutes(1)))
  func aStartWhoseGitGaveNoAnswerKeepsItsPlace() throws {
    try withQueuedStart(.missing, script: "exit 0") { service, facts in
      let work = "\(facts.home)/work"
      let site = try service.remoteSite(.host("mini"))
      service.gitStalls.record(
        SitePath(work, at: site), command: "remote -v", seconds: RemoteSite.commandSeconds, now: nowMs())
      service.queue.sync {
        service.entries["s1"]?.session.startRepositories = Box(
          StartRepositories(folder: work, names: ["Acme/Ledger"]))
        service.runQueuedStarts(now: nowMs())
      }

      let e = try entry(service)
      #expect(e.queuedSince == 1_000)
      #expect(e.queuedTrigger == .open)
      #expect(e.unansweredStart?.unsent == true)
      #expect(try launches(service) == 0)
    }
  }

  /// The link stays up and no session of the site has started, so only the queued start makes sbd read the host.
  @Test(.timeLimit(.minutes(1)))
  func aStartWhoseAnswerGotLostRunsAfterTheNextReadOnTheSameConnection() throws {
    try withQueuedStart(.missing, script: noAnswer) { service, facts in
      service.queue.sync { service.runQueuedStarts(now: nowMs()) }
      #expect(try launches(service) == 0)

      try answerAndRead(service, facts)
      service.queue.sync { service.runQueuedStarts(now: nowMs()) }
      #expect(try launches(service) == 0, "the start didn't wait before its next try on the same connection")
      service.queue.sync { service.runQueuedStarts(now: nowMs() + Service.relaunchRetryMs) }

      #expect(try entry(service).queuedSince == nil)
      #expect(try launches(service) == 1)
    }
  }

  /// A try can hold the state queue until its command times out.
  @Test(.timeLimit(.minutes(1)))
  func aStartThatGotNoAnswerWaitsLongerBeforeEachTryOnTheSameConnection() throws {
    try withQueuedStart(.missing, script: "exit 143") { service, facts in
      func planned(at now: Int64, _ change: (inout Service.Entry) -> Void = { _ in }) throws -> [String] {
        try service.queue.sync {
          var read = Service.Snapshot()
          read.taken = nowMs() + 1_000
          read.connection = facts.epoch
          service.install(read, onSite: .host("mini"))
          let before = try #require(service.entries["s1"])
          defer { service.entries["s1"] = before }
          change(&service.entries["s1"]!)
          return service.livePlan(onHost: "mini", now: now).starts
        }
      }
      service.queue.sync { service.runQueuedStarts(now: nowMs()) }
      let first = try #require(try entry(service).unansweredStart)
      let connection = try #require(first.connection)

      #expect(first.delayMs == Service.relaunchRetryMs)
      #expect(try planned(at: first.at + first.delayMs - 1) == [])
      #expect(try planned(at: first.at + first.delayMs) == ["s1"])
      #expect(try planned(at: first.at + 2) { $0.jumpedAt = first.at + 1 } == ["s1"], "the user asked again")
      #expect(try planned(at: first.at + 1) { $0.unansweredStart?.connection = connection + 1 } == ["s1"])

      service.queue.sync { service.runQueuedStarts(now: first.at + first.delayMs) }
      #expect(try entry(service).unansweredStart?.delayMs == 2 * Service.relaunchRetryMs)
    }
  }

  /// A start that only waits for a slot needs no read of its host each second.
  @Test(.timeLimit(.minutes(1)))
  func aQueuedStartMakesSbdReadTheHostOnlyWhileItsStateIsUnknown() throws {
    try withQueuedStart(.missing, script: "exit 0") { service, _ in
      #expect(!startsRead(service))
      service.queue.sync { service.install(nil, onSite: .host("mini")) }
      #expect(startsRead(service))
    }
  }

  /// The tick starts a read of the host just before it runs the queued starts.
  @Test(.timeLimit(.minutes(1)))
  func aReadThatBeganBeforeTheLostAnswerDecidesNothing() throws {
    try withQueuedStart(.missing, script: "exit 143") { service, facts in
      var early = Service.Snapshot()
      early.taken = nowMs()
      early.connection = facts.epoch
      service.queue.sync {
        service.runQueuedStarts(now: nowMs())
        service.install(early, onSite: .host("mini"))
      }

      #expect(service.queue.sync { service.claudeState("s1") } == .unknown)
    }
  }

  /// A start that fails before tmux runs must not lend its jump to a later automatic start.
  @Test(.timeLimit(.minutes(1)))
  func aStartWhoseFolderIsGoneLeavesTheQueueWithItsJump() throws {
    try withQueuedStart(.missing, script: "exit 0") { service, facts in
      try FileManager.default.removeItem(atPath: "\(facts.home)/work")

      service.queue.sync { service.runQueuedStarts(now: nowMs()) }

      let e = try entry(service)
      #expect(e.queuedSince == nil && e.queuedTrigger == nil && e.jumpedAt == nil)
      #expect(try launches(service) == 0)
    }
  }

  /// tmux answered, so another try would fail the same way.
  @Test(.timeLimit(.minutes(1)), arguments: ClaudePane.allCases)
  func aStartThatTmuxRefusedLeavesTheQueue(pane: ClaudePane) throws {
    try withQueuedStart(pane, script: "echo 'no space for a pane' >&2; exit 1") { service, _ in
      service.queue.sync { service.runQueuedStarts(now: nowMs()) }

      let e = try entry(service)
      #expect(e.queuedSince == nil)
      #expect(try launches(service) == 0)
    }
  }

  /// Claude runs once tmux answered the start. A later command of the start that gets no answer changes nothing.
  @Test(.timeLimit(.minutes(1)))
  func aStartThatTmuxAnsweredCountsWhenALaterCommandGetsNoAnswer() throws {
    try withQueuedStart(.missing, script: "exit 0 ;;\n  *\" update-environment \"*) exit 143") { service, _ in
      service.queue.sync { service.runQueuedStarts(now: nowMs()) }

      let e = try entry(service)
      #expect(e.queuedSince == nil)
      #expect(try launches(service) == 1)
    }
  }

  /// The first read after a lost answer can show the pane before claude's process. The session then holds its own
  /// slot, so its start neither runs again nor takes a slot from another session.
  @Test(.timeLimit(.minutes(1)))
  func aStartWhosePaneIsStartingWaitsAndTakesNoOtherSlot() throws {
    try withQueuedStart(.missing, script: "exit 0", config: ["liveCap": 2]) { service, facts in
      var read = Service.Snapshot()
      read.panes = ["s1-claude": live(4_242), "s2-claude": live(4_243)]
      read.claudePids = ["s2": 4_244]
      // The cap could stop s2 for another start, because s2 is live and idle.
      var idle = Service.Entry(session: remoteSession("s2", cwd: "\(facts.home)/work"))
      idle.facts.live = true
      hold(idle, in: service, facts, snapshot: read)

      let plan = service.queue.sync { service.livePlan(onHost: "mini", now: nowMs()) }
      service.queue.sync { service.runQueuedStarts(now: nowMs()) }

      #expect(plan.starts.isEmpty && plan.stops.isEmpty)
      let e = try entry(service)
      #expect(e.queuedSince == 1_000)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aStartWhoseClaudeRunsLeavesTheQueueWithItsJump() throws {
    try withQueuedStart(.missing, script: "exit 0") { service, facts in
      hold(try entry(service), in: service, facts, snapshot: shownRunning)

      service.queue.sync { service.runQueuedStarts(now: nowMs()) }

      let e = try entry(service)
      #expect(e.queuedSince == nil && e.queuedTrigger == nil && e.jumpedAt == nil)
      #expect(try launches(service) == 0)
    }
  }

  /// The host answers the check of the session's folder. The session is unread when sbd next looks at its claude.
  @Test(.timeLimit(.minutes(1)))
  func aStartWhoseHostBecomesUnreadAfterTheFolderCheckKeepsItsPlace() throws {
    let ssh = AnswerHookSSH()
    try withQueuedStart(.missing, script: "exit 0", runtime: ssh.runtime) { service, facts in
      ssh.afterAnswer(to: RemoteShellProtocol.exists("\(facts.home)/work")) {
        makeUnread(service)
      }

      service.queue.sync { service.runQueuedStarts(now: nowMs()) }

      try #require(ssh.ran, "the hook never ran, because the check of the session's folder did not pass")
      let e = try entry(service)
      #expect(e.queuedSince == 1_000)
      #expect(e.queuedTrigger == .open)
      #expect(e.jumpedAt == 2_000)
      #expect(try launches(service) == 0)
      #expect(startCommands(facts) == 0)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func aClaudeThatRunsOrStartsIsAlreadyRunning(hasProcess: Bool) throws {
    try withQueuedStart(.missing, script: "exit 0") { service, facts in
      var read = shownRunning
      if !hasProcess { read.claudePids = [:] }
      hold(try entry(service), in: service, facts, snapshot: read)

      let error = #expect(throws: APIError.self) {
        try service.queue.sync { _ = try service.requireStartable("s1") }
      }

      #expect(error.map { "\($0)" } == "s1 is already running")
    }
  }

  /// What happens once the host answered the check of the session's folder.
  enum AfterFolderCheck: CaseIterable {
    case hostBecomesUnread, linkDrops
  }

  /// Only the guard on the claude's state gives this reason. A link that drops makes the folder check throw first.
  @Test(.timeLimit(.minutes(1)), arguments: AfterFolderCheck.allCases)
  func aHostThatIsUnreadAfterTheFolderCheckRefusesTheStartAsUnread(change: AfterFolderCheck) throws {
    let ssh = AnswerHookSSH()
    try withQueuedStart(.missing, script: "exit 0", runtime: ssh.runtime) { service, facts in
      ssh.afterAnswer(to: RemoteShellProtocol.exists("\(facts.home)/work")) {
        switch change {
        case .hostBecomesUnread: makeUnread(service)
        case .linkDrops: service.sites.link(.host("mini"))?.disconnect()
        }
      }

      let error = #expect(throws: HostUnread.self) {
        try service.queue.sync { _ = try service.requireStartable("s1") }
      }

      try #require(ssh.ran, "the hook never ran, because the check of the session's folder did not pass")
      let fromGuard = error?.why == "sbd lost its read of the host after the check of the folder of s1"
      #expect(fromGuard == (change == .hostBecomesUnread), "\(String(describing: error))")
    }
  }

  /// What sbd knew before a read showed the session's claude running.
  enum Before: CaseIterable {
    case unansweredTry, unsentTry, openOfUnreadHost, directLaunch, alreadyStarted
  }

  /// The answer to the start and claude's SessionStart can both get lost. The next launch then has to resume.
  @Test(.timeLimit(.minutes(1)), arguments: Before.allCases)
  func aReadThatShowsClaudeRunningSavesTheSessionAsStarted(before: Before) throws {
    try withQueuedStart(.missing, script: "exit 0") { service, facts in
      var queued = try entry(service)
      queued.session.started = before == .alreadyStarted
      if before == .unansweredTry || before == .unsentTry {
        queued.unansweredStart = Service.StartRetry(
          at: 5_000, connection: facts.epoch, delayMs: Service.relaunchRetryMs, unsent: before == .unsentTry)
      }
      if before == .directLaunch { queued.queuedSince = nil }
      let began = nowMs()
      hold(queued, in: service, facts, snapshot: shownRunning)

      service.queue.sync { service.runQueuedStarts(now: nowMs()) }

      let e = try entry(service)
      #expect(e.queuedSince == nil && e.unansweredStart == nil)
      #expect(e.session.started)
      let starts = try recordedStarts(service)
      switch before {
      case .unansweredTry: #expect(starts == [5_000])
      case .unsentTry, .openOfUnreadHost, .directLaunch: #expect(starts.count == 1 && starts[0] >= began, "\(starts)")
      case .alreadyStarted: #expect(starts.isEmpty)
      }
    }
  }

  /// A hook that the host kept while the link was down arrives with the time at which claude started.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func aSessionStartHookSavesTheStartAtTheHooksTime(replayed: Bool) throws {
    try withQueuedStart(.missing, script: "exit 0") { service, _ in
      // A later event of the session raises the time of the replayed one.
      let later = nowMs() - 1_000
      let id = try #require(HostEventID(String(format: "%020lld", 5_000) + "-1-abcd"))
      let payload: JSON = ["hook_event_name": "SessionStart", "session_id": "u-s1"]
      let began = nowMs()

      let recorded = try service.queue.sync {
        try service.hook(
          ["session": "s1", "payload": payload],
          stamp: replayed ? HostEventStamp(id: id, site: .host("mini"), t: later, raisedFrom: 5_000) : nil)
      }

      #expect(recorded != nil)
      #expect(try entry(service).session.started)
      let starts = try recordedStarts(service)
      if replayed {
        #expect(starts == [5_000])
      } else {
        #expect(starts.count == 1 && starts[0] >= began, "\(starts)")
      }
    }
  }

  /// The host never got the command that starts the pane, so sbd still knows that no claude runs, and no claude has the
  /// prompt.
  @Test(.timeLimit(.minutes(1)), arguments: ClaudePane.allCases, Unsent.allCases)
  func aStartThatWasNotSentKeepsThePaneReadAndThePromptOfTheLastLostStart(pane: ClaudePane, unsent: Unsent) throws {
    let ssh = AnswerHookSSH()
    try withQueuedStart(pane, script: "exit 0", runtime: ssh.runtime) { service, facts in
      ssh.beforeSend(where: { $0.contains(pane.command) }) { try unsent.refuse(on: $0) }
      service.queue.sync { service.entries["s1"]?.unansweredLaunchPrompt = "the last prompt" }

      #expect {
        try service.queue.sync { try service.startClaude("s1", prompt: "the next prompt", trigger: .send) }
      } throws: { $0.sentNothingToHost }

      try #require(ssh.ran)
      #expect(try entry(service).unansweredLaunchPrompt == "the last prompt")
      #expect(startCommands(facts) == 0)
      #expect(try launches(service) == 0)
      // A link that is down makes the state unknown whatever sbd read before.
      if unsent == .shellBusy {
        #expect(service.queue.sync { service.claudeState("s1") } == .stopped)
      }
    }
  }

  /// Claude runs once tmux answered. An error of a later command that was not sent must not start it again.
  @Test(.timeLimit(.minutes(1)), arguments: ClaudePane.allCases)
  func aStartThatTmuxAnsweredCountsWhenTheLinkDropsJustAfter(pane: ClaudePane) throws {
    let ssh = AnswerHookSSH()
    try withQueuedStart(pane, script: "exit 0", runtime: ssh.runtime) { service, facts in
      ssh.afterAnswer(where: { $0.contains(pane.command) }) {
        service.sites.link(.host("mini"))?.disconnect()
      }

      service.queue.sync { service.runQueuedStarts(now: nowMs()) }

      try #require(ssh.ran)
      #expect(startCommands(facts) == 1)
      #expect(try entry(service).queuedSince == nil)
      #expect(try launches(service) == 1)
    }
  }

  /// The hook refuses only the first command that creates a pane, so a try of s2's start would create one.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func aBusyShellKeepsBothStartsOfATickAndTriesOnlyTheFirst(inRequestWithTimeLeft: Bool) throws {
    let ssh = AnswerHookSSH()
    try withQueuedStart(.missing, script: "exit 0", runtime: ssh.runtime) { service, facts in
      queueSecond(in: service, facts)
      #expect(service.queue.sync { service.livePlan(onHost: "mini", now: nowMs()).starts } == ["s1", "s2"])
      refuseNextStart(ssh)

      let limit = inRequestWithTimeLeft ? HostReadLimit(seconds: 60) : nil
      service.queue.sync { HostReadLimit.$request.withValue(limit) { service.runQueuedStarts(now: nowMs()) } }

      try #require(ssh.ran)
      let entries = service.queue.sync { service.entries }
      #expect(entries["s1"]?.queuedSince == 1_000)
      #expect(entries["s2"]?.queuedSince == 3_000)
      #expect(entries["s2"]?.unansweredStart == nil, "sbd tried s2's start")
      #expect(service.queue.sync { service.claudeState("s1") } == .stopped)
      #expect(service.queue.sync { service.claudeState("s2") } == .stopped)
      #expect(startCommands(facts) == 0)

      // The next tick tries neither start, although the shell is free and s2 had no try.
      service.queue.sync { service.runQueuedStarts(now: nowMs() + 1_000) }
      #expect(startCommands(facts) == 0)

      // No read of the host comes between the ticks.
      service.queue.sync { service.runQueuedStarts(now: nowMs() + Service.relaunchRetryMs) }

      #expect(try launches(service, of: "s1") == 1)
      #expect(try launches(service, of: "s2") == 1)
    }
  }

  /// Holds the stopped session s2 on the host, in the folder of s1. `facts` are that host's.
  private func holdSecond(
    in service: Service, _ facts: BoxFacts, onHost host: String = "mini", _ change: (inout Service.Entry) -> Void
  ) {
    var second = Service.Entry(session: remoteSession("s2", cwd: "\(facts.home)/work", host: host))
    change(&second)
    hold(second, in: service, facts, onHost: host)
  }

  /// As `holdSecond`, with a queued first start.
  private func queueSecond(in service: Service, _ facts: BoxFacts) {
    holdSecond(in: service, facts) {
      $0.session.started = false
      $0.queuedSince = 3_000
      $0.queuedTrigger = .send
    }
  }

  /// Another command holds the host's shell for the next start of a session whose pane is missing.
  private func refuseNextStart(_ ssh: AnswerHookSSH) {
    ssh.beforeSend(where: { $0.contains(ClaudePane.missing.command) }) { try Unsent.shellBusy.refuse(on: $0) }
  }

  /// s2 had no try of its own, so only the unsent start of s1 holds it.
  @Test(.timeLimit(.minutes(1)))
  func aRequestOfTheUserOrANewConnectionEndsTheHoldAfterAnUnsentStart() throws {
    let ssh = AnswerHookSSH()
    try withQueuedStart(.missing, script: "exit 0", runtime: ssh.runtime) { service, facts in
      queueSecond(in: service, facts)
      refuseNextStart(ssh)
      service.queue.sync { service.runQueuedStarts(now: nowMs()) }
      try #require(ssh.ran)
      let unsent = try #require(service.queue.sync { service.siteStates[.host("mini")]?.unsentStart })
      let connection = try #require(unsent.connection)
      func plansSecond() -> Bool {
        service.queue.sync { service.livePlan(onHost: "mini", now: unsent.at + 2).starts.contains("s2") }
      }

      #expect(!plansSecond())
      service.queue.sync { service.entries["s2"]?.jumpedAt = unsent.at + 1 }
      #expect(plansSecond(), "the user asked for s2 after the unsent start")
      service.queue.sync { service.entries["s2"]?.jumpedAt = nil }
      #expect(!plansSecond())
      service.queue.sync { service.siteStates[.host("mini")]?.unsentStart?.connection = connection + 1 }
      #expect(plansSecond(), "the unsent start was on another connection")

      service.queue.sync { service.runQueuedStarts(now: nowMs() + Service.relaunchRetryMs) }
      #expect(try launches(service, of: "s2") == 1)
      #expect(service.queue.sync { service.siteStates[.host("mini")]?.unsentStart } == nil)
    }
  }

  /// s2 has no queued start, so the tick starts it through `relaunchIfDue`.
  @Test(.timeLimit(.minutes(1)))
  func anUnsentStartAlsoHoldsTheStartForAWaitingMessage() throws {
    let ssh = AnswerHookSSH()
    try withQueuedStart(.missing, script: "exit 0", runtime: ssh.runtime) { service, facts in
      holdSecond(in: service, facts) {
        $0.pending = [Service.QueuedMessage(text: "next", sent: nil)]
        $0.resumeLaunch = .send
      }
      refuseNextStart(ssh)
      service.queue.sync {
        service.runQueuedStarts(now: nowMs())
        // While s1's start is queued, a launch of s2 would only queue behind it.
        service.dropQueuedStart("s1")
      }
      try #require(ssh.ran)

      service.queue.sync { service.relaunchIfDue("s2", now: nowMs() + 1_000) }
      #expect(startCommands(facts) == 0, "the tick tried a start on a host whose last one was not sent")

      service.queue.sync { service.relaunchIfDue("s2", now: nowMs() + Service.relaunchRetryMs) }
      #expect(startCommands(facts) == 1)
    }
  }

  /// Each try can hold the state queue until its command's deadline. The hook refuses only the first try, so another
  /// one would start claude.
  @Test(.timeLimit(.minutes(1)))
  func waitsThatResolveTogetherTryOneStartWhileTheShellIsBusy() throws {
    let ssh = AnswerHookSSH()
    let wait = Wait(id: "w1", kind: .date, until: 1, created: 0)
    try withStartingPane(
      .missing, script: "exit 0", runtime: ssh.runtime, { $0.session.waits = [wait] }
    ) { service, facts in
      holdSecond(in: service, facts) { $0.session.waits = [wait] }
      try service.queue.sync {
        for id in ["s1", "s2"] { try service.store.save(service.entries[id]!.session) }
      }
      func open() -> Int {
        service.queue.sync { service.entries.values.map { $0.session.waits?.count ?? 0 }.reduce(0, +) }
      }
      func queued() -> [Int] { service.queue.sync { ["s1", "s2"].map { service.entries[$0]?.pending.count ?? 0 } } }
      refuseNextStart(ssh)

      try onQueue(service) { service.resolveDueWaits(now: nowMs()) }

      try #require(ssh.ran)
      #expect(startCommands(facts) == 0, "sbd tried the second start")
      #expect(open() == 1, "only the wait whose start was tried stays open")
      #expect(queued().reduce(0, +) == 1)

      try onQueue(service) { service.resolveDueWaits(now: nowMs()) }
      #expect(startCommands(facts) == 0)
      #expect(open() == 0)
      #expect(queued() == [1, 1])

      try onQueue(service) { service.relaunchIfDue("s1", now: nowMs() + Service.relaunchRetryMs) }
      #expect(startCommands(facts) == 1)
    }
  }

  /// The stopped sessions s1 and s2 of the project g1, which a project message or resume reaches in that order. s1 is
  /// on the host mini. s2 is there too, or on `secondHost`, whose tmux is the same script. Both have `pause`.
  private func withStoppedMembers(
    script: String, secondHost: String? = nil, pause: Pause? = nil, config: [String: JSON] = [:],
    runtime: ServiceRuntime = ServiceRuntime(),
    _ body: (Service, BoxFacts) throws -> Void
  ) throws {
    let join = { (e: inout Service.Entry) in
      e.session.group = "g1"
      e.session.pause = pause
    }
    try withStartingPane(.missing, script: script, otherHost: secondHost, config: config, runtime: runtime, join) {
      service, facts in
      let there = try secondHost.map { try ready($0, in: service) } ?? facts
      holdSecond(in: service, there, onHost: secondHost ?? "mini", join)
      try service.queue.sync {
        service.groups["g1"] = SessionGroup(id: "g1", name: "P", created: 1)
        for id in ["s1", "s2"] { try service.store.save(service.entries[id]!.session) }
      }
      try body(service, facts)
    }
  }

  /// Sends "hi" to s1 and s2 as the app does, or by the approval of a card that a session on this Mac opened.
  private func sendToProject(_ service: Service, byCard: Bool = false) throws -> [GroupSend.Result] {
    var request = Request(
      op: "send-group", args: ["group": "g1", "text": "hi", "confirmed": true, "targets": ["s1", "s2"]])
    if byCard {
      let opened = try service.queue.sync {
        let asker = remoteSession("asker", cwd: "/", host: nil)
        try service.store.save(asker)
        service.entries["asker"] = Service.Entry(session: asker)
        return try service.openGroupMessage(
          from: "asker", group: "g1", text: "hi", targets: ["s1", "s2"].map { .init(id: $0, name: $0) })
      }
      let card = try #require(opened.pending)
      request = Request(
        op: "answer", args: ["session": "asker", "card": .number(Double(card)), "behavior": "allow"])
    }
    let response = service.handleOnLargeStack(request)
    try #require(response.ok, "\(response.error ?? "")")
    return try #require(try JSONCoding.convert(response.result, to: GroupSend.self).deliveries)
  }

  private let bothQueued = ["s1", "s2"].map { GroupSend.Result(session: $0, delivery: .queued) }

  /// Expects that the ticks after the host's last read leave each member with one message and one recorded start.
  private func expectTicksStartEachMemberOnce(_ service: Service) throws {
    for _ in 1...2 {
      try onQueue(service) {
        for id in ["s1", "s2"] { service.relaunchIfDue(id, now: nowMs() + 2 * Service.relaunchRetryMs) }
      }
    }
    for id in ["s1", "s2"] {
      let events = try service.queue.sync { try service.store.events(session: id) }
      #expect(events.filter { $0.kind == "sent" }.count == 1, "\(id)")
      #expect(events.filter { ["started", "resumed"].contains($0.kind) }.count == 1, "\(id)")
      #expect(service.queue.sync { service.entries[id]?.pending.map(\.text) } == ["hi"], "\(id)")
    }
  }

  /// The first start outlasts a limit of 2 s.
  private static let slowOnce = "[ -e \"$0.slept\" ] || { : >\"$0.slept\"; /bin/sleep 2.5; }"

  /// The host answers the start of s1 after the request's limit. The limit also covers a member on another host.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true], [String?.none, "other"])
  func aProjectMessageTriesNoStartAfterItsLimit(byCard: Bool, secondHost: String?) throws {
    try withStoppedMembers(script: Self.slowOnce, secondHost: secondHost, config: ["hostReadSeconds": 2]) {
      service, facts in
      #expect(try sendToProject(service, byCard: byCard) == bothQueued)

      #expect(startCommands(facts) == 1, "sbd tried the start of s2 after the limit")
      try expectTicksStartEachMemberOnce(service)
      #expect(startCommands(facts) == 2)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aProjectMessageTriesTheNextMemberAfterABusyShell() throws {
    let ssh = AnswerHookSSH()
    try withStoppedMembers(script: "exit 0", runtime: ssh.runtime) { service, facts in
      refuseNextStart(ssh)

      #expect(try sendToProject(service) == bothQueued)

      try #require(ssh.ran)
      #expect(startCommands(facts) == 1, "sbd didn't try the start of s2")
      try expectTicksStartEachMemberOnce(service)
      #expect(startCommands(facts) == 2)
    }
  }

  /// The lost answer makes the whole host unread, so sbd doesn't try the start of s2 either.
  @Test(.timeLimit(.minutes(1)))
  func aProjectMessageWhoseFirstStartGotNoAnswerWaitsForTheNextRead() throws {
    try withStoppedMembers(script: noAnswer) { service, facts in
      #expect(try sendToProject(service) == bothQueued)
      #expect(startCommands(facts) == 1)

      try answerAndRead(service, facts)

      try expectTicksStartEachMemberOnce(service)
      #expect(startCommands(facts) == 3)
    }
  }

  /// The message uses the limit that its request already has, which passed here, and starts no limit of its own. The
  /// limit doesn't stop the start of a session on this Mac.
  @Test(.timeLimit(.minutes(1)))
  func aProjectMessageKeepsTheLimitOfItsRequest() throws {
    try withStoppedMembers(script: "exit 0") { service, facts in
      let deliveries = try onQueue(service) {
        let local = remoteSession("m1", cwd: "\(facts.home)/work", host: nil)
        try service.store.save(local)
        service.entries["m1"] = Service.Entry(session: local)
        return HostReadLimit.$request.withValue(HostReadLimit(seconds: -1)) {
          service.deliver("hi", to: ["s1", "s2", "m1"])
        }
      }

      #expect(deliveries == bothQueued + [GroupSend.Result(session: "m1", delivery: .resumed)])
      #expect(startCommands(facts) == 0)
    }
  }

  /// Its message is the text that `expectTicksStartEachMemberOnce` expects.
  private let pausedByUser = Pause(by: .you, since: 1, message: "hi")

  private func resumeProject(_ service: Service, message: String? = nil) throws -> [PauseRow] {
    var args: [String: JSON] = ["group": "g1"]
    if let message { args["message"] = .string(message) }
    let response = service.handleOnLargeStack(Request(op: "resume", args: .object(args)))
    try #require(response.ok, "\(response.error ?? "")")
    return try JSONCoding.convert(response.result, to: PauseReport.self).sessions
  }

  private func row(_ id: String, _ result: PauseRow.Result) -> PauseRow {
    PauseRow(session: id, name: id, result: result)
  }

  private func expectStaysPaused(_ row: PauseRow?, _ id: String, in service: Service) throws {
    let row = try #require(row)
    #expect(row.session == id && row.name == id && row.result == .failed, "\(row)")
    #expect(row.error?.contains("stays paused") == true, "\(row)")
    #expect(row.error?.contains("sb resume \(id)") == true, "\(row)")
    try service.queue.sync {
      let e = try #require(service.entries[id])
      #expect(e.session.pause == pausedByUser && e.pending.isEmpty, "\(id)")
      #expect(try service.store.events(session: id, kinds: ["unpaused", "sent"]).isEmpty, "\(id)")
    }
  }

  /// Expects that the pause of the session ended and that its message waits once.
  private func expectResumed(_ id: String, in service: Service) throws {
    try service.queue.sync {
      let e = try #require(service.entries[id])
      #expect(e.session.pause == nil && e.pending.map(\.text) == ["hi"], "\(id)")
      #expect(try service.store.events(session: id, kinds: ["unpaused", "sent"]).count == 2, "\(id)")
    }
  }

  /// The host answers the start of s1 after the request's limit. The limit also covers a member on another host.
  @Test(.timeLimit(.minutes(1)), arguments: [String?.none, "other"])
  func aProjectResumeKeepsThePausesThatItsLimitLeaves(secondHost: String?) throws {
    try withStoppedMembers(
      script: Self.slowOnce, secondHost: secondHost, pause: pausedByUser, config: ["hostReadSeconds": 2]
    ) { service, facts in
      let rows = try resumeProject(service)

      #expect(rows.count == 2 && rows.first == row("s1", .resumed), "\(rows)")
      try expectStaysPaused(rows.last, "s2", in: service)
      try expectResumed("s1", in: service)
      #expect(startCommands(facts) == 1, "sbd tried the start of s2 after the limit")

      #expect(try resumeProject(service) == [row("s1", .skipped), row("s2", .resumed)])
      try expectTicksStartEachMemberOnce(service)
      #expect(startCommands(facts) == 2)
    }
  }

  /// s1 and s2 share a folder, and the hook refuses only the first check of it.
  @Test(.timeLimit(.minutes(1)))
  func aProjectResumeKeepsThePauseWhoseFolderCheckABusyShellRefused() throws {
    let ssh = AnswerHookSSH()
    try withStoppedMembers(script: "exit 0", pause: pausedByUser, runtime: ssh.runtime) { service, facts in
      let check = RemoteShellProtocol.exists("\(facts.home)/work")
      ssh.beforeSend(where: { $0 == check }) { try Unsent.shellBusy.refuse(on: $0) }

      let rows = try resumeProject(service)

      try #require(ssh.ran)
      #expect(rows.count == 2 && rows.last == row("s2", .resumed), "\(rows)")
      try expectStaysPaused(rows.first, "s1", in: service)
      try expectResumed("s2", in: service)
      #expect(startCommands(facts) == 1)

      #expect(try resumeProject(service) == [row("s1", .resumed), row("s2", .skipped)])
      try expectTicksStartEachMemberOnce(service)
      #expect(startCommands(facts) == 2)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aProjectResumeTriesTheNextMemberAfterABusyShellRefusesAStart() throws {
    let ssh = AnswerHookSSH()
    try withStoppedMembers(script: "exit 0", pause: pausedByUser, runtime: ssh.runtime) { service, facts in
      refuseNextStart(ssh)

      #expect(try resumeProject(service) == [row("s1", .resumed), row("s2", .resumed)])

      try #require(ssh.ran)
      for id in ["s1", "s2"] { try expectResumed(id, in: service) }
      #expect(startCommands(facts) == 1, "sbd didn't try the start of s2")
      try expectTicksStartEachMemberOnce(service)
      #expect(startCommands(facts) == 2)
    }
  }

  /// The lost answer makes the whole host unread, so sbd can't end the pause of s2.
  @Test(.timeLimit(.minutes(1)))
  func aProjectResumeWhoseFirstStartGotNoAnswerKeepsTheNextPause() throws {
    try withStoppedMembers(script: noAnswer, pause: pausedByUser) { service, facts in
      let rows = try resumeProject(service)

      #expect(rows.count == 2 && rows.first == row("s1", .resumed), "\(rows)")
      try expectStaysPaused(rows.last, "s2", in: service)
      try expectResumed("s1", in: service)
      #expect(startCommands(facts) == 1)

      try answerAndRead(service, facts)

      #expect(try resumeProject(service) == [row("s1", .skipped), row("s2", .resumed)])
      try expectTicksStartEachMemberOnce(service)
      #expect(startCommands(facts) == 3)
    }
  }

  /// A later resume of s2 without the message would send the text of its pause.
  @Test(.timeLimit(.minutes(1)))
  func aProjectResumeSaysThatAKeptPauseDidNotGetItsMessage() throws {
    try withStoppedMembers(script: noAnswer, pause: pausedByUser) { service, _ in
      let rows = try resumeProject(service, message: "go on")

      #expect(rows.count == 2 && rows.first == row("s1", .resumed), "\(rows)")
      try expectStaysPaused(rows.last, "s2", in: service)
      let error = try #require(rows.last?.error)
      #expect(error.contains("didn't get this request's message"), "\(error)")
      #expect(error.hasSuffix("sb resume s2 --message \"…\""), "\(error)")
      #expect(service.queue.sync { service.entries["s1"]?.pending.map(\.text) } == ["go on"])
    }
  }

  /// The resume uses the limit that its request already has, which passed here. m1 is on this Mac.
  @Test(.timeLimit(.minutes(1)))
  func aProjectResumeAfterItsLimitResumesOnlyTheMembersOnThisMac() throws {
    let ssh = AnswerHookSSH()
    try withStoppedMembers(script: "exit 0", pause: pausedByUser, runtime: ssh.runtime) { service, facts in
      let result = try onQueue(service) {
        var local = remoteSession("m1", cwd: "\(facts.home)/work", host: nil)
        local.group = "g1"
        local.pause = pausedByUser
        try service.store.save(local)
        service.entries["m1"] = Service.Entry(session: local)
        ssh.beforeSend(where: { _ in true }) { _ in }
        return try HostReadLimit.$request.withValue(HostReadLimit(seconds: -1)) {
          try service.resumeRequest(["group": "g1"], origin: .mac, gone: nil)
        }
      }

      #expect(!ssh.ran, "sbd sent the host a command")
      let rows = try JSONCoding.convert(result, to: PauseReport.self).sessions
      try #require(rows.map(\.session) == ["m1", "s1", "s2"])
      #expect(rows[0] == row("m1", .resumed))
      #expect(service.queue.sync { service.entries["m1"]?.session.pause } == nil)
      for r in rows.dropFirst() { try expectStaysPaused(r, r.session, in: service) }
    }
  }

  /// The process 1 is never signalled, so the stop of a session on this Mac fails with another error.
  @Test(.timeLimit(.minutes(1)), arguments: [nil, "mini"])
  func aPassedLimitRefusesOnlyTheStopOfASessionOnAHost(host: String?) throws {
    try withStoppedMembers(script: "exit 0") { service, facts in
      try onQueue(service) {
        service.entries["m1"] = Service.Entry(session: remoteSession("m1", cwd: facts.home, host: host))
        var read = Service.Snapshot()
        read.taken = nowMs()
        read.connection = facts.epoch
        read.panes[service.paneName("m1", .claude)] = live(1)
        read.claudePids["m1"] = 1
        if host == nil { service.install(read) } else { service.install(read, onSite: .host("mini")) }

        #expect {
          try HostReadLimit.$request.withValue(HostReadLimit(seconds: -1)) { try service.stop("m1", reason: "test") }
        } throws: { "\($0)".contains("reached its limit") == (host != nil) }
      }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aProjectResumeDoesNotReportAPauseThatEndedAsKept() throws {
    let refuseOnce = "[ -e \"$0.refused\" ] || { : >\"$0.refused\"; echo refused >&2; exit 1; }"
    try withStoppedMembers(script: refuseOnce, pause: pausedByUser) { service, facts in
      let rows = try resumeProject(service)

      #expect(rows.map(\.result) == [.failed, .resumed], "\(rows)")
      let error = try #require(rows.first?.error)
      #expect(error.contains("refused") && !error.contains("stays paused"), "\(error)")
      for id in ["s1", "s2"] { try expectResumed(id, in: service) }
      #expect(startCommands(facts) == 2)
    }
  }

  /// The condition of each pause ends in the same tick. The hook refuses only the first command that it matches, so
  /// another try would start claude.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func pausesThatEndTogetherTryOneStartWhileTheShellIsBusy(refusesFolderCheck: Bool) throws {
    let ssh = AnswerHookSSH()
    let pause = Pause(by: .you, since: 1, until: Wait(id: "w1", kind: .date, until: 1, created: 0))
    try withStartingPane(.missing, script: "exit 0", runtime: ssh.runtime, { $0.session.pause = pause }) {
      service, facts in
      holdSecond(in: service, facts) { $0.session.pause = pause }
      try service.queue.sync {
        for id in ["s1", "s2"] { try service.store.save(service.entries[id]!.session) }
      }
      func ended() -> [Service.Entry] {
        service.queue.sync { ["s1", "s2"].compactMap { service.entries[$0] }.filter { $0.session.pause == nil } }
      }
      var checkedAgain = false
      if refusesFolderCheck {
        let check = RemoteShellProtocol.exists("\(facts.home)/work")
        ssh.beforeSend(where: { $0 == check }) { try Unsent.shellBusy.refuse(on: $0) }
        ssh.afterAnswer(to: check) { checkedAgain = true }
      } else {
        refuseNextStart(ssh)
      }

      for _ in 1...2 { try onQueue(service) { service.resolveDueWaits(now: nowMs()) } }

      try #require(ssh.ran)
      #expect(!checkedAgain, "sbd checked a folder behind the same busy shell")
      #expect(startCommands(facts) == 0, "sbd tried the second start")
      #expect(ended().count == (refusesFolderCheck ? 0 : 1))
      #expect(ended().allSatisfy { $0.pending.count == 1 && $0.resumeLaunch == .wait })

      service.queue.sync { service.siteStates[.host("mini")]?.unsentStart?.at -= Service.relaunchRetryMs }
      try onQueue(service) { service.resolveDueWaits(now: nowMs()) }
      #expect(ended().count == 2)
      #expect(startCommands(facts) == (refusesFolderCheck ? 2 : 1))
    }
  }

  /// Holds the host's starts for longer than any test takes.
  private func holdStarts(_ service: Service) {
    service.queue.sync {
      service.noteUnsentStart("s1")
      service.siteStates[.host("mini")]?.unsentStart?.at += 3_600_000
    }
  }

  /// Who ends a pause or resolves a wait while the host's starts are held.
  enum Resolver: CaseIterable {
    case tick, poller, client
  }

  /// The last claude's dead pane is unread, so a start would read it first.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false], Resolver.allCases)
  func onlyAClientsResolveStartsClaudeDuringTheHold(ofPause: Bool, resolver: Resolver) throws {
    let ssh = AnswerHookSSH()
    let wait = Wait(id: "w1", kind: .manual, created: 1, then: .resume)
    try withStartingPane(
      .dead, script: "exit 0", runtime: ssh.runtime,
      {
        $0.facts.lastLaunch = 1
        $0.facts.lastResumeTrigger = .wait
        if ofPause {
          $0.session.pause = Pause(by: .you, since: 1, until: wait)
        } else {
          $0.session.waits = [wait]
        }
      }
    ) { service, facts in
      holdStarts(service)
      ssh.beforeSend(where: { _ in true }) { _ in }
      var limit = resolver == .tick ? nil : HostReadLimit(seconds: 60)
      limit?.isOwn = resolver == .poller

      let result = Result {
        try onQueue(service) {
          try HostReadLimit.$request.withValue(limit) {
            if ofPause {
              _ = try service.resumeOnCondition("s1", wait, outcome: "met")
            } else {
              _ = try service.deliver("s1", "go on", by: .sbd, trigger: .wait)
            }
          }
        }
      }

      let e = try entry(service)
      if resolver == .client {
        try result.get()
        #expect(startCommands(facts) == 1)
      } else {
        #expect(!ssh.ran, "sbd sent the host a command")
        // A held pause stays, and a wait's message waits.
        if ofPause { #expect(throws: HostUnread.self) { try result.get() } } else { try result.get() }
        #expect((e.session.pause != nil) == ofPause)
        #expect(e.pending.count == (ofPause ? 0 : 1))
        #expect(e.resumeLaunch == (ofPause ? nil : .wait))
      }
    }
  }

  /// Another session can also send `sb resume --project`.
  @Test(.timeLimit(.minutes(1)), arguments: [nil, "s2"])
  func aProjectResumeStartsAPausedMemberDuringTheHold(from: String?) throws {
    try withStartingPane(
      .missing, script: "exit 0",
      {
        $0.session.pause = Pause(by: .you, since: 1)
        $0.session.group = "g1"
      }
    ) { service, facts in
      holdSecond(in: service, facts) { _ in }
      try service.queue.sync {
        service.groups["g1"] = SessionGroup(id: "g1", name: "P", created: 1)
        try service.store.save(service.entries["s1"]!.session)
      }
      holdStarts(service)
      var args: [String: JSON] = ["group": "g1"]
      if let from { args.merge(["from": .string(from), "by": "claude"]) { $1 } }

      let report = try onQueue(service) { try service.resumeRequest(.object(args), origin: .mac, gone: nil) }

      #expect(try entry(service).session.pause == nil, "\(report)")
      #expect(startCommands(facts) == 1)
    }
  }

  /// The read of the host that comes first changes no pane.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func thePollersResolveStartsNoClaudeDuringTheHold(ofDependency: Bool) throws {
    try withStartingPane(
      .missing, script: "exit 0",
      {
        $0.session.waits = [Wait(id: "w1", kind: .ci, created: 1, then: .resume)]
        // The dependency's message goes only to a host that may read the PR's repo.
        $0.facts.pr = PullRequest(id: "PR_1", number: 1, url: "https://github.com/o/r/pull/1", repo: "o/r")
      }
    ) { service, facts in
      try service.queue.sync {
        try service.store.save(service.entries["s1"]!.session)
      }
      holdStarts(service)

      if ofDependency {
        let args: JSON = ["session": "s1", "message": "merged", "dependencies": []]
        let response = service.handleOnLargeStack(Request(op: "dependency-resolved", args: args))
        #expect(response.ok, "\(response.error ?? "")")
      } else {
        _ = try service.resolveWait(session: "s1", wait: "w1", outcome: "passed", changedAt: nil, met: true)
        #expect(try entry(service).session.waits?.isEmpty ?? true)
      }

      #expect(startCommands(facts) == 0)
      #expect(try entry(service).pending.count == 1)
    }
  }

  /// With a full live cap, a launch checks the folder before it queues the start. A folder that the host doesn't show
  /// gets a second check.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func aFolderCheckThatWasNotSentHoldsTheHostsStarts(folderExists: Bool) throws {
    let ssh = AnswerHookSSH()
    try withStartingPane(.missing, script: "exit 0", runtime: ssh.runtime, { _ in }) { service, facts in
      let check = RemoteShellProtocol.exists("\(facts.home)/work")
      if !folderExists { try FileManager.default.removeItem(atPath: "\(facts.home)/work") }
      ssh.beforeSend(where: { ($0 == check) == folderExists }) { try Unsent.shellBusy.refuse(on: $0) }

      #expect(throws: HostUnread.self) { try onQueue(service) { _ = try service.requireStartable("s1") } }

      #expect(ssh.ran)
      #expect(service.queue.sync { service.siteHoldsStarts(service.entries["s1"]!, now: nowMs()) })
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func anUnsentStartDelaysTheRelaunchForChangedMCPServers() throws {
    let ssh = AnswerHookSSH()
    try withQueuedStart(.missing, script: "exit 0", runtime: ssh.runtime) { service, facts in
      holdSecond(in: service, facts) { $0.mcpRelaunch = .stopping }
      refuseNextStart(ssh)
      service.queue.sync {
        service.runQueuedStarts(now: nowMs())
        // While s1's start is queued, a launch of s2 would only queue behind it.
        service.dropQueuedStart("s1")
      }
      try #require(ssh.ran)

      service.queue.sync { service.applyMCPChanges(now: nowMs() + 1_000) }
      #expect(startCommands(facts) == 0)
      #expect(service.queue.sync { service.entries["s2"]?.mcpRelaunch } == .stopping)

      service.queue.sync { service.applyMCPChanges(now: nowMs() + Service.relaunchRetryMs) }
      #expect(startCommands(facts) == 1)
      #expect(service.queue.sync { service.entries["s2"]?.mcpRelaunch } == nil)
    }
  }

  /// The host would take the starts now, so the next tick tries both without a delay.
  @Test(.timeLimit(.minutes(1)))
  func aRequestWhoseLimitPassedDelaysNoQueuedStart() throws {
    try withQueuedStart(.missing, script: "exit 0") { service, facts in
      queueSecond(in: service, facts)

      service.queue.sync {
        HostReadLimit.$request.withValue(HostReadLimit(seconds: -1)) { service.runQueuedStarts(now: nowMs()) }
      }

      let entries = service.queue.sync { service.entries }
      #expect(entries["s1"]?.queuedSince == 1_000 && entries["s1"]?.unansweredStart == nil)
      #expect(entries["s2"]?.queuedSince == 3_000 && entries["s2"]?.unansweredStart == nil)
      #expect(startCommands(facts) == 0)

      service.queue.sync { service.runQueuedStarts(now: nowMs()) }
      let started = try ["s1", "s2"].map { try launches(service, of: $0) }
      #expect(started == [1, 1])
    }
  }

  /// No retry can send the folder's path, so the start must not stay in the queue.
  @Test(.timeLimit(.minutes(1)))
  func aStartWhoseFolderHoldsANulLeavesTheQueue() throws {
    try withQueuedStart(.missing, script: "exit 0") { service, facts in
      service.queue.sync {
        service.entries["s1"]?.session.cwd = "\(facts.home)/a\0b"
      }

      service.queue.sync { service.runQueuedStarts(now: nowMs()) }

      let e = try entry(service)
      #expect(e.queuedSince == nil && e.unansweredStart == nil)
      #expect(service.queue.sync { service.claudeState("s1") } == .stopped)
      #expect(startCommands(facts) == 0)
      #expect(try launches(service) == 0)
    }
  }

  /// Each tick would otherwise resolve the condition and try the start again.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func aDueConditionWhoseStartCantBeSentEndsOnce(ofPause: Bool) throws {
    let wait = Wait(id: "w1", kind: .date, until: 1, created: 0, then: .resume)
    try withStartingPane(
      .missing, script: "exit 0",
      {
        $0.session.cwd += "/a\0b"
        if ofPause {
          $0.session.pause = Pause(by: .you, since: 1, until: wait)
        } else {
          $0.session.waits = [wait]
        }
      }
    ) { service, facts in
      try service.queue.sync { try service.store.save(service.entries["s1"]!.session) }

      try onQueue(service) { service.resolveDueWaits(now: nowMs()) }

      let e = try entry(service)
      #expect(e.session.pause == nil)
      #expect(e.session.waits?.isEmpty ?? true)
      #expect(e.pending.count == 1)
      #expect(startCommands(facts) == 0)

      // A correction of the launch input has to reach a later try.
      try onQueue(service) {
        service.relaunchIfDue("s1", now: nowMs() + Service.relaunchRetryMs)
        service.entries["s1"]?.session.cwd = "\(facts.home)/work"
        service.relaunchIfDue("s1", now: nowMs() + 2 * Service.relaunchRetryMaxMs)
      }
      #expect(startCommands(facts) == 1)
    }
  }

  /// The pane's start can go on after a command that was not sent, and change the panes.
  @Test(.timeLimit(.minutes(1)))
  func aStartThatTheHostRefusedIsNotUnsent() throws {
    let ssh = AnswerHookSSH()
    try withStartingPane(.missing, script: "echo refused >&2; exit 1", runtime: ssh.runtime, { _ in }) {
      service, facts in
      ssh.beforeSend(where: { $0.contains("show-environment") }) { try Unsent.shellBusy.refuse(on: $0) }

      #expect(throws: APIError.self) {
        try onQueue(service) {
          try service.site(of: "s1").startPane { terminals in
            _ = try? terminals.run(["show-environment"])
            _ = try terminals.run([ClaudePane.missing.command])
          }
        }
      }

      #expect(ssh.ran)
    }
  }

  /// s1 is first in the plan, because the user opened it. sbd sends no command to a start whose site an earlier
  /// start of the same run left unread, so that start has no try to wait after.
  @Test(.timeLimit(.minutes(1)), arguments: ["s1", "s2"])
  func onlyTheStartThatGotNoAnswerWaitsBeforeItsNextTry(silent: String) throws {
    let script = "case \"$*\" in *\(silent)-claude*) exit 143 ;; esac"
    try withQueuedStart(.missing, script: script) { service, facts in
      let cwd = "\(facts.home)/other"
      try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
      var second = Service.Entry(session: remoteSession("s2", cwd: cwd))
      second.session.started = false
      second.queuedSince = 3_000
      second.queuedTrigger = .send
      hold(second, in: service, facts)
      #expect(service.queue.sync { service.livePlan(onHost: "mini", now: nowMs()).starts } == ["s1", "s2"])

      service.queue.sync { service.runQueuedStarts(now: nowMs()) }

      let entries = service.queue.sync { service.entries }
      let unanswered = try #require(entries[silent])
      #expect(unanswered.queuedSince != nil && unanswered.unansweredStart != nil)
      #expect(try launches(service, of: silent) == 0)
      if silent == "s1" {
        let other = try #require(entries["s2"])
        #expect(other.queuedSince == 3_000 && other.queuedTrigger == .send)
        #expect(other.unansweredStart == nil, "sbd sent s2's start no command")
        #expect(try launches(service, of: "s2") == 0)
        let planned = service.queue.sync {
          var read = Service.Snapshot()
          read.taken = nowMs() + 1_000
          read.connection = facts.epoch
          service.install(read, onSite: .host("mini"))
          return service.livePlan(onHost: "mini", now: nowMs()).starts
        }
        #expect(planned == ["s2"])
      } else {
        #expect(entries["s1"]?.queuedSince == nil)
        #expect(try launches(service, of: "s1") == 1)
      }
    }
  }
}

/// The host can start claude and lose the answer. A caller then sends its message again, so claude must not have the
/// message already (#1257).
@Suite struct RemoteLostStartAnswerTests {
  private static let message = "check the deploy"
  private func withStopped(
    _ pane: ClaudePane = .missing, script: String = noAnswer, runtime: ServiceRuntime = ServiceRuntime(),
    _ change: (inout Service.Entry) -> Void = { _ in }, _ body: (Service, BoxFacts) throws -> Void
  ) throws {
    try withStartingPane(pane, script: script, runtime: runtime, change) { service, facts in
      try service.queue.sync { try service.store.save(service.entries["s1"]!.session) }
      try body(service, facts)
    }
  }

  private func events(_ service: Service, _ kinds: [String]) throws -> [Event] {
    try service.queue.sync { try service.store.events(session: "s1", kinds: kinds) }
  }

  private func launcherPath(_ facts: BoxFacts) -> String { "\(facts.folder)/sessions/s1/claude.sh" }

  private func launcher(_ facts: BoxFacts) throws -> String {
    try String(contentsOfFile: launcherPath(facts), encoding: .utf8)
  }

  /// Gives sbd a read of the host that began at `taken`, which is just now by default.
  private func read(
    _ service: Service, _ facts: BoxFacts, _ snapshot: Service.Snapshot, taken: Int64 = nowMs() + 1
  ) {
    service.queue.sync {
      var read = snapshot
      read.taken = taken
      read.connection = facts.epoch
      service.install(read, onSite: .host("mini"))
    }
  }

  /// Runs the tick on the read that the test gave. A read of its own would show what the stub tmux lists, which is
  /// no pane.
  private func tick(_ service: Service) throws {
    service.queue.sync { service.siteStates[.host("mini")]?.reading = true }
    try service.tickKeepingPanes()
  }

  private func relaunch(_ service: Service) throws {
    try onQueue(service) { service.relaunchIfDue("s1", now: nowMs() + 2 * Service.relaunchRetryMs) }
  }

  /// Resumes the paused session, as a request with `limit` does when that is set.
  private func resumePaused(_ service: Service, message: String? = message, within limit: HostReadLimit? = nil) throws {
    try onQueue(service) {
      try HostReadLimit.$request.withValue(limit) {
        try service.unpause("s1", outcome: nil, message: message, trigger: .resume, by: .you, from: nil)
      }
    }
  }

  private func expectQueuedOnce(_ service: Service, _ facts: BoxFacts) throws {
    #expect(try !launcher(facts).contains(Self.message), "claude may have the message as its prompt")
    let sent = try events(service, ["sent"])
    #expect(sent.map { $0.data["text"]?.string } == [Self.message])
    #expect(sent.map { $0.data["delivery"]?.string } == ["queued"])
    #expect(try entry(service).pending.map(\.text) == [Self.message])
  }

  @Test(.timeLimit(.minutes(1)), arguments: ClaudePane.allCases, [true, false])
  fileprivate func aResumeKeepsItsMessageOnceAndStartsNoSecondClaude(pane: ClaudePane, ran: Bool) throws {
    try withStopped(pane, { $0.session.pause = Pause(by: .you, since: 1) }) { service, facts in
      #expect(throws: HostUnread.self) { try resumePaused(service) }

      try expectQueuedOnce(service, facts)
      #expect(try entry(service).session.pause == nil)
      #expect(service.queue.sync { service.claudeState("s1") } == .unknown, "sbd would start claude on the old read")

      #expect(startCommands(facts) == 1)

      try answer(facts)
      read(service, facts, ran ? shownRunning : pane.snapshot)
      try tick(service)

      #expect(service.queue.sync { service.claudeState("s1") } == (ran ? .running(4_243) : .starting))
      #expect(startCommands(facts) == (ran ? 1 : 2))
      #expect(try events(service, ["started", "resumed"]).count == (ran ? 0 : 1))
      try expectQueuedOnce(service, facts)
    }
  }

  /// In a request with a limit, a resume whose start got no answer succeeds, because its message waits and a second
  /// resume would queue the message again. The tick starts claude. A start that tmux refuses still fails the resume.
  @Test(.timeLimit(.minutes(1)), arguments: ClaudePane.allCases, [false, true])
  fileprivate func aResumeOfARequestSucceedsOnceItsMessageWaitsForTheStart(pane: ClaudePane, refused: Bool) throws {
    let script = refused ? "echo refused >&2; exit 1" : noAnswer
    try withStopped(pane, script: script, { $0.session.pause = Pause(by: .you, since: 1) }) { service, facts in
      let limit = HostReadLimit(seconds: 20)
      if refused {
        #expect {
          try resumePaused(service, within: limit)
        } throws: { "\($0)".contains("refused") && !($0 is HostUnread) }
      } else {
        try resumePaused(service, within: limit)
      }

      #expect(try entry(service).pending.map(\.text) == [Self.message])
      #expect(try events(service, ["sent"]).count == 1)
      #expect(try entry(service).session.pause == nil)
      #expect(try entry(service).resumeLaunch == .resume)
      #expect(startCommands(facts) == 1)
      guard !refused else { return }

      try answer(facts)
      read(service, facts, pane.snapshot)
      try tick(service)

      #expect(startCommands(facts) == 2)
      try expectQueuedOnce(service, facts)
    }
  }

  /// Sends the message as a request whose limit has 20 s left.
  private func sendWithinLimit(_ service: Service) throws -> Delivery {
    try onQueue(service) {
      try HostReadLimit.$request.withValue(HostReadLimit(seconds: 20)) {
        try service.deliver("s1", Self.message, by: .you, trigger: .send).delivery
      }
    }
  }

  /// The start can have run although its answer is lost.
  @Test(.timeLimit(.minutes(1)), arguments: ClaudePane.allCases, [true, false])
  fileprivate func aSendOfARequestKeepsItsMessageOnceAndStartsNoSecondClaude(pane: ClaudePane, ran: Bool) throws {
    try withStopped(pane) { service, facts in
      #expect(try sendWithinLimit(service) == .queued)

      try expectQueuedOnce(service, facts)
      #expect(service.queue.sync { service.claudeState("s1") } == .unknown, "sbd would start claude on the old read")
      #expect(startCommands(facts) == 1)

      try answer(facts)
      read(service, facts, ran ? shownRunning : pane.snapshot)
      try tick(service)

      #expect(startCommands(facts) == (ran ? 1 : 2))
      try expectQueuedOnce(service, facts)
    }
  }

  /// Another command holds the host's shell for longer than a 30 s command of the start may wait, which is 5 s. The
  /// limit has not passed then.
  @Test(.timeLimit(.minutes(1)))
  func aSendOfARequestKeepsItsMessageWhileTheShellIsBusy() throws {
    try withStopped { service, facts in
      try answer(facts)
      let machine = try #require(service.sites.site(.host("mini"))).machine
      let (busy, done) = ("\(facts.home)/busy", DispatchSemaphore(value: 0))
      defer { try? FileManager.default.removeItem(atPath: busy) }
      Thread.detachNewThread {
        _ = try? machine.run(
          "/bin/sh", ["-c", ": >'\(busy)'; while [ -e '\(busy)' ]; do sleep 0.1; done"], env: nil, input: nil,
          timeout: 30)
        done.signal()
      }
      try #require(waitUntil(seconds: 10) { FileManager.default.fileExists(atPath: busy) })

      let delivery = try sendWithinLimit(service)
      try FileManager.default.removeItem(atPath: busy)
      done.wait()

      #expect(delivery == .queued)
      #expect(startCommands(facts) == 0)
      #expect(try entry(service).pending.map(\.text) == [Self.message])
      #expect(try events(service, ["sent"]).count == 1)
    }
  }

  private func reconcile(_ service: Service, _ facts: BoxFacts, _ snapshot: Service.Snapshot) {
    service.queue.sync { service.siteStates[.host("mini")]?.reconciledOn = facts.epoch }
    read(service, facts, snapshot)
  }

  /// A paused session whose last claude exited before its SessionStart. Its facts don't show that claude exited, so
  /// only a read of the host does.
  private func pauseAfterEarlyExit(_ e: inout Service.Entry) {
    e.session.pause = Pause(by: .you, since: 1)
    e.facts.lastLaunch = 1
  }

  /// The host answers the check of the session's folder, and is unread when sbd next looks at its claude (#1313).
  @Test(.timeLimit(.minutes(1)), arguments: ClaudePane.allCases)
  fileprivate func aResumeWhoseHostBecomesUnreadAfterTheFolderCheckKeepsThePause(pane: ClaudePane) throws {
    let ssh = AnswerHookSSH()
    try withStopped(pane, runtime: ssh.runtime, pauseAfterEarlyExit) { service, facts in
      let pause = try #require(try entry(service).session.pause)
      try answer(facts)
      ssh.afterAnswer(to: RemoteShellProtocol.exists("\(facts.home)/work")) { makeUnread(service) }

      #expect(throws: HostUnread.self) { try resumePaused(service, message: nil) }

      try #require(ssh.ran, "the hook never ran, because the check of the session's folder did not pass")
      #expect(try entry(service).session.pause == pause)
      #expect(try entry(service).pending.isEmpty)
      #expect(try events(service, ["unpaused", "sent"]).isEmpty)
      #expect(startCommands(facts) == 0)

      reconcile(service, facts, pane.snapshot)
      try resumePaused(service, message: nil)

      #expect(try entry(service).session.pause == nil)
      #expect(try entry(service).pending.map(\.text) == [pause.resumeText(outcome: nil, override: nil)])
      #expect(startCommands(facts) == 1)
    }
  }

  /// Ending the pause sets the line of the dead pane, which sends the host one more command.
  private func dropAfterThePauseEnds(_ ssh: AnswerHookSSH, _ service: Service) {
    ssh.afterAnswer(where: { $0.contains("remain-on-exit-format") }) { makeUnread(service) }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [nil, message])
  func aResumeWhoseHostBecomesUnreadAfterThePauseEndsStartsClaudeLater(message: String?) throws {
    let ssh = AnswerHookSSH()
    try withStopped(.dead, runtime: ssh.runtime, pauseAfterEarlyExit) { service, facts in
      let pause = try #require(try entry(service).session.pause)
      try answer(facts)
      dropAfterThePauseEnds(ssh, service)

      try resumePaused(service, message: message)

      try #require(ssh.ran, "the hook never ran, because sbd did not set the pane's line")
      let text = pause.resumeText(outcome: nil, override: message)
      #expect(try entry(service).session.pause == nil)
      #expect(try entry(service).pending.map(\.text) == [text])
      #expect(startCommands(facts) == 0)

      reconcile(service, facts, ClaudePane.dead.snapshot)
      try tick(service)

      #expect(startCommands(facts) == 1)
      #expect(try events(service, ["sent"]).map { $0.data["text"]?.string } == [text])
    }
  }

  /// When the host becomes unread during a resume.
  enum Drop: CaseIterable {
    case never
    /// The link closes off the state queue, while sbd records `unpaused`. sbd sends the host no command then.
    case afterThePauseIsCleared
    case whileThePaneLineIsSet
  }

  /// Claude exited at the trust dialog with a launch prompt that it never read, and the dialog's card is still open.
  @Test(.timeLimit(.minutes(1)), arguments: Drop.allCases, [nil, message])
  func aResumeMessageGoesAheadOfAnUnreadLaunchPrompt(drop: Drop, message: String?) throws {
    let ssh = AnswerHookSSH()
    let prompt = "the first prompt"
    try withStopped(.dead, runtime: ssh.runtime, pauseAfterEarlyExit) { service, facts in
      let pause = try #require(try entry(service).session.pause)
      service.queue.sync {
        _ = service.record("s1", "trust_dialog", ["folder": "/tmp", "launch": 1, "prompt": .string(prompt)])
      }
      try #require(try entry(service).facts.startupDialogCard != nil)
      try answer(facts)
      if drop == .whileThePaneLineIsSet { dropAfterThePauseEnds(ssh, service) }
      nonisolated(unsafe) let held = service
      // sbd reads the clock for the `unpaused` event, on the state queue, right after it cleared the pause.
      let clock: @Sendable () -> Int64 = {
        if drop == .afterThePauseIsCleared, held.entries["s1"]?.session.pause == nil { makeUnread(held) }
        return Int64(Date().timeIntervalSince1970 * 1000)
      }

      // The clock reaches only the thread that sets it, so the state queue's block sets it.
      try onQueue(service) {
        try Clock.$source.withValue(clock) {
          try service.unpause("s1", outcome: nil, message: message, trigger: .resume, by: .you, from: nil)
        }
      }

      #expect(ssh.ran == (drop == .whileThePaneLineIsSet))
      let text = pause.resumeText(outcome: nil, override: message)
      #expect(try events(service, ["trust_closed", "sent"]).map(\.kind) == ["trust_closed", "sent"])
      #expect(try entry(service).pending.map(\.text) == [text, prompt])
      #expect(startCommands(facts) == (drop == .never ? 1 : 0))
      guard drop != .never else { return }

      reconcile(service, facts, ClaudePane.dead.snapshot)
      try tick(service)

      #expect(startCommands(facts) == 1)
      #expect(try entry(service).pending.map(\.text) == [text, prompt])
      #expect(try events(service, ["trust_closed", "sent"]).map(\.kind) == ["trust_closed", "sent"])
    }
  }

  /// A claude that the pause never stopped goes on with its work, so it needs no text to continue.
  @Test(.timeLimit(.minutes(1)))
  func aResumeOfARunningClaudeSendsNoTextWhenItsHostBecomesUnread() throws {
    let ssh = AnswerHookSSH()
    func pauseRunning(_ e: inout Service.Entry) {
      e.session.pause = Pause(by: .you, since: 1)
      e.facts.live = true
    }
    try withStopped(.dead, runtime: ssh.runtime, pauseRunning) { service, facts in
      read(service, facts, shownRunning)
      dropAfterThePauseEnds(ssh, service)

      try resumePaused(service, message: nil)

      try #require(ssh.ran, "the hook never ran, because sbd did not set the pane's line")
      let e = try entry(service)
      #expect(e.session.pause == nil)
      #expect(e.pending.isEmpty)
      #expect(e.resumeLaunch == nil)
      #expect(startCommands(facts) == 0)
    }
  }

  /// Claude must not run while the pause comes back, so the message goes into the queue before the start.
  @Test(.timeLimit(.minutes(1)))
  func aResumeWhoseMessageTheStoreRefusesStartsNoClaude() throws {
    let pause = Pause(by: .you, since: 1)
    try withStopped(.missing, { $0.session.pause = pause }) { service, facts in
      try answer(facts)
      try refuseEvents("sent", service.home)

      #expect(throws: (any Error).self) { try resumePaused(service) }

      #expect(try entry(service).session.pause == pause)
      #expect(try entry(service).pending.isEmpty)
      #expect(!FileManager.default.fileExists(atPath: launcherPath(facts)))
      #expect(try events(service, ["started", "resumed"]).isEmpty)
    }
  }

  /// The tick's own start can lose its answer too.
  @Test(.timeLimit(.minutes(1)))
  func aRetryWhoseAnswerIsLostAlsoWaitsForARead() throws {
    try withStopped(.missing, { $0.session.pause = Pause(by: .you, since: 1) }) { service, facts in
      #expect(throws: HostUnread.self) { try resumePaused(service) }
      read(service, facts, .init())

      try relaunch(service)

      #expect(service.queue.sync { service.claudeState("s1") } == .unknown)
      #expect(try entry(service).relaunchFailure != nil)
      try expectQueuedOnce(service, facts)
    }
  }

  enum Sender: CaseIterable { case send, resumeOfAnUnpausedSession }

  /// The sender gets the error and can send the message again.
  @Test(.timeLimit(.minutes(1)), arguments: ClaudePane.allCases, Sender.allCases)
  fileprivate func aSendThatFailsLeavesClaudeWithoutTheMessage(pane: ClaudePane, sender: Sender) throws {
    try withStopped(pane) { service, facts in
      func send() throws {
        try onQueue(service) {
          switch sender {
          case .send: _ = try service.deliver("s1", Self.message, by: .you, trigger: .send)
          case .resumeOfAnUnpausedSession: try service.launch("s1", prompt: Self.message, trigger: .resume)
          }
        }
      }
      #expect(throws: HostUnread.self) { try send() }

      #expect(try !launcher(facts).contains(Self.message))
      #expect(try events(service, ["sent"]).isEmpty)
      #expect(try entry(service).pending.isEmpty)

      try answer(facts)
      read(service, facts, pane.snapshot)
      try send()
      try expectQueuedOnce(service, facts)
    }
  }

  /// A send that fails leaves the wait open, so sbd resolves it again.
  @Test(.timeLimit(.minutes(1)))
  func aMetWaitSendsItsMessageOnce() throws {
    let wait = Wait(id: "w1", kind: .date, until: 1, created: 0)
    try withStopped(.missing, { $0.session.waits = [wait] }) { service, facts in
      func settle() throws { try onQueue(service) { service.resolveDueWaits(now: nowMs()) } }
      try settle()

      #expect(try entry(service).session.waits?.count == 1)
      #expect(try events(service, ["sent"]).isEmpty)
      let launched = try launcher(facts)

      try answer(facts)
      read(service, facts, .init())
      try settle()

      #expect(try entry(service).session.waits?.isEmpty != false)
      let sent = try events(service, ["sent"])
      #expect(sent.count == 1)
      let text = try #require(sent.first?.data["text"]?.string)
      #expect(!launched.contains(text) && !launched.contains("Switchboard:"))
    }
  }

  /// What sbd's last read of the host shows of the pane that the lost start may have made.
  enum Shown: CaseIterable { case noRead, starting, running, stopped }
  enum Waiting: CaseIterable { case nothing, message, resume, queuedStart }

  private var shownStarting: Service.Snapshot {
    var read = Service.Snapshot()
    read.panes = ["s1-claude": live(4_242)]
    return read
  }

  private func loseTheFirstStart(_ service: Service) {
    #expect(throws: HostUnread.self) {
      try onQueue(service) { try service.launch("s1", prompt: nil, trigger: .open) }
    }
  }

  /// No other session makes sbd read the host. Without a read, sbd would refuse every later start there, and it would
  /// miss the exit of a pane that started without claude's report.
  @Test(.timeLimit(.minutes(1)), arguments: Shown.allCases, Waiting.allCases)
  func aSessionThatNeverStartedGetsItsHostReadUntilItsPaneIsStopped(shown: Shown, waiting: Waiting) throws {
    try withStopped(.missing, { $0.session.started = false }) { service, facts in
      loseTheFirstStart(service)
      if shown != .noRead { read(service, facts, shownStarting) }
      try onQueue(service) {
        switch waiting {
        case .nothing: break
        case .message: _ = try service.deliver("s1", Self.message, by: .you, trigger: .send)
        case .resume: service.entries["s1"]?.resumeLaunch = .resume
        case .queuedStart: service.queueStart("s1", trigger: .open)
        }
      }
      if shown == .running { read(service, facts, shownRunning) }
      if shown == .stopped { read(service, facts, .init()) }

      #expect(startsRead(service) == (shown != .stopped))
    }
  }

  /// The pane of the lost start can exit before claude reports its start. The tick then starts claude for the message.
  @Test(.timeLimit(.minutes(1)))
  func aMessageSentWhileTheLostStartsPaneStartsGetsAnotherStart() throws {
    try withStopped(.missing, { $0.session.started = false }) { service, facts in
      loseTheFirstStart(service)
      read(service, facts, shownStarting)
      let delivery = try onQueue(service) {
        try service.deliver("s1", Self.message, by: .you, trigger: .send).delivery
      }
      #expect(delivery == .queued)

      try answer(facts)
      read(service, facts, .init())
      try tick(service)

      #expect(startCommands(facts) == 2)
      #expect(try events(service, ["started", "resumed"]).count == 1)
      try expectQueuedOnce(service, facts)
    }
  }

  /// sbd refuses this start before it runs tmux, so a read that began earlier still shows whether claude runs.
  @Test(.timeLimit(.minutes(1)))
  func aStartRefusedOnAnUnreadHostKeepsTheReadInProgress() throws {
    try withStopped { service, facts in
      let early = nowMs() - 1_000
      service.queue.sync { service.install(nil, onSite: .host("mini")) }

      #expect(throws: HostUnread.self) {
        try onQueue(service) { try service.launch("s1", prompt: nil, trigger: .resume) }
      }

      read(service, facts, .init(), taken: early)
      #expect(service.queue.sync { service.claudeState("s1") } == .stopped)
    }
  }

  /// Nothing sends the first prompt of a new session again, so claude can't get it twice.
  @Test(.timeLimit(.minutes(1)))
  func aNewSessionStillStartsWithItsPrompt() throws {
    try withStopped(.missing, { $0.session.started = false }) { service, facts in
      try answer(facts)

      try onQueue(service) { try service.launch("s1", prompt: Self.message, trigger: .create) }

      #expect(try launcher(facts).contains(Self.message))
      #expect(try entry(service).pending.isEmpty)
    }
  }
}

/// A link at the box's folder, its `sessions`, or a launcher folder would lead the write of claude.sh into the
/// folder that it leads to.
@Suite struct RemoteLauncherLinkTests {
  @Test(.timeLimit(.minutes(1)), arguments: [".sb", ".sb/sessions", ".sb/sessions/s1"])
  func theLauncherWriteRefusesALinkAndWritesNothingWhereItLeads(linked: String) throws {
    try withReadyService { b, service, facts in
      let target = "\(b.home)/elsewhere"
      try replaceWithLink("\(facts.home)/\(linked)", to: target, keeping: "\(b.home)/moved")
      let site = try #require(service.sites.site(.host("mini")))

      #expect(throws: (any Error).self) { try service.writeLauncher("exec claude\n", for: "s1", at: site) }

      #expect(try paths(inside: target).isEmpty)
    }
  }
}

/// The turn check runs `claude agents` on the host through the shell that starts the Claude pane, with the same
/// flags, so both find the same claude.
@Suite struct RemoteTurnCheckShellTests {
  /// A box whose bash finds `sb-rc-claude` only through `.bashrc`, as Ubuntu's `.profile` and `.bashrc` give an
  /// nvm or npm claude. `.bashrc` returns early unless the shell is interactive, and then runs `rcOutput`.
  private func writeRcFiles(_ home: String, rcOutput: String) throws {
    try FileManager.default.createDirectory(atPath: "\(home)/rc-bin", withIntermediateDirectories: true)
    let claude = "\(home)/rc-bin/sb-rc-claude"
    try Data(
      """
      #!/bin/sh
      [ "$1" = agents ] || exit 2
      echo '[{"sessionId":"u-s1","cwd":"/w","status":"idle"}]'

      """.utf8
    ).write(to: URL(fileURLWithPath: claude))
    chmod(claude, 0o755)
    try Data("if [ -f ~/.bashrc ]; then . ~/.bashrc; fi\n".utf8)
      .write(to: URL(fileURLWithPath: "\(home)/.bash_profile"))
    try Data(
      """
      case $- in *i*) ;; *) return ;; esac
      \(rcOutput)
      PATH=$HOME/rc-bin:$PATH

      """.utf8
    ).write(to: URL(fileURLWithPath: "\(home)/.bashrc"))
  }

  /// An interactive shell ignores the SIGTERM of the host's timeout, so a slow rc file ends only with the
  /// SIGKILL 2 s later. The box's `wc`, which builds each answer, then takes 1.5 s more, as a slow round trip
  /// does. The answer still arrives before the local deadline, so the link stays on its connection, and the run
  /// reads as unanswered.
  @Test(.timeLimit(.minutes(1)))
  func aTurnCheckWhoseRcFileOutlastsTheTimeoutKeepsTheLinkAndReadsAsUnanswered() throws {
    try withReadyService(host: ["shell": "/bin/bash", "claude": "sb-rc-claude"]) { b, service, facts in
      try writeRcFiles(facts.home, rcOutput: "/bin/sleep 8")
      let wc = "\(b.home)/box-bin/wc"
      try Data(
        """
        #!/bin/sh
        if [ -f \(shellQuote(b.home))/slow-answer ]; then /bin/sleep 1.5; fi
        exec /usr/bin/wc "$@"

        """.utf8
      ).write(to: URL(fileURLWithPath: wc))
      chmod(wc, 0o755)
      let site = try #require(service.sites.site(.host("mini")))
      try b.set("slow-answer", "")
      defer { try? FileManager.default.removeItem(atPath: "\(b.home)/slow-answer") }

      #expect { try service.agentRows(at: site, seen: 1, timeout: 1) } throws: { $0 is HostUnread }

      #expect(site.link.status.state == .connected)
      #expect(site.link.status.connection == facts.epoch)
      #expect(site.facts?.epoch == facts.epoch)
    }
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      "", #"echo '[{"sessionId":"u-rc","cwd":"/"}]'; echo 'Welcome to mini'; printf 'no newline'"#,
    ])
  func aRemoteTurnCheckFindsTheClaudeThatOnlyTheInteractiveRcFilePutsOnThePath(rcOutput: String) throws {
    try withReadyService(host: ["shell": "/bin/bash", "claude": "sb-rc-claude"]) { _, service, facts in
      try writeRcFiles(facts.home, rcOutput: rcOutput)
      let site = try #require(service.sites.site(.host("mini")))

      let rows = try service.agentRows(at: site, seen: 1, timeout: 15)

      #expect(rows.map(\.id) == ["u-s1"])
      #expect(rows.first?.status == "idle")
    }
  }
}
