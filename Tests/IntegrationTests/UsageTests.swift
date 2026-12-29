import Foundation
import SwitchboardCore
import Testing

extension Instance {
  /// A private sbd whose usage reader asks `fake`, with the accounts in the
  /// home and the first one active. The default account is then not listed,
  /// so sbd never reads the user's ~/.claude.
  static func withUsage(_ fake: FakeUsage, accounts: [String] = ["A"]) throws -> Instance {
    let sbd = try Instance(
      accounts: accounts, inheriting: .unset,
      config: ["usage": ["url": .string(fake.url), "pollSeconds": 0, "keychain": false]])
    try sbd.sb("account", "use", accounts[0])
    return sbd
  }

  /// Writes the account's OAuth credentials as claude writes them when it has
  /// no keychain. `file` names refreshed-credentials.json for the stub's
  /// `mcp get` to install.
  func signIn(
    _ account: String, token: String, expiresAt: Int64 = 4_102_444_800_000, file: String = ".credentials.json"
  ) throws {
    try Instance.login(token: token, expiresAt: expiresAt).write(
      toFile: "\(self.account(account))/\(file)", atomically: true, encoding: .utf8)
  }

  /// The JSON of an OAuth login, as claude keeps it in the keychain and in .credentials.json.
  static func login(token: String, expiresAt: Int64 = 4_102_444_800_000) -> String {
    let credentials: JSON = [
      "claudeAiOauth": [
        "accessToken": .string(token), "refreshToken": .string("refresh-\(token)"),
        "expiresAt": .number(Double(expiresAt)),
        "scopes": ["user:inference"],
      ]
    ]
    return credentials.text
  }

  /// Runs `sb usage --json`, which reads every account first.
  func usage() throws -> [AccountUsage] {
    try JSONCoding.decode([AccountUsage].self, from: try sb("usage", "--json"))
  }

  func usage(of account: String) throws -> AccountUsage {
    let folder = self.account(account)
    return try #require(try usage().first { $0.folder == folder })
  }

  /// The runs of the stub claude that asked it to refresh a token.
  func refreshCalls() -> [Instance.StubCall] {
    stubCalls().filter { $0.args.hasPrefix("mcp get") }
  }
}

@Suite(.blocking(timeLimit: .seconds(120))) struct UsageTests {
  @Test func reportsTheLimitsThatTheEndpointAnswers() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "token-a")
    try #"{"oauthAccount":{"emailAddress":"a@example.com"}}"#.write(
      toFile: ClaudeAccount(folder: sbd.account("A")).configFile, atomically: true, encoding: .utf8)

    let a = try sbd.usage(of: "A")

    #expect(a.error == nil)
    #expect(a.email == "a@example.com")
    #expect(a.limits.map(\.kind) == ["session", "weekly_all", "weekly_scoped"])
    #expect(a.limits.map(\.label) == ["Session (5h)", "Week (all models)", "Week (Fable)"])
    #expect(a.limits.map(\.percent) == [47, 20, 0])
    #expect(a.checked != nil)
  }

  /// The endpoint reports no session for an Ultra plan. sbd reads the plan
  /// from the account's .claude.json and adds the unused session only for
  /// other plans. C shows that sbd keeps a session the endpoint reports.
  @Test func anUltraAccountReportsNoSessionLimit() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake, accounts: ["A", "B", "C"])
    let plans = ["A": #","planDisplayName":"Ultra""#, "B": "", "C": #","planDisplayName":"Ultra""#]
    for (account, plan) in plans {
      try sbd.signIn(account, token: "token-\(account)")
      try #"{"oauthAccount":{"emailAddress":"\#(account)@example.com"\#(plan)}}"#.write(
        toFile: ClaudeAccount(folder: sbd.account(account)).configFile, atomically: true, encoding: .utf8)
    }
    fake.reply(try FakeUsage.recorded("no-session"))
    fake.reply(to: "token-C", try FakeUsage.recorded("with-session"))

    let readings = try sbd.usage()
    let text = try sbd.sb("usage")

    func reading(_ account: String) throws -> AccountUsage {
      try #require(readings.first { $0.folder == sbd.account(account) })
    }
    #expect(try reading("A").email == "A@example.com")
    #expect(try reading("A").limits.map(\.kind) == ["weekly_all", "weekly_scoped"])
    #expect(try reading("B").limits.map(\.kind) == ["session", "weekly_all", "weekly_scoped"])
    #expect(try reading("C").limits.map(\.kind) == ["session", "weekly_all", "weekly_scoped"])
    let blocks = text.components(separatedBy: "\n\n")
    func block(_ account: String) throws -> String {
      try #require(blocks.first { $0.contains("\(account)@example.com") })
    }
    #expect(try !block("A").contains("Session (5h)"))
    #expect(try block("A").contains("Week (all models)"))
    #expect(try block("B").contains("Session (5h)"))
  }

  @Test func sendsTheAccountsTokenAsABearerWithTheOAuthBetaHeader() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "token-a")

    _ = try sbd.usage(of: "A")

    #expect(fake.requests.map(\.method) == ["GET"])
    #expect(fake.requests.map(\.path) == ["/api/oauth/usage"])
    #expect(fake.requests.map(\.authorization) == ["Bearer token-a"])
    #expect(fake.requests.map(\.beta) == ["oauth-2025-04-20"])
  }

  @Test func eachAccountReadsWithItsOwnToken() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake, accounts: ["A", "B"])
    try sbd.signIn("A", token: "token-a")
    try sbd.signIn("B", token: "token-b")
    fake.reply(to: "token-b", try FakeUsage.recorded("weekly-spent"))

    let readings = try sbd.usage()

    let a = try #require(readings.first { $0.folder == sbd.account("A") })
    let b = try #require(readings.first { $0.folder == sbd.account("B") })
    #expect(a.limits.map(\.percent) == [47, 20, 0])
    #expect(b.limits.map(\.percent) == [0, 100, 0])
    #expect(Set(fake.requests.compactMap(\.authorization)) == ["Bearer token-a", "Bearer token-b"])
  }

  @Test func theTokenNeverAppearsInAStubArgument() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "stale-token", expiresAt: 1)
    try sbd.signIn("A", token: "fresh-token", file: "refreshed-credentials.json")

    _ = try sbd.usage(of: "A")

    #expect(!sbd.stubCalls().contains { $0.args.contains("stale-token") || $0.args.contains("fresh-token") })
  }

  /// The app reads the op without a refresh, so only the timer fills what it sees.
  @Test func theTimerFillsTheReadingsThatTheAppReads() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "token-a")
    let unread = try sbd.client.usage()
    #expect(unread.map(\.folder) == [sbd.account("A")])
    #expect(unread.first?.limits == [])
    #expect(fake.requests.isEmpty)

    // sbd lists Claude's default account until `account use` runs, so the timer starts only after a restart.
    try sbd.restart(setting: "usage", to: ["url": .string(fake.url), "pollSeconds": 1, "keychain": false])

    try sbd.waitFor("the timer's read") { try sbd.client.usage().first?.limits.map(\.percent) == [47, 20, 0] }
  }

  /// Auto-continue asks the usage reader, so a spent limit holds the session back.
  @Test func aSpentLimitBlocksAutoContinue() throws {
    let fake = try FakeUsage()
    fake.reply(#"{"limits":[{"kind":"weekly_all","percent":100,"resets_at":"2099-01-01T00:00:00+00:00"}]}"#)
    let sbd = try Instance(
      accounts: ["A"], inheriting: .unset,
      config: [
        "usage": ["url": .string(fake.url), "pollSeconds": 0, "keychain": false],
        "autoContinue": ["quietSeconds": 60],
      ])
    try sbd.sb("account", "use", "A")
    try sbd.signIn("A", token: "token-a")
    let s = try sbd.new(prompt: "offer", name: "t")
    _ = try sbd.waitFor(s.id, "the offer") { $0.state == .canContinue }
    try sbd.advanceClock(61_000)
    #expect(try sbd.blocker(s.id) == nil)

    _ = try sbd.usage()

    #expect(try sbd.blocker(s.id) == "no quota left for \(sbd.account("A"))")
  }

  // MARK: Usage credits

  /// sbd never spends usage credits. Credits with room do not lift the blocker of a spent limit.
  @Test func creditsWithRoomDoNotLiftTheAutoContinueBlocker() throws {
    let fake = try FakeUsage()
    fake.reply(
      #"{"limits":[{"kind":"weekly_all","percent":100,"resets_at":"2099-01-01T00:00:00+00:00"}],"extra_usage":{"is_enabled":true,"monthly_limit":200000,"used_credits":0,"currency":"USD","decimal_places":2,"spend_limit_reached":false}}"#
    )
    let sbd = try Instance(
      accounts: ["A"], inheriting: .unset,
      config: [
        "usage": ["url": .string(fake.url), "pollSeconds": 0, "keychain": false],
        "autoContinue": ["quietSeconds": 60],
      ])
    try sbd.sb("account", "use", "A")
    try sbd.signIn("A", token: "token-a")
    let s = try sbd.new(prompt: "offer", name: "t")
    _ = try sbd.waitFor(s.id, "the offer") { $0.state == .canContinue }
    try sbd.advanceClock(61_000)
    #expect(try sbd.blocker(s.id) == nil)

    #expect(try sbd.usage(of: "A").credits?.isSpent == false)

    #expect(try sbd.blocker(s.id) == "no quota left for \(sbd.account("A"))")
  }

  /// The credits in weekly-spent-with-credits.json: $1,004.95 used of a $2,000.00 cap.
  static let recordedCredits = UsageCredits(
    used: 100_495, limit: 200_000, decimals: 2, currency: "USD", capReached: false)

  @Test func reportsTheUsageCreditsThatTheEndpointAnswers() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "token-a")
    fake.reply(try FakeUsage.recorded("weekly-spent-with-credits"))

    let a = try sbd.usage(of: "A")

    #expect(a.error == nil)
    #expect(a.credits == Self.recordedCredits)
    #expect(a.limits.map(\.percent) == [0, 100, 0])
  }

  @Test func aFailedReadKeepsTheCreditsOfTheReadBeforeIt() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "token-a")
    fake.reply(try FakeUsage.recorded("weekly-spent-with-credits"))
    #expect(try sbd.usage(of: "A").credits == Self.recordedCredits)
    fake.reply("", status: 500)

    let after = try sbd.usage(of: "A")

    #expect(after.error?.contains("500") == true)
    #expect(after.credits == Self.recordedCredits)
  }

  /// Only a failed read keeps the last credits. A good read that reports credits off replaces them.
  @Test func aGoodReadWithCreditsOffDropsTheCreditsOfTheReadBeforeIt() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "token-a")
    fake.reply(try FakeUsage.recorded("weekly-spent-with-credits"))
    #expect(try sbd.usage(of: "A").credits == Self.recordedCredits)
    fake.reply(try FakeUsage.recorded("weekly-spent"))

    let after = try sbd.usage(of: "A")

    #expect(after.error == nil)
    #expect(after.credits == nil)
  }

  /// A zero in place of the missing amount would show the whole cap as left.
  @Test func aGoodReadWithoutAUsedAmountDoesNotShowTheWholeCapAsLeft() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "token-a")
    let week = #""limits":[{"kind":"weekly_all","percent":100,"resets_at":"2099-01-01T00:00:00+00:00"}]"#
    fake.reply(
      #"{\#(week),"extra_usage":{"is_enabled":true,"monthly_limit":10000,"used_credits":9000.0,"currency":"USD","decimal_places":2,"spend_limit_reached":false}}"#
    )
    #expect(try sbd.usage(of: "A").credits == UsageCredits(used: 9_000, limit: 10_000))
    fake.reply(
      #"{\#(week),"extra_usage":{"is_enabled":true,"monthly_limit":10000,"used_credits":null,"currency":"USD","decimal_places":2,"spend_limit_reached":false}}"#
    )

    let after = try sbd.usage(of: "A")

    #expect(after.error == nil)
    #expect(after.credits == nil)
    #expect(!after.creditsCover())
    #expect(try !sbd.sb("usage").contains("Usage credits"))
  }

  /// The failed read keeps the credits, and claude asks the account for a login, so they cover nothing.
  @Test func aSignedOutAccountKeepsItsCreditsButTheyCoverNothing() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "token-a")
    fake.reply(try FakeUsage.recorded("weekly-spent-with-credits"))
    let limits = try sbd.usage(of: "A").limits
    let spent = AccountUsage(name: "A", folder: sbd.account("A"), limits: limits, credits: Self.recordedCredits)
    try #require(spent.creditsCover(now: 0))
    try FileManager.default.removeItem(atPath: "\(sbd.account("A"))/.credentials.json")

    let after = try sbd.usage(of: "A")

    #expect(after.signedOut == true)
    #expect(after.credits == Self.recordedCredits)
    #expect(after.limits == limits)
    #expect(!after.creditsCover(now: 0))
  }

  @Test func theTextOutputSaysThatACapWithoutAnAmountIsReached() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "token-a")
    fake.reply(
      #"{"limits":[],"extra_usage":{"is_enabled":true,"monthly_limit":null,"used_credits":500,"currency":"USD","decimal_places":2,"spend_limit_reached":true}}"#
    )

    let line = try #require(try sbd.sb("usage").components(separatedBy: "\n").first { $0.contains("Usage credits") })

    #expect(line == "  \(UsageCredits(used: 500, limit: nil, capReached: true).summary())")
    #expect(line.hasSuffix("cap reached"))
  }

  /// sb formats the line in its own locale, which this process shares.
  @Test func theTextOutputShowsTheCreditsLeft() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "token-a")
    fake.reply(try FakeUsage.recorded("weekly-spent-with-credits"))

    let out = try sbd.sb("usage")

    #expect(out.components(separatedBy: "\n").contains("  \(Self.recordedCredits.summary())"))
  }

  @Test func theTextOutputHasNoCreditsLineWhenCreditsAreOff() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "token-a")
    fake.reply(try FakeUsage.recorded("weekly-spent"))

    #expect(try !sbd.sb("usage").contains("Usage credits"))
  }

  // MARK: Failures

  @Test func anAccountWithNoCredentialsIsNotSignedIn() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)

    let a = try sbd.usage(of: "A")

    #expect(a.error?.contains("not signed in") == true)
    #expect(a.signedOut == true)
    #expect(a.limits.isEmpty)
    #expect(fake.requests.isEmpty)
  }

  @Test(arguments: [
    #"{"claudeAiOauth":{"expiresAt":4102444800000}}"#, #"{"claudeAiOauth":{"accessToken":""}}"#, "not json", "",
  ])
  func credentialsWithoutATokenSendNoRequest(_ text: String) throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try text.write(toFile: "\(sbd.account("A"))/.credentials.json", atomically: true, encoding: .utf8)

    let a = try sbd.usage(of: "A")

    #expect(a.error != nil)
    #expect(a.signedOut == true)
    #expect(fake.requests.isEmpty)
  }

  @Test func anHTTPErrorReportsTheStatus() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "token-a")
    fake.reply(#"{"type":"error","error":{"type":"rate_limit_error","message":"Rate limited"}}"#, status: 429)

    let a = try sbd.usage(of: "A")

    #expect(a.error?.contains("429") == true)
    #expect(a.signedOut == nil)
  }

  @Test func aFailedReadKeepsTheLimitsOfTheReadBeforeIt() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "token-a")
    let before = try sbd.usage(of: "A")
    #expect(before.limits.map(\.percent) == [47, 20, 0])
    fake.reply("", status: 500)

    let after = try sbd.usage(of: "A")

    #expect(after.error?.contains("500") == true)
    #expect(after.limits == before.limits)
  }

  @Test func aReadAfterAFailureClearsTheError() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "token-a")
    fake.reply("", status: 429)
    _ = try sbd.usage(of: "A")
    fake.reply(try FakeUsage.recorded("weekly-spent"))

    let a = try sbd.usage(of: "A")

    #expect(a.error == nil)
    #expect(a.limits.map(\.percent) == [0, 100, 0])
  }

  @Test func theTextOutputMarksAnAccountThatFailed() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)

    let out = try sbd.sb("usage")

    #expect(out.contains("✗"))
    #expect(out.contains("not signed in"))
  }

  // MARK: Token refresh

  @Test func anExpiredTokenIsRefreshedThroughClaudeUnderTheAccount() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "stale-token", expiresAt: 1)
    try sbd.signIn("A", token: "fresh-token", file: "refreshed-credentials.json")

    let a = try sbd.usage(of: "A")

    #expect(sbd.refreshCalls().map(\.account) == [sbd.account("A")])
    #expect(fake.requests.map(\.authorization) == ["Bearer fresh-token"])
    #expect(a.error == nil)
    #expect(a.limits.map(\.percent) == [47, 20, 0])
  }

  @Test func anExpiredTokenThatClaudeCannotRefreshSendsNoRequest() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "stale-token", expiresAt: 1)

    let a = try sbd.usage(of: "A")

    #expect(sbd.refreshCalls().count == 1)
    #expect(fake.requests.isEmpty)
    #expect(a.error?.contains("could not refresh") == true)
    #expect(a.signedOut == nil)
    #expect(a.limits.isEmpty)
  }

  /// sbd refreshes a token that expires within 60 s, so the request can't
  /// arrive with a token that expired on the way.
  @Test func aTokenThatExpiresWithinAMinuteIsRefreshed() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "stale-token", expiresAt: nowMs() + 30_000)
    try sbd.signIn("A", token: "fresh-token", file: "refreshed-credentials.json")

    _ = try sbd.usage(of: "A")

    #expect(sbd.refreshCalls().count == 1)
    #expect(fake.requests.map(\.authorization) == ["Bearer fresh-token"])
  }

  @Test func aTokenThatLastsLongerIsSentWithoutARefresh() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake)
    try sbd.signIn("A", token: "token-a", expiresAt: nowMs() + 600_000)
    try sbd.signIn("A", token: "fresh-token", file: "refreshed-credentials.json")

    _ = try sbd.usage(of: "A")

    #expect(sbd.refreshCalls().isEmpty)
    #expect(fake.requests.map(\.authorization) == ["Bearer token-a"])
  }
}
