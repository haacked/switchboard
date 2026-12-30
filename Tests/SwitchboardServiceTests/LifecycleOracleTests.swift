import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

extension LifecycleRun {
  fileprivate func newestSend(_ id: String, queued: [String]) -> Int64 {
    newestSend(id, queued: queued, in: events(id))
  }
}

/// What the checks of a run count as a violation, and what they excuse.
@Suite(.timeLimit(.minutes(2))) struct LifecycleOracleTests {
  let first = MessageToken.text(1)
  let second = MessageToken.text(2)

  /// A send whose claude reported its start and works on an earlier message, so sbd holds the second one.
  private func holding(_ run: LifecycleRun) {
    run.perform([
      LifecycleStep(.send, 1), LifecycleStep(.reportStart), LifecycleStep(.submit), LifecycleStep(.send, 4),
    ])
    #expect(run.queued("s1") == ["Do \(MessageToken.text(4))"])
  }

  @Test func aRunWithoutFaultsBreaksNoProperty() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      holding(run)
      #expect(run.finish() == [])
      #expect(run.world.history["s1"]?.received == [MessageToken.text(1), MessageToken.text(4)])
      #expect(sim.harnessErrors == [])
    }
  }

  @Test func aMessageThatLeavesTheQueueUnsentIsLostAndDiffersFromTheReplay() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      holding(run)
      let service = run.service!
      service.queue.sync { service.entries["s1"]!.pending = [] }
      let found = run.check()
      #expect(found.map(\.property) == [.lost, .restart])
      #expect(found.first?.token == MessageToken.text(4))
    }
  }

  @Test func aWaitThatClosesWithoutItsMessageLosesIt() throws {
    for closes in [false, true] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun.idle(sim)
        defer { run.close() }
        run.perform([LifecycleStep(.waitUntil(seconds: 100_000), 2)])
        let service = run.service!
        try service.queue.sync {
          let wait = try #require(service.entries["s1"]?.session.waits?.first)
          if closes { try service.closeWait("s1", wait, acted: true, extra: [:]) }
        }
        #expect(run.check().map(\.property) == (closes ? [.lost] : []))
      }
    }
  }

  /// A start of the wait that failed leaves a `sent` event, and the wait stays open.
  @Test func onlyAnOpenWaitOfADoneSessionOwesNoMessage() throws {
    for (done, closes) in [(true, false), (false, false), (true, true)] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun.idle(sim)
        defer { run.close() }
        run.perform([LifecycleStep(.waitUntil(seconds: 100_000), 2)] + (done ? [LifecycleStep(.done)] : []))
        let service = run.service!
        try service.queue.sync {
          let wait = try #require(service.entries["s1"]?.session.waits?.first)
          if closes { try service.closeWait("s1", wait, acted: true, extra: [:]) }
          _ = try service.store.append(
            Event(session: "s1", t: sim.now, kind: "sent", data: ["text": .string("Your note: \(second)")]))
        }
        let isExcused = done && !closes
        #expect(run.check().contains { $0.property == .lost } == !isExcused)
        #expect(run.tally["wait that a done session keeps"] == (isExcused ? 1 : nil))
      }
    }
  }

  /// A refused write leaves an event only in memory on purpose, so only the outcomes count then.
  @Test func aRefusedWriteEndsTheComparisonWithTheReplay() throws {
    for refuses in [false, true] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun(sim)
        defer { run.close() }
        holding(run)
        run.world.faults.during(refuses ? .refuseWrites(first: 1, count: 1) : nil) {
          #expect(run.sendsToFirst(MessageToken.text(5)) != refuses)
        }
        let service = run.service!
        service.queue.sync { service.entries["s1"]!.pending = [] }
        let found = Set(run.check().map(\.property))
        #expect(found == (refuses ? [.lost] : [.lost, .restart]))
      }
    }
  }

  /// The user presses Enter on the text of a message in the prompt box, and claude submits it. Then claude submits
  /// the message once more. With `waits`, a third copy waits for claude.
  private func receivesTwice(_ run: LifecycleRun, changes: Bool, waits: Bool = false) {
    #expect(run.sendsToFirst(first))
    run.messages[first] = SimMessage(token: first, session: "s1", reply: .accepted)
    run.claude("s1") { claude in
      run.world.reportStart(claude)
      claude.launchPrompt = nil
      claude.box = "Do \(first)"
      if changes { claude.box += LifecycleRun.draft }
      run.world.pressEnter(claude, byUser: true)
      run.world.submit(claude)
      run.world.endTurn(claude)
      claude.entered.append(SimPrompt(text: "Do \(first)"))
      run.world.submit(claude)
      if waits { claude.entered.append(SimPrompt(text: "Do \(first)")) }
    }
  }

  /// docs/sessions.md, for a session on a host: "If you change the text before you press Enter, `sbd` pastes the
  /// original message too."
  @Test func onlyTextThatTheUserChangedOnTheHostMayArriveAgain() throws {
    for (hosted, changes) in [(true, true), (true, false), (false, true)] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun(sim, hosted: hosted ? [1] : [])
        defer { run.close() }
        receivesTwice(run, changes: changes)
        #expect(run.check().map(\.property) == (hosted && changes ? [] : [.twice]))
        #expect(run.tally["text that the user changed"] == (hosted && changes ? 1 : nil))
      }
    }
  }

  @Test func aThirdCopyOfTextThatTheUserChangedIsAViolation() throws {
    for waits in [true, false] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun(sim, hosted: [1])
        defer { run.close() }
        receivesTwice(run, changes: true, waits: waits)
        #expect(run.check().map(\.property) == (waits ? [.twice] : []))
      }
    }
  }

  /// Two pastes that sbd's own mistake left in the box are not a change by the user.
  @Test func textThatSbdPastedTwiceOnTheHostIsAViolation() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      run.messages[second] = SimMessage(token: second, session: "s1", reply: .accepted)
      run.claude("s1") { claude in
        claude.box = "Do \(second)Do \(second)"
        run.world.pressEnter(claude, byUser: true)
        run.world.submit(claude)
      }
      #expect(run.check().map(\.property) == [.twice])
      #expect(run.tally["text that the user changed"] == nil)
    }
  }

  /// The user takes the message away only when sbd's own Enter then finds the box empty.
  @Test func textThatTheUserClearsBeforeItsEnterIsTheUsersToLose() throws {
    for enters in [true, false] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun.idle(sim)
        defer { run.close() }
        run.messages[second] = SimMessage(token: second, session: "s1", reply: .accepted)
        run.claude("s1") { claude in
          claude.box = "Do \(second)"
          run.world.clearBox(claude)
          if enters { run.world.pressEnter(claude) }
        }
        #expect(run.check().map(\.property) == (enters ? [] : [.lost]))
      }
    }
  }

  @Test func aMessageThatClaudeSubmitsTwiceIsAViolation() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      #expect(run.sendsToFirst(first))
      run.messages[first] = SimMessage(token: first, session: "s1", reply: .refused)
      run.claude("s1") { claude in
        run.world.reportStart(claude)
        run.world.submit(claude)
        claude.entered.append(SimPrompt(text: "Do \(first)"))
        run.world.endTurn(claude)
        run.world.submit(claude)
      }
      #expect(run.check().map(\.property) == [.twice])
    }
  }

  @Test func aQueueThatNothingWillStartIsAViolation() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      holding(run)
      run.claude("s1") { run.world.end($0, reports: true) }
      #expect(run.check().map(\.property) == [.stuck])
      run.paused["s1"] = .yes
      #expect(run.check().map(\.property) == [.stuck])
      run.perform([LifecycleStep(.pause(message: false))])
      #expect(run.check() == [])
    }
  }

  /// An idle claude whose prompt box holds a message that sbd recorded as delivered, as after a paste without its Enter.
  private func leftInTheBox(_ sim: Simulation) throws -> LifecycleRun {
    let run = try LifecycleRun.idle(sim)
    run.perform([LifecycleStep(.send, 2)])
    run.advance(seconds: 1)
    let claude = run.world.claude("s1")!
    #expect(claude.entered.map(\.text) == ["Do \(second)"])
    claude.box = claude.entered.removeFirst().text
    #expect(run.events("s1").last { $0.kind == "delivered" }?.data["text"]?.string == "Do \(second)")
    return run
  }

  @Test func aDeliveredMessageThatStaysInThePromptBoxIsLostAndHoldsBackNoOther() throws {
    try Simulation.onItsThread { sim in
      let run = try leftInTheBox(sim)
      defer { run.close() }
      run.perform([
        LifecycleStep(.advance(milliseconds: 60_000)), LifecycleStep(.send, 4),
      ])
      let found = run.finish()
      #expect(found.map(\.property) == [.lost, .stuck])
      #expect(found.map(\.token) == [second, MessageToken.text(4)])
      #expect(sim.harnessErrors == [])
    }
  }

  @Test func aMessageThatWaitsBehindItsOwnTextOrADraftIsExcused() {
    let claude = SimClaude(pid: 1, session: "s1", conversation: "c", launch: 1, screen: .box, launchPrompt: nil)
    claude.box = "Do \(first)"
    #expect(excused([], message: "Do \(first)", live: claude))
    #expect(!excused([], message: "Do \(second)", live: claude))
    #expect(excused([], message: "Do \(second)", live: claude, waiting: [first]))
    claude.box += "Do \(MessageToken.text(3))"
    #expect(!excused([], message: "Do \(second)", live: claude, waiting: [first]))
    // The default text of a resume has no token.
    claude.box = "Switchboard: You were paused by the user. Continue where you left off."
    #expect(!excused([], message: "Do \(second)", live: claude))
    claude.box += LifecycleRun.draft
    #expect(excused([], message: "Do \(second)", live: claude))
  }

  /// tmux refuses the Enter of the first message, so its text stays in the box and the message goes back to the queue.
  @Test func aMessageBehindAnotherWhoseTextIsInThePromptBoxIsExcused() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idle(sim)
      defer { run.close() }
      run.perform([
        LifecycleStep(.send, 2, .failTmux(6)), LifecycleStep(.send, 3), LifecycleStep(.advance(milliseconds: 5000)),
      ])
      #expect(run.events("s1").contains { $0.kind == "requeued" })
      #expect(run.world.claude("s1")?.box == "Do \(second)")
      #expect(run.queued("s1").count == 2)
      #expect(run.finish() == [])
      #expect(sim.harnessErrors == [])
    }
  }

  @Test func aMessageWaitsForTheUsersDraft() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idle(sim)
      defer { run.close() }
      run.perform([
        LifecycleStep(.typeDraft), LifecycleStep(.send, 3), LifecycleStep(.send, 4),
        LifecycleStep(.advance(milliseconds: 5000)),
      ])
      #expect(run.queued("s1").count == 2)
      #expect(run.check() == [])
      #expect(run.tally["queue screen"] == 2)
      #expect(run.finish() == [])
      #expect(run.world.history["s1"]?.received == [first, MessageToken.text(3), MessageToken.text(4)])
      #expect(sim.harnessErrors == [])
    }
  }

  @Test func aPromptThatSbdSawUnderATrustDialogGoesBackToTheQueue() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      run.perform([
        LifecycleStep(.show(.trust)), LifecycleStep(.send, 2), LifecycleStep(.tick),
        LifecycleStep(.advance(milliseconds: 5000)), LifecycleStep(.tick),
      ])
      #expect(run.world.history["s1"]?.launches[0].trustRead == true)
      run.perform([
        LifecycleStep(.exit(reports: false)), LifecycleStep(.tick),
      ])
      #expect(run.finish() == [])
      #expect(run.queued("s1") == ["Do \(second)"])
      #expect(run.tally["queue startupExit"] != nil)
      #expect(run.documentedLosses == [])
      #expect(sim.harnessErrors == [])
    }
  }

  @Test(arguments: SimScreen.allCases) func onlyAClaudeAtAScreenOfTheUserKeepsItsPrompt(_ screen: SimScreen) {
    let claude = SimClaude(pid: 1, session: "s1", conversation: "c", launch: 1, screen: screen, launchPrompt: first)
    claude.box = second
    #expect(claude.awaitsTheUser == (screen == .box ? [] : [first]))
  }

  @Test func aReceivedMessageThatWaitsAgainIsAViolation() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idle(sim)
      defer { run.close() }
      run.messages[first] = SimMessage(token: first, session: "s1", reply: .accepted)
      run.world.claude("s1")!.box = "Do \(first)"
      #expect(run.check().map(\.property) == [.twice])
    }
  }

  @Test func onlyAPasteFromBeforeARestartLeavesItsMessageToTheUser() throws {
    for (pastes, restarts) in [(true, true), (true, false), (false, true)] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun(sim)
        defer { run.close() }
        run.messages[second] = SimMessage(token: second, session: "s1", reply: .accepted)
        let service = run.service!
        let text: JSON = ["text": .string("Do \(second)")]
        if pastes { _ = try service.store.append(Event(session: "s1", t: sim.now, kind: "pasting", data: text)) }
        // This makes a time between the two events that counts as a restart. A real one would settle the paste.
        if restarts { run.noteRestart() }
        _ = try service.store.append(Event(session: "s1", t: sim.now, kind: "delivery_unknown", data: text))
        #expect(run.check().contains { $0.property == .lost } == !(pastes && restarts))
      }
    }
  }

  // MARK: The user's pauses

  /// The harness's view of the pause after a resume with the fault, and what the resume answered.
  private func resumeAPause(
    _ fault: LifecycleFault, _ check: @escaping @Sendable (LifecycleRun) -> Void
  ) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idle(sim)
      defer { run.close() }
      run.perform([
        LifecycleStep(.exit(reports: true)), LifecycleStep(.tick), LifecycleStep(.pause(message: false)),
        LifecycleStep(.send, 6), LifecycleStep(.resume(message: true), 7, fault),
      ])
      check(run)
      #expect(sim.harnessErrors == [])
    }
  }

  private func showsPause(_ run: LifecycleRun) -> Bool {
    run.service!.queue.sync { run.service!.entries["s1"]!.session.pause != nil }
  }

  @Test func aResumeWhoseStartFailsEndsThePauseAndKeepsItsMessage() throws {
    nonisolated(unsafe) var failed = 0
    for command in 1...16 {
      try resumeAPause(.failTmux(command)) { run in
        #expect(run.paused["s1"] == .no)
        #expect(run.messages[MessageToken.text(7)]?.reply == .accepted)
        if run.world.claude("s1") == nil { failed += 1 }
        #expect(run.finish() == [])
        #expect(run.tally["queue paused"] == nil)
        #expect(run.world.history["s1"]?.received == [first, MessageToken.text(7), MessageToken.text(6)])
      }
    }
    #expect(failed > 0)
  }

  @Test func aResumeWhoseMessageTheStoreRefusesKeepsThePause() throws {
    nonisolated(unsafe) var kept = 0
    for write in 1...8 {
      try resumeAPause(.refuseWrites(first: write, count: 8)) { run in
        let canKeep = run.world.faults.refused.contains(where: SimFaults.canKeepPause)
        let shows = showsPause(run)
        if shows {
          kept += 1
          #expect(run.paused["s1"] == .unknown)
        } else if !canKeep {
          #expect(run.paused["s1"] == .no)
        }
        #expect(run.finish() == [])
        #expect((run.tally["queue paused"] != nil) == shows)
      }
    }
    #expect(kept > 0)
  }

  @Test func aResumeAcceptsTheMessageOfThePause() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idle(sim)
      defer { run.close() }
      run.perform([
        LifecycleStep(.pause(message: true), 2),
        LifecycleStep(.resume(message: false)),
      ])
      #expect(run.messages[second]?.reply == .accepted)
      #expect(run.finish() == [])
      #expect(run.world.history["s1"]?.received == [first, second])
    }
  }

  // MARK: What sbd can know of an end

  /// A claude that ended at a startup screen before it reported its start.
  private func endedAtStart(_ sim: Simulation, _ screen: SimScreen = .unknown) throws -> LifecycleRun {
    let run = try LifecycleRun(sim)
    run.perform([
      LifecycleStep(.show(screen)), LifecycleStep(.open),
    ])
    #expect(run.world.claude("s1")?.screen == screen)
    return run
  }

  @Test func onlyAListOfThePanesOrAStopShowsAnEnd() throws {
    try Simulation.onItsThread { sim in
      let run = try endedAtStart(sim)
      defer { run.close() }
      let seen = { run.world.history["s1"]!.launches[0].endSeen }
      run.world.end(run.world.claude("s1")!, reports: false)
      _ = run.world.mac.processTable()
      #expect(seen() == nil)
      run.tick()
      #expect(seen() != nil)
    }
    try Simulation.onItsThread { sim in
      let run = try endedAtStart(sim)
      defer { run.close() }
      run.tick()
      let asked = sim.now
      #expect(run.world.history["s1"]!.launches[0].endSeen == nil)
      run.perform([LifecycleStep(.stop)])
      #expect(run.world.history["s1"]!.launches[0].endSeen! >= asked)
    }
  }

  @Test func onlyAMessageThatWasSentCountsAsTheNewest() throws {
    try Simulation.onItsThread { sim in
      let run = try endedAtStart(sim)
      defer { run.close() }
      run.perform([LifecycleStep(.send, 3)])
      let sent = run.events("s1").last { $0.kind == "sent" }!.t
      #expect(run.newestSend("s1", queued: []) == sent)
      run.perform([
        LifecycleStep(.send, 4, .refuseWrites(first: 1, count: 50))
      ])
      #expect(run.messages[MessageToken.text(4)]?.reply == .refused)
      #expect(run.newestSend("s1", queued: []) == sent)

      // A repeat of a message, as a pause records it.
      let again: JSON = ["text": .string("Do \(MessageToken.text(3))"), "resends": 1]
      _ = try run.service!.store.append(Event(session: "s1", t: sent + 100, kind: "sent", data: again))
      #expect(run.newestSend("s1", queued: []) == sent)

      var lost = SimMessage(token: MessageToken.text(5), session: "s1", reply: .unknown)
      run.messages[lost.token] = lost
      #expect(run.newestSend("s1", queued: []) == sent)
      #expect(run.newestSend("s1", queued: ["Do \(lost.token)"]) == .max)
      lost.accept(at: sent + 200)
      run.messages[lost.token] = lost
      #expect(run.newestSend("s1", queued: []) == sent + 200)
    }
  }

  @Test func thePromptOfAResumeWasSentBeforeItsLaunch() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      run.perform([LifecycleStep(.resume(message: true), 1)])
      #expect(!run.events("s1").contains { $0.kind == "sent" })
      #expect(run.newestSend("s1", queued: ["Go on \(first)"]) == 0)
      #expect(run.newestSend("s1", queued: ["Go on \(second)"]) == .max)
    }
  }

  // MARK: The documented loss

  @Test func aPromptOfAClaudeThatEndedBeforeItsStartIsADocumentedLoss() throws {
    for reported in [false, true] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun(sim)
        defer { run.close() }
        run.perform([LifecycleStep(.send, 1)])
        if reported { run.perform([LifecycleStep(.reportStart)]) }
        run.perform([LifecycleStep(.exit(reports: false))])
        #expect(run.finish().map(\.property) == (reported ? [.lost] : []))
        #expect(run.documentedLosses == (reported ? [] : [first]))
      }
    }
  }

  /// The prompt goes back to the queue before sbd stops a claude for a pause.
  @Test func aPauseBeforeTheStartKeepsThePrompt() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      run.perform([
        LifecycleStep(.send, 1), LifecycleStep(.tick), LifecycleStep(.pause(message: false)),
        LifecycleStep(.advance(milliseconds: 5000)), LifecycleStep(.tick), LifecycleStep(.advance(milliseconds: 5000)),
      ])
      let launch = run.world.history["s1"]!.launches[0]
      let stop = run.events("s1").first { $0.kind == "stopped" }
      #expect(stop?.data["reason"]?.string == "paused")
      #expect(stop?.data["pid"]?.int == launch.pid)
      #expect(run.queued("s1") == ["Do \(first)"])
      run.perform([LifecycleStep(.resume(message: false))])
      #expect(run.finish() == [])
      #expect(run.documentedLosses == [])
      #expect(run.world.history["s1"]?.received == [first])
      #expect(sim.harnessErrors == [])
    }
  }

  /// docs/sessions.md: sbd reports a screen that it can't read after 30 seconds, and "a pause that stops claude there
  /// doesn't hold that prompt for the resume".
  @Test(arguments: [("aReportedScreen", 45_000, 0), ("tooEarly", 5000, 0), ("readAgain", 45_000, 5000)])
  func onlyAPauseAtAScreenThatSbdReportedLosesThePrompt(_ name: String, _ shown: Int, _ box: Int) throws {
    var plan = LifecyclePlan(
      sessions: 1, pace: ClaudePace(seed: 1, startMs: 100_000),
      steps: [
        LifecycleStep(.pause(message: false)), LifecycleStep(.show(.unknown)), LifecycleStep(.resume(message: true), 1),
        LifecycleStep(.advance(milliseconds: shown)), LifecycleStep(.show(.box)),
        LifecycleStep(.advance(milliseconds: box)), LifecycleStep(.pause(message: true), 2),
        LifecycleStep(.resume(message: false)),
      ])
    plan.steps[6].gap = 1000
    let outcome = try LifecycleOutcome.of(plan)
    #expect(outcome.harnessErrors == [])
    #expect(outcome.violations == [], "\(outcome.report)")
    #expect(outcome.documentedLosses == (name == "aReportedScreen" ? 1 : 0), "\(outcome.report)")
  }

  @Test func onlyAPromptThatNoOtherClaudeGotIsADocumentedLoss() {
    let ended = { (prompt: [String], pasted: [String], reported: Bool) in
      SimHistory.Launch(prompt: prompt, pasted: pasted, reported: reported, ended: 90, endScreen: .box)
    }
    let had = ended([first], [], false)
    let lost = { SimHistory(launches: $0).unreadPrompt(first, stoppedForPause: [7]) != nil }
    #expect(lost([had]))
    #expect(lost([ended([], [first], true), had]) == false)
    #expect(!lost([had, ended([], [first], false)]))
    #expect(!lost([ended([], [first], false)]))
    #expect(!lost([had, ended([first], [], true)]))
    #expect(!lost([ended([first], [], true), had]))
    #expect(!lost([ended([second], [], false)]))
    #expect(!lost([had, SimHistory.Launch(prompt: [first])]))
    var trust = had
    trust.endScreen = .trust
    #expect(lost([trust]))
    trust.trustRead = true
    #expect(!lost([trust]))
    var paused = had
    paused.pid = 7
    #expect(!lost([paused]))
    paused.endScreen = .unknown
    #expect(lost([paused]))
  }

  @Test func aCapFullOfClaudesThatOnlyTheUserCanMoveExcusesAQueue() throws {
    for screen in [SimScreen.trust, .box] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun(sim, sessions: 2, liveCap: 1)
        defer { run.close() }
        run.perform([
          LifecycleStep(.show(screen)), LifecycleStep(.open), LifecycleStep(action: .send, session: 2, token: 3),
        ])
        #expect(run.queued("s2").count == 1)
        #expect(run.check().map(\.property) == (screen == .trust ? [] : [.stuck]))
        #expect(run.tally["queue fullCap"] == (screen == .trust ? 1 : nil))
        #expect(sim.harnessErrors == [])
      }
    }
  }

  private func launch(paste: Bool = false, reported: Bool = false, at screen: SimScreen = .box) -> SimHistory.Launch {
    SimHistory.Launch(pasteBegan: paste, reported: reported, ended: 90, endScreen: screen, endSeen: 100)
  }

  private func excused(
    _ launches: [SimHistory.Launch], message: String = "Do it", pause: SimPause = .no, showsPause: Bool = true,
    exitedAtTrust: Bool = false, reportedUnreadable: Bool = false, setupFailed: Bool = false,
    live: SimClaude? = nil, newest: Int64 = 50, capIsStuck: Bool = false, waiting: Set<String> = []
  ) -> Bool {
    LifecycleExcuse.of(
      message, pause: pause, showsPause: showsPause, exitedAtTrust: exitedAtTrust,
      reportedUnreadable: reportedUnreadable, setupFailed: setupFailed,
      history: SimHistory(launches: launches), live: live, newest: newest, capIsStuck: capIsStuck, waiting: waiting)
      != nil
  }

  @Test func anExitRightAfterTheTrustDialogExcusesAQueueWhileSbdKnowsOfIt() {
    var claude = launch(at: .blank)
    claude.ended = 5000
    claude.endSeen = 5010
    #expect(!excused([claude], exitedAtTrust: true))
    claude.trustRead = true
    #expect(excused([claude], exitedAtTrust: true))
    #expect(!excused([claude], exitedAtTrust: false))
    #expect(!excused([claude], exitedAtTrust: true, newest: 5011))
    claude.boxRead = 4000
    #expect(excused([claude], exitedAtTrust: true))
    claude.boxRead = 3999
    #expect(!excused([claude], exitedAtTrust: true))
    claude.boxRead = nil
    claude.reported = true
    #expect(!excused([claude], exitedAtTrust: true))
  }

  /// docs/waits-and-notes.md: "It leaves the start to you when claude exited at the trust, MCP servers, or account
  /// dialog". The message that comes later starts claude.
  @Test func aQueueWaitsForTheUserAfterAnExitAtTheTrustDialog() throws {
    for later in [false, true] {
      let steps: [(LifecycleAction, Int, Int)] = [
        (.send, 1, 0), (.show(.trust), 2, 1032), (.show(.blank), 3, 0), (.stop, 4, 3000),
      ]
      var plan = LifecyclePlan(sessions: 1, pace: ClaudePace(seed: 15_723_564_293_789_449_900), steps: [])
      for (action, token, gap) in steps + (later ? [(.show(.box), 5, 0), (.send, 6, 0)] : []) {
        plan.steps.append(LifecycleStep(action: action, session: 1, token: token, gap: gap))
      }
      let outcome = try LifecycleOutcome.of(plan)
      #expect(outcome.harnessErrors == [])
      #expect(outcome.violations == [], "\(outcome.report)")
      #expect((outcome.tally["queue trustExit"] ?? 0 > 0) == !later, "\(outcome.report)")
    }
  }

  @Test func onlyASessionMarkedDoneMayLeaveOutItsTrustExit() {
    let shown = "claude exited at the folder trust prompt. Open the session to answer it again"
    #expect(LifecycleRun.tellsTrustExit(state: .needsYou, reason: shown, isKnown: true))
    #expect(LifecycleRun.tellsTrustExit(state: .done, reason: "marked done", isKnown: true))
    #expect(!LifecycleRun.tellsTrustExit(state: .needsYou, reason: "give it a first prompt", isKnown: true))
    #expect(!LifecycleRun.tellsTrustExit(state: .done, reason: "marked done", isKnown: false))
  }

  /// A session marked done shows "marked done" and not the exit.
  @Test(arguments: [SimScreen.trust, .blank]) func aDoneSessionKeepsTheExcuseOfItsTrustDialog(_ first: SimScreen) throws
  {
    let plan = LifecyclePlan(
      sessions: 1, pace: ClaudePace(seed: 15_723_564_293_789_449_900),
      steps: [
        LifecycleStep(.send, 1), LifecycleStep(.show(first)), LifecycleStep(.advance(milliseconds: 1032)),
        LifecycleStep(.show(.blank)), LifecycleStep(action: .stop, session: 1, token: 5, gap: 3000),
        LifecycleStep(.done),
      ])
    let outcome = try LifecycleOutcome.of(plan)
    #expect(outcome.harnessErrors == [])
    #expect(outcome.violations == [], "\(outcome.report)")
    #expect((outcome.tally["queue trustExit"] ?? 0 > 0) == (first == .trust), "\(outcome.report)")
  }

  /// sbd reports a screen that it can't read after 30 seconds. A blank screen after that takes nothing back.
  @Test(arguments: [35_000, 5000]) func anExitAfterAReportOfAnUnreadableScreenExcusesAQueue(_ shown: Int) throws {
    let plan = LifecyclePlan(
      sessions: 1, pace: ClaudePace(seed: 1),
      steps: [
        LifecycleStep(.show(.unknown)), LifecycleStep(action: .open, session: 1, token: 2, gap: shown),
        LifecycleStep(action: .waitUntil(seconds: 1), session: 1, token: 3, gap: 2000), LifecycleStep(.show(.blank)),
        LifecycleStep(action: .stop, session: 1, token: 5, gap: 3000),
      ])
    let outcome = try LifecycleOutcome.of(plan)
    #expect(outcome.harnessErrors == [])
    #expect(outcome.violations == [], "\(outcome.report)")
    #expect((outcome.tally["queue startupExit"] ?? 0 > 0) == (shown > 30_000), "\(outcome.report)")
  }

  /// The queue goes on after the next restart, whose connection sets the host up again. So the check after it still
  /// finds each queue that has another cause.
  @Test func aFailedSetupOfTheHostExcusesAQueueUntilTheNextConnection() throws {
    #expect(excused([], setupFailed: true))
    #expect(!excused([], setupFailed: false))
    let outcome = try LifecycleOutcome.of(failedSetup)
    #expect(outcome.harnessErrors == [])
    #expect(outcome.violations == [], "\(outcome.report)")
    #expect(outcome.tally["queue hostSetup"] == 1, "\(outcome.report)")
  }

  private let failedSetup = LifecyclePlan(
    sessions: 3, hosted: [1, 3],
    pace: ClaudePace(
      seed: 7_928_961_909_571_872_335, startMs: 9520, submitMs: 74, turnMs: 191_693, reliability: 0.8889591303757355,
      hookMs: 5901),
    steps: [
      LifecycleStep(
        action: .done, session: 1, token: 16, fault: .loseAnswer(1, ran: true, .timeout), command: "hook setup"),
      LifecycleStep(
        action: .advance(milliseconds: 0), session: 2, token: 18,
        fault: .loseAnswer(1, ran: false, .silence(milliseconds: 8187)), command: "screen read"),
      LifecycleStep(.undone), LifecycleStep(action: .waitUntil(seconds: 1), session: 3, token: 36, gap: 4016),
      LifecycleStep(action: .waitUntil(seconds: 1), session: 1, token: 45, gap: 3245),
    ])

  /// "The next request" sets the host up again. When that setup fails too, the queue waits for the request after it.
  @Test(arguments: [false, true]) func aLaterMessageToTheHostNeedsTheExcuseOnlyWhenItsOwnSetupFails(_ fails: Bool)
    throws
  {
    var plan = failedSetup
    let fault: LifecycleFault? = fails ? .loseAnswer(1, ran: true, .timeout) : nil
    plan.steps.append(
      LifecycleStep(action: .send, session: 1, token: 46, fault: fault, command: fails ? "hook setup" : nil))
    let outcome = try LifecycleOutcome.of(plan)
    #expect(outcome.harnessErrors == [])
    #expect(outcome.violations == [], "\(outcome.report)")
    #expect((outcome.tally["queue hostSetup"] != nil) == fails, "\(outcome.report)")
  }

  /// An sbd that does not try the setup again at a request leaves its queues stuck.
  @Test(arguments: [("s1", true), ("s2", false)])
  func aMessageToTheHostThatTriesNoSetupEndsTheExcuse(_ session: String, _ ends: Bool) throws {
    let plan = failedSetup
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim, sessions: plan.sessions, hosted: plan.hosted)
      defer { run.close() }
      run.world.pace = plan.pace
      run.ticksByItself = true
      run.perform(plan.steps)
      run.settle()
      #expect(run.check() == [])
      #expect(run.tally["queue hostSetup"] == 1)
      run.messages[second] = SimMessage(token: second, session: session, reply: .accepted)
      #expect(run.check().contains { $0.property == .stuck } == ends)
    }
  }

  @Test func aPasteExcusesAQueueOnlyInTheLatestLaunch() {
    #expect(excused([launch(), launch(paste: true)]))
    #expect(!excused([launch(paste: true), launch()]))
    #expect(!excused([launch(paste: true)], newest: 101))
    #expect(!excused([launch(paste: true, reported: true)]))
  }

  @Test(arguments: SimScreen.allCases) func anExitAtAScreenThatOnlyTheUserClearsExcusesAQueue(_ screen: SimScreen) {
    let holds = screen == .trust || screen == .unknown
    #expect(excused([launch(at: screen)]) == holds)
    #expect(!excused([launch(at: screen)], newest: 101))
    #expect(excused([launch(at: screen)], reportedUnreadable: true) == (screen != .box))
    #expect(!excused([launch(at: screen)], reportedUnreadable: true, newest: 101))
  }

  @Test func theOtherExcusesNeedTheirCause() {
    #expect(!excused([]))
    #expect(!excused([launch()]))
    #expect(excused([launch()], pause: .yes))
    #expect(excused([launch()], pause: .unknown))
    #expect(!excused([launch()], pause: .yes, showsPause: false))
    #expect(!excused([launch()], pause: .unknown, showsPause: false))
    #expect(excused([launch()], capIsStuck: true))
    let claude = SimClaude(pid: 1, session: "s1", conversation: "c", launch: 1, screen: .box, launchPrompt: nil)
    #expect(!excused([launch()], live: claude))
    claude.box = LifecycleRun.draft
    #expect(excused([launch()], live: claude))
    claude.box = ""
    claude.screen = .trust
    #expect(excused([launch()], live: claude))
  }

  // MARK: The host

  @Test func onlyAnAnswerShowsAnEndOnTheHost() throws {
    for lost in [true, false] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun.idleOnTheHost(sim)
        defer { run.close() }
        run.world.end(run.world.claude("s1")!, reports: false)
        _ = run.world.mac.processTable()
        run.perform([LifecycleStep(.tick, 9, lost ? .loseAnswer(1, ran: true, .timeout) : nil)])
        #expect(run.world.faults.missed == (lost ? ["pane read"] : []))
        #expect((run.world.history["s1"]!.launches[0].endSeen == nil) == lost)
      }
    }
  }

  /// `RemoteSite.stopClaude` lists the host's panes before it sends the signal, and sbd installs nothing from that list.
  @Test func aStopOnTheHostShowsOnlyTheEndOfItsOwnClaude() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim, sessions: 2, hosted: [1, 2])
      defer { run.close() }
      run.perform([
        LifecycleStep(action: .send, session: 1, token: 1), LifecycleStep(action: .send, session: 2, token: 2),
        LifecycleStep(action: .reportStart, session: 1, token: 9),
        LifecycleStep(action: .reportStart, session: 2, token: 9),
        LifecycleStep(action: .tick, session: 1, token: 9, gap: 1000),
      ])
      let service = try #require(run.service)
      let seen = { (id: String) in run.world.history[id]!.launches[0].endSeen }
      run.world.end(try #require(run.world.claude("s1")), reports: false)
      let pid = try #require(run.world.claude("s2")?.pid)
      try service.queue.sync { try service.stopClaude("s2", pid) }
      #expect(run.world.faults.missed == [])
      #expect(seen("s2") != nil)
      #expect(seen("s1") == nil)
      run.perform([LifecycleStep(action: .tick, session: 1, token: 9, gap: 1000)])
      #expect(seen("s1") != nil)
      #expect(sim.harnessErrors == [])
    }
  }

  /// A read of the panes shows an end only once sbd holds a snapshot that shows it. sbd drops a read whose connection
  /// closed before the caller went on. `Service.install(_:onSite:)` drops one that began before sbd last started a pane
  /// on the host or before the read that sbd holds, and shows a claude as running whose start sbd heard after the read
  /// began. Each of those can happen while the answer is on its way, and after it while the caller waits to install.
  @Test(arguments: [
    ("nothing", false), ("the shell closes", false), ("the shell closes", true), ("sbd starts a pane", false),
    ("sbd starts a pane", true),
    ("sbd takes a later read", false), ("sbd takes a later read", true), ("sbd hears the start", false),
    ("sbd hears the start", true),
  ])
  func aReadOfThePanesShowsAnEndOnlyInTheSnapshotThatSbdHolds(_ change: String, afterTheAnswer: Bool) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim, sessions: 2, hosted: [1, 2])
      defer { run.close() }
      run.perform([
        LifecycleStep(action: .send, session: 1, token: 1), LifecycleStep(action: .send, session: 2, token: 2),
        LifecycleStep(action: .reportStart, session: 1, token: 9),
        LifecycleStep(action: .reportStart, session: 2, token: 9),
        LifecycleStep(action: .tick, session: 1, token: 9, gap: 1000),
      ])
      let service = try #require(run.service)
      let shell = try #require(run.world.link.shell)
      run.world.end(try #require(run.world.claude("s1")), reports: false)
      let changes = {
        run.sbd?.sleep(microseconds: 3_000_000)
        switch change {
        case "the shell closes": shell.close()
        case "sbd starts a pane": service.queue.sync { service.markStarting(Service.paneName("s2", .claude)) }
        case "sbd takes a later read":
          service.queue.sync {
            var later = Service.Snapshot()
            later.taken = sim.now
            service.install(later, onSite: LifecycleWorld.hostKey)
          }
        case "sbd hears the start": service.queue.sync { service.noteStartOnHost("s1") }
        default: break
        }
      }
      if !afterTheAnswer {
        sim.atWait = {
          sim.atWait = nil
          changes()
        }
      }
      nonisolated(unsafe) var read: Service.Snapshot?
      run.world.faults.during(.loseAnswer(1, ran: true, .silence(milliseconds: 2000))) {
        read = try? service.readSnapshot(onSite: LifecycleWorld.hostKey)
      }
      let isLost = change == "the shell closes" && !afterTheAnswer
      #expect((read == nil) == isLost)
      #expect(run.world.link.missed == (isLost ? 1 : 0))
      if afterTheAnswer { changes() }
      let seen = { run.world.history["s1"]!.launches[0].endSeen }
      run.advance(seconds: 1)
      #expect(seen() == nil)
      if let read { service.queue.sync { service.install(read, onSite: LifecycleWorld.hostKey) } }
      let installed = sim.now
      run.advance(seconds: 1)
      #expect(seen() == (change == "nothing" ? installed : nil))
      #expect(sim.harnessErrors == [])
    }
  }

  /// The SessionStart of a host's earlier claude arrives while the answer to a request's read of the panes is on its
  /// way. sbd then shows the claude that ended as running until its next read, and the end counts from that read.
  @Test(arguments: [false, true]) func aLateStartBeforeTheInstallShowsNoEnd(arrives: Bool) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim, sessions: 2, hosted: [1, 2])
      defer { run.close() }
      run.perform([
        LifecycleStep(action: .send, session: 2, token: 2), LifecycleStep(action: .reportStart, session: 2, token: 9),
        LifecycleStep(action: .submit, session: 2, token: 9), LifecycleStep(action: .send, session: 1, token: 1),
        LifecycleStep(action: .reportStart, session: 1, token: 9, delaysHook: true),
        LifecycleStep(action: .exit(reports: false), session: 1, token: 9),
        LifecycleStep(action: .tick, session: 1, token: 9, gap: 1000),
        LifecycleStep(action: .send, session: 1, token: 3),
        LifecycleStep(action: .show(.unknown), session: 1, token: 9),
        LifecycleStep(action: .exit(reports: false), session: 1, token: 9),
      ])
      let service = try #require(run.service)
      let seen = { run.world.history["s1"]?.launches.last?.endSeen }
      let showsDead = {
        service.queue.sync {
          service.siteStates[LifecycleWorld.hostKey]?.snapshot?.panes[Service.paneName("s1", .claude)]?.dead
        }
      }
      try #require(run.world.history["s1"]?.launches.count == 2)
      // The second session is in a turn, so the read of the panes is the send's first command and its only read.
      let asked = sim.now
      nonisolated(unsafe) var waited = false
      sim.atWait = {
        guard !waited else { return }
        waited = true
        if arrives { run.deliverHooks(of: "s1") }
        // sbd holds a host's hook for a moment to put it in order, so the answer takes longer than that.
        run.sbd?.sleep(microseconds: 1_000_000)
      }
      run.perform([LifecycleStep(action: .send, session: 2, token: 4)])
      #expect(waited)
      #expect(showsDead() == !arrives)
      #expect((seen() == nil) == arrives)
      #expect(seen() ?? asked >= asked)
      let ticked = sim.now
      run.perform([LifecycleStep(action: .tick, session: 1, token: 9, gap: 1000)])
      #expect(showsDead() == true)
      #expect(seen() ?? 0 >= (arrives ? ticked : asked))
      #expect(sim.harnessErrors == [])
    }
  }

  @Test func aMessageThatWentBackToTheQueueIsNotLeftToTheUser() throws {
    for goesBack in [true, false] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun(sim)
        defer { run.close() }
        run.messages[second] = SimMessage(token: second, session: "s1", reply: .accepted)
        let text: JSON = ["text": .string("Do \(second)")]
        for kind in ["pasting"] + (goesBack ? ["requeued"] : []) {
          _ = try run.service!.store.append(Event(session: "s1", t: sim.now, kind: kind, data: text))
        }
        run.noteRestart()
        _ = try run.service!.store.append(Event(session: "s1", t: sim.now, kind: "delivery_unknown", data: text))
        #expect(run.check().contains { $0.property == .lost } == goesBack)
      }
    }
  }

  /// `Service.readHost` refuses both requests before they run.
  @Test func aRequestThatDoesNotReachTheHostChangesNoPause() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      run.perform([LifecycleStep(.dropLink()), LifecycleStep(.pause(message: false))])
      #expect(run.paused["s1"] == nil)
      run.perform([
        LifecycleStep(.restoreLink), LifecycleStep(.tick), LifecycleStep(.advance(milliseconds: 5000)),
        LifecycleStep(.tick),
        LifecycleStep(.pause(message: true), 2),
      ])
      #expect(run.paused["s1"] == .yes)
      run.perform([LifecycleStep(.dropLink()), LifecycleStep(.resume(message: true), 3)])
      #expect(run.paused["s1"] == .yes)
      #expect(run.messages[MessageToken.text(3)]?.reply == .refused)
      #expect(run.finish() == [])
      // sbd connects to a host without work only for a request, and refuses that request.
      run.perform([
        LifecycleStep(.resume(message: false)), LifecycleStep(.advance(milliseconds: 1000)), LifecycleStep(.tick),
      ])
      #expect(run.paused["s1"] == .yes)
      run.perform([LifecycleStep(.resume(message: false))])
      #expect(run.paused["s1"] == .no)
      #expect(run.finish() == [])
      #expect(run.world.history["s1"]?.received == [first, second])
      #expect(sim.harnessErrors == [])
    }
  }

  /// Only an answer that went missing, or a host that sbd read meanwhile, leaves the pause in doubt.
  @Test func aRefusedResumeLeavesThePauseInDoubtOnlyWhenItsAnswerWasLost() throws {
    for lost in [true, false] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun.idleOnTheHost(sim)
        defer { run.close() }
        run.perform([LifecycleStep(.pause(message: false)), LifecycleStep(.dropLink()), LifecycleStep(.restoreLink)])
        if lost {
          run.perform([
            LifecycleStep(.resume(message: false)), LifecycleStep(.advance(milliseconds: 1000)), LifecycleStep(.tick),
          ])
          #expect(run.world.link.isRead)
          // The first command asks whether the pane is dead, and sbd goes on without its answer.
          run.perform([LifecycleStep(.resume(message: false), 9, .loseAnswer(2, ran: true, .timeout))])
          #expect(run.world.faults.missed == ["pane read"])
          #expect(run.paused["s1"] == .unknown)
        } else {
          run.perform([LifecycleStep(.resume(message: false)), LifecycleStep(.advance(milliseconds: 1000))])
          #expect(run.world.link.isUp)
          #expect(!run.world.link.isRead)
          run.world.link.drop()
          run.perform([LifecycleStep(.resume(message: false))])
          #expect(run.paused["s1"] == .yes)
        }
        #expect(run.finish() == [])
        #expect(sim.harnessErrors == [])
      }
    }
  }

  @Test func theHostHasALiveCapOfItsOwn() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim, sessions: 3, hosted: [2, 3], liveCap: 1)
      defer { run.close() }
      run.perform([
        LifecycleStep(.show(.trust)), LifecycleStep(.open),
        LifecycleStep(action: .send, session: 2, token: 2), LifecycleStep(action: .send, session: 3, token: 3),
      ])
      #expect(run.world.claude("s1") != nil)
      #expect(run.world.claude("s2") != nil)
      #expect(run.world.claude("s3") == nil)
      // A claude of this Mac at a trust dialog holds no slot of the host.
      #expect(run.check().contains { $0.property == .stuck && $0.session == "s3" })
      #expect(run.finish() == [])
      #expect(sim.harnessErrors == [])
    }
  }

  // MARK: A restart

  /// What a load of sbd changes on the session, in the table of `aRestartKeepsWhatTheUserSet`.
  enum LoadChange: String, CaseIterable, Sendable {
    case nothing, done, pause, waitGone, waitTime, waitAction

    func apply(_ s: inout Session) {
      switch self {
      case .nothing: break
      case .done: s.done.toggle()
      case .pause: s.pause = nil
      case .waitGone: s.waits = nil
      case .waitTime: s.waits![0].until! += 1000
      case .waitAction: s.waits![0].then = .notify
      }
    }
  }

  /// A paused session with one open wait, which nothing changes by itself.
  private func pausedWithAWait(_ run: LifecycleRun) throws {
    run.perform([LifecycleStep(.waitUntil(seconds: 500_000), 3), LifecycleStep(.pause(message: false))])
    let kept = try #require(run.keptState()?["s1"])
    try #require(kept.waits.count == 1 && kept.pause != nil && !kept.done)
  }

  /// `saves` says whether the load also stores its change. With `refuses`, the store refused a write before the
  /// restart, and the check then compares nothing.
  @Test(arguments: LoadChange.allCases, [true, false])
  func aRestartKeepsWhatTheUserSet(_ change: LoadChange, saves: Bool) throws {
    for refuses in [false, true] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun(sim)
        defer { run.close() }
        try pausedWithAWait(run)
        if refuses {
          run.world.faults.during(.refuseWrites(first: 1, count: 1)) {
            #expect(!run.sendsToFirst(MessageToken.text(5)))
          }
        }
        let before = run.keptState()
        #expect((before == nil) == refuses)
        if saves {
          let old = run.service!
          try old.queue.sync {
            var session = old.entries["s1"]!.session
            change.apply(&session)
            try old.store.save(session)
          }
        }
        run.restart()
        if !saves {
          let service = run.service!
          service.queue.sync { change.apply(&service.entries["s1"]!.session) }
        }
        let found = run.restartChanges(since: before)
        #expect(found.map(\.property) == (change == .nothing || refuses ? [] : [.restart]), "\(found)")
        #expect(found.allSatisfy { $0.session == "s1" && $0.token == nil })
        #expect(sim.harnessErrors == [])
      }
    }
  }

  @Test func theWholeEndingKeepsWhatTheUserSet() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      try pausedWithAWait(run)
      #expect(run.finish() == [])
      #expect(sim.harnessErrors == [])
    }
  }

  /// A load that changes a session and stores the change leaves memory and store equal, so only the comparison across
  /// the restart finds it. The job changes the store while the ending's restart has no sbd.
  @Test func theEndingFindsWhatItsRestartChanged() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      try pausedWithAWait(run)
      let store = run.service!.store
      nonisolated(unsafe) var watch: () -> Void = {}
      watch = {
        guard run.sbd == nil else { return sim.send(on: .global(), after: 0.05, owner: nil, watch) }
        do {
          // The hook of the store belongs to the sbd that died.
          store.beforeWrite = nil
          var session = try #require(try store.sessions().first { $0.id == "s1" })
          LoadChange.done.apply(&session)
          try store.save(session)
        } catch {
          Issue.record("\(error)")
        }
      }
      watch()
      let found = run.finish()
      #expect(found.map(\.property) == [.restart], "\(found)")
      #expect(found.first?.detail == "done: false before the restart, true after it")
      #expect(sim.harnessErrors == [])
    }
  }

  /// The wait in memory against the stored one.
  @Test(arguments: LoadChange.allCases, [false, true])
  func aWaitInMemoryEqualsTheStoredOne(_ change: LoadChange, refuses: Bool) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      try pausedWithAWait(run)
      if refuses {
        run.world.faults.during(.refuseWrites(first: 1, count: 1)) { #expect(!run.sendsToFirst(MessageToken.text(5))) }
      }
      let service = run.service!
      service.queue.sync { change.apply(&service.entries["s1"]!.session) }
      let found = run.check().filter { $0.property == .restart }
      #expect(found.isEmpty == (change == .nothing || refuses), "\(found)")
    }
  }

  // MARK: The session that a message reaches

  /// Which claudes submit the message that the user sent to s1.
  @Test(arguments: [
    ([1], SimMessage.Reply.accepted, [String]()), ([2], .accepted, ["s1 lost", "s2 misrouted"]),
    ([1, 2], .accepted, ["s2 misrouted"]), ([2, 3], .accepted, ["s1 lost", "s2 misrouted", "s3 misrouted"]),
    ([1, 2], .refused, ["s2 misrouted"]), ([2], .unknown, ["s2 misrouted"]),
  ])
  func aMessageReachesOnlyItsOwnSession(_ receivers: [Int], reply: SimMessage.Reply, expected: [String]) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim, sessions: 3)
      defer { run.close() }
      let text = "Do \(first)"
      // Each claude starts with a message of its own, which it submits.
      run.perform((1...3).flatMap { [LifecycleStep(action: .send, session: $0, token: 10 + $0)] })
      for n in 1...3 {
        run.claude("s\(n)") { claude in
          run.world.reportStart(claude)
          run.world.submit(claude)
          run.world.endTurn(claude)
          if receivers.contains(n) {
            claude.entered.append(SimPrompt(text: text))
            run.world.submit(claude)
            run.world.endTurn(claude)
          }
        }
      }
      run.messages[first] = SimMessage(token: first, session: "s1", reply: reply)
      if reply == .accepted { run.messages[first]!.accept(at: sim.now) }
      let found = run.check().filter { $0.token == first }.map { "\($0.session) \($0.property)" }
      #expect(found == expected)
      let evidence = LifecycleEvidence(run)
      #expect(run.check().filter { $0.property == .misrouted }.allSatisfy { evidence.known($0) == nil })
    }
  }

  /// Each letter is one prompt with the message that claude submitted, in order: `C` with the user's draft after the
  /// user's Enter, `S` the same text after sbd's Enter, and `O` the original. With `waits`, one more copy waits for
  /// claude. sbd pastes the original again after a `C` on a host, and the user can change that text too. The user can
  /// also type the draft before sbd presses Enter on that paste, which gives an `S`.
  @Test(arguments: [
    ("C", true, false, false), ("CO", true, false, false), ("CCO", true, false, false), ("C", true, true, false),
    ("CC", true, true, false), ("O", true, false, false), ("CC", true, false, false), ("CCC", true, false, false),
    ("OC", true, false, true), ("COC", true, false, true), ("COO", true, false, true), ("OCO", true, false, true),
    ("O", true, true, true), ("CO", true, true, true), ("OC", true, true, true),
    ("C", false, false, false), ("CO", false, false, true), ("OC", false, false, true), ("C", false, true, true),
    ("CC", false, false, true), ("CS", true, false, false), ("CSO", true, false, true), ("CSS", true, false, true),
    ("SC", true, false, true),
  ])
  func aChangedPromptIsNoCopyBeforeAnotherPromptOfItsMessage(
    _ prompts: String, hosted: Bool, waits: Bool, violates: Bool
  ) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim, hosted: hosted ? [1] : [])
      defer { run.close() }
      #expect(run.sendsToFirst(first))
      run.messages[first] = SimMessage(token: first, session: "s1", reply: .accepted)
      run.claude("s1") { claude in
        run.world.reportStart(claude)
        claude.launchPrompt = nil
        for prompt in prompts {
          if prompt != "O" {
            claude.box = "Do \(first)" + LifecycleRun.draft
            run.world.pressEnter(claude, byUser: prompt == "C")
          } else {
            claude.entered.append(SimPrompt(text: "Do \(first)"))
          }
          run.world.submit(claude)
          run.world.endTurn(claude)
        }
        if waits { claude.entered.append(SimPrompt(text: "Do \(first)")) }
      }
      let history = try #require(run.world.history["s1"])
      #expect(history.received.count == prompts.count)
      #expect(history.changed == Set(prompts.enumerated().filter { $0.element == "C" }.map(\.offset)))
      #expect(run.check().filter { $0.token == first }.map(\.property) == (violates ? [.twice] : []))
    }
  }

  // MARK: Copies in one prompt

  /// sbd's text is `copies` times in the box. With `drafts`, the user adds a draft. The user presses Enter, and with
  /// `again` claude then submits the original once more.
  @Test(arguments: [
    (1, false, false, true, false), (1, true, false, true, false), (1, true, true, true, false),
    (2, false, false, true, true), (2, true, false, true, true), (2, true, true, true, true),
    (3, true, false, true, true), (2, true, false, false, true), (1, true, true, false, true),
  ])
  func onePromptHoldsAMessageOnce(_ copies: Int, drafts: Bool, again: Bool, hosted: Bool, violates: Bool) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim, hosted: hosted ? [1] : [])
      defer { run.close() }
      #expect(run.sendsToFirst(first))
      run.messages[first] = SimMessage(token: first, session: "s1", reply: .accepted)
      run.claude("s1") { claude in
        run.world.reportStart(claude)
        claude.launchPrompt = nil
        claude.box = String(repeating: "Do \(first)", count: copies) + (drafts ? LifecycleRun.draft : "")
        run.world.pressEnter(claude, byUser: true)
        run.world.submit(claude)
        run.world.endTurn(claude)
        if again {
          claude.entered.append(SimPrompt(text: "Do \(first)"))
          run.world.submit(claude)
        }
      }
      let found = run.check().filter { $0.token == first }
      #expect(found.map(\.property) == (violates ? [.twice] : []))
      // The row with one copy has a second receipt, which the user did not change.
      #expect(
        found.map(\.detail)
          == (violates ? [copies > 1 ? "one prompt held it \(copies) times" : "received 2 times"] : []))
    }
  }

  /// Holds for these seeds. Others also fail when a host's hooks arrive late or a startup dialog is answered.
  /// sbd counts a message as delivered once it pressed Enter. A claude that ends or gets stopped before it submits the
  /// message, such as during a long turn, takes the message with it.
  @Test func theseSeedsWithoutFaultsOnlyLoseWhatAClaudeHadNotSubmitted() throws {
    let known = ["was stopped", "ended"].map { "claude had it and \($0) before it submitted it" }
    for seed in UInt64(30_000)..<30_050 {
      var plan = LifecyclePlan(seed: seed)
      plan.clear()
      let outcome = try LifecycleOutcome.of(plan)
      #expect(outcome.harnessErrors == [], "seed \(seed)")
      #expect(outcome.effects == [], "seed \(seed)")
      #expect(outcome.patterns.filter { !known.contains($0.finding) } == [], "seed \(seed)")
    }
  }
}
