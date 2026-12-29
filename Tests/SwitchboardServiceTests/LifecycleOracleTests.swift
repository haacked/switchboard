import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// What the checks of a run count as a violation, and what they excuse.
@Suite(.timeLimit(.minutes(2))) struct LifecycleOracleTests {
  let first = MessageToken.text(1)
  let second = MessageToken.text(2)

  /// A send whose claude reported its start and works on an earlier message, so sbd holds the second one.
  private func holding(_ run: LifecycleRun) {
    run.perform([
      LifecycleStep(action: .send, session: 1, token: 1), LifecycleStep(action: .reportStart, session: 1, token: 2),
      LifecycleStep(action: .submit, session: 1, token: 3), LifecycleStep(action: .send, session: 1, token: 4),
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
        run.perform([LifecycleStep(action: .waitUntil(seconds: 100_000), session: 1, token: 2)])
        let service = run.service!
        try service.queue.sync {
          let wait = try #require(service.entries["s1"]?.session.waits?.first)
          if closes { try service.closeWait("s1", wait, acted: true, extra: [:]) }
        }
        #expect(run.check().map(\.property) == (closes ? [.lost] : []))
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

  /// docs/sessions.md, for a session on a host: "If you change the text before you press Enter, `sbd` pastes the
  /// original message too."
  @Test func onlyTextThatTheUserChangedOnTheHostMayArriveAgain() throws {
    for (hosted, changes) in [(true, true), (true, false), (false, true)] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun(sim, hosted: hosted ? [1] : [])
        defer { run.close() }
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
          claude.entered.append("Do \(first)")
          run.world.submit(claude)
        }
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
        #expect(run.sendsToFirst(first))
        run.messages[first] = SimMessage(token: first, session: "s1", reply: .accepted)
        run.claude("s1") { claude in
          run.world.reportStart(claude)
          claude.launchPrompt = nil
          claude.box = "Do \(first)" + LifecycleRun.draft
          run.world.pressEnter(claude, byUser: true)
          run.world.submit(claude)
          run.world.endTurn(claude)
          claude.entered.append("Do \(first)")
          run.world.submit(claude)
          if waits { claude.entered.append("Do \(first)") }
        }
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
        claude.entered.append("Do \(first)")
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
      run.perform([LifecycleStep(action: .pause(message: false), session: 1, token: 5)])
      #expect(run.check() == [])
    }
  }

  /// An idle claude whose prompt box holds a message that sbd recorded as delivered, as after a paste without its Enter.
  private func leftInTheBox(_ sim: Simulation) throws -> LifecycleRun {
    let run = try LifecycleRun.idle(sim)
    run.perform([LifecycleStep(action: .send, session: 1, token: 2)])
    run.advance(seconds: 1)
    let claude = run.world.claude("s1")!
    #expect(claude.entered == ["Do \(second)"])
    claude.box = claude.entered.removeFirst()
    #expect(run.events("s1").last { $0.kind == "delivered" }?.data["text"]?.string == "Do \(second)")
    return run
  }

  @Test func aDeliveredMessageThatStaysInThePromptBoxIsLostAndHoldsBackNoOther() throws {
    try Simulation.onItsThread { sim in
      let run = try leftInTheBox(sim)
      defer { run.close() }
      run.perform([
        LifecycleStep(action: .advance(milliseconds: 60_000), session: 1, token: 3),
        LifecycleStep(action: .send, session: 1, token: 4),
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
        LifecycleStep(action: .send, session: 1, token: 2, fault: .failTmux(6)),
        LifecycleStep(action: .send, session: 1, token: 3),
        LifecycleStep(action: .advance(milliseconds: 5000), session: 1, token: 4),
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
        LifecycleStep(action: .typeDraft, session: 1, token: 2), LifecycleStep(action: .send, session: 1, token: 3),
        LifecycleStep(action: .send, session: 1, token: 4),
        LifecycleStep(action: .advance(milliseconds: 5000), session: 1, token: 5),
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
        LifecycleStep(action: .show(.trust), session: 1, token: 1), LifecycleStep(action: .send, session: 1, token: 2),
        LifecycleStep(action: .tick, session: 1, token: 3),
        LifecycleStep(action: .advance(milliseconds: 5000), session: 1, token: 4),
        LifecycleStep(action: .tick, session: 1, token: 5),
      ])
      #expect(run.world.history["s1"]?.launches[0].trustRead == true)
      run.perform([
        LifecycleStep(action: .exit(reports: false), session: 1, token: 6),
        LifecycleStep(action: .tick, session: 1, token: 7),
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
    _ fault: LifecycleFault, _ check: @escaping @Sendable (LifecycleRun, _ refusals: [String]) -> Void
  ) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idle(sim)
      defer { run.close() }
      run.perform([
        LifecycleStep(action: .exit(reports: true), session: 1, token: 3),
        LifecycleStep(action: .tick, session: 1, token: 4),
        LifecycleStep(action: .pause(message: false), session: 1, token: 5),
        LifecycleStep(action: .send, session: 1, token: 6),
        LifecycleStep(action: .resume(message: true), session: 1, token: 7, fault: fault),
      ])
      check(run, run.world.faults.refused)
      #expect(sim.harnessErrors == [])
    }
  }

  private func showsPause(_ run: LifecycleRun) -> Bool {
    run.service!.queue.sync { run.service!.entries["s1"]!.session.pause != nil }
  }

  @Test func aResumeWhoseStartFailsEndsThePauseAndKeepsItsMessage() throws {
    nonisolated(unsafe) var failed = 0
    for command in 1...16 {
      try resumeAPause(.failTmux(command)) { run, _ in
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
      try resumeAPause(.refuseWrites(first: write, count: 8)) { run, refusals in
        let canKeep = refusals.contains(where: SimFaults.canKeepPause)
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
        LifecycleStep(action: .pause(message: true), session: 1, token: 2),
        LifecycleStep(action: .resume(message: false), session: 1, token: 3),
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
      LifecycleStep(action: .show(screen), session: 1, token: 1), LifecycleStep(action: .open, session: 1, token: 2),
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
      run.perform([LifecycleStep(action: .stop, session: 1, token: 3)])
      #expect(run.world.history["s1"]!.launches[0].endSeen! >= asked)
    }
  }

  @Test func onlyAMessageThatWasSentCountsAsTheNewest() throws {
    try Simulation.onItsThread { sim in
      let run = try endedAtStart(sim)
      defer { run.close() }
      run.perform([LifecycleStep(action: .send, session: 1, token: 3)])
      let sent = run.events("s1").last { $0.kind == "sent" }!.t
      #expect(run.newestSend("s1", queued: []) == sent)
      run.perform([
        LifecycleStep(action: .send, session: 1, token: 4, fault: .refuseWrites(first: 1, count: 50))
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

  // MARK: The documented loss

  @Test func aPromptOfAClaudeThatEndedBeforeItsStartIsADocumentedLoss() throws {
    for reported in [false, true] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun(sim)
        defer { run.close() }
        run.perform([LifecycleStep(action: .send, session: 1, token: 1)])
        if reported { run.perform([LifecycleStep(action: .reportStart, session: 1, token: 2)]) }
        run.perform([LifecycleStep(action: .exit(reports: false), session: 1, token: 3)])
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
        LifecycleStep(action: .send, session: 1, token: 1), LifecycleStep(action: .tick, session: 1, token: 2),
        LifecycleStep(action: .pause(message: false), session: 1, token: 3),
        LifecycleStep(action: .advance(milliseconds: 5000), session: 1, token: 4),
        LifecycleStep(action: .tick, session: 1, token: 5),
        LifecycleStep(action: .advance(milliseconds: 5000), session: 1, token: 6),
      ])
      let launch = run.world.history["s1"]!.launches[0]
      let stop = run.events("s1").first { $0.kind == "stopped" }
      #expect(stop?.data["reason"]?.string == "paused")
      #expect(stop?.data["pid"]?.int == launch.pid)
      #expect(run.queued("s1") == ["Do \(first)"])
      run.perform([LifecycleStep(action: .resume(message: false), session: 1, token: 7)])
      #expect(run.finish() == [])
      #expect(run.documentedLosses == [])
      #expect(run.world.history["s1"]?.received == [first])
      #expect(sim.harnessErrors == [])
    }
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
          LifecycleStep(action: .show(screen), session: 1, token: 1),
          LifecycleStep(action: .open, session: 1, token: 2), LifecycleStep(action: .send, session: 2, token: 3),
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
    live: SimClaude? = nil, newest: Int64 = 50, capIsStuck: Bool = false,
    waiting: Set<String> = []
  ) -> Bool {
    LifecycleExcuse.of(
      message, pause: pause, showsPause: showsPause, history: SimHistory(launches: launches), live: live,
      newest: newest, capIsStuck: capIsStuck, waiting: waiting) != nil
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
          run.perform([LifecycleStep(.resume(message: false), 9, .loseAnswer(1, ran: true, .timeout))])
          #expect(run.world.faults.missed.count == 1)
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
        LifecycleStep(action: .show(.trust), session: 1, token: 1), LifecycleStep(action: .open, session: 1, token: 1),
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
