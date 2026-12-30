import Foundation

@testable import SwitchboardCore
@testable import SwitchboardService

/// One violation of one plan.
struct LifecycleFailure: Sendable {
  var plan: LifecyclePlan
  var violation: LifecycleViolation
  var pattern: CausalPattern
  var known: LifecycleKnownFailure?

  var verdict: String {
    known.map { "KNOWN as \($0.rawValue)" } ?? "UNKNOWN: matches no record in LifecycleKnownFailures.swift"
  }
}

/// Looks for a shorter plan that fails like a long one: the same property, session, and message, after the same last
/// events, with no fault that the long one didn't have, and the same known failure or none.
struct LifecycleShrinker {
  /// The failures of one run of the plan.
  typealias Run = (LifecyclePlan) throws -> [LifecycleFailure]

  private let run: Run
  private(set) var best: LifecycleFailure
  /// How many more plans it may run.
  private(set) var budget: Int
  /// The plans that did not fail the same way. `best` only moves to patterns with the same causes or fewer, so they
  /// don't match a later one either.
  private var rejected: [LifecyclePlan] = []

  init(_ failure: LifecycleFailure, budget: Int = 400, run: @escaping Run = LifecycleShrinker.simulate) {
    best = failure
    self.budget = budget
    self.run = run
  }

  static func simulate(_ plan: LifecyclePlan) throws -> [LifecycleFailure] {
    let outcome = try LifecycleOutcome.of(plan)
    return outcome.harnessErrors.isEmpty ? outcome.failures : []
  }

  /// Keeps the plan when it fails the same way.
  private mutating func keeps(_ plan: LifecyclePlan) throws -> Bool {
    guard budget > 0, plan != best.plan, !rejected.contains(plan) else { return false }
    budget -= 1
    guard
      let same = try run(plan).first(where: {
        LifecycleViolation.same($0.violation, best.violation) && best.pattern.covers($0.pattern)
          && $0.known == best.known
      })
    else {
      rejected.append(plan)
      return false
    }
    best = same
    return true
  }

  private mutating func keeps(_ change: (inout LifecyclePlan) -> Void) throws -> Bool {
    var plan = best.plan
    change(&plan)
    return try keeps(plan)
  }

  /// Takes away each fault, restart, and loss of the link that the violation doesn't need, and leaves the other steps
  /// and the time as they are. What stays in the pattern is the cause.
  mutating func findCause() throws {
    let suspects = best.plan.steps.indices.filter { best.plan.steps[$0].isSuspect }
    if try keeps({ $0.clear() }) { return }
    for i in suspects { _ = try keeps { $0.steps[i].clear() } }
  }

  mutating func shrink() throws {
    try findCause()
    var before: LifecyclePlan
    repeat {
      before = best.plan
      try removeSteps()
      for i in best.plan.steps.indices { _ = try keeps { $0.steps[i].fault = nil } }
      try simplify()
    } while best.plan != before && budget > 0
  }

  private mutating func removeSteps() throws {
    var size = max(1, best.plan.steps.count / 2)
    while true {
      var i = 0
      while i < best.plan.steps.count {
        let end = min(i + size, best.plan.steps.count)
        if try !keeps({ $0.steps.removeSubrange(i..<end) }) { i = end }
      }
      if size == 1 { return }
      size /= 2
    }
  }

  /// Makes the numbers of the plan and of its steps smaller.
  private mutating func simplify() throws {
    for i in best.plan.steps.indices {
      _ = try keeps { $0.steps[i].delaysHook = false }
      _ = try keeps { $0.steps[i].during = nil }
      _ = try keeps { $0.steps[i].command = nil }
      while try keepsOne(of: best.plan.steps[i].smaller, at: i) {}
    }
    _ = try keeps { $0.pace = $0.pace.map { ClaudePace(seed: $0.seed) } }
    _ = try keeps { $0.liveCap = nil }
    _ = try keeps { plan in
      plan.sessions = plan.steps.map(\.session).max() ?? 1
      plan.hosted = plan.hosted.filter { $0 <= plan.sessions }
    }
    for id in best.plan.hosted.sorted() { _ = try keeps { $0.hosted.remove(id) } }
  }

  private mutating func keepsOne(of steps: [LifecycleStep], at i: Int) throws -> Bool {
    for step in steps where try keeps({ $0.steps[i] = step }) { return true }
    return false
  }

  /// The violation, its cause, the short plan, and how to run the seed again. For an unknown failure, it also says what to
  /// do when the failure does not come back.
  func report(of original: LifecycleFailure) -> String {
    let report = """
      FAILURE seed \(original.plan.seed): \(original.violation)
      \(original.verdict)
      cause: \(best.pattern)
      \(original.plan.steps.count) steps shortened to \(best.plan.steps.count):
      \(best.plan)
      replay: SWIFT_DETERMINISTIC_HASHING=1 SB_FAULT_SEED=\(original.plan.seed) bin/test --filter replayOfOneSeed
      """
    // The replay passes when a record matches each failure.
    guard original.known == nil else { return report }
    return report + """

      If the replay does not fail, the failure depends on the order of sbd's dictionaries, which differs in each \
      process. Run the same command several times without SWIFT_DETERMINISTIC_HASHING.
      """
  }
}

extension LifecyclePlan {
  /// Leaves a run without faults, restarts, and lost links.
  mutating func clear() {
    for i in steps.indices { steps[i].clear() }
  }
}

extension LifecycleStep {
  /// Whether it can be the cause of a violation that a run without faults, restarts, and lost links wouldn't have.
  fileprivate var isSuspect: Bool {
    switch action {
    case .restart, .dropLink: true
    default: fault != nil
    }
  }

  /// Leaves only the time that the step took.
  fileprivate mutating func clear() {
    fault = nil
    switch action {
    case .restart, .dropLink: action = .advance(milliseconds: 0)
    default: break
    }
  }

  /// The step with one of its numbers smaller, the smallest first.
  fileprivate var smaller: [LifecycleStep] {
    var steps: [LifecycleStep] = []
    for ms in Self.smaller(gap, 0) {
      steps.append(self)
      steps[steps.count - 1].gap = ms
    }
    let actions: [LifecycleAction] =
      switch action {
      case .waitUntil(let seconds): Self.smaller(seconds, 1).map { .waitUntil(seconds: $0) }
      case .resolveWait(let n): Self.smaller(n, 0).map { .resolveWait($0) }
      case .dropLink(let ms): Self.smaller(ms, 1).map { .dropLink(milliseconds: $0) }
      case .advance(let ms): Self.smaller(ms, 0).map { .advance(milliseconds: $0) }
      default: []
      }
    for action in actions {
      steps.append(self)
      steps[steps.count - 1].action = action
    }
    for fault in fault?.smaller ?? [] {
      steps.append(self)
      steps[steps.count - 1].fault = fault
    }
    return steps
  }

  fileprivate static func smaller(_ n: Int, _ least: Int) -> [Int] {
    var found: [Int] = []
    for m in [least, n / 2, n - 1] where m >= least && m < n && !found.contains(m) { found.append(m) }
    return n - least > 40 ? found.dropLast() : found
  }
}

extension LifecycleFault {
  fileprivate var smaller: [LifecycleFault] {
    let less = { LifecycleStep.smaller($0, 1) }
    return switch self {
    case .refuseWrites(let first, let count):
      less(count).map { .refuseWrites(first: first, count: $0) }
        + less(first).map { .refuseWrites(first: $0, count: count) }
    case .crashAtWrite(let n): less(n).map { .crashAtWrite($0) }
    case .crashAtCommand(let n, let ran): less(n).map { .crashAtCommand($0, ran: ran) }
    case .failTmux(let n): less(n).map { .failTmux($0) }
    case .loseAnswer(let n, let ran, .silence(let ms)):
      less(ms).map { .loseAnswer(n, ran: ran, .silence(milliseconds: $0)) }
        + less(n).map { .loseAnswer($0, ran: ran, .silence(milliseconds: ms)) }
    case .loseAnswer(let n, let ran, let answer): less(n).map { .loseAnswer($0, ran: ran, answer) }
    }
  }
}
