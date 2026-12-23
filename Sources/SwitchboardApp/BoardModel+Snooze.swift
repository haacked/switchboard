import Foundation
import SwitchboardCore

extension BoardModel {
  /// Holds the session's Inbox item in Waiting until `until`. The Inbox moves
  /// its focus from a snoozed item to the next one.
  func snooze(_ id: String, until: Date) {
    guard snoozing.insert(id).inserted else { return }
    perform(
      "snooze", ["session": .string(id), "until": .string(Self.requestTime(until))],
      finally: { self.snoozing.remove(id) })
    stepInboxPast(id)
  }

  /// Ends the session's snooze, which puts its item back in the Inbox.
  func unsnooze(_ id: String) {
    performOnce(id, in: \.snoozing, "unsnooze", ["session": .string(id)], then: { self.storeLastSeen(id, reply: $0) })
  }
}
