import Foundation
import SwitchboardCore
import Testing

/// A private sbd that reads claude's logins from a FakeSecurity, and a claude that records the USER it got.
private struct KeychainInstance {
  let sbd: Instance
  let security: FakeSecurity
  private let userLog: String

  /// sbd inherits `user` as its USER. `env` is config.env. The account A is active and has no login yet.
  init(_ fake: FakeUsage, user: String, env: [String: JSON] = [:]) throws {
    sbd = try Instance(accounts: ["A"], inheriting: .unset, startingSbd: false)
    let home = sbd.home.path
    security = try FakeSecurity(in: home, key: nil)
    userLog = "\(home)/claude-users.log"
    try sbd.set(
      "usage",
      to: ["url": .string(fake.url), "pollSeconds": 0, "keychain": true, "security": .string(security.path)])
    try sbd.set("env", to: .object(env))
    // sbd finds claude's process by the name of the claude command, so the wrapper has the stub's name.
    let wrapper = "\(home)/bin/claude-stub"
    try writeScript(
      wrapper,
      """
      printf '%s\\t%s\\0' "${USER-<unset>}" "$*" >> '\(userLog)'
      exec '\(Instance.stub)' "$@"
      """)
    try sbd.set("claude", to: .string(wrapper))
    sbd.sbdEnvironment["USER"] = user
    try sbd.startSbd()
    try sbd.sb("account", "use", "A")
  }

  /// Stores claude's item for the account A under the Keychain account.
  func seed(_ keychainAccount: String, _ text: String) throws {
    try security.seed(
      account: keychainAccount, key: text, service: ClaudeAccount(folder: sbd.account("A")).keychainService)
  }

  /// The `-a` values of the `find-generic-password` runs. A run without one adds nil.
  var lookups: Set<String?> {
    Set(
      security.calls.filter { $0.hasPrefix("find-generic-password") }.map { call in
        let parts = call.components(separatedBy: " -a ")
        return parts.count > 1 ? parts[1].components(separatedBy: " ")[0] : nil
      })
  }

  /// The USER of each claude run whose arguments contain the text. An unset USER reads as `<unset>`.
  func users(running text: String) -> [String] {
    let log = (try? String(contentsOfFile: userLog, encoding: .utf8)) ?? ""
    return log.split(separator: "\0").compactMap { record in
      let fields = record.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
      return fields.count == 2 && fields[1].contains(text) ? fields[0] : nil
    }
  }
}

/// sbd reads the Keychain item that claude itself uses, and gives each claude the USER that picks that item.
@Suite(.blocking(timeLimit: .seconds(120))) struct UsageKeychainTests {
  static let onlyMCP = #"{"mcpOAuth":{"server":{"accessToken":"mcp-token"}}}"#

  // MARK: Which item

  /// A lookup without an account finds the `unknown` item, which sorts before `zoe` in the stub.
  @Test func theItemOfTheUserWinsOverAnotherItemOfTheSameService() throws {
    let fake = try FakeUsage()
    let test = try KeychainInstance(fake, user: "zoe")
    try test.seed("unknown", Self.onlyMCP)
    try test.seed("zoe", Instance.login(token: "zoe-token"))

    let a = try test.sbd.usage(of: "A")

    #expect(a.error == nil)
    #expect(a.signedOut == nil)
    #expect(a.limits.map(\.percent) == [47, 20, 0])
    #expect(fake.requests.map(\.authorization) == ["Bearer zoe-token"])
    #expect(test.lookups == ["zoe"])
  }

  @Test func aLoginUnderAnotherKeychainAccountLeavesTheAccountSignedOut() throws {
    let fake = try FakeUsage()
    let test = try KeychainInstance(fake, user: "zoe")
    try test.seed("unknown", Instance.login(token: "unknown-token"))

    let a = try test.sbd.usage(of: "A")

    #expect(a.signedOut == true)
    #expect(fake.requests.isEmpty)
    #expect(test.lookups == ["zoe"])
  }

  // MARK: The item or .credentials.json

  @Test func aLoginInTheItemWinsOverTheCredentialsFile() throws {
    let fake = try FakeUsage()
    let test = try KeychainInstance(fake, user: "zoe")
    try test.seed("zoe", Instance.login(token: "item-token"))
    try test.sbd.signIn("A", token: "file-token")

    _ = try test.sbd.usage(of: "A")

    #expect(fake.requests.map(\.authorization) == ["Bearer item-token"])
  }

  @Test(arguments: ["{}", "[]", onlyMCP, #"{"claudeAiOauth":{"accessToken":"","expiresAt":4102444800000}}"#])
  func anItemOfJSONWithoutALoginHidesTheCredentialsFile(_ item: String) throws {
    let fake = try FakeUsage()
    let test = try KeychainInstance(fake, user: "zoe")
    try test.seed("zoe", item)
    try test.sbd.signIn("A", token: "file-token")

    let a = try test.sbd.usage(of: "A")

    #expect(a.signedOut == true)
    #expect(fake.requests.isEmpty)
  }

  @Test(arguments: ["", "not json", #"{"claudeAiOauth":{"accessToken":"cut"#, "null"])
  func anItemThatHoldsNoJSONValueLeavesTheCredentialsFileInUse(_ item: String) throws {
    let fake = try FakeUsage()
    let test = try KeychainInstance(fake, user: "zoe")
    try test.seed("zoe", item)
    try test.sbd.signIn("A", token: "file-token")

    let a = try test.sbd.usage(of: "A")

    #expect(a.error == nil)
    #expect(fake.requests.map(\.authorization) == ["Bearer file-token"])
  }

  @Test func withoutAnItemTheCredentialsFileIsInUse() throws {
    let fake = try FakeUsage()
    let test = try KeychainInstance(fake, user: "zoe")
    try test.sbd.signIn("A", token: "file-token")

    let a = try test.sbd.usage(of: "A")

    #expect(a.error == nil)
    #expect(fake.requests.map(\.authorization) == ["Bearer file-token"])
    #expect(!test.lookups.isEmpty)
  }

  @Test func aFailedKeychainReadLeavesTheCredentialsFileInUse() throws {
    let fake = try FakeUsage()
    let test = try KeychainInstance(fake, user: "zoe")
    try test.seed("zoe", Instance.login(token: "item-token"))
    try test.security.fail(status: 51, stderr: "User interaction is not allowed.")
    try test.sbd.signIn("A", token: "file-token")

    let a = try test.sbd.usage(of: "A")

    #expect(a.error == nil)
    #expect(fake.requests.map(\.authorization) == ["Bearer file-token"])
    #expect(!test.lookups.isEmpty)
  }

  /// A locked Keychain does not mean that the account signed out.
  @Test func aFailedKeychainReadWithoutACredentialsFileIsNotASignOut() throws {
    let fake = try FakeUsage()
    let test = try KeychainInstance(fake, user: "zoe")
    try test.security.fail(status: 51, stderr: "User interaction is not allowed.")

    let a = try test.sbd.usage(of: "A")

    #expect(a.error?.contains("keychain") == true, "\(a.error ?? "nil")")
    #expect(a.signedOut == nil)
    #expect(fake.requests.isEmpty)
  }

  /// `security` exits 0 with `{}`, which alone means signed out, while a child keeps its stdout open.
  @Test func aKeychainReadThatTimedOutLeavesTheCredentialsFileInUse() throws {
    let fake = try FakeUsage()
    let test = try KeychainInstance(fake, user: "zoe")
    try test.security.stall(stdout: "{}")
    try test.sbd.signIn("A", token: "file-token")

    let a = try test.sbd.usage(of: "A")

    #expect(a.error == nil)
    #expect(a.signedOut == nil)
    #expect(fake.requests.map(\.authorization) == ["Bearer file-token"])
  }

  // MARK: USER

  /// The `claude-code-user` item is the one that claude uses when USER is empty.
  @Test func anSbdWithAnEmptyUSERReadsTheItemOfTheRealUser() throws {
    let fake = try FakeUsage()
    let test = try KeychainInstance(fake, user: "")
    let user = ClaudeAccount.keychainAccount(environment: ["USER": NSUserName()])
    try test.seed("claude-code-user", Instance.login(token: "other-token"))
    try test.seed(user, Instance.login(token: "user-token"))

    let a = try test.sbd.usage(of: "A")

    #expect(a.error == nil)
    #expect(a.limits.map(\.percent) == [47, 20, 0])
    #expect(fake.requests.map(\.authorization) == ["Bearer user-token"])
    #expect(test.lookups == [user])
  }

  @Test func anSbdWithAnEmptyUSERGivesClaudeTheRealUser() throws {
    let fake = try FakeUsage()
    let test = try KeychainInstance(fake, user: "")
    try test.sbd.signIn("A", token: "stale-token", expiresAt: 1)
    try test.sbd.signIn("A", token: "fresh-token", file: "refreshed-credentials.json")

    _ = try test.sbd.usage(of: "A")
    let s = try test.sbd.idleSession()

    #expect(fake.requests.map(\.authorization) == ["Bearer fresh-token"])
    #expect(test.users(running: "mcp get") == [NSUserName()])
    #expect(test.users(running: "--session-id \(s.claudeSessionId)") == [NSUserName()])
  }

  /// `other` holds a valid login, so a lookup under sbd's own USER sends its token and refreshes nothing.
  @Test func theUSEROfConfigEnvPicksTheItemAndReachesClaude() throws {
    let fake = try FakeUsage()
    let test = try KeychainInstance(fake, user: "other", env: ["USER": "zoe"])
    try test.seed("other", Instance.login(token: "other-token"))
    try test.sbd.signIn("A", token: "stale-token", expiresAt: 1)
    try test.sbd.signIn("A", token: "fresh-token", file: "refreshed-credentials.json")

    _ = try test.sbd.usage(of: "A")
    let s = try test.sbd.idleSession()

    #expect(fake.requests.map(\.authorization) == ["Bearer fresh-token"])
    #expect(test.lookups == ["zoe"])
    #expect(test.users(running: "mcp get") == ["zoe"])
    #expect(test.users(running: "--session-id \(s.claudeSessionId)") == ["zoe"])
  }

  /// A terminal can have another USER than config.env, and claude stores the login under the USER it gets.
  @Test func theSignInCommandOfASignedOutAccountSetsTheUSEROfConfigEnv() throws {
    let fake = try FakeUsage()
    let test = try KeychainInstance(fake, user: "other", env: ["USER": "zoe"])
    try test.seed("other", Instance.login(token: "other-token"))

    let a = try test.sbd.usage(of: "A")

    #expect(a.signedOut == true)
    #expect(a.error?.contains("run `USER='zoe' CLAUDE_CONFIG_DIR=") == true, "\(a.error ?? "nil")")
  }

  /// A terminal without USER starts a claude that stores the login under `unknown`, which sbd does not read.
  @Test func theSignInCommandOfAnSbdWithAnEmptyUSERSetsTheRealUser() throws {
    let test = try KeychainInstance(try FakeUsage(), user: "")

    let a = try test.sbd.usage(of: "A")

    #expect(a.signedOut == true)
    #expect(
      a.error?.contains("run `USER=\(shellQuote(NSUserName())) CLAUDE_CONFIG_DIR=") == true, "\(a.error ?? "nil")")
  }
}
