import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// The simulated machine under a real `Service`, and the checks that a run makes on the simulation itself.
@Suite(.timeLimit(.minutes(2))) struct LifecycleWorldTests {
  let first = MessageToken.text(1)
  let second = MessageToken.text(2)

  private func send(_ token: String, _ run: LifecycleRun) -> Bool {
    if case .ok = run.request("send", ["session": "s1", "text": .string("Do \(token)")]) { return true }
    return false
  }

  private func queue(_ run: LifecycleRun) -> [String] {
    guard let service = run.service else { return [] }
    return service.queue.sync { service.entries["s1"]!.pending.map(\.text) }
  }

  @Test func aLocalSessionRunsFromLaunchThroughRestart() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      #expect(send(first, run))
      #expect(run.world.claude("s1")?.launchPrompt == "Do \(first)")
      run.claude("s1") { run.world.reportStart($0) }
      run.claude("s1") { run.world.submit($0) }
      #expect(run.world.history["s1"]?.received == [first])
      run.advance(seconds: 5)

      #expect(send(second, run))
      #expect(queue(run) == ["Do \(second)"])
      run.claude("s1") { run.world.endTurn($0) }
      run.advance(seconds: 5)
      #expect(queue(run) == [])
      run.claude("s1") { run.world.submit($0) }
      #expect(run.world.history["s1"]?.received == [first, second])
      run.claude("s1") { run.world.endTurn($0) }

      run.claude("s1") { run.world.end($0, reports: true) }
      run.advance(seconds: 1)
      run.tick()
      #expect(run.world.claude("s1") == nil)
      #expect(send(MessageToken.text(3), run))
      #expect(run.world.history["s1"]?.launches.count == 2)
      run.claude("s1") { run.world.reportStart($0) }
      run.claude("s1") { run.world.submit($0) }

      run.restart()
      #expect(run.restarts == 1)
      run.tick()
      #expect(run.world.history["s1"]?.received == [first, second, MessageToken.text(3)])
      #expect(run.world.history["s1"]?.launches.count == 2)
      let kinds = run.events("s1").map(\.kind)
      for kind in ["sent", "started", "pasting", "delivered", "resumed"] { #expect(kinds.contains(kind), "\(kinds)") }
      #expect(sim.harnessErrors == [])
    }
  }

  @Test func aCrashBetweenTwoWritesKeepsOnlyTheFirst() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      let before = run.events("s1").map(\.kind)
      run.world.faults.during(.crashAtWrite(2)) { #expect(!send(first, run)) }
      #expect(run.service == nil)
      run.revive()
      let after = run.events("s1").dropFirst(before.count)
      #expect(after.map(\.kind) == ["sent"])
      // The log queues only a message whose `sent` says that it waits. A launch's own prompt doesn't.
      #expect(queue(run).isEmpty == !after.contains(where: Delivery.awaitsDelivered))
      #expect(sim.harnessErrors == [])
    }
  }

  /// Crashes a send at each of its commands in turn, and counts the crashes and those that left a claude.
  private func crashASend(ran: Bool) throws -> (died: Int, started: Int) {
    var counts = (died: 0, started: 0)
    for command in 1...30 {
      let end = try Simulation.onItsThread { sim in
        let run = try LifecycleRun(sim)
        defer { run.close() }
        run.world.faults.during(.crashAtCommand(command, ran: ran)) { _ = send(first, run) }
        let end = (died: run.service == nil, started: run.world.claude("s1") != nil)
        run.revive()
        #expect(run.finish() == [])
        let received = run.world.history["s1"]?.received ?? []
        if end.started {
          #expect(run.world.history["s1"]?.launches.count == 1)
          #expect(received == [first])
        }
        #expect(received.count <= 1)
        #expect(sim.harnessErrors == [])
        return end
      }
      guard end.died else { break }
      counts.died += 1
      if end.started { counts.started += 1 }
    }
    return counts
  }

  @Test func aCrashAtACommandComesBeforeOrAfterItsWork() throws {
    let before = try crashASend(ran: false)
    let after = try crashASend(ran: true)
    #expect(before.died == after.died)
    #expect(before.died > before.started)
    // Only the crash at the launch itself tells the two apart.
    #expect(after.started == before.started + 1)
  }

  @Test func aTmuxCommandFailsAndDoesNothing() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      let terminals = run.service!.mac.terminals()
      run.world.faults.during(.failTmux(1)) {
        #expect(throws: APIError.self) { try terminals.create("x", cwd: "/tmp", env: [:]) }
        #expect(throws: APIError.self) { try terminals.run(["display-message", "-p", "-t", "=x:", "#{pane_in_mode}"]) }
      }
      try terminals.create("x", cwd: "/tmp", env: [:])
      #expect(terminals.panePid("x") != nil)
      #expect(sim.harnessErrors == [])
    }
  }

  @Test func aRefusedWriteFailsItsRequestAndNoLaterOne() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      run.world.faults.during(.refuseWrites(first: 1, count: 1)) { #expect(!send(first, run)) }
      #expect(run.world.faults.refused == ["s1 sent"])
      #expect(run.service != nil)
      #expect(send(second, run))
      #expect(sim.harnessErrors == [])
    }
  }

  @Test func workOffTheSimulationsThreadFailsTheRun() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      nonisolated(unsafe) let service = run.service!
      let done = DispatchSemaphore(value: 0)
      DispatchQueue.global().async {
        _ = service.buildSnapshot()
        _ = try? service.store.append(Event(session: "s1", t: 1, kind: "stray"))
        done.signal()
      }
      done.wait()
      #expect(sim.harnessErrors.contains { $0.hasPrefix("the command") })
      #expect(sim.harnessErrors.contains { $0.hasPrefix("a store write") })
    }
  }

  @Test(arguments: [["frobnicate"], ["list-panes", "-s"], ["display-message", "-p", "-t", "=s1-claude:", "#{x}"]])
  func aCommandThatTheWorldDoesNotModelFailsTheRun(_ command: [String]) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      #expect(send(first, run))
      #expect(sim.harnessErrors == [])
      #expect(throws: APIError.self) { try run.service!.mac.terminals().run(command) }
      #expect(sim.harnessErrors.count == 1)
      #expect(sim.harnessErrors.first?.contains("does not model") == true)
    }
  }

  // MARK: Work that overlaps

  /// A run whose claude started, answered one message, and takes the next one as a paste.
  private func idle(_ sim: Simulation) throws -> LifecycleRun {
    let run = try LifecycleRun(sim)
    #expect(send(first, run))
    run.claude("s1") { run.world.reportStart($0) }
    run.claude("s1") { run.world.submit($0) }
    run.claude("s1") { run.world.endTurn($0) }
    run.advance(seconds: 5)
    return run
  }

  @Test func aCrashInThePasteLeavesTheMessageToTheUser() throws {
    try Simulation.onItsThread { sim in
      let run = try idle(sim)
      defer { run.close() }
      // The paste's own wait comes after its text and before its Enter.
      sim.atWait = { if !run.world.history["s1"]!.launches[0].pasted.isEmpty { run.sbd?.die() } }
      #expect(send(second, run))
      run.advance(seconds: 1)
      sim.atWait = nil
      #expect(run.service == nil)
      #expect(run.world.claude("s1")?.box.contains(second) == true)
      run.revive()
      #expect(run.finish() == [])
      #expect(run.events("s1").map(\.kind).contains("delivery_unknown"))
      #expect(run.world.history["s1"]?.received == [first])
      #expect(sim.harnessErrors == [])
    }
  }

  @Test func aCrashAtAnyCommandOfAPasteLosesNothingAndSendsNothingTwice() throws {
    for ran in [false, true] {
      nonisolated(unsafe) var entered = 0
      for command in 1...30 {
        try Simulation.onItsThread { sim in
          let run = try idle(sim)
          defer { run.close() }
          run.perform([
            LifecycleStep(action: .send, session: 1, token: 2, fault: .crashAtCommand(command, ran: ran))
          ])
          if run.restarts == 1, run.world.claude("s1")?.entered.isEmpty == false { entered += 1 }
          #expect(run.finish() == [], "command \(command)")
          #expect(sim.harnessErrors == [])
        }
      }
      // Such a claude got the Enter, and sbd stored no outcome.
      #expect(entered > 0)
    }
  }

  @Test func aStepStartsInsideTheOneBeforeItOrAfterIt() throws {
    for (waits, nests) in [(0, true), (1000, false)] {
      try Simulation.onItsThread { sim in
        let run = try idle(sim)
        defer { run.close() }
        run.perform([
          LifecycleStep(action: .tick, session: 1, token: 5),
          LifecycleStep(action: .typeDraft, session: 1, token: 6, during: waits),
          LifecycleStep(action: .restart, session: 1, token: 7, during: nests ? 0 : nil),
        ])
        #expect(run.world.claude("s1")?.box == LifecycleRun.draft)
        #expect(run.restarts == 1)
        #expect(sim.harnessErrors == [])
      }
    }
  }

  @Test func aSerialQueueRunsOneJobAtATimeAndOthersRunMeanwhile() throws {
    let order = try Simulation.onItsThread { sim in
      let serial = DispatchQueue(label: "sim.serial")
      let other = DispatchQueue(label: "sim.other")
      var order: [String] = []
      sim.send(on: serial, owner: nil) {
        order.append("first starts")
        sim.advance(to: sim.microseconds + 300_000)
        order.append("first ends")
      }
      sim.send(on: serial, owner: nil) { order.append("second") }
      sim.send(on: other, after: 0.2, owner: nil) { order.append("other") }
      sim.send(on: other, after: 0.1, owner: nil) { order.append("other, sooner") }
      sim.runDue()
      return order
    }
    #expect(order == ["first starts", "other, sooner", "other", "first ends", "second"])
  }

  // MARK: The properties

  /// A send whose claude reported its start and works on an earlier message, so sbd holds the second one.
  private func holding(_ run: LifecycleRun) {
    run.perform([
      LifecycleStep(action: .send, session: 1, token: 1), LifecycleStep(action: .reportStart, session: 1, token: 2),
      LifecycleStep(action: .submit, session: 1, token: 3), LifecycleStep(action: .send, session: 1, token: 4),
    ])
    #expect(queue(run) == ["Do \(MessageToken.text(4))"])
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

  @Test func aMessageThatClaudeSubmitsTwiceIsAViolation() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      #expect(send(first, run))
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
    let run = try idle(sim)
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
      let run = try idle(sim)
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
      let run = try idle(sim)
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
      let run = try idle(sim)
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
      let run = try idle(sim)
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
      let run = try idle(sim)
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

  // MARK: Random runs

  /// Runs `SB_FAULT_SEEDS` seeds from `SB_FAULT_FIRST` on, or only `SB_FAULT_SEED` when it is set. It prints what the properties found,
  /// and fails only for an error of the simulation.
  @Test func randomRunsStayInsideTheSimulation() throws {
    let settings = ProcessInfo.processInfo.environment
    let only = settings["SB_FAULT_SEED"].flatMap(UInt64.init)
    let first = settings["SB_FAULT_FIRST"].flatMap(UInt64.init) ?? 20_000
    let count = max(1, settings["SB_FAULT_SEEDS"].flatMap(UInt64.init) ?? 20)
    let seeds = only.map { $0...$0 } ?? first...(first + count - 1)
    var walls: [String: [Double]] = [:]
    var tally: [String: Int] = [:]
    var documentedLosses = 0
    for seed in seeds {
      let start = Date()
      let plan = LifecyclePlan(seed: seed)
      let place = plan.hosted.isEmpty ? "local" : "host"
      let outcome = try LifecycleOutcome.of(plan)
      let wall = Date().timeIntervalSince(start) * 1000
      walls[place, default: []].append(wall)
      tally.merge(outcome.tally, uniquingKeysWith: +)
      documentedLosses += outcome.documentedLosses
      #expect(outcome.harnessErrors == [], "seed \(seed): \(outcome.harnessErrors)")
      print(
        "LIFECYCLE seed \(seed) \(place) ms \(Int(wall)) traces \(outcome.traces.map(Self.digest)) "
          + "violations \(outcome.violations.map { "\($0)" }) harness \(outcome.harnessErrors.count) "
          + "refused \(outcome.refused.count) missed \(outcome.missed) restarts \(outcome.restarts)")
      if only != nil || (settings["SB_FAULT_SEEDS"] != nil && !outcome.violations.isEmpty) { print(outcome.report) }
    }
    print("LIFECYCLE checks \(tally.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" })")
    print("LIFECYCLE documented losses \(documentedLosses)")
    for (place, walls) in walls.mapValues({ $0.sorted() }).sorted(by: { $0.key < $1.key }) {
      print(
        "LIFECYCLE \(place) \(walls.count) seeds, median \(Int(walls[walls.count / 2])) ms, "
          + "p95 \(Int(walls[walls.count * 95 / 100])) ms")
    }
  }

  /// The same in every process, unlike `hashValue`.
  private static func digest(_ lines: [String]) -> String {
    let hash = lines.joined(separator: "\n").utf8.reduce(UInt64(0xcbf2_9ce4_8422_2325)) {
      ($0 ^ UInt64($1)) &* 0x100_0000_01b3
    }
    return String(hash, radix: 16)
  }

  @Test func aSeedGivesTheSameRunTwice() throws {
    #expect(LifecyclePlan(seed: 20_007) == LifecyclePlan(seed: 20_007))
    let plan = LifecyclePlan(seed: 20_007)
    let runs = try (0..<2).map { _ in try LifecycleOutcome.of(plan) }
    #expect(runs[0].traces == runs[1].traces)
    #expect(runs[0].violations == runs[1].violations)
  }

  @Test func manyRestartsLeaveNoFileOpen() throws {
    let counts = try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      #expect(send(first, run))
      run.restart()
      let before = Self.openHomeFiles(run.world.home.path)
      let start = Date()
      for _ in 0..<200 { run.restart() }
      print("LIFECYCLE restart \(Date().timeIntervalSince(start) * 1000 / 200) ms")
      #expect(sim.harnessErrors == [])
      return (before, Self.openHomeFiles(run.world.home.path))
    }
    print("LIFECYCLE descriptors \(counts)")
    #expect(counts.0 > 0)
    #expect(counts.1 <= counts.0)
  }

  /// Other suites open files in this process at the same time, so it counts only the files of the run's home.
  static func openHomeFiles(_ home: String) -> Int {
    let name = (home as NSString).lastPathComponent
    return (0..<getdtablesize()).count { fd in
      var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
      return fcntl(fd, F_GETPATH, &path) == 0 && String(cString: path).contains("/\(name)/")
    }
  }
}
