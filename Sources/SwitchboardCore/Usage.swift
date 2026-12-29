import CryptoKit
import Foundation

/// The `usage` object in config.json.
public struct UsageSettings: Codable, Equatable, Sendable {
  /// The endpoint that claude's `/usage` reads. It reports the account's use
  /// and runs no model.
  public var url: String = "https://api.anthropic.com/api/oauth/usage"
  /// How often sbd reads every account's usage. 0 turns off the timer, and
  /// only `sb usage` reads it.
  public var pollSeconds: Double = 300
  /// Whether sbd reads the credentials from the login keychain before the
  /// account's .credentials.json. Tests turn it off, so they never read the
  /// user's logins.
  public var keychain = true
  /// The `security` program that reads claude's login from the login keychain. A test points it at a stub.
  public var security = "/usr/bin/security"

  public init() {}

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = UsageSettings()
    url = try c.decodeIfPresent(String.self, forKey: .url) ?? d.url
    pollSeconds = try c.decodeIfPresent(Double.self, forKey: .pollSeconds) ?? d.pollSeconds
    keychain = try c.decodeIfPresent(Bool.self, forKey: .keychain) ?? d.keychain
    security = try c.decodeIfPresent(String.self, forKey: .security) ?? d.security
  }
}

/// One limit of a Claude plan, such as the 5-hour session or the week.
public struct UsageLimit: Codable, Equatable, Sendable {
  /// `session`, `weekly_all`, or `weekly_scoped`, as the endpoint names it.
  public var kind: String
  public var label: String
  public var percent: Double
  /// When the limit resets, in ms since the epoch, or nil when no window is open.
  public var resetsAt: Int64?
  /// `normal`, `warning`, or `critical`, when the endpoint reports one.
  public var severity: String?

  public var isSession: Bool { kind == "session" }

  /// Whether the limit is at `limit` percent or more. A limit whose reset is
  /// at or before `now` counts as unused, because the reading can be older
  /// than the reset.
  public func isSpent(limit: Double = 100, now: Int64 = nowMs()) -> Bool {
    percent >= limit && (resetsAt ?? .max) > now
  }
}

/// The account's usage credits, which pay for use past the plan's limits. Amounts are in the currency's minor
/// units, so 200000 with 2 decimals is 2,000.00.
public struct UsageCredits: Codable, Equatable, Sendable {
  public var used: Int64
  /// The monthly cap, or nil when the endpoint reports none.
  public var limit: Int64?
  public var decimals: Int
  public var currency: String
  /// True when the endpoint says the account reached its cap.
  public var capReached: Bool

  public init(used: Int64, limit: Int64?, decimals: Int = 2, currency: String = "USD", capReached: Bool = false) {
    self.used = used
    self.limit = limit
    self.decimals = decimals
    self.currency = currency
    self.capReached = capReached
  }

  /// The credits left under the cap, or nil without a cap.
  public var left: Int64? { limit.map { max(0, $0 - used) } }

  /// Whether the credits can pay for no more use.
  public var isSpent: Bool { capReached || left == 0 }

  /// A line such as "Usage credits: $989.33 left of $2,000.00".
  public func summary(locale: Locale = .current) -> String {
    let used = amount(used, locale: locale)
    let cap = limit.map { amount($0, locale: locale) }
    if isSpent { return "Usage credits: \(used) used, cap\(cap.map { " of \($0)" } ?? "") reached" }
    guard let cap, let left else { return "Usage credits: \(used) used" }
    return "Usage credits: \(amount(left, locale: locale)) left of \(cap)"
  }

  private func amount(_ minor: Int64, locale: Locale) -> String {
    let value = NSDecimalNumber(mantissa: UInt64(abs(minor)), exponent: Int16(-decimals), isNegative: minor < 0)
    let format = NumberFormatter()
    format.numberStyle = .currency
    format.locale = locale
    format.currencyCode = currency
    format.minimumFractionDigits = decimals
    format.maximumFractionDigits = decimals
    return format.string(from: value) ?? "\(value) \(currency)"
  }
}

/// The last reading of one account's usage.
public struct AccountUsage: Codable, Equatable, Sendable {
  public var name: String
  public var folder: String
  public var email: String?
  public var limits: [UsageLimit]
  /// The account's usage credits, or nil when they are off or the reading predates them.
  public var credits: UsageCredits?
  /// When sbd read the limits, or for a `rollout` reading when Codex reported them, in ms since the epoch.
  public var checked: Int64?
  /// Why the last read failed. `limits` then holds the reading before it.
  public var error: String?
  /// True when the account holds no login, so its agent would ask for one.
  /// nil means signed in, or a reading from an sbd that does not report it.
  public var signedOut: Bool?
  /// The agent that the account's sessions run. An sbd that reads only Claude accounts leaves it out.
  public var agent: Agent

  /// `rollout` for a Codex reading whose limits come from the newest Codex rollout. `checked` is then the time
  /// Codex reported them. nil for a reading that sbd fetched at `checked`: a Claude reading from the usage endpoint,
  /// or a Codex reading from `codex app-server`.
  public var source: Source?

  /// Where a reading's limits come from, when they did not come from a read at `checked`.
  public enum Source: String, Codable, Sendable {
    case rollout
  }

  public init(
    name: String, folder: String, email: String? = nil, limits: [UsageLimit] = [], credits: UsageCredits? = nil,
    checked: Int64? = nil, error: String? = nil, signedOut: Bool? = nil, agent: Agent = .claude, source: Source? = nil
  ) {
    self.name = name
    self.folder = folder
    self.email = email
    self.limits = limits
    self.credits = credits
    self.checked = checked
    self.error = error
    self.signedOut = signedOut
    self.agent = agent
    self.source = source
  }

  enum CodingKeys: String, CodingKey {
    case name, folder, email, limits, credits, checked, error, signedOut, agent, source
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    name = try c.decode(String.self, forKey: .name)
    folder = try c.decode(String.self, forKey: .folder)
    email = try c.decodeIfPresent(String.self, forKey: .email)
    limits = try c.decode([UsageLimit].self, forKey: .limits)
    credits = try c.decodeIfPresent(UsageCredits.self, forKey: .credits)
    checked = try c.decodeIfPresent(Int64.self, forKey: .checked)
    error = try c.decodeIfPresent(String.self, forKey: .error)
    signedOut = try c.decodeIfPresent(Bool.self, forKey: .signedOut)
    agent = try c.decodeIfPresent(Agent.self, forKey: .agent) ?? .claude
    // A source that a newer sbd writes decodes as nil, so one row can't fail the whole usage list.
    source = try? c.decodeIfPresent(Source.self, forKey: .source)
  }

  /// The percent of the `session` limit, or nil when the reading has none.
  public var sessionPercent: Double? { limits.first(where: \.isSession)?.percent }

  /// The highest percent among the limits other than `session`, or 0 when there are none.
  public var weeklyPercent: Double { limits.filter { !$0.isSession }.map(\.percent).max() ?? 0 }

  /// Whether the last read failed and no earlier reading has limits to show.
  public var failedWithoutLimits: Bool { limits.isEmpty && error != nil }

  /// The age at which a live Codex reading shows when sbd read it: two polls at the default interval.
  private static let liveAgeShownMs: Int64 = 10 * 60_000

  /// How old a Codex reading's limits are, or nil for a Claude reading and for a live Codex reading that sbd read
  /// recently. It is "reported 3h ago" for a `rollout` reading, which is as old as the account's last Codex turn.
  /// It is "read 3h ago" for an older live reading. sbd keeps one after live reads fail, and records no error.
  public func reported(now: Int64 = nowMs()) -> String? {
    guard agent == .codex, let checked, !limits.isEmpty else { return nil }
    if source == .rollout { return "reported \(ago(checked, now: now)) ago" }
    return now - checked > Self.liveAgeShownMs ? "read \(ago(checked, now: now)) ago" : nil
  }

  /// What a reader shows in place of limits when a read that did not fail found none, or nil.
  public var noLimitsNote: String? {
    guard limits.isEmpty, error == nil else { return nil }
    switch agent {
    case .claude: return nil
    case .codex: return CodexRollout.noReading
    }
  }

  /// Whether a limit is spent and the account's usage credits still pay for more use. claude then keeps
  /// working, but `budget()` still reports the limit spent. A signed-out account's credits pay for nothing,
  /// because claude asks it for a login.
  public func creditsCover(now: Int64 = nowMs()) -> Bool {
    guard signedOut != true, let credits, !credits.isSpent else { return false }
    return budget(now: now).isSpent
  }

  /// Whether the account can take more work: `.spent` when any limit is
  /// spent by `UsageLimit.isSpent`, with the latest reset among those limits.
  public func budget(limit: Double = 100, now: Int64 = nowMs()) -> UsageBudget {
    if limits.isEmpty { return .unknown(error ?? "no reading yet") }
    let spent = limits.filter { $0.isSpent(limit: limit, now: now) }
    if spent.isEmpty { return .left }
    return .spent(resetsAt: spent.compactMap(\.resetsAt).max())
  }
}

/// Whether an account has room under its plan's limits.
public enum UsageBudget: Equatable, Sendable {
  case left
  /// A limit is spent. It resets at `resetsAt`, in ms since the epoch.
  case spent(resetsAt: Int64?)
  /// sbd has no reading of the account, for the reason given.
  case unknown(String)

  public var isSpent: Bool {
    if case .spent = self { return true }
    return false
  }
}

public enum Usage {
  /// Whether an account on `plan` has a 5-hour session limit. `plan` is the
  /// `planDisplayName` that claude records in .claude.json. Ultra plans have
  /// none. An unknown plan counts as having one.
  public static func hasSessionLimit(plan: String?) -> Bool {
    plan?.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("Ultra") != .orderedSame
  }

  /// The limits in a response from the usage endpoint. It reads `limits`, or
  /// the older `five_hour` and `seven_day` fields when `limits` is missing.
  /// An account with no open 5-hour window reports no session limit, so this
  /// adds one at 0% when `plan` has a session limit.
  public static func parse(_ data: Data, plan: String? = nil) throws -> [UsageLimit] {
    guard let root = try? JSONCoding.decoder.decode(JSON.self, from: data), root.object != nil else {
      throw APIError("the usage endpoint answered something other than a JSON object")
    }
    var limits: [UsageLimit]
    if let list = root["limits"]?.array {
      limits = list.compactMap(limit)
    } else {
      limits = [("five_hour", "session"), ("seven_day", "weekly_all")].compactMap { key, kind in
        guard let window = root[key], let percent = window["utilization"]?.double else { return nil }
        return UsageLimit(
          kind: kind, label: label(kind, scope: nil), percent: percent,
          resetsAt: window["resets_at"]?.string.flatMap(Transcript.milliseconds))
      }
    }
    if hasSessionLimit(plan: plan), !limits.contains(where: \.isSession) {
      limits.insert(UsageLimit(kind: "session", label: label("session", scope: nil), percent: 0), at: 0)
    }
    return limits
  }

  /// The usage credits in a response from the usage endpoint, or nil when `extra_usage` is missing or off. It is
  /// also nil when `used_credits` is not an amount that `whole` reads, or when `monthly_limit` is present and is
  /// not one. A zero in place of such an amount would show credits that the response does not report.
  public static func credits(_ data: Data) -> UsageCredits? {
    guard let root = try? JSONCoding.decoder.decode(JSON.self, from: data), let extra = root["extra_usage"],
      extra["is_enabled"]?.bool == true, let used = whole(extra["used_credits"])
    else { return nil }
    var limit: Int64?
    if let cap = extra["monthly_limit"], cap != .null {
      guard let cap = whole(cap) else { return nil }
      limit = cap
    }
    let decimals = whole(extra["decimal_places"]).flatMap { (0...18).contains($0) ? Int($0) : nil } ?? 2
    return UsageCredits(
      used: used,
      limit: limit,
      decimals: decimals,
      currency: extra["currency"]?.string ?? "USD",
      capReached: extra["spend_limit_reached"]?.bool ?? false)
  }

  /// A JSON number is a Double. Two different whole numbers at or above 2^53 can be the same Double.
  private static let exactWholeBound = Double(sign: .plus, exponent: 53, significand: 1)

  /// The number rounded to a whole amount, or nil when it is negative or rounds to 2^53 or more. An amount at or
  /// above 2^53 is not exact. `left` and `amount` trap on a large negative amount. A negative fraction would
  /// otherwise round to 0.
  private static func whole(_ value: JSON?) -> Int64? {
    guard let number = value?.double, number >= 0, number.rounded() < exactWholeBound else { return nil }
    return Int64(number.rounded())
  }

  private static func limit(_ entry: JSON) -> UsageLimit? {
    guard let kind = entry["kind"]?.string else { return nil }
    return UsageLimit(
      kind: kind, label: label(kind, scope: entry["scope"]), percent: entry["percent"]?.double ?? 0,
      resetsAt: entry["resets_at"]?.string.flatMap(Transcript.milliseconds), severity: entry["severity"]?.string)
  }

  private static func label(_ kind: String, scope: JSON?) -> String {
    switch kind {
    case "session": return "Session (5h)"
    case "weekly_all": return "Week (all models)"
    case "weekly_scoped":
      let name = scope?["model"]?["display_name"]?.string ?? scope?["surface"]?.string ?? "scoped"
      return "Week (\(name))"
    default: return kind.replacingOccurrences(of: "_", with: " ")
    }
  }

  /// The access token and its expiry, in ms since the epoch, from the JSON
  /// that claude keeps in the keychain or in .credentials.json.
  public static func credentials(from data: Data) -> (token: String, expiresAt: Int64?)? {
    guard let oauth = (try? JSONCoding.decoder.decode(JSON.self, from: data))?["claudeAiOauth"],
      let token = oauth["accessToken"]?.string, !token.isEmpty
    else { return nil }
    return (token, oauth["expiresAt"]?.double.map { Int64($0) })
  }

  /// How long until `ms`, such as "in 2h 5m" or "in 3d 4h".
  public static func until(_ ms: Int64, now: Int64 = nowMs()) -> String {
    let s = (ms - now) / 1000
    if s < 60 { return "now" }
    if s < 3600 { return "in \(s / 60)m" }
    if s < 86400 { return "in \(s / 3600)h \(s % 3600 / 60)m" }
    return "in \(s / 86400)d \(s % 86400 / 3600)h"
  }
}

extension ClaudeAccount {
  /// The keychain service under which claude keeps the account's credentials.
  /// With CLAUDE_CONFIG_DIR set, claude adds the first 8 hex digits of the
  /// SHA-256 of its value. This hashes the value that `apply` sets.
  public var keychainService: String {
    let base = "Claude Code-credentials"
    var env: [String: String] = [:]
    apply(to: &env)
    guard let dir = env["CLAUDE_CONFIG_DIR"] else { return base }
    return base + "-" + SHA256.hash(data: Data(dir.utf8)).map { String(format: "%02x", $0) }.joined().prefix(8)
  }

  /// The keychain account under which a claude with this environment keeps its credentials, as claude 2.1.358 picks
  /// it. claude takes USER when USER is one or more ASCII letters, digits, dots, underscores, and dashes. It ignores
  /// LOGNAME.
  public static func keychainAccount(environment: [String: String]) -> String {
    guard let user = environment["USER"] else { return "unknown" }
    let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-".utf8)
    return !user.isEmpty && user.utf8.allSatisfy(allowed.contains) ? user : "claude-code-user"
  }

  /// The .credentials.json that claude writes when it has no keychain.
  public var credentialsFile: String { "\(folder)/.credentials.json" }
}
