import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// The simulated host under a real `Service`, with sbd's own link, reconcile, and hook order.
extension LifecycleWorldTests {
  private func step(
    _ action: LifecycleAction, _ token: Int = 9, _ fault: LifecycleFault? = nil, during: Int? = nil,
    delaysHook: Bool = false
  ) -> LifecycleStep {
    LifecycleStep(action: action, session: 1, token: token, fault: fault, during: during, delaysHook: delaysHook)
  }

  /// A run whose claude on the host answered one message, and takes the next one as a paste.
  private func idleOnTheHost(_ sim: Simulation) throws -> LifecycleRun {
    let run = try LifecycleRun(sim, hosted: [1])
    run.perform([
      step(.send, 1), step(.reportStart), step(.submit), step(.endTurn), step(.advance(milliseconds: 5000)),
    ])
    #expect(run.world.history["s1"]?.received == [first])
    #expect(sim.harnessErrors == [])
    return run
  }

  /// tmux refuses a paste into a dead pane, so sbd keeps a message that it was about to paste when claude ended.
  @Test(arguments: [true, false]) func aPasteIntoADeadPaneKeepsItsMessage(onHost: Bool) throws {
    var requeued = 0
    for waits in 0...3 {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun(sim, hosted: onHost ? [1] : [])
        defer { run.close() }
        run.perform([
          step(.send, 1), step(.reportStart), step(.submit), step(.endTurn), step(.advance(milliseconds: 5000)),
          step(.send, 2), step(.exit(reports: false), during: waits),
        ])
        #expect(run.finish() == [], "after \(waits) waits")
        #expect(run.world.history["s1"]?.received == [first, second])
        #expect(sim.harnessErrors == [])
        requeued += run.events("s1").count { $0.kind == "requeued" }
      }
    }
    #expect(requeued > 0)
  }

  /// The number of the command with the name among those that a send to an idle claude on the host runs.
  private func number(of command: String) throws -> Int {
    for n in 1...30 {
      let name = try Simulation.onItsThread { sim in
        let run = try idleOnTheHost(sim)
        defer { run.close() }
        run.perform([step(.send, 2, .loseAnswer(n, ran: true, .silence(milliseconds: 1)))])
        return run.world.faults.missed.first
      }
      if name == command { return n }
    }
    throw APIError("a send runs no \(command)")
  }

  /// The delivery events of the message, oldest first.
  private func deliveries(_ run: LifecycleRun, of token: String) -> [String] {
    run.events("s1").filter { $0.data.text.contains(token) }.map(\.kind)
      .filter { ["pasting", "requeued", "delivered", "delivery_unknown"].contains($0) }
  }

  @Test func aSessionOnTheHostRunsAndEveryMessageArrives() throws {
    try Simulation.onItsThread { sim in
      let run = try idleOnTheHost(sim)
      defer { run.close() }
      run.perform([step(.send, 2)])
      #expect(run.finish() == [])
      #expect(run.world.history["s1"]?.received == [first, second])
      #expect(deliveries(run, of: second) == ["pasting", "delivered"])
      #expect(sim.harnessErrors == [])
    }
  }

  // MARK: Lost answers

  /// The kinds are those that `UnansweredPasteTests` expects of its `PasteHost` for the same faults.
  @Test(arguments: [
    (command: "send-keys", ran: true, answer: MissedAnswer.timeout, kinds: ["pasting", "delivered"], clears: false),
    ("send-keys", true, .silence(milliseconds: 60_000), ["pasting", "delivered"], false),
    ("send-keys", true, .drop, ["pasting", "delivered"], false),
    ("paste-buffer", false, .timeout, ["pasting", "requeued", "pasting", "delivered"], false),
    ("paste-buffer", true, .timeout, ["pasting", "requeued"], false),
    ("paste-buffer", true, .timeout, ["pasting", "requeued", "pasting", "delivered"], true),
    ("send-keys", false, .timeout, ["pasting", "requeued", "pasting", "delivered"], true),
  ])
  func aLostAnswerGivesTheSameEventsAsThePasteHost(
    command: String, ran: Bool, answer: MissedAnswer, kinds: [String], clears: Bool
  ) throws {
    let number = try number(of: command)
    try Simulation.onItsThread { sim in
      let run = try idleOnTheHost(sim)
      defer { run.close() }
      run.perform([
        step(.send, 2, .loseAnswer(number, ran: ran, answer)), step(.advance(milliseconds: 90_000)), step(.tick),
        step(.advance(milliseconds: 5000)), step(.tick), step(.advance(milliseconds: 5000)),
      ])
      #expect(run.world.faults.missed == [command])
      if clears {
        run.world.claude("s1")!.box = ""
        run.advance(seconds: 5)
      }
      #expect(deliveries(run, of: second) == kinds)
      #expect(run.finish() == [])
      #expect(run.world.history["s1"]?.received == (kinds.last == "delivered" ? [first, second] : [first]))
      #expect(sim.harnessErrors == [])
    }
  }

  @Test func tmuxsOwnFailureOfAnEnterGivesTheSameEventsAsThePasteHost() throws {
    nonisolated(unsafe) var failed = 0
    for command in 1...8 {
      try Simulation.onItsThread { sim in
        let run = try idleOnTheHost(sim)
        defer { run.close() }
        run.perform([step(.send, 2, .failTmux(command)), step(.advance(milliseconds: 5000))])
        guard run.world.claude("s1")?.box == "Do \(second)" else { return }
        failed += 1
        run.world.claude("s1")!.box = ""
        run.advance(seconds: 5)
        #expect(deliveries(run, of: second) == ["pasting", "requeued", "pasting", "delivered"])
        #expect(run.finish() == [])
        #expect(sim.harnessErrors == [])
      }
    }
    #expect(failed == 1)
  }

  @Test func aSecondLostAnswerPastesNothing() throws {
    let number = try number(of: "send-keys")
    try Simulation.onItsThread { sim in
      let run = try idleOnTheHost(sim)
      defer { run.close() }
      run.perform([
        step(.send, 2, .loseAnswer(number, ran: true, .timeout)),
        step(.advance(milliseconds: 1500), 9, .loseAnswer(1, ran: true, .timeout)),
      ])
      #expect(run.world.faults.missed == ["send-keys", "display-message"])
      #expect(deliveries(run, of: second) == ["pasting"])
      #expect(run.finish() == [])
      #expect(deliveries(run, of: second) == ["pasting", "delivered"])
      #expect(run.world.history["s1"]?.received == [first, second])
      #expect(sim.harnessErrors == [])
    }
  }

  /// The mark that an earlier paste left says nothing about the paste that got no answer.
  @Test func theMarkOfAnEarlierPasteDeliversNothing() throws {
    let number = try number(of: "paste-buffer")
    let third = MessageToken.text(3)
    try Simulation.onItsThread { sim in
      let run = try idleOnTheHost(sim)
      defer { run.close() }
      run.perform([
        step(.send, 2), step(.submit), step(.endTurn), step(.advance(milliseconds: 5000)),
        step(.send, 3, .loseAnswer(number, ran: false, .timeout)), step(.advance(milliseconds: 90_000)),
      ])
      #expect(run.world.faults.missed == ["paste-buffer"])
      #expect(deliveries(run, of: third) == ["pasting", "requeued", "pasting", "delivered"])
      #expect(run.finish() == [])
      #expect(run.world.history["s1"]?.received == [first, second, third])
      #expect(sim.harnessErrors == [])
    }
  }

  /// docs/sessions.md: "press Enter there to send it".
  @Test func theUserSubmitsTheTextThatALostEnterLeft() throws {
    let number = try number(of: "send-keys")
    try Simulation.onItsThread { sim in
      let run = try idleOnTheHost(sim)
      defer { run.close() }
      run.perform([
        step(.send, 2, .loseAnswer(number, ran: false, .timeout)),
        // sbd reads the box every 2 seconds. This puts the user's Enter 1 second before the next read.
        step(.advance(milliseconds: 4000)),
      ])
      #expect(deliveries(run, of: second) == ["pasting", "requeued"])
      #expect(run.world.claude("s1")?.box == "Do \(second)")
      run.world.pressEnter(run.world.claude("s1")!)
      run.perform([step(.submit), step(.endTurn), step(.advance(milliseconds: 5000))])
      #expect(deliveries(run, of: second) == ["pasting", "requeued", "delivered"])
      #expect(run.finish() == [])
      #expect(run.world.history["s1"]?.received == [first, second])
      #expect(sim.harnessErrors == [])
    }
  }

  /// The reconcile runs again when it can't read whether Enter ran, so it doesn't leave the message to the user.
  @Test func aLostAnswerInTheReconcileSettlesNothing() throws {
    let number = try number(of: "send-keys")
    nonisolated(unsafe) var lost = 0
    for command in 1...20 {
      try Simulation.onItsThread { sim in
        let run = try idleOnTheHost(sim)
        defer { run.close() }
        run.perform([
          step(.send, 2, .loseAnswer(number, ran: true, .drop)), step(.restart), step(.tick),
          step(.advance(milliseconds: 1000)), step(.tick, 9, .loseAnswer(command, ran: true, .timeout)),
        ])
        guard run.world.faults.missed.last == "display-message" else { return }
        lost += 1
        #expect(deliveries(run, of: second) == ["pasting"])
        #expect(run.finish() == [])
        #expect(deliveries(run, of: second) == ["pasting", "delivered"])
        #expect(run.world.history["s1"]?.received == [first, second])
        #expect(sim.harnessErrors == [])
      }
    }
    #expect(lost > 0)
  }

  @Test func aShortSilenceOnlyMakesTheAnswerLate() throws {
    let number = try number(of: "send-keys")
    for ran in [true, false] {
      try Simulation.onItsThread { sim in
        let run = try idleOnTheHost(sim)
        defer { run.close() }
        let before = sim.now
        run.perform([step(.send, 2, .loseAnswer(number, ran: ran, .silence(milliseconds: 4000)))])
        #expect(sim.now - before >= 4000)
        #expect(deliveries(run, of: second) == ["pasting", "delivered"])
        #expect(run.world.link.missed == 0)
        #expect(run.world.claude("s1")?.entered == ["Do \(second)"])
        #expect(run.finish() == [])
        #expect(sim.harnessErrors == [])
      }
    }
  }

  /// The reconcile after a restart settles a paste whose answer the last sbd never got.
  @Test(arguments: [true, false]) func aRestartBeforeTheAnswerSettlesTheMessageOnTheHost(entered: Bool) throws {
    let number = try number(of: "send-keys")
    try Simulation.onItsThread { sim in
      let run = try idleOnTheHost(sim)
      defer { run.close() }
      run.perform([step(.send, 2, .loseAnswer(number, ran: entered, .silence(milliseconds: 60_000)))])
      #expect(deliveries(run, of: second) == ["pasting"])
      #expect(run.queued("s1") == ["Do \(second)"])
      #expect(!run.world.link.isUp)
      run.perform([step(.restart)])
      #expect(run.queued("s1") == [])
      #expect(!run.hostIsRead)
      #expect(run.check().contains { $0.detail.contains("never finds out") })
      run.perform([
        step(.tick), step(.advance(milliseconds: 90_000)), step(.tick), step(.advance(milliseconds: 5000)),
      ])
      #expect(run.hostIsRead)
      #expect(deliveries(run, of: second) == ["pasting", entered ? "delivered" : "delivery_unknown"])
      #expect(run.finish() == [])
      #expect(run.world.history["s1"]?.received == (entered ? [first, second] : [first]))
      #expect(sim.harnessErrors == [])
    }
  }

  @Test func aCommandWaitsForTheOneBeforeIt() throws {
    for (milliseconds, limit, error) in [(2000, 8.0, nil), (9000, 1.0, "did not send"), (9000, 20.0, "is closed")] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun(sim, hosted: [1])
        defer { run.close() }
        let shell = run.world.link.shell!
        let list = ["/bin/sh", "-c", RemoteSite.aliveScript]
        nonisolated(unsafe) var second: Result<RemoteResult, any Error>?
        nonisolated(unsafe) var ended: Int64 = 0
        let start = sim.now
        sim.atWait = {
          sim.atWait = nil
          second = Result { try shell.run(list, env: nil, input: nil, timeout: 5, deadline: limit) }
          ended = sim.now
        }
        run.world.faults.during(.loseAnswer(1, ran: true, .silence(milliseconds: milliseconds))) {
          _ = try? shell.run(list, env: nil, input: nil, timeout: 5, deadline: 8)
        }
        switch second! {
        case .success(let r):
          #expect(error == nil)
          #expect(String(decoding: r.stdout, as: UTF8.self).hasSuffix("done\n"))
          #expect(ended - start >= 2000)
        case .failure(let why): #expect(error.map("\(why)".contains) == true, "\(why)")
        }
        #expect(shell.isRunning == (milliseconds == 2000))
        #expect(sim.harnessErrors == [])
      }
    }
  }

  @Test func aScriptThatTheHostDoesNotModelFailsTheRun() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim, hosted: [1])
      defer { run.close() }
      _ = try run.world.link.shell!.run(
        ["/bin/sh", "-c", "echo hi"], env: nil, input: nil, timeout: 5, deadline: 8)
      #expect(sim.harnessErrors.first?.contains("does not model") == true)
    }
  }

  // MARK: The link and the hooks

  @Test func aMessageSentWhileTheLinkIsDownGoesOutAfterIt() throws {
    try Simulation.onItsThread { sim in
      let run = try idleOnTheHost(sim)
      defer { run.close() }
      run.perform([step(.dropLink), step(.send, 2), step(.advance(milliseconds: 5000)), step(.tick)])
      #expect(run.messages[second]?.reply == .accepted)
      #expect(run.queued("s1") == ["Do \(second)"])
      #expect(run.events("s1").contains { $0.kind == "link_down" })
      run.perform([
        step(.restoreLink), step(.advance(milliseconds: 60_000)), step(.tick), step(.advance(milliseconds: 5000)),
        step(.tick), step(.advance(milliseconds: 5000)),
      ])
      #expect(deliveries(run, of: second) == ["pasting", "delivered"])
      #expect(run.finish() == [])
      #expect(sim.harnessErrors == [])
    }
  }

  /// The hooks that ran while the link was down, or whose connection closed on the way, reach sbd from the spool.
  @Test(arguments: [true, false]) func aHookThatItsConnectionLostComesFromTheSpool(ranBeforeTheDrop: Bool) throws {
    try Simulation.onItsThread { sim in
      let run = try idleOnTheHost(sim)
      defer { run.close() }
      run.perform([step(.send, 2)])
      let submits = { run.events("s1").count { $0.kind == "UserPromptSubmit" } }
      let submit = step(.submit, delaysHook: true)
      run.perform(ranBeforeTheDrop ? [submit, step(.dropLink)] : [step(.dropLink), submit])
      run.perform([step(.deliverHooks(newestFirst: false))])
      #expect(run.world.history["s1"]?.received == [first, second])
      #expect(submits() == 1)
      run.perform([step(.restoreLink), step(.tick), step(.advance(milliseconds: 5000)), step(.tick)])
      #expect(submits() == 2)
      #expect(run.finish() == [])
      #expect(sim.harnessErrors == [])
    }
  }

  /// sbd puts hooks that arrive within its window in the order of their ids. A later one is out of order.
  @Test(arguments: [100, 5000]) func theHostsHooksCanArriveInTheWrongOrder(gap: Int) throws {
    try Simulation.onItsThread { sim in
      let run = try idleOnTheHost(sim)
      defer { run.close() }
      run.perform([
        step(.send, 2), step(.submit, delaysHook: true), step(.endTurn), step(.advance(milliseconds: gap)),
        step(.deliverHooks(newestFirst: true)), step(.advance(milliseconds: 1000)),
      ])
      let kinds = run.events("s1").map(\.kind).filter { ["UserPromptSubmit", "Stop"].contains($0) }
      let inOrder = ["UserPromptSubmit", "Stop"]
      #expect(kinds == inOrder + (gap < 250 ? inOrder : inOrder.reversed()))
      #expect(run.finish() == [])
      #expect(sim.harnessErrors == [])
    }
  }

  @Test func newestFirstTurnsTheOrderOfTheHeldHooks() throws {
    for newestFirst in [false, true] {
      try Simulation.onItsThread { sim in
        let run = try idleOnTheHost(sim)
        defer { run.close() }
        run.service!.hostEventWindowMs = 0
        run.perform([
          step(.send, 2), step(.submit, delaysHook: true), step(.endTurn, delaysHook: true),
          step(.deliverHooks(newestFirst: newestFirst)), step(.advance(milliseconds: 1000)),
        ])
        #expect(run.events("s1").map(\.kind).filter { ["UserPromptSubmit", "Stop"].contains($0) }.count == 4)
        #expect(sim.harnessErrors == [])
      }
    }
  }

  /// Each thread of sbd that needs the host waits for the one that prepares or reads it.
  @Test func workThatNeedsTheHostWaitsForItsReconcile() throws {
    for waits in 0..<12 {
      try Simulation.onItsThread { sim in
        let run = try idleOnTheHost(sim)
        defer { run.close() }
        run.perform([
          step(.dropLink), step(.restoreLink), step(.tick), step(.advance(milliseconds: 400)),
          step(.send, 2), step(.tick, during: waits), step(.advance(milliseconds: 60_000)), step(.tick),
          step(.endTurn, during: waits),
        ])
        #expect(run.finish() == [], "\(waits) waits")
        #expect(run.world.history["s1"]?.received == [first, second])
        #expect(sim.harnessErrors == [])
      }
    }
  }

  // MARK: The properties

  @Test func onlyAnAnswerShowsAnEndOnTheHost() throws {
    for lost in [true, false] {
      try Simulation.onItsThread { sim in
        let run = try idleOnTheHost(sim)
        defer { run.close() }
        run.world.end(run.world.claude("s1")!, reports: false)
        _ = run.world.mac.processTable()
        run.perform([step(.tick, 9, lost ? .loseAnswer(1, ran: true, .timeout) : nil)])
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
      let run = try idleOnTheHost(sim)
      defer { run.close() }
      run.perform([step(.dropLink), step(.pause(message: false))])
      #expect(run.paused["s1"] == nil)
      run.perform([
        step(.restoreLink), step(.tick), step(.advance(milliseconds: 5000)), step(.tick),
        step(.pause(message: true), 2),
      ])
      #expect(run.paused["s1"] == .yes)
      run.perform([step(.dropLink), step(.resume(message: true), 3)])
      #expect(run.paused["s1"] == .yes)
      #expect(run.messages[MessageToken.text(3)]?.reply == .refused)
      #expect(run.finish() == [])
      // sbd connects to a host without work only for a request, and refuses that request.
      run.perform([step(.resume(message: false)), step(.advance(milliseconds: 1000)), step(.tick)])
      #expect(run.paused["s1"] == .yes)
      run.perform([step(.resume(message: false))])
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
        let run = try idleOnTheHost(sim)
        defer { run.close() }
        run.perform([step(.pause(message: false)), step(.dropLink), step(.restoreLink)])
        if lost {
          run.perform([step(.resume(message: false)), step(.advance(milliseconds: 1000)), step(.tick)])
          #expect(run.world.link.isRead)
          run.perform([step(.resume(message: false), 9, .loseAnswer(1, ran: true, .timeout))])
          #expect(run.world.faults.missed.count == 1)
          #expect(run.paused["s1"] == .unknown)
        } else {
          run.perform([step(.resume(message: false)), step(.advance(milliseconds: 1000))])
          #expect(run.world.link.isUp)
          #expect(!run.world.link.isRead)
          run.world.link.drop()
          run.perform([step(.resume(message: false))])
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

  @Test func manyRestartsWithAHostLeaveNoFileOpen() throws {
    let counts = try Simulation.onItsThread { sim in
      let run = try idleOnTheHost(sim)
      defer { run.close() }
      run.restart()
      let before = Self.openHomeFiles(run.world.home.path)
      let start = Date()
      for _ in 0..<200 {
        run.restart()
        run.tick()
        run.advance(seconds: 1)
        run.tick()
        run.advance(seconds: 1)
      }
      print("LIFECYCLE host restart \(Date().timeIntervalSince(start) * 1000 / 200) ms")
      #expect(run.hostIsRead)
      #expect(sim.harnessErrors == [])
      return (before, Self.openHomeFiles(run.world.home.path))
    }
    print("LIFECYCLE host descriptors \(counts)")
    #expect(counts.0 > 0)
    #expect(counts.1 <= counts.0)
  }
}
