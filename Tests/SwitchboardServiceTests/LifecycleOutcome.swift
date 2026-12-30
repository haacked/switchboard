import Foundation

@testable import SwitchboardCore
@testable import SwitchboardService

/// Why a violation happened, in words that stay the same when steps that it doesn't need go away.
struct CausalPattern: Hashable, Sendable, CustomStringConvertible {
  var property: LifecycleViolation.Property
  /// What the check found, without names and numbers.
  var finding: String
  /// The last events of the message in the world and in sbd's log, oldest first.
  var last: [String]
  /// What the faults did, each once.
  var effects: Set<String>

  var description: String {
    "\(property.rawValue): \(finding); after \(last.joined(separator: ", ")); "
      + (effects.isEmpty ? "no fault" : effects.sorted().joined(separator: " + "))
  }

  /// Whether `other` shows the same failure with the same causes or fewer.
  func covers(_ other: CausalPattern) -> Bool {
    property == other.property && finding == other.finding && last == other.last
      && effects.isSuperset(of: other.effects)
  }
}

extension LifecycleRun {
  func pattern(_ v: LifecycleViolation) -> CausalPattern {
    let finding = v.detail.prefix { !":;[".contains($0) }.split(separator: " ").filter { Int($0) == nil }
    let token = v.token ?? MessageToken.all(in: v.detail).first
    return CausalPattern(
      property: v.property, finding: finding.joined(separator: " "),
      last: Array((token.map { life(of: $0, in: v.session) } ?? []).suffix(3)), effects: Set(world.faults.effects))
  }

  /// What the world and sbd did with the message, by time. claude's own hooks are left out, because the world already
  /// says what claude did.
  private func life(of token: String, in session: String) -> [String] {
    let world = (world.history[session]?.trace ?? []).filter { $0.line.contains(token) }
      .map { ($0.t, String($0.line.prefix { $0 != " " })) }
    let log = events(session).filter { $0.kind.first?.isLowercase == true && $0.data.text.contains(token) }
      .map { ($0.t, $0.kind) }
    return (world + log).enumerated().sorted { ($0.element.0, $0.offset) < ($1.element.0, $1.offset) }
      .map(\.element.1)
  }

  /// How far the plan's steps got, before the ending helps every message along. The keys name the place of the
  /// session.
  func reach(of plan: LifecyclePlan) -> [String: Int] {
    var reach: [String: Int] = [:]
    for id in sessions {
      let place = world.hosted.contains(id) ? "host" : "local"
      let history = world.history[id] ?? SimHistory()
      let sent = Set(events(id).filter { $0.kind == "sent" }.flatMap { MessageToken.all(in: $0.data.text) })
      let mine = messages.values.filter { $0.session == id }
      let accepted = mine.filter(accepted(events(id)))
      let waits = plan.steps.filter { step in
        if case .waitUntil = step.action { return "s\(step.session)" == id }
        return false
      }
      let counts = [
        "accepted": accepted.count, "received": accepted.count { history.received.contains($0.token) },
        "launches": history.launches.count, "pastes": history.launches.map(\.pasted.count).reduce(0, +),
        "restarts with a queue": restartsWithQueue[id] ?? 0, "waits": waits.count,
        "waits that fired": waits.count { sent.contains(MessageToken.text($0.token)) },
      ]
      for (name, count) in counts { reach["\(place) \(name)", default: 0] += count }
    }
    for step in plan.steps {
      guard let kind = step.fault?.kind else { continue }
      let place = plan.hosted.contains(step.session) ? "host" : "local"
      reach["\(place) \(kind.rawValue) drawn", default: 0] += 1
      if world.faults.struck.contains(step.token) { reach["\(place) \(kind.rawValue) fired", default: 0] += 1 }
    }
    return reach
  }
}

/// What one plan led to.
struct LifecycleOutcome: Sendable {
  var plan: LifecyclePlan
  var violations: [LifecycleViolation]
  /// The pattern of each violation.
  var patterns: [CausalPattern]
  var evidence: [LifecycleEvidence]
  var harnessErrors: [String]
  /// What the faults did.
  var effects: [String]
  var restarts: Int
  var documentedLosses: Int
  /// How often the checks met each state and each excuse.
  var tally: [String: Int]
  var reach: [String: Int]
  var traces: [[String]]

  var failures: [LifecycleFailure] {
    violations.indices.map {
      LifecycleFailure(
        plan: plan, violation: violations[$0], pattern: patterns[$0], known: evidence[$0].known(violations[$0]))
    }
  }

  /// The plan, what failed, and what happened, for a person to read.
  var report: String {
    ([plan.description] + failures.map { "VIOLATION \($0.violation)\n\($0.verdict)" }
      + harnessErrors.map { "HARNESS \($0)" }
      + ["what the faults did: \(effects)", "documented losses: \(documentedLosses)"]
      + traces.enumerated().map { i, lines in "s\(i + 1):\n    " + lines.joined(separator: "\n    ") })
      .joined(separator: "\n")
  }

  static func of(_ plan: LifecyclePlan) throws -> LifecycleOutcome {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim, sessions: plan.sessions, hosted: plan.hosted, liveCap: plan.liveCap)
      defer { run.close() }
      run.world.pace = plan.pace
      run.ticksByItself = plan.pace != nil
      run.perform(plan.steps)
      let reach = run.reach(of: plan)
      let violations = run.finish()
      return LifecycleOutcome(
        plan: plan, violations: violations, patterns: violations.map(run.pattern),
        evidence: violations.map { run.evidence[$0]! }, harnessErrors: sim.harnessErrors,
        effects: run.world.faults.effects, restarts: run.restarts, documentedLosses: run.documentedLosses.count,
        tally: run.tally,
        reach: reach, traces: run.sessions.map(run.trace))
    }
  }
}
