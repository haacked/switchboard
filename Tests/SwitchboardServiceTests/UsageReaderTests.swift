import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

@Suite struct UsageReaderFailures {
  @Test func aMissingKeychainItemOrASuccessIsNotAKeychainFailure() {
    #expect(UsageReader.keychainFailure(status: 0, stderr: "") == nil)
    #expect(UsageReader.keychainFailure(status: 44, stderr: "The specified item could not be found") == nil)
  }

  @Test func anyOtherKeychainStatusIsAKeychainFailureThatNamesTheStatus() {
    let failure = UsageReader.keychainFailure(status: 51, stderr: " User interaction is not allowed.\n")
    #expect(failure == "security exited with status 51: User interaction is not allowed.")
  }

  @Test func aKeychainFailureLeavesSignedOutUnset() {
    var usage = AccountUsage(name: "a", folder: "/a")

    usage.fail(with: APIError("could not read the login from the keychain: security exited with status 51: locked"))

    #expect(usage.error?.contains("keychain") == true)
    #expect(usage.signedOut == nil)
  }

  @Test func anAccountWithNoCredentialsIsSignedOut() {
    var usage = AccountUsage(name: "a", folder: "/a")

    usage.fail(with: SignedOut(login: "claude"))

    #expect(usage.error == "not signed in; run `claude` and /login")
    #expect(usage.signedOut == true)
  }
}

/// `codex login status` under a timeout. A codex that handles SIGTERM can exit 1, which alone means signed out.
@Suite struct UsageReaderCodexLogin {
  func failure(_ r: CommandResult) -> Error? {
    do {
      try UsageReader.checkCodexLogin(r, login: "codex login")
      return nil
    } catch {
      return error
    }
  }

  @Test func anExitOneAfterTheTimeoutIsATimeoutAndNotASignOut() {
    let error = failure(CommandResult(status: 1, stdout: "", stderr: "", timedOut: true))

    #expect(!(error is SignedOut))
    #expect("\(error.map { "\($0)" } ?? "")".contains("did not answer"))
  }

  @Test func anExitOneByItselfIsASignOut() {
    #expect(failure(CommandResult(status: 1, stdout: "", stderr: "Not logged in\n")) is SignedOut)
  }

  /// codex exits 1 for a config it can't load or a login it can't read, and logging in again fixes neither.
  @Test(arguments: [
    "Error loading configuration: config.toml: expected a table\n", "Error checking login status: permission denied\n",
  ])
  func anExitOneThatIsNotASignOutNamesTheProblem(_ stderr: String) {
    let error = failure(CommandResult(status: 1, stdout: "", stderr: stderr))

    #expect(error != nil)
    #expect(!(error is SignedOut))
    #expect("\(error.map { "\($0)" } ?? "")".contains(stderr.trimmingCharacters(in: .newlines)))
  }

  @Test func anotherStatusNamesTheProblem() {
    let error = failure(CommandResult(status: 2, stdout: "", stderr: "boom\n"))

    #expect("\(error.map { "\($0)" } ?? "")" == "`codex login status` failed: boom")
  }
}

/// A Codex reading whose rollout can't be read. `/usr/bin/true` stands for a signed-in codex whose live read fails.
@Suite struct UsageReaderCodexRollout {
  @Test(.timeLimit(.minutes(1)))
  func anUnreadableRolloutIsAnErrorThatKeepsTheLastLimits() throws {
    let home = Home(path: try makeShortTempFolder())
    defer { try? FileManager.default.removeItem(atPath: home.path) }
    let cx = "\(home.path)/cx"
    let day = "\(cx)/sessions/2026/11/20"
    try FileManager.default.createDirectory(atPath: day, withIntermediateDirectories: true)
    let rollout = "\(day)/rollout-2026-11-20T09-15-02-01941d3a-7c00-7000-8000-000000000001.jsonl"
    let line =
      #"{"timestamp":"2026-11-20T09:15:30.250Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":12.5,"window_minutes":300,"resets_at":1795209852},"secondary":null}}}"#
    try (line + "\n").write(toFile: rollout, atomically: true, encoding: .utf8)
    let config: [String: JSON] = [
      "claude": "/usr/bin/false", "codex": "/usr/bin/true", "tmux": "/usr/bin/true", "sessionNames": ["enabled": false],
      "claudeConfigDirs": [], "codexHomes": [.string(cx)],
    ]
    try JSON.object(config).text.write(toFile: home.config, atomically: true, encoding: .utf8)
    var settings = UsageSettings()
    settings.keychain = false
    let service = try Service(home: home, sbPath: "/usr/bin/true")
    let reader = UsageReader(service: service, settings: settings)
    let account = Account.codex(CodexAccount(folder: cx))
    let good = reader.read(account)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: rollout)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: rollout) }

    let failed = reader.read(account)

    #expect(good.error == nil, "\(good.error ?? "")")
    #expect(good.limits.map(\.percent) == [12.5])
    #expect(failed.error?.contains(rollout) == true, "\(failed.error ?? "nil")")
    #expect(failed.signedOut == nil)
    #expect(failed.limits == good.limits)
    #expect(failed.checked == good.checked)
    #expect(failed.source == .rollout)
    #expect(failed.reported() != nil)
    withExtendedLifetime(service) {}
  }
}

/// The variables of config.env reach both commands that a Codex read runs.
@Suite struct UsageReaderCodexCommands {
  @Test(.timeLimit(.minutes(1))) func bothCommandsGetConfigEnv() throws {
    let home = Home(path: try makeShortTempFolder())
    defer { try? FileManager.default.removeItem(atPath: home.path) }
    let cx = "\(home.path)/cx"
    try FileManager.default.createDirectory(atPath: cx, withIntermediateDirectories: true)
    let codex = "\(home.path)/codex"
    try "#!/bin/sh\necho \"$1 $SB_TEST_PROXY\" >> \"$CODEX_HOME/calls\"\n"
      .write(toFile: codex, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codex)
    let config: [String: JSON] = [
      "claude": "/usr/bin/false", "codex": .string(codex), "tmux": "/usr/bin/true",
      "sessionNames": ["enabled": false], "claudeConfigDirs": [], "codexHomes": [.string(cx)],
      "env": ["SB_TEST_PROXY": "http://proxy"],
    ]
    try JSON.object(config).text.write(toFile: home.config, atomically: true, encoding: .utf8)
    var settings = UsageSettings()
    settings.keychain = false
    let service = try Service(home: home, sbPath: "/usr/bin/true")

    _ = UsageReader(service: service, settings: settings).read(.codex(CodexAccount(folder: cx)))

    let calls = try String(contentsOfFile: "\(cx)/calls", encoding: .utf8)
    #expect(calls == "login http://proxy\napp-server http://proxy\n")
    withExtendedLifetime(service) {}
  }
}

/// Which reading `UsageReader.kept` stores when a fresh reading follows the account's last one.
@Suite struct UsageReaderKeptReading {
  static func limit(_ percent: Double) -> [UsageLimit] { [UsageLimit(kind: "session", label: "5h", percent: percent)] }

  static func live(_ checked: Int64, agent: Agent = .codex) -> AccountUsage {
    AccountUsage(name: "cx", folder: "/cx", limits: limit(100), checked: checked, agent: agent)
  }

  static func rollout(_ checked: Int64) -> AccountUsage {
    AccountUsage(name: "cx", folder: "/cx", limits: limit(29), checked: checked, agent: .codex, source: .rollout)
  }

  /// A read that did not fail and found no live limits and no rollout.
  static let noLimits = AccountUsage(name: "cx", folder: "/cx", agent: .codex)

  static func failed(signedOut: Bool? = nil, keeping kept: AccountUsage? = nil) -> AccountUsage {
    var usage = AccountUsage(name: "cx", folder: "/cx", error: "failed", signedOut: signedOut, agent: .codex)
    if let kept {
      usage.limits = kept.limits
      usage.checked = kept.checked
      usage.source = kept.source
    }
    return usage
  }

  struct Row: CustomTestStringConvertible, Sendable {
    var name: String
    var old: AccountUsage?
    var fresh: AccountUsage
    var keepsOld: Bool
    var testDescription: String { name }
  }

  static let rows: [Row] = [
    Row(name: "live, then a live read with an earlier clock", old: live(1000), fresh: live(900), keepsOld: false),
    Row(name: "live, then a live read at the same time", old: live(1000), fresh: live(1000), keepsOld: false),
    Row(name: "live, then a later live read", old: live(1000), fresh: live(2000), keepsOld: false),
    Row(name: "live, then an older rollout", old: live(1000), fresh: rollout(900), keepsOld: true),
    Row(name: "live, then a rollout of the same time", old: live(1000), fresh: rollout(1000), keepsOld: true),
    Row(name: "live, then a newer rollout", old: live(1000), fresh: rollout(2000), keepsOld: false),
    Row(name: "live, then no limits", old: live(1000), fresh: noLimits, keepsOld: true),
    Row(name: "live, then a failed read", old: live(1000), fresh: failed(), keepsOld: true),
    Row(name: "rollout, then a live read with an earlier clock", old: rollout(1000), fresh: live(900), keepsOld: false),
    Row(name: "rollout, then an older rollout", old: rollout(1000), fresh: rollout(900), keepsOld: true),
    Row(name: "rollout, then a newer rollout", old: rollout(1000), fresh: rollout(2000), keepsOld: false),
    Row(name: "rollout, then no limits", old: rollout(1000), fresh: noLimits, keepsOld: true),
    Row(name: "rollout, then a failed read", old: rollout(1000), fresh: failed(), keepsOld: true),
    Row(
      name: "signed out, then no limits", old: failed(signedOut: true, keeping: live(1000)), fresh: noLimits,
      keepsOld: false),
    Row(
      name: "signed out, then an older rollout", old: failed(signedOut: true, keeping: live(1000)), fresh: rollout(900),
      keepsOld: false),
    Row(
      name: "signed out, then a live read", old: failed(signedOut: true, keeping: live(1000)), fresh: live(2000),
      keepsOld: false),
    Row(
      name: "signed out, then a failed read", old: failed(signedOut: true, keeping: live(1000)), fresh: failed(),
      keepsOld: true),
    Row(name: "failed, then no limits", old: failed(keeping: live(1000)), fresh: noLimits, keepsOld: true),
    Row(name: "failed, then an older rollout", old: failed(keeping: live(1000)), fresh: rollout(900), keepsOld: true),
    Row(name: "failed, then a newer rollout", old: failed(keeping: live(1000)), fresh: rollout(2000), keepsOld: false),
    Row(name: "failed, then a failed read", old: failed(keeping: live(1000)), fresh: failed(), keepsOld: true),
    Row(name: "no reading, then a live read", old: nil, fresh: live(1000), keepsOld: false),
    Row(name: "no reading, then a failed read", old: nil, fresh: failed(), keepsOld: false),
    Row(
      name: "Claude, then a read with an earlier clock", old: live(1000, agent: .claude),
      fresh: AccountUsage(name: "cx", folder: "/cx", limits: limit(3), checked: 900), keepsOld: false),
    Row(
      name: "Claude with credits, then a failed read", old: withCredits,
      fresh: AccountUsage(name: "cx", folder: "/cx", error: "failed"), keepsOld: true),
    Row(
      name: "Claude with credits, then a read without them", old: withCredits, fresh: live(2000, agent: .claude),
      keepsOld: false),
  ]

  static let withCredits = AccountUsage(
    name: "cx", folder: "/cx", limits: limit(100), credits: UsageCredits(used: 5, limit: 100), checked: 1000)

  @Test(arguments: rows) func theStoredReading(_ row: Row) {
    var expected = row.fresh
    if row.keepsOld, let old = row.old {
      expected.limits = old.limits
      expected.credits = old.credits
      expected.checked = old.checked
      expected.source = old.source
    }

    let last = row.old.map { UsageReader.Last(usage: $0, signedOutSince: $0.signedOut == true) }

    #expect(UsageReader.kept(row.fresh, over: last).usage == expected)
  }

  /// The limits of one login don't pass to the next login in the folder through a signed-out read, even when a read
  /// that failed for another reason comes between them.
  @Test(arguments: [
    [failed(signedOut: true)], [failed(signedOut: true), failed()], [failed(signedOut: true), failed(), failed()],
  ])
  func aLoginAfterASignOutStartsWithoutTheLastLoginsLimits(_ between: [AccountUsage]) {
    for next in [Self.noLimits, Self.rollout(900)] {
      let last = ([Self.live(1000)] + between + [next]).reduce(nil) { UsageReader.kept($1, over: $0) }

      #expect(last == UsageReader.Last(usage: next))
    }
  }

  /// A sign-out counts until a read succeeds, so a later failure keeps the new login's limits.
  @Test func aReadAfterASignOutEndsItsEffect() {
    let readings = [Self.live(1000), Self.failed(signedOut: true), Self.live(2000), Self.failed(), Self.rollout(900)]

    let last = readings.reduce(nil) { UsageReader.kept($1, over: $0) }

    #expect(last == UsageReader.Last(usage: Self.live(2000)))
  }
}

/// The environment of the codex that the usage reader runs for an account.
@Suite struct UsageReaderCodexEnvironment {
  static let account = CodexAccount(folder: "/accounts/cx")

  @Test(arguments: [
    (base: "http://sbd" as String?, configured: nil as String?, expected: "http://sbd" as String?),
    (base: nil, configured: "http://config", expected: "http://config"),
    (base: "http://sbd", configured: "http://config", expected: "http://config"),
    (base: nil, configured: nil, expected: nil),
    (base: nil, configured: "~/proxy", expected: "~/proxy".expandingTilde),
  ])
  func aVariableComesFromConfigEnvThenFromSbd(base: String?, configured: String?, expected: String?) {
    let env = UsageReader.codexEnvironment(
      Self.account, base: base.map { ["HTTPS_PROXY": $0] } ?? [:],
      configured: configured.map { ["HTTPS_PROXY": $0] } ?? [:])

    #expect(env["HTTPS_PROXY"] == expected)
    #expect(env["CODEX_HOME"] == "/accounts/cx")
  }

  @Test(arguments: [
    (base: "/sbd/cx" as String?, configured: nil as String?), (base: nil, configured: "/config/cx"),
    (base: "/sbd/cx", configured: "/config/cx"),
  ])
  func theAccountsFolderWinsOverAnyOtherCodexHome(base: String?, configured: String?) {
    let env = UsageReader.codexEnvironment(
      Self.account, base: base.map { ["CODEX_HOME": $0] } ?? [:],
      configured: configured.map { ["CODEX_HOME": $0] } ?? [:])

    #expect(env["CODEX_HOME"] == "/accounts/cx")
  }
}

/// The environment of the claude that refreshes an account's token. The Keychain read takes USER from it too.
@Suite struct UsageReaderClaudeEnvironment {
  static let account = ClaudeAccount(folder: "/accounts/A")

  /// `Service.paneEnv` runs `expandingTilde` on every value, which also drops a trailing slash.
  @Test(arguments: [
    (base: "sbd" as String?, configured: nil as String?, expected: "sbd" as String?),
    (base: nil, configured: "zoe", expected: "zoe"),
    (base: "sbd", configured: "zoe", expected: "zoe"),
    (base: nil, configured: nil, expected: nil),
    (base: "sbd", configured: "", expected: ""),
    (base: "", configured: nil, expected: ""),
    (base: "sbd", configured: "~/zoe", expected: "~/zoe".expandingTilde),
    (base: "sbd", configured: "zoe/", expected: "zoe/".expandingTilde),
  ])
  func userComesFromConfigEnvThenFromSbd(base: String?, configured: String?, expected: String?) {
    let env = UsageReader.claudeEnvironment(
      Self.account, base: base.map { ["USER": $0] } ?? [:], configured: configured.map { ["USER": $0] } ?? [:])

    #expect(env["USER"] == expected)
  }

  @Test func onlyUSERComesFromConfigEnvAndTheAccountPicksTheFolder() {
    let env = UsageReader.claudeEnvironment(
      Self.account, base: ["PATH": "/sbd/bin", "HOME": "/sbd", "CLAUDE_CONFIG_DIR": "/sbd/B"],
      configured: [
        "USER": "zoe", "PATH": "/config/bin", "HTTPS_PROXY": "http://config", "LOGNAME": "config",
        "CLAUDE_CONFIG_DIR": "/config/B",
      ])

    #expect(
      env == ["PATH": "/sbd/bin", "HOME": "/sbd", "USER": "zoe", "CLAUDE_CONFIG_DIR": "/accounts/A"])
  }
}

/// What a read of claude's Keychain item says about the login, as claude 2.1.358 decides it.
@Suite struct UsageReaderItemLogin {
  static let login = #"{"claudeAiOauth":{"accessToken":"item-token","expiresAt":4102444800000}}"#
  static let security = "/usr/bin/security"

  @Test(arguments: [login, login + "\n", " \(login) "])
  func anItemWithALoginGivesTheLogin(_ item: String) {
    #expect(
      UsageReader.itemLogin(.found(item), timedOut: false, security: Self.security)
        == .login(token: "item-token", expiresAt: 4_102_444_800_000))
  }

  @Test(arguments: [
    "{}", "[]", " {} \n", #"{"mcpOAuth":{"server":{"accessToken":"mcp-token"}}}"#,
    #"{"claudeAiOauth":{"accessToken":"","expiresAt":4102444800000}}"#,
  ])
  func anItemOfJSONWithoutALoginIsSignedOut(_ item: String) {
    #expect(UsageReader.itemLogin(.found(item), timedOut: false, security: Self.security) == .signedOut)
  }

  @Test(arguments: ["", "\n", "not json", #"{"claudeAiOauth":{"accessToken":"cut"#, "null", "null\n"])
  func anItemThatIsNoJSONValueLeavesTheCredentialsFileInUse(_ item: String) {
    #expect(UsageReader.itemLogin(.found(item), timedOut: false, security: Self.security) == .noItem)
  }

  @Test func aFinishedReadWithoutAnItemLeavesTheCredentialsFileInUse() {
    #expect(UsageReader.itemLogin(.notFound, timedOut: false, security: Self.security) == .noItem)
  }

  @Test func aFailedReadSaysNothingAboutTheLogin() {
    #expect(
      UsageReader.itemLogin(.failed("status 51", stdout: Self.login), timedOut: false, security: Self.security)
        == .unread("status 51"))
    #expect(
      UsageReader.itemLogin(.cannotRun(APIError("no such file")), timedOut: false, security: Self.security)
        == .unread("no such file"))
  }

  /// A read that outlasted its limit can hold cut output with any status.
  @Test(arguments: [
    Keychain.Read.found("{}"), .found(login), .found(""), .found("null"), .notFound,
    .failed("status 51", stdout: ""),
  ])
  func aReadThatTimedOutSaysNothingAboutTheLogin(_ read: Keychain.Read) {
    #expect(
      UsageReader.itemLogin(read, timedOut: true, security: Self.security)
        == .unread("/usr/bin/security did not answer within 10 s"))
  }
}

/// The sign-in command that sbd prints sets the USER that picks the Keychain item when config.env sets one, or when
/// sbd's USER is not the login name.
@Suite struct UsageReaderLoginCommand {
  /// The login name is `alex`. `base` is sbd's own USER.
  @Test(arguments: [
    (
      folder: "/accounts/A", base: "alex" as String?, configured: nil as String?,
      expected: "CLAUDE_CONFIG_DIR='/accounts/A' claude"
    ),
    (
      folder: "/accounts/A", base: "sam", configured: nil,
      expected: "USER='sam' CLAUDE_CONFIG_DIR='/accounts/A' claude"
    ),
    (folder: "~/.claude", base: "sam", configured: nil, expected: "USER='sam' claude"),
    (
      folder: "/accounts/A", base: "alex", configured: "alex",
      expected: "USER='alex' CLAUDE_CONFIG_DIR='/accounts/A' claude"
    ),
    (
      folder: "/accounts/A", base: "sam", configured: "alex",
      expected: "USER='alex' CLAUDE_CONFIG_DIR='/accounts/A' claude"
    ),
    (
      folder: "/accounts/A", base: "alex", configured: "zoe",
      expected: "USER='zoe' CLAUDE_CONFIG_DIR='/accounts/A' claude"
    ),
    (folder: "~/.claude", base: "alex", configured: nil, expected: "claude"),
    (folder: "~/.claude", base: "alex", configured: "zoe", expected: "USER='zoe' claude"),
    (
      folder: "/accounts/A", base: "alex", configured: "",
      expected: "USER='' CLAUDE_CONFIG_DIR='/accounts/A' claude"
    ),
    (
      folder: "/accounts/A", base: "alex", configured: "z o'e",
      expected: #"USER='z o'\''e' CLAUDE_CONFIG_DIR='/accounts/A' claude"#
    ),
    (
      folder: "/accounts/A", base: "alex", configured: "zoe/",
      expected: "USER=\(shellQuote("zoe/".expandingTilde)) CLAUDE_CONFIG_DIR='/accounts/A' claude"
    ),
    (
      folder: "/accounts/A", base: "alex", configured: "~/zoe",
      expected: "USER=\(shellQuote("~/zoe".expandingTilde)) CLAUDE_CONFIG_DIR='/accounts/A' claude"
    ),
    (
      folder: "/accounts/A", base: "a l'ex", configured: nil,
      expected: #"USER='a l'\''ex' CLAUDE_CONFIG_DIR='/accounts/A' claude"#
    ),
    (
      folder: "/accounts/A", base: nil, configured: "zoe",
      expected: "USER='zoe' CLAUDE_CONFIG_DIR='/accounts/A' claude"
    ),
    (folder: "/accounts/A", base: nil, configured: nil, expected: "CLAUDE_CONFIG_DIR='/accounts/A' claude"),
  ])
  func theCommandSetsUSERWhenConfigEnvOrSbdHasAnother(
    folder: String, base: String?, configured: String?, expected: String
  ) {
    let command = UsageReader.loginCommand(
      ClaudeAccount(folder: folder), claude: "claude",
      base: base.map { ["USER": $0, "HOME": "/home"] } ?? ["HOME": "/home"],
      configured: configured.map { ["USER": $0, "PATH": "/config/bin"] } ?? ["PATH": "/config/bin"],
      loginName: "alex")

    #expect(command == expected)
  }

  /// A printed USER is the one that the Keychain read and the refresh use.
  @Test(arguments: [nil, "zoe", "", "zoe/", "~/zoe", "z o'e"] as [String?])
  func theCommandNamesTheUSEROfTheKeychainRead(_ configured: String?) {
    let account = ClaudeAccount(folder: "/accounts/A")
    let configured = configured.map { ["USER": $0] } ?? [:]
    let user = UsageReader.claudeEnvironment(account, base: ["USER": "sbd"], configured: configured)["USER"]!

    #expect(
      UsageReader.loginCommand(
        account, claude: "claude", base: ["USER": "sbd"], configured: configured, loginName: "alex"
      )
      .hasPrefix("USER=\(shellQuote(user)) "))
  }
}
