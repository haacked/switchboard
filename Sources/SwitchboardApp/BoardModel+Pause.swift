import Foundation
import SwitchboardCore

extension BoardModel {
  /// Pauses one session with no reason or message. sbd resumes it at `until`, or the user resumes it when `until` is
  /// nil. The Inbox moves its focus from the paused item to the next one.
  func pause(_ id: String, until: Date? = nil) {
    guard pausing.insert(id).inserted else { return }
    var args: [String: JSON] = ["session": .string(id)]
    if let until { args["until"] = .string(Self.requestTime(until)) }
    perform("pause", args, finally: { self.pausing.remove(id) })
    // The request names the place that the user paused from, so the Inbox moves on after `perform` reads it.
    stepInboxPast(id)
  }

  /// Moves the reminder of a paused session to `at`.
  func remindAgain(_ id: String, at: Date) {
    perform(
      "pause-reminder", ["session": .string(id), "at": .string(Self.requestTime(at))], advance: inboxAdvance(for: id))
  }

  /// Moves the reminder of a paused session to `after` ms from now. It sends the interval as a duration, so sbd
  /// keeps it as the pause's `remindAfter` and the next reminder offers the same interval.
  func remindAgain(_ id: String, after: Int64) {
    perform(
      "pause-reminder", ["session": .string(id), "at": .string(Pause.interval(after))], advance: inboxAdvance(for: id))
  }

  /// Stops reminding. The session stays paused, and sbd keeps watching its condition.
  func clearReminder(_ id: String) {
    perform("pause-reminder", ["session": .string(id), "clear": true], advance: inboxAdvance(for: id))
  }

  /// Drops the answer that sbd found in Slack. The session stays paused, and sbd judges later replies.
  func keepWaiting(_ id: String) {
    perform("pause-keep-waiting", ["session": .string(id)], advance: inboxAdvance(for: id))
  }

  func pauseGroup(_ id: String) { sendToGroup("pause", id) }

  /// Resumes each paused member with the message in its own pause.
  func resumeGroup(_ id: String) { sendToGroup("resume", id) }

  /// A group pause or resume succeeds even when some members fail, so the failures come back in its rows.
  private func sendToGroup(_ op: String, _ id: String) {
    perform(
      op, ["group": .string(id)],
      then: { result in
        guard let report = try? JSONCoding.convert(result, to: PauseReport.self) else { return }
        let failed = report.sessions.filter { $0.result == .failed }.map { "\($0.name): \($0.error ?? "failed")" }
        if !failed.isEmpty { self.actionError = "\(op): \(failed.joined(separator: "; "))" }
      })
  }
}
