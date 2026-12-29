import Foundation
import Testing

/// The shrinker on failures that a function plants, so no simulation runs.
@Suite struct LifecycleShrinkerTests {
  private let violation = LifecycleViolation(
    property: .lost, session: "s1", token: MessageToken.text(1), detail: "no claude had it")

  private func failure(_ plan: LifecyclePlan, _ effects: Set<String>, last: [String] = ["sent"]) -> LifecycleFailure {
    LifecycleFailure(
      plan: plan, violation: violation,
      pattern: CausalPattern(property: .lost, finding: "no claude had it", last: last, effects: effects))
  }

  /// A long plan whose message is lost when a crash at a write from the second on follows the message.
  private var long: LifecyclePlan {
    var plan = LifecyclePlan(seed: 30_001)
    for i in plan.steps.indices {
      plan.steps[i].action = .tick
      plan.steps[i].fault = i % 7 == 0 ? .failTmux(3) : nil
    }
    plan.steps[11].action = .send
    plan.steps[30].fault = .crashAtWrite(9)
    return plan
  }

  private func plant(_ plan: LifecyclePlan) -> [LifecycleFailure] {
    guard let sent = plan.steps.firstIndex(where: { $0.action == .send }),
      plan.steps[sent...].contains(where: {
        if case .crashAtWrite(let n) = $0.fault { return n > 1 }
        return false
      })
    else { return [] }
    let fails = plan.steps.contains { $0.fault?.kind == .failTmux }
    return [failure(plan, fails ? ["crash", "tmux failed"] : ["crash"])]
  }

  @Test func aPlantedFailureShrinksToItsMessageAndItsFault() throws {
    let original = plant(long)[0]
    var shrinker = LifecycleShrinker(original, run: plant)
    try shrinker.shrink()
    let steps = shrinker.best.plan.steps
    #expect(steps.count == 2)
    #expect(steps.first?.action == .send)
    #expect(steps.last?.fault == .crashAtWrite(2))
    #expect(steps.allSatisfy { $0.gap == 0 && $0.during == nil && !$0.delaysHook })
    #expect(shrinker.best.plan.sessions <= long.sessions)
    let report = shrinker.report(of: original)
    print(report)
    #expect(report.contains("FAILURE seed 30001: s1 \(MessageToken.text(1)) an accepted message is lost"))
    #expect(report.contains("; after sent; crash\n"))
    #expect(report.contains("50 steps shortened to 2:"))
    #expect(report.contains("fault crashAtWrite(2)"))
    #expect(
      report.contains("replay: SWIFT_DETERMINISTIC_HASHING=1 SB_FAULT_SEED=30001 bin/test --filter replayOfOneSeed"))
    #expect(report.contains("\nUNKNOWN: matches no record in LifecycleKnownFailures.swift\n"))
    #expect(report.contains("If the replay does not fail, the failure depends on the order of sbd's dictionaries"))
    var known = original
    known.known = .localPause
    #expect(shrinker.report(of: known).contains("\nKNOWN as #1249: "))
    #expect(!shrinker.report(of: known).contains("If the replay does not fail"))
  }

  @Test func theCauseIsWhatTheViolationNeeds() throws {
    let original = plant(long)[0]
    #expect(original.pattern.effects == ["crash", "tmux failed"])
    var shrinker = LifecycleShrinker(original, run: plant)
    try shrinker.findCause()
    #expect(shrinker.best.pattern.effects == ["crash"])
    #expect(shrinker.best.plan.steps.count == long.steps.count)
    #expect(shrinker.best.plan.steps.compactMap(\.fault) == [.crashAtWrite(9)])
  }

  /// A shorter plan that fails for another reason would name the wrong cause.
  @Test(arguments: ["effect", "last", "session", "property", "known"]) func anotherFailureIsNotKept(_ what: String)
    throws
  {
    let original = plant(long)[0]
    var shrinker = LifecycleShrinker(
      original,
      run: { plan in
        if plan.steps.count == original.plan.steps.count { return self.plant(plan) }
        var other = self.failure(
          plan, what == "effect" ? ["refused sent"] : ["crash"], last: [what == "last" ? "paste" : "sent"])
        if what == "session" {
          other.violation = LifecycleViolation(property: .lost, session: "s2", token: violation.token, detail: "")
        }
        if what == "property" { other.pattern.property = .stuck }
        if what == "known" { other.known = .localPause }
        return [other]
      })
    try shrinker.shrink()
    #expect(shrinker.best.plan.steps.count == original.plan.steps.count)
  }

  @Test func theRunsAreBounded() throws {
    nonisolated(unsafe) var runs = 0
    var shrinker = LifecycleShrinker(
      plant(long)[0], budget: 25,
      run: { plan in
        runs += 1
        return self.plant(plan)
      })
    try shrinker.shrink()
    #expect(runs == 25)
    #expect(shrinker.budget == 0)
  }
}
