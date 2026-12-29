import CryptoKit
import Foundation
import Testing

@testable import SwitchboardCore

/// A response from https://api.anthropic.com/api/oauth/usage. legacy.json
/// holds only the older `five_hour` and `seven_day` fields. The others were
/// recorded on 2026-11-03. weekly-spent-with-credits.json is weekly-spent.json
/// with the `extra_usage` of a later response from an account with usage
/// credits turned on.
func usageFixture(_ name: String) throws -> Data {
  let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/usage")
  return try Data(contentsOf: dir.appendingPathComponent("\(name).json"))
}

func parsedUsage(_ name: String) throws -> [UsageLimit] { try Usage.parse(usageFixture(name)) }

/// A legacy response with no open 5-hour window.
let legacyWithoutASession = Data(
  #"{"five_hour": null, "seven_day": {"utilization": 75.0, "resets_at": "2026-11-04T19:59:59.752373+00:00"}}"#.utf8)

@Suite struct UsageParseTests {
  @Test func aResponseWithASessionWindowListsEachLimit() throws {
    let limits = try parsedUsage("with-session")

    #expect(limits.map(\.kind) == ["session", "weekly_all", "weekly_scoped"])
    #expect(limits.map(\.label) == ["Session (5h)", "Week (all models)", "Week (Fable)"])
    #expect(limits.map(\.percent) == [47, 20, 0])
    #expect(limits.map(\.severity) == ["normal", "normal", "normal"])
  }

  @Test func resetTimesDropTheEndpointsMicroseconds() throws {
    let limits = try parsedUsage("with-session")

    #expect(
      limits.map(\.resetsAt) == [
        ms("2026-11-03T20:10:00.743Z"), ms("2026-11-07T11:00:00.743Z"), ms("2026-11-07T11:00:00.000Z"),
      ])
  }

  @Test func aResponseWithoutASessionWindowGetsAnUnusedSessionFirst() throws {
    let limits = try parsedUsage("no-session")

    #expect(limits.map(\.kind) == ["session", "weekly_all", "weekly_scoped"])
    #expect(limits.map(\.label) == ["Session (5h)", "Week (all models)", "Week (Fable)"])
    #expect(limits.map(\.percent) == [0, 75, 0])
    #expect(limits.map(\.resetsAt) == [nil, ms("2026-11-04T19:59:59.752Z"), ms("2026-11-04T20:00:00.000Z")])
  }

  @Test func aSpentWeekReportsOneHundredPercent() throws {
    let limits = try parsedUsage("weekly-spent")

    #expect(limits.map(\.kind) == ["session", "weekly_all", "weekly_scoped"])
    #expect(limits.map(\.percent) == [0, 100, 0])
    #expect(limits.map(\.resetsAt) == [nil, ms("2026-11-03T23:59:59.769Z"), ms("2026-11-04T00:00:00.000Z")])
    #expect(limits.first { $0.kind == "weekly_all" }?.severity == "critical")
  }

  @Test func aLegacyResponseReadsTheFiveHourAndSevenDayFields() throws {
    let limits = try parsedUsage("legacy")

    #expect(limits.map(\.kind) == ["session", "weekly_all"])
    #expect(limits.map(\.label) == ["Session (5h)", "Week (all models)"])
    #expect(limits.map(\.percent) == [47, 20])
    #expect(limits.map(\.resetsAt) == [ms("2026-11-03T20:10:00.743Z"), ms("2026-11-07T11:00:00.743Z")])
  }

  @Test func aLegacyResponseWithNoFiveHourWindowGetsAnUnusedSession() throws {
    let limits = try Usage.parse(legacyWithoutASession)

    #expect(limits.map(\.kind) == ["session", "weekly_all"])
    #expect(limits.map(\.percent) == [0, 75])
    #expect(limits.map(\.resetsAt) == [nil, ms("2026-11-04T19:59:59.752Z")])
  }

  /// with-session.json and legacy.json carry the same five_hour and
  /// seven_day numbers, so both fields must read the same session and week.
  @Test func theLimitsListAndTheLegacyFieldsReadTheSameSessionAndWeek() throws {
    func comparable(_ limits: [UsageLimit]) -> [String] {
      limits.filter { $0.kind != "weekly_scoped" }.map {
        "\($0.kind)|\($0.label)|\($0.percent)|\($0.resetsAt.map { "\($0)" } ?? "nil")"
      }
    }

    #expect(try comparable(parsedUsage("with-session")) == comparable(parsedUsage("legacy")))
  }

  @Test(arguments: ["not json", "<html><body>502 Bad Gateway</body></html>", ""])
  func aBodyThatIsNotJSONThrows(_ body: String) {
    #expect(throws: (any Error).self) { try Usage.parse(Data(body.utf8)) }
  }
}

/// The usage endpoint reports no 5-hour session for an Ultra plan, so parse
/// adds the unused session only for plans that have one.
@Suite struct UsagePlanTests {
  @Test(arguments: ["Ultra", "ultra", " Ultra "])
  func anUltraPlanHasNoSessionLimit(_ plan: String) {
    #expect(!Usage.hasSessionLimit(plan: plan))
  }

  @Test(arguments: [nil, "", "Pro", "Max", "Team", "Ultrafast", "Not Ultra"] as [String?])
  func everyOtherPlanHasASessionLimit(_ plan: String?) {
    #expect(Usage.hasSessionLimit(plan: plan))
  }

  @Test func anUltraResponseWithoutASessionListsOnlyTheWeeks() throws {
    #expect(try Usage.parse(usageFixture("no-session"), plan: "Ultra").map(\.kind) == ["weekly_all", "weekly_scoped"])
    #expect(try Usage.parse(legacyWithoutASession, plan: "Ultra").map(\.kind) == ["weekly_all"])
  }

  @Test func anUltraResponseKeepsASessionThatTheEndpointReports() throws {
    let limits = try Usage.parse(usageFixture("with-session"), plan: "Ultra")

    #expect(limits.map(\.kind) == ["session", "weekly_all", "weekly_scoped"])
    #expect(limits.map(\.percent) == [47, 20, 0])
  }

  @Test func anotherPlanGetsAnUnusedSessionFirst() throws {
    #expect(
      try Usage.parse(usageFixture("no-session"), plan: "Pro").map(\.kind) == [
        "session", "weekly_all", "weekly_scoped",
      ])
    #expect(try Usage.parse(legacyWithoutASession, plan: "Pro").map(\.kind) == ["session", "weekly_all"])
  }
}

@Suite struct UsageCredentialsTests {
  @Test func readsTheAccessTokenAndExpiry() throws {
    let data = Data(
      #"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-abc","refreshToken":"sk-ant-ort01-def","expiresAt":4102444800000,"scopes":["user:inference"],"subscriptionType":"max"}}"#
        .utf8)

    let credentials = try #require(Usage.credentials(from: data))

    #expect(credentials.token == "sk-ant-oat01-abc")
    #expect(credentials.expiresAt == 4_102_444_800_000)
  }

  /// `security find-generic-password -w` ends its output with a newline.
  @Test func readsTheKeychainsOutputWithItsTrailingNewline() throws {
    let data = Data("{\"claudeAiOauth\":{\"accessToken\":\"tok\",\"expiresAt\":4102444800000}}\n".utf8)

    #expect(Usage.credentials(from: data)?.token == "tok")
  }

  @Test(arguments: [
    #"{"claudeAiOauth":{"expiresAt":4102444800000}}"#,
    #"{"claudeAiOauth":{"accessToken":"","expiresAt":4102444800000}}"#,
    #"{"claudeAiOauth":{"accessToken":null,"expiresAt":4102444800000}}"#,
    #"{"claudeAiOauth":{"accessToken":42,"expiresAt":4102444800000}}"#,
    #"{"claudeAiOauth":null}"#,
    #"{"mcpOAuth":{"accessToken":"tok"}}"#,
    #"{}"#,
  ])
  func credentialsWithoutAnAccessTokenReadAsNone(_ text: String) {
    #expect(Usage.credentials(from: Data(text.utf8)) == nil)
  }

  @Test(arguments: ["", "not json", #"{"claudeAiOauth":{"accessToken":"tok""#, "[]"])
  func malformedCredentialsReadAsNone(_ text: String) {
    #expect(Usage.credentials(from: Data(text.utf8)) == nil)
  }
}

@Suite struct UsageKeychainServiceTests {
  func service(hashing path: String) -> String {
    let hex = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    return "Claude Code-credentials-\(hex.prefix(8))"
  }

  @Test(arguments: ["~/.claude", "~/.claude/", ClaudeAccount.defaultFolder, "\(NSHomeDirectory())/./.claude"])
  func theDefaultAccountUsesTheServiceWithoutASuffix(_ folder: String) {
    #expect(ClaudeAccount(folder: folder).keychainService == "Claude Code-credentials")
  }

  /// sha256("/Users/someone/.claude-work") starts with 18cc900a.
  @Test func anotherAccountAddsTheFirstEightHexDigitsOfTheFoldersSHA256() {
    #expect(ClaudeAccount(folder: "/Users/someone/.claude-work").keychainService == "Claude Code-credentials-18cc900a")
  }

  /// Switchboard sets CLAUDE_CONFIG_DIR to the normalized folder, so claude
  /// hashes that string, whatever form the config names the folder in.
  @Test(arguments: [
    "/Users/someone/.claude-work/", "/Users/someone/./.claude-work", "/Users/someone/x/../.claude-work",
  ])
  func theHashUsesTheNormalizedFolder(_ folder: String) {
    #expect(ClaudeAccount(folder: folder).keychainService == "Claude Code-credentials-18cc900a")
  }

  @Test func aTildeFolderHashesTheExpandedPath() {
    #expect(
      ClaudeAccount(folder: "~/.claude-work").keychainService == service(hashing: "\(NSHomeDirectory())/.claude-work"))
  }

  /// Only Claude's default account runs with CLAUDE_CONFIG_DIR unset. A
  /// folder named .claude in another place is another account.
  @Test(arguments: ["/tmp/.claude", "\(NSHomeDirectory())/.claude-default", "\(NSHomeDirectory())/other/.claude"])
  func aFolderThatOnlyLooksLikeTheDefaultGetsASuffix(_ folder: String) {
    #expect(ClaudeAccount(folder: folder).keychainService == service(hashing: ClaudeAccount.normalize(folder)))
  }
}

/// The Keychain account under which claude 2.1.358 keeps its login. It depends on USER only.
@Suite struct UsageKeychainAccountTests {
  @Test(arguments: [[:], ["LOGNAME": "haacked"]] as [[String: String]])
  func withoutUSERTheAccountIsUnknown(_ environment: [String: String]) {
    #expect(ClaudeAccount.keychainAccount(environment: environment) == "unknown")
  }

  @Test(arguments: ["haacked", "phil.haack-2", "a_b", "ZOE9", "-", "unknown"])
  func aPlainUSERIsTheAccount(_ user: String) {
    #expect(ClaudeAccount.keychainAccount(environment: ["USER": user, "LOGNAME": "other"]) == user)
  }

  @Test(arguments: [
    "", "a:b", "a b", "a/b", "haacked\n", "\nhaacked", "caf\u{E9}", "cafe\u{301}", "haacked\u{663}", "\u{FF11}",
  ])
  func anyOtherUSERUsesClaudesFixedAccount(_ user: String) {
    #expect(ClaudeAccount.keychainAccount(environment: ["USER": user, "LOGNAME": "other"]) == "claude-code-user")
  }
}

/// `sb usage --json` writes `"source": "rollout"` for a Codex reading from a rollout and leaves it out of a reading
/// that sbd fetched.
@Suite struct UsageSourceTests {
  func encoded(_ reading: AccountUsage) throws -> JSON {
    try JSONCoding.decoder.decode(JSON.self, from: JSONCoding.encoder.encode(reading))
  }

  let limits = [UsageLimit(kind: "session", label: "5-hour", percent: 40, resetsAt: 1_795_209_852_000)]
  let now: Int64 = 1_795_200_000_000
  let threeHoursAgo: Int64 = 1_795_200_000_000 - 3 * 3_600_000

  func rollout(checked: Int64? = 1) -> AccountUsage {
    AccountUsage(name: "codex", folder: "/c", limits: limits, checked: checked, agent: .codex, source: .rollout)
  }

  func live(checked: Int64? = 1) -> AccountUsage {
    AccountUsage(name: "codex", folder: "/c", limits: limits, checked: checked, agent: .codex)
  }

  @Test func aRolloutReadingKeepsTheRolloutSource() throws {
    let json = try encoded(rollout())

    #expect(json["source"]?.string == "rollout")
    #expect(try JSONCoding.convert(json, to: AccountUsage.self) == rollout())
  }

  /// A live Codex reading carries no `source`, the same as a Claude reading that sbd fetched.
  @Test func aLiveCodexReadingHasNoSource() throws {
    let json = try encoded(live())

    #expect(json.object?.keys.contains("source") == false)
    #expect(try JSONCoding.convert(json, to: AccountUsage.self) == live())
  }

  /// An older sbd writes `"source": "rollout"` on every Codex row, and `sb` and the app read its rows during an
  /// update.
  @Test func aCodexRowFromAnOlderSbdDecodesAsARolloutReading() throws {
    let row = Data(
      #"{"name":"codex","folder":"/c","limits":[{"kind":"session","label":"5-hour","percent":40,"resetsAt":1795209852000}],"checked":1,"agent":"codex","source":"rollout"}"#
        .utf8)

    let decoded = try JSONCoding.decoder.decode(AccountUsage.self, from: row)

    #expect(decoded.source == .rollout)
    #expect(decoded.agent == .codex)
    #expect(decoded.reported(now: 2) != nil)
  }

  /// A newer sbd may write a source that this one doesn't know. A decode that threw would fail the whole usage list.
  @Test(arguments: [#""account""#, "5", "null", #"{"kind":"rollout"}"#])
  func anUnknownSourceDecodesAsNoSource(_ source: String) throws {
    let row = Data(
      #"{"name":"codex","folder":"/c","limits":[{"kind":"session","label":"5-hour","percent":40,"resetsAt":1795209852000}],"checked":1,"agent":"codex","source":\#(source)}"#
        .utf8)

    let decoded = try JSONCoding.decoder.decode(AccountUsage.self, from: row)

    #expect(decoded.source == nil)
    #expect(decoded.limits.map(\.percent) == [40])
    #expect(decoded.reported(now: 2) == nil)
  }

  @Test func aRolloutReadingSaysWhenCodexReportedIt() {
    #expect(
      rollout(checked: threeHoursAgo).reported(now: now) == "reported \(ago(threeHoursAgo, now: now)) ago")
  }

  /// sbd keeps a live reading when later live reads fail, and records no error, so only the age shows it is old.
  @Test func anOldLiveCodexReadingSaysWhenSbdReadIt() {
    #expect(live(checked: threeHoursAgo).reported(now: now) == "read \(ago(threeHoursAgo, now: now)) ago")
  }

  @Test func aRecentLiveCodexReadingSaysNothingAboutItsAge() {
    #expect(live(checked: now - 5 * 60_000).reported(now: now) == nil)
  }

  @Test func aClaudeReadingSaysNothingAboutWhenItWasReported() {
    let claude = AccountUsage(name: "a", folder: "/a", limits: limits, checked: threeHoursAgo)

    #expect(claude.reported(now: now) == nil)
  }

  @Test func aRolloutReadingWithoutLimitsSaysNothingAboutWhenItWasReported() {
    let empty = AccountUsage(name: "codex", folder: "/c", checked: threeHoursAgo, agent: .codex, source: .rollout)

    #expect(empty.reported(now: now) == nil)
  }

  @Test func aClaudeReadingHasNoSource() throws {
    #expect(try encoded(AccountUsage(name: "a", folder: "/a"))["source"] == nil)
  }

  @Test func aDecodedCodexReadingKeepsItsAgent() throws {
    let reading = AccountUsage(name: "codex", folder: "/c", checked: 1, agent: .codex)

    #expect(try JSONCoding.convert(try encoded(reading), to: AccountUsage.self) == reading)
  }

  /// An older sbd writes no `agent`, and `sb` and the app read its rows during an update.
  @Test func aRowWithoutAnAgentIsAClaudeRow() throws {
    let usage = Data(#"{"name":"a","folder":"/a","limits":[]}"#.utf8)
    let account = Data(#"{"name":"a","folder":"/a","active":true,"sessions":0}"#.utf8)

    #expect(try JSONCoding.decoder.decode(AccountUsage.self, from: usage).agent == .claude)
    #expect(try JSONCoding.decoder.decode(AccountInfo.self, from: account).agent == .claude)
  }
}

@Suite struct UsageBudgetTests {
  func reading(_ limits: [UsageLimit], error: String? = nil) -> AccountUsage {
    AccountUsage(name: "A", folder: "/tmp/A", email: nil, limits: limits, checked: 1, error: error)
  }

  func limit(_ kind: String, _ percent: Double, resetsAt: Int64?) -> UsageLimit {
    UsageLimit(kind: kind, label: kind, percent: percent, resetsAt: resetsAt, severity: nil)
  }

  @Test func limitsUnderOneHundredPercentLeaveBudget() throws {
    #expect(reading(try parsedUsage("with-session")).budget(now: 0) == .left)
  }

  @Test func aSpentWeekIsSpentUntilItResets() throws {
    #expect(
      reading(try parsedUsage("weekly-spent")).budget(now: 0) == .spent(resetsAt: ms("2026-11-03T23:59:59.769Z")))
  }

  @Test func aLimitAtTheThresholdCountsAsSpent() throws {
    #expect(
      reading(try parsedUsage("with-session")).budget(limit: 47, now: 0)
        == .spent(resetsAt: ms("2026-11-03T20:10:00.743Z")))
  }

  @Test func aLimitJustUnderTheThresholdLeavesBudget() throws {
    #expect(reading(try parsedUsage("with-session")).budget(limit: 47.5, now: 0) == .left)
  }

  @Test func aLimitIsSpentUntilItsResetPasses() {
    let session = limit("session", 100, resetsAt: 10)
    #expect(session.isSpent(now: 0))
    #expect(!session.isSpent(now: 10))
    #expect(limit("weekly_all", 100, resetsAt: nil).isSpent(now: .max - 1))
    #expect(!limit("weekly_all", 99.9, resetsAt: 10).isSpent(now: 0))
  }

  /// Every spent limit must reset before the account has budget again.
  @Test func severalSpentLimitsWaitForTheLatestReset() {
    let limits = [
      limit("session", 100, resetsAt: 3_000), limit("weekly_all", 100, resetsAt: 9_000),
      limit("weekly_scoped", 100, resetsAt: 5_000),
    ]

    #expect(reading(limits).budget(now: 0) == .spent(resetsAt: 9_000))
  }

  @Test func aLaterResetOfALimitWithRoomDoesNotCount() {
    let limits = [limit("session", 100, resetsAt: 3_000), limit("weekly_all", 50, resetsAt: 9_000)]

    #expect(reading(limits).budget(now: 0) == .spent(resetsAt: 3_000))
  }

  @Test func aLimitOverOneHundredPercentIsSpent() {
    #expect(reading([limit("weekly_all", 104, resetsAt: 9_000)]).budget(now: 0) == .spent(resetsAt: 9_000))
  }

  @Test func aSpentLimitWithNoResetTimeIsSpentWithNoReset() {
    #expect(reading([limit("weekly_all", 100, resetsAt: nil)]).budget(now: 0) == .spent(resetsAt: nil))
  }

  @Test func aFailedReadingWithNoLimitsIsUnknown() {
    let budget = reading([], error: "not signed in").budget(now: 0)

    guard case .unknown(let reason) = budget else {
      Issue.record("budget is \(budget)")
      return
    }
    #expect(reason.contains("not signed in"))
  }

  /// A failure keeps the previous limits, so the budget still reads from them.
  @Test func aFailedReadingThatKeptItsLimitsUsesThem() throws {
    let spent = reading(try parsedUsage("weekly-spent"), error: "the usage endpoint answered 429")
    let left = reading(try parsedUsage("with-session"), error: "the usage endpoint answered 429")

    #expect(spent.budget(now: 0) == .spent(resetsAt: ms("2026-11-03T23:59:59.769Z")))
    #expect(left.budget(now: 0) == .left)
  }

  /// A reading can be older than the reset of a limit it saw spent.
  @Test func aSpentLimitWhoseResetHasPassedLeavesBudget() {
    let limits = [limit("session", 100, resetsAt: 3_000), limit("weekly_all", 100, resetsAt: 9_000)]

    #expect(reading(limits).budget(now: 3_000) == .spent(resetsAt: 9_000))
    #expect(reading(limits).budget(now: 9_000) == .left)
  }
}

@Suite struct UsageUntilTests {
  @Test(arguments: [
    (Int64(-5_000), "now"), (59_000, "now"), (60_000, "in 1m"), (300_000, "in 5m"),
    (3_600_000, "in 1h 0m"), (3 * 86_400_000 + 4 * 3_600_000, "in 3d 4h"),
  ])
  func untilNamesTheWaitInTheLargestUnits(_ ms: Int64, _ text: String) {
    #expect(Usage.until(ms, now: 0) == text)
  }
}

@Suite struct UsageSettingsTests {
  @Test func defaultsReadTheRealEndpointEveryFiveMinutesFromTheKeychain() {
    let settings = UsageSettings()

    #expect(settings.url == "https://api.anthropic.com/api/oauth/usage")
    #expect(settings.pollSeconds == 300)
    #expect(settings.keychain == true)
    #expect(settings.security == "/usr/bin/security")
  }

  @Test func aPartialObjectKeepsTheOtherDefaults() throws {
    let settings = try JSONCoding.decode(UsageSettings.self, from: #"{"pollSeconds": 0}"#)

    #expect(settings.pollSeconds == 0)
    #expect(settings.url == UsageSettings().url)
    #expect(settings.keychain == true)
    #expect(settings.security == "/usr/bin/security")
  }

  @Test func theConfigReadsItsUsageObject() throws {
    let config = try JSONCoding.decode(
      Config.self,
      from: #"{"usage": {"url": "http://127.0.0.1:9/u", "pollSeconds": 0, "keychain": false, "security": "/tmp/s"}}"#
    )

    #expect(config.usage.url == "http://127.0.0.1:9/u")
    #expect(config.usage.pollSeconds == 0)
    #expect(config.usage.keychain == false)
    #expect(config.usage.security == "/tmp/s")
  }
}

/// The `extra_usage` object of the usage endpoint reports the account's usage credits in the currency's minor units.
@Suite struct UsageCreditsParseTests {
  /// The credits in weekly-spent-with-credits.json: $1,004.95 used of a $2,000.00 cap.
  static let recorded = UsageCredits(used: 100_495, limit: 200_000, decimals: 2, currency: "USD", capReached: false)

  /// A response whose `extra_usage` has credits on, with the recorded amounts and the given currency and cap state.
  static func response(currency: String = "USD", decimalPlaces: Int = 2, spendLimitReached: Bool = false) -> Data {
    Data(
      #"{"limits": [], "extra_usage": {"is_enabled": true, "monthly_limit": 200000, "used_credits": 100495.0, "currency": "\#(currency)", "decimal_places": \#(decimalPlaces), "spend_limit_reached": \#(spendLimitReached)}}"#
        .utf8)
  }

  @Test func aResponseWithCreditsOnReadsTheirAmountsInMinorUnits() throws {
    #expect(Usage.credits(try usageFixture("weekly-spent-with-credits")) == Self.recorded)
  }

  @Test func anUnusedCreditCapReadsAsNothingUsed() throws {
    #expect(
      Usage.credits(try usageFixture("with-session"))
        == UsageCredits(used: 0, limit: 100_000, decimals: 2, currency: "USD", capReached: false))
  }

  /// The fixture differs from weekly-spent.json only in `extra_usage`. Its limits must match.
  @Test func creditsDoNotChangeTheLimitsOfTheSameResponse() throws {
    #expect(try parsedUsage("weekly-spent-with-credits") == parsedUsage("weekly-spent"))
  }

  /// no-session.json has credits off but still reports a cap and a currency.
  @Test(arguments: ["weekly-spent", "no-session", "legacy"])
  func aRecordedResponseWithCreditsOffOrMissingHasNone(_ name: String) throws {
    #expect(Usage.credits(try usageFixture(name)) == nil)
  }

  @Test(arguments: [
    #"{"limits": []}"#,
    #"{"limits": [], "extra_usage": null}"#,
    #"{"limits": [], "extra_usage": {"monthly_limit": 200000, "used_credits": 5, "currency": "USD", "decimal_places": 2}}"#,
    #"{"limits": [], "extra_usage": {"is_enabled": false, "monthly_limit": 200000, "used_credits": 5, "currency": "USD", "decimal_places": 2}}"#,
    #"{"limits": [], "extra_usage": {"is_enabled": "true", "monthly_limit": 200000, "used_credits": 5, "currency": "USD", "decimal_places": 2}}"#,
  ])
  func anExtraUsageThatIsNotTurnedOnHasNoCredits(_ body: String) {
    #expect(Usage.credits(Data(body.utf8)) == nil)
  }

  @Test(arguments: ["not json", "<html><body>502 Bad Gateway</body></html>", "", "[]", "null"])
  func aBodyThatIsNotAJSONObjectHasNoCredits(_ body: String) {
    #expect(Usage.credits(Data(body.utf8)) == nil)
  }

  @Test func aReachedSpendLimitReadsAsCapReached() {
    #expect(Usage.credits(Self.response(spendLimitReached: true))?.capReached == true)
  }

  /// The endpoint writes `used_credits` with a fraction and `monthly_limit` without one. Either form reads the same.
  @Test(arguments: [
    #""monthly_limit": 200000, "used_credits": 100495"#,
    #""monthly_limit": 200000.0, "used_credits": 100495.0"#,
    #""monthly_limit": 200000, "used_credits": 100495.0"#,
  ])
  func wholeAndFractionalAmountsReadTheSame(_ amounts: String) {
    let body = Data(
      #"{"extra_usage": {"is_enabled": true, \#(amounts), "currency": "USD", "decimal_places": 2, "spend_limit_reached": false}}"#
        .utf8)

    #expect(Usage.credits(body) == Self.recorded)
  }

  /// A response with these amounts and credits on.
  static func response(amounts: String, decimalPlaces: String = "2") -> Data {
    Data(
      #"{"extra_usage": {"is_enabled": true, \#(amounts), "currency": "USD", "decimal_places": \#(decimalPlaces)}}"#
        .utf8)
  }

  /// A zero in place of an amount that the parser cannot read would show the whole cap as left. JSON numbers are
  /// Doubles, so two amounts at or above 2^53 can read as the same amount. Converting 1e30 or a large negative
  /// amount to an integer would trap. A negative fraction must not round to 0.
  @Test(arguments: [
    #""monthly_limit": 10000, "used_credits": null"#,
    #""monthly_limit": 10000"#,
    #""monthly_limit": 10000, "used_credits": "9000""#,
    #""monthly_limit": 10000, "used_credits": -1"#,
    #""monthly_limit": 10000, "used_credits": -0.25"#,
    #""monthly_limit": -0.25, "used_credits": 9000"#,
    #""monthly_limit": 9e18, "used_credits": -1e18"#,
    #""monthly_limit": 200000, "used_credits": -9223372036854775808"#,
    #""monthly_limit": 10000, "used_credits": 1e30"#,
    #""monthly_limit": 9007199254740993, "used_credits": 9007199254740992"#,
    #""monthly_limit": null, "used_credits": 9007199254740992"#,
    #""monthly_limit": "10000", "used_credits": 9000"#,
    #""monthly_limit": -1, "used_credits": 9000"#,
    #""monthly_limit": 1e30, "used_credits": 9000"#,
    #""monthly_limit": 9007199254740992, "used_credits": 9000"#,
  ])
  func anAmountThatCannotBeReadExactlyHasNoCredits(_ amounts: String) {
    #expect(Usage.credits(Self.response(amounts: amounts)) == nil)
  }

  @Test(arguments: [
    (#""monthly_limit": 10000, "used_credits": 0.0"#, UsageCredits(used: 0, limit: 10_000)),
    (#""monthly_limit": null, "used_credits": 500"#, UsageCredits(used: 500, limit: nil)),
    (#""used_credits": 500"#, UsageCredits(used: 500, limit: nil)),
    (
      #""monthly_limit": 9007199254740991, "used_credits": 9007199254740990"#,
      UsageCredits(used: 9_007_199_254_740_990, limit: 9_007_199_254_740_991)
    ),
  ])
  func aReadableUsedAmountReadsWithTheCapOrWithoutOne(_ amounts: String, _ expected: UsageCredits) {
    #expect(Usage.credits(Self.response(amounts: amounts)) == expected)
  }

  /// Converting it to an integer would trap.
  @Test func aDecimalCountThatDoesNotFitReadsAsTwo() {
    let amounts = #""monthly_limit": 200000, "used_credits": 100495"#

    #expect(Usage.credits(Self.response(amounts: amounts, decimalPlaces: "1e30")) == Self.recorded)
  }

  /// A count that fits in an Int64 but not in the 0...18 range would trap when `amount` builds the number.
  @Test(arguments: [19, 40_000, -1])
  func aDecimalCountOutsideTheRangeReadsAsTwo(_ places: Int) {
    #expect(Usage.credits(Self.response(decimalPlaces: places))?.decimals == 2)
  }

  @Test func theDecimalPlacesAndCurrencyComeFromTheResponse() {
    let credits = Usage.credits(Self.response(currency: "JPY", decimalPlaces: 0))

    #expect(credits?.decimals == 0)
    #expect(credits?.currency == "JPY")
  }
}

@Suite struct UsageCreditsTextTests {
  let english = Locale(identifier: "en_US")

  @Test func theSummaryNamesTheCreditsLeftAndTheCap() {
    #expect(UsageCreditsParseTests.recorded.summary(locale: english) == "Usage credits: $995.05 left of $2,000.00")
  }

  @Test func unusedCreditsLeaveTheWholeCap() {
    let credits = UsageCredits(used: 0, limit: 100_000, decimals: 2, currency: "USD")

    #expect(credits.summary(locale: english) == "Usage credits: $1,000.00 left of $1,000.00")
  }

  /// A hard-coded divisor of 100 would show ¥19.95 left of ¥20.00.
  @Test func aCurrencyWithoutMinorUnitsShowsWholeAmounts() {
    let credits = UsageCredits(used: 5, limit: 2_000, decimals: 0, currency: "JPY")

    #expect(credits.summary(locale: english) == "Usage credits: ¥1,995 left of ¥2,000")
  }

  @Test func threeDecimalPlacesShowThreeDigitsAfterThePoint() {
    let credits = UsageCredits(used: 500, limit: 12_345, decimals: 3, currency: "USD")

    #expect(credits.summary(locale: english) == "Usage credits: $11.845 left of $12.345")
  }

  @Test(arguments: [
    UsageCredits(used: 200_000, limit: 200_000, decimals: 2, currency: "USD"),
    UsageCredits(used: 250_000, limit: 200_000, decimals: 2, currency: "USD"),
    UsageCredits(used: 100_495, limit: 200_000, decimals: 2, currency: "USD", capReached: true),
    UsageCredits(used: 500, limit: nil, decimals: 2, currency: "USD", capReached: true),
  ])
  func spentCreditsDoNotClaimRoomLeft(_ credits: UsageCredits) {
    let summary = credits.summary(locale: english)

    #expect(summary.hasPrefix("Usage credits: "))
    #expect(!summary.contains("left"))
    #expect(summary.contains("reached"))
  }

  /// `sb usage` prints only the summary, so the summary says that a cap is reached even when the reading has no
  /// cap amount.
  @Test(arguments: [
    (UsageCredits(used: 100_495, limit: 200_000), "Usage credits: $995.05 left of $2,000.00"),
    (UsageCredits(used: 200_000, limit: 200_000), "Usage credits: $2,000.00 used, cap of $2,000.00 reached"),
    (UsageCredits(used: 250_000, limit: 200_000), "Usage credits: $2,500.00 used, cap of $2,000.00 reached"),
    (
      UsageCredits(used: 100_495, limit: 200_000, capReached: true),
      "Usage credits: $1,004.95 used, cap of $2,000.00 reached"
    ),
    (UsageCredits(used: 500, limit: nil), "Usage credits: $5.00 used"),
    (UsageCredits(used: 500, limit: nil, capReached: true), "Usage credits: $5.00 used, cap reached"),
    (UsageCredits(used: 0, limit: nil, capReached: true), "Usage credits: $0.00 used, cap reached"),
    (UsageCredits(used: 0, limit: 0), "Usage credits: $0.00 used, cap of $0.00 reached"),
  ])
  func theSummarySaysWhenTheCapIsReached(_ credits: UsageCredits, _ expected: String) {
    #expect(credits.summary(locale: english) == expected)
  }

  @Test func creditsWithoutACapNameWhatIsUsed() {
    let credits = UsageCredits(used: 100_495, limit: nil, decimals: 2, currency: "USD")

    #expect(credits.summary(locale: english) == "Usage credits: $1,004.95 used")
  }
}

@Suite struct UsageCreditsRoomTests {
  @Test func creditsUnderTheCapAreNotSpent() {
    #expect(!UsageCreditsParseTests.recorded.isSpent)
  }

  @Test func theLeftAmountIsTheCapLessWhatIsUsed() {
    #expect(UsageCreditsParseTests.recorded.left == 99_505)
  }

  /// The endpoint's flag and the amounts can each say that the cap is reached.
  @Test(arguments: [
    UsageCredits(used: 100_495, limit: 200_000, capReached: true),
    UsageCredits(used: 200_000, limit: 200_000),
    UsageCredits(used: 200_001, limit: 200_000),
    UsageCredits(used: 0, limit: 0),
    UsageCredits(used: 0, limit: nil, capReached: true),
  ])
  func aReachedCapIsSpent(_ credits: UsageCredits) {
    #expect(credits.isSpent)
  }

  @Test func usePastTheCapLeavesNothing() {
    #expect(UsageCredits(used: 250_000, limit: 200_000).left == 0)
  }

  @Test func creditsWithoutACapHaveNoLeftAmountAndAreNotSpent() {
    let credits = UsageCredits(used: 100_495, limit: nil)

    #expect(credits.left == nil)
    #expect(!credits.isSpent)
  }
}

/// Credits that still have room cover a spent plan limit for the menu's warning. `budget()` still reports the limit
/// spent, so sbd's gating does not change.
@Suite struct UsageCreditsCoverTests {
  let spentWeek = [UsageLimit(kind: "weekly_all", label: "Week (all models)", percent: 100, resetsAt: 9_000)]
  let roomyWeek = [UsageLimit(kind: "weekly_all", label: "Week (all models)", percent: 40, resetsAt: 9_000)]

  func reading(
    _ limits: [UsageLimit], credits: UsageCredits?, error: String? = nil, signedOut: Bool? = nil
  ) -> AccountUsage {
    AccountUsage(
      name: "max", folder: "/m", limits: limits, credits: credits, checked: 1, error: error, signedOut: signedOut)
  }

  @Test func creditsWithRoomCoverASpentLimit() {
    #expect(reading(spentWeek, credits: UsageCreditsParseTests.recorded).creditsCover(now: 0))
  }

  @Test func creditsWithRoomCoverTheRecordedSpentWeek() throws {
    let limits = try parsedUsage("weekly-spent-with-credits")
    let credits = Usage.credits(try usageFixture("weekly-spent-with-credits"))

    #expect(reading(limits, credits: credits).creditsCover(now: 0))
  }

  @Test(arguments: [
    UsageCredits(used: 100_495, limit: 200_000, capReached: true),
    UsageCredits(used: 200_000, limit: 200_000),
  ])
  func spentCreditsDoNotCoverASpentLimit(_ credits: UsageCredits) {
    #expect(!reading(spentWeek, credits: credits).creditsCover(now: 0))
  }

  @Test func aReadingWithoutCreditsIsNotCovered() {
    #expect(!reading(spentWeek, credits: nil).creditsCover(now: 0))
  }

  @Test func creditsCoverNothingWhileNoLimitIsSpent() {
    #expect(!reading(roomyWeek, credits: UsageCreditsParseTests.recorded).creditsCover(now: 0))
  }

  @Test func creditsCoverNothingOnceTheSpentLimitResets() {
    #expect(!reading(spentWeek, credits: UsageCreditsParseTests.recorded).creditsCover(now: 9_000))
  }

  @Test func creditsCoverNothingWhenAFailedReadHasNoLimits() {
    #expect(!reading([], credits: UsageCreditsParseTests.recorded, error: "timed out").creditsCover(now: 0))
  }

  /// A failed read keeps the limits and credits of the read before it. claude asks a signed-out account for a login,
  /// so its credits pay for nothing.
  @Test(arguments: [(nil, true), (false, true), (true, false)] as [(Bool?, Bool)])
  func creditsCoverASpentLimitUnlessTheAccountIsSignedOut(_ signedOut: Bool?, _ covers: Bool) {
    let error = signedOut == true ? "not signed in; run `claude` and /login" : nil
    let kept = reading(spentWeek, credits: UsageCreditsParseTests.recorded, error: error, signedOut: signedOut)

    #expect(kept.creditsCover(now: 0) == covers)
  }

  @Test func creditsCoverASpentLimitAfterAFailedReadThatIsNotASignOut() {
    let kept = reading(
      spentWeek, credits: UsageCreditsParseTests.recorded, error: "the usage endpoint answered HTTP 429")

    #expect(kept.creditsCover(now: 0))
  }

  /// Auto-continue, scheduled runs, triage, and Slack threads read `budget()`, which ignores credits.
  @Test func creditsWithRoomLeaveTheBudgetSpent() throws {
    let limits = try parsedUsage("weekly-spent-with-credits")
    let credits = Usage.credits(try usageFixture("weekly-spent-with-credits"))

    #expect(
      reading(limits, credits: credits).budget(now: 0) == .spent(resetsAt: ms("2026-11-03T23:59:59.769Z")))
  }
}

/// sbd sends readings to `sb` and the app as JSON. An older sbd sends rows without credits during an update.
@Suite struct UsageCreditsCodingTests {
  @Test func aReadingWithCreditsSurvivesARoundTrip() throws {
    let reading = AccountUsage(
      name: "max", folder: "/m", limits: [], credits: UsageCreditsParseTests.recorded, checked: 1)

    let decoded = try JSONCoding.decoder.decode(AccountUsage.self, from: JSONCoding.encoder.encode(reading))

    #expect(decoded == reading)
  }

  @Test func aRowWithoutCreditsHasNone() throws {
    let row = Data(#"{"name":"a","folder":"/a","limits":[]}"#.utf8)

    #expect(try JSONCoding.decoder.decode(AccountUsage.self, from: row).credits == nil)
  }

  @Test func aReadingWithoutCreditsWritesNoCreditsKey() throws {
    let encoded = try JSONCoding.decoder.decode(
      JSON.self, from: JSONCoding.encoder.encode(AccountUsage(name: "a", folder: "/a")))

    #expect(encoded["credits"] == nil)
  }
}
