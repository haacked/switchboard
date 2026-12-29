import Foundation
import Testing
import os

/// The long random runs, which start only when the environment asks for them:
/// - `SB_FAULT_SEED=<n>` replays one seed and shortens its failures.
/// - `SB_FAULT_SEEDS=<count>` runs that many seeds, or fewer when the time ends first.
/// - `SB_FAULT_SECONDS=<n>` limits the time, which is 600 seconds without it. Seeds take three quarters of it. Work that
///   has started then still ends, which can take minutes on a busy Mac.
/// - `SB_FAULT_FIRST=<n>` sets the first seed. Without it, the run starts at a random one.
///
/// Set `SWIFT_DETERMINISTIC_HASHING=1` too. sbd loops over dictionaries of sessions, and without it about one seed in
/// several hundred gives another run in another process.
@Suite(.timeLimit(.minutes(30))) struct LifecycleFaultTests {
  private static let hashing = ProcessInfo.processInfo.environment["SWIFT_DETERMINISTIC_HASHING"]

  /// What one seed gave, without its traces.
  private struct Record: Sendable {
    var seed: UInt64
    var place: String
    var milliseconds: Double
    var digest: UInt64
    /// Each failure of the seed, and what it needs of the plan's faults and restarts.
    var failures: [(whole: LifecycleFailure, cause: CausalPattern)]
    var harnessErrors: [String]
    var documentedLosses: Int
    var restarts: Int
    /// How often a fault did each thing.
    var effects: [String: Int]
    var tally: [String: Int]
    var reach: [String: Int]
  }

  /// Seeds at once, as many as the compile jobs of a build that holds one build slot.
  private static let workers = 3

  private static func setting<T: LosslessStringConvertible>(_ name: String) -> T? {
    ProcessInfo.processInfo.environment["SB_FAULT_\(name)"].flatMap(T.init)
  }

  @Test func replayOfOneSeed() throws {
    guard let seed: UInt64 = Self.setting("SEED") else { return }
    let outcome = try LifecycleOutcome.of(LifecyclePlan(seed: seed))
    print(outcome.report)
    #expect(outcome.harnessErrors == [])
    for failure in outcome.failures { print(try Self.shortened(failure)) }
  }

  @Test func randomSeeds() throws {
    let count: UInt64? = Self.setting("SEEDS")
    let seconds: Double? = Self.setting("SECONDS")
    guard count != nil || seconds != nil else { return }
    let chosen: UInt64? = Self.setting("FIRST")
    let first = chosen ?? UInt64.random(in: 1_000_000_000...2_000_000_000)
    let start = Date()
    // Shortening the failures then takes up to a third of the time that the seeds took.
    let seedsEnd = start + (seconds ?? 600) * 0.75
    let records = try Self.onWorkers { n -> Record? in
      guard n < count ?? .max, Date() < seedsEnd else { return nil }
      return try Self.record(first + n)
    }.sorted { $0.seed < $1.seed }
    let seedsWall = Date().timeIntervalSince(start)

    let groups = Dictionary(grouping: records.flatMap(\.failures), by: \.cause)
      .sorted { ($1.value.count, $0.value[0].whole.plan.seed) < ($0.value.count, $1.value[0].whole.plan.seed) }
    var lines = [Self.summary(records, wall: seedsWall)]
    if let count, records.count < count { lines.append("the time ended after \(records.count) of \(count) seeds") }
    lines.append(
      "violations: \(groups.map(\.value.count).reduce(0, +)) in \(records.count { !$0.failures.isEmpty }) seeds, "
        + "in \(groups.count) groups by property and cause:")
    lines += groups.map { group in
      let seeds = Set(group.value.map(\.whole.plan.seed)).sorted().prefix(10).map(String.init)
      return "  \(group.value.count) from seeds \(seeds.joined(separator: " ")): \(group.key)"
    }
    Self.printNow(lines.joined(separator: "\n"))

    let shrinksEnd = Date() + max(20, seedsWall / 3)
    let shortened = try Self.onWorkers { n -> UInt64? in
      guard n < groups.count, Date() < shrinksEnd else { return nil }
      Self.printNow(try Self.shortened(groups[Int(n)].value[0].whole))
      return n
    }
    Self.printNow("shortened \(shortened.count) of \(groups.count) groups")
    #expect(records.filter { !$0.harnessErrors.isEmpty }.map(\.seed) == [])
  }

  /// Prints at once, so that a run that gets stopped keeps what it found.
  private static func printNow(_ text: String) {
    print(text)
    fflush(stdout)
  }

  /// Runs `body` with 0, 1, 2, and so on until it returns nil.
  private static func onWorkers<T: Sendable>(_ body: @escaping @Sendable (UInt64) throws -> T?) throws -> [T] {
    let state = OSAllocatedUnfairLock<(next: UInt64, done: Bool, results: [T], error: (any Error)?)>(
      initialState: (0, false, [], nil))
    DispatchQueue.concurrentPerform(iterations: workers) { _ in
      while true {
        let n = state.withLock { state -> UInt64? in
          defer { state.next += 1 }
          return state.done ? nil : state.next
        }
        guard let n else { return }
        do {
          let result = try body(n)
          state.withLock { if let result { $0.results.append(result) } else { $0.done = true } }
        } catch {
          state.withLock { ($0.done, $0.error) = (true, error) }
        }
      }
    }
    return try state.withLock { state in
      if let error = state.error { throw error }
      return state.results
    }
  }

  private static func record(_ seed: UInt64) throws -> Record {
    let start = Date()
    let plan = LifecyclePlan(seed: seed)
    let outcome = try LifecycleOutcome.of(plan)
    let wall = Date().timeIntervalSince(start) * 1000
    let failures = try outcome.failures.map { failure -> (whole: LifecycleFailure, cause: CausalPattern) in
      var shrinker = LifecycleShrinker(failure)
      try shrinker.findCause()
      return (failure, shrinker.best.pattern)
    }
    return Record(
      seed: seed, place: plan.hosted.isEmpty ? "local" : "with a host", milliseconds: wall,
      digest: digest(outcome.traces.joined()), failures: failures, harnessErrors: outcome.harnessErrors,
      documentedLosses: outcome.documentedLosses, restarts: outcome.restarts,
      effects: outcome.effects.reduce(into: [:]) { $0[$1, default: 0] += 1 }, tally: outcome.tally,
      reach: outcome.reach)
  }

  private static func shortened(_ failure: LifecycleFailure) throws -> String {
    var shrinker = LifecycleShrinker(failure)
    try shrinker.shrink()
    return shrinker.report(of: failure)
  }

  private static func summary(_ records: [Record], wall: Double) -> String {
    let add = { (counts: [[String: Int]]) in
      counts.reduce(into: [:]) { $0.merge($1, uniquingKeysWith: +) }.sorted { $0.key < $1.key }
        .map { "  \($0.key): \($0.value)" }
    }
    let errors = records.filter { !$0.harnessErrors.isEmpty }
    var lines = [
      "LIFECYCLE SUMMARY: \(records.count) seeds from \(records.first?.seed ?? 0) to \(records.last?.seed ?? 0) "
        + "in \(Int(wall)) s, \(records.map(\.restarts).reduce(0, +)) restarts, "
        + "trace digest \(String(digest(records.map { String($0.digest) }), radix: 16))"
    ]
    for (place, runs) in Dictionary(grouping: records, by: \.place).sorted(by: { $0.key < $1.key }) {
      let walls = runs.map(\.milliseconds).sorted()
      lines.append(
        "\(runs.count) runs \(place): median \(Int(walls[walls.count / 2])) ms, "
          + "p95 \(Int(walls[walls.count * 95 / 100])) ms")
    }
    if hashing == nil { lines.append("SWIFT_DETERMINISTIC_HASHING is not set, so a seed may not replay") }
    lines.append("harness errors: \(errors.count)")
    lines += errors.prefix(10).map { "  seed \($0.seed): \($0.harnessErrors)" }
    lines.append("documented losses: \(records.map(\.documentedLosses).reduce(0, +))")
    lines += ["what the checks met:"] + add(records.map(\.tally))
    lines += ["what the faults did:"] + add(records.map(\.effects))
    lines += ["reach before the ending:"] + add(records.map(\.reach))
    return lines.joined(separator: "\n")
  }

  /// The same in every process, unlike `hashValue`.
  private static func digest(_ lines: some Sequence<String>) -> UInt64 {
    lines.joined(separator: "\n").utf8.reduce(0xcbf2_9ce4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
  }
}
