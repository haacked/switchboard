import Foundation
import Testing
import os

@testable import SwitchboardCore
@testable import SwitchboardService

// Each sequence makes sbd fail in the way that an issue describes. A `withKnownIssue` block holds the failure. The fix
// of the issue makes the test fail, because Swift Testing fails a known issue that no longer occurs. Then turn the
// sequence into a plain test that expects no violation, and remove the record when no sequence is left for it.

/// A sequence of the random runs, shortened, and what the failure needs.
private struct KnownSequence: Sendable, CustomTestStringConvertible {
  enum Cause {
    case fault(Int)
    case step(Int)
  }

  let known: LifecycleKnownFailure
  let seed: UInt64
  let session: String
  let token: String
  let cause: Cause
  let plan: LifecyclePlan

  init(
    _ known: LifecycleKnownFailure, seed: UInt64, session: Int, token: Int, cause: Cause, plan: LifecyclePlan
  ) {
    (self.known, self.seed, self.session) = (known, seed, "s\(session)")
    (self.token, self.cause, self.plan) = (MessageToken.text(token), cause, plan)
  }

  var testDescription: String { "\(known) from seed \(seed)" }

  /// The plan without the fault or the action that the failure needs.
  var withoutCause: LifecyclePlan {
    var plan = plan
    switch cause {
    case .fault(let i): plan.steps[i].fault = nil
    case .step(let i): (plan.steps[i].action, plan.steps[i].fault) = (.advance(milliseconds: 0), nil)
    }
    return plan
  }

  private static let outcomes = OSAllocatedUnfairLock<[UInt64: LifecycleOutcome]>(initialState: [:])

  /// What the plan led to. Several tests change the evidence of one run, so each plan runs once.
  func outcome() throws -> LifecycleOutcome {
    if let outcome = Self.outcomes.withLock({ $0[seed] }) { return outcome }
    let outcome = try LifecycleOutcome.of(plan)
    Self.outcomes.withLock { $0[seed] = outcome }
    return outcome
  }

  func violations(in outcome: LifecycleOutcome) -> [LifecycleViolation] {
    outcome.violations.filter { $0.session == session && $0.token == token }
  }
}

@Suite(.serialized, .timeLimit(.minutes(30))) struct LifecycleKnownFailureTests {
  @Test func eachRecordHasASequence() {
    #expect(Set(sequences.map(\.known)) == Set(LifecycleKnownFailure.allCases))
  }

  /// Without any one part of the evidence, or with another cause in its place, the failure matches no record.
  @Test(arguments: sequences)
  private func aKnownSequenceFailsAsItsRecordSaysAndNeedsEachPart(_ sequence: KnownSequence) throws {
    let outcome = try sequence.outcome()
    #expect(outcome.harnessErrors == [])
    expectKnownIssue(sequence, outcome)

    let changes = evidenceChanges(for: sequence)
    #expect(changes.count > 1)
    let violations = sequence.violations(in: outcome)
    for (violation, evidence) in zip(outcome.violations, outcome.evidence) where violations.contains(violation) {
      #expect(evidence.known(violation) == sequence.known, "\(outcome.report)")
      for (name, change) in changes {
        var changed = evidence
        change(&changed)
        #expect(changed.known(violation) == nil, "\(name)")
      }
    }
  }

  @Test(arguments: sequences) private func aSequenceWithoutItsCausePasses(_ sequence: KnownSequence) throws {
    let outcome = try LifecycleOutcome.of(sequence.withoutCause)
    #expect(outcome.harnessErrors == [])
    #expect(outcome.violations == [], "\(outcome.report)")
  }

  @Test func aSequenceThatStopsFailingFailsItsTest() throws {
    let sequence = sequences[0]
    let fixed = try LifecycleOutcome.of(sequence.withoutCause)
    withKnownIssue("the known issue was not recorded") { expectKnownIssue(sequence, fixed) }
  }

  private func expectKnownIssue(_ sequence: KnownSequence, _ outcome: LifecycleOutcome) {
    withKnownIssue("\(sequence.known.rawValue)") { #expect(sequence.violations(in: outcome) == []) }
  }

  /// Another bug of sbd would leave this evidence. It differs from that of the recorded sequence in one fact.
  @Test(arguments: otherBugs) private func aLossFromAnotherBugMatchesNoRecord(_ bug: OtherEvidence) throws {
    let (before, after) = try bug.known()
    #expect(before == bug.sequence?.known)
    #expect(after == nil)
  }

  /// sbd without another bug leaves this evidence too, because it knew more or less than its log says.
  @Test(arguments: otherTraces) private func aLossThatOnlyLooksLikeAnotherBugMatchesItsRecord(
    _ trace: OtherEvidence
  ) throws {
    let (before, after) = try trace.known()
    #expect(before == trace.sequence?.known)
    #expect(after == before)
  }

  /// Runs a command of this Mac's tmux that sbd did not send.
  private func tmux(_ world: LifecycleWorld, _ args: [String], input: Data? = nil) -> CommandResult {
    let mac = world.mac
    let server = ["-S", "\(mac.sbFolder)/tmux.sock", "-f", "\(mac.sbFolder)/tmux.conf"]
    return world.run(mac.tmuxPath, server + args, input: input, on: mac)
  }

  /// `decided` and `readEmpty` say what sbd's paste went by, and not what another command of tmux did.
  @Test func aPasteTellsWhenSbdDecidedAndWhetherItReadTheBox() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idle(sim)
      defer { run.close() }
      let asked = sim.now
      run.perform([LifecycleStep(.send, 2), LifecycleStep(.advance(milliseconds: 1000))])
      let pasting = try #require(run.events("s1").last { $0.kind == "pasting" })
      let load = ["load-buffer", "-b", "sb-s1", "-"]
      #expect(tmux(run.world, load, input: Data("typed".utf8)).status == 0)
      #expect(tmux(run.world, ["paste-buffer", "-b", "sb-s1", "-t", "=s1-claude:"]).status == 0)
      let pastes = try #require(run.world.history["s1"]?.launches.last?.pastes)
      #expect(pastes.map(\.readEmpty) == [true, false])
      #expect(asked <= pastes[0].decided && pastes[0].decided < pasting.t)
      #expect(sim.harnessErrors == [])
    }
  }

  /// sbd can die between the save of a wait and its `wait` event, as in seed 592.
  @Test func aWaitNeedsOnlyTheEventOfItsEnd() throws {
    let sequence = try #require(sequences.first { $0.known == .waitSaveCrash })
    let outcome = try sequence.outcome()
    let violation = try #require(sequence.violations(in: outcome).first)
    var evidence = try #require(outcome.evidence.first)
    evidence.remove("wait")
    #expect(evidence.known(violation) == .waitSaveCrash)
  }

  /// tmux ends claude without a SIGTERM when sbd closes the pane, which is no exit of claude's own.
  @Test func aPaneThatSbdClosesIsNoExitOfClaude() throws {
    for closes in [true, false] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun.idle(sim)
        defer { run.close() }
        run.perform([LifecycleStep(.send, 2), LifecycleStep(.advance(milliseconds: 1000))])
        if closes {
          #expect(tmux(run.world, ["kill-session", "-t", "=s1-claude"]).status == 0)
        } else {
          run.claude("s1") { run.world.end($0, reports: false) }
        }
        let lost = try #require(run.check().first { $0.property == .lost && $0.token == MessageToken.text(2) })
        #expect(LifecycleEvidence(run).known(lost) == (closes ? nil : .ownExit))
        #expect(sim.harnessErrors == [])
      }
    }
  }

  /// A fault on one session is no cause in another one.
  @Test(arguments: [
    (1_001_959, "tmux failed send-keys"), (1_001_110, "refused stopped"),
    (1_004_866, "lost answer of kill that ran"),
  ]) func aFaultCountsOnlyForTheSessionThatItStruck(_ seed: UInt64, _ effect: String) throws {
    let sequence = try #require(sequences.first { $0.seed == seed })
    let evidence = try #require(sequence.outcome().evidence.first)
    for (id, session) in evidence.sessions {
      #expect(session.strikes.contains { $0.effect == effect } == (id == sequence.session), "\(id)")
    }
  }

  /// The random runs found this in seed 1002505, and it is #1260. sbd died between `pasting` and the paste, and the
  /// store then refused the `delivery_unknown` event, so neither the queue nor the log says that the message is gone.
  @Test func aFailureWithAnotherCauseMatchesNoRecord() throws {
    let plan = LifecyclePlan(
      sessions: 1, hosted: [1], pace: ClaudePace(seed: 1),
      steps: [
        LifecycleStep(action: .open, session: 1, token: 9),
        LifecycleStep(
          action: .send, session: 1, token: 1, fault: .crashAtCommand(1, ran: false), command: "paste-buffer",
          gap: 20_000),
        LifecycleStep(
          action: .advance(milliseconds: 0), session: 1, token: 8, fault: .refuseWrites(first: 2, count: 1), gap: 1000),
      ])
    let outcome = try LifecycleOutcome.of(plan)
    #expect(outcome.harnessErrors == [])
    #expect(!outcome.failures.isEmpty)
    #expect(outcome.failures.allSatisfy { $0.known == nil }, "\(outcome.report)")
  }
}

/// A change of the evidence that a recorded sequence leaves.
private struct OtherEvidence: Sendable, CustomTestStringConvertible {
  let testDescription: String
  /// The seed of the recorded sequence.
  let seed: UInt64
  let apply: @Sendable (inout LifecycleEvidence) -> Void

  var sequence: KnownSequence? { sequences.first { $0.seed == seed } }

  /// The record that the sequence's failure matches before and after the change.
  func known() throws -> (before: LifecycleKnownFailure?, after: LifecycleKnownFailure?) {
    let sequence = try #require(sequence)
    let outcome = try sequence.outcome()
    let i = try #require(outcome.violations.firstIndex { $0.session == sequence.session && $0.token == sequence.token })
    var evidence = outcome.evidence[i]
    let before = evidence.known(outcome.violations[i])
    apply(&evidence)
    return (before, evidence.known(outcome.violations[i]))
  }
}

private let otherBugs = [
  OtherEvidence(testDescription: "delivered without an Enter, then the live cap", seed: 1_000_113) {
    $0.eachLaunch { for i in $0.pastes.indices { $0.pastes[i].entered = nil } }
  },
  OtherEvidence(testDescription: "delivered without an Enter, then the user's stop", seed: 1_000_448) {
    $0.eachLaunch { for i in $0.pastes.indices { $0.pastes[i].entered = nil } }
  },
  OtherEvidence(testDescription: "a paste during the pause", seed: 1_000_388) {
    $0.each { $0.insert("paused", before: "pasting") }
  },
  OtherEvidence(testDescription: "a paste after a pause that nothing ended", seed: 2_001_393) {
    $0.each { $0.strikes = [] }
  },
  OtherEvidence(testDescription: "a paste during the pause that then failed", seed: 261) {
    $0.each { s in
      let i = s.log.lastIndex { $0.kind == "pasting" }!
      s.log.insert(s.event("paused", s.log[i].t, id: s.log[i].id - 1), at: i)
    }
  },
  OtherEvidence(testDescription: "a pause on this Mac 10 seconds after a restart", seed: 1_000_388) {
    $0.restarts = [$0.stopTime - 10_000]
  },
  OtherEvidence(testDescription: "a pause on a host just under 5 minutes after a restart", seed: 1_000_866) {
    $0.restarts = [$0.stopTime - 299_999]
  },
  OtherEvidence(testDescription: "an idle stop just under 900 seconds after a hook", seed: 1_000_362) { evidence in
    let t = evidence.stopTime - 899_999
    evidence.each { s in
      let stop = s.log.first { $0.kind == "stopped" }!.id
      s.log.insert(s.event("Notification", t, id: stop - 1), at: s.log.firstIndex { $0.t > t }!)
    }
  },
  OtherEvidence(testDescription: "a stop for a live cap that is not full", seed: 1_000_113) { $0.liveCap = 4 },
  OtherEvidence(testDescription: "a paste into a box that sbd did not find empty", seed: 1_000_448) {
    $0.eachLaunch { for i in $0.pastes.indices { $0.pastes[i].readEmpty = false } }
  },
  OtherEvidence(testDescription: "a paste during a turn", seed: 1_000_448) {
    $0.each { $0.insert("UserPromptSubmit", at: $0.decided, before: "pasting") }
  },
  OtherEvidence(testDescription: "a paste during a turn whose end sbd forgot at a restart", seed: 1_000_448) {
    $0.each { s in
      s.insert("UserPromptSubmit", at: s.decided - 3, before: "pasting")
      s.strikes.append(SimStrike(t: s.decided - 2, effect: "refused Stop"))
    }
    $0.restarts = $0.sessions.values.map { $0.decided - 1 }
  },
  OtherEvidence(testDescription: "a paste during a turn whose end waits in a host's spool", seed: 1_000_448) {
    $0.each { s in
      s.isHosted = true
      s.insert("UserPromptSubmit", at: s.decided - 2, before: "pasting")
      s.strikes.append(SimStrike(t: s.decided - 1, effect: "refused Stop"))
    }
  },
  OtherEvidence(testDescription: "a paste before claude's start", seed: 1_000_448) { $0.remove("SessionStart") },
  OtherEvidence(testDescription: "a paste just under 1.5 seconds after claude's start", seed: 1_000_448) {
    $0.each { s in s.move("SessionStart", to: s.decided - 1499) }
  },
  OtherEvidence(testDescription: "a paste after claude's end", seed: 1_000_448) {
    $0.each { $0.insert("SessionEnd", at: $0.decided, before: "pasting") }
  },
  OtherEvidence(testDescription: "a paste just under 10 seconds after another", seed: 1_000_448) {
    $0.each { $0.addPaste(decided: 9999, recorded: 9000) }
  },
  OtherEvidence(testDescription: "two pastes that sbd decided on at once", seed: 1_000_448) {
    $0.each { $0.addPaste(decided: 0, recorded: -1) }
  },
  OtherEvidence(testDescription: "a paste just under 10 seconds after one of the sbd before", seed: 1_000_448) {
    $0.each { $0.addPaste(decided: 10_000, recorded: 9999) }
    $0.restarts = $0.sessions.values.map { $0.decided - 5000 }
  },
  OtherEvidence(testDescription: "a paste just under 10 seconds after the launch's prompt", seed: 1_000_448) {
    $0.set("started", "prompt", "Do another thing")
    $0.each { s in
      let start = s.log.first { $0.kind == "SessionStart" }!.t
      s.history.launches[0].pastes[0].decided = start + 9999
    }
  },
  OtherEvidence(testDescription: "a launch during the pause", seed: 1_001_334) {
    $0.each { $0.insert("paused", before: "started") }
  },
  OtherEvidence(testDescription: "a launch with a message ahead of a queued one", seed: 1_001_334) {
    $0.each { $0.insert("sent", ["delivery": "queued"], before: "started") }
  },
  OtherEvidence(testDescription: "a pause's stop without a pause", seed: 1_000_388) { $0.remove("paused") },
  OtherEvidence(testDescription: "a pause's stop during a turn on a host", seed: 1_001_204) {
    $0.each { $0.insert("UserPromptSubmit", before: "stopped") }
  },
  OtherEvidence(testDescription: "an idle stop during the pause", seed: 1_000_362) {
    $0.each { $0.insert("paused", before: "stopped") }
  },
  OtherEvidence(testDescription: "an idle stop of a claude with a queued message", seed: 1_000_362) { evidence in
    let t = evidence.stopTime - 900_000
    evidence.each { $0.insert("sent", ["delivery": "queued"], at: t, before: "stopped") }
  },
  OtherEvidence(testDescription: "a stop for the live cap of a claude with a queued message", seed: 1_000_113) {
    $0.each { $0.insert("sent", ["delivery": "queued"], before: "stopped") }
  },
  OtherEvidence(testDescription: "a stop for the live cap of a claude with a message queued again", seed: 1_000_113) {
    $0.each { $0.insert("requeued", ["sent": 0], before: "stopped") }
  },
  OtherEvidence(testDescription: "a stop for the live cap 10 seconds after a turn", seed: 1_000_113) {
    $0.each { s in
      let t = s.history.launches.compactMap(\.stoppedAt).last ?? 0
      s.insert("Stop", at: t - 10_000, before: "stopped")
    }
  },
  OtherEvidence(testDescription: "a stop for the live cap 10 seconds after a restart", seed: 1_000_113) {
    $0.restarts = $0.sessions["s3"]!.history.launches.compactMap(\.stoppedAt).map { $0 - 10_000 }
  },
  OtherEvidence(testDescription: "a lost answer of a command after the one that started claude", seed: 1489) {
    $0.each { for i in $0.strikes.indices { $0.strikes[i].t += 1 } }
  },
  OtherEvidence(testDescription: "a SessionEnd that no earlier claude ran within 5 ms", seed: 1_001_976) {
    $0.each { for i in $0.history.hooks.indices { $0.history.hooks[i].t += 6 } }
  },
  OtherEvidence(testDescription: "a pause on a host after a restart that forgot claude's start", seed: 1_001_204) {
    $0.restartAfterStart(in: "s2", foldedBefore: true)
  },
]

private let otherTraces = [
  // Seed 1573: sbd measures the host's clock again at each connection.
  OtherEvidence(testDescription: "a late SessionEnd whose time is 5 ms off", seed: 1_001_976) {
    $0.each { for i in $0.history.hooks.indices { $0.history.hooks[i].t += 5 } }
  },
  // Seed 2002663: sbd reads the SessionStart from the host's spool after the restart.
  OtherEvidence(testDescription: "a pause on a host after a restart that then learned of the start", seed: 1_001_204) {
    $0.restartAfterStart(in: "s2", foldedBefore: false)
  },
  // Seed 1495: the host's `Stop` stays in its spool, and then the store refuses sbd's own `idle`.
  OtherEvidence(testDescription: "a turn on a host whose `idle` the store refused", seed: 1_000_448) {
    $0.each { s in
      s.isHosted = true
      s.insert("UserPromptSubmit", at: s.decided - 3, before: "pasting")
      s.strikes += [
        SimStrike(t: s.decided - 2, effect: "refused Stop"), SimStrike(t: s.decided - 1, effect: "refused idle"),
      ]
    }
  },
  // Seed 180: a silent host holds a paste that sbd had decided on.
  OtherEvidence(testDescription: "a paste that ran late before one 10 seconds later", seed: 1_000_448) {
    $0.each { $0.addPaste(decided: 10_000, recorded: 6100) }
  },
  OtherEvidence(testDescription: "a turn whose `Stop` the store refused", seed: 1_000_448) {
    $0.each { s in
      s.insert("UserPromptSubmit", at: s.decided - 2, before: "pasting")
      s.strikes.append(SimStrike(t: s.decided - 1, effect: "refused Stop"))
    }
  },
  OtherEvidence(testDescription: "a turn that ended without a `Stop`", seed: 1_000_448) {
    $0.each { s in
      s.insert("UserPromptSubmit", at: s.decided, before: "pasting")
      s.insert("Notification", ["notification_type": "idle_prompt"], at: s.decided, before: "pasting")
    }
  },
  OtherEvidence(testDescription: "a paste whose `UserPromptSubmit` the store refused", seed: 1_000_448) {
    $0.each { s in
      s.addPaste(decided: 9000, recorded: 8000)
      s.strikes.append(SimStrike(t: s.decided - 7000, effect: "refused UserPromptSubmit"))
    }
  },
  OtherEvidence(testDescription: "a failed paste whose `requeued` the store refused", seed: 1_000_448) {
    $0.each { s in
      s.addPaste(decided: 9000, recorded: 8000)
      s.strikes.append(SimStrike(t: s.decided - 7000, effect: "refused requeued"))
    }
  },
  OtherEvidence(testDescription: "a start that the store refused", seed: 1_000_448) {
    $0.each { s in
      s.log.removeAll { $0.kind == "SessionStart" }
      s.strikes.append(SimStrike(t: s.decided - 1500, effect: "refused SessionStart"))
    }
  },
  OtherEvidence(testDescription: "a claude that sbd found running after its end", seed: 1_000_448) {
    $0.each { s in
      s.insert("SessionEnd", at: s.decided, before: "pasting")
      s.insert("running", at: s.decided, before: "pasting")
    }
  },
  OtherEvidence(testDescription: "a pause that the store refused", seed: 1_000_388) {
    $0.remove("paused")
    $0.each { $0.strikes.append(SimStrike(t: $0.decided, effect: "refused paused")) }
  },
  OtherEvidence(testDescription: "a pause that sbd died in", seed: 1_000_388) {
    $0.remove("paused")
    $0.each { $0.strikes.append(SimStrike(t: $0.decided, effect: "crash at the write of paused")) }
  },
  OtherEvidence(testDescription: "a pause that sbd died in before it told tmux", seed: 1_000_388) {
    $0.remove("paused")
    $0.each { $0.strikes.append(SimStrike(t: $0.decided, effect: "crash before set-option")) }
  },
  OtherEvidence(testDescription: "a queued message that claude got before the stop", seed: 1_000_113) {
    $0.each {
      $0.insert("requeued", ["sent": 0], before: "stopped")
      $0.insert("pasting", ["sent": 0], before: "stopped")
    }
  },
]

private typealias Change = (name: String, apply: (inout LifecycleEvidence) -> Void)

/// What takes a part of the record's evidence away. Each one leaves the violation as it is.
private func evidenceChanges(for sequence: KnownSequence) -> [Change] {
  let noFault: Change = ("no fault", { $0.each { $0.strikes = [] } })
  let laterFault: Change = (
    "a fault two seconds later", { $0.each { for i in $0.strikes.indices { $0.strikes[i].t += 2000 } } }
  )
  let noRestart: Change = ("no restart", { $0.restarts = [] })
  let noQueue: Change = ("an empty queue", { $0.each { $0.queued = [] } })
  let noSubmit: Change = ("claude submitted nothing", { $0.eachLaunch { $0.submits = [] } })
  let notHeld: Change = ("claude never had the message", { $0.eachLaunch { ($0.prompt, $0.pastes) = ([], []) } })
  let otherReason: Change = (
    "a stop for another reason", { $0.set("stopped", "reason", "claude never started") }
  )
  let currentHook: Change = (
    "a hook of the claude that runs",
    { $0.each { s in for i in s.history.hooks.indices { s.history.hooks[i].launch = s.history.launches.count } } }
  )
  let onThisMac: Change = ("a session of this Mac", { $0.each { $0.isHosted = false } })
  let hookTaken: Change = (
    "sbd took the hook",
    {
      $0.each { s in
        s.strikes.removeAll { $0.effect.hasPrefix("refused ") }
        for i in s.history.hooks.indices { s.history.hooks[i].isLost = false }
      }
    }
  )
  let refusedLaunch: Change = (
    "the store refused the launch",
    { $0.each { $0.strikes = $0.strikes.map { SimStrike(t: $0.t, effect: "refused started") } + $0.strikes } }
  )
  let recordedLaunch: Change = (
    "a recorded launch",
    { $0.each { s in s.history.launches.map(\.began).forEach { t in s.log.insert(s.event("started", t), at: 0) } } }
  )
  let heldBriefly: Change = (
    "claude held the message for 10 seconds",
    {
      $0.each { s in
        for i in s.history.launches.indices {
          let launch = s.history.launches[i]
          let start = s.log.first { $0.kind == "SessionStart" && $0.t >= launch.began }?.t ?? launch.began
          s.history.launches[i].stoppedAt = (launch.pastes.last?.t ?? start) + 10_000
        }
      }
    }
  )
  switch sequence.known {
  case .lostStart:
    return [
      hookTaken, noQueue, ("sbd has the start", { $0.each { $0.hasStart = true } }),
      ("another screen", { $0.each { $0.screen = .trust } }),
      ("its SessionStart", { $0.each { $0.add("SessionStart") } }),
      ("a later paste", { $0.each { $0.add("pasting") } }),
    ]
  case .lostStartAfterPaste:
    return [
      hookTaken, ("no paste", { $0.remove("pasting") }), ("a later message", { $0.each { $0.add("sent") } }),
      ("a claude that ended early", { $0.eachLaunch { $0.reported = false } }),
    ]
  case .localPause:
    return [
      notHeld, otherReason, ("a session of a host", { $0.each { $0.isHosted = true } }),
      ("claude ended before its start", { $0.eachLaunch { $0.reported = false } }),
    ]
  case .hostPauseBehindAnother:
    return [notHeld, otherReason, noSubmit, ("sbd never saw the paste", { $0.remove("delivered") })]
  case .hostPauseBehindFailedPaste:
    return [notHeld, otherReason, noFault, laterFault, ("no failed paste", { $0.remove("requeued") })]
  case .hostPauseAfterRestart:
    return [
      notHeld, otherReason, noRestart,
      (
        "a hook just before the stop",
        { $0.each { $0.insert("Stop", before: "stopped") } }
      ),
    ]
  case .leftInBox:
    return [
      noFault, laterFault, noQueue, ("other text", { $0.each { $0.box = "typed by the user" } }),
      ("no paste", { $0.eachLaunch { $0.pastes = [] } }),
    ]
  case .enteredByUser:
    return [
      noFault, laterFault, ("not queued again", { $0.remove("requeued") }),
      (
        "sbd's own Enter",
        { $0.eachLaunch { for i in $0.pastes.indices { $0.pastes[i].entered?.byUser = false } } }
      ),
    ]
  case .heldReadPrompt:
    return [
      noSubmit, otherReason, ("a message that sbd didn't hold", { $0.set("sent", "held", false) }),
      ("a hook of that claude", { $0.each { $0.insert("UserPromptSubmit", before: "stopped") } }),
    ]
  case .trustReadPrompt:
    return [
      noSubmit, ("claude left the dialog", { $0.set("trust_closed", "left", true) }),
      ("its SessionStart", { $0.each { $0.insert("SessionStart", before: "trust_closed") } }),
    ]
  case .unrecordedLaunch:
    return [
      noFault, laterFault, refusedLaunch, recordedLaunch,
      ("no claude started", { $0.eachLaunch { $0.reported = false } }),
    ]
  case .refusedLaunch:
    return [
      noFault, laterFault, noRestart, hookTaken, recordedLaunch,
      (
        "sbd died too", { $0.each { $0.strikes += $0.strikes.map { SimStrike(t: $0.t, effect: "crash before kill") } } }
      ),
    ]
  case .unrecordedLaunchPaste:
    return [
      noFault, laterFault, refusedLaunch, onThisMac,
      ("a paste that sbd settled", { $0.each { $0.add("requeued", sequence.token) } }),
    ]
  case .resumeBeforeStart:
    return [
      noFault, laterFault, ("not a resume", { $0.set("sent", "delivery", "queued") }),
      ("no pause ended", { $0.remove("unpaused") }),
    ]
  case .userStop: return [notHeld, otherReason, ("no record of the stop", { $0.remove("stopped") })]
  case .ownExit: return [notHeld, ("sbd stopped it", { $0.eachLaunch { $0.stoppedAt = $0.ended } })]
  case .idleStop, .capStop: return [notHeld, otherReason, heldBriefly]
  case .unrecordedStop: return [notHeld, noFault, laterFault]
  case .lateEnd: return [currentHook, onThisMac]
  case .lateHookBeforePause: return [currentHook, onThisMac, otherReason]
  case .lateStart: return [currentHook, onThisMac, ("no paste", { $0.remove("pasting") })]
  case .waitSaveRefused, .waitSaveCrash:
    return [
      noFault, noRestart, laterFault,
      (
        "a fault just before the restart",
        { e in
          let restarts = e.restarts
          e.each { s in
            for i in s.strikes.indices {
              s.strikes[i].t = (restarts.first { $0 > s.strikes[i].t } ?? s.strikes[i].t) - 1
            }
          }
        }
      ),
      (
        "not a wait's message",
        {
          $0.remove("wait")
          $0.remove("wait-resolved")
        }
      ),
      ("a repeat that a pause records", { $0.set("sent", "resends", 1) }),
    ]
  case .pauseAtLeftTrustDialog:
    return [
      notHeld, otherReason, ("no card", { $0.remove("trust_dialog") }),
      ("another screen", { $0.eachLaunch { $0.endScreen = .trust } }),
      ("sbd read no dialog", { $0.eachLaunch { $0.trustRead = false } }),
      ("sbd saw no way past it", { $0.set("trust_closed", "left", false) }),
    ]
  case .lostStartAnswer: return [noFault, laterFault, onThisMac, recordedLaunch, notHeld]
  case .trustAgain:
    return [
      notHeld, ("another screen", { $0.eachLaunch { $0.endScreen = .box } }),
      ("sbd read no dialog", { $0.eachLaunch { $0.trustRead = false } }),
      ("sbd saw no way past it", { $0.set("trust_closed", "left", false) }),
    ]
  }
}

extension LifecycleEvidence {
  fileprivate mutating func each(_ change: (inout SessionState) -> Void) {
    for id in sessions.keys { change(&sessions[id]!) }
  }

  fileprivate mutating func eachLaunch(_ change: (inout SimHistory.Launch) -> Void) {
    each { s in for i in s.history.launches.indices { change(&s.history.launches[i]) } }
  }

  fileprivate mutating func set(_ kind: String, _ key: String, _ value: JSON) {
    each { s in
      for i in s.log.indices where s.log[i].kind == kind {
        guard case .object(var data) = s.log[i].data else { continue }
        data[key] = value
        s.log[i].data = .object(data)
      }
    }
  }

  /// Puts a restart right after claude's start, before or after sbd recorded that start.
  fileprivate mutating func restartAfterStart(in session: String, foldedBefore: Bool) {
    let start = sessions[session]!.log.last { $0.kind == "SessionStart" }!
    restarts = [start.t + 1]
    newestEvents = [start.t + 1: foldedBefore ? start.id : start.id - 1]
  }

  /// When sbd recorded the last stop.
  fileprivate var stopTime: Int64 {
    sessions.values.flatMap(\.log).filter { $0.kind == "stopped" }.map(\.t).max() ?? 0
  }

  fileprivate mutating func remove(_ kind: String) { each { $0.log.removeAll { $0.kind == kind } } }
}

extension LifecycleEvidence.SessionState {
  fileprivate func event(_ kind: String, _ t: Int64, id: Int64 = 0, _ data: JSON = [:]) -> Event {
    Event(id: id, session: "", t: t, kind: kind, data: data)
  }

  /// When sbd decided on the last paste.
  fileprivate var decided: Int64 { history.launches.flatMap(\.pastes).last?.decided ?? 0 }

  /// Adds an event after all others.
  fileprivate mutating func add(_ kind: String, _ text: String = "") {
    log.append(Event(id: .max, session: "", t: .max - 1, kind: kind, data: ["text": .string(text)]))
  }

  /// Adds an event right before each one of another kind, and at its time when `t` is nil.
  fileprivate mutating func insert(_ kind: String, _ data: JSON = [:], at t: Int64? = nil, before next: String) {
    log = log.flatMap { $0.kind == next ? [event(kind, t ?? $0.t, id: $0.id - 1, data), $0] : [$0] }
  }

  fileprivate mutating func move(_ kind: String, to t: Int64) {
    for i in log.indices where log[i].kind == kind { log[i].t = t }
  }

  /// Adds the paste of another message before the only one. The numbers are milliseconds before sbd decided on that one.
  fileprivate mutating func addPaste(decided before: Int64, recorded: Int64) {
    let (text, t) = ("Do another thing", decided - recorded)
    insert("pasting", ["text": .string(text)], at: t, before: "pasting")
    let paste = SimHistory.Paste(t: t + 1, text: text, decided: decided - before, readEmpty: true)
    history.launches[history.launches.count - 1].pastes.insert(paste, at: 0)
  }
}

private let sequences: [KnownSequence] = [
  KnownSequence(
    .lostStart, seed: 1_000_355, session: 3, token: 38, cause: .step(5),
    plan: LifecyclePlan(
      sessions: 3,
      pace: ClaudePace(
        seed: 4_583_056_370_867_949_900, startMs: 3270, submitMs: 378, turnMs: 13325, reliability: 0.9137205353679579,
        hookMs: 50),
      steps: [
        LifecycleStep(action: .resume(message: true), session: 3, token: 1),
        LifecycleStep(action: .pause(message: false), session: 3, token: 2),
        LifecycleStep(action: .waitUntil(seconds: 1), session: 3, token: 38),
        LifecycleStep(action: .resume(message: false), session: 3, token: 41),
        LifecycleStep(action: .show(.box), session: 2, token: 42, gap: 3152),
        LifecycleStep(action: .restart, session: 3, token: 43),
      ])),
  KnownSequence(
    .lostStart, seed: 1_000_084, session: 1, token: 3, cause: .fault(5),
    plan: LifecyclePlan(
      sessions: 1, hosted: [1],
      pace: ClaudePace(
        seed: 7_019_186_004_779_757_275, startMs: 693, submitMs: 144, turnMs: 142203, reliability: 0.8930718333934193,
        hookMs: 13603),
      steps: [
        LifecycleStep(action: .send, session: 1, token: 2, gap: 917),
        LifecycleStep(action: .waitUntil(seconds: 1), session: 1, token: 3, gap: 5710),
        LifecycleStep(action: .stop, session: 1, token: 4, gap: 2056),
        LifecycleStep(action: .show(.box), session: 1, token: 8, gap: 6317),
        LifecycleStep(action: .typeDraft, session: 1, token: 11, gap: 1832),
        LifecycleStep(action: .open, session: 1, token: 12, fault: .refuseWrites(first: 3, count: 1), gap: 2016),
      ])),
  KnownSequence(
    .lostStart, seed: 1_002_870, session: 1, token: 42, cause: .fault(2),
    plan: LifecyclePlan(
      sessions: 2, liveCap: 1,
      pace: ClaudePace(
        seed: 15_466_513_615_991_261_983, startMs: 28219, submitMs: 339, turnMs: 225794,
        reliability: 0.9975711800903266, hookMs: 1105),
      steps: [
        LifecycleStep(action: .waitUntil(seconds: 1), session: 1, token: 18),
        LifecycleStep(action: .pressEnter, session: 2, token: 19, gap: 79702),
        LifecycleStep(
          action: .show(.box), session: 1, token: 20, fault: .crashAtCommand(1, ran: false), command: "display-message",
          gap: 151287),
        LifecycleStep(action: .waitUntil(seconds: 1), session: 2, token: 29),
        LifecycleStep(action: .deliverHooks(newestFirst: true), session: 2, token: 35, gap: 59639),
        LifecycleStep(action: .waitUntil(seconds: 4), session: 1, token: 42, gap: 55366),
      ])),
  KnownSequence(
    .lostStartAfterPaste, seed: 1_000_391, session: 1, token: 39, cause: .fault(6),
    plan: LifecyclePlan(
      sessions: 2, liveCap: 1,
      pace: ClaudePace(
        seed: 10_766_637_179_069_713_998, startMs: 623, submitMs: 74, turnMs: 35445, reliability: 0.8990183061726484,
        hookMs: 3371),
      steps: [
        LifecycleStep(action: .send, session: 1, token: 1),
        LifecycleStep(action: .stop, session: 1, token: 16),
        LifecycleStep(action: .send, session: 1, token: 17),
        LifecycleStep(action: .send, session: 2, token: 26, gap: 135496),
        LifecycleStep(action: .send, session: 1, token: 32),
        LifecycleStep(action: .send, session: 1, token: 39, gap: 1836),
        LifecycleStep(action: .reportStart, session: 1, token: 40, fault: .refuseWrites(first: 1, count: 1), gap: 1840),
        LifecycleStep(action: .restart, session: 1, token: 41),
        LifecycleStep(action: .stop, session: 1, token: 50),
      ])),
  KnownSequence(
    .localPause, seed: 1_000_388, session: 1, token: 46, cause: .step(10),
    plan: LifecyclePlan(
      sessions: 1,
      pace: ClaudePace(
        seed: 9_843_159_589_391_391_317, startMs: 934, submitMs: 857, turnMs: 36539, reliability: 0.8692324078383058,
        hookMs: 22590),
      steps: [
        LifecycleStep(action: .open, session: 1, token: 28),
        LifecycleStep(action: .resume(message: true), session: 1, token: 32, gap: 1177),
        LifecycleStep(action: .open, session: 1, token: 33, gap: 389),
        LifecycleStep(action: .send, session: 1, token: 34, gap: 26038),
        LifecycleStep(action: .undone, session: 1, token: 35, gap: 3933),
        LifecycleStep(action: .resume(message: false), session: 1, token: 36, gap: 723),
        LifecycleStep(action: .deliverHooks(newestFirst: false), session: 1, token: 37, gap: 4360),
        LifecycleStep(action: .done, session: 1, token: 44, gap: 10392),
        LifecycleStep(action: .undone, session: 1, token: 45, gap: 17241),
        LifecycleStep(action: .send, session: 1, token: 46, gap: 961),
        LifecycleStep(action: .pause(message: false), session: 1, token: 47),
      ])),
  KnownSequence(
    .localPause, seed: 1_000_100, session: 1, token: 10, cause: .step(2),
    plan: LifecyclePlan(
      sessions: 2,
      pace: ClaudePace(
        seed: 7_093_183_757_853_685_133, startMs: 26239, submitMs: 826, turnMs: 267149, reliability: 0.924906523491496,
        hookMs: 6877),
      steps: [
        LifecycleStep(action: .send, session: 1, token: 10),
        LifecycleStep(action: .pause(message: true), session: 2, token: 11, gap: 14382),
        LifecycleStep(action: .pause(message: false), session: 1, token: 12),
      ])),
  KnownSequence(
    .localPause, seed: 1_000_443, session: 1, token: 7, cause: .fault(1),
    plan: LifecyclePlan(
      sessions: 1,
      pace: ClaudePace(seed: 8_377_675_034_735_649_648),
      steps: [
        LifecycleStep(action: .show(.trust), session: 1, token: 6, gap: 100),
        LifecycleStep(
          action: .resume(message: true), session: 1, token: 7, fault: .crashAtCommand(1, ran: false),
          command: "capture-pane", gap: 914),
        LifecycleStep(action: .pause(message: false), session: 1, token: 25, gap: 1066),
        LifecycleStep(action: .show(.blank), session: 1, token: 26),
      ])),
  KnownSequence(
    .hostPauseBehindAnother, seed: 1_001_204, session: 2, token: 17, cause: .step(4),
    plan: LifecyclePlan(
      sessions: 2, hosted: [2],
      pace: ClaudePace(
        seed: 9_464_276_417_173_238_791, startMs: 1678, submitMs: 845, turnMs: 24582, reliability: 0.8597198313407248,
        hookMs: 239),
      steps: [
        LifecycleStep(action: .pause(message: true), session: 2, token: 4),
        LifecycleStep(action: .resume(message: false), session: 2, token: 13),
        LifecycleStep(action: .waitUntil(seconds: 1), session: 2, token: 17),
        LifecycleStep(action: .done, session: 1, token: 19, gap: 21292),
        LifecycleStep(action: .pause(message: false), session: 2, token: 20),
      ])),
  KnownSequence(
    .hostPauseAfterRestart, seed: 1_000_866, session: 3, token: 22, cause: .fault(2),
    plan: LifecyclePlan(
      sessions: 3, hosted: [3],
      pace: ClaudePace(
        seed: 10_015_043_542_130_152_541, startMs: 1594, submitMs: 297, turnMs: 206788, reliability: 0.879759387947841,
        hookMs: 8135),
      steps: [
        LifecycleStep(action: .waitUntil(seconds: 1), session: 3, token: 22),
        LifecycleStep(action: .resume(message: false), session: 3, token: 24, gap: 6655),
        LifecycleStep(
          action: .pause(message: false), session: 3, token: 35, fault: .crashAtCommand(3, ran: false), gap: 665),
        LifecycleStep(action: .clearBox, session: 2, token: 48, gap: 330665),
      ])),
  KnownSequence(
    .leftInBox, seed: 1_001_959, session: 2, token: 7, cause: .fault(2),
    plan: LifecyclePlan(
      sessions: 2,
      pace: ClaudePace(seed: 15_750_061_906_958_692_979),
      steps: [
        LifecycleStep(action: .waitUntil(seconds: 1), session: 2, token: 7),
        LifecycleStep(action: .pause(message: false), session: 2, token: 23),
        LifecycleStep(
          action: .deliverHooks(newestFirst: true), session: 1, token: 35, fault: .failTmux(1), command: "send-keys",
          gap: 1345),
        LifecycleStep(action: .resume(message: false), session: 2, token: 40),
        LifecycleStep(action: .tick, session: 2, token: 42, gap: 2429),
      ])),
  KnownSequence(
    .leftInBox, seed: 1_001_782, session: 1, token: 29, cause: .fault(3),
    plan: LifecyclePlan(
      sessions: 2,
      pace: ClaudePace(seed: 12_542_268_439_451_933_346),
      steps: [
        LifecycleStep(action: .pause(message: true), session: 1, token: 27),
        LifecycleStep(action: .send, session: 1, token: 29),
        LifecycleStep(action: .pause(message: false), session: 1, token: 30),
        LifecycleStep(
          action: .deliverHooks(newestFirst: false), session: 2, token: 38, fault: .crashAtCommand(1, ran: false),
          command: "send-keys"),
        LifecycleStep(action: .resume(message: false), session: 1, token: 42, gap: 2084),
      ])),
  KnownSequence(
    .leftInBox, seed: 1_000_111, session: 1, token: 48, cause: .fault(0),
    plan: LifecyclePlan(
      sessions: 3, liveCap: 1,
      pace: ClaudePace(seed: 14_284_386_319_938_828_781),
      steps: [
        LifecycleStep(action: .open, session: 3, token: 31, fault: .failTmux(1), command: "send-keys"),
        LifecycleStep(action: .resume(message: true), session: 2, token: 44),
        LifecycleStep(action: .open, session: 2, token: 47),
        LifecycleStep(action: .resume(message: true), session: 1, token: 48, gap: 3623),
      ])),
  KnownSequence(
    .enteredByUser, seed: 1_006_262, session: 1, token: 49, cause: .fault(1),
    plan: LifecyclePlan(
      sessions: 1,
      pace: ClaudePace(seed: 13_240_655_881_906_364_985),
      steps: [
        LifecycleStep(action: .resume(message: true), session: 1, token: 44, gap: 2602),
        LifecycleStep(action: .send, session: 1, token: 49, fault: .failTmux(1), command: "send-keys"),
        LifecycleStep(action: .pressEnter, session: 1, token: 50),
      ])),
  KnownSequence(
    .enteredByUser, seed: 1_003_721, session: 1, token: 16, cause: .fault(0),
    plan: LifecyclePlan(
      sessions: 2,
      pace: ClaudePace(seed: 17_804_068_505_013_087_225),
      steps: [
        LifecycleStep(action: .undone, session: 1, token: 6, fault: .failTmux(1), command: "send-keys"),
        LifecycleStep(action: .open, session: 1, token: 10),
        LifecycleStep(action: .send, session: 1, token: 16),
        LifecycleStep(action: .restart, session: 2, token: 18, gap: 728),
        LifecycleStep(action: .pressEnter, session: 1, token: 19),
      ])),
  KnownSequence(
    .enteredByUser, seed: 1_000_788, session: 2, token: 29, cause: .fault(1),
    plan: LifecyclePlan(
      sessions: 3, hosted: [2],
      pace: ClaudePace(
        seed: 14_538_220_610_065_397_127, startMs: 855, submitMs: 141, turnMs: 928, reliability: 0.9246252163398174,
        hookMs: 15320),
      steps: [
        LifecycleStep(action: .send, session: 2, token: 1, gap: 56964),
        LifecycleStep(
          action: .undone, session: 3, token: 2, fault: .loseAnswer(1, ran: false, .drop), command: "send-keys",
          gap: 195444),
        LifecycleStep(action: .send, session: 3, token: 3, gap: 200093),
        LifecycleStep(action: .pause(message: true), session: 3, token: 6, gap: 51731),
        LifecycleStep(action: .done, session: 3, token: 7, gap: 280755),
        LifecycleStep(action: .deliverHooks(newestFirst: false), session: 1, token: 11, gap: 143272),
        LifecycleStep(action: .restart, session: 3, token: 27),
        LifecycleStep(action: .send, session: 2, token: 29),
        LifecycleStep(action: .pause(message: true), session: 3, token: 30, gap: 7968),
        LifecycleStep(action: .done, session: 2, token: 34, gap: 13683),
        LifecycleStep(action: .pressEnter, session: 2, token: 36),
      ])),
  KnownSequence(
    .heldReadPrompt, seed: 1_004_479, session: 2, token: 6, cause: .fault(1),
    plan: LifecyclePlan(
      sessions: 2,
      pace: ClaudePace(
        seed: 15_531_157_829_180_055_488, startMs: 7200, submitMs: 54, turnMs: 3505, reliability: 0.9577170174032359,
        hookMs: 82),
      steps: [
        LifecycleStep(action: .resume(message: true), session: 2, token: 6),
        LifecycleStep(
          action: .advance(milliseconds: 120479), session: 2, token: 8, fault: .crashAtCommand(1, ran: false),
          command: "display-message"),
        LifecycleStep(action: .pause(message: false), session: 2, token: 12),
      ])),
  KnownSequence(
    .trustReadPrompt, seed: 1_006_906, session: 1, token: 4, cause: .fault(3),
    plan: LifecyclePlan(
      sessions: 1,
      pace: ClaudePace(
        seed: 15_904_834_231_793_632_372, startMs: 6047, submitMs: 620, turnMs: 1147, reliability: 0.8611721287007437,
        hookMs: 233),
      steps: [
        LifecycleStep(action: .show(.trust), session: 1, token: 2),
        LifecycleStep(action: .send, session: 1, token: 4, gap: 698),
        LifecycleStep(action: .deliverHooks(newestFirst: false), session: 1, token: 5, gap: 521),
        LifecycleStep(action: .show(.box), session: 1, token: 7, fault: .crashAtCommand(1, ran: false), gap: 993),
        LifecycleStep(action: .stop, session: 1, token: 9),
        LifecycleStep(action: .send, session: 1, token: 25),
      ])),
  KnownSequence(
    .trustReadPrompt, seed: 1_009_597, session: 1, token: 12, cause: .fault(2),
    plan: LifecyclePlan(
      sessions: 1, hosted: [1],
      pace: ClaudePace(seed: 17_056_623_089_906_866_700),
      steps: [
        LifecycleStep(action: .show(.trust), session: 1, token: 6),
        LifecycleStep(action: .resume(message: true), session: 1, token: 12, gap: 42018),
        LifecycleStep(action: .show(.box), session: 1, token: 13, fault: .refuseWrites(first: 1, count: 1), gap: 1300),
        LifecycleStep(action: .stop, session: 1, token: 19, gap: 18),
        LifecycleStep(action: .resume(message: true), session: 1, token: 20),
      ])),
  KnownSequence(
    .unrecordedLaunch, seed: 1_000_339, session: 1, token: 50, cause: .fault(3),
    plan: LifecyclePlan(
      sessions: 2,
      pace: ClaudePace(seed: 14_067_157_671_816_505_493),
      steps: [
        LifecycleStep(action: .waitUntil(seconds: 1), session: 1, token: 33),
        LifecycleStep(action: .resume(message: false), session: 2, token: 34, gap: 639914),
        LifecycleStep(action: .advance(milliseconds: 0), session: 2, token: 37, gap: 438968),
        LifecycleStep(action: .open, session: 1, token: 47, fault: .crashAtWrite(1)),
        LifecycleStep(action: .waitUntil(seconds: 1), session: 1, token: 50),
      ])),
  KnownSequence(
    .unrecordedLaunch, seed: 1_001_797, session: 1, token: 40, cause: .fault(0),
    plan: LifecyclePlan(
      sessions: 3, hosted: [1, 3], liveCap: 1,
      pace: ClaudePace(seed: 3_956_480_131_573_409_007),
      steps: [
        LifecycleStep(
          action: .show(.box), session: 2, token: 5, fault: .crashAtCommand(1, ran: true), command: "new-session"),
        LifecycleStep(action: .send, session: 3, token: 7),
        LifecycleStep(action: .resume(message: false), session: 1, token: 9, gap: 522),
        LifecycleStep(action: .resume(message: true), session: 1, token: 40),
      ])),
  KnownSequence(
    .unrecordedLaunch, seed: 1_001_146, session: 1, token: 46, cause: .fault(0),
    plan: LifecyclePlan(
      sessions: 2, liveCap: 1,
      pace: ClaudePace(seed: 4_079_698_326_248_596_498),
      steps: [
        LifecycleStep(action: .send, session: 2, token: 15, fault: .crashAtWrite(3)),
        LifecycleStep(action: .resume(message: true), session: 1, token: 46),
      ])),
  KnownSequence(
    .unrecordedLaunchPaste, seed: 1_008_975, session: 1, token: 14, cause: .fault(0),
    plan: LifecyclePlan(
      sessions: 1, hosted: [1],
      pace: ClaudePace(seed: 2_968_748_829_677_308_819),
      steps: [
        LifecycleStep(
          action: .restart, session: 1, token: 2, fault: .crashAtCommand(1, ran: true), command: "paste-buffer"),
        LifecycleStep(action: .resume(message: false), session: 1, token: 4, gap: 425),
        LifecycleStep(action: .resume(message: true), session: 1, token: 7, fault: .crashAtWrite(1)),
        LifecycleStep(action: .waitUntil(seconds: 1), session: 1, token: 14),
        LifecycleStep(action: .advance(milliseconds: 3357), session: 1, token: 15),
      ])),
  KnownSequence(
    .resumeBeforeStart, seed: 1_002_699, session: 1, token: 4, cause: .fault(1),
    plan: LifecyclePlan(
      sessions: 1,
      pace: ClaudePace(seed: 12_572_792_735_115_419_490),
      steps: [
        LifecycleStep(action: .pause(message: true), session: 1, token: 4),
        LifecycleStep(action: .resume(message: false), session: 1, token: 7, fault: .crashAtCommand(3, ran: false)),
      ])),
  KnownSequence(
    .userStop, seed: 1_000_448, session: 1, token: 48, cause: .step(2),
    plan: LifecyclePlan(
      sessions: 1,
      pace: ClaudePace(seed: 13_289_960_692_849_996_523),
      steps: [
        LifecycleStep(action: .open, session: 1, token: 47),
        LifecycleStep(action: .send, session: 1, token: 48, gap: 1846),
        LifecycleStep(action: .stop, session: 1, token: 49),
      ])),
  KnownSequence(
    .userStop, seed: 1_001_334, session: 2, token: 2, cause: .step(3),
    plan: LifecyclePlan(
      sessions: 2,
      pace: ClaudePace(
        seed: 4_196_497_759_829_785_972, startMs: 1351, submitMs: 429, turnMs: 119865, reliability: 0.9610553071070347,
        hookMs: 4917),
      steps: [
        LifecycleStep(action: .send, session: 2, token: 2, gap: 1332),
        LifecycleStep(action: .resolveWait(0), session: 1, token: 3, gap: 1052),
        LifecycleStep(action: .pressEnter, session: 1, token: 4, gap: 77),
        LifecycleStep(action: .stop, session: 2, token: 5),
      ])),
  KnownSequence(
    .ownExit, seed: 1_001_887, session: 2, token: 36, cause: .step(3),
    plan: LifecyclePlan(
      sessions: 2,
      pace: ClaudePace(seed: 14_066_810_514_780_017_717),
      steps: [
        LifecycleStep(action: .send, session: 2, token: 32),
        LifecycleStep(action: .waitUntil(seconds: 1), session: 2, token: 36),
        LifecycleStep(action: .resume(message: true), session: 1, token: 37, gap: 2260),
        LifecycleStep(action: .exit(reports: false), session: 2, token: 38),
      ])),
  KnownSequence(
    .idleStop, seed: 1_000_362, session: 1, token: 6, cause: .step(1),
    plan: LifecyclePlan(
      sessions: 1,
      pace: ClaudePace(
        seed: 10_745_286_646_237_306_884, startMs: 1305, submitMs: 497, turnMs: 258115, reliability: 0.9407993992645023,
        hookMs: 32),
      steps: [
        LifecycleStep(action: .resume(message: true), session: 1, token: 6),
        LifecycleStep(action: .advance(milliseconds: 942095), session: 1, token: 9),
      ])),
  KnownSequence(
    .capStop, seed: 1_000_113, session: 3, token: 9, cause: .step(3),
    plan: LifecyclePlan(
      sessions: 3, hosted: [2, 3], liveCap: 1,
      pace: ClaudePace(
        seed: 10_545_612_428_747_691_100, startMs: 4348, submitMs: 926, turnMs: 49348, reliability: 0.9171266085104882,
        hookMs: 384),
      steps: [
        LifecycleStep(action: .open, session: 3, token: 6),
        LifecycleStep(action: .send, session: 3, token: 9),
        LifecycleStep(action: .open, session: 2, token: 10),
        LifecycleStep(action: .advance(milliseconds: 13749), session: 3, token: 12),
      ])),
  KnownSequence(
    .unrecordedStop, seed: 1_000_932, session: 1, token: 20, cause: .step(3),
    plan: LifecyclePlan(
      sessions: 1,
      pace: ClaudePace(
        seed: 7_189_310_937_488_644_919, startMs: 6084, submitMs: 571, turnMs: 1843, reliability: 0.9050415915151119,
        hookMs: 22057),
      steps: [
        LifecycleStep(action: .send, session: 1, token: 7, gap: 5679),
        LifecycleStep(action: .stop, session: 1, token: 18),
        LifecycleStep(action: .waitUntil(seconds: 1), session: 1, token: 20, gap: 8098),
        LifecycleStep(action: .stop, session: 1, token: 21, fault: .crashAtWrite(1)),
      ])),
  KnownSequence(
    .unrecordedStop, seed: 1_001_110, session: 1, token: 17, cause: .step(4),
    plan: LifecyclePlan(
      sessions: 1,
      pace: ClaudePace(seed: 1_782_861_262_245_520_279),
      steps: [
        LifecycleStep(action: .resume(message: true), session: 1, token: 11, gap: 1225),
        LifecycleStep(action: .stop, session: 1, token: 12),
        LifecycleStep(action: .resume(message: true), session: 1, token: 17),
        LifecycleStep(action: .resume(message: false), session: 1, token: 18),
        LifecycleStep(action: .stop, session: 1, token: 22, fault: .refuseWrites(first: 1, count: 1)),
      ])),
  KnownSequence(
    .unrecordedStop, seed: 1_004_866, session: 2, token: 3, cause: .step(1),
    plan: LifecyclePlan(
      sessions: 2, hosted: [2],
      pace: ClaudePace(
        seed: 8_041_519_504_419_870_094, startMs: 20931, submitMs: 535, turnMs: 22940, reliability: 0.8812594592176771,
        hookMs: 7823),
      steps: [
        LifecycleStep(action: .resume(message: true), session: 2, token: 1),
        LifecycleStep(
          action: .send, session: 2, token: 3, fault: .loseAnswer(1, ran: true, .timeout), command: "kill", gap: 17869),
        LifecycleStep(action: .restart, session: 2, token: 12),
        LifecycleStep(action: .undone, session: 2, token: 17, gap: 119618),
        LifecycleStep(action: .deliverHooks(newestFirst: true), session: 1, token: 18, gap: 198893),
        LifecycleStep(action: .pause(message: true), session: 2, token: 24, gap: 6885),
      ])),
  KnownSequence(
    .lateEnd, seed: 1_001_976, session: 2, token: 21, cause: .step(5),
    plan: LifecyclePlan(
      sessions: 2, hosted: [2],
      pace: ClaudePace(
        seed: 4_848_804_359_043_676_668, startMs: 537, submitMs: 273, turnMs: 7990, reliability: 0.9599060353449343,
        hookMs: 19670),
      steps: [
        LifecycleStep(action: .pause(message: true), session: 2, token: 21),
        LifecycleStep(action: .send, session: 2, token: 25),
        LifecycleStep(action: .resume(message: false), session: 2, token: 29, gap: 1336),
        LifecycleStep(action: .show(.box), session: 1, token: 30, gap: 351),
        LifecycleStep(action: .done, session: 2, token: 31, gap: 410),
        LifecycleStep(action: .stop, session: 2, token: 32, gap: 4033),
      ])),
  KnownSequence(
    .lateHookBeforePause, seed: 1_007_040, session: 1, token: 40, cause: .fault(11),
    plan: LifecyclePlan(
      sessions: 2, hosted: [1, 2],
      pace: ClaudePace(
        seed: 2_454_453_571_184_643_765, startMs: 20984, submitMs: 824, turnMs: 1469, reliability: 0.9570596640168991,
        hookMs: 5534),
      steps: [
        LifecycleStep(action: .resume(message: true), session: 1, token: 18),
        LifecycleStep(action: .send, session: 1, token: 19, gap: 830),
        LifecycleStep(action: .send, session: 1, token: 20, gap: 1206),
        LifecycleStep(action: .pause(message: false), session: 1, token: 22, gap: 3212),
        LifecycleStep(action: .resume(message: true), session: 1, token: 23, gap: 2313),
        LifecycleStep(action: .restoreLink, session: 2, token: 24, gap: 1205),
        LifecycleStep(action: .clearBox, session: 2, token: 25, gap: 3146),
        LifecycleStep(action: .advance(milliseconds: 1559), session: 2, token: 26, gap: 4070),
        LifecycleStep(action: .advance(milliseconds: 0), session: 1, token: 27, gap: 2102),
        LifecycleStep(action: .send, session: 2, token: 28, fault: .crashAtCommand(1, ran: true), gap: 3338),
        LifecycleStep(action: .restoreLink, session: 1, token: 29, gap: 5768),
        LifecycleStep(action: .clearBox, session: 1, token: 30, fault: .refuseWrites(first: 5, count: 2), gap: 11101),
        LifecycleStep(action: .tick, session: 2, token: 32, gap: 1827),
        LifecycleStep(action: .resume(message: false), session: 1, token: 35, gap: 2186),
        LifecycleStep(action: .pause(message: false), session: 1, token: 36, gap: 3951),
        LifecycleStep(action: .resume(message: true), session: 1, token: 40, gap: 326),
        LifecycleStep(action: .clearBox, session: 1, token: 42, fault: .loseAnswer(1, ran: false, .drop), gap: 2451),
        LifecycleStep(action: .pause(message: true), session: 1, token: 44),
      ])),
  KnownSequence(
    .lateStart, seed: 1_000_849, session: 2, token: 14, cause: .fault(4),
    plan: LifecyclePlan(
      sessions: 2, hosted: [2],
      pace: ClaudePace(
        seed: 1_999_652_359_935_610_084, startMs: 7606, submitMs: 133, turnMs: 3608, reliability: 0.9251492416962745,
        hookMs: 4086),
      steps: [
        LifecycleStep(action: .resume(message: true), session: 1, token: 3),
        LifecycleStep(action: .pause(message: false), session: 1, token: 4),
        LifecycleStep(action: .resume(message: false), session: 1, token: 5),
        LifecycleStep(action: .reportStart, session: 1, token: 6, gap: 1934),
        LifecycleStep(action: .open, session: 2, token: 7, fault: .refuseWrites(first: 1, count: 7), gap: 12389),
        LifecycleStep(action: .endTurn, session: 2, token: 8, fault: .failTmux(2), command: "send-keys"),
        LifecycleStep(action: .send, session: 1, token: 9),
        LifecycleStep(action: .pause(message: false), session: 2, token: 11, gap: 19),
        LifecycleStep(action: .resume(message: true), session: 2, token: 13),
        LifecycleStep(action: .send, session: 2, token: 14, gap: 8176),
        LifecycleStep(action: .exit(reports: false), session: 2, token: 17, gap: 2168),
        LifecycleStep(action: .dropLink(milliseconds: 1), session: 2, token: 20),
        LifecycleStep(action: .pause(message: false), session: 1, token: 31, gap: 3080),
        LifecycleStep(action: .exit(reports: false), session: 2, token: 32),
      ])),
  KnownSequence(
    .waitSaveRefused, seed: 1_004_263, session: 1, token: 38, cause: .fault(2),
    plan: LifecyclePlan(
      sessions: 2,
      pace: ClaudePace(seed: 2_749_327_867_445_375_518),
      steps: [
        LifecycleStep(action: .waitUntil(seconds: 3), session: 1, token: 38),
        LifecycleStep(action: .send, session: 1, token: 39, gap: 841),
        LifecycleStep(action: .restart, session: 1, token: 41, fault: .refuseWrites(first: 5, count: 1), gap: 2272),
        LifecycleStep(action: .restart, session: 2, token: 50),
      ])),
  KnownSequence(
    .waitSaveCrash, seed: 1_000_632, session: 1, token: 32, cause: .fault(1),
    plan: LifecyclePlan(
      sessions: 1, hosted: [1],
      pace: ClaudePace(seed: 16_228_422_472_584_097_800),
      steps: [
        LifecycleStep(action: .waitUntil(seconds: 1), session: 1, token: 32),
        LifecycleStep(action: .resolveWait(0), session: 1, token: 49, fault: .crashAtWrite(2)),
      ])),
  KnownSequence(
    .trustAgain, seed: 1_008_963, session: 1, token: 36, cause: .step(5),
    plan: LifecyclePlan(
      sessions: 1,
      pace: ClaudePace(seed: 10_627_384_470_026_908_694),
      steps: [
        LifecycleStep(action: .pause(message: false), session: 1, token: 26),
        LifecycleStep(action: .resume(message: false), session: 1, token: 32, gap: 1200),
        LifecycleStep(action: .show(.trust), session: 1, token: 34),
        LifecycleStep(action: .pause(message: true), session: 1, token: 36),
        LifecycleStep(action: .resume(message: false), session: 1, token: 37, gap: 944),
        LifecycleStep(action: .show(.unknown), session: 1, token: 41),
        LifecycleStep(action: .clearBox, session: 1, token: 43, gap: 2303),
        LifecycleStep(action: .show(.trust), session: 1, token: 44),
        LifecycleStep(action: .pressEnter, session: 1, token: 45),
      ])),
  KnownSequence(
    .hostPauseBehindFailedPaste, seed: 261, session: 1, token: 11, cause: .step(5),
    plan: LifecyclePlan(
      sessions: 1, hosted: [1],
      pace: ClaudePace(
        seed: 2_390_832_692_732_781_792, startMs: 762, submitMs: 64, turnMs: 932, reliability: 0.8758004057663493,
        hookMs: 588),
      steps: [
        LifecycleStep(action: .waitUntil(seconds: 1), session: 1, token: 2),
        LifecycleStep(action: .deliverHooks(newestFirst: true), session: 1, token: 3, gap: 1752),
        LifecycleStep(
          action: .pause(message: false), session: 1, token: 5, fault: .failTmux(2), command: "send-keys", gap: 1142),
        LifecycleStep(action: .resume(message: true), session: 1, token: 10),
        LifecycleStep(action: .waitUntil(seconds: 1), session: 1, token: 11, gap: 5266),
        LifecycleStep(action: .pause(message: true), session: 1, token: 14),
        LifecycleStep(action: .resume(message: false), session: 1, token: 15, gap: 12026),
        LifecycleStep(action: .pause(message: true), session: 1, token: 16),
      ])),
  KnownSequence(
    .refusedLaunch, seed: 1_008_660, session: 3, token: 37, cause: .step(0),
    plan: LifecyclePlan(
      sessions: 3, pace: ClaudePace(seed: 3_810_008_273_624_010_277),
      steps: [
        LifecycleStep(
          action: .resume(message: false), session: 3, token: 21, fault: .refuseWrites(first: 2, count: 2)),
        LifecycleStep(action: .restart, session: 2, token: 26),
        LifecycleStep(action: .send, session: 3, token: 37),
      ])),
  KnownSequence(
    .pauseAtLeftTrustDialog, seed: 2_001_301, session: 1, token: 12, cause: .step(3),
    plan: LifecyclePlan(
      sessions: 1,
      pace: ClaudePace(
        seed: 6_125_933_576_507_949_247, startMs: 1605, submitMs: 102, turnMs: 19506, reliability: 0.9442193000825114,
        hookMs: 3153),
      steps: [
        LifecycleStep(action: .show(.trust), session: 1, token: 11, gap: 5231),
        LifecycleStep(action: .send, session: 1, token: 12, during: 1),
        LifecycleStep(action: .show(.box), session: 1, token: 22, gap: 895),
        LifecycleStep(action: .pause(message: false), session: 1, token: 24),
      ])),
  KnownSequence(
    .lostStartAnswer, seed: 1_002_148, session: 1, token: 39, cause: .fault(0),
    plan: LifecyclePlan(
      sessions: 1, hosted: [1],
      pace: ClaudePace(seed: 17_618_023_947_007_980_379),
      steps: [
        LifecycleStep(
          action: .pause(message: true), session: 1, token: 38,
          fault: .loseAnswer(1, ran: true, .silence(milliseconds: 11099)), command: "new-session"),
        LifecycleStep(action: .resume(message: true), session: 1, token: 39),
      ])),
  KnownSequence(
    .lostStartAnswer, seed: 1489, session: 1, token: 3, cause: .fault(2),
    plan: LifecyclePlan(
      sessions: 1, hosted: [1], pace: ClaudePace(seed: 1),
      steps: [
        LifecycleStep(action: .open, session: 1, token: 1, gap: 3000),
        LifecycleStep(action: .pause(message: false), session: 1, token: 2, gap: 3000),
        LifecycleStep(
          action: .resume(message: true), session: 1, token: 3, fault: .loseAnswer(3, ran: true, .timeout),
          command: "set-option", gap: 1000),
      ])),
  KnownSequence(
    .localPause, seed: 2_001_393, session: 1, token: 36, cause: .step(2),
    plan: LifecyclePlan(
      sessions: 1,
      pace: ClaudePace(seed: 18_328_027_837_419_288_996),
      steps: [
        LifecycleStep(action: .resume(message: true), session: 1, token: 36),
        LifecycleStep(action: .pause(message: true), session: 1, token: 37),
        LifecycleStep(action: .resume(message: false), session: 1, token: 41, fault: .crashAtWrite(2)),
        LifecycleStep(action: .open, session: 1, token: 44, gap: 1529),
        LifecycleStep(action: .resume(message: false), session: 1, token: 45, gap: 515),
        LifecycleStep(action: .pause(message: true), session: 1, token: 46),
      ])),
]
