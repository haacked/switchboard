import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// The simulated host under a real `Service`, with sbd's own link, reconcile, and hook order.
extension LifecycleWorldTests {
  /// tmux refuses a paste into a dead pane, so sbd keeps a message that it was about to paste when claude ended.
  @Test(arguments: [true, false]) func aPasteIntoADeadPaneKeepsItsMessage(onHost: Bool) throws {
    var requeued = 0
    for waits in 0...3 {
      requeued += try Simulation.onItsThread { sim in
        let run = try LifecycleRun(sim, hosted: onHost ? [1] : [])
        defer { run.close() }
        run.perform([
          LifecycleStep(.send, 1), LifecycleStep(.reportStart), LifecycleStep(.advance(milliseconds: 5000)),
          LifecycleStep(.submit), LifecycleStep(.endTurn), LifecycleStep(.advance(milliseconds: 5000)),
          LifecycleStep(.send, 2), LifecycleStep(.exit(reports: false), during: waits),
        ])
        #expect(run.finish() == [], "after \(waits) waits")
        #expect(run.world.history["s1"]?.received == [first, second])
        #expect(sim.harnessErrors == [])
        return run.events("s1").count { $0.kind == "requeued" }
      }
    }
    #expect(requeued > 0)
  }

  /// The number of the command with the name among those that a send to an idle claude on the host runs.
  private func number(of command: String) throws -> Int {
    for n in 1...30 {
      let name = try Simulation.onItsThread { sim in
        let run = try LifecycleRun.idleOnTheHost(sim)
        defer { run.close() }
        run.perform([LifecycleStep(.send, 2, .loseAnswer(n, ran: true, .silence(milliseconds: 1)))])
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

  @Test func theSimulatedShellRefusesWhatTheRealOneCantSend() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      let shell = try #require(run.world.link.shell)
      for argv in [[], ["a\0b"]] {
        #expect(throws: HostCommandInvalid.self) {
          try shell.run(argv, env: nil, input: nil, timeout: 5, deadline: nil, sendBy: nil)
        }
      }
      run.perform([LifecycleStep(.send, 2)])
      #expect(run.finish() == [])
      #expect(run.world.history["s1"]?.received == [first, second])
    }
  }

  @Test func aSessionOnTheHostRunsAndEveryMessageArrives() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      run.perform([LifecycleStep(.send, 2)])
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
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      run.perform([
        LifecycleStep(.send, 2, .loseAnswer(number, ran: ran, answer)), LifecycleStep(.advance(milliseconds: 90_000)),
        LifecycleStep(.tick),
        LifecycleStep(.advance(milliseconds: 5000)), LifecycleStep(.tick), LifecycleStep(.advance(milliseconds: 5000)),
      ])
      #expect(run.world.faults.missed == [command])
      if clears {
        run.world.clearBox(run.world.claude("s1")!)
        run.advance(seconds: 5)
        // The user took the first paste out of the box, so no Enter of sbd did.
        #expect(run.world.history["s1"]?.launches.last?.pastes.map { $0.entered != nil } == [true, false, true])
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
        let run = try LifecycleRun.idleOnTheHost(sim)
        defer { run.close() }
        run.perform([LifecycleStep(.send, 2, .failTmux(command)), LifecycleStep(.advance(milliseconds: 5000))])
        guard run.world.claude("s1")?.box == "Do \(second)" else { return }
        failed += 1
        run.world.clearBox(run.world.claude("s1")!)
        run.advance(seconds: 5)
        #expect(run.world.history["s1"]?.launches.last?.pastes.map { $0.entered != nil } == [true, false, true])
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
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      run.perform([
        LifecycleStep(.send, 2, .loseAnswer(number, ran: true, .timeout)),
        LifecycleStep(.advance(milliseconds: 1500), 9, .loseAnswer(1, ran: true, .timeout)),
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
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      run.perform([
        LifecycleStep(.send, 2), LifecycleStep(.submit), LifecycleStep(.endTurn),
        LifecycleStep(.advance(milliseconds: 5000)),
        LifecycleStep(.send, 3, .loseAnswer(number, ran: false, .timeout)),
        LifecycleStep(.advance(milliseconds: 90_000)),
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
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      run.perform([
        LifecycleStep(.send, 2, .loseAnswer(number, ran: false, .timeout)),
        // sbd reads the box every 2 seconds. This puts the user's Enter 1 second before the next read.
        LifecycleStep(.advance(milliseconds: 4000)),
      ])
      #expect(deliveries(run, of: second) == ["pasting", "requeued"])
      #expect(run.world.claude("s1")?.box == "Do \(second)")
      run.world.pressEnter(run.world.claude("s1")!)
      run.perform([LifecycleStep(.submit), LifecycleStep(.endTurn), LifecycleStep(.advance(milliseconds: 5000))])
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
        let run = try LifecycleRun.idleOnTheHost(sim)
        defer { run.close() }
        run.perform([
          LifecycleStep(.send, 2, .loseAnswer(number, ran: true, .drop)), LifecycleStep(.restart), LifecycleStep(.tick),
          LifecycleStep(.advance(milliseconds: 1000)),
          LifecycleStep(.tick, 9, .loseAnswer(command, ran: true, .timeout)),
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
        let run = try LifecycleRun.idleOnTheHost(sim)
        defer { run.close() }
        let before = sim.now
        run.perform([LifecycleStep(.send, 2, .loseAnswer(number, ran: ran, .silence(milliseconds: 4000)))])
        #expect(sim.now - before >= 4000)
        #expect(deliveries(run, of: second) == ["pasting", "delivered"])
        #expect(run.world.link.missed == 0)
        #expect(run.world.claude("s1")?.entered.map(\.text) == ["Do \(second)"])
        #expect(run.finish() == [])
        #expect(sim.harnessErrors == [])
      }
    }
  }

  /// The reconcile after a restart settles a paste whose answer the last sbd never got.
  @Test(arguments: [true, false]) func aRestartBeforeTheAnswerSettlesTheMessageOnTheHost(entered: Bool) throws {
    let number = try number(of: "send-keys")
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      run.perform([LifecycleStep(.send, 2, .loseAnswer(number, ran: entered, .silence(milliseconds: 60_000)))])
      #expect(deliveries(run, of: second) == ["pasting"])
      #expect(run.queued("s1") == ["Do \(second)"])
      #expect(!run.world.link.isUp)
      run.perform([LifecycleStep(.restart)])
      #expect(run.queued("s1") == [])
      #expect(!run.hostIsRead)
      #expect(run.check().contains { $0.detail.contains("never finds out") })
      run.perform([
        LifecycleStep(.tick), LifecycleStep(.advance(milliseconds: 90_000)), LifecycleStep(.tick),
        LifecycleStep(.advance(milliseconds: 5000)),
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

  /// sbd sends a write whose answer a silence takes, and during the silence a read of what it wrote. `ran` says whether
  /// the write reached the host before the silence. `read` is what the second command returns, or nil when it throws,
  /// and `written` says whether the host has the write in the end.
  @Test(arguments: [
    (false, 2000, 8.0, false, "mark" as String?, true), (true, 2000, 8.0, false, "mark", true),
    (false, 5000, 1.0, false, nil, true), (false, 9000, 20.0, false, nil, false),
    (true, 9000, 20.0, false, nil, true), (false, 2000, 8.0, true, nil, false),
  ])
  func theHostRunsCommandsInTheOrderThatSbdSentThem(
    ran: Bool, silence: Int, limit: Double, dies: Bool, read: String?, written: Bool
  ) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      let host = run.world.host
      let shell = run.world.link.shell!
      let tmux = [host.tmuxPath, "-S", "\(host.sbFolder)/tmux.sock", "-f", "\(host.sbFolder)/tmux.conf"]
      let write = tmux + ["set-option", "-p", "-t", "s1-claude", "@sb-entered", "mark"]
      let show = tmux + ["display-message", "-p", "-t", "s1-claude", "#{@sb-entered}"]
      nonisolated(unsafe) var second: String?
      sim.atWait = {
        sim.atWait = nil
        if dies { run.sbd?.die() }
        second = (try? shell.run(show, env: nil, input: nil, timeout: 5, deadline: limit)).map {
          String(decoding: $0.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        }
      }
      run.world.faults.during(.loseAnswer(1, ran: ran, .silence(milliseconds: silence))) {
        _ = try? shell.run(write, env: nil, input: nil, timeout: 5, deadline: 8)
      }
      #expect(second == read)
      #expect((host.panes["s1-claude"]?.options["@sb-entered"] == "mark") == written)
      #expect(sim.harnessErrors == [])
    }
  }

  /// sbd sends a write whose answer a silence of 2 seconds takes. `ran` says whether the write reached the host before
  /// the silence. `mover` moves the clock during the caller's wait, for `seconds`, and then `after` happens. `answered`
  /// says whether the caller gets the write's answer, and `written` whether the host has the write in the end.
  /// `missed` is how many answers the link counts as missed. It counts one that came before the shell closed too,
  /// because sbd refuses what it asked the host once the connection is gone.
  @Test(arguments: [
    (false, "a later command", 0.0, "the shell closes", true, true, 1),
    (true, "a later command", 0.0, "the shell closes", true, true, 1),
    (false, "a later command from the state queue", 0.0, "nothing", true, true, 0),
    (false, "a job that sleeps", 3.0, "sbd dies", false, true, 0),
    (false, "a job that sleeps", 3.0, "the shell closes", true, true, 1),
    (true, "a job that sleeps", 3.0, "the shell closes", true, true, 1),
    (false, "a job that sleeps", 3.0, "nothing", true, true, 0),
    (false, "a job that sleeps", 1.0, "sbd dies", false, false, 0),
    (false, "a job that sleeps", 1.0, "the shell closes", false, false, 1),
    (true, "a job that sleeps", 1.0, "the shell closes", false, true, 1),
    (false, "the clock alone", 0.0, "nothing", true, true, 0),
    (false, "the clock alone in a job of the state queue", 3.0, "sbd dies", false, true, 0),
    (false, "the clock alone in a job of the state queue", 3.0, "the shell closes", true, true, 1),
    (false, "the clock alone in a job of the state queue", 1.0, "sbd dies", false, false, 0),
    (false, "the clock alone in a job of the state queue", 1.0, "the shell closes", false, false, 1),
  ])
  func aCommandGetsTheAnswerThatItsFlightEndedWith(
    ran: Bool, mover: String, seconds: Double, after: String, answered: Bool, written: Bool, missed: Int
  ) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      let host = run.world.host
      let shell = run.world.link.shell!
      let service = run.service!
      let tmux = [host.tmuxPath, "-S", "\(host.sbFolder)/tmux.sock", "-f", "\(host.sbFolder)/tmux.conf"]
      let write = tmux + ["set-option", "-p", "-t", "s1-claude", "@sb-entered", "mark"]
      let show = tmux + ["display-message", "-p", "-t", "s1-claude", "#{@sb-entered}"]
      nonisolated(unsafe) var read: String?
      let reads = {
        read = (try? shell.run(show, env: nil, input: nil, timeout: 5, deadline: 8)).map {
          String(decoding: $0.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        }
      }
      sim.atWait = {
        sim.atWait = nil
        let ends = {
          if after == "the shell closes" { shell.close() }
          if after == "sbd dies" { run.sbd?.die() }
        }
        switch mover {
        case "a later command": reads()
        case "a later command from the state queue": service.queue.sync(execute: reads)
        case "a job that sleeps": run.sbd?.sleep(microseconds: UInt32(seconds * 1_000_000))
        case "the clock alone in a job of the state queue":
          // No other job runs between the sleep and the end, so nothing but the end can find the clock past the flight.
          return service.queue.sync {
            run.sbd?.sleep(microseconds: UInt32(seconds * 1_000_000))
            ends()
          }
        default: break
        }
        ends()
      }
      nonisolated(unsafe) var answer: RemoteResult?
      let sends = { answer = try? shell.run(write, env: nil, input: nil, timeout: 5, deadline: 8) }
      run.world.faults.during(.loseAnswer(1, ran: ran, .silence(milliseconds: 2000))) {
        if mover == "the clock alone" { service.queue.sync(execute: sends) } else { sends() }
      }
      #expect((answer?.status == 0) == answered)
      #expect(run.world.link.missed == missed)
      if mover.hasPrefix("a later command") { #expect(read == "mark") }
      #expect((host.panes["s1-claude"]?.options["@sb-entered"] == "mark") == written)
      #expect(sim.harnessErrors == [])
    }
  }

  /// The world notes whether the user pressed Enter on sbd's text with a draft of their own beside it. On a host, sbd
  /// then pastes the original too.
  @Test(arguments: [true, false]) func aPasteTellsWhetherTheUserChangedItsText(drafts: Bool) throws {
    let number = try number(of: "send-keys")
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      run.perform([
        LifecycleStep(.send, 2, .loseAnswer(number, ran: false, .timeout)), LifecycleStep(.advance(milliseconds: 4000)),
      ])
      let claude = try #require(run.world.claude("s1"))
      #expect(claude.box == "Do \(second)")
      if drafts { claude.box += LifecycleRun.draft }
      run.world.pressEnter(claude, byUser: true)
      run.perform([LifecycleStep(.submit), LifecycleStep(.endTurn), LifecycleStep(.advance(milliseconds: 5000))])
      let history = try #require(run.world.history["s1"])
      #expect(history.launches.last?.pastes.dropFirst().first?.changed == drafts)
      #expect(history.changed == (drafts ? [1] : []))
      #expect(run.finish() == [])
      #expect(run.world.history["s1"]?.received == (drafts ? [first, second, second] : [first, second]))
      #expect(sim.harnessErrors == [])
    }
  }

  /// The Enter of a paste gets lost, the user clears the box, and the Enter of the next paste of the message gets lost
  /// too. The user's Enter then takes only the paste whose text is in the box, and claude submits only that one.
  @Test func anEnterTakesOnlyThePasteInTheBox() throws {
    let number = try number(of: "send-keys")
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      run.perform([
        LifecycleStep(.send, 2, .loseAnswer(number, ran: false, .timeout)), LifecycleStep(.advance(milliseconds: 4000)),
        LifecycleStep(
          action: .clearBox, session: 1, token: 9, fault: .loseAnswer(1, ran: false, .timeout), command: "send-keys",
          gap: 5000),
      ])
      let claude = try #require(run.world.claude("s1"))
      try #require(claude.box == "Do \(second)")
      let pastes = { run.world.history["s1"]?.launches.last?.pastes.filter { $0.text.contains(second) } ?? [] }
      #expect(pastes().map(\.inBox) == [false, true])
      run.world.pressEnter(claude, byUser: true)
      #expect(pastes().map { $0.entered?.byUser } == [nil, true])
      #expect(pastes().map(\.inBox) == [false, false])
      #expect(pastes().map(\.submitted) == [false, false])
      run.world.submit(claude)
      #expect(pastes().map(\.submitted) == [false, true])
      #expect(sim.harnessErrors == [])
    }
  }

  /// On a host, sbd pastes the original again after the user's Enter on text that they changed. That paste loses its
  /// Enter too, and sbd restarts, so it pastes no more. The user changes this text too and presses Enter. Claude then
  /// has two prompts with the message, both changed, and docs/sessions.md allows each step.
  @Test func twoPromptsThatTheUserChangedAreOneMessage() throws {
    let number = try number(of: "send-keys")
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      run.perform([
        LifecycleStep(.send, 2, .loseAnswer(number, ran: false, .timeout)), LifecycleStep(.advance(milliseconds: 4000)),
      ])
      let claude = try #require(run.world.claude("s1"))
      claude.box += LifecycleRun.draft
      run.world.pressEnter(claude, byUser: true)
      run.perform([
        LifecycleStep(.submit),
        LifecycleStep(
          action: .endTurn, session: 1, token: 9, fault: .loseAnswer(1, ran: false, .timeout), command: "send-keys"),
        LifecycleStep(.advance(milliseconds: 5000)), LifecycleStep(.restart),
        LifecycleStep(.advance(milliseconds: 5000)),
      ])
      #expect(claude.box == "Do \(second)")
      claude.box += LifecycleRun.draft
      run.world.pressEnter(claude, byUser: true)
      run.perform([LifecycleStep(.submit), LifecycleStep(.endTurn), LifecycleStep(.advance(milliseconds: 20_000))])
      let history = try #require(run.world.history["s1"])
      #expect(history.received == [first, second, second])
      #expect(history.changed == [1, 2])
      #expect(run.finish() == [])
      #expect(sim.harnessErrors == [])
    }
  }

  /// One job of sbd reads the prompt box and pastes. A silence takes the answer of `held` before the host ran it, and a
  /// later job sends a command during the silence. The host then runs `held` first, and the world notes it for the job
  /// that sent it.
  @Test(arguments: ["capture-pane", "paste-buffer"])
  func aCommandThatASilenceHeldBackRunsAsTheJobThatSentIt(_ held: String) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      let host = run.world.host
      let shell = run.world.link.shell!
      let tmux = [host.tmuxPath, "-S", "\(host.sbFolder)/tmux.sock", "-f", "\(host.sbFolder)/tmux.conf"]
      let send = { (args: [String], input: Data?) in
        _ = try? shell.run(tmux + args, env: nil, input: input, timeout: 5, deadline: 8)
      }
      nonisolated(unsafe) var due: Int64?
      nonisolated(unsafe) var others: [Int64?] = []
      sim.send(on: .global(), after: 0.1, owner: run.sbd) {
        due = sim.running?.due
        send(["load-buffer", "-b", "sb-s1", "-"], Data("typed".utf8))
        for command in [
          ["capture-pane", "-p", "-t", "s1-claude"], ["paste-buffer", "-b", "sb-s1", "-t", "=s1-claude:"],
        ] {
          guard command[0] == held else {
            send(command, nil)
            continue
          }
          run.world.faults.during(.loseAnswer(1, ran: false, .silence(milliseconds: 2000))) { send(command, nil) }
        }
      }
      sim.send(on: .global(), after: 1, owner: run.sbd) {
        others.append(sim.running?.due)
        send(["display-message", "-p", "-t", "s1-claude", "#{@sb-entered}"], nil)
      }
      sim.advance(to: sim.microseconds + 5_000_000)
      let paste = try #require(run.world.history["s1"]?.launches.last?.pastes.last)
      #expect(run.world.faults.missed == [held])
      #expect(others.count == 1 && others[0] != due)
      #expect(paste.readEmpty)
      #expect(paste.decided == due)
      #expect(paste.t >= (others[0] ?? .max))
      #expect(sim.harnessErrors == [])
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
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      run.perform([
        LifecycleStep(.dropLink()), LifecycleStep(.send, 2), LifecycleStep(.advance(milliseconds: 5000)),
        LifecycleStep(.tick),
      ])
      #expect(run.messages[second]?.reply == .accepted)
      #expect(run.queued("s1") == ["Do \(second)"])
      #expect(run.events("s1").contains { $0.kind == "link_down" })
      run.perform([
        LifecycleStep(.restoreLink), LifecycleStep(.advance(milliseconds: 60_000)), LifecycleStep(.tick),
        LifecycleStep(.advance(milliseconds: 5000)),
        LifecycleStep(.tick), LifecycleStep(.advance(milliseconds: 5000)),
      ])
      #expect(deliveries(run, of: second) == ["pasting", "delivered"])
      #expect(run.finish() == [])
      #expect(sim.harnessErrors == [])
    }
  }

  /// The hooks that ran while the link was down, or whose connection closed on the way, reach sbd from the spool.
  @Test(arguments: [true, false]) func aHookThatItsConnectionLostComesFromTheSpool(ranBeforeTheDrop: Bool) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      run.perform([LifecycleStep(.send, 2)])
      let submits = { run.events("s1").count { $0.kind == "UserPromptSubmit" } }
      let submit = LifecycleStep(.submit, delaysHook: true)
      run.perform(ranBeforeTheDrop ? [submit, LifecycleStep(.dropLink())] : [LifecycleStep(.dropLink()), submit])
      run.perform([LifecycleStep(.deliverHooks(newestFirst: false))])
      #expect(run.world.history["s1"]?.received == [first, second])
      #expect(submits() == 1)
      run.perform([
        LifecycleStep(.restoreLink), LifecycleStep(.tick), LifecycleStep(.advance(milliseconds: 5000)),
        LifecycleStep(.tick),
      ])
      #expect(submits() == 2)
      #expect(run.finish() == [])
      #expect(sim.harnessErrors == [])
    }
  }

  /// sbd puts hooks that arrive within its window in the order of their ids. A later one is out of order.
  @Test(arguments: [100, 5000]) func theHostsHooksCanArriveInTheWrongOrder(gap: Int) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      run.perform([
        LifecycleStep(.send, 2), LifecycleStep(.submit, delaysHook: true), LifecycleStep(.endTurn),
        LifecycleStep(.advance(milliseconds: gap)),
        LifecycleStep(.deliverHooks(newestFirst: true)), LifecycleStep(.advance(milliseconds: 1000)),
      ])
      let kinds = run.events("s1").map(\.kind).filter { ["UserPromptSubmit", "Stop"].contains($0) }
      let inOrder = ["UserPromptSubmit", "Stop"]
      #expect(kinds == inOrder + (gap < 250 ? inOrder : inOrder.reversed()))
      #expect(run.finish() == [])
      #expect(sim.harnessErrors == [])
    }
  }

  @Test func sbdPutsHooksThatArriveTogetherInTheOrderOfTheirIds() throws {
    for newestFirst in [false, true] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun.idleOnTheHost(sim)
        defer { run.close() }
        run.perform([
          LifecycleStep(.send, 2), LifecycleStep(.submit, delaysHook: true), LifecycleStep(.endTurn, delaysHook: true),
          LifecycleStep(.deliverHooks(newestFirst: newestFirst)), LifecycleStep(.advance(milliseconds: 1000)),
        ])
        let inOrder = ["UserPromptSubmit", "Stop"]
        #expect(run.events("s1").map(\.kind).filter { inOrder.contains($0) } == inOrder + inOrder)
        #expect(sim.harnessErrors == [])
      }
    }
  }

  /// Each thread of sbd that needs the host waits for the one that prepares or reads it.
  @Test func workThatNeedsTheHostWaitsForItsReconcile() throws {
    for waits in 0..<12 {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun.idleOnTheHost(sim)
        defer { run.close() }
        run.perform([
          LifecycleStep(.dropLink()), LifecycleStep(.restoreLink), LifecycleStep(.tick),
          LifecycleStep(.advance(milliseconds: 400)),
          LifecycleStep(.send, 2), LifecycleStep(.tick, during: waits), LifecycleStep(.advance(milliseconds: 60_000)),
          LifecycleStep(.tick),
          LifecycleStep(.endTurn, during: waits),
        ])
        #expect(run.finish() == [], "\(waits) waits")
        #expect(run.world.history["s1"]?.received == [first, second])
        #expect(sim.harnessErrors == [])
      }
    }
  }

  @Test func manyRestartsWithAHostLeaveNoFileOpen() throws {
    let counts = try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idleOnTheHost(sim)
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

  /// A paste counts as made after a read of an empty prompt box only when sbd used the answer of that read.
  @Test(arguments: [
    ("sbd gets the answer", true), ("the read's time limit ends it", false), ("a short silence holds it back", true),
    ("no read", false), ("a later read by the same job shows the user's text", false),
    ("a later read by another job shows the user's text", true),
    ("a later read by another job shows the box empty", true),
  ]) func aPasteReadAnEmptyBoxOnlyWhenSbdUsedTheAnswer(_ read: String, readEmpty: Bool) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idleOnTheHost(sim)
      defer { run.close() }
      let host = run.world.host
      let shell = try #require(run.world.link.shell)
      let tmux = [host.tmuxPath, "-S", "\(host.sbFolder)/tmux.sock", "-f", "\(host.sbFolder)/tmux.conf"]
      let send = { (args: [String], input: Data?) in
        (try? shell.run(tmux + args, env: nil, input: input, timeout: 5, deadline: 8))?.status
      }
      let capture = ["capture-pane", "-p", "-t", "s1-claude"]
      let timeout = LifecycleFault.loseAnswer(1, ran: true, .timeout)
      nonisolated(unsafe) var status: Int32?
      sim.send(on: .global(), after: 0.1, owner: run.sbd) {
        switch read {
        case "the read's time limit ends it": run.world.faults.during(timeout) { status = send(capture, nil) }
        case "a short silence holds it back":
          run.world.faults.during(.loseAnswer(1, ran: false, .silence(milliseconds: 2000))) {
            status = send(capture, nil)
          }
        case "no read": break
        default: status = send(capture, nil)
        }
        if read.hasPrefix("a later read") {
          if read.hasSuffix("the user's text") { try? #require(run.world.claude("s1")).box = LifecycleRun.draft }
          if read.contains("the same job") {
            _ = send(capture, nil)
          } else {
            sim.run(as: (number: -1, due: sim.now)) { _ = send(capture, nil) }
          }
        }
        _ = send(["load-buffer", "-b", "sb-s1", "-"], Data("typed".utf8))
        _ = send(["paste-buffer", "-b", "sb-s1", "-t", "=s1-claude:"], nil)
      }
      sim.advance(to: sim.microseconds + 20_000_000)
      let expected: Int32? = read == "no read" ? nil : read == "the read's time limit ends it" ? 143 : 0
      #expect(status == expected)
      let paste = try #require(run.world.history["s1"]?.launches.last?.pastes.last)
      #expect(paste.text == "typed")
      #expect(paste.readEmpty == readEmpty)
      #expect(sim.harnessErrors == [])
    }
  }
}
