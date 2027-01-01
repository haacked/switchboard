import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let mini = SiteKey.host("mini")
private let other = SiteKey.host("other")
private let boxed = SiteKey.box(host: "boxes", session: "b1")

/// The one text for every repository, base, or branch that this Mac can't start on, so that a box learns no reason.
private let cannotStart =
  "this Mac can't start that. Check that the repository is owner/name, that the branch is new, and that the base exists, or name another --base"

private let cooldownMs: Int64 = 600_000

/// This Mac's files with a hook on git. It counts each git command, and `onGit` runs before each one, off the state
/// queue.
private final class GitWatch: Machine, @unchecked Sendable {
  private let machine = LocalMachine()
  private let lock = NSLock()
  private var count = 0
  private var hook: (() throws -> Void)?

  var gitRuns: Int { lock.withLock { count } }

  func onGit(_ body: (() throws -> Void)?) { lock.withLock { hook = body } }

  func run(
    _ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?
  ) throws -> CommandResult {
    if args.first == "-C" {
      let hook = lock.withLock {
        count += 1
        return self.hook
      }
      try hook?()
    }
    return try machine.run(executable, args, env: env, input: input, timeout: timeout)
  }

  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? {
    machine.read(path, from: offset, count: count)
  }
  func size(_ path: String) -> UInt64? { machine.size(path) }
  func exists(_ path: String) -> Bool { machine.exists(path) }
  func isFolder(_ path: String) -> Bool { machine.isFolder(path) }
  func modified(_ path: String) -> Date? { machine.modified(path) }
  func list(_ folder: String) -> [String] { machine.list(folder) }
  func createFolder(_ path: String) throws { try machine.createFolder(path) }
  func signal(_ pid: Int, _ signal: Int32) { machine.signal(pid, signal) }
}

private func onHost(_ id: String, _ host: String?) -> Session {
  var s = Session(id: id, name: "name of \(id)", cwd: "/srv/repo", claudeSessionId: "u-\(id)", created: 5)
  s.host = host
  s.started = true
  return s
}

/// A service and this Mac's checkout of acme/widgets. mini has `m1` to `m4`, other has `o1`, the per-session host boxes
/// has `b1`, and `l1` runs on this Mac.
private struct Bench {
  let service: Service
  let home: Home
  let git: GitWatch
  /// The folder of the checkout, the worktrees, and the account. Its last part is in each of their paths.
  let root: String
  let config: [String: JSON]

  var repo: String { "\(root)/widgets" }
  var trees: String { "\(root)/trees" }
  var account: String { "\(root)/account" }
  var mark: String { (root as NSString).lastPathComponent }

  /// A service on the same home, as after a restart of sbd.
  func restarted() throws -> Bench {
    var runtime = ServiceRuntime()
    runtime.machine = git
    let service = try makeService(home: home, config: config, runtime: runtime)
    for s in try service.store.sessions() { try service.reload(s.id) }
    return Bench(service: service, home: home, git: git, root: root, config: config)
  }

  /// Sends `op` from the `cli` run that sbd placed in the session.
  func send(_ op: String, _ args: [String: JSON], from session: String, on site: SiteKey = mini, pid: Int? = nil)
    throws -> Response
  {
    let pid = pid ?? Int(getpid())
    let caller = Caller.client(pid: pid, auditToken: try ownAuditToken())
    return try HostScopeOpTests.whileRunning(HostScopeOpTests.placed(on: site, in: session), pid: pid, in: service) {
      service.handleOnLargeStack(Request(op: op, args: .object(args)), origin: .remote(site), caller: caller)
    }
  }

  func ask(
    _ branch: String = "robin/new", _ more: [String: JSON] = [:], from session: String = "m1", on site: SiteKey = mini,
    pid: Int? = nil
  ) throws -> Response {
    try send("local-start-ask", askArgs(branch, more), from: session, on: site, pid: pid)
  }

  /// The card id of an ask that must succeed.
  func opened(
    _ branch: String = "robin/new", _ more: [String: JSON] = [:], from session: String = "m1", on site: SiteKey = mini,
    sourceLocation: SourceLocation = #_sourceLocation
  ) throws -> Int {
    let answer = try ask(branch, more, from: session, on: site)
    return try #require(
      answer.result?["pending"]?.int, "the ask opened no card: \(answer.error ?? "\(answer)")",
      sourceLocation: sourceLocation)
  }

  func status(_ card: JSON, from session: String = "m1", on site: SiteKey = mini) throws -> Response {
    try send("local-start-pending", ["card": card], from: session, on: site)
  }

  func events(_ kind: String? = nil) throws -> [Event] {
    try service.queue.sync { try service.store.events() }.filter { kind == nil || $0.kind == kind }
  }

  /// The open cards of the new kind on the session, as this Mac's clients read them.
  func cards(_ session: String = "m1") throws -> [JSON] {
    try service.queue.sync { try (service.entries[session]?.facts.cards ?? []).map { try JSON(encoding: $0) } }
      .filter { $0["kind"] == "localStart" }
  }

  /// Records what an approval, a deny, or an expiry records.
  func decide(_ card: Int, _ decision: String, on session: String = "m1", _ more: [String: JSON] = [:]) {
    let data = more.merging(["card": .number(Double(card)), "decision": .string(decision)]) { $1 }
    service.queue.sync { _ = service.record(session, "local_start_decided", .object(data)) }
  }

  /// Everything that a start would change: the refs, the worktrees, the worktree folders, and the sessions.
  func untouched() throws -> [String] {
    [
      try SwitchboardServiceTests.git(repo, "for-each-ref"),
      try SwitchboardServiceTests.git(repo, "worktree", "list", "--porcelain"),
      (FileManager.default.subpaths(atPath: trees) ?? []).sorted().joined(separator: " "),
      service.queue.sync { service.entries.keys.sorted() }.joined(separator: " "),
    ]
  }
}

private func askArgs(_ branch: String = "robin/new", _ more: [String: JSON] = [:]) -> [String: JSON] {
  ["repository": "acme/widgets", "branch": .string(branch), "prompt": "Fix the login page."].merging(more) { $1 }
}

/// Makes this Mac's checkout. Its own HEAD has a commit that origin lacks, and origin/release has one that main lacks.
/// origin holds the branch `on-the-remote`, which the checkout never fetched.
private func makeCheckout(_ path: String) throws {
  try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
  let script = """
    git init -q -b main . && git commit -q --allow-empty -m first && \(addOfflineOrigin("acme/widgets")) &&
    git push -q "$PWD/.git/origin.git" main && git checkout -q -b release && git commit -q --allow-empty -m release &&
    git push -q "$PWD/.git/origin.git" release && git fetch -q origin && git remote set-head origin main &&
    git -C .git/origin.git update-ref refs/heads/on-the-remote refs/heads/main &&
    git checkout -q main && git branch -q -D release && git commit -q --allow-empty -m unpushed && git tag v1 HEAD
    """
  let p = gitShell(script, in: path)
  p.standardOutput = FileHandle.nullDevice
  try p.run()
  p.waitUntilExit()
  try #require(p.terminationStatus == 0, "the checkout's git exited with \(p.terminationStatus)")
}

private func withBench(_ extra: [String: JSON] = [:], _ body: (Bench) throws -> Void) throws {
  let root = try makeShortTempFolder()
  defer { try? FileManager.default.removeItem(atPath: root) }
  try makeCheckout("\(root)/widgets")
  try FileManager.default.createDirectory(atPath: "\(root)/account", withIntermediateDirectories: true)
  try Data("{}".utf8).write(to: URL(fileURLWithPath: "\(root)/account/.claude.json"))
  let hosts: [String: JSON] = [
    "mini": ["kind": "ssh", "destination": .string(LinkBench.destination)],
    "other": ["kind": "ssh", "destination": "haacked@other.local"],
    "boxes": ["kind": "hogli", "layout": "perSession"],
  ]
  // A start that a missing guard lets through runs no claude or tmux.
  let own: [String: JSON] = [
    "claude": "/usr/bin/true", "tmux": "/usr/bin/true", "sessionNames": ["enabled": false],
    "ssh": .string(LinkBench.stub), "hosts": .object(hosts), "repos": ["acme/widgets": .string("\(root)/widgets")],
    "repoRoots": [], "worktreeRoot": .string("\(root)/trees"), "claudeConfigDirs": [.string("\(root)/account")],
    "env": ["CLAUDE_CONFIG_DIR": .string("\(root)/account")], "claudeArgs": ["--zq-claude-arg"], "model": "zq-model",
    "autoMode": true,
  ]
  let config = offlineConfig.merging(own) { $1 }.merging(extra) { $1 }
  let git = GitWatch()
  var runtime = ServiceRuntime()
  runtime.machine = git
  try withHostService(hosts: hosts, config: config, runtime: runtime) { service, home in
    var sessions = ["m1", "m2", "m3", "m4"].map { onHost($0, "mini") } + [onHost("o1", "other"), onHost("l1", nil)]
    var b1 = onHost("b1", "boxes")
    b1.box = Box(BoxRecord(workspace: "devbox-tester-b1"))
    sessions.append(b1)
    for s in sessions {
      try service.store.save(s)
      service.queue.sync { service.entries[s.id] = Service.Entry(session: s) }
    }
    try body(Bench(service: service, home: home, git: git, root: root, config: config))
  }
}

/// Each file below the folder, by its path.
private func fileContents(_ folder: String) throws -> [String: Data] {
  var files: [String: Data] = [:]
  for path in try FileManager.default.subpathsOfDirectory(atPath: folder) where !isDirectory("\(folder)/\(path)") {
    files[path] = try Data(contentsOf: URL(fileURLWithPath: "\(folder)/\(path)"))
  }
  return files
}

/// Expects a refusal by the op itself, and not by the table that refuses an op it doesn't name.
private func expectRefused(
  _ answer: Response, _ text: String? = nil, sourceLocation: SourceLocation = #_sourceLocation
) {
  #expect(!answer.ok, "\(answer)", sourceLocation: sourceLocation)
  let error = answer.error ?? ""
  #expect(!error.contains("can't run from"), "\(error)", sourceLocation: sourceLocation)
  if let text { #expect(error.contains(text), "\(error)", sourceLocation: sourceLocation) }
}

/// A session on a shared host asks to start a session on this Mac. The ask opens a card and starts nothing.
@Suite struct LocalStartAskTests {
  // MARK: An ask that opens a card

  @Test(.timeLimit(.minutes(1)))
  func anAskOpensOneCardWithTheStoredValuesAndStartsNothing() throws {
    try withBench { b in
      let before = try b.untouched()
      let asked = nowMs()

      let answer = try b.ask(
        "robin/new", ["base": "origin/release", "name": "new work", "model": "sonnet", "planMode": true])

      #expect(answer.ok, "\(answer.error ?? "")")
      let cards = try b.cards()
      let card = try #require(cards.first)
      #expect(cards.count == 1)
      #expect(answer.result == ["pending": card["id"] ?? .null, "decision": "pending"])
      let start = try #require(card["localStart"])
      #expect(
        start["request"] == [
          "repository": "acme/widgets", "branch": "robin/new", "base": "origin/release",
          "prompt": "Fix the login page.", "name": "new work", "model": "sonnet", "mode": "plan",
        ])
      #expect(start["callerName"] == "name of m1")
      #expect(start["host"] == "mini")
      let expires = try #require(start["expires"]?.int.map(Int64.init))
      #expect((asked + 86_400_000...nowMs() + 86_400_000).contains(expires))
      let mac = try #require(start["mac"])
      #expect(mac["checkout"]?.string.map(real) == real(b.repo))
      #expect(mac["worktree"]?.string == "\(b.trees)/widgets/robin/new")
      #expect(mac["baseRef"]?.string == "origin/release")
      #expect(try mac["baseCommit"]?.string == git(b.repo, "rev-parse", "origin/release"))
      #expect(mac["account"]?.string == b.account)
      #expect(mac["model"] == "sonnet")
      #expect(mac["mode"] == "plan")
      #expect(mac["claudeArgs"] == ["--zq-claude-arg"])
      #expect(mac["requestId"]?.string.flatMap(UUID.init(uuidString:)) != nil)
      #expect(try b.events("local_start_proposed").map(\.session) == ["m1"])
      #expect(try b.untouched() == before)
      #expect(b.git.gitRuns > 0)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func anAskWithNoNameModelOrModeStoresWhatThisMacWouldUse() throws {
    try withBench { b in
      _ = try b.opened()

      let start = try #require(try b.cards().first?["localStart"])
      #expect(start["request"]?["name"] == "robin/new")
      #expect(start["request"]?["model"] == nil)
      #expect(start["mac"]?["model"] == "zq-model")
      #expect(start["mac"]?["mode"] == "auto")
    }
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      (true, [:], "auto"), (false, [:], "manual"), (true, ["autoMode": false], "manual"),
      (true, ["planMode": true], "plan"), (false, ["planMode": true], "plan"),
      (true, ["planMode": true, "autoMode": false], "plan"), (false, ["autoMode": true], "auto"),
      (true, ["planMode": false], "auto"), (false, ["planMode": false], "manual"),
    ] as [(Bool, [String: JSON], String)])
  func theCardNamesTheModeThatTheStartWouldUse(setting: Bool, args: [String: JSON], mode: String) throws {
    try withBench(["autoMode": .bool(setting)]) { b in
      _ = try b.opened("robin/new", args)

      #expect(try b.cards().first?["localStart"]?["mac"]?["mode"]?.string == mode)
    }
  }

  /// `sb auto-mode` changes the setting while sbd runs.
  @Test(.timeLimit(.minutes(1)))
  func theCardFollowsAChangeOfTheAutoModeSetting() throws {
    try withBench { b in
      b.service.queue.sync { b.service.defaultAutoMode = false }

      _ = try b.opened()

      #expect(try b.cards().first?["localStart"]?["mac"]?["mode"] == "manual")
    }
  }

  /// A manual launch takes no arguments from the config.
  @Test(.timeLimit(.minutes(1)))
  func aManualStartStoresNoClaudeArguments() throws {
    try withBench { b in
      _ = try b.opened("robin/new", ["autoMode": false])

      #expect(try b.cards().first?["localStart"]?["mac"]?["claudeArgs"] == [])
    }
  }

  /// The user reads a real branch name, and not `origin/HEAD`.
  @Test(.timeLimit(.minutes(1)))
  func theCardNamesTheBranchThatOriginsHeadNames() throws {
    try withBench { b in
      _ = try b.opened()

      #expect(try b.cards().first?["localStart"]?["mac"]?["baseRef"] == "origin/main")
    }
  }

  /// git reads the short name `origin/main` as the local branch or the tag of that name.
  @Test(.timeLimit(.minutes(1)), arguments: ["branch", "tag"])
  func aLocalRefCalledOriginMainDoesNotReplaceTheRemotesBranch(kind: String) throws {
    try withBench { b in
      try git(b.repo, kind, "origin/main", "HEAD")
      let remote = try git(b.repo, "rev-parse", "refs/remotes/origin/main")
      try #require(try git(b.repo, "rev-parse", "HEAD") != remote)

      _ = try b.opened()

      #expect(try b.cards().first?["localStart"]?["mac"]?["baseCommit"]?.string == remote)
    }
  }

  /// Without a base, the start uses origin's default branch as last fetched. The checkout's own HEAD holds a commit
  /// that the user has not pushed.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [(nil, "refs/remotes/origin/main"), ("HEAD", "HEAD"), ("main", "main"), ("v1", "v1")]
      as [(String?, String)])
  func theCardHoldsTheCommitThatTheBaseNamesNow(base: String?, ref: String) throws {
    try withBench { b in
      try #require(try git(b.repo, "rev-parse", "HEAD") != git(b.repo, "rev-parse", "origin/main"))

      _ = try b.opened("robin/new", base.map { ["base": .string($0)] } ?? [:])

      let mac = try #require(try b.cards().first?["localStart"]?["mac"])
      #expect(try mac["baseCommit"]?.string == git(b.repo, "rev-parse", "\(ref)^{commit}"))
      #expect(mac["baseRef"]?.string.map { $0.contains(base ?? "origin") } == true, "\(mac)")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aCallerThatNamesTheSendingSessionIsTaken() throws {
    try withBench { b in _ = try b.opened("robin/new", ["caller": "m1"]) }
  }

  // MARK: Who may ask

  @Test(.timeLimit(.minutes(1)), arguments: [("local-start-ask", askArgs()), ("local-start-pending", ["card": 1])])
  func aRequestFromThisMacIsRefused(op: String, args: [String: JSON]) throws {
    try withBench { b in
      let answer = b.service.handleOnLargeStack(Request(op: op, args: .object(args)))

      expectRefused(answer, "only a session on a remote host asks this")
      let events = try b.events()
      #expect(events.isEmpty)
    }
  }

  /// A process on the box that writes to the forward itself. The `caller` that it names is no proof.
  @Test(.timeLimit(.minutes(1)), arguments: [nil, "m1"] as [String?])
  func aClientThatSbdDidNotPlaceIsRefused(caller: String?) throws {
    try withBench { b in
      let card = try b.opened(from: "m1")
      let before = try b.events()
      let named: [String: JSON] = caller.map { ["caller": .string($0)] } ?? [:]

      for (op, args) in [
        ("local-start-ask", askArgs("robin/second")), ("local-start-pending", ["card": .number(Double(card))]),
      ] {
        let answer = b.service.handleOnLargeStack(
          Request(op: op, args: .object(args.merging(named) { $1 })), origin: .remote(mini))

        expectRefused(answer)
      }
      #expect(try b.events() == before)
    }
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [("m2", "names m2 as its caller, but it runs inside"), ("l1", "not on mini"), ("o1", "not on mini")])
  func anotherSessionAsTheCallerIsRefused(caller: String, refusal: String) throws {
    try withBench { b in
      expectRefused(try b.ask("robin/new", ["caller": .string(caller)]), refusal)
      expectRefused(try b.send("local-start-pending", ["card": 1, "caller": .string(caller)], from: "m1"), refusal)
      #expect(try b.events().isEmpty)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aSessionOnAPerSessionBoxIsRefused() throws {
    try withBench { b in
      let refusal = "a session on a per-session box can't start sessions"
      expectRefused(try b.ask(from: "b1", on: boxed), refusal)
      expectRefused(try b.status(1, from: "b1", on: boxed), refusal)
      #expect(try b.events().isEmpty)
      #expect(b.git.gitRuns == 0)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aSessionThatSbdRemovesIsRefused() throws {
    try withBench { b in
      b.service.queue.sync { _ = b.service.removing.insert("m1") }

      expectRefused(try b.ask())
      #expect(try b.events("local_start_proposed").isEmpty)
      #expect(b.git.gitRuns == 0)
    }
  }

  // MARK: What an ask may name

  /// Each key that the plan refuses by name. sbd refuses it before it reads anything.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      "account", "group", "issue", "wait", "followup", "after", "path", "worktree", "parent", "requestId",
      "manualMode", "host", "by", "insideClaude", "mac",
    ])
  func aKeyThatTheCardDoesNotShowIsRefused(key: String) throws {
    try withBench { b in
      expectRefused(try b.ask("robin/new", [key: "m1"]), "doesn't take \(key)")
      #expect(try b.events().isEmpty)
      #expect(b.git.gitRuns == 0)
    }
  }

  /// The parser refuses these, and the ask must run the parser before git.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      ["prompt": "a\u{202E}b"], ["repository": "~/widgets"], ["branch": "-D"], ["base": "--output=x"], ["model": 7],
      ["autoMode": "false"], ["name": "a\nb"],
    ] as [[String: JSON]])
  func aRequestThatTheCardCannotShowIsRefusedBeforeGitRuns(args: [String: JSON]) throws {
    try withBench { b in
      expectRefused(try b.ask("robin/new", args))
      #expect(try b.events().isEmpty)
      #expect(b.git.gitRuns == 0)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["name", "branch"], [Manager.operatorName, Manager.operatorChatName])
  func aReservedNameIsRefused(key: String, name: String) throws {
    try withBench { b in
      expectRefused(try b.ask("robin/new", [key: .string(name)]), "belongs to")
      #expect(try b.events().isEmpty)
    }
  }

  private enum Unstartable: String, CaseIterable, CustomTestStringConvertible {
    case unknownRepository, checkoutOfAnotherRepository, missingCheckout, missingBase, baseThatIsNoCommit, noOriginHead
    case branchTakenLocally, branchTakenAsAFolder, branchTakenOnTheRemote, remoteThatDoesNotAnswer
    case branchTakenInAnotherCase, branchOfARemoteTrackingName, branchOfATagsName, branchInsideABranch
    case branchThatHoldsABranch, originHeadOfAnotherRemote, originHeadThatTheCardCannotShow

    /// Puts the case in place, and returns the changes to the ask.
    func arrange(_ b: Bench) throws -> [String: JSON] {
      switch self {
      case .unknownRepository: return ["repository": "acme/unknown"]
      case .checkoutOfAnotherRepository: return ["repository": "acme/renamed"]
      case .missingCheckout: return ["repository": "acme/deleted"]
      case .missingBase: return ["base": "no-such-base"]
      case .baseThatIsNoCommit:
        try git(b.repo, "tag", "a-tree", "HEAD^{tree}")
        return ["base": "a-tree"]
      case .noOriginHead: try git(b.repo, "remote", "set-head", "origin", "--delete")
      case .branchTakenLocally: try git(b.repo, "branch", "robin/new")
      case .branchTakenAsAFolder:
        try FileManager.default.createDirectory(
          atPath: "\(b.trees)/widgets/robin/new", withIntermediateDirectories: true)
      case .branchTakenOnTheRemote: return ["branch": "on-the-remote"]
      case .branchTakenInAnotherCase: return ["branch": "Main"]
      case .branchOfARemoteTrackingName: return ["branch": "origin/main"]
      case .branchOfATagsName: return ["branch": "V1"]
      case .branchInsideABranch: return ["branch": "MAIN/fix"]
      case .branchThatHoldsABranch: try git(b.repo, "branch", "Robin/New/x")
      case .originHeadOfAnotherRemote:
        try git(b.repo, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/heads/main")
      case .originHeadThatTheCardCannotShow:
        try git(b.repo, "update-ref", "refs/remotes/origin/ma\u{202E}in", "HEAD")
        try git(b.repo, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/ma\u{202E}in")
      case .remoteThatDoesNotAnswer: try git(b.repo, "remote", "set-url", "origin", "\(b.root)/gone.git")
      }
      return [:]
    }
  }

  /// The box could otherwise tell from the text what this Mac holds.
  @Test(.timeLimit(.minutes(1)), arguments: Unstartable.allCases)
  private func everythingThatThisMacCannotStartGivesTheSameText(_ unstartable: Unstartable) throws {
    try withBench { b in
      var config = b.config
      config["repos"] = [
        "acme/widgets": .string(b.repo), "acme/renamed": .string(b.repo), "acme/deleted": .string("\(b.root)/deleted"),
      ]
      let service = try makeService(home: b.home, config: config)
      let b = Bench(service: service, home: b.home, git: b.git, root: b.root, config: config)
      service.queue.sync { service.entries["m1"] = Service.Entry(session: onHost("m1", "mini")) }
      let args = try unstartable.arrange(b)
      let before = try b.untouched()

      let answer = try b.ask("robin/new", args)

      #expect(!answer.ok)
      #expect(answer.error == cannotStart)
      #expect(!"\(answer)".contains(b.mark), "\(answer)")
      #expect(try b.events().isEmpty)
      #expect(try b.untouched() == before)
    }
  }

  /// How a base names a commit that a partial clone lacks.
  private enum LackedBase: String, CaseIterable, CustomTestStringConvertible {
    case commit, branch, tag, originHead

    /// Puts the case in the clone's git folder, and returns the changes to the ask. git itself could fetch the commit
    /// while it makes a ref, so this writes each ref as a file.
    func arrange(_ gitFolder: String, _ commit: String, tag: String) throws -> [String: JSON] {
      func write(_ ref: String, _ id: String) throws {
        try "\(id)\n".write(toFile: "\(gitFolder)/\(ref)", atomically: true, encoding: .utf8)
      }
      switch self {
      case .commit: return ["base": .string(commit)]
      case .branch: try write("refs/heads/lacked", commit)
      case .tag: try write("refs/tags/lacked", tag)
      case .originHead:
        try write("refs/remotes/origin/main", commit)
        return [:]
      }
      return ["base": "lacked"]
    }
  }

  /// git fetches a commit that a partial clone lacks when it reads the commit, so the host could make this Mac use the
  /// network and write to the clone with no card.
  @Test(.timeLimit(.minutes(1)), arguments: LackedBase.allCases)
  private func aBaseThatAPartialCloneLacksIsNotFetched(_ lacked: LackedBase) throws {
    try withBench { b in
      let gitFolder = "\(b.repo)/.git"
      let upstream = "\(b.root)/upstream"
      try FileManager.default.removeItem(atPath: b.repo)
      try git(b.root, "init", "-q", "-b", "main", upstream)
      try git(upstream, "commit", "-q", "--allow-empty", "-m", "first")
      try git(upstream, "config", "uploadpack.allowFilter", "true")
      try git(upstream, "config", "uploadpack.allowAnySHA1InWant", "true")
      try git(b.root, "clone", "-q", "--filter=blob:none", "file://\(upstream)", b.repo)
      try git(b.repo, "remote", "set-url", "--push", "origin", "https://github.com/acme/widgets.git")
      let commit = try git(upstream, "commit-tree", "-m", "never fetched", "main^{tree}")
      let tagText = "object \(commit)\ntype commit\ntag lacked\ntagger t <t@example.com> 0 +0000\n\nlacked\n"
      try tagText.write(toFile: "\(b.root)/tag", atomically: true, encoding: .utf8)
      let tag = try git(b.repo, "hash-object", "-t", "tag", "-w", "\(b.root)/tag")
      let args = try lacked.arrange(gitFolder, commit, tag: tag)
      let before = try fileContents(gitFolder)

      let answer = try b.ask("robin/new", args)

      #expect(answer.error == cannotStart)
      #expect(try b.events().isEmpty)
      #expect(try fileContents(gitFolder) == before)
      #expect(try b.opened("robin/new", ["base": "main"]) > 0, "the clone itself can't start a session")
      let base = args["base"]?.string ?? "origin/main"
      #expect(try git(b.repo, "rev-parse", "\(base)^{commit}") == commit, "plain git can't fetch the commit")
      #expect(try fileContents(gitFolder) != before)
    }
  }

  // MARK: The card and the store

  @Test(.timeLimit(.minutes(1)))
  func anEventThatTheStoreRefusesOpensNoCardAndFreesTheHost() throws {
    try withBench { b in
      try refuseEvents("local_start_proposed", b.home)

      expectRefused(try b.ask())
      #expect(try b.cards().isEmpty)

      try allowEvents(b.home)
      #expect(try b.opened() > 0)
    }
  }

  /// The store's error can name this Mac's paths.
  @Test(.timeLimit(.minutes(1)))
  func anErrorOfTheStoreStaysOnThisMac() throws {
    try withBench { b in
      try refuseEvents("local_start_proposed", b.home)

      let answer = try b.ask()

      #expect(answer.error == "sbd couldn't read or store the request, so nothing changed. Try again in a minute")
    }
  }

  /// A session on the host can rename itself, and the card shows the name.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      "a\u{202E}b", "a\nHost: trusted", "a\u{1B}[2Jb", " ", "a\u{301}\u{301}\u{301}\u{301}\u{301}",
      String(repeating: "n", count: 101),
    ])
  func aCallerWhoseNameTheCardCannotShowIsRefused(name: String) throws {
    try withBench { b in
      try #require(try b.send("rename", ["session": "m1", "name": .string(name)], from: "m1").ok)
      let runs = b.git.gitRuns

      expectRefused(try b.ask(), "Rename the session")
      #expect(b.git.gitRuns == runs)
      #expect(try b.cards().isEmpty)
    }
  }

  // MARK: Caps

  @Test(.timeLimit(.minutes(1)))
  func anEqualRequestReturnsTheOpenCard() throws {
    try withBench { b in
      let args: [String: JSON] = ["base": "main", "name": "n", "model": "opus", "planMode": true]
      let first = try b.opened("robin/new", args)
      let runs = b.git.gitRuns
      try #require(runs > 0, "the watch counts no git, so an equal count below shows nothing")

      let again = try b.opened("robin/new", args)

      #expect(again == first)
      #expect(try b.events("local_start_proposed").count == 1)
      #expect(b.git.gitRuns == runs)
    }
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      ["branch": "robin/second"], ["prompt": "Something else."], ["base": "main"], ["name": "another"],
      ["model": "opus"], ["planMode": true], ["autoMode": false],
    ] as [[String: JSON]])
  func aDifferentRequestOfTheSameSessionHitsItsCap(change: [String: JSON]) throws {
    try withBench { b in
      _ = try b.opened()
      let runs = b.git.gitRuns
      try #require(runs > 0, "the watch counts no git, so an equal count below shows nothing")

      expectRefused(try b.ask("robin/new", change))
      #expect(try b.cards().count == 1)
      #expect(try b.events("local_start_proposed").count == 1)
      #expect(b.git.gitRuns == runs)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func anEqualRequestOfAnotherSessionGetsItsOwnCard() throws {
    try withBench { b in
      let first = try b.opened(from: "m1")
      let second = try b.opened(from: "m2")

      #expect(first != second)
      #expect(try b.cards("m2").compactMap { $0["id"]?.int } == [second])
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func aHostHasAtMostThreeOpenCards(restarts: Bool) throws {
    try withBench { b in
      for id in ["m1", "m2", "m3"] { _ = try b.opened("robin/\(id)", from: id) }
      let b = restarts ? try b.restarted() : b
      let runs = b.git.gitRuns
      try #require(runs > 0, "the watch counts no git, so an equal count below shows nothing")

      expectRefused(try b.ask("robin/m4", from: "m4"))
      #expect(b.git.gitRuns == runs)
      #expect(try b.cards("m4").isEmpty)

      _ = try b.opened("robin/o1", from: "o1", on: other)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["denied", "expired"], [false, true])
  func aDenyOrAnExpiryStopsTheWholeHostForAWhile(decision: String, restarts: Bool) throws {
    try withBench { b in
      b.decide(try b.opened(), decision)
      let b = restarts ? try b.restarted() : b
      let runs = b.git.gitRuns
      try #require(runs > 0, "the watch counts no git, so an equal count below shows nothing")

      for id in ["m1", "m2"] { expectRefused(try b.ask("robin/\(id)", from: id)) }
      #expect(b.git.gitRuns == runs)
      #expect(try b.events("local_start_proposed").count == 1)

      _ = try b.opened("robin/o1", from: "o1", on: other)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["approved", "failed"])
  func anApprovalOrAFailedStartStopsNoLaterAsk(decision: String) throws {
    try withBench { b in
      b.decide(try b.opened(), decision)

      _ = try b.opened("robin/second")
    }
  }

  /// An approval after a deny doesn't end the wait.
  @Test(.timeLimit(.minutes(1)))
  func aLaterApprovalDoesNotEndTheWait() throws {
    try withBench { b in
      let first = try b.opened(from: "m1")
      let second = try b.opened("robin/m2", from: "m2")
      b.decide(first, "denied")
      b.decide(second, "approved", on: "m2")

      expectRefused(try b.ask("robin/m3", from: "m3"), "denied")
    }
  }

  /// Each refusal says what to do next, and none of them names another session's card.
  @Test(.timeLimit(.minutes(1)))
  func eachRefusalTellsTheSessionToEndItsTurn() throws {
    try withBench { b in
      let own = try b.opened(from: "m1")
      let others = try ["m2", "m3"].map { try b.opened("robin/\($0)", from: $0) }
      let sessionCap = try b.ask("robin/second").error ?? ""
      let hostCap = try b.ask("robin/m4", from: "m4").error ?? ""
      b.decide(own, "denied")
      let cooldown = try b.ask("robin/m4", from: "m4").error ?? ""
      let unplaced =
        b.service.handleOnLargeStack(
          Request(op: "local-start-ask", args: .object(askArgs())), origin: .remote(mini)
        ).error ?? ""

      #expect(sessionCap.contains("--pending \(own)"), "\(sessionCap)")
      #expect(hostCap.contains("3 requests"), "\(hostCap)")
      #expect(cooldown.contains("10 minutes"), "\(cooldown)")
      #expect(unplaced.contains("can't tell which session"), "\(unplaced)")
      for text in [sessionCap, hostCap, cooldown, unplaced] {
        #expect(text.lowercased().contains("end your turn"), "\(text)")
      }
      for id in others { #expect(!hostCap.contains("request \(id)"), "\(hostCap)") }
      #expect(!hostCap.contains("--pending"), "\(hostCap)")
    }
  }

  /// `é` has two spellings that Swift compares as equal. The open card shows only one of them.
  @Test(.timeLimit(.minutes(1)), arguments: ["prompt", "name"])
  func anotherSpellingOfTheSameTextIsAnotherRequest(key: String) throws {
    try withBench { b in
      _ = try b.opened("robin/new", [key: "caf\u{E9}"])

      expectRefused(try b.ask("robin/new", [key: "cafe\u{301}"]), "still waits")
    }
  }

  /// The decision is only in the store, as after a restart.
  @Test(.timeLimit(.minutes(1)), arguments: [(cooldownMs - 60_000, false), (cooldownMs + 60_000, true)])
  func theHostWaitsTenMinutes(since: Int64, opens: Bool) throws {
    try withBench { b in
      _ = try b.service.queue.sync {
        try b.service.store.append(
          Event(
            session: "m2", t: nowMs() - since, kind: "local_start_decided", data: ["card": 1, "decision": "denied"]))
      }

      let answer = try b.ask()

      if opens { #expect(answer.ok, "\(answer.error ?? "")") } else { expectRefused(answer) }
      #expect(try b.cards().count == (opens ? 1 : 0))
    }
  }

  /// The second ask of the host fails at once. It doesn't wait for the first one's git.
  @Test(.timeLimit(.minutes(1)))
  func aHostHasOneAskInFlight() throws {
    try withBench { b in
      let gate = Gate()
      defer { gate.open() }
      b.git.onGit { try gate.pass() }
      let first = Worker { try b.ask("robin/m1", from: "m1") }
      try gate.waitForEntry()
      let runs = b.git.gitRuns

      let second = try b.ask("robin/m2", from: "m2", pid: 2)

      #expect(
        second.error
          == "sbd still checks another request from mini. Ask again in a minute, or tell the user and end your turn")
      #expect(b.git.gitRuns == runs)
      #expect(!first.isDone)
      #expect(try b.ask("robin/o1", from: "o1", on: other, pid: 3).ok)
      gate.open()
      #expect(try first.get().ok)
      #expect(try b.ask("robin/m2", from: "m2").ok, "the first ask kept the host's one slot")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func anAskThatFailedFreesTheHost() throws {
    try withBench { b in
      expectRefused(try b.ask("robin/new", ["repository": "acme/unknown"]))
      expectRefused(try b.ask("robin/new", ["base": "no-such-base"]))

      _ = try b.opened()
    }
  }

  // MARK: What changes while git runs

  private enum Change: String, CaseIterable, CustomTestStringConvertible {
    case leavesTheHost, isGone, isBeingRemoved, getsAHiddenName, hostReachesItsCap, theUserDeniesAnotherCard

    /// It runs on the state queue.
    func make(_ service: Service) {
      switch self {
      case .leavesTheHost: service.entries["m1"] = Service.Entry(session: onHost("m1", nil))
      case .isGone: service.entries["m1"] = nil
      case .isBeingRemoved: service.removing.insert("m1")
      case .getsAHiddenName: service.entries["m1"]!.session.name = "a\u{202E}b"
      case .hostReachesItsCap:
        for id in ["m2", "m3", "m4"] {
          service.record(
            id, "local_start_proposed", .object(localStartData(expires: nowMs() + 86_400_000)))
        }
      case .theUserDeniesAnotherCard:
        service.record("m2", "local_start_decided", ["card": 1, "decision": "denied"])
      }
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: Change.allCases)
  private func aChangeDuringTheGitChecksOpensNoCard(_ change: Change) throws {
    try withBench { b in
      let once = Once()
      b.git.onGit { if once.first() { b.service.queue.sync { change.make(b.service) } } }

      let answer = try b.ask()

      #expect(!once.first(), "the ask ran no git")
      expectRefused(answer)
      #expect(!"\(answer)".contains(b.mark), "\(answer)")
      #expect(try b.events("local_start_proposed").filter { $0.session == "m1" }.isEmpty)
      #expect(try b.cards().isEmpty)
    }
  }

  // MARK: The status

  @Test(.timeLimit(.minutes(1)))
  func theStatusOfAnOpenCardIsPending() throws {
    try withBench { b in
      let card = try b.opened()

      let answer = try b.status(.number(Double(card)))

      #expect(answer.result == ["pending": .number(Double(card)), "decision": "pending"])
    }
  }

  /// A claim only marks the card, so the host still reads pending.
  @Test(.timeLimit(.minutes(1)))
  func theStatusOfAClaimedCardIsPending() throws {
    try withBench { b in
      let card = JSON.number(Double(try b.opened()))
      b.service.queue.sync { _ = b.service.record("m1", "local_start_claimed", ["card": card]) }

      #expect(try b.status(card).result == ["pending": card, "decision": "pending"])
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: localStartDecisions, [false, true])
  func theStatusHoldsTheDecisionAndNothingElse(decision: String, restarts: Bool) throws {
    try withBench { b in
      let card = try b.opened()
      b.decide(card, decision, localStartOutcomeData)
      let b = restarts ? try b.restarted() : b

      let answer = try b.status(.number(Double(card)))

      #expect(answer.result == ["pending": .number(Double(card)), "decision": .string(decision)])
    }
  }

  /// A box could otherwise probe which cards this Mac has.
  @Test(.timeLimit(.minutes(1)))
  func everyCardThatIsNotTheCallersGivesTheSameError() throws {
    try withBench { b in
      let another = try b.opened("robin/m2", from: "m2")
      let elsewhere = try b.opened("robin/o1", from: "o1", on: other)
      let decided = try b.opened("robin/m3", from: "m3")
      b.decide(decided, "approved", on: "m3")
      let (script, note) = b.service.queue.sync {
        let proposal: JSON = [
          "target": "m1", "targetName": "m1", "folder": "/srv/repo", "every": 3_600_000, "command": "git fetch",
          "reason": "r", "expires": .number(Double(nowMs() + 3_600_000)),
        ]
        return (
          Int(b.service.record("m1", "script_proposed", proposal).id),
          Int(b.service.record("m1", "note", ["text": "n"]).id)
        )
      }

      for id in [another, elsewhere, decided, script, note, 999_999, 0, -1] {
        let answer = try b.status(.number(Double(id)))

        #expect(!answer.ok)
        #expect(answer.error == "no request \(id) of yours")
      }
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [JSON.null, "1", 1.5, true, [1], ["id": 1]])
  func aCardThatIsNoNumberIsRefused(card: JSON) throws {
    try withBench { b in expectRefused(try b.status(card)) }
  }

  // MARK: Answers and expiry

  /// The start runs off the state queue, so `Service.answer`, which holds it, takes no answer to this card.
  @Test(.timeLimit(.minutes(1)), arguments: ["allow", "deny"])
  func theAnswerPathOfTheOtherCardsRefusesTheCard(behavior: String) throws {
    try withBench { b in
      let card = try b.opened()
      let before = try b.events()
      let args: JSON = ["session": "m1", "card": .number(Double(card)), "behavior": .string(behavior), "by": "you"]

      #expect(throws: APIError.self) {
        try onQueue(b.service) { try b.service.answer(args, origin: .mac, caller: .inProcess) }
      }

      #expect(try b.events() == before)
      #expect(try b.cards().compactMap { $0["id"]?.int } == [card])
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["allow", "deny"])
  func aHostsAnswerIsRefused(behavior: String) throws {
    try withBench { b in
      let card = try b.opened()
      let before = try b.events()

      let answer = try b.send(
        "answer", ["session": "m1", "card": .number(Double(card)), "behavior": .string(behavior)], from: "m1")

      #expect(answer.error?.contains("only you can answer") == true, "\(answer)")
      #expect(try b.events() == before)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theTickExpiresADueCardAndSkipsAClaimedOneAndALaterOne() throws {
    try withBench { b in
      let ids = b.service.queue.sync {
        [("m1", -1_000), ("m2", -1_000), ("m3", 3_600_000)].map { id, left in
          Int(
            b.service.record(
              id, "local_start_proposed", .object(localStartData(expires: nowMs() + Int64(left)))
            ).id)
        }
      }
      b.service.queue.sync {
        _ = b.service.record("m2", "local_start_claimed", ["card": .number(Double(ids[1]))])
      }

      try b.service.tickKeepingPanes()

      let decided = try b.events("local_start_decided")
      #expect(decided.map(\.session) == ["m1"])
      #expect(decided.first?.data["card"]?.int == ids[0])
      #expect(decided.first?.data["decision"] == "expired")
      #expect(try b.cards("m1").isEmpty)
      #expect(try b.cards("m2").count == 1)
      #expect(try b.cards("m3").count == 1)
    }
  }

  // MARK: What a host reads

  /// The states of a card, in the order that one session can go through them with one card each.
  private static let states = ["pending", "claimed"] + localStartDecisions

  /// Whether the host's `repos` list the session's repo, so that `showsGitHub` is true.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false], states)
  func noReplyToTheHostHoldsAValueOfThisMac(listed: Bool, state: String) throws {
    let host: JSON = [
      "kind": "ssh", "destination": .string(LinkBench.destination), "repos": listed ? ["acme/listed": "~/x"] : [:],
    ]
    try withBench { b in
      var config = b.config
      config["hosts"] = ["mini": host]
      let service = try makeService(home: b.home, config: config)
      let b = Bench(service: service, home: b.home, git: b.git, root: b.root, config: config)
      service.queue.sync {
        var entry = Service.Entry(session: onHost("m1", "mini"))
        entry.facts.pr = PullRequest(
          id: "pr4", number: 4, url: "https://github.com/acme/listed/pull/4", repo: "acme/listed")
        service.entries["m1"] = entry
      }
      try #require(service.queue.sync { service.showsGitHub("m1", to: .remote(mini)) } == listed)
      let card = JSON.number(Double(try b.opened()))
      let mac = try #require(try b.cards().first?["localStart"]?["mac"])
      if state != "pending" {
        service.queue.sync {
          _ = service.record("m1", "local_start_claimed", ["card": card, "later": "zq later field"])
        }
      }
      if localStartDecisions.contains(state) { b.decide(try #require(card.int), state, localStartOutcomeData) }
      let marks =
        [b.mark, "--zq-claude-arg", "zq-model"] + localStartOutcomeMarks
        + ["baseCommit", "requestId"].compactMap { mac[$0]?.string }
      let onMac = service.handleOnLargeStack(Request(op: "events", args: ["full": true])).result?.text ?? ""
      for mark in marks where !localStartOutcomeMarks.contains(mark) {
        #expect(onMac.contains(mark), "this Mac's own events hold no \(mark), so the scan shows nothing")
      }

      for (op, args) in [
        ("get", ["session": "m1"]), ("ls", [:]), ("events", [:]), ("events", ["full": true, "session": "m1"]),
        ("events", ["full": true, "kinds": .array(localStartKinds.map(JSON.string))]),
        ("local-start-pending", ["card": card]),
      ] as [(String, [String: JSON])] {
        let answer = try b.send(op, args, from: "m1")

        #expect(answer.ok, "\(op): \(answer.error ?? "")")
        let text = try JSON(encoding: answer).text
        for mark in marks { #expect(!text.contains(mark), "\(op) shows \(mark): \(text)") }
      }
    }
  }

  /// The host still sees its own open card, and this Mac sees all of it.
  @Test(.timeLimit(.minutes(1)))
  func theHostReadsItsCardWithoutTheMacsPart() throws {
    try withBench { b in
      _ = try b.opened()

      let onMac = b.service.handleOnLargeStack(Request(op: "get", args: ["session": "m1"])).result
      let onHost = try b.send("get", ["session": "m1"], from: "m1").result

      let (whole, shown) = (onMac?["cards"]?.array?.first?["localStart"], onHost?["cards"]?.array?.first?["localStart"])
      #expect(whole?["mac"] != nil)
      #expect(shown?["mac"] == nil)
      #expect(shown?["request"] != nil)
      #expect(shown?["request"] == whole?["request"])
      #expect(onHost?["state"]?.string == AttentionState.needsYou.rawValue)
      #expect(onHost?["reason"] == "approve a session on this Mac: acme/widgets on robin/new")
      #expect(onHost?["triage"]?["ref"] == onMac?["triage"]?["ref"])
      #expect(onHost?["triage"]?["summary"] == onMac?["triage"]?["summary"])
    }
  }

  /// A list of what to keep, so a field that a later stage adds stays on this Mac.
  @Test(.timeLimit(.minutes(1)))
  func eachEventKeepsOnlyTheFieldsThatAHostMayRead() throws {
    try withBench { b in
      b.service.queue.sync {
        var data = localStartData()
        data["later"] = "zq later field"
        _ = b.service.record("m1", "local_start_proposed", .object(data))
        _ = b.service.record("m1", "local_start_claimed", ["card": 1, "later": "zq later field"])
        _ = b.service.record(
          "m1", "local_start_decided",
          .object(localStartOutcomeData.merging(["card": 1, "decision": "approved"]) { $1 }))
      }

      let events = try b.send("events", ["session": "m1", "full": true], from: "m1").result?.array ?? []

      let shown = Dictionary(uniqueKeysWithValues: events.map { ($0["kind"]?.string ?? "", $0["data"]) })
      #expect(shown["local_start_proposed"] == ["expires": 86_400_010])
      #expect(shown["local_start_claimed"] == [:])
      #expect(shown["local_start_decided"] == ["card": 1, "decision": "approved"])
    }
  }
}

/// True for its first caller only.
private final class Once: @unchecked Sendable {
  private let lock = NSLock()
  private var used = false

  func first() -> Bool {
    lock.withLock {
      defer { used = true }
      return !used
    }
  }
}

// MARK: Every op

/// Scans the reply of every op that a host may send for the values that only this Mac may read.
@Suite struct LocalStartReplyScanTests {
  struct Row: Sendable {
    /// The arguments for the run with this number. Each run has its own session, so its own branch.
    var args: @Sendable (Int) -> [String: JSON]
    /// A text of the refusal that the op gives in this bench, or nil for an op that must succeed.
    var refusal: String?
    /// Gives the session what the op needs to succeed. It runs on the state queue.
    var arrange: @Sendable (Service, inout Session) -> Void = { _, _ in }

    init(
      _ args: [String: JSON] = [:], refusal: String? = nil,
      arrange: @escaping @Sendable (Service, inout Session) -> Void = { _, _ in }
    ) {
      self.args = { _ in args }
      self.refusal = refusal
      self.arrange = arrange
    }

    init(_ args: @escaping @Sendable (Int) -> [String: JSON]) { self.args = args }
  }

  private static let own = Row(["session": "m1"])

  /// A row for each op of `HostScope.rules`, written by hand so that a new op needs one.
  static let rows: [String: Row] = [
    "ping": Row(), "ls": Row(), "get": own, "terminals": own, "brief": own,
    // The test records a reply for `reply`, and runs a claude for `stop`.
    "reply": own, "stop": own,
    "screen": Row(["session": "m1", "pane": "claude"]), "shell": Row(["session": "m1", "open": false]), "open": own,
    "resume": Row(["session": "m1", "message": "go on"]), "done": Row(["session": "m1", "done": true]),
    "rename": Row(["session": "m1", "name": "renamed"]), "issue": Row(["session": "m1", "issue": "12"]),
    "note": Row(["session": "m1", "text": "a note"]),
    "remove-note": Row(["session": "m1", "note": "n1"]) {
      $1.notes = [Note(id: "n1", text: "a note", by: .claude, t: 1)]
    },
    // A host's request never counts as the user's, so this op has no reply for a host but its refusal.
    "resolve-note": Row(["session": "m1", "note": "n1"], refusal: "Only you can resolve"),
    "link-add": Row(["session": "m1", "url": "https://example.com/a"]),
    "link-rm": Row(["session": "m1", "link": "l1"]) {
      $1.addedLinks = [ExternalLink(id: "l1", title: "a", url: "https://example.com/a", by: .claude, t: 1)]
    },
    "wait": Row(["session": "m1", "note": "later"]), "clear-wait": own,
    "resolve-wait": Row(["session": "m1", "outcome": "it happened"]) {
      $1.waits = [Wait(id: "w1", kind: .manual, note: "later", created: 1, then: .notify)]
    },
    "events": Row(["full": true]), "send": Row(["session": "m1", "text": "hello"]), "items-sources": Row(),
    "items": Row(["source": "fixture"]), "item": Row(["source": "fixture", "id": "SEC-12"]),
    "summary-set": Row(["session": "m1", "card": ["summary": "a turn"]]),
    "group-show": Row(["session": "m1"]) { service, session in
      service.groups["g1"] = SessionGroup(id: "g1", name: "a project", created: 1)
      session.group = "g1"
    },
    "new": Row(["path": "~", "prompt": "hello"]),
    "spawn": Row { ["repository": "o/n", "branch": .string("b\($0)"), "prompt": "hello"] },
    // The checks of the ask itself are in `LocalStartAskTests`. This bench has no checkout for it.
    "local-start-ask": Row(["repository": "acme/unknown", "branch": "b", "prompt": "p"], refusal: ""),
    "local-start-pending": Row(["card": 999_999], refusal: "of yours"),
  ]

  @Test func everyOpThatAHostMaySendHasARow() {
    #expect(Set(Self.rows.keys) == Set(HostScope.rules.keys))
  }

  private static let marks = localStartMacMarks + localStartOutcomeMarks

  /// mini is ready, and its `m1` gets a card in each state in turn.
  @Test(.timeLimit(.minutes(3)), arguments: rows.keys.sorted())
  func noReplyHoldsAValueOfThisMac(op: String) throws {
    let row = try #require(Self.rows[op])
    let root = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: root) }
    try makeListedCheckout("\(root)/n")
    let items: JSON = [
      "views": [["id": "open", "title": "Open"]], "actions": [],
      "items": [["id": "SEC-12", "title": "Rotate the key"]],
    ]
    try Data(items.text.utf8).write(to: URL(fileURLWithPath: "\(root)/items.json"))
    let config: [String: JSON] = [
      "claude": "/usr/bin/true", "tmux": "/usr/bin/true", "sessionNames": ["enabled": false],
      "extensions": ["fixture": .string("\(root)/items.json")],
    ]
    var host: [String: JSON] = ["repos": ["o/n": .string("\(root)/n")]]
    // `sleep` stands in for the claude that `stop` ends.
    if op == "stop" { host["claude"] = "sleep" }
    try withReadyService(host: host, config: offlineConfig.merging(config) { $1 }) { bench, service, facts in
      if op.hasPrefix("item") {
        // `load` sets the sources, and the read of the file runs later.
        let sources = service.workItemSources(service.config.extensions)
        sources["fixture"]?.refresh(olderThan: 0)
        service.itemSources = sources
      }
      let pid = Int(getpid())
      let caller = Caller.client(pid: pid, auditToken: try ownAuditToken())
      for (number, state) in (["pending", "claimed"] + localStartDecisions).enumerated() {
        if op == "stop" { try bench.setPanes([("m1-claude", try bench.tree().pane, false)]) }
        let card = service.queue.sync {
          var s = onHost("m1", "mini")
          s.cwd = facts.home
          row.arrange(service, &s)
          service.entries["m1"] = Service.Entry(session: s)
          if op == "reply" { service.record("m1", "Stop", ["last_assistant_message": "a reply"]) }
          let id = JSON.number(
            Double(
              service.record("m1", "local_start_proposed", .object(localStartData(expires: nowMs() + 86_400_000))).id))
          if state != "pending" { service.record("m1", "local_start_claimed", ["card": id]) }
          if localStartDecisions.contains(state) {
            service.record(
              "m1", "local_start_decided",
              .object(localStartOutcomeData.merging(["card": id, "decision": .string(state)]) { $1 }))
          }
          return id
        }
        var args = row.args(number)
        // The caller's own card is the status that holds the most.
        if op == "local-start-pending" { args["card"] = card }

        let answer = try HostScopeOpTests.whileRunning(
          HostScopeOpTests.placed(on: .host("mini"), in: "m1"), pid: pid, in: service
        ) {
          service.handleOnLargeStack(
            Request(op: op, args: .object(args)), origin: .remote(.host("mini")), caller: caller)
        }

        if let refusal = row.refusal, op != "local-start-pending" {
          #expect(!answer.ok, "\(state): \(answer)")
          #expect(answer.error?.contains("can't run from") == false, "\(state): \(answer.error ?? "")")
          if !refusal.isEmpty { #expect(answer.error?.contains(refusal) == true, "\(state): \(answer.error ?? "")") }
        } else {
          #expect(answer.ok, "\(state): \(answer.error ?? "")")
        }
        let text = try JSON(encoding: answer).text
        for mark in Self.marks { #expect(!text.contains(mark), "\(op) while \(state) shows \(mark): \(text)") }
      }
    }
  }

  /// Without this, a renamed field in the helper would leave the scan nothing to find.
  @Test(.timeLimit(.minutes(1)))
  func thisMacReadsEachValueThatTheScanLooksFor() throws {
    try withHostService { service, _ in
      service.queue.sync {
        service.entries["m1"] = Service.Entry(session: onHost("m1", "mini"))
        service.record("m1", "local_start_proposed", .object(localStartData()))
        service.record(
          "m1", "local_start_decided", .object(localStartOutcomeData.merging(["card": 1, "decision": "failed"]) { $1 }))
      }

      let text = service.handleOnLargeStack(Request(op: "events", args: ["full": true])).result?.text ?? ""

      for mark in Self.marks { #expect(text.contains(mark), "\(mark)") }
    }
  }
}

/// A checkout of o/n for a `spawn` on mini, which is a folder of this Mac behind the ssh stand-in.
private func makeListedCheckout(_ path: String) throws {
  try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
  let p = gitShell(
    "git init -q -b main . && git commit -q --allow-empty -m first && \(addOfflineOrigin("o/n"))", in: path)
  p.standardOutput = FileHandle.nullDevice
  p.standardError = FileHandle.nullDevice
  try p.run()
  p.waitUntilExit()
  try #require(p.terminationStatus == 0, "git exited with \(p.terminationStatus)")
}
