import CryptoKit
import Foundation
import SwitchboardCore

extension Service {
  var activitySwitch: SwitchFile { SwitchFile(home.activityLog, label: "the activity log") }

  /// Sets the switch when the request names `enabled`, and returns the status. With `counts` false, the
  /// status leaves out the row count and the oldest row, which the app's frequent reads don't need.
  func activityRequest(_ args: JSON) throws -> JSON {
    // An sbd that started with the log off can get this request before its first tick has ended the rows of the last
    // run. The log stays off when sbd can't end them.
    if args["enabled"]?.bool == true, !activityOn { try stopInbox() }
    if let on = try activitySwitch.apply(args) {
      if activityOn, !on { inboxOff = nowMs() }
      activityOn = on
      // A tick can come too late: sbd can stop before it, and the log can turn on again before it. The next tick
      // tries again when this fails.
      if !on { logFailure("can't end the Inbox items") { try stopInbox() } }
    }
    guard args["counts"]?.bool != false else {
      return try JSON(encoding: ActivityStatus(enabled: activityOn, events: 0, oldest: nil))
    }
    let summary = try store.activitySummary()
    return try JSON(encoding: ActivityStatus(enabled: activityOn, events: summary.count, oldest: summary.oldest))
  }

  /// `durationMs` limits the report to the rows from that many milliseconds before now onward.
  func activityReport(_ args: JSON) throws -> JSON {
    let since = try sinceMs(args)
    let events = try store.activity(since: since ?? 0)
    return try JSON(encoding: ActivityReport.build(events, enabled: activityOn, since: since))
  }

  /// The time `durationMs` milliseconds before now, or nil when the request names no `durationMs`.
  func sinceMs(_ args: JSON) throws -> Int64? {
    guard let duration = args["durationMs"] else { return nil }
    guard let ms = duration.int, ms >= 0 else { throw APIError("durationMs is a whole number of milliseconds") }
    return nowMs() - Int64(ms)
  }

  /// Logs how long the last resume took to reach this SessionStart, while the log is on. `facts` are the
  /// session's facts before the SessionStart, so only the first SessionStart after a resume counts.
  func recordResumeReady(_ id: String, _ facts: SessionFacts, at t: Int64) {
    guard activityOn, let trigger = facts.lastResumeTrigger, let launch = facts.lastLaunch,
      !facts.startedSinceLaunch
    else { return }
    let event = ActivityEvent(
      t: t, kind: "resume.ready", session: id,
      data: ["trigger": .string(trigger.rawValue), "ms": .number(Double(t - launch))], build: build)
    do { try store.append(activity: event) } catch { logLine("can't store resume.ready for \(id): \(error)") }
  }

  /// Stores the app's events that `ActivityKinds` accepts and that name no session or a session sbd knows,
  /// while the log is on. It drops the rest, except that it keeps an `error` for a session that is gone, because a
  /// request can fail for that reason. `ActivityKinds.accepts` checked that the event's session has the shape of a
  /// session id. `build` in the request is the app's build, which each stored event gets.
  func activityRecord(_ args: JSON) throws -> JSON {
    let events = try JSONCoding.convert(args["events"] ?? .array([]), to: [ActivityEvent].self)
    guard activityOn else { return ["stored": 0, "refused": .number(Double(events.count))] }
    let now = nowMs()
    let build = args["build"]?.string.flatMap { BuildInfo.isValid($0) ? $0 : nil }
    let accepted = events.filter { event in
      guard ActivityKinds.accepts(event, now: now) else { return false }
      return event.kind == "error" || event.session.map { entries[$0] != nil } != false
    }
    try store.transaction {
      for var e in accepted {
        e.build = build
        try store.append(activity: e)
      }
    }
    return ["stored": .number(Double(accepted.count)), "refused": .number(Double(events.count - accepted.count))]
  }

  /// Logs a message that the user wrote, while the log is on. The row holds a keyed hash of the normalized
  /// text, so the report can count repeats without the text. `text` leaves out the paths of attached images, which
  /// differ on each send.
  func recordSendActivity(_ session: String?, _ text: String, via: String, _ delivery: Delivery?, targets: Int? = nil) {
    guard activityOn else { return }
    logFailure("can't store a send in the activity log") {
      var data: [String: JSON] = [
        "via": .string(via), "length": .number(Double(text.count)), "textHash": .string(try textHash(text)),
      ]
      if let delivery { data["delivery"] = .string(delivery.rawValue) }
      if let targets { data["targets"] = .number(Double(targets)) }
      try store.append(
        activity: ActivityEvent(t: nowMs(), kind: "send", session: session, data: .object(data), build: build))
    }
  }

  /// Where a `send` request came from: one of `ActivityKinds.sendVias`, or else `cli`.
  static func sendVia(_ via: String?) -> String {
    via.flatMap { ActivityKinds.sendVias.contains($0) ? $0 : nil } ?? "cli"
  }

  /// The first 16 hex digits of an HMAC-SHA256 of the text, after the text is lowercased and each run of white
  /// space becomes one space.
  func textHash(_ text: String) throws -> String {
    let normalized = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    let code = HMAC<SHA256>.authenticationCode(for: Data(normalized.utf8), using: try loadActivityKey())
    return code.prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  /// Reads the key, or makes one that only the user can read.
  private func loadActivityKey() throws -> SymmetricKey {
    if let activityKey { return activityKey }
    let path = home.activityKey
    var data = FileManager.default.contents(atPath: path) ?? Data()
    if data.count != 32 {
      data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
      guard FileManager.default.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o600])
      else { throw APIError("can't write \(path)") }
    }
    let key = SymmetricKey(data: data)
    activityKey = key
    return key
  }

  private var activityCalendar: Calendar { StatsBuckets.calendar(timeZone: nil, firstWeekday: nil) }

  /// Once every `pruneEveryMs`, saves what the events say about the Inbox items, and moves the events older than the
  /// log's retention into the daily counts.
  func countActivityIfDue(now: Int64) {
    guard now - activityCounted >= ActivityLog.pruneEveryMs else { return }
    activityCounted = now
    logFailure("can't count the activity log") { try store.countActivity(now: now, calendar: activityCalendar) }
  }

  func activityMetrics(_ args: JSON) throws -> JSON {
    let weeks = args["weeks"]?.int ?? 8
    guard args["weeks"] == nil || args["weeks"]?.int != nil, (1...520).contains(weeks) else {
      throw APIError("weeks is a whole number from 1 to 520")
    }
    return try JSON(
      encoding: store.activityMetrics(weeks: weeks, enabled: activityOn, now: nowMs(), calendar: activityCalendar))
  }
}
