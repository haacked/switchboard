import Foundation

/// One metric of one week.
public struct MetricValue: Codable, Equatable, Sendable {
  public enum Unit: String, Codable, Sendable {
    /// From 0 to 1.
    case share
    case per100
    case perDay
    case milliseconds
    case count
  }

  public var name: String
  public var unit: Unit
  /// nil when nothing was sampled.
  public var value: Double?
  /// How many items, moves, visits, or days the value covers. For a `count`, it equals the value.
  public var samples: Int
  public var tooFew: Bool
}

/// The weekly metrics that `sb activity metrics` prints. docs/metrics.md defines each one.
public struct ActivityMetrics: Codable, Equatable, Sendable {
  public struct Split: Codable, Equatable, Sendable {
    /// `kind` or `build`.
    public var by: String
    public var key: String
    public var metrics: [MetricValue]
  }

  public struct Week: Codable, Equatable, Sendable {
    /// The Monday that the week starts on.
    public var start: String
    /// Whether the week isn't over, or started before the first recorded use of the app.
    public var partial: Bool
    public var metrics: [MetricValue]
    public var splits: [Split]
  }

  public var enabled: Bool
  /// Oldest first.
  public var weeks: [Week]

  /// A value from fewer samples than this says little.
  public static let minSamples = 20
  static let longOpenMs = Attention.dayMs

  /// `calendar` gives the time zone. Its weeks start on Monday whatever its `firstWeekday` is.
  public static func build(
    counts: [DailyCount], items: [InboxItem], enabled: Bool, weeks: Int, now: Int64, calendar: Calendar
  ) -> ActivityMetrics {
    var calendar = calendar
    calendar.firstWeekday = 2
    calendar.minimumDaysInFirstWeek = 4
    // The record starts with the first count that a metric reads. sbd's own events can be older than the app's.
    let read = counts.filter(startsRecord).map(\.day)
    let first = (read + items.map { ActivityDaily.day($0.entered, calendar) }).min()
    guard let first, let current = calendar.dateInterval(of: .weekOfYear, for: SnoozePresets.date(now)) else {
      return ActivityMetrics(enabled: enabled, weeks: [])
    }
    // sbd records an item with the app closed, so an item's arrival doesn't say that the app's events cover its week.
    let recorded = counts.filter { $0.metric == ActivityDaily.active }.map(\.day).min()
    let list = (0..<max(weeks, 1)).reversed().compactMap { back -> Week? in
      guard let start = calendar.date(byAdding: .day, value: -7 * back, to: current.start),
        let end = calendar.date(byAdding: .day, value: 7, to: start)
      else { return nil }
      let (from, to) = (UserStats.ms(start), UserStats.ms(end))
      let (firstDay, nextWeek) = (ActivityDaily.day(from, calendar), ActivityDaily.day(to, calendar))
      guard nextWeek > first else { return nil }
      let counts = counts.filter { $0.day >= firstDay && $0.day < nextWeek }
      // An open item belongs to the week it arrived in, and an ended one to the week it ended in.
      let items = items.filter { (from..<to).contains($0.resolved ?? $0.entered) }
      let kinds = Dictionary(grouping: items, by: \.kind).map {
        Split(by: "kind", key: $0.key, metrics: itemMetrics($0.value, now: now))
      }
      let builds = Set(counts.map(\.build) + items.map(\.build)).map { build in
        Split(
          by: "build", key: build ?? "unknown",
          metrics: metrics(counts.filter { $0.build == build }, items.filter { $0.build == build }, now: now))
      }
      return Week(
        start: firstDay, partial: back == 0 || recorded.map { $0 > firstDay } ?? true,
        metrics: metrics(counts, items, now: now),
        splits: (kinds + builds).sorted { ($1.by, $0.key) < ($0.by, $1.key) })
    }
    return ActivityMetrics(enabled: enabled, weeks: list)
  }

  private static func metrics(_ counts: [DailyCount], _ items: [InboxItem], now: Int64) -> [MetricValue] {
    itemMetrics(items, now: now) + countMetrics(counts)
  }

  private static func itemMetrics(_ items: [InboxItem], now: Int64) -> [MetricValue] {
    let users = items.filter { $0.outcome?.isUsers == true }
    // An item that arrived while its session was on screen gave the user no switch to avoid.
    let resolved = users.filter { $0.alreadyThere != true }
    let times = resolved.map { max(0, $0.resolved! - $0.entered) }
    let shown = resolved.compactMap { i in i.shown.map { max(0, i.resolved! - $0) } }
    func ended(_ outcome: InboxOutcome) -> Int { items.count { $0.outcome == outcome } }
    return [
      ratio("inbox.resolved-in-inbox", .share, resolved.count(where: \.resolvedInInbox), of: resolved.count),
      ratio("inbox.acknowledged", .share, resolved.count { $0.outcome == .ack }, of: resolved.count),
      median("inbox.time-to-resolve", times),
      median("inbox.time-from-shown", shown),
      count("inbox.open-over-24h", items.count { ($0.resolved ?? now) - $0.entered > longOpenMs }),
      count("inbox.cleared", ended(.cleared)),
      count("inbox.already-there", users.count - resolved.count),
      count("inbox.by-claude", ended(.agent)),
      count("inbox.removed", ended(.removed)),
      count("inbox.unknown", ended(.unknown)),
    ]
  }

  /// Whether the count gives some metric a sample. A move does only when it leaves the Inbox or goes to a session
  /// place. The app records a move to the place on screen when the log turns on, and that one alone gives none.
  private static func startsRecord(_ c: DailyCount) -> Bool {
    guard c.metric == ActivityDaily.moves else { return isRead(c) }
    let places = c.key.split(separator: ">", omittingEmptySubsequences: false).map(String.init)
    return places.first == "inbox" || places.last.map(ActivityKinds.sessionPlaces.contains) == true
  }

  /// Whether `countMetrics` reads the count.
  private static func isRead(_ c: DailyCount) -> Bool {
    switch c.metric {
    case ActivityDaily.moves, ActivityDaily.bounces, ActivityDaily.failedOpens, ActivityDaily.active: true
    case ActivityDaily.commands: c.key.hasPrefix("back/")
    case ActivityDaily.errors: c.key.hasPrefix("open/")
    default: false
    }
  }

  private static func countMetrics(_ counts: [DailyCount]) -> [MetricValue] {
    let counts = counts.filter(isRead)
    func sum(_ metric: String, _ matches: (String) -> Bool = { _ in true }) -> Int {
      counts.filter { $0.metric == metric && matches($0.key) }.reduce(0) { $0 + $1.count }
    }
    let toSession = sum(ActivityDaily.moves) { $0 == "inbox>session" }
    let visits = sum(ActivityDaily.moves) {
      $0.split(separator: ">").last.map { ActivityKinds.sessionPlaces.contains(String($0)) } ?? false
    }
    let days = Set(counts.filter { $0.metric == ActivityDaily.active }.map(\.day)).count
    return [
      ratio("inbox.exits-to-session", .share, toSession, of: sum(ActivityDaily.moves) { $0.hasPrefix("inbox>") }),
      ratio("nav.bounces", .per100, sum(ActivityDaily.bounces), of: toSession),
      ratio("nav.back", .perDay, sum(ActivityDaily.commands), of: days),
      ratio("nav.moves", .perDay, sum(ActivityDaily.moves), of: days),
      ratio("open.failed", .per100, sum(ActivityDaily.failedOpens), of: visits),
      count("open.failed-raw", sum(ActivityDaily.errors)),
    ]
  }

  private static func ratio(_ name: String, _ unit: MetricValue.Unit, _ n: Int, of total: Int) -> MetricValue {
    let scale: Double = unit == .per100 ? 100 : 1
    // A week has at most 7 days, so the sample floor can't apply to a daily rate.
    return MetricValue(
      name: name, unit: unit, value: total == 0 ? nil : Double(n) / Double(total) * scale, samples: total,
      tooFew: total < (unit == .perDay ? 1 : minSamples))
  }

  private static func median(_ name: String, _ values: [Int64]) -> MetricValue {
    MetricValue(
      name: name, unit: .milliseconds,
      value: values.isEmpty ? nil : Double(ActivityReport.nearestRank(values.sorted(), 0.5)), samples: values.count,
      tooFew: values.count < minSamples)
  }

  private static func count(_ name: String, _ n: Int) -> MetricValue {
    MetricValue(name: name, unit: .count, value: Double(n), samples: n, tooFew: false)
  }
}
