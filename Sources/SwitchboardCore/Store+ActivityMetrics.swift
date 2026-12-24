import Foundation

extension Store {
  /// Saves what the app's events say about the Inbox items, and deletes the events before
  /// `ActivityDaily.deletesBefore`. It writes the daily counts of the events that it deletes in the same transaction,
  /// and at no other time.
  public func countActivity(now: Int64, calendar: Calendar) throws {
    try transaction {
      let events = try activity()
      let start = try activityCounted()
      // The start of the log never moves back, also when the clock does.
      let through = max(ActivityDaily.deletesBefore(now, calendar), start?.through ?? .min)
      let timeline = ScreenTimeline(events, after: start)
      let items = try inboxItems()
      let deletes = events.contains { $0.t < through }
      let kept = deletes ? through : start?.through
      try save(joined: zip(items, joined(items, timeline, keeping: kept)).filter { $0 != $1 }.map(\.1))
      guard deletes else { return }
      let counts = ActivityDaily.count(events) { $0.t < through ? ActivityDaily.day($0.t, calendar) : nil }
      try moveToDaily(counts, before: through, screen: timeline.screen(before: through))
    }
  }

  /// The metrics of the last `weeks` weeks, the current one included. It counts the events that the log still
  /// holds from the log, and the deleted ones from the daily counts. It reads no event after `now`, and it reads
  /// each item as it was at `now`.
  public func activityMetrics(weeks: Int, enabled: Bool, now: Int64, calendar: Calendar) throws -> ActivityMetrics {
    let events = try activity().filter { $0.t <= now }
    let start = try activityCounted()
    let live = ActivityDaily.count(events) { ActivityDaily.day($0.t, calendar) }
    let items = try inboxItems().filter { $0.entered <= now }.map { item in
      var item = item
      if let end = item.resolved, end > now { (item.resolved, item.outcome, item.place) = (nil, nil, nil) }
      return item
    }
    return try ActivityMetrics.build(
      counts: activityDaily() + live, items: joined(items, ScreenTimeline(events, after: start)), enabled: enabled,
      weeks: weeks, now: now, calendar: calendar)
  }

  /// `items`, in the order in which sbd made them, with what the app's events say about each one. `kept` is for a
  /// count, as in `InboxItem.join`.
  private func joined(_ items: [InboxItem], _ timeline: ScreenTimeline, keeping kept: Int64? = nil) -> [InboxItem] {
    var joined: [String: InboxItem] = [:]
    for list in Dictionary(grouping: items, by: \.session).values {
      // `inbox.shown` names only the session. The rows of a session do not overlap, so an exposure belongs to the
      // row that was the session's item: from the end of the row before it, and before the next row takes the
      // exposures. The report reads a row that ended after its `now` as one with no end. After the clock steps back,
      // a row can arrive at a time before the end of the row before it.
      var prior = Int64.min
      for (i, item) in list.enumerated() {
        let next = i + 1 < list.count ? list[i + 1].entered : nil
        let end = item.resolved ?? next ?? .max
        var item = item
        item.join(
          timeline, after: min(prior, item.entered), before: next.map { max($0 - InboxItem.clockSlackMs, end) },
          keeping: kept)
        joined[item.id] = item
        prior = end
      }
    }
    return items.map { joined[$0.id] ?? $0 }
  }
}
