import Foundation

/// A count of one thing on one local day under one build. sbd keeps these rows after it deletes the events.
public struct DailyCount: Codable, Hashable, Sendable {
  /// The local day, such as 2026-12-21.
  public var day: String
  /// nil for events from before sbd recorded the build.
  public var build: String?
  public var metric: String
  public var key: String
  public var count: Int

  public init(day: String, build: String?, metric: String, key: String, count: Int) {
    self.day = day
    self.build = build
    self.metric = metric
    self.key = key
    self.count = count
  }
}

/// Turns the activity log's events into daily counts. sbd deletes the events after 30 days, so this also counts what no
/// metric reads yet.
public enum ActivityDaily {
  /// `from>to` of each `nav`.
  public static let moves = "nav"
  public static let moveVias = "nav.via"
  /// Moves from the Inbox to a session that went back to the Inbox within `bounceMs`.
  public static let bounces = "bounce"
  /// `name/via` of each command.
  public static let commands = "command"
  /// `where/code` of each failed request.
  public static let errors = "error"
  /// Failed opens, with the retries of one session counted once.
  public static let failedOpens = "open.failed"
  public static let sends = "send"
  public static let resumes = "resume"
  /// The commands and moves that the user made. A day without one is a day that the user did not use the app.
  public static let active = "active"

  public static let bounceMs: Int64 = 10_000
  public static let retryMs: Int64 = 60_000
  /// How long after an event another event can change its counts: the return that makes a move a bounce, or the
  /// retry of a failed open.
  public static let neighbourMs = max(bounceMs, retryMs)

  /// sbd deletes the events before this time, at the start of a local day, and writes their counts as it does.
  /// `ActivityKinds.accepts` takes no event older than the log's retention, so no event that sbd still stores can be
  /// within `neighbourMs` after a deleted one.
  public static func deletesBefore(_ now: Int64, _ calendar: Calendar) -> Int64 {
    startOfDay(now - ActivityLog.retentionMs - neighbourMs, calendar)
  }

  public static func startOfDay(_ t: Int64, _ calendar: Calendar) -> Int64 {
    UserStats.ms(calendar.startOfDay(for: SnoozePresets.date(t)))
  }

  static func day(_ t: Int64, _ calendar: Calendar) -> String {
    String(Wait.formatTime(t, zone: calendar.timeZone).prefix(10))
  }

  /// The counts of the events that `day` gives a day. It reads the others only to tell whether a counted one bounced
  /// or was retried, and those come after the counted one. A count therefore never needs an event from before the
  /// ones it counts.
  public static func count(_ events: [ActivityEvent], day: (ActivityEvent) -> String?) -> [DailyCount] {
    let events = events.sorted { ($0.t, $0.id ?? 0) < ($1.t, $1.id ?? 0) }
    var counts: [Key: Int] = [:]
    func add(_ metric: String, _ key: String, _ e: ActivityEvent) {
      guard let day = day(e) else { return }
      counts[Key(day: day, build: e.build, metric: metric, key: key), default: 0] += 1
    }
    let navs = events.filter { $0.kind == "nav" }
    for (i, e) in navs.enumerated() {
      let from = e.data["from"]?.string ?? "none"
      let to = e.data["to"]?.string ?? "none"
      add(moves, "\(from)>\(to)", e)
      add(moveVias, e.data["via"]?.string ?? "none", e)
      if from == "inbox", to == "session", i + 1 < navs.count {
        let next = navs[i + 1]
        if next.data["to"]?.string == "inbox", next.t - e.t < bounceMs { add(bounces, "", e) }
      }
    }
    for e in events {
      switch e.kind {
      case "command": add(commands, "\(e.data["name"]?.string ?? "none")/\(e.data["via"]?.string ?? "other")", e)
      case "send": add(sends, e.data["via"]?.string ?? "cli", e)
      case "resume.ready": add(resumes, e.data["trigger"]?.string ?? "none", e)
      case "error": add(errors, "\(e.data["where"]?.string ?? "other")/\(e.data["code"]?.string ?? "other")", e)
      default: break
      }
      if e.kind == "command" || (e.kind == "nav" && e.data["via"]?.string != "auto") { add(active, "", e) }
    }
    // A run of retries counts once, at its last failure.
    var nextFailure: [String: Int64] = [:]
    for e in events.reversed() where e.kind == "error" && e.data["where"]?.string == "open" {
      // Only events from before the app named the session have none. They share one key.
      let session = e.session ?? ""
      if nextFailure[session].map({ $0 - e.t > retryMs }) ?? true { add(failedOpens, "", e) }
      nextFailure[session] = e.t
    }
    return counts.map { DailyCount(day: $0.day, build: $0.build, metric: $0.metric, key: $0.key, count: $1) }
  }

  private struct Key: Hashable {
    var day: String
    var build: String?
    var metric: String
    var key: String
  }
}
