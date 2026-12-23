import Foundation
import Testing

@testable import SwitchboardCore

private let navMetric = "nav"
private let hour: Int64 = 3600 * 1000
private let day = Attention.dayMs
private let newYork = TimeZone(identifier: "America/New_York")!
private let tokyo = TimeZone(identifier: "Asia/Tokyo")!

private func calendar(_ zone: TimeZone = losAngeles) -> Calendar { StatsClock.calendar(timeZone: zone) }

private func time(
  _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0, zone: TimeZone = losAngeles
) -> Int64 {
  epochMs(2026, month, day, hour, minute, second, zone: zone)
}

private func nav(
  _ t: Int64, to place: String = "board", from: String? = nil, session: String? = nil, build: String? = nil
) -> ActivityEvent {
  var data: [String: JSON] = ["to": .string(place), "via": "list"]
  if let from { data["from"] = .string(from) }
  var event = ActivityEvent(t: t, kind: "nav", session: session, data: .object(data))
  event.build = build
  return event
}

private func count(_ store: Store, now: Int64, zone: TimeZone = losAngeles) throws {
  try store.countActivity(now: now, calendar: calendar(zone))
}

private func live(_ events: [ActivityEvent], zone: TimeZone = losAngeles) -> Set<DailyCount> {
  Set(countAll(events, calendar(zone)))
}

/// The counts of every event, with no day left out.
func countAll(_ events: [ActivityEvent], _ calendar: Calendar) -> [DailyCount] {
  ActivityDaily.count(events) { ActivityDaily.day($0.t, calendar) }
}

private func stored(_ store: Store) throws -> Set<DailyCount> { Set(try store.activityDaily()) }

private func navs(_ counts: [DailyCount]) -> [String: Int] {
  Dictionary(counts.filter { $0.metric == navMetric }.map { ($0.day, $0.count) }, uniquingKeysWith: +)
}

/// The number of nav events that the stored counts hold, by day.
private func storedNavs(_ store: Store) throws -> [String: Int] { navs(try store.activityDaily()) }

/// The number of nav events that the report reads, by day: the stored counts, and the events that the log holds.
private func navs(_ store: Store) throws -> [String: Int] {
  navs(try store.activityDaily() + countAll(try store.activity(), calendar()))
}

private func append(_ store: Store, _ events: [ActivityEvent]) throws {
  for event in events { try store.append(activity: event) }
}

private func withStoreAtPath(_ body: (Store, String) throws -> Void) throws {
  let dir = try tempFolder()
  defer { try? FileManager.default.removeItem(atPath: dir) }
  try body(try Store(path: "\(dir)/sb.db"), "\(dir)/sb.db")
}

private func sql(_ path: String, _ text: String) throws {
  let r = try runCommand("/usr/bin/sqlite3", ["-cmd", ".timeout 5000", path, text])
  try #require(r.status == 0, Comment(rawValue: r.stderr))
}

/// The first count that deletes the events of December 10, and the first that deletes those of December 11.
private let deletes10 = time(12, 11, 12) + ActivityLog.retentionMs
private let deletes11 = time(12, 12, 12) + ActivityLog.retentionMs

@Suite struct ActivityDailyTests {
  // MARK: When a day is written

  @Test func aDayIsNotWrittenWhileTheLogHoldsItsEvents() throws {
    try withStore { store in
      try append(store, [nav(time(12, 10, 9))])

      try count(store, now: deletes10 - day)

      #expect(try stored(store).isEmpty)
      #expect(try navs(store) == ["2026-12-10": 1])
    }
  }

  @Test func aDayIsWrittenWhenItsEventsAreDeleted() throws {
    try withStore { store in
      try append(store, [nav(time(12, 10, 9)), nav(time(12, 11, 9))])

      try count(store, now: deletes10)

      #expect(try storedNavs(store) == ["2026-12-10": 1])
      #expect(try store.activity().map(\.t) == [time(12, 11, 9)])
    }
  }

  @Test func aLateEventIsCountedInItsOwnDay() throws {
    try withStore { store in
      try append(store, [nav(time(12, 10, 9))])
      try count(store, now: time(12, 11, 12))

      try append(store, [nav(time(12, 10, 23))])
      try count(store, now: time(12, 12, 1))

      #expect(try navs(store) == ["2026-12-10": 2])
    }
  }

  @Test func midnightBelongsToTheDayItStarts() throws {
    try withStore { store in
      try append(store, [nav(time(12, 11) - 1), nav(time(12, 11))])

      try count(store, now: deletes10)

      #expect(try storedNavs(store) == ["2026-12-10": 1])
      #expect(try navs(store) == ["2026-12-10": 1, "2026-12-11": 1])
    }
  }

  /// A count deletes only days that ended before the oldest event that sbd still accepts, less the time in which a
  /// later event can change an earlier one's counts.
  @Test(arguments: [0, 1, 12, 23] as [Int64])
  func sbdAcceptsNoEventNearADayThatACountDeleted(_ hourOfDay: Int64) {
    for zone in [losAngeles, newYork, tokyo] {
      let now = time(12, 20, zone: zone) + hourOfDay * hour
      let through = ActivityDaily.deletesBefore(now, calendar(zone))

      let oldest = nav(now - ActivityLog.retentionMs)
      #expect(ActivityKinds.accepts(oldest, now: now))
      #expect(!ActivityKinds.accepts(nav(now - ActivityLog.retentionMs - 1), now: now))
      #expect(oldest.t - through >= ActivityDaily.neighbourMs)
      #expect(through == ActivityDaily.startOfDay(through, calendar(zone)))
    }
  }

  // MARK: Second runs and backfill

  @Test func aSecondRunChangesNothing() throws {
    try withStore { store in
      try append(store, [nav(time(12, 10, 9)), nav(time(12, 10, 10))])
      try count(store, now: deletes10)
      let first = try stored(store)
      try #require(!first.isEmpty)

      try count(store, now: deletes10 + hour)

      #expect(try stored(store) == first)
    }
  }

  @Test func theFirstRunWritesEveryDayThatItDeletes() throws {
    try withStore { store in
      try append(store, (1...12).map { nav(time(12, $0, 9)) })

      try count(store, now: deletes11 + day)

      #expect(try storedNavs(store).count == 12)
    }
  }

  @Test func aDayWithNoEventsDoesNotStopLaterDays() throws {
    try withStore { store in
      try append(store, [nav(time(12, 5, 9))])
      try count(store, now: time(12, 7, 1) + ActivityLog.retentionMs)
      try count(store, now: time(12, 9, 1) + ActivityLog.retentionMs)

      try append(store, [nav(time(12, 10, 9))])
      try count(store, now: deletes10)

      #expect(try storedNavs(store) == ["2026-12-05": 1, "2026-12-10": 1])
    }
  }

  @Test func anEmptyLogWritesNothing() throws {
    try withStore { store in
      try count(store, now: deletes10)

      #expect(try stored(store).isEmpty)
    }
  }

  // MARK: Daylight saving

  @Test func theDayWith25HoursHoldsItsLastHour() throws {
    try withStore { store in
      try append(store, [nav(time(11, 1, 0, 30)), nav(time(11, 1, 23, 30)), nav(time(11, 2, 0, 30))])

      try count(store, now: time(11, 5) + ActivityLog.retentionMs)

      #expect(try storedNavs(store) == ["2026-11-01": 2, "2026-11-02": 1])
    }
  }

  @Test func theDayWith23HoursEndsAtMidnight() throws {
    try withStore { store in
      try append(store, [nav(time(3, 8, 0, 30)), nav(time(3, 8, 23, 30)), nav(time(3, 9, 0, 30))])

      try count(store, now: time(3, 12) + ActivityLog.retentionMs)

      #expect(try storedNavs(store) == ["2026-03-08": 2, "2026-03-09": 1])
    }
  }

  // MARK: Time zones

  @Test(arguments: [(newYork, losAngeles), (losAngeles, newYork), (newYork, tokyo), (tokyo, losAngeles)])
  func aTimeZoneChangeCountsEachEventOnce(_ from: TimeZone, _ to: TimeZone) throws {
    try withStore { store in
      let start = time(12, 8, zone: from)
      let events = (0..<(24 * 6)).map { nav(start + Int64($0) * hour + 1) }
      try append(store, events)
      try count(store, now: time(12, 11, 1, zone: from) + ActivityLog.retentionMs, zone: from)
      try #require(try !storedNavs(store).isEmpty)
      try #require(try !store.activity().isEmpty)

      try count(store, now: start + 10 * day + ActivityLog.retentionMs, zone: to)

      #expect(try storedNavs(store).values.reduce(0, +) == events.count)
      #expect(try store.activity().isEmpty)
    }
  }

  @Test func aTimeZoneChangeKeepsTheCountsAlreadyWritten() throws {
    try withStore { store in
      try append(store, [nav(time(12, 9, 9, zone: newYork)), nav(time(12, 9, 23, 30, zone: newYork))])
      try count(store, now: time(12, 11, 1, zone: newYork) + ActivityLog.retentionMs, zone: newYork)
      let before = try stored(store)
      try #require(!before.isEmpty)

      try count(store, now: time(12, 11, 2, zone: losAngeles) + ActivityLog.retentionMs, zone: losAngeles)

      #expect(try stored(store) == before)
    }
  }

  // MARK: Prune

  @Test func thePruneNeverCutsADayInHalf() throws {
    try withStore { store in
      let events = [nav(time(11, 10, 1)), nav(time(11, 10, 23))]
      try append(store, events)

      try count(store, now: time(11, 10, 12) + ActivityLog.retentionMs)

      #expect(try store.activity().map(\.t) == events.map(\.t))
    }
  }

  @Test func thePruneDeletesAWholeDayPastTheRetention() throws {
    try withStore { store in
      try append(store, [nav(time(11, 10, 1)), nav(time(11, 10, 23)), nav(time(11, 20, 1))])

      try count(store, now: time(11, 12) + ActivityLog.retentionMs)

      #expect(try store.activity().map(\.t) == [time(11, 20, 1)])
    }
  }

  /// sbd stored the last event after the others. The count writes each event that it deletes, and it deletes each
  /// event from before the day that it stops at.
  @Test func aCountDeletesEveryEventBeforeItsLastDayAndNoOther() throws {
    try withStore { store in
      let through = time(12, 11)
      try append(store, [nav(through - 1), nav(through), nav(through + 1), nav(through - 2)])

      try count(store, now: deletes10)

      #expect(try store.activity().map(\.t) == [through, through + 1])
      #expect(try storedNavs(store) == ["2026-12-10": 2])
    }
  }

  @Test func countsOutliveTheEventsTheyCameFrom() throws {
    try withStore { store in
      try append(store, [nav(time(11, 10, 1))])

      try count(store, now: time(11, 12) + ActivityLog.retentionMs)

      #expect(try store.activity().isEmpty)
      #expect(try storedNavs(store) == ["2026-11-10": 1])
    }
  }

  @Test func aDayThatCouldNotBeCountedIsNotPruned() throws {
    try withStoreAtPath { store, path in
      try append(store, [nav(time(11, 10, 1))])
      try sql(
        path,
        "CREATE TRIGGER refuse BEFORE INSERT ON activity_daily BEGIN SELECT RAISE(ABORT, 'refused'); END")

      #expect(throws: (any Error).self) { try count(store, now: time(11, 12) + ActivityLog.retentionMs) }

      #expect(try store.activity().count == 1)
    }
  }

  @Test func aFailedPruneLeavesNoCounts() throws {
    try withStoreAtPath { store, path in
      try append(store, [nav(time(11, 10, 1))])
      try sql(path, "CREATE TRIGGER refuse BEFORE DELETE ON activity BEGIN SELECT RAISE(ABORT, 'refused'); END")

      #expect(throws: (any Error).self) { try count(store, now: time(11, 12) + ActivityLog.retentionMs) }

      #expect(try stored(store).isEmpty)
    }
  }

  // MARK: An event that sbd stores after its day was counted

  enum Step: Sendable {
    case store(Int64)
    case count(Int64)
  }

  struct Late: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var steps: [Step]
    /// The nav counts that the report reads, by day, and how many events the log still holds.
    var navs: [String: Int]
    var left: Int
  }

  /// One nav on December 10 that a count on December 12 read.
  private static let counted: [Step] = [.store(time(12, 10, 9)), .count(time(12, 12, 1))]
  private static let pastRetention = time(12, 13) + ActivityLog.retentionMs

  static let late: [Late] = [
    Late(
      testDescription: "behind the cutoff, then a later day settles",
      steps: counted + [.store(time(12, 10, 23)), .count(time(12, 13, 1))], navs: ["2026-12-10": 2], left: 2),
    Late(
      testDescription: "behind the cutoff, counted, then past the retention",
      steps: counted + [.store(time(12, 10, 23)), .count(time(12, 13, 1)), .count(pastRetention)],
      navs: ["2026-12-10": 2], left: 0),
    Late(
      testDescription: "behind the cutoff, first read by the count that prunes its day",
      steps: counted + [.store(time(12, 10, 23)), .count(pastRetention)], navs: ["2026-12-10": 2], left: 0),
    Late(
      testDescription: "behind the cutoff, and no later day settles",
      steps: counted + [.store(time(12, 10, 23)), .count(time(12, 12, 2))], navs: ["2026-12-10": 2], left: 2),
    Late(
      testDescription: "behind the cutoff, read by two counts",
      steps: counted + [.store(time(12, 10, 23)), .count(time(12, 13, 1)), .count(time(12, 14, 1))],
      navs: ["2026-12-10": 2], left: 2),
    Late(
      testDescription: "two events behind the cutoff, one after each count",
      steps: counted + [
        .store(time(12, 10, 23)), .count(time(12, 13, 1)), .store(time(12, 10, 22)), .count(time(12, 14, 1)),
      ], navs: ["2026-12-10": 3], left: 3),
    Late(
      testDescription: "behind the cutoff and older than the retention when it is stored",
      steps: counted + [.count(pastRetention), .store(time(12, 10, 23)), .count(pastRetention + day)],
      navs: ["2026-12-10": 2], left: 0),
    Late(
      testDescription: "in a day that is not counted yet",
      steps: counted + [.store(time(12, 11, 10)), .count(time(12, 13, 1))],
      navs: ["2026-12-10": 1, "2026-12-11": 1], left: 2),
  ]

  @Test(arguments: late)
  func anEventStoredAfterItsDayWasCountedIsCountedBeforeItIsDeleted(_ row: Late) throws {
    try withStore { store in
      var appended = 0
      for step in row.steps {
        switch step {
        case .store(let t):
          try append(store, [nav(t)])
          appended += 1
        case .count(let now): try count(store, now: now)
        }
        // An event is in the log or in the stored counts, and never in both.
        let inCounts = try storedNavs(store).values.reduce(0, +)
        #expect(try store.activity().count + inCounts == appended)
      }

      #expect(try navs(store) == row.navs)
      #expect(try store.activity().count == row.left)
    }
  }

  struct Neighbour: Sendable, CustomTestStringConvertible {
    var testDescription: String
    /// The events that the count on December 12 read, and the ones that sbd stored after it.
    var counted: [ActivityEvent]
    var late: [ActivityEvent]
    var metric: String
    var count: Int
  }

  private static func failedOpen(_ t: Int64, _ session: String = "sab2cd") -> ActivityEvent {
    ActivityEvent(t: t, kind: "error", session: session, data: ["where": "open", "code": "refused"])
  }

  private static let nine = time(12, 10, 9)

  /// An event that sbd stores a day late, beside events that an earlier count read.
  static let neighbours: [Neighbour] = [
    Neighbour(
      testDescription: "a late retry of a counted failed open", counted: [failedOpen(nine)],
      late: [failedOpen(nine + 30_000)], metric: ActivityDaily.failedOpens, count: 1),
    Neighbour(
      testDescription: "a late failed open of another session", counted: [failedOpen(nine)],
      late: [failedOpen(nine + 30_000, "sab3cd")], metric: ActivityDaily.failedOpens, count: 2),
    Neighbour(
      testDescription: "a late failed open after the retry time", counted: [failedOpen(nine)],
      late: [failedOpen(nine + ActivityDaily.retryMs + 1)], metric: ActivityDaily.failedOpens, count: 2),
    Neighbour(
      testDescription: "a late failed open with no counted one", counted: [nav(nine)],
      late: [failedOpen(nine + 30_000)], metric: ActivityDaily.failedOpens, count: 1),
    Neighbour(
      testDescription: "a late move to a session whose return was counted",
      counted: [nav(nine + 5000, to: "inbox", from: "session")],
      late: [nav(nine, to: "session", from: "inbox", session: "sab2cd")], metric: ActivityDaily.bounces, count: 1),
    Neighbour(
      testDescription: "a late move to a session whose counted return came later",
      counted: [nav(nine + ActivityDaily.bounceMs, to: "inbox", from: "session")],
      late: [nav(nine, to: "session", from: "inbox", session: "sab2cd")], metric: ActivityDaily.bounces, count: 0),
    Neighbour(
      testDescription: "the counted events are not counted again", counted: [nav(nine), nav(nine + 5000)],
      late: [nav(nine + 1000)], metric: navMetric, count: 3),
  ]

  @Test(arguments: neighbours)
  func aLateEventIsJudgedByTheCountedEventsAroundIt(_ row: Neighbour) throws {
    try withStore { store in
      try append(store, row.counted)
      try count(store, now: time(12, 12, 1))

      try append(store, row.late)

      for now in [time(12, 13, 1), deletes10] {
        try count(store, now: now)
        let counts = try store.activityDaily() + countAll(try store.activity(), calendar())
        let rows = counts.filter { $0.metric == row.metric && $0.day == "2026-12-10" }
        #expect(rows.map(\.count).reduce(0, +) == row.count)
      }
    }
  }

  @Test func theReportCountsAnEventBehindTheCutoffBeforeTheNextCount() throws {
    try withStore { store in
      for step in Self.counted + [.store(time(12, 10, 23))] {
        switch step {
        case .store(let t): try append(store, [nav(t)])
        case .count(let now): try count(store, now: now)
        }
      }

      let m = try store.activityMetrics(weeks: 1, enabled: true, now: time(12, 12, 2), calendar: calendar())

      #expect(m.weeks.first?.metrics.first { $0.name == "nav.moves" }?.value == 2)
    }
  }

  // MARK: Stored and live counts agree

  /// A few days of every kind of event, with sequences that cross midnight.
  private static let mixed: [ActivityEvent] = {
    var events: [ActivityEvent] = []
    for d in 7...10 {
      let midnight = time(12, d)
      events += [
        nav(midnight - hour, to: "inbox", from: "board"),
        nav(midnight - 2 * 1000, to: "session", from: "inbox", session: "sab2cd"),
        nav(midnight + 3 * 1000, to: "inbox", from: "session"),
        nav(midnight + hour, to: "board", from: "inbox"),
        ActivityEvent(
          t: midnight - 1000, kind: "error", session: "sab2cd", data: ["where": "open", "code": "refused"]),
        ActivityEvent(
          t: midnight + 1000, kind: "error", session: "sab2cd", data: ["where": "open", "code": "refused"]),
        ActivityEvent(t: midnight + hour, kind: "command", data: ["name": "back", "via": "key"]),
        ActivityEvent(t: midnight + 2 * hour, kind: "app", data: ["event": "activate"]),
        ActivityEvent(t: midnight + 3 * hour, kind: "send", session: "sab2cd", data: ["via": "inbox"]),
      ]
    }
    return events.sorted { $0.t < $1.t }
  }()

  @Test func storedCountsEqualTheLiveCountsOfTheSameEvents() throws {
    try withStore { store in
      try append(store, Self.mixed)

      try count(store, now: time(12, 14) + ActivityLog.retentionMs)

      #expect(try store.activity().isEmpty)
      #expect(try stored(store) == live(Self.mixed))
    }
  }

  @Test func countingDayByDayEqualsCountingAllAtOnce() throws {
    try withStore { daily in
      try withStore { once in
        try append(daily, Self.mixed)
        try append(once, Self.mixed)

        for d in 7...14 { try count(daily, now: time(12, d, 1) + ActivityLog.retentionMs) }
        try count(once, now: time(12, 14, 1) + ActivityLog.retentionMs)

        #expect(try daily.activity().isEmpty)
        #expect(try stored(daily) == stored(once))
      }
    }
  }

  @Test func theMetricsDoNotChangeWhenDaysAreCounted() throws {
    /// An item that the user acknowledged an hour after it arrived, or an open item.
    func item(entered: Int64, open: Bool = false) -> InboxItem {
      var item = InboxItem(
        session: "sab9cd", ref: "hash", kind: "question", source: "summary", state: "needs_you", entered: entered)
      if !open { (item.resolved, item.outcome, item.place) = (entered + hour, .ack, .inbox) }
      return item
    }
    try withStore { store in
      try append(store, Self.mixed)
      // The first count below deletes the events before December 10.
      try store.save(inboxItem: item(entered: time(12, 9, 10)))
      try store.save(inboxItem: item(entered: time(12, 10, 10)))
      try store.save(inboxItem: item(entered: time(12, 10, 12), open: true))
      func metrics() throws -> ActivityMetrics {
        try store.activityMetrics(weeks: 3, enabled: true, now: time(12, 14), calendar: calendar())
      }
      let before = try metrics()

      try count(store, now: time(12, 10, 12) + ActivityLog.retentionMs)
      let some = try metrics()
      try #require(try !store.activity().isEmpty)
      try count(store, now: time(12, 14) + ActivityLog.retentionMs)
      try #require(try store.activity().isEmpty)

      #expect(!before.weeks.isEmpty)
      let resolved = before.weeks.flatMap(\.metrics).filter { $0.name == "inbox.time-to-resolve" }
      #expect(resolved.map(\.samples).reduce(0, +) == 2)
      #expect(some == before)
      #expect(try metrics() == before)
    }
  }

  // MARK: Builds

  @Test func eachBuildHasItsOwnCounts() throws {
    try withStore { store in
      try append(
        store,
        [
          nav(time(12, 10, 9), build: "aaaaaaa"), nav(time(12, 10, 10), build: "bbbbbbb"),
          nav(time(12, 10, 11), build: "bbbbbbb"),
        ])

      try count(store, now: deletes10)

      let rows = try store.activityDaily().filter { $0.metric == navMetric }
      let byBuild = Dictionary(rows.map { ($0.build ?? "none", $0.count) }, uniquingKeysWith: +)
      #expect(byBuild == ["aaaaaaa": 1, "bbbbbbb": 2])
    }
  }

  @Test func eventsWithNoBuildAreCountedOnceAcrossRuns() throws {
    try withStore { store in
      try append(store, [nav(time(12, 10, 9))])

      try count(store, now: deletes10)
      try count(store, now: deletes11)

      #expect(try storedNavs(store) == ["2026-12-10": 1])
    }
  }

  // MARK: The report and the log

  enum Move: Sendable {
    case store([ActivityEvent])
    case count(Int64, TimeZone = losAngeles)
  }

  struct Story: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var moves: [Move]
    /// How many events the log holds at the end, when the row checks that.
    var left: Int?
  }

  private static let noon = time(12, 10, 12)

  private static func toSession(_ t: Int64) -> ActivityEvent {
    nav(t, to: "session", from: "inbox", session: "sab2cd")
  }
  private static func toInbox(_ t: Int64) -> ActivityEvent { nav(t, to: "inbox", from: "session") }

  static let stories: [Story] = [
    Story(
      testDescription: "the return of a move and an earlier failed open arrive after a count",
      moves: [
        .store([toSession(noon), failedOpen(noon + 30_000)]), .count(time(12, 12, 1)),
        .store([toInbox(noon + 5000), failedOpen(noon)]), .count(time(12, 13, 1)),
      ]),
    Story(
      testDescription: "the return of a move and an earlier failed open arrive before any count",
      moves: [
        .store([toSession(noon), failedOpen(noon + 30_000)]), .store([toInbox(noon + 5000), failedOpen(noon)]),
        .count(time(12, 13, 1)),
      ]),
    Story(
      testDescription: "a nav arrives between two counted navs, and takes the bounce from the later one",
      moves: [
        .store([toSession(noon), toInbox(noon + 5000)]), .count(time(12, 12, 1)),
        .store([nav(noon + 2000, to: "board", from: "session")]), .count(time(12, 13, 1)),
      ]),
    Story(
      testDescription: "a late failed open after a counted one",
      moves: [
        .store([failedOpen(noon)]), .count(time(12, 12, 1)), .store([failedOpen(noon + 30_000)]),
        .count(time(12, 13, 1)),
      ]),
    Story(
      testDescription: "an event of the same local day arrives after the time zone moved east",
      moves: [
        .store([nav(time(12, 6, 23, 30))]), .count(time(12, 8, 1)), .store([nav(time(12, 6, 23, 30, 1))]),
        .count(time(12, 9, 6), newYork),
      ]),
    Story(
      testDescription: "an event of the same local day arrives after the time zone moved west",
      moves: [
        .store([nav(time(12, 7, 0, 30, zone: tokyo))]), .count(time(12, 9, 1, zone: tokyo), tokyo),
        .store([nav(time(12, 7, 0, 30, 1, zone: tokyo))]), .count(time(12, 9, 6)),
      ]),
    Story(
      testDescription: "an event stored after its day was deleted",
      moves: [
        .store([nav(time(12, 10, 9))]), .count(deletes10), .store([nav(time(12, 10, 23))]), .count(deletes11),
      ], left: 0),
    Story(
      testDescription: "an event in a day that is still in the log",
      moves: [
        .store([nav(time(12, 10, 9))]), .count(time(12, 12, 1)), .store([nav(time(12, 11, 10))]),
        .count(deletes10),
      ], left: 1),
    Story(
      testDescription: "a retry across the midnight that a count deletes up to",
      moves: [
        .store([failedOpen(time(12, 10, 23, 59, 40)), failedOpen(time(12, 11, 0, 0, 10))]), .count(deletes10),
        .count(deletes11),
      ], left: 0),
    Story(
      testDescription: "a bounce across the midnight that a count deletes up to",
      moves: [
        .store([toSession(time(12, 10, 23, 59, 58)), toInbox(time(12, 11, 0, 0, 3))]), .count(deletes10),
        .count(deletes11),
      ], left: 0),
    Story(
      testDescription: "failed opens of two sessions across that midnight",
      moves: [
        .store([failedOpen(time(12, 10, 23, 59, 40)), failedOpen(time(12, 11, 0, 0, 10), "sab3cd")]),
        .count(deletes10),
      ], left: 1),
  ]

  /// The report after each count equals a count of every stored event in time order, in the time zone of that count.
  /// No event is counted twice, and none is deleted without its count.
  @Test(arguments: stories)
  func theReportCountsEveryEventOnceInTimeOrder(_ row: Story) throws {
    try withStore { store in
      var all: [ActivityEvent] = []
      for move in row.moves {
        switch move {
        case .store(let events):
          try append(store, events)
          all += events
        case .count(let now, let zone):
          try count(store, now: now, zone: zone)
          let reported = try store.activityMetrics(weeks: 12, enabled: true, now: now, calendar: calendar(zone))
          let expected = ActivityMetrics.build(
            counts: countAll(all, calendar(zone)), items: [], enabled: true, weeks: 12, now: now,
            calendar: calendar(zone))
          #expect(reported == expected)
        }
      }
      if let left = row.left { #expect(try store.activity().count == left) }
    }
  }

  // MARK: Items and the log

  private static let itemSession = "sab9cd"
  private static let ten = time(12, 10, 10)

  /// An item of `itemSession`, which the user acknowledged in the Inbox unless `end` is nil.
  private static func item(_ id: String, entered: Int64, end: Int64?) -> InboxItem {
    var item = InboxItem(
      id: id, session: itemSession, ref: "hash \(id)", kind: "question", source: "summary", state: "needs_you",
      entered: entered)
    if let end { (item.resolved, item.outcome, item.place) = (end, .ack, .inbox) }
    return item
  }

  private static func shown(_ t: Int64, _ session: String = itemSession) -> ActivityEvent {
    ActivityEvent(t: t, kind: "inbox.shown", session: session, data: ["terminal": false])
  }

  private static func metric(_ m: ActivityMetrics, _ name: String) -> (value: Double, samples: Int) {
    let all = m.weeks.flatMap(\.metrics).filter { $0.name == name }
    return (all.compactMap(\.value).reduce(0, +), all.map(\.samples).reduce(0, +))
  }

  struct LateJoin: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var event: ActivityEvent?
    /// Whether sbd stores the event after the first count, which runs after the item ended.
    var late = true
    var opened = false
    var shown: Int64?
    var alreadyThere = false
  }

  /// An event of an item that arrived at ten on December 10 and that the user acknowledged in the Inbox at eleven.
  static let lateJoins: [LateJoin] = [
    LateJoin(
      testDescription: "a visit to the session, stored late",
      event: nav(ten + hour / 2, to: "session", session: itemSession),
      opened: true),
    LateJoin(
      testDescription: "a visit to the session, stored in time",
      event: nav(ten + hour / 2, to: "session", session: itemSession), late: false, opened: true),
    LateJoin(testDescription: "an exposure, stored late", event: shown(ten + hour / 2), shown: ten + hour / 2),
    LateJoin(
      testDescription: "an exposure, stored in time", event: shown(ten + hour / 2), late: false,
      shown: ten + hour / 2),
    LateJoin(
      testDescription: "a visit from before the arrival, stored late",
      event: nav(ten - hour, to: "session", session: itemSession), alreadyThere: true),
    LateJoin(
      testDescription: "a visit to another session, stored late",
      event: nav(ten + hour / 2, to: "session", session: "sab2cd")),
    LateJoin(
      testDescription: "a visit after the item ended, stored late",
      event: nav(ten + 2 * hour, to: "session", session: itemSession)),
    LateJoin(testDescription: "no event", event: nil),
  ]

  /// The report reads the event while the log holds it, and the row keeps what the event says after sbd deletes it.
  @Test(arguments: lateJoins)
  func anEventOfAnEndedItemCountsWheneverSbdStoresIt(_ row: LateJoin) throws {
    try withStore { store in
      try store.save(inboxItem: Self.item("a", entered: Self.ten, end: Self.ten + hour))
      try append(store, [nav(Self.ten - 2 * hour)])
      if !row.late, let event = row.event { try append(store, [event]) }
      try count(store, now: time(12, 12, 1))
      if row.late, let event = row.event { try append(store, [event]) }

      let live = try store.activityMetrics(weeks: 8, enabled: true, now: time(12, 12, 2), calendar: calendar())
      try count(store, now: deletes10)
      let kept = try store.activityMetrics(weeks: 8, enabled: true, now: deletes10, calendar: calendar())

      for m in [live, kept] {
        #expect(Self.metric(m, "inbox.resolved-in-inbox").value == (row.opened || row.alreadyThere ? 0 : 1))
        #expect(Self.metric(m, "inbox.time-from-shown").samples == (row.shown == nil ? 0 : 1))
        #expect(Self.metric(m, "inbox.already-there").value == (row.alreadyThere ? 1 : 0))
      }
      let stored = try #require(try store.inboxItems().first)
      #expect(stored.opened == row.opened)
      #expect(stored.shown == row.shown)
      #expect(stored.alreadyThere == row.alreadyThere)
      #expect(try store.activity().isEmpty)
    }
  }

  struct Exposure: Sendable, CustomTestStringConvertible {
    var testDescription: String
    /// When each row of the session arrived and ended, in seconds after ten. A row with no end that is not the last
    /// left when the next one arrived. The report reads a row that ended after its `now` that way.
    var rows: [(entered: Int64, end: Int64?)] = [(0, 10), (12, 20), (24, 60)]
    /// Seconds after ten at which the Inbox showed the session.
    var at: [Int64]
    /// When each row says the Inbox first showed its item, in seconds after ten.
    var shown: [Int64?]
  }

  private static let waiting: [(entered: Int64, end: Int64?)] = [(0, nil), (12, 20)]

  static let exposures: [Exposure] = [
    Exposure(testDescription: "while the second item was there", at: [15], shown: [nil, 15, nil]),
    Exposure(testDescription: "before the second item", at: [5], shown: [5, nil, nil]),
    Exposure(testDescription: "while the third item was there", at: [30], shown: [nil, nil, 30]),
    Exposure(testDescription: "during the second item and the third", at: [15, 30], shown: [nil, 15, 30]),
    Exposure(testDescription: "as the second item ended", at: [20], shown: [nil, 20, nil]),
    Exposure(testDescription: "between two items", rows: [(0, 10), (24, 60)], at: [15], shown: [nil, nil]),
    Exposure(testDescription: "a second before the second item arrived", at: [11], shown: [nil, 12, nil]),
    Exposure(testDescription: "four seconds before the second item arrived", at: [8], shown: [8, nil, nil]),
    Exposure(testDescription: "as the first item ended", at: [10], shown: [nil, 12, nil]),
    Exposure(testDescription: "a second before the third item arrived", at: [23], shown: [nil, nil, 24]),
    Exposure(
      testDescription: "a second before the next item replaced one that waits for its request", rows: waiting,
      at: [11], shown: [11, nil]),
    Exposure(
      testDescription: "as the next item replaced one that waits for its request", rows: waiting, at: [12],
      shown: [nil, 12]),
    Exposure(
      testDescription: "after the item that replaced one that waits for its request", rows: waiting, at: [25],
      shown: [nil, nil]),
    Exposure(
      testDescription: "while the last item is open", rows: [(0, 10), (12, nil)], at: [30], shown: [nil, 30]),
    Exposure(
      testDescription: "while an item was there that arrived after the clock stepped back an hour",
      rows: [(3600, 3610), (21, 40)], at: [25], shown: [nil, 25]),
  ]

  @Test(arguments: exposures)
  func anExposureBelongsToOneItemOfItsSession(_ row: Exposure) throws {
    try withStore { store in
      let (ten, s) = (Self.ten, Int64(1000))
      for (i, times) in row.rows.enumerated() {
        try store.save(
          inboxItem: Self.item("\(i)", entered: ten + times.entered * s, end: times.end.map { ten + $0 * s }))
      }
      try append(store, row.at.map { Self.shown(ten + $0 * s) })

      let live = try store.activityMetrics(weeks: 8, enabled: true, now: time(12, 12, 2), calendar: calendar())
      try count(store, now: deletes10)

      let expected = zip(row.rows, row.shown).count { $0.end != nil && $1 != nil }
      #expect(Self.metric(live, "inbox.time-from-shown").samples == expected)
      #expect(try store.inboxItems().map(\.shown) == row.shown.map { $0.map { ten + $0 * s } })
    }
  }

  /// One session shows A at 1 s, B at 10 s, and A again at 20 s. The user acknowledges A at 29 s, B is back at 30 s,
  /// and it leaves at 40 s. The Inbox showed the session once, at 25 s, when A was its item.
  @Test func anExposureBelongsToTheItemThatWasThereWhenTwoItemsAlternate() throws {
    try withStore { store in
      let (ten, s) = (Self.ten, Int64(1000))
      var tracker = InboxTracker()
      func see(_ ref: String?, at t: Int64) throws {
        let now = ref.map { InboxTracker.Sighting(ref: $0, kind: "question", source: "summary", state: "needs_you") }
        for item in tracker.observe(Self.itemSession, now, prompts: 1, live: true, at: ten + t * s) {
          try store.save(inboxItem: item)
        }
      }
      try see("A", at: 1)
      try see("B", at: 10)
      try see("A", at: 20)
      let ack = tracker.begin(InboxTracker.Act(.ack, place: .inbox, t: ten + 29 * s), on: Self.itemSession)
      tracker.finish(ack, succeeded: true, now: ten + 29 * s)
      try see("B", at: 30)
      try see(nil, at: 40)
      try append(store, [Self.shown(ten + 25 * s)])

      try count(store, now: time(12, 12, 1))

      let shown = try store.inboxItems().filter { $0.shown != nil }
      #expect(shown.map(\.ref) == ["A"])
      #expect(shown.map(\.outcome) == [.ack])
      #expect(shown.map { ($0.resolved ?? 0) - ($0.shown ?? 0) } == [4 * s])
    }
  }

  /// A merge starts on A at 1 s, and B replaces A at 10 s. The Inbox shows the session at 15 s. sbd restarts and first
  /// sees B at 60 s, and the user acknowledges B at 90 s.
  @Test func anExposureBelongsToTheItemThatWasThereAcrossARestart() throws {
    try withStore { store in
      let (ten, s) = (Self.ten, Int64(1000))
      var tracker = InboxTracker()
      func see(_ ref: String?, at t: Int64) throws {
        let now = ref.map { InboxTracker.Sighting(ref: $0, kind: "question", source: "summary", state: "needs_you") }
        for item in tracker.observe(Self.itemSession, now, prompts: 1, live: true, at: ten + t * s) {
          try store.save(inboxItem: item)
        }
      }
      try see("A", at: 0)
      _ = tracker.begin(InboxTracker.Act(.merge, place: .inbox, t: ten + s), on: Self.itemSession)
      try see("B", at: 10)
      tracker = InboxTracker(restoring: try store.inboxItems(since: ten + 60 * s - InboxTracker.windowMs))
      try see("B", at: 60)
      let ack = tracker.begin(InboxTracker.Act(.ack, place: .inbox, t: ten + 90 * s), on: Self.itemSession)
      tracker.finish(ack, succeeded: true, now: ten + 90 * s)
      try see(nil, at: 91)
      try append(store, [Self.shown(ten + 15 * s)])

      try count(store, now: time(12, 12, 1))

      let rows = try store.inboxItems()
      #expect(rows.map(\.outcome) == [.unknown, .ack])
      #expect(rows.map(\.resolved) == [ten + 10 * s, ten + 90 * s])
      #expect(rows.map(\.shown) == [nil, ten + 15 * s])
    }
  }

  struct Settled: Sendable, CustomTestStringConvertible {
    var testDescription: String
    /// When the item ended, in milliseconds after the midnight that the first count deletes up to.
    var end: Int64
    var terminal = false
    /// The events of December 10, and the ones that sbd stores after the count that deleted those.
    var events: [ActivityEvent]
    var late: [ActivityEvent] = []
    var opened = false
    var shown: Int64?
    var alreadyThere = false
    var place: ActionPlace
  }

  private static let midnight = time(12, 11)
  private static let arrived = time(12, 10, 23, 50)
  private static let visited: [ActivityEvent] = [
    nav(arrived - 60_000, to: "session", session: itemSession), nav(arrived + 60_000, to: "inbox"),
    shown(arrived + 120_000), nav(arrived + 180_000, to: "session", session: itemSession),
    nav(arrived + 240_000, to: "board"),
  ]
  private static let inPane: [ActivityEvent] = [nav(arrived - 60_000, to: "inbox"), pane(arrived + 120_000)]
  private static let onBoard: [ActivityEvent] = [nav(arrived - hour)]

  /// An item that arrived at 23:50 on December 10. The first count deletes the events of December 10.
  static let settled: [Settled] = [-1000, 1000, 30_000].flatMap { (end: Int64) -> [Settled] in
    let when = end < 0 ? "a second before the log's start" : "\(end / 1000) s after the log's start"
    return [
      Settled(
        testDescription: "acknowledged \(when), after a visit", end: end, events: visited, opened: true,
        shown: arrived + 120_000, alreadyThere: true, place: .inbox),
      Settled(
        testDescription: "answered in the terminal pane \(when)", end: end, terminal: true, events: inPane,
        shown: arrived + 120_000, place: .inboxTerminal),
      Settled(
        testDescription: "acknowledged \(when), and a late exposure", end: end, events: onBoard,
        late: [shown(midnight - 15_000)], shown: midnight - 15_000, place: .inbox),
      Settled(
        testDescription: "acknowledged \(when), and a late visit", end: end, events: onBoard,
        late: [nav(midnight - 15_000, to: "session", session: itemSession)], opened: true, place: .inbox),
      Settled(
        testDescription: "acknowledged \(when), and a late visit from before the arrival", end: end,
        events: onBoard, late: [nav(arrived - 60_000, to: "session", session: itemSession)], place: .inbox),
      Settled(
        testDescription: "answered in the terminal pane \(when), and a late visit", end: end, terminal: true,
        events: inPane, late: [nav(midnight - 15_000, to: "session", session: itemSession)], opened: true,
        shown: arrived + 120_000, place: .inboxTerminal),
    ]
  }

  /// The row keeps what the deleted events said, an event that sbd stores late adds to it, and a count that reads no
  /// new event changes no row.
  @Test(arguments: settled)
  func aRepeatedCountChangesNoItemWhoseEventsWereDeleted(_ row: Settled) throws {
    try withStore { store in
      var item = Self.item("a", entered: Self.arrived, end: Self.midnight + row.end)
      if row.terminal { (item.outcome, item.place) = (.terminal, nil) }
      try store.save(inboxItem: item)
      try append(store, row.events)
      try count(store, now: deletes10)
      try append(store, row.late)
      try count(store, now: deletes10 + hour)
      try #require(try store.activity().isEmpty)
      let first = try store.inboxItems()
      let report = try store.activityMetrics(weeks: 8, enabled: true, now: deletes10 + hour, calendar: calendar())

      for _ in 0..<2 {
        try count(store, now: deletes10 + hour)
        #expect(try store.inboxItems() == first)
      }

      #expect(try store.activityMetrics(weeks: 8, enabled: true, now: deletes10 + hour, calendar: calendar()) == report)
      #expect(first.map(\.opened) == [row.opened])
      #expect(first.map(\.shown) == [row.shown])
      #expect(first.map(\.alreadyThere) == [row.alreadyThere])
      #expect(first.map(\.place) == [row.place])
    }
  }

  struct Ahead: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var events: [ActivityEvent]
    var metric: String
    var value: Double
  }

  /// Events around noon on December 10, when the report runs.
  static let aheads: [Ahead] = [
    Ahead(
      testDescription: "a retry of a failed open, after now",
      events: [toSession(noon - hour), failedOpen(noon - 10_000), failedOpen(noon + 10_000)], metric: "open.failed",
      value: 100),
    Ahead(
      testDescription: "a failed open of another session, after now",
      events: [toSession(noon - hour), failedOpen(noon - 10_000), failedOpen(noon + 10_000, "sab3cd")],
      metric: "open.failed", value: 100),
    Ahead(
      testDescription: "a retry of a failed open, before now",
      events: [toSession(noon - hour), failedOpen(noon - 10_000), failedOpen(noon - 5000)], metric: "open.failed",
      value: 100),
    Ahead(
      testDescription: "a return to the Inbox, after now", events: [toSession(noon - 5000), toInbox(noon + 2000)],
      metric: "nav.bounces", value: 0),
    Ahead(
      testDescription: "a return to the Inbox, before now", events: [toSession(noon - 5000), toInbox(noon - 2000)],
      metric: "nav.bounces", value: 100),
    Ahead(
      testDescription: "a failed open after now", events: [toSession(noon - hour), failedOpen(noon + 10_000)],
      metric: "open.failed", value: 0),
  ]

  struct AsOf: Sendable, CustomTestStringConvertible {
    var testDescription: String
    /// When the item arrived and when the user acknowledged it in the Inbox, in seconds after noon.
    var entered: Int64 = -60
    var end: Int64?
    /// How many items the report at noon counts as resolved, and how many of those as resolved in the Inbox.
    var resolved: Int
    var inInbox = 0
  }

  static let asOfs: [AsOf] = [
    AsOf(testDescription: "an item that ends after now", end: 10, resolved: 0),
    AsOf(testDescription: "an item that arrives and ends after now", entered: 2, end: 10, resolved: 0),
    AsOf(testDescription: "an item that arrives after now", entered: 2, end: nil, resolved: 0),
    AsOf(testDescription: "an item that ends at now", end: 0, resolved: 1, inInbox: 1),
    AsOf(testDescription: "an item that ended before now", end: -10, resolved: 1, inInbox: 1),
    AsOf(testDescription: "an open item", end: nil, resolved: 0),
  ]

  /// The user opens the item's session 4 s after noon and is back in the Inbox at 7 s. The report runs at noon.
  @Test(arguments: asOfs)
  func theReportReadsEachItemAsItWasAtNow(_ row: AsOf) throws {
    try withStore { store in
      let (noon, s) = (Self.noon, Int64(1000))
      try store.save(inboxItem: Self.item("a", entered: noon + row.entered * s, end: row.end.map { noon + $0 * s }))
      try append(
        store,
        [
          nav(noon - hour, to: "inbox"), nav(noon + 4 * s, to: "session", session: Self.itemSession),
          nav(noon + 7 * s, to: "inbox"),
        ])

      let m = try store.activityMetrics(weeks: 1, enabled: true, now: noon, calendar: calendar())

      let share = Self.metric(m, "inbox.resolved-in-inbox")
      #expect(share.samples == row.resolved)
      #expect(share.value == Double(row.inInbox))
      let listed = m.weeks.flatMap(\.splits).filter { $0.by == "kind" }.count
      #expect(listed == (row.entered <= 0 ? 1 : 0))
    }
  }

  struct Pending: Sendable, CustomTestStringConvertible {
    var testDescription: String
    /// Whether the log still holds the events of the item's arrival.
    var whole = false
    /// Whether another item replaced the item 10 s after the merge began.
    var replaced = false
    /// When the user opened the item's session, in seconds after the merge began.
    var visit: Int64
    var opened: Bool
  }

  static let pendings: [Pending] = [
    Pending(testDescription: "a visit while the merge runs", visit: 5, opened: false),
    Pending(
      testDescription: "a visit while the merge runs, before another item replaced the item", replaced: true,
      visit: 5, opened: false),
    Pending(
      testDescription: "a visit while the merge runs, after another item replaced the item", replaced: true,
      visit: 20, opened: false),
    Pending(testDescription: "a visit before the merge", visit: -60, opened: true),
    Pending(testDescription: "a visit while the merge runs, with the whole log", whole: true, visit: 5, opened: false),
    Pending(testDescription: "a visit before the merge, with the whole log", whole: true, visit: -60, opened: true),
  ]

  /// An item arrives on December 10 at 23:50. A month later a merge from the Inbox begins on it. A count runs 30 s
  /// later, while the merge runs, and the merge then succeeds, which ends the item when the merge began. A last count
  /// deletes the day of the visit.
  @Test(arguments: pendings)
  func aCountSavesNoVisitThatALaterEndCanExclude(_ row: Pending) throws {
    try withStore { store in
      let (began, s) = (deletes10 + hour, Int64(1000))
      var a = Self.item("a", entered: Self.arrived, end: nil)
      try store.save(inboxItem: a)
      if !row.whole {
        try append(store, [nav(Self.arrived - hour)])
        try count(store, now: deletes10)
      }
      try append(store, [nav(began + row.visit * s, to: "session", session: Self.itemSession)])
      if row.replaced {
        (a.resolved, a.outcome) = (began + 10 * s, .unknown)
        try store.save(inboxItem: a)
        try store.save(inboxItem: Self.item("b", entered: began + 10 * s, end: nil))
      }
      try count(store, now: began + 30 * s)

      (a.resolved, a.outcome, a.place) = (began, .merge, .inbox)
      try store.save(inboxItem: a)
      try count(store, now: began + 60 * s)

      let m = try store.activityMetrics(weeks: 8, enabled: true, now: began + 60 * s, calendar: calendar())
      #expect(Self.metric(m, "inbox.resolved-in-inbox").value == (row.opened ? 0 : 1))
      try count(store, now: began + 32 * day)
      try #require(try store.activity().isEmpty)
      #expect(try store.inboxItems().first?.opened == row.opened)
      let later = try store.activityMetrics(weeks: 8, enabled: true, now: began + 60 * s, calendar: calendar())
      #expect(Self.metric(later, "inbox.resolved-in-inbox").value == (row.opened ? 0 : 1))
    }
  }

  @Test(arguments: aheads)
  func theReportReadsNoEventAfterNow(_ row: Ahead) throws {
    try withStore { store in
      try append(store, row.events)

      let m = try store.activityMetrics(weeks: 1, enabled: true, now: Self.noon, calendar: calendar())

      #expect(Self.metric(m, row.metric).value == row.value)
    }
  }

  struct Span: Sendable, CustomTestStringConvertible {
    var testDescription: String
    /// The events of December 10, which the first count deletes, and those of December 11.
    var deleted: [ActivityEvent]
    var kept: [ActivityEvent] = []
    var opened = false
    var shown: Int64?
    var alreadyThere = false
    var place: ActionPlace = .other
  }

  private static let late10 = time(12, 10, 22)
  private static let early11 = time(12, 11, 0, 30)
  private static func pane(_ t: Int64) -> ActivityEvent {
    ActivityEvent(t: t, kind: "inbox.shown", session: itemSession, data: ["terminal": true])
  }

  /// An item that arrived at 22:00 on December 10 and that the user answered in claude's terminal at 00:30 on
  /// December 11. A count deletes the events of December 10 while the item is open.
  static let spans: [Span] = [
    Span(
      testDescription: "a visit to the session",
      deleted: [nav(late10 + hour / 2, to: "session", session: itemSession), nav(late10 + hour, to: "board")],
      opened: true),
    Span(
      testDescription: "an exposure", deleted: [shown(late10 + hour / 2), nav(late10 + hour, to: "board")],
      shown: late10 + hour / 2),
    Span(
      testDescription: "the session was on screen before the arrival and the user left",
      deleted: [nav(late10 - hour, to: "session", session: itemSession), nav(late10 + hour, to: "board")],
      alreadyThere: true),
    Span(
      testDescription: "the Inbox's terminal pane stays on screen", deleted: [pane(late10 + hour)],
      shown: late10 + hour, place: .inboxTerminal),
    Span(
      testDescription: "the session's view stays on screen",
      deleted: [nav(late10 + hour, to: "session", session: itemSession)], opened: true, place: .session),
    Span(
      testDescription: "the terminal pane, then a move to the Board",
      deleted: [pane(late10 + hour / 2), nav(late10 + hour)],
      shown: late10 + hour / 2),
    Span(
      testDescription: "the terminal pane, then the app goes to the background on the next day",
      deleted: [pane(late10 + hour)],
      kept: [ActivityEvent(t: time(12, 11, 0, 10), kind: "app", data: ["event": "deactivate"])],
      shown: late10 + hour),
    Span(
      testDescription: "the Board, then the terminal pane on the next day", deleted: [nav(late10 + hour)],
      kept: [pane(time(12, 11, 0, 10))], shown: time(12, 11, 0, 10), place: .inboxTerminal),
    Span(testDescription: "no event", deleted: []),
  ]

  /// The row keeps what the deleted events said, and the events that the log still holds add to it.
  @Test(arguments: spans)
  func anItemThatIsOpenWhenACountDeletesItsEventsKeepsWhatTheySaid(_ row: Span) throws {
    try withStore { store in
      var item = Self.item("a", entered: Self.late10, end: nil)
      try store.save(inboxItem: item)
      try append(store, row.deleted + row.kept)
      try count(store, now: deletes10)
      try #require(try store.activity().map(\.t) == row.kept.map(\.t))
      (item.resolved, item.outcome) = (Self.early11, .terminal)
      try store.save(inboxItem: item)

      let live = try store.activityMetrics(weeks: 8, enabled: true, now: deletes10, calendar: calendar())
      try count(store, now: deletes11)
      let kept = try store.activityMetrics(weeks: 8, enabled: true, now: deletes11, calendar: calendar())

      let stored = try #require(try store.inboxItems().first)
      #expect(stored.opened == row.opened)
      #expect(stored.shown == row.shown)
      #expect(stored.alreadyThere == row.alreadyThere)
      #expect(stored.place == row.place)
      #expect(try store.activity().isEmpty)
      for m in [live, kept] {
        let inInbox = row.place == .inboxTerminal && !row.opened && !row.alreadyThere
        #expect(Self.metric(m, "inbox.resolved-in-inbox").value == (inInbox ? 1 : 0))
        #expect(Self.metric(m, "inbox.time-from-shown").samples == (row.shown == nil ? 0 : 1))
        #expect(Self.metric(m, "inbox.already-there").value == (row.alreadyThere ? 1 : 0))
      }
    }
  }

  /// A visit and an exposure at 10:30 that a count read while the item was open. The request that ended the item
  /// began at 10:15, so the item ended before both. `deleted` says whether that count deleted them.
  @Test(arguments: [false, true])
  func anEventAfterTheEndOfAnItemCountsOnlyWhenTheLogNoLongerCoversTheItem(_ deleted: Bool) throws {
    try withStore { store in
      var item = Self.item("a", entered: Self.ten, end: nil)
      try store.save(inboxItem: item)
      let at = Self.ten + hour / 2
      try append(store, [nav(at, to: "session", session: Self.itemSession), Self.shown(at), nav(at + hour)])
      try count(store, now: deleted ? deletes10 : time(12, 12, 1))
      try #require(try store.inboxItems().first?.opened == true)
      try #require(try store.activity().isEmpty == deleted)
      (item.resolved, item.outcome, item.place) = (Self.ten + hour / 4, .merge, .inbox)
      try store.save(inboxItem: item)

      let m = try store.activityMetrics(weeks: 8, enabled: true, now: deletes10, calendar: calendar())
      try count(store, now: deletes11)

      let stored = try #require(try store.inboxItems().first)
      #expect(stored.opened == deleted)
      #expect(stored.shown == (deleted ? at : nil))
      #expect(Self.metric(m, "inbox.resolved-in-inbox").value == (deleted ? 0 : 1))
    }
  }
}
