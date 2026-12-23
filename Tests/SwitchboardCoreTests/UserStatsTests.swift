import Foundation
import Testing

@testable import SwitchboardCore

/// `UserStats.build` counts session start times into each period's buckets and attaches GitHub's counts. The streak
/// is the run of active days that ends today or yesterday.
@Suite struct UserStatsTests {
  let la = StatsClock.calendar()
  /// Thursday December 10 2026, 3 pm in Los Angeles.
  let now = StatsClock.date(2026, 12, 10, 15)

  /// Noon, `daysAgo` local days before `now`.
  func noon(daysAgo: Int) -> Int64 {
    let day = la.date(byAdding: .day, value: -daysAgo, to: la.startOfDay(for: now))!
    return StatsClock.ms(la.date(byAdding: .hour, value: 12, to: day)!)
  }

  func build(
    _ starts: [Int64], github: [StatsPeriod: [PRCounts]]? = nil, githubError: String? = nil, since: Int64? = nil,
    now: Date? = nil
  ) -> UserStats {
    UserStats.build(
      buckets: StatsBuckets.all(calendar: la, now: now ?? self.now), sessionStarts: starts, github: github,
      githubError: githubError, since: since)
  }

  func buckets(_ stats: UserStats, _ period: StatsPeriod) throws -> [StatsBucket] {
    try #require(stats.periods[period.rawValue], "no \(period.rawValue) in \(stats.periods.keys)")
  }

  /// GitHub counts of 0 for every bucket of every period.
  static let quietGitHub = Dictionary(
    uniqueKeysWithValues: StatsPeriod.allCases.map { ($0, Array(repeating: (merged: 0, reviewed: 0), count: $0.count)) }
  )

  // MARK: Buckets

  @Test func everyPeriodHasItsBuckets() throws {
    let stats = build([])

    #expect(Set(stats.periods.keys) == ["day", "week", "month"])
    #expect(try buckets(stats, .day).count == 14)
    #expect(try buckets(stats, .week).count == 8)
    #expect(try buckets(stats, .month).count == 6)
  }

  // MARK: Merged sessions

  private func merged(_ t: Int64, interventions: Int, tokens: Int?) -> MergedSession {
    MergedSession(
      merged: t,
      cost: SessionCost(
        tokens.map { TokenTotal(requests: 1, usage: TokenCounts(output: $0)) } ?? TokenTotal(),
        Array(repeating: Intervention(t: 0, kind: .prompt), count: interventions)))
  }

  @Test func mergedSessionsCountOnTheDayOfTheirMerge() throws {
    let stats = UserStats.build(
      buckets: StatsBuckets.all(calendar: la, now: now), sessionStarts: [], github: nil, githubError: nil, since: nil,
      mergedSessions: [
        merged(noon(daysAgo: 0), interventions: 0, tokens: 100),
        merged(noon(daysAgo: 0), interventions: 3, tokens: 300),
        merged(noon(daysAgo: 0), interventions: 0, tokens: nil),
        merged(noon(daysAgo: 2), interventions: 1, tokens: nil),
      ])

    let days = try buckets(stats, .day)
    let today = try #require(days.last?.mergedSessions)
    #expect(today.sessions == 3)
    #expect(today.unattended == 2)
    #expect(today.interventionsPerSession == 1)
    #expect(today.tokensPerSession == 200)
    #expect(days[12].mergedSessions == nil)
    #expect(days[11].mergedSessions?.interventionsPerSession == 1)
    #expect(days[11].mergedSessions?.tokensPerSession == nil)
    #expect(stats.streak() == 0)
  }

  @Test func averagesAreShort() {
    #expect(StatsFormat.average(2.46) == "2.5")
    #expect(StatsFormat.tokens(1_234_567) == "1.23M")
  }

  // MARK: Sessions

  @Test func sessionsCountInTheBucketOfTheirLocalDay() throws {
    let stats = build([noon(daysAgo: 0), noon(daysAgo: 0), noon(daysAgo: 1), noon(daysAgo: 13)])

    let sessions = try buckets(stats, .day).map(\.sessions)
    #expect(sessions == [1] + Array(repeating: 0, count: 11) + [1, 2])
  }

  @Test func aStartAtLocalMidnightCountsInTheNewDayOnly() throws {
    let stats = build([StatsClock.ms(StatsClock.date(2026, 12, 10))])

    let days = try buckets(stats, .day)
    #expect(days[13].sessions == 1)
    #expect(days[12].sessions == 0)
  }

  @Test func aStartOneMillisecondBeforeMidnightCountsInTheDayBefore() throws {
    let stats = build([StatsClock.ms(StatsClock.date(2026, 12, 10)) - 1])

    let days = try buckets(stats, .day)
    #expect(days[12].sessions == 1)
    #expect(days[13].sessions == 0)
  }

  @Test(arguments: StatsPeriod.allCases)
  func aStartAtTheFirstBucketsStartCountsAndOneBeforeItDoesNot(_ period: StatsPeriod) throws {
    let first = try #require(StatsBuckets.buckets(period, calendar: la, now: now).first)
    let start = StatsClock.ms(first.start)

    let stats = build([start - 1, start])

    #expect(try buckets(stats, period).map(\.sessions).reduce(0, +) == 1)
    #expect(try buckets(stats, period).first?.sessions == 1)
  }

  @Test(arguments: StatsPeriod.allCases)
  func everyStartInTheWindowCountsOnce(_ period: StatsPeriod) throws {
    let starts = (0..<14).map { noon(daysAgo: $0) } + [StatsClock.ms(StatsClock.date(2026, 12, 6))]

    let stats = build(starts)

    let window = try #require(StatsBuckets.buckets(period, calendar: la, now: now).first)
    let inWindow = starts.filter { $0 >= StatsClock.ms(window.start) }.count
    #expect(try buckets(stats, period).map(\.sessions).reduce(0, +) == inWindow)
  }

  @Test func startsOnTheSpringForwardDayCountInThatDay() throws {
    let starts = [StatsClock.date(2026, 3, 8, 0, 30), StatsClock.date(2026, 3, 8, 23, 30)].map(StatsClock.ms)

    let stats = build(starts, now: StatsClock.date(2026, 3, 9, 12))

    let days = try buckets(stats, .day)
    let day = try #require(days.first { $0.start == StatsClock.ms(StatsClock.date(2026, 3, 8)) })
    #expect(day.sessions == 2)
    #expect(days.map(\.sessions).reduce(0, +) == 2)
  }

  @Test func startsOnTheFallBackDayCountInThatDay() throws {
    let starts = [StatsClock.date(2026, 11, 1, 0, 30), StatsClock.date(2026, 11, 1, 23, 30)].map(StatsClock.ms)

    let stats = build(starts, now: StatsClock.date(2026, 11, 2, 12))

    let days = try buckets(stats, .day)
    let day = try #require(days.first { $0.start == StatsClock.ms(StatsClock.date(2026, 11, 1)) })
    #expect(day.sessions == 2)
    #expect(days.map(\.sessions).reduce(0, +) == 2)
  }

  @Test func sinceIsKept() {
    #expect(build([], since: 1_700_000_000_000).since == 1_700_000_000_000)
    #expect(build([]).since == nil)
  }

  // MARK: GitHub counts

  @Test(arguments: StatsPeriod.allCases)
  func gitHubCountsLandInTheirBuckets(_ period: StatsPeriod) throws {
    let github = Dictionary(
      uniqueKeysWithValues: StatsPeriod.allCases.map { p in
        (p, (0..<StatsBuckets.buckets(p, calendar: la, now: now).count).map { (merged: 100 + $0, reviewed: 200 + $0) })
      })

    let stats = build([], github: github)

    let built = try buckets(stats, period)
    #expect(built.map(\.merged) == built.indices.map { 100 + $0 })
    #expect(built.map(\.reviewed) == built.indices.map { 200 + $0 })
  }

  @Test(arguments: StatsPeriod.allCases)
  func noGitHubCountsLeaveMergedAndReviewedNil(_ period: StatsPeriod) throws {
    let stats = build([noon(daysAgo: 0)], github: nil, githubError: "GitHub is off")

    let built = try buckets(stats, period)
    #expect(built.allSatisfy { $0.merged == nil && $0.reviewed == nil }, "\(built)")
  }

  @Test func noGitHubCountsStillCountSessionsAndSayWhy() throws {
    let stats = build([noon(daysAgo: 0)], github: nil, githubError: "GitHub is off")

    #expect(try buckets(stats, .day).last?.sessions == 1)
    #expect(stats.githubError == "GitHub is off")
  }

  @Test func gitHubCountsOfZeroAreZeroNotNil() throws {
    let stats = build([], github: Self.quietGitHub)

    let built = try buckets(stats, .day)
    #expect(built.allSatisfy { $0.merged == 0 && $0.reviewed == 0 }, "\(built)")
    #expect(stats.githubError == nil)
  }

  // MARK: Streak

  enum Activity: String, Sendable, CaseIterable, CustomTestStringConvertible {
    case sessions, merged, reviewed
  }

  /// Stats whose active days, counted back from today, have one of `activity` each.
  func stats(active days: Set<Int>, through activity: Activity) -> UserStats {
    switch activity {
    case .sessions:
      return build(days.map { noon(daysAgo: $0) }, github: Self.quietGitHub)
    case .merged, .reviewed:
      var github = Self.quietGitHub
      github[.day] = (0..<14).map { i -> PRCounts in
        let active = days.contains(13 - i) ? 1 : 0
        return activity == .merged ? (merged: active, reviewed: 0) : (merged: 0, reviewed: active)
      }
      return build([], github: github)
    }
  }

  @Test(arguments: [
    Named("ending today", (active: Set([0, 1, 2]), streak: 3)),
    Named("ending yesterday, with a quiet today", (active: Set([1, 2]), streak: 2)),
    Named("today alone", (active: Set([0]), streak: 1)),
    Named("a gap after today", (active: Set([0, 2, 3, 4]), streak: 1)),
    Named("a gap before the run", (active: Set([0, 1, 2, 4, 5]), streak: 3)),
    Named("quiet today and yesterday", (active: Set([2, 3, 4, 5]), streak: 0)),
    Named("no activity", (active: Set<Int>(), streak: 0)),
    Named("every day of the window", (active: Set(0..<14), streak: 14)),
    Named("every day but a quiet today", (active: Set(1..<14), streak: 13)),
  ])
  func theStreakCountsTheActiveDaysEndingTodayOrYesterday(_ c: Named<(active: Set<Int>, streak: Int)>) {
    for activity in Activity.allCases {
      #expect(stats(active: c.value.active, through: activity).streak() == c.value.streak, "\(activity)")
    }
  }

  @Test func sessionsAloneMakeAStreakWithoutGitHub() {
    let stats = build([noon(daysAgo: 0), noon(daysAgo: 1)], github: nil, githubError: "GitHub is off")

    #expect(stats.streak() == 2)
  }

  @Test func aDayWithSeveralKindsOfActivityCountsOnce() {
    var github = Self.quietGitHub
    github[.day] = (0..<14).map { i -> PRCounts in
      i == 13 ? (merged: 2, reviewed: 3) : (merged: 0, reviewed: 0)
    }

    let stats = build([noon(daysAgo: 0)], github: github)

    #expect(stats.streak() == 1)
  }

  @Test(arguments: [
    Named("an active today", (active: Set(0..<14), window: 14)),
    Named("a quiet today", (active: Set(1..<14), window: 13)),
  ])
  func theStreakWindowLeavesOutAQuietToday(_ c: Named<(active: Set<Int>, window: Int)>) {
    let stats = stats(active: c.value.active, through: .sessions)

    #expect(stats.streakWindow == c.value.window)
    #expect(stats.streak() == stats.streakWindow)
  }
}
