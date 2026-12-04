import Foundation
import SwitchboardCore
import Testing

/// Stage 3's guard for Stage 6: sbd pre-trusts the session's repo with `-c projects={…}`, which would override the
/// user's own `trust_level = "untrusted"` for it. So sbd refuses to launch codex in a repo that the account's
/// config.toml marks untrusted, and says so. Codex keys trust by the main checkout's real path, and a user can
/// write the path or the table in several ways.
@Suite(.blocking(timeLimit: .seconds(120))) struct CodexRepoTrustTests {
  enum Form: String, CaseIterable, Sendable, CustomTestStringConvertible {
    /// `[projects."<real path>"]` with `trust_level = "untrusted"` under it.
    case dottedTable
    /// `[projects.'<real path>']`, a literal-string key.
    case literalKey
    /// `projects = { "<real path>" = { trust_level = "untrusted" } }`.
    case inlineTable
    /// The dotted table with the path through /tmp, a link to /private/tmp.
    case linkedPath
    /// `projects."<real path>".trust_level = "untrusted"` at the top level.
    case dottedKey
    /// The dotted table with the value as a multi-line basic string.
    case multiLineString
    var testDescription: String { rawValue }
  }

  static func toml(_ form: Form, _ repo: String) -> String {
    let realRepo = real(repo)
    switch form {
    case .dottedTable: return "model = \"gpt-5\"\n\n[projects.\"\(realRepo)\"]\ntrust_level = \"untrusted\"\n"
    case .literalKey: return "[projects.'\(realRepo)']\ntrust_level = \"untrusted\"\n"
    case .inlineTable: return "projects = { \"\(realRepo)\" = { trust_level = \"untrusted\" } }\n"
    case .linkedPath:
      let linked = realRepo.hasPrefix("/private/tmp/") ? String(realRepo.dropFirst("/private".count)) : realRepo
      return "[projects.\"\(linked)\"]\ntrust_level = \"untrusted\"\n"
    case .dottedKey: return "projects.\"\(realRepo)\".trust_level = \"untrusted\"\n"
    case .multiLineString: return "[projects.\"\(realRepo)\"]\ntrust_level = \"\"\"\nuntrusted\"\"\"\n"
    }
  }

  func writeConfig(_ sbd: Instance, _ text: String) throws {
    try text.write(toFile: "\(sbd.codexHome)/config.toml", atomically: true, encoding: .utf8)
  }

  /// `sb new` returns before the codex stub starts in its pane. The stub writes its launch record later.
  func waitForLaunch(_ sbd: Instance, sourceLocation: SourceLocation = #_sourceLocation) throws {
    try sbd.waitFor("the codex launch", timeout: 30) { !sbd.codexLaunches().isEmpty }
    #expect(sbd.codexLaunches().count == 1, "\(sbd.codexLaunches())", sourceLocation: sourceLocation)
  }

  func expectRefused(_ sbd: Instance, _ r: CommandResult, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(r.status != 0, "sb new succeeded: \(r.stdout)", sourceLocation: sourceLocation)
    #expect(r.stderr.contains("untrusted"), "\(r.stderr)", sourceLocation: sourceLocation)
    #expect(sbd.codexLaunches().isEmpty, "\(sbd.codexLaunches())", sourceLocation: sourceLocation)
  }

  @Test(arguments: Form.allCases) func aRepoThatTheUserMarkedUntrustedIsRefused(_ form: Form) throws {
    let sbd = try Instance.codexInstance()
    let repo = try sbd.makeRepo()
    try writeConfig(sbd, Self.toml(form, repo))

    let r = try sbd.run(["new", "--account", Instance.codexName, "--prompt", "hello", repo])

    expectRefused(sbd, r)
  }

  /// codex keys a linked worktree's trust by its main checkout.
  @Test func aWorktreeOfAnUntrustedRepoIsRefused() throws {
    let sbd = try Instance.codexInstance()
    let repo = try sbd.makeRepo()
    try sbd.git(
      repo, "-c", "user.name=sb", "-c", "user.email=sb@example.com", "commit", "-q", "--allow-empty", "-m", "first")
    let tree = try sbd.addWorktree(repo, "kid")
    try writeConfig(sbd, Self.toml(.dottedTable, repo))

    let r = try sbd.run(["new", "--account", Instance.codexName, "--prompt", "hello", tree])

    expectRefused(sbd, r)
  }

  /// A session already made refuses at its next launch when the user marks the repo untrusted after creation.
  @Test func aResumeAfterTheUserMarksTheRepoUntrustedIsRefused() throws {
    let sbd = try Instance.codexInstance()
    let repo = try sbd.makeRepo()
    let s = try sbd.idleCodex(repo)
    try sbd.stop(s.id)
    let launches = sbd.codexLaunches().count
    try writeConfig(sbd, Self.toml(.dottedTable, repo))

    let r = try sbd.run(["send", s.id, "again"])

    _ = try sbd.waitFor(
      "the refusal", timeout: 15,
      fetch: { () -> String? in
        let text = r.stderr + (try sbd.events(s.id).map(\.data.text).joined(separator: "\n"))
        return text.contains("untrusted") ? text : nil
      }
    ) { _ in true }
    #expect(sbd.codexLaunches().count == launches)
  }

  /// Codex merges the launch's `sb` permission profile into one that the account's config defines, which would let the
  /// model's shell reach more than sbd's socket. A config that sbd can't read could hide either setting.
  @Test(arguments: [
    "[permissions.sb.network.unix_sockets]\n\"/tmp/build-cache.sock\" = \"allow\"\n",
    "model = 'gpt-5\n",
  ])
  func anAccountConfigThatCouldWidenTheLaunchIsRefused(_ config: String) throws {
    let sbd = try Instance.codexInstance()
    let repo = try sbd.makeRepo()
    try writeConfig(sbd, config)

    let r = try sbd.run(["new", "--account", Instance.codexName, "--prompt", "hello", repo])

    #expect(r.status != 0, "sb new succeeded: \(r.stdout)")
    #expect(r.stderr.contains("config.toml"), "\(r.stderr)")
    #expect(sbd.codexLaunches().isEmpty, "\(sbd.codexLaunches())")
  }

  /// sbd trusts the repo, so Codex also loads the repo's own `.codex/config.toml`, which can widen the profile too.
  @Test func aRepoConfigThatDefinesTheProfileIsRefused() throws {
    let sbd = try Instance.codexInstance()
    let repo = try sbd.makeRepo()
    try FileManager.default.createDirectory(atPath: "\(repo)/.codex", withIntermediateDirectories: true)
    try "[permissions.sb.network]\ndangerously_allow_all_unix_sockets = true\n".write(
      toFile: "\(repo)/.codex/config.toml", atomically: true, encoding: .utf8)

    let r = try sbd.run(["new", "--account", Instance.codexName, "--prompt", "hello", repo])

    #expect(r.status != 0, "sb new succeeded: \(r.stdout)")
    #expect(r.stderr.contains(".codex/config.toml defines permissions.sb"), "\(r.stderr)")
    #expect(sbd.codexLaunches().isEmpty, "\(sbd.codexLaunches())")
  }

  /// A config in Codex's system folder: what it holds, and what sbd's refusal of it says.
  enum SystemConfig: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case profile, untrusted, unreadable, sandbox
    var testDescription: String { rawValue }

    func text(_ repo: String) -> String {
      switch self {
      case .profile: return "[permissions.sb.network.unix_sockets]\n\"/tmp/build-cache.sock\" = \"allow\"\n"
      case .untrusted: return CodexRepoTrustTests.toml(.dottedTable, repo)
      case .unreadable: return "model = 'gpt-5\n"
      case .sandbox: return "default_permissions = \"wide\"\n"
      }
    }

    var refusal: String {
      switch self {
      case .profile: return "defines permissions.sb"
      case .untrusted: return "untrusted"
      case .unreadable: return "can't read line"
      case .sandbox: return "sets default_permissions"
      }
    }
  }

  /// Codex merges its system config and its managed config with the account's, so either can widen the launch or
  /// mark the repo untrusted. The managed config also wins over the launch's `-c` settings, so a sandbox key there
  /// replaces sbd's profile. The system config's sandbox key loses to them.
  @Test(arguments: ["config.toml", "managed_config.toml"], SystemConfig.allCases)
  func aSystemConfigThatCouldWidenTheLaunchIsRefused(_ name: String, _ config: SystemConfig) throws {
    let sbd = try Instance.codexInstance()
    let repo = try sbd.makeRepo()
    try FileManager.default.createDirectory(atPath: sbd.codexSystemFolder, withIntermediateDirectories: true)
    try config.text(repo).write(toFile: "\(sbd.codexSystemFolder)/\(name)", atomically: true, encoding: .utf8)

    let r = try sbd.run(["new", "--account", Instance.codexName, "--prompt", "hello", repo])

    if config == .sandbox && name == "config.toml" {
      #expect(r.status == 0, "\(r.stderr)")
      try waitForLaunch(sbd)
      return
    }
    #expect(r.status != 0, "sb new succeeded: \(r.stdout)")
    #expect(r.stderr.contains("/\(name)") && r.stderr.contains(config.refusal), "\(r.stderr)")
    #expect(sbd.codexLaunches().isEmpty, "\(sbd.codexLaunches())")
  }

  /// Codex finds the project's root by the account's `project_root_markers`, and with none it is the session's folder.
  /// Codex loads no project config above that root.
  @Test(arguments: [false, true]) func aRepoConfigAboveTheProjectRootCountsOnlyUnderTheDefaultMarkers(_ none: Bool)
    throws
  {
    let sbd = try Instance.codexInstance()
    let repo = try sbd.makeRepo()
    let sub = "\(repo)/sub"
    try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: "\(repo)/.codex", withIntermediateDirectories: true)
    try "[permissions.sb.network]\ndangerously_allow_all_unix_sockets = true\n".write(
      toFile: "\(repo)/.codex/config.toml", atomically: true, encoding: .utf8)
    if none { try writeConfig(sbd, "project_root_markers = []\n") }

    let r = try sbd.run(["new", "--account", Instance.codexName, "--prompt", "hello", sub])

    #expect((r.status == 0) == none, "\(r.stderr)")
    if none {
      try waitForLaunch(sbd)
    } else {
      #expect(sbd.codexLaunches().isEmpty, "\(sbd.codexLaunches())")
    }
  }

  /// Commits a `.codex/config.toml` that defines the `sb` profile on a new branch, then checks out the branch from
  /// before, so the checkout's own folder lacks the config.
  static func commitProfile(on branch: String, in checkout: String) throws {
    try Repos.git(checkout, "checkout", "-q", "-b", branch)
    try FileManager.default.createDirectory(atPath: "\(checkout)/.codex", withIntermediateDirectories: true)
    try "[permissions.sb.network.unix_sockets]\n\"/tmp/build-cache.sock\" = \"allow\"\n".write(
      toFile: "\(checkout)/.codex/config.toml", atomically: true, encoding: .utf8)
    try Repos.git(checkout, "add", ".codex/config.toml")
    try Repos.git(checkout, Repos.identity + ["commit", "-q", "-m", "profile"])
    try Repos.git(checkout, "checkout", "-q", "-")
  }

  /// A worktree holds its base's files, so sbd checks the configs in the worktree that it made. The refusal removes
  /// the worktree and the branch, so a retry on another base can make them.
  @Test func aSpawnOnABaseWhoseConfigDefinesTheProfileLeavesNoBranchOrWorktree() throws {
    let repos = try Repos()
    let sbd = try Instance.codexInstance(repos)
    let checkout = "\(repos.root)/acme/widgets"
    let main = try Repos.git(checkout, "branch", "--show-current")
    try Self.commitProfile(on: "feature", in: checkout)
    func spawn(_ base: String) throws -> CommandResult {
      try sbd.run([
        "spawn", "--json", "--repo", "acme/widgets", "--branch", "review-task", "--base", base, "--account",
        Instance.codexName, "--prompt", "hello",
      ])
    }

    let refused = try spawn("feature")

    #expect(refused.status != 0, "sb spawn succeeded: \(refused.stdout)")
    #expect(refused.stderr.contains("defines permissions.sb"), "\(refused.stderr)")
    #expect(sbd.codexLaunches().isEmpty, "\(sbd.codexLaunches())")
    #expect(try !SpawnTests().branchExists(checkout, "review-task"))
    #expect(try SpawnTests().worktrees(of: checkout).count == 1)

    let retried = try spawn(main)

    #expect(retried.status == 0, "\(retried.stderr)")
  }

  /// The refusal comes before sbd makes the spawn's branch and worktree, so a retry after the user fixes the config
  /// can make them.
  @Test(arguments: [false, true]) func aRefusedSpawnLeavesNoBranchOrWorktree(_ profile: Bool) throws {
    let repos = try Repos()
    let sbd = try Instance.codexInstance(repos)
    let checkout = "\(repos.root)/acme/widgets"
    try writeConfig(
      sbd,
      profile
        ? "[permissions.sb.network.unix_sockets]\n\"/tmp/build-cache.sock\" = \"allow\"\n"
        : Self.toml(.dottedTable, checkout))
    let spawn = [
      "spawn", "--json", "--repo", "acme/widgets", "--branch", "review-task", "--account", Instance.codexName,
      "--prompt", "hello",
    ]

    let refused = try sbd.run(spawn)

    #expect(refused.status != 0, "sb spawn succeeded: \(refused.stdout)")
    #expect(sbd.codexLaunches().isEmpty, "\(sbd.codexLaunches())")
    #expect(try !SpawnTests().branchExists(checkout, "review-task"))
    #expect(try SpawnTests().worktrees(of: checkout).count == 1)

    try writeConfig(sbd, "")
    let retried = try sbd.run(spawn)

    #expect(retried.status == 0, "\(retried.stderr)")
  }

  /// Another repo's untrusted entry, or this repo's trusted one, doesn't stop the launch.
  @Test(arguments: [false, true]) func anEntryThatDoesNotMarkThisRepoUntrustedLaunches(_ trusted: Bool) throws {
    let sbd = try Instance.codexInstance()
    let repo = try sbd.makeRepo()
    let other = try sbd.makeRepo("other")
    try writeConfig(
      sbd,
      trusted
        ? "[projects.\"\(real(repo))\"]\ntrust_level = \"trusted\"\n"
        : "[projects.\"\(real(other))\"]\ntrust_level = \"untrusted\"\n")

    _ = try sbd.idleCodex(repo)

    #expect(sbd.codexLaunches().count == 1)
  }
}
