/// Reads the `snooze` and `unsnooze` events that an older sbd recorded, so that `Service.migrateSnoozes` can turn a
/// snooze that still runs into a pause. Nothing else reads these events.
public enum SnoozeMigration {
  /// The kinds that start or end a snooze by themselves. A snooze ends for good at any later pause or resume.
  public static let kinds = ["snooze", "unsnooze", "paused", "unpaused"]

  /// The end of the snooze that still runs at `now` after `events`, a session's log from its first event, or nil when
  /// none runs. The older sbd ended a snooze early on a new prompt, a CI failure, or the PR's merge, and only another
  /// `snooze` started it again. A log of only `kinds` shows no early end, so it gives a time that the whole log may
  /// refuse.
  public static func runningEnd(_ events: [Event], at now: Int64) -> Int64? {
    var facts = SessionFacts()
    var end: Int64?
    for event in events {
      let before = end.flatMap { event.t < $0 ? WakeTriggers(facts) : nil }
      let (touched, turnRan) = (facts.lastTouched, facts.turnRunning)
      facts.apply(event)
      switch event.kind {
      case "snooze":
        end = event.data["until"]?.int.map(Int64.init) ?? end
      case "unsnooze", "paused", "unpaused":
        end = nil
      default:
        let ended =
          if let before {
            before.wake(after: WakeTriggers(facts)) != nil
          } else {
            // A host's clock can run ahead of this Mac's, so an event can carry a time past the end of a snooze that
            // still runs here. Such an event ends the snooze only when the user acted or a turn started.
            facts.lastTouched != touched || (!turnRan && facts.turnRunning)
              || SessionFacts.wakeClearingKinds.contains(event.kind)
          }
        if ended { end = nil }
      }
    }
    return end.flatMap { now < $0 ? $0 : nil }
  }
}
