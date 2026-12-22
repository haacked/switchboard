import Foundation

/// The span of one bar in the You panel's stats.
public enum StatsPeriod: String, Codable, CaseIterable, Sendable {
  case day, week, month

  /// How many buckets the panel shows, the current one last.
  public var count: Int {
    switch self {
    case .day: 14
    case .week: 8
    case .month: 6
    }
  }

  var component: Calendar.Component {
    switch self {
    case .day: .day
    case .week: .weekOfYear
    case .month: .month
    }
  }
}

/// A work session whose PR merged, and what it took from its creation until then.
public struct MergedSession: Equatable, Sendable {
  public var merged: Int64
  public var cost: SessionCost

  public init(merged: Int64, cost: SessionCost) {
    self.merged = merged
    self.cost = cost
  }
}

/// What the sessions whose PRs merged in one bucket took from their creation until the merge, also before the bucket.
public struct MergedSessionStats: Codable, Equatable, Sendable {
  public var sessions: Int
  /// The sessions that merged without an intervention.
  public var unattended: Int
  public var interventions: Int
  /// The sessions with recorded tokens. A Codex session and a session on a host have none.
  public var sessionsWithTokens: Int
  public var usage: TokenCounts

  /// Nil when no session merged.
  public init?(_ merged: [MergedSession]) {
    guard !merged.isEmpty else { return nil }
    sessions = merged.count
    unattended = merged.count { $0.cost.interventions.total == 0 }
    interventions = merged.reduce(0) { $0 + $1.cost.interventions.total }
    sessionsWithTokens = merged.count { $0.cost.requests > 0 }
    usage = merged.reduce(TokenCounts()) { $0 + $1.cost.usage }
  }

  public var interventionsPerSession: Double { Double(interventions) / Double(sessions) }

  /// Nil when no session has recorded tokens.
  public var tokensPerSession: Double? {
    sessionsWithTokens == 0 ? nil : Double(usage.total) / Double(sessionsWithTokens)
  }
}

/// One bucket's counts. `merged` and `reviewed` are nil when sbd couldn't read GitHub.
public struct StatsBucket: Codable, Equatable, Sendable {
  /// Milliseconds since the epoch. The bucket holds the times from `start` up to but not including `end`.
  public var start: Int64
  public var end: Int64
  public var sessions: Int
  public var merged: Int?
  public var reviewed: Int?
  /// Nil when no work session's PR merged in the bucket.
  public var mergedSessions: MergedSessionStats?

  public init(
    start: Int64, end: Int64, sessions: Int, merged: Int? = nil, reviewed: Int? = nil,
    mergedSessions: MergedSessionStats? = nil
  ) {
    self.start = start
    self.end = end
    self.sessions = sessions
    self.merged = merged
    self.reviewed = reviewed
    self.mergedSessions = mergedSessions
  }

  var active: Bool { sessions > 0 || (merged ?? 0) > 0 || (reviewed ?? 0) > 0 }
}

/// One bucket's PRs that the user merged and reviewed, as GitHub counts them.
public typealias PRCounts = (merged: Int, reviewed: Int)

/// The buckets of each period, and the GitHub query that counts the user's merged and reviewed PRs in them.
public enum StatsBuckets {
  /// The `stats` request's arguments for `calendar`, so the buckets start at its midnights and on its first day of
  /// the week. `refresh` makes sbd read GitHub again instead of answering from its cache.
  public static func requestArgs(calendar: Calendar, refresh: Bool) -> [String: JSON] {
    [
      "timeZone": .string(calendar.timeZone.identifier), "firstWeekday": .number(Double(calendar.firstWeekday)),
      "refresh": .bool(refresh),
    ]
  }

  /// The Gregorian calendar in the caller's time zone, with the caller's first day of the week. A time zone that
  /// isn't known, or a weekday outside 1...7, keeps this process's own.
  public static func calendar(timeZone: String?, firstWeekday: Int?) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone.flatMap(TimeZone.init(identifier:)) ?? .current
    calendar.firstWeekday = firstWeekday.flatMap { (1...7).contains($0) ? $0 : nil } ?? Calendar.current.firstWeekday
    return calendar
  }

  /// Every period's buckets.
  public static func all(calendar: Calendar, now: Date) -> [StatsPeriod: [DateInterval]] {
    Dictionary(uniqueKeysWithValues: StatsPeriod.allCases.map { ($0, buckets($0, calendar: calendar, now: now)) })
  }

  /// The period's last `period.count` buckets, oldest first. The last one holds `now`. Each starts at a local
  /// midnight, so a day bucket on a daylight saving change lasts 23 or 25 hours.
  public static func buckets(_ period: StatsPeriod, calendar: Calendar, now: Date) -> [DateInterval] {
    guard let current = calendar.dateInterval(of: period.component, for: now) else { return [] }
    var result = [current]
    while result.count < period.count,
      let earlier = calendar.dateInterval(of: period.component, for: result[0].start.addingTimeInterval(-1))
    {
      result.insert(earlier, at: 0)
    }
    return result
  }

  /// The time in ISO 8601 with the zone's offset at that time, such as 2026-03-08T00:00:00-08:00.
  public static func isoString(_ date: Date, timeZone: TimeZone) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    formatter.timeZone = timeZone
    return formatter.string(from: date)
  }

  /// One GraphQL query that counts each bucket's merged PRs as `m<i>` and reviewed PRs as `r<i>`. Both ranges end one
  /// second before the bucket's end, because a search range includes its end and `contributionsCollection` counts
  /// whole days: the `to` time names the bucket's last day. Each string carries the offset at its own time, so a
  /// bucket after a daylight saving change still starts at local midnight.
  public static func query(_ period: StatsPeriod, buckets: [DateInterval], timeZone: TimeZone) -> String {
    var searches: [String] = []
    var reviews: [String] = []
    for (i, bucket) in buckets.enumerated() {
      let from = isoString(bucket.start, timeZone: timeZone)
      let to = isoString(bucket.end.addingTimeInterval(-1), timeZone: timeZone)
      searches.append(
        "m\(i): search(type: ISSUE, query: \"is:pr author:@me is:merged merged:\(from)..\(to)\", first: 0) { issueCount }"
      )
      reviews.append(
        "r\(i): contributionsCollection(from: \"\(from)\", to: \"\(to)\") { totalPullRequestReviewContributions }")
    }
    return """
      query UserStats {
        rateLimit { cost }
        \(searches.joined(separator: "\n  "))
        viewer {
          \(reviews.joined(separator: "\n    "))
        }
      }
      """
  }

  /// The merged and reviewed counts of `count` buckets. It throws when an alias is missing, so a partial answer
  /// never reads as 0.
  public static func parse(_ response: JSON, count: Int) throws -> [PRCounts] {
    let data = response["data"]
    return try (0..<count).map { i in
      guard let merged = data?["m\(i)"]?["issueCount"]?.int,
        let reviewed = data?["viewer"]?["r\(i)"]?["totalPullRequestReviewContributions"]?.int
      else { throw APIError("GitHub's answer lacks the counts of bucket \(i)") }
      return (merged, reviewed)
    }
  }
}

/// What the `stats` request answers: each period's buckets, oldest first.
public struct UserStats: Codable, Equatable, Sendable {
  /// The time of the oldest recorded session start. Sessions removed before sbd recorded starts aren't counted.
  public var since: Int64?
  /// The buckets of each `StatsPeriod`, keyed by its raw value.
  public var periods: [String: [StatsBucket]]
  /// Why the buckets have no GitHub counts.
  public var githubError: String?
  /// Whether sbd is still reading transcripts for the first time since it started, so the tokens can be too low.
  public var readingTokens: Bool?

  public init(
    since: Int64?, periods: [String: [StatsBucket]], githubError: String?, readingTokens: Bool? = nil
  ) {
    self.since = since
    self.periods = periods
    self.githubError = githubError
    self.readingTokens = readingTokens
  }

  public subscript(period: StatsPeriod) -> [StatsBucket] { periods[period.rawValue] ?? [] }

  /// Counts `sessionStarts` into each period's `buckets` and adds `github`'s counts, which list each period's buckets
  /// in the same order. A period that `github` lacks gets nil counts. `mergedSessions` count in the bucket of their
  /// merge.
  public static func build(
    buckets: [StatsPeriod: [DateInterval]], sessionStarts: [Int64], github: [StatsPeriod: [PRCounts]]?,
    githubError: String?, since: Int64?, mergedSessions: [MergedSession] = [], readingTokens: Bool? = nil
  ) -> UserStats {
    var periods: [String: [StatsBucket]] = [:]
    for (period, intervals) in buckets {
      let counts = github?[period]
      periods[period.rawValue] = intervals.enumerated().map { i, interval in
        let start = ms(interval.start)
        let end = ms(interval.end)
        let gh = counts.flatMap { $0.indices.contains(i) ? $0[i] : nil }
        return StatsBucket(
          start: start, end: end, sessions: sessionStarts.count(where: { $0 >= start && $0 < end }), merged: gh?.merged,
          reviewed: gh?.reviewed,
          mergedSessions: MergedSessionStats(mergedSessions.filter { $0.merged >= start && $0.merged < end }))
      }
    }
    return UserStats(since: since, periods: periods, githubError: githubError, readingTokens: readingTokens)
  }

  /// The run of days, ending today or yesterday, with at least one session started, PR merged, or PR reviewed. A
  /// quiet today doesn't break the run, because the day isn't over.
  public func streak() -> Int {
    streakDays.reversed().prefix { $0.active }.count
  }

  /// The longest run that `streak()` can report.
  public var streakWindow: Int { streakDays.count }

  private var streakDays: [StatsBucket] {
    var days = self[.day]
    if let today = days.last, !today.active { days.removeLast() }
    return days
  }

  private static func ms(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
}

/// How the You panel and `sb stats` write an average.
public enum StatsFormat {
  private static let locale = Locale(identifier: "en_US_POSIX")

  /// With one decimal, such as 2.5.
  public static func average(_ value: Double) -> String {
    value.formatted(.number.precision(.fractionLength(1)).locale(locale))
  }

  /// In short form, such as 1.2M.
  public static func tokens(_ value: Double) -> String {
    value.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)).locale(locale))
  }
}
