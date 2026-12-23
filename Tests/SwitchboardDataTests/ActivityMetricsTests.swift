import Foundation
import Testing

@testable import SwitchboardCore

private let second: Int64 = 1000
private let minute: Int64 = 60 * second
private let hour: Int64 = 60 * minute
private let enough = 20

private func calendar(firstWeekday: Int = 2) -> Calendar { StatsClock.calendar(firstWeekday: firstWeekday) }

private func time(_ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Int64 {
  epochMs(2026, month, day, hour, minute, zone: losAngeles)
}

/// Wednesday noon. Monday December 7 starts its week.
private let entered = time(12, 9, 12)
/// The Monday after the week of `entered`.
private let now = time(12, 14, 12)

private func item(
  _ i: Int = 0, session: String = "sab2cd", outcome: InboxOutcome? = .reply, place: ActionPlace? = .inbox,
  entered t: Int64 = entered, shown: Int64? = nil, after ms: Int64 = minute, alreadyThere: Bool = false,
  kind: TriageKind = .question, build: String? = nil, opened: Bool = false
) -> InboxItem {
  var item = InboxItem(
    id: "\(i)", session: session, ref: "hash\(i)", kind: kind.rawValue, source: "summary", state: "needs_you",
    entered: t, build: build)
  item.shown = shown
  item.outcome = outcome
  item.resolved = outcome == nil ? nil : t + ms
  item.place = place
  item.alreadyThere = alreadyThere
  item.opened = opened
  return item
}

/// `from` is the number of the first item, so two groups in one test don't share ids.
private func items(
  _ count: Int, from first: Int = 0, outcome: InboxOutcome? = .reply, place: ActionPlace? = .inbox,
  kind: TriageKind = .question, build: String? = nil
) -> [InboxItem] {
  (first..<(first + count)).map { item($0, outcome: outcome, place: place, kind: kind, build: build) }
}

private func nav(_ to: String, _ t: Int64, session: String? = nil, from: String? = nil, via: String = "list")
  -> ActivityEvent
{
  var data: [String: JSON] = ["to": .string(to), "via": .string(via)]
  if let from { data["from"] = .string(from) }
  return ActivityEvent(t: t, kind: "nav", session: session, data: .object(data))
}

private func failedOpen(_ t: Int64, session: String = "sab2cd") -> ActivityEvent {
  ActivityEvent(t: t, kind: "error", session: session, data: ["where": "open", "code": "refused"])
}

/// An item from before every week under test, so that none of them is before the first count.
private let early = item(-1, outcome: nil, place: nil, entered: time(9, 1))

private func report(
  _ rows: [InboxItem] = [early], _ events: [ActivityEvent] = [], daily: [DailyCount] = [], weeks: Int = 2,
  now t: Int64 = now, firstWeekday: Int = 2
) -> ActivityMetrics {
  let rows = rows.map { row in
    var row = row
    row.join(events)
    return row
  }
  return ActivityMetrics.build(
    counts: daily + countAll(events, calendar()), items: rows, enabled: true, weeks: weeks, now: t,
    calendar: calendar(firstWeekday: firstWeekday))
}

/// The metrics of the week that starts on Monday December 7.
private func week(
  _ rows: [InboxItem] = [], _ events: [ActivityEvent] = [], daily: [DailyCount] = []
) throws -> ActivityMetrics.Week {
  try #require(report([early] + rows, events, daily: daily).weeks.first { $0.start == "2026-12-07" })
}

private func value(_ metrics: [MetricValue], _ name: String) -> MetricValue { metrics.first { $0.name == name }! }

extension ActivityMetrics.Week {
  fileprivate var resolvedInInbox: MetricValue { value(metrics, "inbox.resolved-in-inbox") }
  fileprivate var acknowledged: MetricValue { value(metrics, "inbox.acknowledged") }
  fileprivate var medianToResolveMs: MetricValue { value(metrics, "inbox.time-to-resolve") }
  fileprivate var medianFromShownMs: MetricValue { value(metrics, "inbox.time-from-shown") }
  fileprivate var exitsToSession: MetricValue { value(metrics, "inbox.exits-to-session") }
  fileprivate var openedAndBack: MetricValue { value(metrics, "nav.bounces") }
  fileprivate var backPerActiveDay: MetricValue { value(metrics, "nav.back") }
  fileprivate var failedOpens: MetricValue { value(metrics, "open.failed") }
  fileprivate var rawFailedOpens: Int { value(metrics, "open.failed-raw").samples }
  fileprivate var openOver24h: Int { value(metrics, "inbox.open-over-24h").samples }
  fileprivate var leftOnTheirOwn: Int { value(metrics, "inbox.cleared").samples }
  fileprivate var byAgent: Int { value(metrics, "inbox.by-claude").samples }
  fileprivate var removed: Int { value(metrics, "inbox.removed").samples }
  fileprivate var alreadyThere: Int { value(metrics, "inbox.already-there").samples }
  fileprivate var byKind: [String: MetricValue] { split("kind") }
  fileprivate var byBuild: [String: MetricValue] { split("build") }

  private func split(_ by: String) -> [String: MetricValue] {
    let pairs = splits.filter { $0.by == by }.map { ($0.key, value($0.metrics, "inbox.resolved-in-inbox")) }
    return Dictionary(uniqueKeysWithValues: pairs)
  }
}

@Suite struct ActivityMetricsTests {
  // MARK: Share resolved in the Inbox

  @Test func theShareCountsItemsResolvedInTheInbox() throws {
    let w = try week(items(15) + items(5, from: 100, place: .session))

    #expect(w.resolvedInInbox.value == 0.75)
    #expect(w.resolvedInInbox.samples == enough)
  }

  @Test func theInboxTerminalCountsAsTheInbox() throws {
    let w = try week(items(10) + items(10, from: 100, place: .inboxTerminal))

    #expect(w.resolvedInInbox.value == 1)
  }

  @Test(arguments: [InboxOutcome.cleared, .agent, .removed])
  func itemsThatTheUserDidNotResolveAreNotInTheShare(_ outcome: InboxOutcome) throws {
    let w = try week(items(enough) + items(30, from: 100, outcome: outcome, place: nil))

    #expect(w.resolvedInInbox.samples == enough)
    #expect(w.resolvedInInbox.value == 1)
  }

  @Test func openItemsAreNotInTheShare() throws {
    let w = try week(items(enough) + items(10, from: 100, outcome: nil, place: nil))

    #expect(w.resolvedInInbox.samples == enough)
  }

  @Test func eachReasonThatAnItemLeftIsReportedOnItsOwn() throws {
    let w = try week(
      items(3, outcome: .cleared, place: nil) + items(2, from: 100, outcome: .agent, place: nil)
        + items(1, from: 200, outcome: .removed, place: nil))

    #expect(w.leftOnTheirOwn == 3)
    #expect(w.byAgent == 2)
    #expect(w.removed == 1)
  }

  /// What the user did with an item that arrived while its session was on screen, and whether the item counts in
  /// `inbox.already-there`. An item that counts there is in no share.
  @Test(
    arguments: [
      (InboxOutcome.reply, ActionPlace.session, false, true), (.terminal, .session, false, true),
      (.ack, .inbox, false, true), (.terminal, .inboxTerminal, false, true), (.reply, .inbox, true, true),
      (.done, .board, true, true), (.terminal, nil, false, true), (.cleared, nil, false, false),
      (.agent, nil, false, false),
    ] as [(InboxOutcome, ActionPlace?, Bool, Bool)])
  func anItemThatArrivedWhileTheUserWasThereIsReportedSeparately(
    _ outcome: InboxOutcome, _ place: ActionPlace?, _ opened: Bool, _ counts: Bool
  ) throws {
    let there = (0..<4).map { item(100 + $0, outcome: outcome, place: place, alreadyThere: true, opened: opened) }

    let w = try week(items(enough) + there)

    #expect(w.alreadyThere == (counts ? 4 : 0))
    #expect(w.resolvedInInbox.samples == enough)
    #expect(w.resolvedInInbox.value == 1)
    #expect(w.medianToResolveMs.samples == enough)
  }

  @Test func anItemThatArrivedWhileTheUserWasElsewhereIsInTheShare() throws {
    let elsewhere = (0..<4).map { item(100 + $0, place: .session, alreadyThere: false) }

    let w = try week(items(enough) + elsewhere)

    #expect(w.alreadyThere == 0)
    #expect(w.resolvedInInbox.samples == enough + 4)
  }

  // MARK: Opening the session

  @Test func openingTheSessionBeforeResolvingLeavesTheInbox() throws {
    let w = try week(items(enough), [nav("session", entered + 10 * second, session: "sab2cd", from: "inbox")])

    #expect(w.resolvedInInbox.value == 0)
  }

  @Test func openingAnotherSessionChangesNothing() throws {
    let w = try week(items(enough), [nav("session", entered + 10 * second, session: "sab3cd", from: "inbox")])

    #expect(w.resolvedInInbox.value == 1)
  }

  @Test(arguments: [-10 * second, 10 * minute])
  func openingTheSessionBeforeOrAfterTheItemChangesNothing(_ offset: Int64) throws {
    let back = nav("inbox", entered + offset + second, from: "session")

    let w = try week(items(enough), [nav("session", entered + offset, session: "sab2cd", from: "inbox"), back])

    #expect(w.resolvedInInbox.value == 1)
  }

  @Test func anItemWhoseNavRowsArePrunedKeepsItsOpenedSession() throws {
    let rows = (0..<enough).map { item($0, opened: true) }

    #expect(try week(rows).resolvedInInbox.value == 0)
  }

  // MARK: Samples

  @Test func nineteenSamplesAreTooFew() throws {
    #expect(try week(items(enough - 1)).resolvedInInbox.tooFew)
  }

  @Test func twentySamplesAreEnough() throws {
    #expect(try !week(items(enough)).resolvedInInbox.tooFew)
  }

  @Test func aWeekWithNoItemsHasNoShare() throws {
    let w = try week()

    #expect(w.resolvedInInbox.samples == 0)
    #expect(w.resolvedInInbox.value == nil)
  }

  // MARK: Times

  @Test func theTimeToResolveIsTheMedian() throws {
    let rows = (1...21).map { item($0, after: Int64($0) * minute) }

    #expect(try week(rows).medianToResolveMs.value == Double(11 * minute))
  }

  @Test func theTimeFromFirstShownStartsAtFirstShown() throws {
    let rows = (0..<21).map { item($0, shown: entered + 4 * minute, after: 5 * minute) }

    #expect(try week(rows).medianFromShownMs.value == Double(minute))
  }

  @Test func itemsThatWereNeverShownAreNotInTheTimeFromFirstShown() throws {
    let shown = (0..<21).map { item($0, shown: entered, after: 5 * minute) }

    let w = try week(shown + items(10, from: 100))

    #expect(w.medianFromShownMs.samples == shown.count)
    #expect(w.medianToResolveMs.samples == shown.count + 10)
  }

  @Test func itemsOpenLongerThanADayAreCounted() throws {
    let w = try week([item(1, after: 25 * hour), item(2, after: 23 * hour)])

    #expect(w.openOver24h == 1)
  }

  @Test func anItemThatIsStillOpenAfterADayIsCounted() throws {
    #expect(try week([item(1, outcome: nil, place: nil)]).openOver24h == 1)
  }

  // MARK: Guards

  @Test func theAcknowledgeShareCountsAcks() throws {
    let w = try week(items(5, outcome: .ack) + items(15, from: 100))

    #expect(w.acknowledged.value == 0.25)
  }

  @Test func aQuickReturnFromASessionIsPer100Moves() throws {
    let events = (0..<enough).flatMap { i -> [ActivityEvent] in
      let t = entered + Int64(i) * 10 * minute
      let stay = i < 5 ? 5 * second : minute
      return [
        nav("inbox", t - minute), nav("session", t, session: "sab2cd", from: "inbox"),
        nav("inbox", t + stay, from: "session"),
      ]
    }

    let w = try week([], events)

    #expect(w.openedAndBack.samples == enough)
    #expect(w.openedAndBack.value == 25)
  }

  @Test func theExitsToASessionAreAShareOfTheMovesOutOfTheInbox() throws {
    let exits = (0..<enough).map { i in
      nav(i < 15 ? "session" : "board", entered + Int64(i) * minute, session: i < 15 ? "sab2cd" : nil, from: "inbox")
    }
    let others = (0..<5).map { nav("session", entered + hour + Int64($0) * minute, session: "sab2cd", from: "board") }

    let w = try week([], exits + others)

    #expect(w.exitsToSession.value == 0.75)
    #expect(w.exitsToSession.samples == enough)
  }

  @Test func backUsesAreDividedByTheDaysWithActivity() throws {
    let backs = [0, 1, 2, 24].map { h in
      ActivityEvent(t: entered + Int64(h) * hour, kind: "command", data: ["name": "back", "via": "key"])
    }

    #expect(try week([], backs).backPerActiveDay.value == 2)
  }

  // MARK: Failed opens

  private static let visits = (0..<100).map {
    nav("session", entered + Int64($0) * minute, session: "sab3cd", from: "board")
  }

  @Test func retriesOfOneSessionWithinAMinuteCountOnce() throws {
    let w = try week([], Self.visits + [0, 5, 20].map { failedOpen(entered + $0 * second) })

    #expect(w.failedOpens.value == 1)
    #expect(w.rawFailedOpens == 3)
  }

  @Test func failuresOfTwoSessionsCountTwice() throws {
    let w = try week([], Self.visits + [failedOpen(entered), failedOpen(entered + second, session: "sab4cd")])

    #expect(w.failedOpens.value == 2)
  }

  @Test func aLaterFailureOfTheSameSessionCountsAgain() throws {
    let w = try week([], Self.visits + [failedOpen(entered), failedOpen(entered + 5 * minute)])

    #expect(w.failedOpens.value == 2)
  }

  @Test func errorsFromOtherRequestsAreNotFailedOpens() throws {
    let send = ActivityEvent(t: entered, kind: "error", session: "sab2cd", data: ["where": "send", "code": "refused"])

    #expect(try week([], Self.visits + [send]).rawFailedOpens == 0)
  }

  // MARK: Stored and live counts

  /// Three days of visits, quick returns, failed opens, and Back uses.
  private static let threeDays: [ActivityEvent] = (0..<3).flatMap { d in
    (0..<40).flatMap { i -> [ActivityEvent] in
      let t = time(12, 8 + d, 9) + Int64(i) * 5 * minute
      var events = [
        nav("session", t, session: "sab2cd", from: "inbox"),
        nav("inbox", t + (i < 10 ? 5 : 60) * second, from: "session"),
      ]
      if i % 8 == 0 { events.append(failedOpen(t + second)) }
      if i % 4 == 0 {
        events.append(ActivityEvent(t: t + 2 * minute, kind: "command", data: ["name": "back", "via": "key"]))
      }
      return events
    }
  }

  private static func counts(_ events: [ActivityEvent]) -> [DailyCount] {
    countAll(events, calendar())
  }

  private func expectSame(_ a: ActivityMetrics.Week, _ b: ActivityMetrics.Week) {
    #expect(a.openedAndBack.value == b.openedAndBack.value)
    #expect(a.openedAndBack.samples == b.openedAndBack.samples)
    #expect(a.failedOpens.value == b.failedOpens.value)
    #expect(a.rawFailedOpens == b.rawFailedOpens)
    #expect(a.backPerActiveDay.value == b.backPerActiveDay.value)
  }

  @Test func storedCountsGiveTheSameMetricsAsLiveEvents() throws {
    let live = try week([], Self.threeDays)
    try #require(live.openedAndBack.samples == 120)

    expectSame(try week(daily: Self.counts(Self.threeDays)), live)
  }

  @Test func aWeekThatIsPartStoredAndPartLiveCountsEachDayOnce() throws {
    let cut = time(12, 10)
    let stored = Self.counts(Self.threeDays.filter { $0.t < cut })

    let w = try week([], Self.threeDays.filter { $0.t >= cut }, daily: stored)

    expectSame(w, try week([], Self.threeDays))
  }

  // MARK: Weeks

  @Test(arguments: [1, 2])
  func aWeekStartsOnMondayWhateverTheCalendarSays(_ firstWeekday: Int) {
    let m = report(weeks: 3, firstWeekday: firstWeekday)

    #expect(m.weeks.map(\.start) == ["2026-11-30", "2026-12-07", "2026-12-14"])
  }

  @Test func sundayAndMondayAreInDifferentWeeks() {
    let sunday = item(1, entered: time(12, 6, 12), after: second)
    let monday = item(2, entered: time(12, 7, 12), after: second)

    let m = report([early, sunday, monday], weeks: 3)

    #expect(m.weeks.map(\.resolvedInInbox.samples) == [1, 1, 0])
  }

  @Test func theWeekInProgressIsPartial() {
    #expect(report([item(1, entered: time(11, 1))], weeks: 2).weeks.last?.partial == true)
  }

  @Test func aWeekThatEndedAfterFullRecordingIsNotPartial() throws {
    let early = nav("board", time(11, 1))

    #expect(try week([], [early]).partial == false)
  }

  @Test func anItemFromBeforeTheFirstUseLeavesTheEarlierWeeksPartial() {
    let m = report([early], [nav("board", time(12, 8, 12))], weeks: 3)

    #expect(m.weeks.map(\.start) == ["2026-11-30", "2026-12-07", "2026-12-14"])
    #expect(m.weeks.map(\.partial) == [true, true, true])
  }

  @Test(arguments: [1, 8])
  func theReportHasTheWeeksThatWereAskedFor(_ weeks: Int) {
    #expect(report(weeks: weeks).weeks.count == weeks)
  }

  @Test func weeksBeforeTheFirstCountAreLeftOut() {
    let m = report([item()], weeks: 8)

    #expect(m.weeks.map(\.start) == ["2026-12-07", "2026-12-14"])
    #expect(m.weeks.first?.partial == true)
  }

  /// One event on Tuesday December 8, with no item, and whether the report then has that week.
  @Test(
    arguments: [
      (nav("session", time(12, 8, 12), session: "sab2cd", via: "auto"), true),
      (failedOpen(time(12, 8, 12)), true),
      (ActivityEvent(t: time(12, 8, 12), kind: "command", data: ["name": "back", "via": "key"]), true),
      (nav("board", time(12, 8, 12)), true),
      (ActivityEvent(t: time(12, 8, 12), kind: "resume.ready", data: ["trigger": "open", "ms": 5]), false),
      (ActivityEvent(t: time(12, 8, 12), kind: "send", session: "sab2cd", data: ["via": "cli"]), false),
      (ActivityEvent(t: time(12, 8, 12), kind: "error", data: ["where": "send", "code": "refused"]), false),
      (ActivityEvent(t: time(12, 8, 12), kind: "error", data: ["where": "other", "code": "connection"]), false),
      (ActivityEvent(t: time(12, 8, 12), kind: "command", data: ["name": "showInbox", "via": "key"]), true),
      (ActivityEvent(t: time(12, 8, 12), kind: "window", data: ["width": 800, "height": 600]), false),
      (nav("board", time(12, 8, 12), via: "auto"), false),
      (nav("loops", time(12, 8, 12), from: "board", via: "auto"), false),
      (nav("board", time(12, 8, 12), from: "inbox", via: "auto"), true),
      (nav("manager", time(12, 8, 12), session: "sab2cd", via: "auto"), true),
    ] as [(ActivityEvent, Bool)])
  func anEventThatAMetricReadsStartsTheRecord(_ event: ActivityEvent, _ starts: Bool) {
    let m = report([], [event], weeks: 8)

    #expect(m.weeks.map(\.start) == (starts ? ["2026-12-07", "2026-12-14"] : []))
  }

  @Test func aVisitAndAFailedOpenWithNoActiveDayAreReported() throws {
    let m = report(
      [], [nav("session", time(12, 8, 12), session: "sab2cd", via: "auto"), failedOpen(time(12, 8, 12, 1))])

    let w = try #require(m.weeks.first)
    #expect(w.rawFailedOpens == 1)
    #expect(w.failedOpens.samples == 1)
    #expect(w.partial)
  }

  @Test func sbdsOwnEventsDoNotStartTheRecord() {
    let resume = ActivityEvent(t: time(11, 1), kind: "resume.ready", data: ["trigger": "open", "ms": 5])

    let m = report([], [resume, nav("board", time(12, 8, 12))], weeks: 8)

    #expect(m.weeks.map(\.start) == ["2026-12-07", "2026-12-14"])
    #expect(m.weeks.first?.partial == true)
  }

  // MARK: Splits

  @Test func theShareSplitsByKind() throws {
    let w = try week(items(enough, kind: .question) + items(enough, from: 100, place: .session, kind: .approval))

    #expect(w.byKind["question"]?.value == 1)
    #expect(w.byKind["approval"]?.value == 0)
  }

  @Test func theShareSplitsByBuild() throws {
    let w = try week(items(enough, build: "aaaaaaa") + items(enough, from: 100, place: .session, build: "bbbbbbb"))

    #expect(w.byBuild["aaaaaaa"]?.value == 1)
    #expect(w.byBuild["bbbbbbb"]?.value == 0)
  }

  @Test func aSplitWithTooFewItemsSaysSo() throws {
    let w = try week(items(enough, kind: .question) + items(3, from: 100, kind: .approval))

    #expect(w.byKind["approval"]?.tooFew == true)
  }
}
