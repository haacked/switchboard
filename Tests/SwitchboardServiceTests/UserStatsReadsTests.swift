import Foundation
import Testing
import os

@testable import SwitchboardCore
@testable import SwitchboardService

/// The cache in front of the You panel's GitHub reads.
@Suite struct UserStatsReadsTests {
  private let zone = TimeZone(identifier: "America/Los_Angeles")!

  private var buckets: [StatsPeriod: [DateInterval]] { buckets(daysLater: 0) }

  /// The buckets on a Wednesday afternoon in Los Angeles, `days` later.
  private func buckets(daysLater days: Int) -> [StatsPeriod: [DateInterval]] {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    let now = Date(timeIntervalSince1970: 1_765_400_000 + Double(days) * 86_400)
    return Dictionary(
      uniqueKeysWithValues: StatsPeriod.allCases.map { ($0, StatsBuckets.buckets($0, calendar: calendar, now: now)) })
  }

  /// A GitHub answer that gives every alias of `query` the count `n`.
  private static func answer(_ query: String, _ n: Int) -> JSON {
    let count = query.components(separatedBy: "issueCount").count - 1
    var data: [String: JSON] = [:]
    var viewer: [String: JSON] = [:]
    for i in 0..<count {
      data["m\(i)"] = ["issueCount": .number(Double(n))]
      viewer["r\(i)"] = ["totalPullRequestReviewContributions": .number(Double(n + 1))]
    }
    data["viewer"] = .object(viewer)
    return ["data": .object(data)]
  }

  @Test func readsEachPeriodOnceAndAnswersFromTheCacheAfter() throws {
    let reads = UserStatsReads()
    let queries = OSAllocatedUnfairLock(initialState: [String]())
    let read: @Sendable (String) throws -> JSON = { query in
      queries.withLock { $0.append(query) }
      return Self.answer(query, 3)
    }

    let first = try reads.counts(buckets, timeZone: zone, refresh: false, read: read)
    let second = try reads.counts(buckets, timeZone: zone, refresh: false, read: read)

    #expect(queries.withLock { $0.count } == 3)
    #expect(first[.day]?.count == 14)
    #expect(first[.week]?.map(\.merged) == Array(repeating: 3, count: 8))
    #expect(first[.month]?.map(\.reviewed) == Array(repeating: 4, count: 6))
    #expect(second[.week]?.map(\.merged) == first[.week]?.map(\.merged))
  }

  @Test func refreshReadsGitHubAgain() throws {
    let reads = UserStatsReads()
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let read: @Sendable (String) throws -> JSON = { query in
      let n = calls.withLock { c in
        c += 1
        return c
      }
      return Self.answer(query, n)
    }

    _ = try reads.counts(buckets, timeZone: zone, refresh: false, read: read)
    let refreshed = try reads.counts(buckets, timeZone: zone, refresh: true, read: read)

    #expect(calls.withLock { $0 } == 6)
    #expect(refreshed[.day]?.allSatisfy { $0.merged > 3 } == true)
  }

  /// Cached counts match their buckets by position, so a period whose first bucket moves, or a new time zone, reads
  /// GitHub again instead of showing counts shifted by a bucket.
  @Test func aMovedFirstBucketOrANewZoneMissesTheCache() throws {
    let reads = UserStatsReads()
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let read: @Sendable (String) throws -> JSON = { query in
      let n = calls.withLock { c in
        c += 1
        return c
      }
      return Self.answer(query, n)
    }

    let first = try reads.counts(buckets, timeZone: zone, refresh: false, read: read)
    let aDayLater = try reads.counts(buckets(daysLater: 1), timeZone: zone, refresh: false, read: read)
    let berlin = try reads.counts(buckets, timeZone: TimeZone(identifier: "Europe/Berlin")!, refresh: false, read: read)

    #expect(aDayLater[.day]?.map(\.merged) != first[.day]?.map(\.merged))
    #expect(aDayLater[.month]?.map(\.merged) == first[.month]?.map(\.merged))
    #expect(berlin[.month]?.map(\.merged) != first[.month]?.map(\.merged))
  }

  @Test func aFailedReadThrowsAndIsNotCached() throws {
    let reads = UserStatsReads()
    let fail = OSAllocatedUnfairLock(initialState: true)
    let read: @Sendable (String) throws -> JSON = { query in
      if fail.withLock({ $0 }) { throw APIError("GitHub answered 502") }
      return Self.answer(query, 1)
    }

    #expect(throws: APIError.self) { try reads.counts(buckets, timeZone: zone, refresh: false, read: read) }
    fail.withLock { $0 = false }
    let counts = try reads.counts(buckets, timeZone: zone, refresh: false, read: read)

    #expect(counts[.month]?.map(\.merged) == Array(repeating: 1, count: 6))
  }

  @Test func aPartialAnswerThrowsInsteadOfReadingZero() {
    let reads = UserStatsReads()
    let read: @Sendable (String) throws -> JSON = { _ in ["data": ["m0": ["issueCount": 2]]] }

    #expect(throws: APIError.self) { try reads.counts(buckets, timeZone: zone, refresh: false, read: read) }
  }
}
