import Foundation
import SwitchboardCore
import Testing

/// Helpers for the Stage 7 tests: a Codex session's model shell, the launch of one session, and the hook context
/// that a Codex thread got.
extension Instance {
  /// The variables that the Codex model's shell has in the session, which make sb take a command for the agent's.
  /// The session must have reported its thread through SessionStart.
  func codexShell(_ id: String) throws -> [String: String] {
    let thread = try get(id).claudeSessionId
    try #require(!thread.isEmpty, "\(id) has no Codex thread yet")
    return ["SB_SESSION_ID": id, "CODEX_THREAD_ID": thread]
  }

  /// The words of the codex stub's last launch for the session, or nil when codex never launched for it.
  func codexLaunch(of id: String) -> CodexWords? {
    Array(zip(codexEnvironments(), codexLaunches())).last { $0.0["SB_SESSION_ID"] == id }
      .map { CodexWords(words: $0.1) }
  }

  /// The CODEX_HOME of the codex stub's last launch for the session.
  func codexHome(of id: String) -> String? {
    codexEnvironments().last { $0["SB_SESSION_ID"] == id }?["CODEX_HOME"]
  }

  /// The additionalContext of each hook answer that the Codex session's thread got, oldest first.
  func codexContexts(_ id: String) throws -> [String] {
    let thread = try get(id).claudeSessionId
    guard !thread.isEmpty else { return [] }
    return hookOutputs(thread).compactMap { $0["hookSpecificOutput"]?["additionalContext"]?.string }
  }

  /// Sends the session a message and waits for the stub's reply to it.
  func codexTurn(_ id: String, _ text: String) throws {
    try sb("send", id, text)
    try waitFor(id, "the reply to \(text)", timeout: 30) { $0.lastReply == "Done: \(text)" }
  }
}

/// Stage 7: a Codex account through `sb spawn`, and a Codex parent's own children. A Codex parent's spawn and its own
/// `sb new` without an account default to the parent's Codex account.
@Suite(.blocking(timeLimit: .seconds(180))) struct CodexSpawnTests {
  /// How a parent starts a child.
  enum Command: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case spawn, new
    var testDescription: String { rawValue }

    func args(_ sbd: Instance) throws -> [String] {
      switch self {
      case .spawn:
        return ["spawn", "--json", "--repo", "acme/widgets", "--branch", "kid", "--name", "kid", "--prompt", "one"]
      case .new:
        return ["new", "--json", "--name", "kid", "--prompt", "one", try sbd.makeRepo("kid")]
      }
    }
  }

  @Test(arguments: Command.allCases)
  func aCodexParentsChildWithoutAnAccountRunsOnTheParentsCodexAccount(_ command: Command) throws {
    let repos = try Repos()
    let sbd = try Instance.codexInstance(repos)
    let parent = try sbd.idleCodex(try sbd.makeRepo("lead"))

    let r = try sbd.run(try command.args(sbd), env: try sbd.codexShell(parent.id))

    try #require(r.status == 0, "\(r.stderr)")
    let kid = try decode(r.stdout)
    #expect(kid.agent == .codex)
    #expect(kid.account.map(real) == real(sbd.codexHome))
    #expect(kid.parent == parent.id)
    try sbd.waitFor(kid.id, "the child's reply", timeout: 30) { $0.lastReply == "Done: one" }
    #expect(sbd.codexHome(of: kid.id).map(real) == real(sbd.codexHome))
    sbd.expectClaudeNeverRan(in: [sbd.codexHome])
  }

  /// End to end: the Codex parent's model runs sb spawn in its own shell, through the socket-only sandbox profile,
  /// with the variables that Codex sets there and no CLAUDECODE.
  /// A child inherits its parent's Codex folder, which may since hold a Claude login. sbd refuses the folder before it
  /// makes the child's branch and worktree.
  @Test func aChildOfAParentWhoseFolderGainedAClaudeLoginMakesNoWorktree() throws {
    let repos = try Repos()
    let sbd = try Instance.codexInstance(repos)
    let checkout = "\(repos.root)/acme/widgets"
    let parent = try sbd.idleCodex(try sbd.makeRepo("lead"))
    FileManager.default.createFile(atPath: "\(sbd.codexHome)/.claude.json", contents: Data("{}".utf8))

    let r = try sbd.run(
      ["spawn", "--json", "--repo", "acme/widgets", "--branch", "kid", "--prompt", "Go."],
      env: try sbd.codexShell(parent.id))

    #expect(r.status != 0, "sb spawn succeeded: \(r.stdout)")
    #expect(r.stderr.contains("Claude login"), "\(r.stderr)")
    #expect(try !SpawnTests().branchExists(checkout, "kid"))
    #expect(try SpawnTests().worktrees(of: checkout).count == 1)
  }

  @Test func aCodexParentsModelSpawnsACodexChildFromItsShell() throws {
    let repos = try Repos()
    let sbd = try Instance.codexInstance(repos)
    let out = "\(sbd.home.path)/spawn.json"
    try #"""
    "\#(Instance.bin)/sb" spawn --json --repo acme/widgets --branch kid --name kid --prompt one >"\#(out)" 2>"\#(out).err"

    """#.write(toFile: "\(sbd.home.path)/spawn.sh", atomically: true, encoding: .utf8)

    let parent = try sbd.newCodex(try sbd.makeRepo("lead"), prompt: "run spawn")

    try sbd.waitFor(parent.id, "the model's spawn", timeout: 30) { $0.lastReply == "Ran spawn." }
    let printed = (try? String(contentsOfFile: out, encoding: .utf8)) ?? ""
    let errors = (try? String(contentsOfFile: "\(out).err", encoding: .utf8)) ?? ""
    let kid = try #require(try? decode(printed), "sb spawn printed \(printed) \(errors)")
    #expect(kid.agent == .codex)
    #expect(kid.account.map(real) == real(sbd.codexHome))
    #expect(kid.parent == parent.id)
    try sbd.waitFor(kid.id, "the child's reply", timeout: 30) { $0.lastReply == "Done: one" }
  }

  /// An account that the Codex parent names wins over its own.
  @Test func aClaudeAccountThatACodexParentNamesRunsTheChildOnClaude() throws {
    let repos = try Repos()
    let sbd = try Instance.codexInstance(repos)
    let parent = try sbd.idleCodex(try sbd.makeRepo("lead"))

    let kid = try decode(
      sbd.sb(
        ["spawn", "--json", "--repo", "acme/widgets", "--branch", "kid", "--prompt", "one", "--account", "A"],
        env: try sbd.codexShell(parent.id)))

    #expect(kid.agent == .claude)
    #expect(kid.account == sbd.account("A"))
    #expect(kid.parent == parent.id)
    try sbd.waitFor(kid.id, "the child's reply", timeout: 30) { $0.lastReply == "Done: one" }
    #expect(sbd.codexLaunch(of: kid.id) == nil)
  }

  /// A Claude model such as opus would make codex fail, so a Codex child gets -m only for a model that the caller
  /// named.
  @Test func aSpawnedCodexChildGetsAModelOnlyWhenOneIsNamed() throws {
    let repos = try Repos()
    let sbd = try Instance.codexInstance(repos)

    let plain = try decode(
      sbd.sb(
        "spawn", "--json", "--repo", "acme/widgets", "--branch", "plain", "--prompt", "one", "--account",
        Instance.codexName))
    let named = try decode(
      sbd.sb(
        "spawn", "--json", "--repo", "acme/widgets", "--branch", "named", "--prompt", "one", "--account",
        Instance.codexName, "--model", "gpt-test-5"))

    for kid in [plain, named] {
      try sbd.waitFor("\(kid.name)'s codex launch", timeout: 30) { sbd.codexLaunch(of: kid.id) != nil }
    }
    #expect(sbd.codexLaunch(of: plain.id)?.value(after: "-m", "--model") == nil)
    #expect(sbd.codexLaunch(of: named.id)?.value(after: "-m", "--model") == "gpt-test-5")
  }

  /// A spawn on a Codex account that asks for plan mode.
  enum PlanModeSpawn: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case cli, followup, request, mcp
    var testDescription: String { rawValue }
  }

  /// Codex has no plan mode. Each spawn shape refuses it, and a follow-up refuses it when it is added, not when it
  /// starts.
  @Test(arguments: PlanModeSpawn.allCases) func planModeIsRefusedForACodexSpawn(_ shape: PlanModeSpawn) throws {
    let repos = try Repos()
    let sbd = try Instance.codexInstance(repos)
    let checkout = "\(repos.root)/acme/widgets"

    let refusal: String
    switch shape {
    case .cli, .followup:
      let r = try sbd.run(
        [
          "spawn", "--json", "--repo", "acme/widgets", "--branch", "kid", "--prompt", "one", "--account",
          Instance.codexName, "--plan-mode",
        ] + (shape == .followup ? ["--followup"] : []))
      #expect(r.status != 0, "\(r.stdout)")
      refusal = r.stderr
    case .request:
      refusal = failure(
        sbd, "spawn",
        [
          "repository": "acme/widgets", "branch": "kid", "prompt": "one", "account": .string(Instance.codexName),
          "planMode": true,
        ])
    case .mcp:
      let result = try MCPClient(sbd).call(
        "spawn",
        [
          "repository": "acme/widgets", "branch": "kid", "prompt": "one", "account": .string(Instance.codexName),
          "planMode": true,
        ])
      #expect(result.isError, "\(result.text)")
      refusal = result.text
    }

    #expect(refusal.localizedCaseInsensitiveContains("plan mode"), "\(refusal)")
    #expect(try sbd.client.sessions().isEmpty)
    #expect(try sbd.client.call("followup-ls", as: [SessionSummary].self).isEmpty)
    #expect(try !SpawnTests().branchExists(checkout, "kid"))
    #expect(sbd.codexLaunches().isEmpty)
  }
}

/// Manual mode on a Codex account. sbd can't confirm that Codex asks before it acts, so it runs no manual mode session
/// on Codex. Only the `new` and `followup-add` requests take `manualMode`, because `sb` has no flag for it.
@Suite(.blocking(timeLimit: .seconds(180))) struct CodexManualModeTests {
  enum Request: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case new, followup
    var testDescription: String { rawValue }

    var op: String { self == .new ? "new" : "followup-add" }

    func args(_ checkout: String) -> [String: JSON] {
      switch self {
      case .new: ["path": .string(checkout), "worktree": true, "branch": "kid", "prompt": "one"]
      case .followup: ["repository": "acme/widgets", "branch": "kid", "prompt": "one"]
      }
    }
  }

  /// What puts the session on the Codex account.
  enum Choice: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case account, project
    var testDescription: String { rawValue }
  }

  /// A follow-up is refused when it is added, not when it starts. The control is the same request without manual mode.
  @Test(arguments: Request.allCases, Choice.allCases)
  func manualModeIsRefusedOnACodexAccount(_ request: Request, _ choice: Choice) throws {
    let repos = try Repos()
    let sbd = try Instance.codexInstance(repos)
    let checkout = "\(repos.root)/acme/widgets"
    var args = request.args(checkout)
    switch choice {
    case .account: args["account"] = .string(Instance.codexName)
    case .project: args["group"] = .string(try sbd.codexProject().id)
    }

    let refusal = try sbd.expectNoTrace(in: checkout) {
      failure(sbd, request.op, args.merging(["manualMode": true]) { $1 })
    }

    #expect(refusal.contains("Codex") && refusal.contains("manual mode"), "\(refusal)")
    #expect(try sbd.client.call("followup-ls", as: [SessionSummary].self).isEmpty)
    #expect(sbd.codexLaunches().isEmpty)

    let control = try sbd.client.call(request.op, args, as: SessionSummary.self)
    #expect(control.agent == .codex)
  }

  /// An older sbd let a manual mode session start on Codex. The control is the same session's resume before its row
  /// says manual mode.
  @Test func aCodexSessionInManualModeRefusesItsNextLaunch() throws {
    let sbd = try Instance.codexInstance()
    let s = try sbd.idleCodex(try sbd.makeRepo())
    try sbd.stop(s.id)
    try sbd.codexTurn(s.id, "again")
    try sbd.stop(s.id)
    let launches = sbd.codexLaunches().count
    sbd.stopSbd()
    let update = try sbd.sqlite(
      "UPDATE sessions SET json = json_set(json, '$.manualMode', json('true')) WHERE id = '\(s.id)'")
    try #require(update.status == 0, "\(update.stderr)")
    try sbd.startSbd()
    let seen = try sbd.events(s.id).map(\.id).max() ?? 0

    let r = try sbd.run(["send", s.id, "once more"])

    try sbd.waitForRefusal(r, of: s.id, after: seen, containing: "manual mode")
    #expect(sbd.codexLaunches().count == launches)
    sbd.expectClaudeNeverRan(in: [sbd.codexHome])
  }
}

/// Stage 7: the MCP `spawn` tool's `account` parameter takes a Claude or a Codex account.
@Suite(.blocking(timeLimit: .seconds(120))) struct CodexMCPSpawnToolTests {
  @Test func theSpawnToolsAccountParameterNamesBothAgents() throws {
    let sbd = try Instance.codexInstance()
    let mcp = try MCPClient(sbd)

    let tool = try #require(try mcp.tools().first { $0["name"]?.string == "spawn" })
    let properties = try #require(tool["inputSchema"]?["properties"]?.object)
    let text = try #require(properties["account"]?["description"]?.string)

    #expect(text.contains("Claude"), "\(text)")
    #expect(text.contains("Codex"), "\(text)")
  }
}

/// Stage 7: follow-ups on a Codex account. A follow-up stores its agent when it is added, and its start runs codex.
@Suite(.blocking(timeLimit: .seconds(180))) struct CodexFollowupTests {
  @Test func aFollowupOnACodexAccountStartsACodexSessionInItsWorktree() throws {
    let repos = try Repos()
    let sbd = try Instance.codexInstance(repos)

    let f = try add(sbd, ["prompt": "Fix it.", "repository": "acme/widgets", "account": .string(Instance.codexName)])

    #expect(f.agent == .codex)
    #expect(f.account.map(real) == real(sbd.codexHome))
    #expect(f.state == .notStarted)
    let s = try decode(sbd.sb("followup", "start", "--json", f.id))
    #expect(s.id == f.id)
    #expect(s.agent == .codex)
    try sbd.waitFor(f.id, "the follow-up's first turn", timeout: 30) { $0.lastReply == "Done: Fix it." }
    #expect(throws: Never.self) { try sbd.codexThread(in: s.cwd) }
    #expect(sbd.codexHome(of: f.id).map(real) == real(sbd.codexHome))
    #expect(sbd.codexLaunch(of: f.id)?.value(after: "-m", "--model") == nil)
    sbd.expectClaudeNeverRan(in: [sbd.codexHome])
  }

  /// The repo trust check comes before the follow-up's worktree and start, so the follow-up keeps waiting to start and
  /// starts once the user trusts the repo.
  @Test func aFollowupInAnUntrustedRepoKeepsWaitingToStart() throws {
    let repos = try Repos()
    let sbd = try Instance.codexInstance(repos)
    let checkout = "\(repos.root)/acme/widgets"
    let config = "\(sbd.codexHome)/config.toml"
    try CodexRepoTrustTests.toml(.dottedTable, checkout).write(toFile: config, atomically: true, encoding: .utf8)
    let f = try add(sbd, ["prompt": "Fix it.", "repository": "acme/widgets", "account": .string(Instance.codexName)])

    let refused = try sbd.run(["followup", "start", f.id])

    #expect(refused.status != 0, "\(refused.stdout)")
    #expect(refused.stderr.contains("untrusted"), "\(refused.stderr)")
    #expect(sbd.codexLaunches().isEmpty, "\(sbd.codexLaunches())")
    #expect(try sbd.get(f.id).state == .notStarted)
    #expect(try SpawnTests().worktrees(of: checkout).count == 1)

    try "".write(toFile: config, atomically: true, encoding: .utf8)
    try sbd.sb("followup", "start", f.id)

    try sbd.waitFor(f.id, "the follow-up's first turn", timeout: 30) { $0.lastReply == "Done: Fix it." }
  }

  /// A worktree holds its base's files. A base whose config defines the `sb` profile leaves no branch or worktree,
  /// and the follow-up keeps waiting to start.
  @Test func aFollowupOnABaseWhoseConfigDefinesTheProfileKeepsWaitingToStart() throws {
    let repos = try Repos()
    let sbd = try Instance.codexInstance(repos)
    let checkout = "\(repos.root)/acme/widgets"
    try CodexRepoTrustTests.commitProfile(on: "feature", in: checkout)
    let f = try add(sbd, ["prompt": "Fix it.", "repository": "acme/widgets", "account": .string(Instance.codexName)])

    let refused = try sbd.run(["followup", "start", "--base", "feature", f.id])

    #expect(refused.status != 0, "\(refused.stdout)")
    #expect(refused.stderr.contains("defines permissions.sb"), "\(refused.stderr)")
    #expect(sbd.codexLaunches().isEmpty, "\(sbd.codexLaunches())")
    #expect(try sbd.get(f.id).state == .notStarted)
    #expect(try SpawnTests().worktrees(of: checkout).count == 1)

    try sbd.sb("followup", "start", f.id)

    try sbd.waitFor(f.id, "the follow-up's first turn", timeout: 30) { $0.lastReply == "Done: Fix it." }
  }

  /// How a Codex session adds a follow-up.
  enum Adding: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case followupAdd, spawnFollowup
    var testDescription: String { rawValue }

    var args: [String] {
      switch self {
      case .followupAdd: ["followup", "add", "--json", "--repo", "acme/widgets", "Fix it."]
      case .spawnFollowup:
        ["spawn", "--json", "--repo", "acme/widgets", "--branch", "kid", "--prompt", "Fix it.", "--followup"]
      }
    }
  }

  @Test(arguments: Adding.allCases)
  func aFollowupThatACodexParentAddsWithoutAnAccountStoresTheParentsCodexAccount(_ adding: Adding) throws {
    let repos = try Repos()
    let sbd = try Instance.codexInstance(repos)
    let parent = try sbd.idleCodex(try sbd.makeRepo("lead"))

    let r = try sbd.run(adding.args, env: try sbd.codexShell(parent.id))

    try #require(r.status == 0, "\(r.stderr)")
    let f = try decode(r.stdout)
    #expect(f.agent == .codex)
    #expect(f.account.map(real) == real(sbd.codexHome))
    #expect(f.parent == parent.id)
    #expect(f.state == .notStarted)
  }
}

/// H12: a group's account and its sessions run one agent. `group-account` refuses a change of agent while the group
/// has sessions of the other agent, and the refusal names them. The group's chat always runs on Claude, under the
/// active account.
@Suite(.blocking(timeLimit: .seconds(180))) struct CodexGroupAccountTests {
  let guards = CodexAccountGuardTests()
  let groupTests = GroupAccountTests()

  func addGroup(_ sbd: Instance, _ sessions: String...) throws -> GroupSummary {
    try decode(GroupSummary.self, sbd.sb(["group", "add", "--json", "Flags"] + sessions))
  }

  func shown(_ sbd: Instance) throws -> GroupSummary {
    try decode(GroupSummary.self, sbd.sb("group", "account", "--json", "Flags"))
  }

  /// Sets the group's account through sb, and requires that it succeeded.
  func bind(_ sbd: Instance, to account: String) throws {
    let r = try sbd.run(["group", "account", "--json", "Flags", account])
    try #require(r.status == 0, "sb group account Flags \(account) failed: \(r.stderr)")
  }

  /// The refusal of a change of the group's account through sb and through the request. Both must fail.
  func refusals(_ sbd: Instance, _ account: String) throws -> [String] {
    let r = try sbd.run(["group", "account", "--json", "Flags", account])
    #expect(r.status != 0, "sb group account Flags \(account) succeeded: \(r.stdout)")
    let request = failure(sbd, "group-account", ["group": "Flags", "account": .string(account)])
    #expect(request != "no error", "the group-account request to \(account) succeeded")
    return [r.stderr, request]
  }

  @Test func anEmptyGroupTakesACodexAccountHoweverItIsNamed() throws {
    let sbd = try Instance.codexInstance()
    _ = try addGroup(sbd)

    for ref in guards.refs(sbd) {
      try sbd.sb("group", "account", "--json", "Flags", "--clear")
      let r = try sbd.run(["group", "account", "--json", "Flags", ref])
      #expect(r.status == 0, "sb group account Flags \(ref) failed: \(r.stderr)")
      #expect(try shown(sbd).account.map(real) == real(sbd.codexHome), "\(ref)")

      try sbd.sb("group", "account", "--json", "Flags", "--clear")
      let request = try? sbd.client.call(
        "group-account", ["group": "Flags", "account": .string(ref)], as: GroupSummary.self)
      #expect(request?.account.map(real) == real(sbd.codexHome), "\(ref)")
    }
  }

  /// A Claude session of each kind keeps the group on Claude.
  enum ClaudeMember: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case live, stopped, followup
    var testDescription: String { rawValue }

    func make(_ sbd: Instance) throws -> SessionSummary {
      switch self {
      case .live: return try sbd.new(name: "live")
      case .stopped: return try CodexAccountGuardTests().stoppedSession(sbd, on: "A", name: "stopped")
      case .followup: return try add(sbd, ["prompt": "Fix it.", "repository": "acme/widgets", "account": "A"])
      }
    }
  }

  @Test(arguments: ClaudeMember.allCases)
  func aClaudeSessionKeepsTheGroupOffACodexAccountAndIsNamed(_ kind: ClaudeMember) throws {
    let sbd = try Instance.codexInstance()
    let member = try kind.make(sbd)
    _ = try addGroup(sbd, member.id)

    for refusal in try refusals(sbd, Instance.codexName) {
      #expect(refusal.contains(member.id) || refusal.contains(member.name), "\(refusal)")
    }

    #expect(try shown(sbd).account == nil)
    #expect(try sbd.get(member.id).account == member.account)
    sbd.expectClaudeNeverRan(in: [sbd.codexHome])
  }

  @Test func aCodexSessionKeepsTheGroupOffAClaudeAccountAndIsNamed() throws {
    let sbd = try Instance.codexInstance()
    let member = try sbd.newCodex(try sbd.makeRepo(), name: "cxm")
    _ = try addGroup(sbd, member.id)

    for account in ["A", sbd.account("A")] {
      for refusal in try refusals(sbd, account) {
        #expect(refusal.contains(member.id) || refusal.contains(member.name), "\(refusal)")
      }
    }

    #expect(try shown(sbd).account == nil)
    #expect(try sbd.get(member.id).agent == .codex)
  }

  /// A group with sessions of both agents and no account can take neither kind of account. Each refusal names the
  /// sessions of the other agent.
  @Test func aGroupWithSessionsOfBothAgentsTakesNoAccount() throws {
    let sbd = try Instance.codexInstance()
    let claude = try sbd.new(name: "cl")
    let codex = try sbd.newCodex(try sbd.makeRepo(), name: "cxm")
    _ = try addGroup(sbd, claude.id, codex.id)

    for refusal in try refusals(sbd, Instance.codexName) {
      #expect(refusal.contains(claude.id) || refusal.contains(claude.name), "\(refusal)")
    }
    for refusal in try refusals(sbd, "A") {
      #expect(refusal.contains(codex.id) || refusal.contains(codex.name), "\(refusal)")
    }
    #expect(try shown(sbd).account == nil)
  }

  @Test func aGroupOfCodexSessionsTakesTheirCodexAccount() throws {
    let sbd = try Instance.codexInstance()
    #if os(Linux)
      let otherSpelling = "/tmp/.." + sbd.codexHome
    #else
      let otherSpelling = "/private" + sbd.codexHome
    #endif
    let member = try sbd.newCodex(try sbd.makeRepo(), name: "cxm")
    _ = try addGroup(sbd, member.id)

    for ref in guards.refs(sbd) + [otherSpelling] {
      try sbd.sb("group", "account", "--json", "Flags", "--clear")
      try bind(sbd, to: ref)
      #expect(try shown(sbd).account.map(real) == real(sbd.codexHome), "\(ref)")
    }
    #expect(try sbd.events(member.id).allSatisfy { $0.kind != "account-moved" && $0.kind != "account-move-skipped" })
  }

  /// A Codex thread can't move between accounts, so a group whose Codex session runs on codex-work keeps that
  /// account.
  @Test func aGroupWithACodexSessionDoesNotChangeToAnotherCodexAccount() throws {
    let sbd = try CodexGroupMembershipTests().instance()
    let member = try sbd.newCodex(try sbd.makeRepo(), name: "cxm")
    _ = try addGroup(sbd, member.id)
    try bind(sbd, to: Instance.codexName)

    for refusal in try refusals(sbd, "codex-other") {
      #expect(refusal.contains(member.id) || refusal.contains(member.name), "\(refusal)")
    }

    #expect(try shown(sbd).account.map(real) == real(sbd.codexHome))
    #expect(try sbd.get(member.id).account.map(real) == real(sbd.codexHome))
    #expect(try sbd.events(member.id).allSatisfy { $0.kind != "account-moved" && $0.kind != "account-move-skipped" })
  }

  @Test func aNewSessionInACodexGroupRunsCodexOnTheGroupsAccount() throws {
    let sbd = try Instance.codexInstance()
    let g = try addGroup(sbd)
    try bind(sbd, to: Instance.codexName)

    let s = try groupTests.newInGroup(sbd, "Flags", prompt: "hello")

    #expect(s.group == g.id)
    #expect(s.agent == .codex)
    #expect(s.account.map(real) == real(sbd.codexHome))
    try sbd.waitFor(s.id, "the reply", timeout: 30) { $0.lastReply == "Done: hello" }
    #expect(sbd.codexHome(of: s.id).map(real) == real(sbd.codexHome))
    sbd.expectClaudeNeverRan(in: [sbd.codexHome])
  }

  /// A named Claude account differs from the group's Codex account, which the session's next launch would move it
  /// to.
  @Test func aClaudeAccountNamedForANewSessionInACodexGroupIsRefused() throws {
    let sbd = try Instance.codexInstance()
    _ = try addGroup(sbd)
    try bind(sbd, to: Instance.codexName)

    let r = try sbd.run(["new", "--json", "--group", "Flags", "--account", "A", sbd.work])

    #expect(r.status != 0, "\(r.stdout)")
    #expect(try sbd.client.sessions().isEmpty)
  }

  /// A docket review row runs no agent in sbd, so it neither keeps a group off a Codex account nor stays out of one.
  @Test func aDocketReviewRowSuitsACodexAccount() throws {
    let docket = try DocketHome()
    let sbd = try Instance.codexInstance(config: docket.config)
    let g = try addGroup(sbd)
    let row = try decode(SessionSummary.self, sbd.sb("docket", "--json", "--group", "Flags", "o/r#1"))
    try #require(row.group == g.id)

    try bind(sbd, to: Instance.codexName)

    #expect(try shown(sbd).account.map(real) == real(sbd.codexHome))
    try sbd.sb("group", "move", row.id, "--ungrouped")
    try sbd.sb("group", "move", row.id, "--to", "Flags")
    #expect(try sbd.get(row.id).group == g.id)
  }

  /// A group whose Claude account folder lost its login still names that account, so a new session on a Codex
  /// account, named or taken from a Codex parent, doesn't join it.
  @Test func aCodexSessionDoesNotJoinAGroupWhoseClaudeAccountLostItsLogin() throws {
    let sbd = try guards.instance()
    let parent = try sbd.newCodex(try sbd.makeRepo("lead"), name: "lead")
    _ = try addGroup(sbd)
    try bind(sbd, to: "B")
    try FileManager.default.removeItem(atPath: "\(sbd.account("B"))/.claude.json")

    let named = try sbd.run(["new", "--json", "--group", "Flags", "--account", Instance.codexName, sbd.work])
    let child = failure(sbd, "new", ["path": .string(sbd.work), "group": "Flags", "parent": .string(parent.id)])
    let followup = failure(
      sbd, "followup-add",
      ["prompt": "Fix it.", "repository": "acme/widgets", "group": "Flags", "account": .string(Instance.codexName)])

    #expect(named.status != 0, "\(named.stdout)")
    for refusal in [named.stderr, child, followup] {
      #expect(refusal.contains("Flags"), "\(refusal)")
    }
    #expect(try sbd.client.sessions().map(\.id) == [parent.id])
  }

  /// The group chat runs claude under the active account, whatever the group's account. It never runs codex, and
  /// sbd never tries to move it to the group's Codex account.
  @Test func theChatOfACodexGroupRunsOnTheActiveClaudeAccount() throws {
    let sbd = try Instance.codexInstance()
    _ = try addGroup(sbd)
    try bind(sbd, to: Instance.codexName)

    let opened = try chat(sbd, "Flags")

    #expect(opened.agent == .claude)
    #expect(opened.account == sbd.account("A"))
    try sbd.waitFor(opened.id, "the chat's claude") { $0.live }
    #expect(lastLaunch(sbd, opened)?.account == sbd.account("A"))
    try sbd.stop(opened.id)
    try sbd.sb("send", opened.id, "again")
    try sbd.waitFor(opened.id, "the chat's reply", timeout: 30) { $0.lastReply == "Done: again" }
    #expect(lastLaunch(sbd, opened)?.account == sbd.account("A"))
    #expect(try sbd.get(opened.id).account == sbd.account("A"))
    #expect(sbd.codexLaunch(of: opened.id) == nil)
    #expect(try sbd.events(opened.id).allSatisfy { $0.kind != "account-moved" && $0.kind != "account-move-skipped" })
    sbd.expectClaudeNeverRan(in: [sbd.codexHome])
  }
}

/// H12 for a session that already exists: it joins a group only when its agent matches the group's account. A Codex
/// session never moves between accounts, so it joins only a group with no account or with its own account.
@Suite(.blocking(timeLimit: .seconds(180))) struct CodexGroupMembershipTests {
  /// How a session joins a group.
  enum Placement: String, CaseIterable, Sendable, CustomTestStringConvertible {
    /// `sb group move <id> --to Flags`.
    case cli
    /// The `group-move` request, which the app and the MCP tool send.
    case request
    var testDescription: String { rawValue }

    /// Moves the sessions into Flags, and returns the error or "no error".
    func place(_ sbd: Instance, _ ids: [String]) throws -> String {
      switch self {
      case .cli:
        let r = try sbd.run(["group", "move"] + ids + ["--to", "Flags"])
        return r.status == 0 ? "no error" : r.stderr
      case .request:
        return failure(sbd, "group-move", ["sessions": .array(ids.map(JSON.string)), "group": "Flags"])
      }
    }
  }

  /// A sbd with the Claude account A active and the Codex accounts codex-work and codex-other.
  func instance() throws -> Instance {
    let sbd = try Instance(
      accounts: ["A"], codexAccounts: [".codex-work", ".codex-other"], inheriting: .unset,
      config: ["autoMode": false])
    try sbd.sb("account", "use", "A")
    return sbd
  }

  /// Makes the group Flags with no sessions, bound to the account, and requires that the account was set.
  @discardableResult
  func boundGroup(_ sbd: Instance, _ account: String?) throws -> GroupSummary {
    let g = try decode(GroupSummary.self, sbd.sb("group", "add", "--json", "Flags"))
    if let account {
      let r = try sbd.run(["group", "account", "--json", "Flags", account])
      try #require(r.status == 0, "sb group account Flags \(account) failed: \(r.stderr)")
    }
    return g
  }

  @Test(arguments: Placement.allCases) func aCodexSessionDoesNotJoinAGroupOnAClaudeAccount(_ placement: Placement)
    throws
  {
    let sbd = try instance()
    try boundGroup(sbd, "A")
    let s = try sbd.newCodex(try sbd.makeRepo())

    let refusal = try placement.place(sbd, [s.id])

    #expect(refusal != "no error")
    #expect(refusal.contains("Codex"), "\(refusal)")
    #expect(try sbd.get(s.id).group == nil)
  }

  @Test(arguments: Placement.allCases) func aClaudeSessionDoesNotJoinAGroupOnACodexAccount(_ placement: Placement)
    throws
  {
    let sbd = try instance()
    try boundGroup(sbd, Instance.codexName)
    let s = try sbd.new(name: "cl")

    let refusal = try placement.place(sbd, [s.id])

    #expect(refusal != "no error")
    #expect(refusal.contains("Codex"), "\(refusal)")
    #expect(try sbd.get(s.id).group == nil)
  }

  /// The group's next launch of the session would move it to codex-other, and a Codex thread can't move.
  @Test(arguments: Placement.allCases) func aCodexSessionDoesNotJoinAGroupOnAnotherCodexAccount(
    _ placement: Placement
  ) throws {
    let sbd = try instance()
    try boundGroup(sbd, "codex-other")
    let s = try sbd.newCodex(try sbd.makeRepo())

    let refusal = try placement.place(sbd, [s.id])

    #expect(refusal != "no error")
    #expect(try sbd.get(s.id).group == nil)
    #expect(try sbd.events(s.id).allSatisfy { $0.kind != "account-moved" })
  }

  @Test(arguments: Placement.allCases) func aCodexSessionJoinsAGroupOnItsOwnCodexAccount(_ placement: Placement)
    throws
  {
    let sbd = try instance()
    let g = try boundGroup(sbd, Instance.codexName)
    let s = try sbd.idleCodex(try sbd.makeRepo())

    let outcome = try placement.place(sbd, [s.id])

    #expect(outcome == "no error")
    #expect(try sbd.get(s.id).group == g.id)
    try sbd.stop(s.id)
    try sbd.codexTurn(s.id, "again")
    #expect(try sbd.get(s.id).account.map(real) == real(sbd.codexHome))
    #expect(try sbd.events(s.id).allSatisfy { $0.kind != "account-moved" && $0.kind != "account-move-skipped" })
  }

  @Test(arguments: Placement.allCases) func aCodexSessionJoinsAGroupWithNoAccount(_ placement: Placement) throws {
    let sbd = try instance()
    let g = try boundGroup(sbd, nil)
    let s = try sbd.newCodex(try sbd.makeRepo())

    let outcome = try placement.place(sbd, [s.id])

    #expect(outcome == "no error")
    #expect(try sbd.get(s.id).group == g.id)
  }

  /// `sb group add` makes a group with no account, so a Codex session joins it.
  @Test func groupAddTakesACodexSession() throws {
    let sbd = try instance()
    let s = try sbd.newCodex(try sbd.makeRepo())

    let g = try decode(GroupSummary.self, sbd.sb("group", "add", "--json", "Flags", s.id))

    #expect(try sbd.get(s.id).group == g.id)
  }

  /// One session that can't join refuses the whole move, so the other session stays out of the group too.
  @Test func aMoveOfSeveralSessionsWithOneThatCantJoinMovesNone() throws {
    let sbd = try instance()
    try boundGroup(sbd, "A")
    let claude = try sbd.new(name: "cl")
    let codex = try sbd.newCodex(try sbd.makeRepo())

    let refusal = try Placement.request.place(sbd, [claude.id, codex.id])

    #expect(refusal != "no error")
    #expect(try sbd.get(claude.id).group == nil)
    #expect(try sbd.get(codex.id).group == nil)
  }
}

/// H12 for the plan join: a session whose PR a group's plan links joins that group only when it can run under the
/// group's account. A refused case first waits for the poller to read the session's PR, so the session stays out
/// because of its account and not because the poller missed its PR.
@Suite(.blocking(timeLimit: .seconds(180))) struct CodexPlanJoinTests {
  static let posthog = "PostHog/posthog"
  /// #122953's head branch.
  static let branch = "haacked/cdp-dlq-breaker-counts-lookups"

  /// The session's account and the account of the group whose plan links the session's PR.
  enum Pairing: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case claudeSessionCodexGroup, codexSessionClaudeGroup, codexSessionOtherCodexGroup, codexSessionOwnCodexGroup
    var testDescription: String { rawValue }

    /// nil runs the session on the active Claude account A.
    var session: String? { self == .claudeSessionCodexGroup ? nil : Instance.codexName }

    var group: String {
      switch self {
      case .claudeSessionCodexGroup, .codexSessionOwnCodexGroup: Instance.codexName
      case .codexSessionClaudeGroup: "A"
      case .codexSessionOtherCodexGroup: "codex-other"
      }
    }
  }

  @Test(arguments: Pairing.allCases) func aPlanLinkMovesASessionOnlyIntoAGroupWhoseAccountItCanRunUnder(
    _ pairing: Pairing
  ) throws {
    let github = try FakeGitHub()
    let sbd = try Instance(
      accounts: ["A"], codexAccounts: [".codex-work", ".codex-other"], inheriting: .unset,
      config: Instance.gitHubConfig(github).merging(["autoMode": false]) { $1 })
    try sbd.sb("account", "use", "A")
    let s = try sbd.session(in: Self.posthog, branch: Self.branch, account: pairing.session)
    let flags = try CodexGroupMembershipTests().boundGroup(sbd, pairing.group)
    try sbd.writePlan(sbd.planFile, "Follow-up: \(url(Self.posthog, 122953))\n")
    _ = try sbd.attachPlan(sbd.planFile, group: "Flags")

    try sbd.poll(all: true)
    try sbd.poll(all: true)

    if pairing == .codexSessionOwnCodexGroup {
      try sbd.waitFor(s.id, "the session to join Flags") { $0.group == flags.id }
    } else {
      try sbd.waitFor(s.id, "the poller to read the session's PR") { $0.pr != nil }
      try sbd.poll(all: true)
      #expect(try sbd.get(s.id).group == nil)
    }
    #expect(try sbd.get(s.id).account == s.account)
  }
}

/// A session on a host runs claude under the host's own login, so it doesn't join a group that runs its sessions under
/// a Codex account, whether it names the group or takes its parent's. A group on a Claude account takes it as before.
@Suite(.blocking(timeLimit: .seconds(180))) struct CodexHostGroupTests {
  /// A sbd with the host mini and its repo, the Claude account A active, the Codex account codex-work, and the group
  /// Flags bound to the account.
  func instance(_ account: String) throws -> Instance {
    let sbd = try Instance.remote(config: ["autoMode": false], accounts: ["A"])
    try FileManager.default.createDirectory(atPath: sbd.codexHome, withIntermediateDirectories: true)
    try sbd.restart(setting: "codexHomes", to: [.string(sbd.codexHome)])
    try sbd.sb("account", "use", "A")
    try sbd.makeBoxRepo()
    try CodexGroupMembershipTests().boundGroup(sbd, account)
    return sbd
  }

  @Test func aSessionOnAHostDoesNotJoinACodexGroupThatItNames() throws {
    let sbd = try instance(Instance.codexName)

    let r = try sbd.run(["new", "~/sb-box-repo", "--host", "mini", "--group", "Flags", "--json"])

    #expect(r.status != 0, "\(r.stdout)")
    #expect(r.stderr.contains("Flags") && r.stderr.contains("Claude login of mini"), "\(r.stderr)")
    #expect(try sbd.client.sessions().isEmpty)
  }

  @Test func aSpawnOnAHostDoesNotJoinItsCodexParentsCodexGroup() throws {
    let sbd = try instance(Instance.codexName)
    let parent = try sbd.idleCodex(try sbd.makeRepo("lead"), ["--group", "Flags"])
    try #require(parent.group != nil)

    let r = try sbd.run(
      ["spawn", "--json", "--host", "mini", "--repo", "~/sb-box-repo", "--branch", "kid", "--prompt", "one"],
      env: try sbd.codexShell(parent.id))

    #expect(r.status != 0, "\(r.stdout)")
    #expect(r.stderr.contains("Flags") && r.stderr.contains("Claude login of mini"), "\(r.stderr)")
    #expect(try sbd.client.sessions().map(\.id) == [parent.id])
    // The refusal comes before sbd makes the child's worktree on the box.
    #expect(!FileManager.default.fileExists(atPath: "\(sbd.boxHome)/worktrees/sb-box-repo/kid"))
    #expect(try sbd.git("\(sbd.boxHome)/sb-box-repo", "branch", "--list", "kid").isEmpty)
  }

  @Test func aSessionOnAHostJoinsAClaudeGroupThatItNames() throws {
    let sbd = try instance("A")

    let s = try sbd.newOnHost("~/sb-box-repo", host: "mini", "--group", "Flags")

    #expect(try sbd.get(try sbd.id(of: s)).group != nil)
  }
}

/// Stage 3 found that Codex shows the model the additionalContext of a SessionStart or UserPromptSubmit hook. A
/// Codex session therefore hears its children's digest and its group's notices through its UserPromptSubmit hook,
/// as a Claude session does.
@Suite(.blocking(timeLimit: .seconds(180))) struct CodexHookContextTests {
  @Test func aCodexParentHearsItsChildsDigestAtItsNextPrompt() throws {
    let sbd = try Instance.codexInstance()
    let parent = try sbd.idleCodex(try sbd.makeRepo("lead"))
    let kid = try decode(
      sbd.sb(
        ["new", "--json", "--name", "kid", "--prompt", "one", "--account", "A", sbd.work],
        env: try sbd.codexShell(parent.id)))
    #expect(kid.parent == parent.id)
    try sbd.waitFor(kid.id, "the child's reply") { $0.lastReply == "Done: one" && $0.state == .needsYou }
    let before = try sbd.codexContexts(parent.id).count

    try sbd.codexTurn(parent.id, "what changed")

    let given = try sbd.codexContexts(parent.id).dropFirst(before)
    #expect(given.count == 1, "\(given)")
    let text = try #require(given.first)
    #expect(text.hasPrefix("Switchboard: what changed since your last turn."), "\(text)")
    #expect(text.contains("- kid (\(kid.id)):"), "\(text)")
    #expect(try sbd.events(parent.id).filter { $0.kind == "digest" }.last?.data["text"]?.string == text)

    try sbd.codexTurn(parent.id, "anything else")
    #expect(try sbd.codexContexts(parent.id).count == before + 1)
  }

  @Test func aCodexGroupMemberHearsAChangeToItsGroupOnceAtItsNextPrompt() throws {
    let sbd = try Instance.codexInstance()
    let g = try decode(GroupSummary.self, sbd.sb("group", "add", "--json", "Flags"))
    let s = try sbd.idleCodex(try sbd.makeRepo(), ["--group", "Flags"])
    #expect(try sbd.get(s.id).group == g.id)
    let before = try sbd.codexContexts(s.id).count

    try sbd.sb("group", "note", "Flags", "Ask Ana before the rollout.")
    try sbd.codexTurn(s.id, "next")

    let all = try sbd.codexContexts(s.id)
    let heard = all.dropFirst(before).filter { $0.contains("sb project show \(g.id)") }
    #expect(heard.count == 1, "\(all)")
    let later = try sbd.codexContexts(s.id).count
    try sbd.codexTurn(s.id, "again")
    #expect(try sbd.codexContexts(s.id).dropFirst(later).allSatisfy { !$0.contains("sb project show \(g.id)") })
  }
}
