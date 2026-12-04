import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// Risk 1 and Risk 3 guards that read a stored or configured folder. Each test uses a Codex folder that keeps
/// its .claude.json, so the older checks for a Claude login let it through and only the Codex check refuses it.
@Suite struct CodexFolderGuardTests {
  /// A `Service` in a temporary home that never loads. Its config lists the Claude account `claude` and the
  /// Codex home `cx`, and `cx` holds a Claude login, which makes it both kinds.
  private func withAccounts(
    config extra: [String: JSON] = [:], _ body: (Service, Home, _ claude: String, _ cx: String) throws -> Void
  ) throws {
    let home = Home(path: try makeShortTempFolder())
    defer { try? FileManager.default.removeItem(atPath: home.path) }
    let claude = "\(home.path)/claude"
    let cx = "\(home.path)/cx"
    for folder in [claude, cx] {
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      try Data("{}".utf8).write(to: URL(fileURLWithPath: "\(folder)/.claude.json"))
    }
    let config: [String: JSON] = [
      "claude": "/usr/bin/false", "tmux": "/usr/bin/true", "sessionNames": ["enabled": false],
      "claudeConfigDirs": [.string(claude)], "codexHomes": [.string(cx)],
    ]
    try JSON.object(config.merging(extra) { $1 }).text.write(toFile: home.config, atomically: true, encoding: .utf8)
    try body(try Service(home: home, sbPath: "/usr/bin/true"), home, claude, cx)
  }

  @Test(.timeLimit(.minutes(1)))
  func aCodexHomesEntryThatHoldsAClaudeLoginDoesNotResolveByPath() throws {
    try withAccounts { service, _, _, cx in
      for ref in [cx, cx + "/"] {
        let error = #expect(throws: APIError.self) { try service.queue.sync { try service.resolveAccount(ref) } }
        #expect("\(error.map { "\($0)" } ?? "")".contains("Codex"), "\(ref)")
      }
    }
  }

  /// A Mac's file system usually ignores case, so ~/.Codex-x can be the folder ~/.codex-x.
  @Test(.timeLimit(.minutes(1)))
  func aFolderNamedLikeACodexFolderInAnotherCaseDoesNotResolveAsAClaudeAccount() throws {
    try withAccounts { service, home, _, _ in
      let folder = "\(home.path)/.Codex-x"
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      try Data("{}".utf8).write(to: URL(fileURLWithPath: "\(folder)/.claude.json"))

      #expect(throws: APIError.self) { try service.queue.sync { try service.resolveClaudeAccount(folder) } }
    }
  }

  /// A Mac's file system usually ignores case, so config.env can name a `codexHomes` entry in another case.
  @Test(.timeLimit(.minutes(1)))
  func aCodexHomeThatConfigEnvNamesInAnotherCaseIsNotTheActiveAccountAndDoesNotLaunch() throws {
    let lower = "\(NSTemporaryDirectory())sb-case-\(UUID().uuidString)/accounts/work"
    let upper = lower.replacingOccurrences(of: "/accounts/work", with: "/accounts/WORK")
    try FileManager.default.createDirectory(atPath: lower, withIntermediateDirectories: true)
    defer {
      try? FileManager.default.removeItem(
        atPath: ((lower as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent)
    }
    try withAccounts(config: ["codexHomes": [.string(lower)], "env": ["CLAUDE_CONFIG_DIR": .string(upper)]]) {
      service, _, _, _ in
      let (active, refusal) = service.queue.sync {
        service.entries["s1"] = Service.Entry(session: makeSession("s1", name: "s1"))
        return (service.activeAccount.folder, service.codexLaunchRefusal("s1"))
      }

      #expect(active != ClaudeAccount.normalize(upper))
      #expect(refusal != nil)
    }
  }

  /// claude runs under the default account when the pane's environment has no CLAUDE_CONFIG_DIR, and
  /// `ClaudeAccount.apply` removes it for the default account.
  @Test(.timeLimit(.minutes(1)))
  func aSessionOnTheDefaultAccountDoesNotLaunchWhenCodexHomesListsTheDefaultFolder() throws {
    try withAccounts(config: ["codexHomes": [.string(ClaudeAccount.defaultFolder)]]) { service, _, _, _ in
      var session = makeSession("s1", name: "s1")
      session.claudeConfigDir = ClaudeAccount.defaultFolder
      let (env, refusal) = service.queue.sync {
        service.entries["s1"] = Service.Entry(session: session)
        return (service.paneEnv("s1"), service.codexLaunchRefusal("s1"))
      }

      #expect(env["CLAUDE_CONFIG_DIR"] == nil)
      #expect(refusal != nil)
    }
  }

  /// config.env names the default folder, so the test doesn't depend on the CLAUDE_CONFIG_DIR of the process
  /// that runs it.
  @Test(.timeLimit(.minutes(1)))
  func theDefaultFolderIsNotListedAsAClaudeAccountWhenCodexHomesListsIt() throws {
    let config: [String: JSON] = [
      "codexHomes": [.string(ClaudeAccount.defaultFolder)],
      "env": ["CLAUDE_CONFIG_DIR": .string(ClaudeAccount.defaultFolder)],
    ]
    try withAccounts(config: config) { service, _, claude, _ in
      let listed = service.queue.sync { service.listedAccounts() }

      #expect(listed.compactMap(\.claude).map(\.folder) == [ClaudeAccount.normalize(claude)], "\(listed)")
    }
  }

  /// A new work session in a group on a Codex account runs Codex there. A group chat runs claude, so the group's
  /// Codex account doesn't apply to it.
  @Test(.timeLimit(.minutes(1)))
  func aGroupWhoseAccountIsACodexHomeGivesItsWorkSessionsThatAccountButNotItsChat() throws {
    try withAccounts { service, _, claude, cx in
      var session = makeSession("s1", name: "s1")
      session.group = "g"
      var chat = makeSession("c1", name: "c1")
      chat.chat = "g"
      let bound = service.queue.sync { () -> [String?] in
        service.groups["g"] = SessionGroup(id: "g", name: "G", created: 0, account: cx)
        let codex = [session, chat].map { service.accountGroupForNew($0)?.account }
        service.groups["g"] = SessionGroup(id: "g", name: "G", created: 0, account: claude)
        return codex + [session, chat].map { service.accountGroupForNew($0)?.account }
      }

      #expect(bound == [cx, nil, claude, claude])
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aChosenAccountThatIsACodexHomeIsIgnored() throws {
    try withAccounts { service, home, _, cx in
      try cx.write(toFile: home.activeAccount, atomically: true, encoding: .utf8)

      let active = service.queue.sync {
        service.loadChosenAccount()
        return service.activeAccount.folder
      }

      #expect(active != ClaudeAccount.normalize(cx))
    }
  }

  /// `headlessEnv` itself falls back, so a caller that passes a Codex folder still runs claude under a Claude account.
  @Test(.timeLimit(.minutes(1)))
  func aHeadlessTurnUnderACodexHomeRunsUnderTheTriageAccount() throws {
    let triage = "\(NSTemporaryDirectory())placeholder"
    try withAccounts(config: ["triage": ["account": .string(triage)]]) { service, _, _, cx in
      let env = service.queue.sync {
        service.headlessEnv(session: nil, account: ClaudeAccount(folder: cx), base: ["CLAUDE_CONFIG_DIR": cx])
      }

      #expect(env["CLAUDE_CONFIG_DIR"] == ClaudeAccount.normalize(triage))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aHeadlessTurnUnderACodexHomeWithNoTriageAccountRunsUnderTheActiveAccount() throws {
    try withAccounts { service, home, claude, cx in
      try claude.write(toFile: home.activeAccount, atomically: true, encoding: .utf8)
      let env = service.queue.sync {
        service.loadChosenAccount()
        return service.headlessEnv(session: nil, account: nil, base: ["CLAUDE_CONFIG_DIR": cx])
      }

      #expect(env["CLAUDE_CONFIG_DIR"] == claude)
    }
  }

  /// A plan turn that runs as a chat on a Codex home runs under the triage account, so its quota counts there.
  @Test(.timeLimit(.minutes(1)))
  func aPlanTurnForAChatOnACodexHomeCountsAgainstTheAccountItRunsUnder() throws {
    let triage = "\(NSTemporaryDirectory())placeholder"
    try withAccounts(config: ["triage": ["account": .string(triage)]]) { service, _, _, cx in
      var chat = makeSession("c1", name: "G")
      chat.chat = "g"
      chat.claudeConfigDir = cx
      let plan = PlanDocument(id: "p1", source: PlanSource(kind: .file, path: "/tmp/plan.md"), group: "g", attached: 0)
      let turn = service.queue.sync {
        service.entries["c1"] = Service.Entry(session: chat)
        return service.planTurnAccount(plan)
      }

      #expect(turn.account == ClaudeAccount.normalize(triage))
      #expect(turn.env["CLAUDE_CONFIG_DIR"] == turn.account)
    }
  }

  /// The trust entry would go into the Codex folder's .claude.json.
  @Test(.timeLimit(.minutes(1)))
  func aManagerOnACodexHomeGetsNoTrustEntry() throws {
    try withAccounts { service, home, _, cx in
      try FileManager.default.createDirectory(atPath: home.managerFolder, withIntermediateDirectories: true)
      var session = makeSession("m1", name: "Manager")
      session.manager = true
      session.cwd = home.managerFolder
      session.claudeConfigDir = cx
      service.queue.sync {
        service.entries["m1"] = Service.Entry(session: session)
        service.trustOwnFolder("m1")
      }

      #expect(try String(contentsOfFile: "\(cx)/.claude.json", encoding: .utf8) == "{}")
    }
  }
}

/// Codex loads `.codex/config.toml` from each folder between the project's root and the session's folder. The root is
/// the nearest folder that holds one of the account's `project_root_markers`, or the session's folder when none does.
@Suite struct CodexProjectConfigs {
  /// `<tmp>/repo` with a `.git` folder that holds HEAD, and the empty folder `repo/sub`.
  private func repo() throws -> (repo: String, sub: String) {
    let repo = "\(NSTemporaryDirectory())sb-markers-\(UUID().uuidString)/repo"
    try FileManager.default.createDirectory(atPath: "\(repo)/.git", withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: "\(repo)/.git/HEAD", contents: nil)
    try FileManager.default.createDirectory(atPath: "\(repo)/sub", withIntermediateDirectories: true)
    return (repo, "\(repo)/sub")
  }

  @Test func theDefaultMarkerFindsTheRepo() throws {
    let (repo, sub) = try repo()

    #expect(
      Service.codexProjectConfigs(sub, markers: [".git"]) == [
        "\(repo)/.codex/config.toml", "\(sub)/.codex/config.toml",
      ])
  }

  @Test(arguments: [[], ["sb-no-such-marker-\(UUID().uuidString)"]])
  func noMarkerOrNoMatchStopsAtTheFolder(_ markers: [String]) throws {
    let (_, sub) = try repo()

    #expect(Service.codexProjectConfigs(sub, markers: markers) == ["\(sub)/.codex/config.toml"])
  }

  @Test func anotherMarkerFindsItsFolder() throws {
    let (_, sub) = try repo()
    FileManager.default.createFile(atPath: "\(sub)/package.json", contents: nil)

    #expect(Service.codexProjectConfigs(sub, markers: ["package.json"]) == ["\(sub)/.codex/config.toml"])
    #expect(Service.codexProjectConfigs("\(sub)/x", markers: ["package.json"]).first == "\(sub)/.codex/config.toml")
  }

  /// A worktree's `.git` is a file. A `.git` folder without HEAD is no repo, as in Codex.
  @Test func aGitFileCountsAndAGitFolderWithoutHeadDoesNot() throws {
    let (repo, sub) = try repo()
    FileManager.default.createFile(atPath: "\(sub)/.git", contents: Data("gitdir: /x".utf8))
    let bare = "\(repo)/bare/inner"
    try FileManager.default.createDirectory(atPath: "\(repo)/bare/.git", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: bare, withIntermediateDirectories: true)

    #expect(Service.codexProjectConfigs(sub, markers: [".git"]) == ["\(sub)/.codex/config.toml"])
    #expect(
      Service.codexProjectConfigs(bare, markers: [".git"]) == [
        "\(repo)/.codex/config.toml", "\(repo)/bare/.codex/config.toml", "\(bare)/.codex/config.toml",
      ])
  }
}
