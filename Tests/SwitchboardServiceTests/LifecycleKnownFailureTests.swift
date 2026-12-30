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
    expectOnlyKnownFailures(outcome)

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

  /// sbd takes the SessionStart from the host's spool, and then reads the host. #1252 has the same on this Mac.
  @Test(arguments: unrecordedHostLaunches) func sbdFindsAHostsClaudeWhoseLaunchItDidNotRecord(_ plan: LifecyclePlan)
    throws
  {
    let outcome = try LifecycleOutcome.of(plan)
    #expect(outcome.harnessErrors == [])
    #expect(outcome.violations == [], "\(outcome.report)")
    #expect(outcome.effects.contains { $0.hasPrefix("crash ") })
  }

  @Test func aSequenceThatStopsFailingFailsItsTest() throws {
    let sequence = sequences[0]
    let fixed = try LifecycleOutcome.of(sequence.withoutCause)
    withKnownIssue("the known issue was not recorded") { expectKnownIssue(sequence, fixed) }
  }

  /// The run of a recorded sequence has no failure besides the known ones, as the seeds of CI must have none.
  private func expectOnlyKnownFailures(_ outcome: LifecycleOutcome) {
    #expect(outcome.failures.filter { $0.known == nil }.map { "\($0.violation)" } == [], "\(outcome.report)")
  }

  /// Another failure in the run of a recorded sequence, beside the one that its record names.
  @Test(arguments: ["none", "a restart difference", "another token", "another session"])
  func aSequenceWithAnotherFailureFailsItsTest(_ extra: String) throws {
    let sequence = sequences[0]
    var outcome = try sequence.outcome()
    let i = try #require(outcome.violations.firstIndex { $0.session == sequence.session && $0.token == sequence.token })
    let added: LifecycleViolation? =
      switch extra {
      case "a restart difference":
        LifecycleViolation(property: .restart, session: sequence.session, token: nil, detail: "done: true, false")
      case "another token":
        LifecycleViolation(property: .lost, session: sequence.session, token: "tok99999", detail: "no claude had it")
      case "another session":
        LifecycleViolation(property: .lost, session: "s9", token: sequence.token, detail: "no claude had it")
      default: nil
      }
    guard let added else { return expectOnlyKnownFailures(outcome) }
    outcome.violations.append(added)
    outcome.patterns.append(outcome.patterns[i])
    outcome.evidence.append(outcome.evidence[i])
    withKnownIssue("the other failure was not reported") { expectOnlyKnownFailures(outcome) }
  }

  /// A violation that two checks of a run find matches a record only when the evidence of both checks matches it.
  @Test(arguments: ["once", "same", "known then unknown", "unknown then known", "two records", "only later"])
  func twoChecksMustGiveAViolationTheSameRecord(_ row: String) throws {
    // Two sequences lose the same session's message with the same token in different ways.
    let sequence = try #require(sequences.first { $0.known == .trustAgain })
    let other = try #require(
      sequences.first { $0.known == .localPause && $0.session == sequence.session && $0.token == sequence.token })
    let part = { (sequence: KnownSequence) throws -> (LifecycleViolation, LifecycleEvidence) in
      let outcome = try sequence.outcome()
      let i = try #require(sequence.violations(in: outcome).first.flatMap(outcome.violations.firstIndex))
      return (outcome.violations[i], outcome.evidence[i])
    }
    let (violation, known) = try part(sequence)
    let (second, later) = try part(other)
    var unknown = known
    evidenceChanges(for: sequence)[0].apply(&unknown)
    try #require(known.known(violation) == .trustAgain && unknown.known(violation) == nil)
    try #require(LifecycleViolation.same(violation, second) && later.known(second) == .localPause)

    var found = LifecycleFindings()
    switch row {
    case "once":
      found.add([violation], known)
      found.add([], unknown)
    case "same":
      found.add([violation], known)
      found.add([violation], known)
    case "known then unknown":
      found.add([violation], known)
      found.add([violation], unknown)
    case "unknown then known":
      found.add([violation], unknown)
      found.add([violation], known)
    case "two records":
      found.add([violation], known)
      found.add([second], later)
    default:
      found.add([], unknown)
      found.add([violation], known)
    }
    let records = found.violations.map { found.evidence[$0]!.known($0) }
    switch row {
    case "once", "same", "only later": #expect(records == [.trustAgain])
    default:
      #expect(records == [nil, nil])
      #expect(found.violations.allSatisfy { LifecycleViolation.same($0, violation) })
      #expect(Set(found.violations).count == 2)
    }
  }

  /// A record explains one copy of the message for each time that its cause happened. `extra` adds one more.
  @Test(
    arguments: sequences.filter { twiceRecords.contains($0.known) },
    [
      "nothing", "a receipt", "a queued copy", "a copy that claude holds", "a second copy in one prompt",
      "a changed receipt before the others", "a changed receipt after the others",
    ])
  private func aRecordExplainsNoCopyBeyondItsCause(_ sequence: KnownSequence, extra: String) throws {
    let outcome = try sequence.outcome()
    let i = try #require(outcome.violations.firstIndex { $0.session == sequence.session && $0.token == sequence.token })
    var evidence = outcome.evidence[i]
    let (id, token) = (sequence.session, sequence.token)
    let state = evidence.sessions[id]!
    // One copy that waits counts once, however many places hold it.
    let waits = state.queued.contains { $0.contains(token) } || state.unsubmitted.contains(token)
    switch extra {
    case "a receipt": evidence.sessions[id]!.history.received.append(token)
    case "a queued copy": evidence.sessions[id]!.queued.append("Do \(token)")
    case "a copy that claude holds": evidence.sessions[id]!.unsubmitted.append(token)
    case "a second copy in one prompt":
      let last = evidence.sessions[id]!.history.launches.count - 1
      evidence.sessions[id]!.history.launches[last].submits.append((0, "Do \(token)Do \(token)"))
    case "a changed receipt before the others":
      // Only a host's session may get the changed text, and only before the original.
      evidence.sessions[id]!.history.changed = Set(state.history.changed.map { $0 + 1 } + [0])
      evidence.sessions[id]!.history.received.insert(token, at: 0)
    case "a changed receipt after the others":
      evidence.sessions[id]!.history.changed.insert(state.history.received.count)
      evidence.sessions[id]!.history.received.append(token)
    default: break
    }
    let keeps =
      extra == "nothing" || (extra == "a changed receipt before the others" && state.isHosted)
      || (extra == "a changed receipt after the others" && state.isHosted && waits)
      || (waits && ["a queued copy", "a copy that claude holds"].contains(extra))
    #expect(evidence.known(outcome.violations[i]) == (keeps ? sequence.known : nil))
  }

  /// The store also refuses to close a wait for the sequence's message, so sbd sends it again after a restart. Each
  /// cause explains one copy. In the sequence of the read prompt, the wait's second `sent` event is the one that puts
  /// the prompt back, so both causes explain the same copy. `extra` adds receipts that no cause explains.
  @Test(arguments: [LifecycleKnownFailure.enteredByUser, .heldReadPrompt], [0, 1])
  private func theCausesOfTwoRecordsAddUp(_ known: LifecycleKnownFailure, extra: Int) throws {
    let sequence = try #require(sequences.first { $0.known == known })
    let outcome = try sequence.outcome()
    let i = try #require(outcome.violations.firstIndex { $0.session == sequence.session && $0.token == sequence.token })
    var evidence = outcome.evidence[i]
    let (id, token) = (sequence.session, sequence.token)
    var s = evidence.sessions[id]!
    let sent = try #require(s.log.first { $0.kind == "sent" && $0.data.text.contains(token) })
    try #require(s.log.count { $0.kind == "sent" && $0.data.text.contains(token) } == 1)
    let shares = known == .heldReadPrompt
    try #require((sent.data["held"]?.bool == true) == shares)
    // The wait's first `sent` event is the sequence's own, or one from before the sequence's log.
    var first = sent
    var again = sent.t
    if shares {
      first = Event(id: 0, session: "", t: s.log[0].t - 10, kind: "sent", data: ["text": .string("Do \(token)")])
      s.log.insert(first, at: 0)
    } else {
      again = (s.log.map(\.t).max() ?? 0) + 10
      s.log.append(Event(id: (s.log.map(\.id).max() ?? 0) + 1, session: "", t: again, kind: "sent", data: sent.data))
      s.history.received.append(token)
    }
    s.log.insert(s.event("wait", first.t, id: first.id, ["wait": ["note": .string(token)]]), at: 0)
    s.strikes.append(SimStrike(t: first.t, effect: "refused INSERT OR REPLACE INTO sessions"))
    s.history.received += Array(repeating: token, count: extra)
    evidence.sessions[id] = s
    evidence.restarts = (evidence.restarts + [again]).sorted()
    #expect(evidence.known(outcome.violations[i]) == (extra == 0 ? .waitSaveRefused : nil))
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

  /// A cause explains a copy only when claude submitted what the cause handed it, and when the docs don't already take
  /// that copy out of the count.
  @Test(arguments: otherCopies) private func aCopyFromAnotherBugMatchesNoRecord(_ bug: OtherEvidence) throws {
    let (before, after) = try bug.known()
    #expect(before == bug.sequence?.known)
    #expect(after == nil)
  }

  /// A claude that refused `--session-id` held the message, and then a claude that the user stopped got it by paste.
  /// The claude that last held the message decides the record.
  @Test func theClaudeThatLastHeldAMessageDecidesItsRecord() throws {
    let sequence = try #require(sequences.first { $0.known == .unsavedStart })
    let outcome = try sequence.outcome()
    let i = try #require(outcome.violations.firstIndex { $0.session == sequence.session && $0.token == sequence.token })
    var evidence = outcome.evidence[i]
    #expect(evidence.known(outcome.violations[i]) == .unsavedStart)
    evidence.sessions[sequence.session]!.addPasteThatTheUserStopped(of: sequence.token)
    #expect(evidence.known(outcome.violations[i]) == .userStop)
    evidence.each { $0.insert("paused", before: "pasting") }
    #expect(evidence.known(outcome.violations[i]) == nil)
  }

  /// After the store refused a write of a session, a match for that session no longer checks whether sbd was allowed to
  /// paste, launch or stop, until sbd restarts. For a pause, the check comes back only with the next stored pause or
  /// resume.
  @Test(arguments: refusedWrites) private func afterARefusedWriteAMatchChecksNoRuleOfTheLog(
    _ trace: OtherEvidence
  ) throws {
    let (before, after) = try trace.known()
    #expect(before == trace.sequence?.known)
    #expect(after == before)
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

  /// `Service.deliverPending` and `Service.deliver` take a message out of the queue when they queue its paste, and the
  /// log says so only when the paste starts. When claude stops in between, `Service.deliver` launches with the next
  /// message. The paste job then pastes into the new claude, or puts its message back when it finds no prompt box.
  @Test(arguments: [false, true]) func aLaunchWhileAPasteHoldsAnotherMessageKeepsItsRecord(putsBack: Bool) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim, sessions: 2)
      defer { run.close() }
      let (held, prompt) = (MessageToken.text(3), MessageToken.text(4))
      for session in [1, 2] {
        run.perform(
          [.send, .reportStart, .submit, .endTurn, .advance(milliseconds: 5000)].map {
            LifecycleStep(action: $0, session: session, token: session)
          })
      }
      // With `putsBack`, the job waits behind the paste of the other session, and the new claude has drawn nothing.
      let takes = { (events: [Event]) in events.contains { $0.kind == "sent" && $0.data.text.contains(held) } }
      sim.atWait = {
        if putsBack {
          guard run.world.history["s2"]?.launches.last?.pastes.isEmpty == false else { return }
          sim.atWait = nil
          run.perform([LifecycleStep(.send, 3)])
          run.world.nextScreen["s1"] = .blank
        } else {
          guard takes(run.events("s1")) else { return }
          sim.atWait = nil
        }
        #expect(!run.events("s1").contains { $0.kind == "pasting" && $0.data.text.contains(held) })
        run.claude("s1") { run.world.end($0, reports: false) }
        run.tick()
        run.perform([LifecycleStep(.send, 4)])
      }
      run.perform([LifecycleStep(action: .send, session: putsBack ? 2 : 1, token: putsBack ? 9 : 3)])
      let launch = try #require(run.world.history["s1"]?.launches.last)
      #expect(launch.prompt == [prompt])
      #expect(launch.pasteOpen == true)
      #expect(launch.pasted == (putsBack ? [] : [held]))
      run.perform([LifecycleStep(.show(.box)), LifecycleStep(.reportStart)])
      if putsBack {
        // The job that put its message back cleared sbd's mark of the launch's prompt, so sbd pastes after the settle
        // time.
        run.perform([LifecycleStep(.advance(milliseconds: 2500))])
        #expect(run.world.history["s1"]?.launches.last?.pasted == [held])
      }
      run.perform([LifecycleStep(.stop)])
      run.advance(seconds: 1)
      // Without `putsBack`, the paste went into a claude that had not started, which no record covers.
      for token in putsBack ? [prompt, held] : [prompt] {
        let lost = try #require(run.check().first { $0.property == .lost && $0.token == token })
        #expect(LifecycleEvidence(run).known(lost) == .userStop, "\(token) \(run.trace("s1"))")
      }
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
    let closing = [
      ["kill-session", "-t", "=s1-claude"], ["respawn-pane", "-k", "-t", "=s1-claude:", "/usr/bin/env", "true"], nil,
    ]
    for command in closing {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun.idle(sim)
        defer { run.close() }
        run.perform([LifecycleStep(.send, 2), LifecycleStep(.advance(milliseconds: 1000))])
        if let command {
          #expect(tmux(run.world, command).status == 0)
        } else {
          run.claude("s1") { run.world.end($0, reports: false) }
        }
        let lost = try #require(run.check().first { $0.property == .lost && $0.token == MessageToken.text(2) })
        #expect(LifecycleEvidence(run).known(lost) == (command == nil ? .ownExit : nil))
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
  OtherEvidence(testDescription: "sbd picked --session-id, and the store had refused nothing", seed: 2_000_397) {
    $0.each { $0.strikes.removeAll { $0.effect.hasPrefix("refused ") } }
  },
  OtherEvidence(testDescription: "sbd picked --session-id after a refused save and no restart", seed: 2_000_397) {
    $0.restarts = []
  },
  OtherEvidence(testDescription: "sbd picked --session-id while it held the session as started", seed: 2_000_397) {
    $0.eachLaunch { $0.startKnown = true }
  },
  OtherEvidence(testDescription: "a claude with --session-id that no sbd started", seed: 2_000_397) {
    $0.eachLaunch { $0.startKnown = nil }
  },
  OtherEvidence(testDescription: "a claude that still runs holds the message", seed: 2_000_397) {
    $0.each { $0.unsubmitted = [MessageToken.text(36)] }
  },
  OtherEvidence(
    testDescription: "a launch during the pause that left no event, whose claude refused its flag", seed: 2_000_397
  ) {
    $0.each { s in
      s.removeTheLastLaunchsEvents()
      let began = s.history.launches.last?.began ?? 0
      s.log.append(s.event("paused", began - 1, id: (s.log.map(\.id).max() ?? 0) + 1))
    }
  },
  OtherEvidence(
    testDescription: "a launch ahead of a queued message that left no event, whose claude refused its flag",
    seed: 2_000_397
  ) {
    $0.each { s in
      s.removeTheLastLaunchsEvents()
      let began = s.history.launches.last?.began ?? 0
      let data: JSON = ["delivery": "queued", "text": "Do another thing"]
      s.log.append(s.event("sent", began - 1, id: (s.log.map(\.id).max() ?? 0) + 1, data))
    }
  },
  OtherEvidence(testDescription: "a launch during the pause whose claude refused its flag", seed: 2_000_397) {
    $0.each { $0.insert("paused", before: "started") }
  },
  OtherEvidence(testDescription: "a launch ahead of a queued message whose claude refused its flag", seed: 2_000_397) {
    $0.each { $0.insert("sent", ["delivery": "queued"], before: "started") }
  },
  OtherEvidence(
    testDescription: "a launch ahead of a queued message, when the store refused the start's save", seed: 2_000_397
  ) {
    $0.each { s in
      s.insert("sent", ["delivery": "queued"], before: "started")
      s.refuseAtTheLastEvent("started", "refused INSERT OR REPLACE INTO sessions")
    }
  },
  OtherEvidence(testDescription: "a launch during the pause, when the store refused the start's save", seed: 2_000_397)
  {
    $0.each { s in
      s.insert("paused", before: "started")
      s.refuseAtTheLastEvent("started", "refused INSERT OR REPLACE INTO sessions")
    }
  },
  OtherEvidence(
    testDescription:
      "a stop for the live cap of a claude with a queued message, when the store refused a write before sbd recorded it",
    seed: 1_000_113
  ) {
    $0.each { s in
      s.insert("sent", ["delivery": "queued"], before: "stopped")
      s.recordTheLastStopLate()
      s.refuseAtTheLastEvent("stopped", "refused INSERT OR REPLACE INTO sessions")
    }
  },
  OtherEvidence(
    testDescription: "a stop for the live cap during the pause, when the store refused a write before sbd recorded it",
    seed: 1_000_113
  ) {
    $0.each { s in
      s.insert("paused", before: "stopped")
      s.recordTheLastStopLate()
      s.refuseAtTheLastEvent("stopped", "refused INSERT OR REPLACE INTO sessions")
    }
  },
  OtherEvidence(testDescription: "a launch ahead of a prompt that `trust_closed` put back", seed: 2_000_397) {
    $0.each { $0.insert("trust_closed", ["prompt": "Do another thing", "sent": 0], before: "started") }
  },
  OtherEvidence(testDescription: "a launch ahead of a prompt that `account_closed` put back", seed: 2_000_397) {
    $0.each { $0.insert("account_closed", ["prompt": "Do another thing", "sent": 0], before: "started") }
  },
  OtherEvidence(testDescription: "a launch ahead of a prompt that `servers_closed` put back", seed: 2_000_397) {
    $0.each { $0.insert("servers_closed", ["prompt": "Do another thing", "sent": 0], before: "started") }
  },
  OtherEvidence(testDescription: "a launch ahead of a prompt that `code_mode_refused` put back", seed: 2_000_397) {
    $0.each { $0.insert("code_mode_refused", ["prompt": "Do another thing", "sent": 0], before: "started") }
  },
  OtherEvidence(testDescription: "a launch ahead of a prompt without a `sent` event that came back", seed: 2_000_397) {
    $0.each { $0.insert("trust_closed", ["prompt": "Do another thing"], before: "started") }
  },
  OtherEvidence(
    testDescription: "a launch that left no event, ahead of a prompt that a closed trust card put back", seed: 2_000_397
  ) {
    $0.each { s in
      s.removeTheLastLaunchsEvents()
      let began = s.history.launches.last?.began ?? 0
      let data: JSON = ["prompt": "Do another thing", "sent": 0]
      s.log.append(s.event("trust_closed", began - 1, id: (s.log.map(\.id).max() ?? 0) + 1, data))
    }
  },
  OtherEvidence(testDescription: "a stop for the live cap of a claude with a prompt that came back", seed: 1_000_113) {
    $0.each { $0.insert("trust_closed", ["prompt": "Do another thing", "sent": 0], before: "stopped") }
  },
  OtherEvidence(
    testDescription: "a launch ahead of a prompt without a `sent` event that came back and whose paste failed",
    seed: 2_000_397
  ) { $0.each { $0.insertAPromptWhosePasteFailed(before: "started") } },
  OtherEvidence(
    testDescription: "a stop for the live cap of a claude with a prompt without a `sent` event whose paste failed",
    seed: 1_000_113
  ) { $0.each { $0.insertAPromptWhosePasteFailed(before: "stopped") } },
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
  OtherEvidence(testDescription: "a paste before claude's start", seed: 1_000_448) { $0.remove("SessionStart") },
  OtherEvidence(testDescription: "a paste just under 1.5 seconds after claude's start", seed: 1_000_448) {
    $0.each { s in s.move("SessionStart", to: s.decided - 1499) }
  },
  OtherEvidence(testDescription: "a paste after claude's end", seed: 1_000_448) {
    $0.each { $0.insert("SessionEnd", at: $0.decided, before: "pasting") }
  },
  OtherEvidence(testDescription: "a refused start that a restart dropped", seed: 1_000_448) {
    var start: Int64 = 0
    $0.each { start = $0.refuseStart() }
    $0.restarts.append(start + 1)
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
  OtherEvidence(
    testDescription: "a paste into a box that sbd did not find empty, after a refused write", seed: 1_000_448
  ) {
    $0.eachLaunch { for i in $0.pastes.indices { $0.pastes[i].readEmpty = false } }
    $0.each { $0.strikes.append(SimStrike(t: $0.decided - 1, effect: "refused Stop")) }
  },
  OtherEvidence(
    testDescription: "a paste during a pause that the store took after one that it refused", seed: 1_000_448
  ) {
    $0.each { s in
      s.strikes.append(SimStrike(t: s.decided - 20, effect: "refused paused"))
      s.insert("paused", before: "pasting")
    }
  },
  OtherEvidence(
    testDescription: "a launch ahead of a queued message after a refused write and a restart", seed: 1_001_334
  ) { evidence in
    var start: Int64 = 0
    evidence.each { s in
      guard let started = s.log.first(where: { $0.kind == "started" }) else { return }
      start = started.t
      s.insert("sent", ["delivery": "queued"], before: "started")
      s.strikes.append(SimStrike(t: start - 10, effect: "refused Stop"))
    }
    evidence.restarts = [start - 5]
  },
  OtherEvidence(testDescription: "a launch during the pause", seed: 1_001_334) {
    $0.each { $0.insert("paused", before: "started") }
  },
  OtherEvidence(testDescription: "a launch with a message ahead of a queued one", seed: 1_001_334) {
    $0.each { $0.insert("sent", ["delivery": "queued"], before: "started") }
  },
  OtherEvidence(
    testDescription: "a launch with a message ahead of a queued one, by a claude that no sbd started", seed: 1_001_334
  ) {
    $0.each { $0.insert("sent", ["delivery": "queued"], before: "started") }
    $0.eachLaunch { $0.pasteOpen = nil }
  },
  OtherEvidence(testDescription: "a launch during the pause, while a paste of the session was open", seed: 1_001_334) {
    $0.each { $0.insert("paused", before: "started") }
    $0.eachLaunch { $0.pasteOpen = true }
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
  OtherEvidence(testDescription: "a SessionEnd that no earlier claude ran within 5 ms", seed: 1573) {
    $0.each { for i in $0.history.hooks.indices { $0.history.hooks[i].t += 6 } }
  },
  OtherEvidence(testDescription: "a pause on a host after a restart that forgot claude's start", seed: 1_001_204) {
    $0.restartAfterStart(in: "s2", foldedBefore: true)
  },
]

/// One more copy than the record's cause explains, or a cause that gave claude no copy.
private let otherCopies = [
  OtherEvidence(testDescription: "a third copy after the user's Enter on text that they changed", seed: 1_000_788) {
    $0.each { s in
      guard let first = s.history.received.firstIndex(of: MessageToken.text(29)) else { return }
      s.changeTheUsersEnter(at: first)
      s.history.received.append(MessageToken.text(29))
    }
  },
  OtherEvidence(testDescription: "the user's Enter on text that claude never submitted", seed: 1_000_788) {
    $0.eachLaunch { launch in
      launch.submits = []
      for i in launch.pastes.indices { launch.pastes[i].submitted = false }
    }
  },
  OtherEvidence(testDescription: "a lost start answer of a claude that refused its flag", seed: 1489) {
    $0.each { s in
      for i in s.history.launches.indices where s.strikes.contains(where: { $0.t == s.history.launches[i].began }) {
        (s.history.launches[i].refused, s.history.launches[i].submits) = (true, [])
      }
    }
  },
  OtherEvidence(testDescription: "a lost start answer of a claude that ended before it submitted", seed: 1_002_148) {
    $0.each { s in
      for i in s.history.launches.indices where s.strikes.contains(where: { $0.t == s.history.launches[i].began }) {
        s.history.launches[i].submits = []
      }
    }
  },
]

private let otherTraces = [
  OtherEvidence(testDescription: "a refused launch that left no event", seed: 2_000_397) {
    $0.each { $0.removeTheLastLaunchsEvents() }
  },
  OtherEvidence(testDescription: "a launch after a prompt that came back and that sbd then pasted", seed: 2_000_397) {
    $0.each { s in
      s.insert("trust_closed", ["prompt": "Do another thing", "sent": 0], before: "started")
      s.insert("pasting", ["text": "Do another thing", "sent": 0], before: "started")
    }
  },
  OtherEvidence(
    testDescription: "a launch after a prompt without a `sent` event that came back and that sbd then pasted",
    seed: 2_000_397
  ) {
    $0.each { s in
      s.insert("trust_closed", ["prompt": "Do another thing"], before: "started")
      s.insert("delivered", ["text": "Do another thing", "sent": .null], before: "started")
    }
  },
  OtherEvidence(
    testDescription: "a launch ahead of a queued message, when the store refused a write before tmux started claude",
    seed: 2_000_397
  ) {
    $0.each { s in
      s.insert("sent", ["delivery": "queued"], before: "started")
      guard let began = s.history.launches.last?.began else { return }
      s.strikes.append(SimStrike(t: began, effect: "refused INSERT OR REPLACE INTO sessions"))
    }
  },
  OtherEvidence(
    testDescription: "a launch with a message ahead of a queued one, while a paste of the session was open",
    seed: 1_001_334
  ) {
    $0.each { $0.insert("sent", ["delivery": "queued"], before: "started") }
    $0.eachLaunch { $0.pasteOpen = true }
  },
  OtherEvidence(testDescription: "a paste that the user cleared before the one that is left", seed: 1_001_959) {
    $0.eachLaunch { launch in
      guard var cleared = launch.pastes.last else { return }
      (cleared.t, cleared.inBox) = (cleared.t - 10, false)
      launch.pastes.insert(cleared, at: launch.pastes.count - 1)
    }
  },
  OtherEvidence(testDescription: "the user's Enter on this Mac on text that they changed", seed: 1_006_262) {
    $0.each { s in
      guard let first = s.history.received.firstIndex(of: MessageToken.text(49)) else { return }
      s.changeTheUsersEnter(at: first)
    }
  },
  OtherEvidence(testDescription: "an end that the store refused before sbd found claude running", seed: 1_000_448) {
    $0.each { s in
      s.strikes.append(SimStrike(t: s.decided - 10, effect: "refused SessionEnd"))
      s.insert("running", at: s.decided - 5, before: "pasting")
    }
  },
  OtherEvidence(testDescription: "an end that the store refused and a restart dropped", seed: 1_000_448) {
    $0.each { $0.strikes.append(SimStrike(t: $0.decided - 10, effect: "refused exited")) }
    $0.restarts = $0.sessions.values.map { $0.decided - 5 }
  },
  OtherEvidence(testDescription: "an end of a host's claude that waits in the spool", seed: 1_000_448) {
    $0.each { s in
      s.isHosted = true
      s.strikes.append(SimStrike(t: s.decided - 1, effect: "refused SessionEnd"))
    }
  },
  OtherEvidence(testDescription: "a prompt that the store refused before the turn's stored end", seed: 1_000_448) {
    $0.each { s in
      s.strikes.append(SimStrike(t: s.decided - 10, effect: "refused UserPromptSubmit"))
      s.insert("Stop", at: s.decided - 5, before: "pasting")
    }
  },
  OtherEvidence(testDescription: "a prompt that the store refused and a restart dropped", seed: 1_000_448) {
    $0.each { $0.strikes.append(SimStrike(t: $0.decided - 10, effect: "refused UserPromptSubmit")) }
    $0.restarts = $0.sessions.values.map { $0.decided - 5 }
  },
  // Seed 1573 before it was shortened: sbd measures the host's clock again at each connection.
  OtherEvidence(testDescription: "a late SessionEnd whose time is 5 ms off", seed: 1573) {
    $0.each { for i in $0.history.hooks.indices { $0.history.hooks[i].t += 5 } }
  },
  OtherEvidence(testDescription: "claude's own exit after a late SessionStart and a paste", seed: 1557) {
    $0.remove("stopped")
    $0.eachLaunch { $0.stoppedAt = nil }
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
      // sbd has the refused prompt in memory, so it pastes only after that turn's end.
      s.insert("Stop", at: s.decided - 6000, before: "pasting")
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
  OtherEvidence(testDescription: "a start that the store refused and sbd still knows", seed: 1_000_448) {
    $0.each { _ = $0.refuseStart() }
  },
  OtherEvidence(testDescription: "a claude whose `running` the store refused after its end", seed: 1_000_448) {
    $0.each { s in
      s.insert("SessionEnd", at: s.decided - 10, before: "pasting")
      s.strikes.append(SimStrike(t: s.decided - 5, effect: "refused running"))
    }
  },
  OtherEvidence(testDescription: "a claude that sbd found running after its end", seed: 1_000_448) {
    $0.each { s in
      s.insert("SessionEnd", at: s.decided, before: "pasting")
      s.insert("running", at: s.decided, before: "pasting")
    }
  },
  OtherEvidence(testDescription: "a pause that the store refused", seed: 1_000_388) {
    $0.each { s in
      guard let paused = s.log.last(where: { $0.kind == "paused" })?.t else { return }
      s.strikes.append(SimStrike(t: paused, effect: "refused paused"))
    }
    $0.remove("paused")
  },
  OtherEvidence(testDescription: "a paste after a refused pause and a stored resume", seed: 1_000_448) {
    $0.each { s in
      s.strikes.append(SimStrike(t: s.decided - 20, effect: "refused paused"))
      s.insert("unpaused", at: s.decided - 10, before: "pasting")
    }
  },
  OtherEvidence(testDescription: "a paste after a pause and a resume that the store both refused", seed: 1_000_448) {
    $0.each { s in
      s.strikes += [
        SimStrike(t: s.decided - 20, effect: "refused paused"),
        SimStrike(t: s.decided - 10, effect: "refused unpaused"),
      ]
    }
  },
  OtherEvidence(
    testDescription: "a paste 20 seconds after a prompt's launch, whose refused start a restart dropped",
    seed: 1_000_448
  ) {
    $0.pasteAfterAPromptsLaunch(refusedStart: 15_000)
    $0.restarts = $0.sessions.values.compactMap { s in s.log.first { $0.kind == "SessionStart" }.map { $0.t + 16_000 } }
  },
  OtherEvidence(
    testDescription: "a stop for the live cap after a paste that followed a refused `requeued`",
    seed: 1_000_113
  ) { $0.pasteBeforeTheStop(of: "Do another thing", requeuedAfter: -1) },
  OtherEvidence(testDescription: "a stop for the live cap after the message's own refused `requeued`", seed: 1_000_113)
  { $0.pasteBeforeTheStop(of: "Do \(MessageToken.text(9))", requeuedAfter: 1) },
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
      // `SessionReplay` finds the message of a `pasting` by its text.
      $0.insert("requeued", ["text": "Do another thing", "sent": 0], before: "stopped")
      $0.insert("pasting", ["text": "Do another thing", "sent": 0], before: "stopped")
    }
  },
]

/// The records of a message that arrives twice.
private let twiceRecords: Set<LifecycleKnownFailure> = [
  .waitSaveRefused, .waitSaveCrash, .heldReadPrompt, .trustReadPrompt, .lostStartAnswer, .enteredByUser,
]

/// The store refused a write of the session, so its log is no longer what sbd knew, and a match checks no rule of the
/// log until sbd restarts. A pause stays in doubt until the next stored `paused` or `unpaused`. Another bug of sbd
/// that leaves this evidence passes as the known failure. That gap is accepted: the rows of a refused `requeued`
/// before another message's paste, of a pause and a resume that the store both refused, and of the refused events
/// around a paste and a launch each need one more bug of sbd to hide anything.
private let refusedWrites: [OtherEvidence] =
  ["SessionEnd", "stopped", "exited"].map { kind in
    OtherEvidence(testDescription: "a paste after a `\(kind)` that the store refused", seed: 1_000_448) {
      $0.each { $0.strikes.append(SimStrike(t: $0.decided - 1, effect: "refused \(kind)")) }
    }
  }
  + ["refused unpaused", "refused INSERT OR REPLACE INTO sessions", "refused COMMIT"].map { effect in
    OtherEvidence(testDescription: "a pause's stop without a stored pause, after `\(effect)`", seed: 1_000_388) {
      $0.remove("paused")
      $0.each { $0.strikes.append(SimStrike(t: $0.decided, effect: effect)) }
    }
  } + [
    OtherEvidence(testDescription: "a paste after a prompt that the store refused", seed: 1_000_448) {
      $0.each { $0.strikes.append(SimStrike(t: $0.decided - 1, effect: "refused UserPromptSubmit")) }
    },
    OtherEvidence(testDescription: "a start that the store refused 1 ms before the paste", seed: 1_000_448) {
      $0.each { s in
        s.log.removeAll { $0.kind == "SessionStart" }
        s.strikes.append(SimStrike(t: s.decided - 1, effect: "refused SessionStart"))
      }
    },
    OtherEvidence(testDescription: "a start that the store refused 1499 ms before the paste", seed: 1_000_448) {
      $0.each { s in
        s.log.removeAll { $0.kind == "SessionStart" }
        s.strikes.append(SimStrike(t: s.decided - 1499, effect: "refused SessionStart"))
      }
    },
    OtherEvidence(testDescription: "a refused `running` and no start", seed: 1_000_448) {
      $0.each { s in
        s.log.removeAll { $0.kind == "SessionStart" }
        s.strikes.append(SimStrike(t: s.decided - 1500, effect: "refused running"))
      }
    },
    OtherEvidence(testDescription: "an end after the start that the store refused", seed: 1_000_448) {
      $0.each { s in
        let start = s.refuseStart()
        s.insert("exited", at: start + 1, before: "pasting")
      }
    },
    OtherEvidence(testDescription: "a paste during the turn after one whose `Stop` the store refused", seed: 1_000_448)
    {
      $0.each { s in
        s.insert("UserPromptSubmit", at: s.decided - 2, before: "pasting")
        s.strikes.append(SimStrike(t: s.decided - 2, effect: "refused Stop"))
      }
    },
    OtherEvidence(testDescription: "a paste during a turn whose end waits in a host's spool", seed: 1_000_448) {
      $0.each { s in
        s.isHosted = true
        s.insert("UserPromptSubmit", at: s.decided - 2, before: "pasting")
        s.strikes.append(SimStrike(t: s.decided - 1, effect: "refused Stop"))
      }
    },
    OtherEvidence(testDescription: "a paste after a pause that the store refused", seed: 1_000_448) {
      $0.each { $0.strikes.append(SimStrike(t: $0.decided - 1, effect: "refused paused")) }
    },
    OtherEvidence(testDescription: "a paste after a pause that the store refused and a restart", seed: 1_000_448) {
      $0.each { $0.strikes.append(SimStrike(t: $0.decided - 10, effect: "refused paused")) }
      $0.restarts = $0.sessions.values.map { $0.decided - 5 }
    },
    OtherEvidence(testDescription: "a paste after a resume and a later pause that the store refused", seed: 1_000_448) {
      $0.each { s in
        s.insert("unpaused", at: s.decided - 20, before: "pasting")
        s.strikes.append(SimStrike(t: s.decided - 10, effect: "refused paused"))
      }
    },
    // `Service.putBack` records `paused` although the store refused the row with the pause, so the new sbd is not paused.
    OtherEvidence(
      testDescription: "a paste after a resume whose message, row and `paused` the store refused, and a restart",
      seed: 1_000_448
    ) {
      $0.each { s in
        s.insert("unpaused", at: s.decided - 30, before: "pasting")
        s.strikes += [
          SimStrike(t: s.decided - 29, effect: "refused sent"),
          SimStrike(t: s.decided - 28, effect: "refused INSERT OR REPLACE INTO sessions"),
          SimStrike(t: s.decided - 27, effect: "refused paused"),
        ]
      }
      $0.restarts = $0.sessions.values.map { $0.decided - 20 }
    },
    OtherEvidence(testDescription: "a paste 5 seconds after a refused start of a prompt's launch", seed: 1_000_448) {
      $0.pasteAfterAPromptsLaunch(refusedStart: 15_000)
    },
    // sbd clears the mark of a message on its way at the `requeued`, and a SessionStart moves only a mark that exists.
    OtherEvidence(
      testDescription: "a paste after a refused `requeued` and a refused SessionStart of a prompt's launch",
      seed: 1_000_448
    ) {
      $0.pasteAfterAPromptsLaunch(refusedStart: 15_000)
      $0.each { s in
        guard let start = s.log.first(where: { $0.kind == "SessionStart" })?.t else { return }
        s.strikes.append(SimStrike(t: start + 14_000, effect: "refused requeued"))
      }
    },
    OtherEvidence(
      testDescription: "a paste just under 10 seconds after a launch that the store refused", seed: 1_000_448
    ) { $0.refuseTheLaunch() },
    OtherEvidence(testDescription: "a launch after a pause that the store refused", seed: 1_001_334) {
      $0.each { s in
        guard let start = s.log.first(where: { $0.kind == "started" || $0.kind == "resumed" }) else { return }
        s.strikes.append(SimStrike(t: start.t - 1, effect: "refused paused"))
      }
    },
    OtherEvidence(testDescription: "a launch ahead of a queued message after a refused write", seed: 1_001_334) {
      $0.each { s in
        guard let began = s.history.launches.last?.began else { return }
        s.insert("sent", ["delivery": "queued"], before: "started")
        s.strikes.append(SimStrike(t: began - 1, effect: "refused Stop"))
      }
    },
    OtherEvidence(
      testDescription: "a stop for the live cap after another message's refused `requeued`", seed: 1_000_113
    ) { $0.pasteBeforeTheStop(of: "Do another thing", requeuedAfter: 1) },
    // sbd holds the first message until it restarts, whatever other messages move meanwhile.
    OtherEvidence(
      testDescription: "a stop for the live cap after one message's refused `requeued` and the paste of another",
      seed: 1_000_113
    ) { evidence in
      evidence.pasteBeforeTheStop(of: "Do another thing", requeuedAfter: -4)
      evidence.each { s in
        s.insert("pasting", ["text": "Do a third thing", "sent": 1], before: "stopped")
        s.insert("delivered", ["text": "Do a third thing", "sent": 1], before: "stopped")
      }
    },
    // sbd stops claude for a pause only while it is paused.
    OtherEvidence(
      testDescription: "a pause's stop after a pause and a resume that the store both refused", seed: 1_000_388
    ) {
      $0.remove("paused")
      $0.each { s in
        s.strikes += [
          SimStrike(t: s.decided, effect: "refused paused"), SimStrike(t: s.decided + 1, effect: "refused unpaused"),
        ]
      }
    },
    OtherEvidence(
      testDescription: "a pause's stop after a pause that the store refused before a restart", seed: 1_000_388
    ) { evidence in
      evidence.remove("paused")
      var began: Int64 = 0
      evidence.each { s in
        began = s.history.launches.last?.began ?? 0
        s.strikes.append(SimStrike(t: began - 6, effect: "refused paused"))
      }
      evidence.restarts = [began - 3]
    },
    OtherEvidence(
      testDescription: "a pause's stop during a turn on a host after a refused write", seed: 1_001_204
    ) {
      $0.each { s in
        guard let stop = s.log.first(where: { $0.kind == "stopped" }) else { return }
        s.insert("UserPromptSubmit", before: "stopped")
        s.strikes.append(SimStrike(t: stop.t - 1, effect: "refused Stop"))
      }
    },
    OtherEvidence(testDescription: "a failed paste after a pause that the store refused", seed: 261) {
      $0.each { s in
        guard let failed = s.log.last(where: { $0.kind == "pasting" }) else { return }
        s.strikes.append(SimStrike(t: failed.t - 1, effect: "refused paused"))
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
      ("a paste that left the box", { $0.eachLaunch { for i in $0.pastes.indices { $0.pastes[i].inBox = false } } }),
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
  case .lateStart: return [currentHook, onThisMac, otherReason, ("no paste", { $0.remove("pasting") })]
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
  case .unsavedStart:
    return [
      noFault, laterFault, noRestart, ("a claude that took its flag", { $0.eachLaunch { $0.refused = false } }),
      ("an sbd that held the session as started", { $0.eachLaunch { $0.startKnown = true } }),
      ("a resume without a transcript", { $0.eachLaunch { $0.flag = "--resume" } }),
      ("a restart before the refused save only", { $0.restarts = [0] }),
      (
        "a restart after the launch only",
        { e in e.restarts = [(e.sessions.values.flatMap(\.history.launches).map(\.began).max() ?? 0) + 1] }
      ),
      (
        "another write that the store refused",
        { $0.each { for i in $0.strikes.indices { $0.strikes[i].effect = "refused INSERT INTO events" } } }
      ),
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

  /// The launch had a prompt, and sbd decided on the paste 20 seconds after claude's start. The store refused another
  /// SessionStart of that claude `refusedStart` milliseconds after the first.
  fileprivate mutating func pasteAfterAPromptsLaunch(refusedStart: Int64) {
    set("started", "prompt", "Do another thing")
    each { s in
      guard let start = s.log.first(where: { $0.kind == "SessionStart" })?.t else { return }
      s.history.launches[0].pastes[0].decided = start + 20_000
      s.strikes.append(SimStrike(t: start + refusedStart, effect: "refused SessionStart"))
    }
  }

  /// The store refused the event of the launch, and sbd decided on the paste just under 10 seconds after claude's start.
  fileprivate mutating func refuseTheLaunch() {
    each { s in
      guard let start = s.log.first(where: { $0.kind == "SessionStart" })?.t else { return }
      s.log.removeAll { $0.kind == "started" }
      s.history.launches[0].pastes[0].decided = start + 9999
      s.strikes.append(SimStrike(t: s.history.launches[0].began, effect: "refused started"))
    }
  }

  /// sbd pasted `text` 5 ms before each stop, and the store refused a `requeued` event `requeuedAfter` milliseconds
  /// after that paste.
  fileprivate mutating func pasteBeforeTheStop(of text: String, requeuedAfter: Int64) {
    each { s in
      let data: JSON = ["text": .string(text), "sent": 0]
      s.strikes += s.log.filter { $0.kind == "stopped" }.map {
        SimStrike(t: $0.t - 5 + requeuedAfter, effect: "refused requeued")
      }
      s.log = s.log.flatMap { $0.kind == "stopped" ? [s.event("pasting", $0.t - 5, id: $0.id - 1, data), $0] : [$0] }
    }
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

  /// A launch's prompt without a `sent` event comes back, and its paste fails. `SessionReplay` then holds it again.
  fileprivate mutating func insertAPromptWhosePasteFailed(before next: String) {
    insert("trust_closed", ["prompt": "Do another thing"], before: next)
    insert("pasting", ["text": "Do another thing"], before: next)
    insert("requeued", ["text": "Do another thing"], before: next)
  }

  /// Takes away every event from the start of the last launch on.
  fileprivate mutating func removeTheLastLaunchsEvents() {
    guard let began = history.launches.last?.began else { return }
    log.removeAll { $0.t >= began }
  }

  /// Makes the store refuse a write at the time of the session's last event of the kind. sbd had then decided what
  /// the event records, when the event's time is later than the decision.
  fileprivate mutating func refuseAtTheLastEvent(_ kind: String, _ effect: String) {
    guard let t = log.last(where: { $0.kind == kind })?.t else { return }
    strikes.append(SimStrike(t: t, effect: effect))
  }

  /// Makes sbd record the session's last stop 5 ms after it ended claude, as when a host answers the signal late.
  fileprivate mutating func recordTheLastStopLate() {
    guard let i = log.lastIndex(where: { $0.kind == "stopped" }) else { return }
    log[i].t += 5
  }

  /// Makes the store refuse the session's last SessionStart, and returns the time of that event.
  fileprivate mutating func refuseStart() -> Int64 {
    let start = log.last { $0.kind == "SessionStart" }!.t
    log.removeAll { $0.kind == "SessionStart" }
    strikes.append(SimStrike(t: start, effect: "refused SessionStart"))
    return start
  }

  fileprivate mutating func move(_ kind: String, to t: Int64) {
    for i in log.indices where log[i].kind == kind { log[i].t = t }
  }

  /// Makes the user's Enter one on text that they changed, and the receipt at `place` the one of that prompt.
  fileprivate mutating func changeTheUsersEnter(at place: Int) {
    for l in history.launches.indices {
      for p in history.launches[l].pastes.indices where history.launches[l].pastes[p].entered?.byUser == true {
        history.launches[l].pastes[p].changed = true
      }
    }
    history.changed.insert(place)
  }

  /// Adds a claude after all others that got the message by paste 5 seconds after its start, and that the user stopped
  /// before it submitted the message.
  fileprivate mutating func addPasteThatTheUserStopped(of token: String) {
    let t = (log.map(\.t) + history.launches.compactMap(\.ended)).max()! + 100_000
    let id = (log.map(\.id).max() ?? 0) + 1
    let (text, pid): (JSON, Int) = (.string("Do \(token)"), 999)
    var paste = SimHistory.Paste(t: t + 5001, text: "Do \(token)", decided: t + 5000, readEmpty: true)
    paste.entered = (t + 5301, false)
    var launch = SimHistory.Launch()
    (launch.flag, launch.pid, launch.began, launch.reported) = ("--resume", pid, t, true)
    (launch.pasted, launch.pastes, launch.unsubmitted) = ([token], [paste], [token])
    (launch.stoppedAt, launch.ended, launch.endScreen) = (t + 9000, t + 9020, .box)
    history.launches.append(launch)
    log += [
      event("resumed", t, id: id), event("SessionStart", t + 500, id: id + 1),
      event("pasting", t + 5000, id: id + 2, ["text": text]), event("delivered", t + 5400, id: id + 3, ["text": text]),
      event("stopped", t + 9000, id: id + 4, ["reason": "asked", "pid": .number(Double(pid))]),
    ]
  }

  /// Adds the paste of another message before the only one. The numbers are milliseconds before sbd decided on that one.
  fileprivate mutating func addPaste(decided before: Int64, recorded: Int64) {
    let (text, t) = ("Do another thing", decided - recorded)
    insert("pasting", ["text": .string(text)], at: t, before: "pasting")
    let paste = SimHistory.Paste(t: t + 1, text: text, decided: decided - before, readEmpty: true)
    history.launches[history.launches.count - 1].pastes.insert(paste, at: 0)
  }
}

/// In each one, sbd dies after a host's tmux started claude and before the store has the launch.
private let unrecordedHostLaunches: [LifecyclePlan] = [
  // Seed 1001797
  LifecyclePlan(
    sessions: 3, hosted: [1, 3], liveCap: 1,
    pace: ClaudePace(seed: 3_956_480_131_573_409_007),
    steps: [
      LifecycleStep(
        action: .show(.box), session: 2, token: 5, fault: .crashAtCommand(1, ran: true), command: "new-session"),
      LifecycleStep(action: .send, session: 3, token: 7),
      LifecycleStep(action: .resume(message: false), session: 1, token: 9, gap: 522),
      LifecycleStep(action: .resume(message: true), session: 1, token: 40),
    ]),
  // Seed 1008975
  LifecyclePlan(
    sessions: 1, hosted: [1],
    pace: ClaudePace(seed: 2_968_748_829_677_308_819),
    steps: [
      LifecycleStep(
        action: .restart, session: 1, token: 2, fault: .crashAtCommand(1, ran: true), command: "paste-buffer"),
      LifecycleStep(action: .resume(message: false), session: 1, token: 4, gap: 425),
      LifecycleStep(action: .resume(message: true), session: 1, token: 7, fault: .crashAtWrite(1)),
      LifecycleStep(action: .waitUntil(seconds: 1), session: 1, token: 14),
      LifecycleStep(action: .advance(milliseconds: 3357), session: 1, token: 15),
    ]),
]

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
    .lostStart, seed: 1_000_084, session: 1, token: 3, cause: .fault(2),
    plan: LifecyclePlan(
      sessions: 1, hosted: [1],
      pace: ClaudePace(
        seed: 7_019_186_004_779_757_275, startMs: 693, submitMs: 144, turnMs: 142203, reliability: 0.8930718333934193,
        hookMs: 13603),
      steps: [
        LifecycleStep(action: .send, session: 1, token: 2, gap: 1834),
        LifecycleStep(action: .waitUntil(seconds: 1), session: 1, token: 3, gap: 5710),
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
    .unrecordedLaunch, seed: 1_001_146, session: 1, token: 46, cause: .fault(0),
    plan: LifecyclePlan(
      sessions: 2, liveCap: 1,
      pace: ClaudePace(seed: 4_079_698_326_248_596_498),
      steps: [
        LifecycleStep(action: .send, session: 2, token: 15, fault: .crashAtWrite(3)),
        LifecycleStep(action: .resume(message: true), session: 1, token: 46),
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
    .lateEnd, seed: 1573, session: 1, token: 37, cause: .step(2),
    plan: LifecyclePlan(
      sessions: 1, hosted: [1],
      pace: ClaudePace(
        seed: 2_569_848_579_992_143_636, startMs: 5212, submitMs: 236, turnMs: 181535, reliability: 0.8589371919186628,
        hookMs: 7719),
      steps: [
        LifecycleStep(action: .waitUntil(seconds: 1), session: 1, token: 29, gap: 8198),
        LifecycleStep(action: .waitUntil(seconds: 1), session: 1, token: 37, gap: 880),
        LifecycleStep(action: .stop, session: 1, token: 50, gap: 204),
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
    .lateStart, seed: 1557, session: 1, token: 3, cause: .step(5),
    plan: LifecyclePlan(
      sessions: 1, hosted: [1],
      pace: ClaudePace(
        seed: 18_208_937_961_356_543_785, startMs: 28104, submitMs: 705, turnMs: 154248, reliability: 0.911955652826989,
        hookMs: 28992),
      steps: [
        LifecycleStep(action: .restart, session: 1, token: 1, gap: 7697),
        LifecycleStep(action: .send, session: 1, token: 3),
        LifecycleStep(action: .show(.box), session: 1, token: 4, gap: 2531),
        LifecycleStep(action: .undone, session: 1, token: 5, gap: 3130),
        LifecycleStep(action: .show(.box), session: 1, token: 6, gap: 12844),
        LifecycleStep(action: .stop, session: 1, token: 8, gap: 4889),
        LifecycleStep(action: .resume(message: false), session: 1, token: 9, gap: 483),
        LifecycleStep(action: .resume(message: true), session: 1, token: 10, gap: 5017),
        LifecycleStep(action: .stop, session: 1, token: 25),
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
  KnownSequence(
    .unsavedStart, seed: 2_000_397, session: 2, token: 36, cause: .fault(0),
    plan: LifecyclePlan(
      sessions: 2,
      pace: ClaudePace(
        seed: 17_319_334_396_648_448_870, startMs: 500, submitMs: 500, turnMs: 500, reliability: 1.0, hookMs: 0),
      steps: [
        LifecycleStep(action: .send, session: 2, token: 2, fault: .refuseWrites(first: 2, count: 1)),
        LifecycleStep(action: .send, session: 2, token: 16, gap: 6000),
        LifecycleStep(action: .stop, session: 2, token: 24),
        LifecycleStep(action: .send, session: 2, token: 30, fault: .crashAtCommand(1, ran: false)),
        LifecycleStep(action: .send, session: 2, token: 36),
      ])),
]
