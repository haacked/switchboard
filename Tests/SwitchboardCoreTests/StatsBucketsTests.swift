import Foundation
import Testing

@testable import SwitchboardCore

/// Fixed calendars and clocks for the stats tests. In 2026, Los Angeles moves its clocks forward on Sunday March 8
/// and back on Sunday November 1. December 10 2026 is a Thursday.
enum StatsClock {
  static let losAngeles = TimeZone(identifier: "America/Los_Angeles")!

  /// The Gregorian calendar in Los Angeles. 1 makes Sunday the first day of the week, and 2 makes it Monday.
  static func calendar(firstWeekday: Int = 1, timeZone: TimeZone = losAngeles) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    calendar.firstWeekday = firstWeekday
    return calendar
  }

  /// The local time in Los Angeles.
  static func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0)
    -> Date
  {
    calendar().date(
      from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
  }

  static func ms(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

  /// Clocks that put a bucket edge somewhere awkward.
  static let nows: [Named<Date>] = [
    Named("a Thursday afternoon", date(2026, 12, 10, 15)),
    Named("exactly local midnight", date(2026, 12, 10)),
    Named("one second before local midnight", date(2026, 12, 9, 23, 59, 59)),
    Named("the day after the spring-forward change", date(2026, 3, 9, 12)),
    Named("the day after the fall-back change", date(2026, 11, 2, 12)),
    Named("New Year's Day", date(2027, 1, 1, 12)),
    Named("the last day of February", date(2027, 2, 28, 12)),
  ]
}

/// The text of the alias's field in the query without whitespace, from the alias to the end of its selection.
/// `m1` never matches the field of `m13`.
func statsField(_ alias: String, in query: String) -> Substring? {
  let text = compact(query)
  var rest = text.startIndex..<text.endIndex
  while let found = text.range(of: "\(alias):", range: rest) {
    let before = found.lowerBound == text.startIndex ? nil : text[text.index(before: found.lowerBound)]
    if before.map({ !$0.isLetter && !$0.isNumber && $0 != "_" }) ?? true {
      let end = text[found.upperBound...].firstIndex(of: "}") ?? text.endIndex
      return text[found.lowerBound..<end]
    }
    rest = found.upperBound..<text.endIndex
  }
  return nil
}

/// A GitHub answer to the query, with `merged(i)` for each `m<i>` alias and `reviewed(i)` for each `r<i>` alias.
func statsAnswer(to query: String, merged: (Int) -> Int, reviewed: (Int) -> Int) -> JSON {
  var data: [String: JSON] = ["rateLimit": ["cost": 1]]
  var viewer: [String: JSON] = [:]
  for match in query.matches(of: #/\bm(\d+)\s*:/#) {
    let i = Int(match.1)!
    data["m\(i)"] = ["issueCount": .number(Double(merged(i)))]
  }
  for match in query.matches(of: #/\br(\d+)\s*:/#) {
    let i = Int(match.1)!
    viewer["r\(i)"] = ["totalPullRequestReviewContributions": .number(Double(reviewed(i)))]
  }
  data["viewer"] = .object(viewer)
  return ["data": .object(data)]
}

/// The buckets of the You panel's stats and the GitHub query that counts merged and reviewed PRs in them. Each
/// bucket is `[start, end)` between local midnights in the caller's calendar, and each query string carries the
/// offset of its own time.
@Suite struct StatsBucketsTests {
  let la = StatsClock.calendar()

  // MARK: Buckets

  @Test(arguments: [(StatsPeriod.day, 14), (.week, 8), (.month, 6)])
  func eachPeriodHasItsWindowOfBuckets(_ period: StatsPeriod, _ count: Int) {
    #expect(StatsBuckets.buckets(period, calendar: la, now: StatsClock.date(2026, 12, 10, 15)).count == count)
  }

  @Test(arguments: StatsPeriod.allCases, StatsClock.nows)
  func bucketsAreContiguousAndOldestFirst(_ period: StatsPeriod, _ now: Named<Date>) {
    let buckets = StatsBuckets.buckets(period, calendar: la, now: now.value)

    for (earlier, later) in zip(buckets, buckets.dropFirst()) {
      #expect(earlier.end == later.start, "\(earlier) then \(later)")
    }
  }

  /// A bucket is `[start, end)`, so a clock at the end of a bucket is in the next one.
  @Test(arguments: StatsPeriod.allCases, StatsClock.nows)
  func theLastBucketHoldsNow(_ period: StatsPeriod, _ now: Named<Date>) throws {
    let last = try #require(StatsBuckets.buckets(period, calendar: la, now: now.value).last)

    #expect(last.start <= now.value)
    #expect(now.value < last.end)
  }

  @Test(arguments: StatsPeriod.allCases, StatsClock.nows)
  func everyBucketStartsAtALocalMidnight(_ period: StatsPeriod, _ now: Named<Date>) {
    for bucket in StatsBuckets.buckets(period, calendar: la, now: now.value) {
      #expect(la.startOfDay(for: bucket.start) == bucket.start, "\(bucket)")
      #expect(la.startOfDay(for: bucket.end) == bucket.end, "\(bucket)")
    }
  }

  @Test func aDayRunsFromLocalMidnightToTheNext() throws {
    let buckets = StatsBuckets.buckets(.day, calendar: la, now: StatsClock.date(2026, 12, 10, 15))

    let last = try #require(buckets.last)
    #expect(last.start == StatsClock.date(2026, 12, 10))
    #expect(last.end == StatsClock.date(2026, 12, 11))
    #expect(buckets.first?.start == StatsClock.date(2026, 11, 27))
  }

  @Test func aClockAtLocalMidnightIsInTheNewDay() throws {
    let midnight = StatsClock.date(2026, 12, 10)

    let buckets = StatsBuckets.buckets(.day, calendar: la, now: midnight)

    #expect(buckets.last?.start == midnight)
    #expect(buckets.dropLast().last?.end == midnight)
  }

  @Test(arguments: [
    Named(
      "a Thursday, weeks from Sunday",
      (firstWeekday: 1, now: StatsClock.date(2026, 12, 10, 15), start: StatsClock.date(2026, 12, 6))),
    Named(
      "a Thursday, weeks from Monday",
      (firstWeekday: 2, now: StatsClock.date(2026, 12, 10, 15), start: StatsClock.date(2026, 12, 7))),
    Named(
      "a Sunday, weeks from Sunday",
      (firstWeekday: 1, now: StatsClock.date(2026, 12, 6, 15), start: StatsClock.date(2026, 12, 6))),
    Named(
      "a Sunday, weeks from Monday",
      (firstWeekday: 2, now: StatsClock.date(2026, 12, 6, 15), start: StatsClock.date(2026, 11, 30))),
    Named(
      "a Saturday, weeks from Saturday",
      (firstWeekday: 7, now: StatsClock.date(2026, 12, 10, 15), start: StatsClock.date(2026, 12, 5))),
  ])
  func theCurrentWeekStartsOnTheCallersFirstWeekday(_ c: Named<(firstWeekday: Int, now: Date, start: Date)>) throws {
    let calendar = StatsClock.calendar(firstWeekday: c.value.firstWeekday)

    let buckets = StatsBuckets.buckets(.week, calendar: calendar, now: c.value.now)

    let last = try #require(buckets.last)
    #expect(last.start == c.value.start)
    #expect(last.end == calendar.date(byAdding: .day, value: 7, to: c.value.start))
  }

  @Test(arguments: [1, 2, 7])
  func everyWeekStartsOnTheFirstWeekday(_ firstWeekday: Int) {
    let calendar = StatsClock.calendar(firstWeekday: firstWeekday)

    for bucket in StatsBuckets.buckets(.week, calendar: calendar, now: StatsClock.date(2026, 12, 10, 15)) {
      #expect(calendar.component(.weekday, from: bucket.start) == firstWeekday, "\(bucket)")
    }
  }

  @Test func theRequestsCalendarHasTheCallersZoneAndFirstWeekday() {
    let calendar = StatsBuckets.calendar(timeZone: "Pacific/Kiritimati", firstWeekday: 2)

    #expect(calendar.timeZone.identifier == "Pacific/Kiritimati")
    #expect(calendar.firstWeekday == 2)
  }

  @Test(
    arguments: [
      Named("an unknown zone and weekday", (timeZone: "Mars/Olympus", firstWeekday: 9)),
      Named("no zone or weekday", (timeZone: nil, firstWeekday: nil)),
      Named("a weekday of 0", (timeZone: nil, firstWeekday: 0)),
    ] as [Named<(timeZone: String?, firstWeekday: Int?)>])
  func aRequestsCalendarKeepsThisProcesssZoneAndWeekdayForAMissingOrBadValue(
    _ c: Named<(timeZone: String?, firstWeekday: Int?)>
  ) {
    let calendar = StatsBuckets.calendar(timeZone: c.value.timeZone, firstWeekday: c.value.firstWeekday)

    #expect(calendar.timeZone == .current)
    #expect(calendar.firstWeekday == Calendar.current.firstWeekday)
  }

  @Test func eightWeeksFromSundayStartEightWeeksBack() {
    let buckets = StatsBuckets.buckets(.week, calendar: la, now: StatsClock.date(2026, 12, 10, 15))

    #expect(buckets.first?.start == StatsClock.date(2026, 10, 18))
  }

  @Test func aWeekAcrossNewYearIsOneBucket() throws {
    let last = try #require(StatsBuckets.buckets(.week, calendar: la, now: StatsClock.date(2027, 1, 1, 12)).last)

    #expect(last.start == StatsClock.date(2026, 12, 27))
    #expect(last.end == StatsClock.date(2027, 1, 3))
  }

  @Test func theSpringForwardDayLasts23Hours() throws {
    let buckets = StatsBuckets.buckets(.day, calendar: la, now: StatsClock.date(2026, 3, 9, 12))

    let day = try #require(buckets.first { $0.start == StatsClock.date(2026, 3, 8) })
    #expect(day.duration == 23 * 3600)
    #expect(day.end == StatsClock.date(2026, 3, 9))
  }

  @Test func theFallBackDayLasts25Hours() throws {
    let buckets = StatsBuckets.buckets(.day, calendar: la, now: StatsClock.date(2026, 11, 2, 12))

    let day = try #require(buckets.first { $0.start == StatsClock.date(2026, 11, 1) })
    #expect(day.duration == 25 * 3600)
    #expect(day.end == StatsClock.date(2026, 11, 2))
  }

  @Test func monthsRunAcrossTheYearBoundary() {
    let buckets = StatsBuckets.buckets(.month, calendar: la, now: StatsClock.date(2027, 1, 10, 12))

    #expect(
      buckets.map(\.start) == [
        StatsClock.date(2026, 8, 1), StatsClock.date(2026, 9, 1), StatsClock.date(2026, 10, 1),
        StatsClock.date(2026, 11, 1), StatsClock.date(2026, 12, 1), StatsClock.date(2027, 1, 1),
      ])
    #expect(buckets.last?.end == StatsClock.date(2027, 2, 1))
  }

  // MARK: ISO strings

  @Test(arguments: [
    Named(
      "before the spring-forward change",
      (StatsClock.date(2026, 3, 8), "America/Los_Angeles", "2026-03-08T00:00:00-08:00")),
    Named(
      "after the spring-forward change",
      (StatsClock.date(2026, 3, 9), "America/Los_Angeles", "2026-03-09T00:00:00-07:00")),
    Named(
      "before the fall-back change", (StatsClock.date(2026, 11, 1), "America/Los_Angeles", "2026-11-01T00:00:00-07:00")),
    Named(
      "after the fall-back change",
      (StatsClock.date(2026, 11, 1, 23, 59, 59), "America/Los_Angeles", "2026-11-01T23:59:59-08:00")),
    Named("a half-hour offset", (StatsClock.date(2026, 3, 8, 11, 30), "Asia/Kolkata", "2026-03-09T00:00:00+05:30")),
  ])
  func anISOStringCarriesTheOffsetAtItsOwnTime(_ c: Named<(Date, String, String)>) throws {
    let zone = try #require(TimeZone(identifier: c.value.1))

    #expect(StatsBuckets.isoString(c.value.0, timeZone: zone) == c.value.2)
  }

  // MARK: Query

  @Test(arguments: StatsPeriod.allCases)
  func theQueryIsNamedUserStats(_ period: StatsPeriod) {
    let buckets = StatsBuckets.buckets(period, calendar: la, now: StatsClock.date(2026, 12, 10, 15))

    let query = StatsBuckets.query(period, buckets: buckets, timeZone: StatsClock.losAngeles)

    #expect(query.firstMatch(of: #/^\s*query\s+(\w+)/#).map { String($0.1) } == "UserStats", "\(query)")
  }

  @Test(arguments: StatsPeriod.allCases)
  func theQueryReadsItsCost(_ period: StatsPeriod) {
    let buckets = StatsBuckets.buckets(period, calendar: la, now: StatsClock.date(2026, 12, 10, 15))

    let query = StatsBuckets.query(period, buckets: buckets, timeZone: StatsClock.losAngeles)

    #expect(compact(query).contains("rateLimit{cost}"), "\(query)")
  }

  @Test(arguments: StatsPeriod.allCases)
  func theQueryHasOneMergedAndOneReviewedAliasPerBucket(_ period: StatsPeriod) {
    let buckets = StatsBuckets.buckets(period, calendar: la, now: StatsClock.date(2026, 12, 10, 15))

    let query = StatsBuckets.query(period, buckets: buckets, timeZone: StatsClock.losAngeles)

    #expect(query.matches(of: #/\bm(\d+)\s*:/#).map { Int($0.1)! } == Array(buckets.indices), "\(query)")
    #expect(query.matches(of: #/\br(\d+)\s*:/#).map { Int($0.1)! } == Array(buckets.indices), "\(query)")
  }

  /// Search ranges include their end, and `contributionsCollection` counts the whole day that `to` names, so both
  /// end one second before the bucket ends.
  @Test(arguments: StatsPeriod.allCases, StatsClock.nows)
  func eachAliasCountsItsOwnBucketUpToOneSecondBeforeItsEnd(_ period: StatsPeriod, _ now: Named<Date>) throws {
    let buckets = StatsBuckets.buckets(period, calendar: la, now: now.value)

    let query = StatsBuckets.query(period, buckets: buckets, timeZone: StatsClock.losAngeles)

    for (i, bucket) in buckets.enumerated() {
      let from = StatsBuckets.isoString(bucket.start, timeZone: StatsClock.losAngeles)
      let to = StatsBuckets.isoString(bucket.end.addingTimeInterval(-1), timeZone: StatsClock.losAngeles)
      let merged = try #require(statsField("m\(i)", in: query), "no m\(i) in \(query)")
      let reviewed = try #require(statsField("r\(i)", in: query), "no r\(i) in \(query)")
      #expect(merged.contains("search("), "\(merged)")
      #expect(merged.contains("author:@me"), "\(merged)")
      #expect(merged.contains("is:merged"), "\(merged)")
      #expect(merged.contains("merged:\(from)..\(to)"), "\(merged)")
      #expect(merged.contains("issueCount"), "\(merged)")
      #expect(reviewed.contains("contributionsCollection("), "\(reviewed)")
      #expect(reviewed.contains(#"from:"\#(from)""#), "\(reviewed)")
      #expect(reviewed.contains(#"to:"\#(to)""#), "\(reviewed)")
      #expect(reviewed.contains("totalPullRequestReviewContributions"), "\(reviewed)")
    }
  }

  @Test(arguments: [
    Named(
      "the day before the spring-forward change",
      (StatsClock.date(2026, 3, 7), "2026-03-07T00:00:00-08:00", "2026-03-07T23:59:59-08:00")),
    Named(
      "the spring-forward day", (StatsClock.date(2026, 3, 8), "2026-03-08T00:00:00-08:00", "2026-03-08T23:59:59-07:00")),
    Named(
      "the day after the spring-forward change",
      (StatsClock.date(2026, 3, 9), "2026-03-09T00:00:00-07:00", "2026-03-09T23:59:59-07:00")),
  ])
  func theSpringForwardStringsCarryEachTimesOwnOffset(_ c: Named<(Date, String, String)>) throws {
    try expectDayStrings(now: StatsClock.date(2026, 3, 9, 12), start: c.value.0, from: c.value.1, to: c.value.2)
  }

  @Test(arguments: [
    Named(
      "the day before the fall-back change",
      (StatsClock.date(2026, 10, 31), "2026-10-31T00:00:00-07:00", "2026-10-31T23:59:59-07:00")),
    Named(
      "the fall-back day", (StatsClock.date(2026, 11, 1), "2026-11-01T00:00:00-07:00", "2026-11-01T23:59:59-08:00")),
    Named(
      "the day after the fall-back change",
      (StatsClock.date(2026, 11, 2), "2026-11-02T00:00:00-08:00", "2026-11-02T23:59:59-08:00")),
  ])
  func theFallBackStringsCarryEachTimesOwnOffset(_ c: Named<(Date, String, String)>) throws {
    try expectDayStrings(now: StatsClock.date(2026, 11, 2, 12), start: c.value.0, from: c.value.1, to: c.value.2)
  }

  func expectDayStrings(
    now: Date, start: Date, from: String, to: String, sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    let buckets = StatsBuckets.buckets(.day, calendar: la, now: now)
    let i = try #require(buckets.firstIndex { $0.start == start }, sourceLocation: sourceLocation)

    let query = StatsBuckets.query(.day, buckets: buckets, timeZone: StatsClock.losAngeles)

    let merged = try #require(statsField("m\(i)", in: query), sourceLocation: sourceLocation)
    let reviewed = try #require(statsField("r\(i)", in: query), sourceLocation: sourceLocation)
    #expect(merged.contains("merged:\(from)..\(to)"), "\(merged)", sourceLocation: sourceLocation)
    #expect(reviewed.contains(#"from:"\#(from)""#), "\(reviewed)", sourceLocation: sourceLocation)
    #expect(reviewed.contains(#"to:"\#(to)""#), "\(reviewed)", sourceLocation: sourceLocation)
  }

  @Test func aDecemberBucketEndsOnNewYearsEve() throws {
    let buckets = StatsBuckets.buckets(.month, calendar: la, now: StatsClock.date(2027, 1, 10, 12))
    let december = try #require(buckets.firstIndex { $0.start == StatsClock.date(2026, 12, 1) })

    let query = StatsBuckets.query(.month, buckets: buckets, timeZone: StatsClock.losAngeles)

    let merged = try #require(statsField("m\(december)", in: query))
    let january = try #require(statsField("m\(december + 1)", in: query))
    #expect(merged.contains("merged:2026-12-01T00:00:00-08:00..2026-12-31T23:59:59-08:00"), "\(merged)")
    #expect(january.contains("merged:2027-01-01T00:00:00-08:00..2027-01-31T23:59:59-08:00"), "\(january)")
  }

  @Test func theCurrentWeekRunsToTheEndOfItsLastDay() throws {
    let buckets = StatsBuckets.buckets(.week, calendar: la, now: StatsClock.date(2026, 12, 10, 15))

    let query = StatsBuckets.query(.week, buckets: buckets, timeZone: StatsClock.losAngeles)

    let merged = try #require(statsField("m\(buckets.count - 1)", in: query))
    #expect(merged.contains("merged:2026-12-06T00:00:00-08:00..2026-12-12T23:59:59-08:00"), "\(merged)")
  }

  // MARK: Parse

  @Test func parseReadsEachBucketsCountsInOrder() throws {
    let response: JSON = [
      "data": [
        "rateLimit": ["cost": 1],
        "m0": ["issueCount": 3], "m1": ["issueCount": 0], "m2": ["issueCount": 12],
        "viewer": [
          "r0": ["totalPullRequestReviewContributions": 7], "r1": ["totalPullRequestReviewContributions": 0],
          "r2": ["totalPullRequestReviewContributions": 35],
        ],
      ]
    ]

    let counts = try StatsBuckets.parse(response, count: 3)

    #expect(counts.map(\.merged) == [3, 0, 12])
    #expect(counts.map(\.reviewed) == [7, 0, 35])
  }

  @Test func parseReadsOnlyTheBucketsItIsAskedFor() throws {
    let response: JSON = [
      "data": [
        "m0": ["issueCount": 1], "m1": ["issueCount": 2],
        "viewer": [
          "r0": ["totalPullRequestReviewContributions": 3], "r1": ["totalPullRequestReviewContributions": 4],
        ],
      ]
    ]

    #expect(try StatsBuckets.parse(response, count: 1).map(\.merged) == [1])
  }

  /// A partial answer, as GitHub gives with an error on one alias, must fail rather than read as 0.
  @Test(arguments: [
    Named(
      "a missing merged alias",
      #"{"data": {"m0": {"issueCount": 1}, "viewer": {"r0": {"totalPullRequestReviewContributions": 1}, "r1": {"totalPullRequestReviewContributions": 1}}}}"#
    ),
    Named(
      "a missing reviewed alias",
      #"{"data": {"m0": {"issueCount": 1}, "m1": {"issueCount": 1}, "viewer": {"r0": {"totalPullRequestReviewContributions": 1}}}}"#
    ),
    Named(
      "a null merged alias",
      #"{"data": {"m0": {"issueCount": 1}, "m1": null, "viewer": {"r0": {"totalPullRequestReviewContributions": 1}, "r1": {"totalPullRequestReviewContributions": 1}}}}"#
    ),
    Named(
      "a null reviewed alias",
      #"{"data": {"m0": {"issueCount": 1}, "m1": {"issueCount": 1}, "viewer": {"r0": {"totalPullRequestReviewContributions": 1}, "r1": null}}}"#
    ),
    Named("a missing viewer", #"{"data": {"m0": {"issueCount": 1}, "m1": {"issueCount": 1}}}"#),
    Named("a null viewer", #"{"data": {"m0": {"issueCount": 1}, "m1": {"issueCount": 1}, "viewer": null}}"#),
    Named("null data", #"{"data": null, "errors": [{"message": "Something went wrong"}]}"#),
    Named("no data", #"{"errors": [{"message": "Something went wrong"}]}"#),
    Named(
      "a merged alias without its count",
      #"{"data": {"m0": {"issueCount": 1}, "m1": {}, "viewer": {"r0": {"totalPullRequestReviewContributions": 1}, "r1": {"totalPullRequestReviewContributions": 1}}}}"#
    ),
    Named(
      "a reviewed alias without its count",
      #"{"data": {"m0": {"issueCount": 1}, "m1": {"issueCount": 1}, "viewer": {"r0": {"totalPullRequestReviewContributions": 1}, "r1": {}}}}"#
    ),
    Named(
      "a count stored as a string",
      #"{"data": {"m0": {"issueCount": 1}, "m1": {"issueCount": "3"}, "viewer": {"r0": {"totalPullRequestReviewContributions": 1}, "r1": {"totalPullRequestReviewContributions": 1}}}}"#
    ),
    Named(
      "a count that is not a whole number",
      #"{"data": {"m0": {"issueCount": 1}, "m1": {"issueCount": 1}, "viewer": {"r0": {"totalPullRequestReviewContributions": 1}, "r1": {"totalPullRequestReviewContributions": 1.5}}}}"#
    ),
  ])
  func parseFailsOnAnAnswerWithoutEveryCount(_ c: Named<String>) throws {
    let response = try #require(JSON.parse(c.value))

    #expect(throws: (any Error).self) { try StatsBuckets.parse(response, count: 2) }
  }

  @Test func parseOfMoreBucketsThanTheAnswerHoldsFails() throws {
    let response: JSON = [
      "data": ["m0": ["issueCount": 1], "viewer": ["r0": ["totalPullRequestReviewContributions": 1]]]
    ]

    #expect(throws: (any Error).self) { try StatsBuckets.parse(response, count: 2) }
  }

  /// The query's alias `m<i>` and the parse's index `i` must name the same bucket, or the panel shows each count
  /// under the wrong bar.
  @Test(arguments: StatsPeriod.allCases, StatsClock.nows)
  func parseReadsBackTheCountsOfTheQuerysAliasesInBucketOrder(_ period: StatsPeriod, _ now: Named<Date>) throws {
    let buckets = StatsBuckets.buckets(period, calendar: la, now: now.value)
    let query = StatsBuckets.query(period, buckets: buckets, timeZone: StatsClock.losAngeles)
    let response = statsAnswer(to: query, merged: { 100 + $0 }, reviewed: { 200 + $0 })

    let counts = try StatsBuckets.parse(response, count: buckets.count)

    #expect(counts.map(\.merged) == buckets.indices.map { 100 + $0 })
    #expect(counts.map(\.reviewed) == buckets.indices.map { 200 + $0 })
  }
}
