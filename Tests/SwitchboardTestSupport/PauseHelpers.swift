import Foundation

@testable import SwitchboardCore

/// The one place that builds a `Pause`, so that the tests follow its initializer.
public func pauseOf(
  by: Author = .you, from: Pause.Pauser? = nil, reason: String? = nil, since: Int64 = 1_000, until: Wait? = nil,
  message: String? = nil, remindAt: Int64? = nil, remindAfter: Int64? = nil
) -> Pause {
  Pause(
    by: by, from: from, reason: reason, since: since, until: until, message: message, remindAt: remindAt,
    remindAfter: remindAfter)
}

public let managerPauser = Pause.Pauser(id: "m1", name: "Manager", kind: .manager)
/// A chat's pauser names its group.
public let flagsChatPauser = Pause.Pauser(id: "c1", name: "Flags", kind: .chat)
public let workPauser = Pause.Pauser(id: "k3x9p", name: "flag-cache", kind: .work)

/// `session()` with the pause.
public func pausedSession(_ pause: Pause = pauseOf(), done: Bool = false, waits: [Wait]? = nil) -> Session {
  var s = session(done: done)
  s.waits = waits
  s.pause = pause
  return s
}

/// The time that the reminder tests set their reminders for.
public let reminderAt = epochMs(2026, 12, 6, 9, 0, zone: .current)
public let reminderDayMs: Int64 = 24 * 3_600_000
