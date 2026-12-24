import Foundation
import SwitchboardCore
import Testing

/// How codex trusts hooks and projects that sbd passes with `-c`,
/// checked through `codex app-server`'s `hooks/list`. None of them needs a
/// login. Each test makes its own CODEX_HOME, and they run one at a time:
/// two app servers that start at once on a new CODEX_HOME race to set up its
/// SQLite files.
@Suite(
  .enabled(if: CodexTier.enabled, "SB_TEST_CODEX=1 bin/test --filter CodexTests runs it"), .serialized,
  .blocking(timeLimit: .seconds(180)))
struct CodexTests {
  /// A hook for each event, each running `sb hook`.
  static let switchboardHooks = CodexHook.switchboard(
    command: { _ in "/opt/sb/bin/sb hook" }, permissionTimeout: Card.holdSeconds)

  @Test func trustsSwitchboardsHooksThroughTheCommandLine() throws {
    let s = try CodexScratch()
    let listed = try s.hooks(CodexFlags.hooks(Self.switchboardHooks))
    #expect(listed.count == Self.switchboardHooks.count)
    for hook in Self.switchboardHooks {
      let row = try #require(listed.first { $0["key"]?.string == hook.key() }, "no \(hook.key()) in \(listed)")
      #expect(row["source"]?.string == "sessionFlags")
      #expect(row["currentHash"]?.string == hook.trustedHash, "\(hook.event)")
      #expect(row["trustStatus"]?.string == "trusted", "\(hook.event)")
      #expect(row["timeoutSec"]?.int == hook.effectiveTimeout, "\(hook.event)")
    }
  }

  @Test func leavesHooksUntrustedWithoutTheirHashes() throws {
    let s = try CodexScratch()
    let listed = try s.hooks(CodexFlags.hooks(Self.switchboardHooks, trusted: false))
    #expect(listed.count == Self.switchboardHooks.count)
    #expect(listed.allSatisfy { $0["trustStatus"]?.string == "untrusted" })
  }

  @Test func trustsACommandWithSpacesQuotesAndBackslashes() throws {
    let s = try CodexScratch()
    let hook = CodexHook(event: "Stop", command: #"'/tmp/sb dir/it"s sb' hook \ "ünïcode""#, timeout: nil)
    let row = try #require(try s.hooks(CodexFlags.hooks([hook])).first)
    #expect(row["command"]?.string == hook.command)
    #expect(row["currentHash"]?.string == hook.trustedHash)
    #expect(row["trustStatus"]?.string == "trusted")
  }

  @Test func keepsTheUsersTrustForTheirOwnHooks() throws {
    let s = try CodexScratch()
    let config = "\(s.home)/config.toml"
    let own = CodexHook(event: "UserPromptSubmit", command: "/bin/echo own", timeout: nil)
    try s.write(
      """
      [[hooks.UserPromptSubmit]]
      hooks = [{ type = "command", command = \(CodexFlags.toml(own.command)) }]

      [hooks.state.\(CodexFlags.toml(own.key(source: config)))]
      trusted_hash = \(CodexFlags.toml(own.trustedHash))

      """, to: config)
    let listed = try s.hooks(CodexFlags.hooks(Self.switchboardHooks))
    let row = try #require(listed.first { $0["key"]?.string == own.key(source: config) }, "\(listed)")
    #expect(row["trustStatus"]?.string == "trusted")
    #expect(listed.filter { $0["trustStatus"]?.string == "trusted" }.count == Self.switchboardHooks.count + 1)
  }

  /// A trusted project loads its own `.codex` hooks, but they stay untrusted
  /// until the user trusts them in codex, so trusting the repo runs only
  /// sbd's hooks.
  @Test func trustsTheRepoWithoutTrustingItsHooks() throws {
    let s = try CodexScratch()
    try s.write(
      #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/bin/echo repo"}]}]}}"#,
      to: "\(s.repo)/.codex/hooks.json")
    let ours = CodexFlags.hooks(Self.switchboardHooks)
    let projectRows = { (rows: [JSON]) in rows.filter { $0["source"]?.string == "project" } }

    #expect(projectRows(try s.hooks(ours)).isEmpty)
    let dotted = ["-c", "projects.\(CodexFlags.toml(s.repo)).trust_level=\"trusted\""]
    #expect(projectRows(try s.hooks(ours + dotted)).isEmpty, "codex now reads the dotted form")

    let listed = try s.hooks(ours + CodexFlags.trustProject(s.repo))
    let repoHook = try #require(projectRows(listed).first, "\(listed)")
    #expect(repoHook["key"]?.string == "\(s.repo)/.codex/hooks.json:stop:0:0")
    #expect(repoHook["trustStatus"]?.string == "untrusted")
    #expect(
      listed.filter { $0["source"]?.string == "sessionFlags" }.allSatisfy { $0["trustStatus"]?.string == "trusted" })
  }

  @Test func keepsTheUsersTrustForOtherProjects() throws {
    let s = try CodexScratch()
    let other = "\(s.base)/other"
    try CodexScratch.makeRepo(other)
    try s.write(
      #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/bin/echo other"}]}]}}"#,
      to: "\(other)/.codex/hooks.json")
    try s.write("[projects.\(CodexFlags.toml(other))]\ntrust_level = \"trusted\"\n", to: "\(s.home)/config.toml")
    let listed = try s.hooks(CodexFlags.trustProject(s.repo), cwd: other)
    #expect(listed.contains { $0["source"]?.string == "project" }, "\(listed)")
  }
}

/// The live tier's guard that keeps tests out of the user's ~/.codex.
struct CodexHomeGuardTests {
  @Test func findsTheFolderUnderEveryNameAndInsideIt() throws {
    let s = try CodexScratch()
    let folder = s.home
    try FileManager.default.createDirectory(atPath: "\(folder)/inside", withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: "\(s.base)/link", withDestinationPath: folder)
    try FileManager.default.createDirectory(atPath: "\(folder)-sibling", withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: "\(folder)-sibling") }

    #expect(CodexTier.isWithin(folder, folder))
    #expect(CodexTier.isWithin("\(folder)/inside", folder))
    #expect(CodexTier.isWithin("\(s.base)/link", folder))
    #if !os(Linux)
      #expect(CodexTier.isWithin("/System/Volumes/Data\(folder)", folder))
    #endif
    #expect(!CodexTier.isWithin("\(folder)-sibling", folder))
    #expect(!CodexTier.isWithin(s.base, folder))
    #expect(!CodexTier.isWithin(folder, "\(s.base)/missing"))
  }
}
