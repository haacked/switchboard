import Foundation
import SwitchboardCore
import Testing

extension FakeGitHub {
  /// The UserStats queries that the fake answered.
  var userStatsRequests: [Request] { requests.filter { $0.kind == "userStats" } }
}

/// The `stats` op and `sb stats`: the work sessions that sbd started, and the user's merged and reviewed PRs from
/// GitHub, by day, week, and month in the caller's calendar. A session start outlives the session. Manager
/// conversations, follow-ups that never started, and imported sessions don't count. A GitHub failure still answers
/// the sessions, with the reason.
@Suite(.blocking(timeLimit: .seconds(120))) struct UserStatsTests {
  static let calendar: [String: JSON] = ["timeZone": "America/Los_Angeles", "firstWeekday": 1]

  /// A sbd whose GitHub client asks `github`.
  static func instance(_ github: FakeGitHub, accounts: [String] = [], config extra: [String: JSON] = [:]) throws
    -> Instance
  {
    try Instance(accounts: accounts, config: Instance.gitHubConfig(github).merging(extra) { $1 })
  }

  func stats(_ sbd: Instance, refresh: Bool = false) throws -> UserStats {
    var args = Self.calendar
    if refresh { args["refresh"] = true }
    return try sbd.client.call("stats", args, as: UserStats.self)
  }

  func buckets(_ stats: UserStats, _ period: StatsPeriod) throws -> [StatsBucket] {
    try #require(stats.periods[period.rawValue], "no \(period.rawValue) in \(stats.periods.keys)")
  }

  /// The sessions that each period's window counts. sbd runs on a test clock, so a test sums the window rather
  /// than reading today's bucket.
  func sessions(_ stats: UserStats) throws -> [StatsPeriod: Int] {
    try Dictionary(
      uniqueKeysWithValues: StatsPeriod.allCases.map { ($0, try buckets(stats, $0).map(\.sessions).reduce(0, +)) })
  }

  static let one: [StatsPeriod: Int] = [.day: 1, .week: 1, .month: 1]
  static let none: [StatsPeriod: Int] = [.day: 0, .week: 0, .month: 0]

  // MARK: Sessions

  @Test func aStartedWorkSessionCounts() throws {
    let github = try FakeGitHub()
    let sbd = try Self.instance(github)

    _ = try sbd.idleSession()

    let answer = try stats(sbd)
    #expect(try sessions(answer) == Self.one)
    let since = try #require(answer.since)
    #expect(since <= (try sbd.now()))
  }

  @Test func aSessionWithoutAPromptCountsOnceClaudeStarts() throws {
    let github = try FakeGitHub()
    let sbd = try Self.instance(github)

    let s = try sbd.new(name: "bare")
    try sbd.waitFor(s.id, "its first prompt card") { $0.state == .needsYou }

    #expect(try sessions(stats(sbd)) == Self.one)
  }

  @Test func noSessionsCountNothing() throws {
    let github = try FakeGitHub()
    let sbd = try Self.instance(github)

    let answer = try stats(sbd)

    #expect(try sessions(answer) == Self.none)
    #expect(answer.since == nil)
  }

  @Test func aManagerConversationAndAnUnstartedFollowupDontCount() throws {
    let github = try FakeGitHub()
    let repos = try Repos()
    try repos.make("acme/widgets")
    let sbd = try Self.instance(github, config: ["repoRoots": [.string(repos.root)]])

    _ = try idleConversation(sbd)
    try sbd.sb("followup", "add", "--json", "--repo", "acme/widgets", "Fix the cache.")
    _ = try sbd.idleSession()

    #expect(try sessions(stats(sbd)) == Self.one)
  }

  @Test func aRelaunchDoesNotCountAgain() throws {
    let github = try FakeGitHub()
    let sbd = try Self.instance(github)
    let s = try sbd.idleSession()

    try sbd.stopClaude(s.id)
    try turn(sbd, s.id, "again")

    #expect(try sessions(stats(sbd)) == Self.one)
  }

  @Test func aRemovedSessionStillCounts() throws {
    let github = try FakeGitHub()
    let sbd = try Self.instance(github)
    let s = try sbd.idleSession()

    try sbd.sb("rm", s.id)
    try sbd.waitUntilGone(s.id, timeout: 30)

    #expect(try sessions(stats(sbd)) == Self.one)
  }

  @Test func aRestartKeepsTheCountWithoutCountingTwice() throws {
    let github = try FakeGitHub()
    let sbd = try Self.instance(github)
    _ = try sbd.idleSession()

    sbd.stopSbd()
    try sbd.startSbd()

    #expect(try sessions(stats(sbd)) == Self.one)
  }

  /// A session that started before sbd recorded starts has no `session_starts` row. The load's backfill gives it one.
  @Test func aRestartCountsAStartedSessionThatHasNoRecordedStart() throws {
    let github = try FakeGitHub()
    let sbd = try Self.instance(github)
    let s = try sbd.idleSession()

    sbd.stopSbd()
    let r = try sbd.sqlite("DELETE FROM session_starts WHERE id = '\(s.id)'")
    try #require(r.status == 0, Comment(rawValue: r.stderr))
    try sbd.startSbd()

    #expect(try sessions(stats(sbd)) == Self.one)
  }

  /// An imported session started outside Switchboard. It has `started` set, so the load's backfill must not count
  /// it either.
  @Test func anImportedSessionDoesNotCountEvenAfterARestart() throws {
    let github = try FakeGitHub()
    let sbd = try Self.instance(github, accounts: ["A"])
    let id = UUID().uuidString.lowercased()
    try sbd.writeAgents("A", [OperatorResetTests().agentRow(sbd, id, name: "imported")])

    try #require(try sbd.client.importSessions([id]).imported.count == 1)
    #expect(try sessions(stats(sbd)) == Self.none)

    sbd.stopSbd()
    try sbd.startSbd()

    #expect(try sessions(stats(sbd, refresh: true)) == Self.none)
  }

  // MARK: GitHub counts

  @Test func sbdSendsOneQueryPerPeriod() throws {
    let github = try FakeGitHub()
    let sbd = try Self.instance(github)

    _ = try stats(sbd)

    let queries = github.userStatsRequests
    #expect(queries.count == 3)
    #expect(Set(queries.map { $0.ids.filter { $0.hasPrefix("m") }.count }) == [14, 8, 6])
    #expect(queries.allSatisfy { $0.ids.filter { $0.hasPrefix("r") }.count == $0.ids.count / 2 })
  }

  @Test func everyBucketGetsTheCountsThatGitHubAnswered() throws {
    let github = try FakeGitHub()
    github.setUserStats(merged: 3, reviewed: 5)
    let sbd = try Self.instance(github)

    let answer = try stats(sbd)

    #expect(answer.githubError == nil)
    for period in StatsPeriod.allCases {
      let built = try buckets(answer, period)
      #expect(built.allSatisfy { $0.merged == 3 && $0.reviewed == 5 }, "\(period): \(built)")
    }
  }

  /// Alias `m<i>` of a period's query must fill bucket `i` of that period, so each count lands under its own bar.
  @Test func eachAliasFillsItsOwnBucketOfItsOwnPeriod() throws {
    let github = try FakeGitHub()
    github.setUserStats { count, alias in
      (alias.hasPrefix("m") ? 1000 : 2000) + count * 10 + Int(alias.dropFirst())!
    }
    let sbd = try Self.instance(github)

    let answer = try stats(sbd)

    for period in StatsPeriod.allCases {
      let built = try buckets(answer, period)
      let n = built.count
      #expect(built.map(\.merged) == built.indices.map { 1000 + n * 10 + $0 }, "\(period)")
      #expect(built.map(\.reviewed) == built.indices.map { 2000 + n * 10 + $0 }, "\(period)")
    }
  }

  @Test func aSecondReadUsesTheCachedCounts() throws {
    let github = try FakeGitHub()
    github.setUserStats(merged: 3, reviewed: 5)
    let sbd = try Self.instance(github)
    _ = try stats(sbd)
    github.setUserStats(merged: 4, reviewed: 6)

    let answer = try stats(sbd)

    #expect(github.userStatsRequests.count == 3)
    #expect(try buckets(answer, .day).last?.merged == 3)
  }

  @Test func aRefreshReadsGitHubAgain() throws {
    let github = try FakeGitHub()
    github.setUserStats(merged: 3, reviewed: 5)
    let sbd = try Self.instance(github)
    _ = try stats(sbd)
    github.setUserStats(merged: 4, reviewed: 6)

    let answer = try stats(sbd, refresh: true)

    #expect(github.userStatsRequests.count == 6)
    #expect(try buckets(answer, .day).last?.merged == 4)
  }

  @Test func aGitHubFailureStillAnswersTheSessionsWithTheReason() throws {
    let github = try FakeGitHub()
    github.failUserStats("Resource not accessible by integration")
    let sbd = try Self.instance(github)
    _ = try sbd.idleSession()

    let answer = try stats(sbd)

    #expect(try sessions(answer) == Self.one)
    for period in StatsPeriod.allCases {
      let built = try buckets(answer, period)
      #expect(built.allSatisfy { $0.merged == nil && $0.reviewed == nil }, "\(period): \(built)")
    }
    let error = try #require(answer.githubError)
    #expect(error.contains("Resource not accessible by integration"), "\(error)")
  }

  // MARK: sb stats

  @Test func sbStatsPrintsTheAnswerWithJSON() throws {
    let github = try FakeGitHub()
    github.setUserStats(merged: 3, reviewed: 5)
    let sbd = try Self.instance(github)
    _ = try sbd.idleSession()

    let printed = try decode(UserStats.self, try sbd.sb("stats", "--json"))

    #expect(try buckets(printed, .day).count == 14)
    #expect(try buckets(printed, .week).count == 8)
    #expect(try buckets(printed, .month).count == 6)
    #expect(try sessions(printed) == Self.one)
    #expect(try buckets(printed, .day).last?.merged == 3)
  }

  /// Without GitHub's counts the table prints "-" rather than 0, which would read as no PRs.
  @Test func sbStatsPrintsATable() throws {
    let github = try FakeGitHub()
    github.failUserStats("Resource not accessible by integration")
    let sbd = try Self.instance(github)

    let r = try sbd.run(["stats"])

    #expect(r.status == 0, "\(text(r))")
    let lines = r.stdout.split(separator: "\n").map(String.init)
    #expect(lines.filter { $0.hasSuffix(":") && !$0.hasPrefix(" ") } == ["day:", "week:", "month:"])
    let rows = lines.filter { $0.hasPrefix("  ") && !$0.contains("sessions") }
    #expect(rows.count == 14 + 8 + 6, "\(r.stdout)")
    #expect(rows.allSatisfy { $0.split(separator: " ").suffix(2) == ["-", "-"] }, "\(r.stdout)")
    #expect(lines.contains("streak: 0 days"))
    #expect(lines.contains { $0.hasPrefix("no PR counts: ") })
  }
}
