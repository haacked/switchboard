import Foundation
import SwitchboardCore

extension Service {
  /// The user's profile as config.json holds it now, so a change reaches the next launch without a restart.
  var profile: UserProfile { currentConfig?.profile ?? config.profile }

  /// The `profile` request. Without `profile` it answers the profile. With it, it changes each field that `profile`
  /// names, where an empty or null value clears the field, and saves the result in config.json. Only the user can
  /// change it, so a session can't rewrite the text that every session's prompt holds.
  func profileRequest(_ args: JSON) throws -> JSON {
    if let change = args["profile"] {
      try requireUser(args, "only you can change your profile, from the You panel in the Switchboard app")
      let keys = Set(UserProfile.CodingKeys.allCases.map(\.stringValue))
      guard let fields = change.object,
        fields.allSatisfy({ keys.contains($0.key) && ($0.value.string != nil || $0.value == .null) })
      else {
        throw APIError("profile must be an object whose fields, \(keys.sorted().joined(separator: ", ")), are text")
      }
      let current = try JSON(encoding: profile).object ?? [:]
      let merged = current.merging(fields) { $1 }.filter { $0.value != .null }
      let updated = try JSONCoding.convert(JSON.object(merged), to: UserProfile.self)
      if let zone = updated.timeZone, TimeZone(identifier: zone) == nil {
        throw APIError("\(zone) isn't a time zone identifier, such as America/Los_Angeles")
      }
      try saveSetting("profile", try JSON(encoding: updated))
      return try JSON(encoding: updated)
    }
    return try JSON(encoding: profile)
  }

  /// The `stats` request: each period's sessions started, PRs merged, PRs reviewed, and the interventions and tokens of
  /// its merged sessions, in the caller's time zone and week. It runs off the state queue. The session counts come from
  /// `session_starts` on the state queue, and the PR counts from GitHub off it. A GitHub failure leaves the PR counts
  /// nil and says why in `githubError`.
  func userStats(_ args: JSON) throws -> UserStats {
    let calendar = StatsBuckets.calendar(timeZone: args["timeZone"]?.string, firstWeekday: args["firstWeekday"]?.int)
    let now = Date(timeIntervalSince1970: Double(nowMs()) / 1000)
    let buckets = StatsBuckets.all(calendar: calendar, now: now)
    let earliest = buckets.values.compactMap(\.first?.start).min() ?? now
    let earliestMs = Int64(earliest.timeIntervalSince1970 * 1000)
    let (starts, since) = try queue.sync {
      (
        try store.sessionStarts(since: earliestMs, kind: .work),
        try store.oldestSessionStart(kind: .work)
      )
    }
    var counts: UserStatsReads.Counts?
    var githubError: String?
    if let github {
      do {
        counts = try userStatsReads.counts(
          buckets, timeZone: calendar.timeZone, refresh: args["refresh"]?.bool == true
        ) { query in
          var stats = GitHubPoller.Stats()
          return try github.client.request(query, [:], stats: &stats)
        }
      } catch {
        githubError = "\(error)"
      }
    } else {
      githubError = "GitHub polling is off, so sbd can't count PRs"
    }
    return UserStats.build(
      buckets: buckets, sessionStarts: starts, github: counts, githubError: githubError, since: since,
      mergedSessions: try mergedSessions(since: earliestMs), readingTokens: !tokenReader.hasReadAll)
  }
}

/// The PR counts that sbd read from GitHub for the You panel, kept for `freshMs`. One read runs at a time, so a
/// second request waits for the first and then finds its answer in the cache.
final class UserStatsReads: @unchecked Sendable {
  typealias Counts = [StatsPeriod: [PRCounts]]

  static let freshMs: Int64 = 10 * 60 * 1000

  private let queue = DispatchQueue(label: "sbd.user-stats")
  /// Only `queue` reads and writes it.
  private var cache: [String: (at: Int64, counts: [PRCounts])] = [:]

  /// Each period's counts, from the cache while they are fresh and unless `refresh`, else from one `read` of
  /// `StatsBuckets.query` per period, which run at the same time. It throws the first failed read's error.
  func counts(
    _ buckets: [StatsPeriod: [DateInterval]], timeZone: TimeZone, refresh: Bool,
    read: @escaping @Sendable (String) throws -> JSON
  ) throws -> Counts {
    try queue.sync {
      let now = nowMs()
      cache = cache.filter { now - $0.value.at < Self.freshMs }
      var result: Counts = [:]
      var missing: [(period: StatsPeriod, buckets: [DateInterval], key: String)] = []
      for (period, list) in buckets {
        guard let first = list.first else { continue }
        let key = "\(period.rawValue) \(timeZone.identifier) \(first.start.timeIntervalSince1970) \(list.count)"
        if !refresh, let hit = cache[key] {
          result[period] = hit.counts
        } else {
          missing.append((period, list, key))
        }
      }
      let answers = concurrentMap(missing) { m in
        Result {
          try StatsBuckets.parse(
            read(StatsBuckets.query(m.period, buckets: m.buckets, timeZone: timeZone)), count: m.buckets.count)
        }
      }
      for (m, answer) in zip(missing, answers) {
        let counts = try answer.get()
        cache[m.key] = (now, counts)
        result[m.period] = counts
      }
      return result
    }
  }
}
