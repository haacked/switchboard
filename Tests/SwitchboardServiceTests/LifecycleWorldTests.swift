import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// The simulated machine under a real `Service`, and the checks that a run makes on the simulation itself.
@Suite(.timeLimit(.minutes(2))) struct LifecycleWorldTests {
  let first = MessageToken.text(1)
  let second = MessageToken.text(2)

  @Test func aLocalSessionRunsFromLaunchThroughRestart() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      #expect(run.sendsToFirst(first))
      #expect(run.world.claude("s1")?.launchPrompt == "Do \(first)")
      run.claude("s1") { run.world.reportStart($0) }
      run.claude("s1") { run.world.submit($0) }
      #expect(run.world.history["s1"]?.received == [first])
      run.advance(seconds: 5)

      #expect(run.sendsToFirst(second))
      #expect(run.queued("s1") == ["Do \(second)"])
      run.claude("s1") { run.world.endTurn($0) }
      run.advance(seconds: 5)
      #expect(run.queued("s1") == [])
      run.claude("s1") { run.world.submit($0) }
      #expect(run.world.history["s1"]?.received == [first, second])
      run.claude("s1") { run.world.endTurn($0) }

      run.claude("s1") { run.world.end($0, reports: true) }
      run.advance(seconds: 1)
      run.tick()
      #expect(run.world.claude("s1") == nil)
      #expect(run.sendsToFirst(MessageToken.text(3)))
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
      run.world.faults.during(.crashAtWrite(2)) { #expect(!run.sendsToFirst(first)) }
      #expect(run.service == nil)
      run.revive()
      let after = run.events("s1").dropFirst(before.count)
      #expect(after.map(\.kind) == ["sent"])
      // The log queues only a message whose `sent` says that it waits. A launch's own prompt doesn't.
      #expect(run.queued("s1").isEmpty == !after.contains(where: Delivery.awaitsDelivered))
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
        run.world.faults.during(.crashAtCommand(command, ran: ran)) { _ = run.sendsToFirst(first) }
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
      run.world.faults.during(.refuseWrites(first: 1, count: 1)) { #expect(!run.sendsToFirst(first)) }
      #expect(run.world.faults.refused == ["s1 sent"])
      #expect(run.service != nil)
      #expect(run.sendsToFirst(second))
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
      #expect(run.sendsToFirst(first))
      #expect(sim.harnessErrors == [])
      #expect(throws: APIError.self) { try run.service!.mac.terminals().run(command) }
      #expect(sim.harnessErrors.count == 1)
      #expect(sim.harnessErrors.first?.contains("does not model") == true)
    }
  }

  /// The world notes at each launch whether sbd held the session as started when tmux started claude.
  @Test func aLaunchTellsWhetherSbdHeldTheSessionAsStarted() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idle(sim)
      defer { run.close() }
      run.perform([LifecycleStep(.stop), LifecycleStep(.advance(milliseconds: 1000)), LifecycleStep(.send, 2)])
      let mac = run.world.mac
      let server = ["-S", "\(mac.sbFolder)/tmux.sock", "-f", "\(mac.sbFolder)/tmux.conf"]
      #expect(
        run.world.run(mac.tmuxPath, server + ["respawn-pane", "-k", "-t", "s1-claude"], input: nil, on: mac).status == 0
      )
      #expect(run.world.history["s1"]?.launches.map(\.startKnown) == [false, true, nil])
      #expect(sim.harnessErrors == [])
    }
  }

  /// tmux takes an Enter for a dead pane. That Enter comes too late only for a paste whose text was still in the box.
  @Test(arguments: [false, true]) func anEnterForADeadPaneIsTooLateOnlyForAPasteInTheBox(cleared: Bool) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idle(sim)
      defer { run.close() }
      let mac = run.world.mac
      let server = ["-S", "\(mac.sbFolder)/tmux.sock", "-f", "\(mac.sbFolder)/tmux.conf"]
      let tmux = { (args: [String], input: Data?) in
        run.world.run(mac.tmuxPath, server + args, input: input, on: mac).status
      }
      let claude = try #require(run.world.claude("s1"))
      #expect(tmux(["load-buffer", "-b", "sb-s1-claude", "-"], Data("Do \(first)".utf8)) == 0)
      #expect(tmux(["paste-buffer", "-d", "-p", "-b", "sb-s1-claude", "-t", "=s1-claude:"], nil) == 0)
      try #require(claude.box == "Do \(first)")
      if cleared { run.world.clearBox(claude) }
      run.world.end(claude, reports: false)
      #expect(tmux(["send-keys", "-t", "=s1-claude:", "Enter"], nil) == 0)
      #expect(run.world.history["s1"]?.launches[0].pastes.map(\.enteredTooLate) == [!cleared])
      #expect(sim.harnessErrors == [])
    }
  }

  /// claude refuses a flag that doesn't fit its conversation, as `IntegrationTests/Fixtures/claude-stub` does.
  @Test(arguments: [
    ("--session-id", false, true, true), ("--resume", false, true, false), ("--session-id", true, true, false),
    ("--resume", true, true, true), ("--resume", false, false, false), ("--session-id", true, false, false),
  ])
  func aClaudeStartsOnlyWithTheFlagThatFitsItsTranscript(
    _ flag: String, hasTranscript: Bool, prompt: Bool, starts: Bool
  ) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      #expect(run.sendsToFirst(first))
      if hasTranscript {
        run.claude("s1") { claude in
          run.world.reportStart(claude)
          run.world.submit(claude)
          run.world.endTurn(claude)
        }
      }
      let mac = run.world.mac
      let path = "\(mac.sbFolder)/sessions/s1/claude.sh"
      var launcher = try String(contentsOfFile: path, encoding: .utf8)
      try #require(launcher.contains(" '--session-id' ") && launcher.contains(" '--' "))
      launcher = launcher.replacingOccurrences(of: " '--session-id' ", with: " '\(flag)' ")
      // The launch gets a message of its own, which no earlier claude had.
      try #require(launcher.contains(first))
      launcher = launcher.replacingOccurrences(of: first, with: second)
      run.messages[second] = SimMessage(token: second, session: "s1", reply: .accepted)
      if !prompt { launcher = String(launcher[..<launcher.range(of: " '--' ")!.lowerBound]) + "\n" }
      try launcher.write(toFile: path, atomically: true, encoding: .utf8)
      run.world.nextScreen["s1"] = .trust
      let server = ["-S", "\(mac.sbFolder)/tmux.sock", "-f", "\(mac.sbFolder)/tmux.conf"]
      let respawn = run.world.run(
        mac.tmuxPath, server + ["respawn-pane", "-k", "-t", "s1-claude"], input: nil, on: mac)
      #expect(respawn.status == 0)
      let launch = try #require(run.world.history["s1"]?.launches.last)
      #expect(run.world.history["s1"]?.launches.count == 2)
      #expect((run.world.claude("s1") != nil) == starts)
      #expect((launch.ended == nil) == starts)
      #expect(!launch.reported)
      #expect(launch.refused == !starts)
      #expect(launch.prompt == (prompt ? [second] : []))
      // A claude that refused its flag read nothing, so its prompt is no loss that the docs excuse.
      let history = try #require(run.world.history["s1"])
      #expect(history.unreadPrompt(second, stoppedForPause: []) == nil)
      if !starts {
        let lost = run.check().filter { $0.token == second }
        #expect(lost.map(\.property) == [.lost])
        #expect(lost.allSatisfy { $0.detail.contains(prompt ? "claude 2 had it and ended" : "no claude had it") })
      }
      // A claude that refuses its flag shows no screen, so the next one still shows the screen that waits.
      #expect((run.world.nextScreen["s1"] == nil) == starts)
      let screen = run.world.run(mac.tmuxPath, server + ["capture-pane", "-p", "-t", "s1-claude"], input: nil, on: mac)
      let refusal = hasTranscript ? "is already in use" : "No conversation found"
      #expect(screen.stdout.contains(refusal) == !starts)
      #expect(sim.harnessErrors == [])
    }
  }

  // MARK: Work that overlaps

  @Test func aCrashInThePasteLeavesTheMessageToTheUser() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idle(sim)
      defer { run.close() }
      // The paste's own wait comes after its text and before its Enter.
      sim.atWait = { if !run.world.history["s1"]!.launches[0].pasted.isEmpty { run.sbd?.die() } }
      #expect(run.sendsToFirst(second))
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
          let run = try LifecycleRun.idle(sim)
          defer { run.close() }
          run.perform([
            LifecycleStep(.send, 2, .crashAtCommand(command, ran: ran))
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
        let run = try LifecycleRun.idle(sim)
        defer { run.close() }
        run.perform([
          LifecycleStep(.tick), LifecycleStep(.typeDraft, during: waits),
          LifecycleStep(.restart, during: nests ? 0 : nil),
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

  // MARK: Random runs

  @Test func aSeedGivesTheSameRunTwice() throws {
    #expect(LifecyclePlan(seed: 30_007) == LifecyclePlan(seed: 30_007))
    let plan = LifecyclePlan(seed: 30_007)
    let runs = try (0..<2).map { _ in try LifecycleOutcome.of(plan) }
    #expect(runs[0].traces == runs[1].traces)
    #expect(runs[0].violations == runs[1].violations)
  }

  @Test func theSeedsDrawEveryActionAndFault() {
    let steps = (UInt64(30_000)..<30_100).flatMap { LifecyclePlan(seed: $0).steps }
    let names = Set(steps.map { String("\($0.action)".prefix { $0.isLetter }) })
    #expect(
      names == [
        "send", "waitUntil", "resolveWait", "pause", "resume", "done", "undone", "open", "stop", "show", "reportStart",
        "submit", "endTurn", "exit", "typeDraft", "clearBox", "pressEnter", "deliverHooks", "tick", "restart",
        "dropLink", "restoreLink", "advance",
      ])
    #expect(Set(steps.compactMap(\.fault?.kind)) == Set(LifecycleFault.Kind.allCases))
  }

  /// A refused write strikes the sessions that it names, and those that its transaction wrote before it, because the
  /// store rolls those writes back. One that names no session in a transaction that wrote none strikes no session.
  @Test(arguments: refusedWrites)
  func aRefusedWriteStrikesTheSessionsOfItsTransaction(_ writes: [String], strikes: Set<String>) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim, sessions: 3)
      defer { run.close() }
      let write = try #require(run.service?.store.beforeWrite)
      // The store counts neither the start of a transaction nor a rollback as a write.
      let counted = writes.count { !["BEGIN", "ROLLBACK"].contains($0) }
      run.world.faults.during(.refuseWrites(first: counted, count: 1)) {
        for (i, name) in writes.enumerated() {
          let refused: Bool
          do {
            switch name {
            case "host cleanup": try write("DELETE FROM host_events WHERE host = ?", ["mini"])
            case let name where name.hasPrefix("event "):
              let args: [Any] = [String(name.dropFirst(6)), Int64(1), "note", "{}"]
              try write("INSERT INTO events (session, t, kind, data) VALUES (?, ?, ?, ?)", args)
            default: try write(name, [])
            }
            refused = false
          } catch {
            refused = true
          }
          #expect(refused == (i == writes.count - 1), "\(name)")
        }
      }
      let evidence = LifecycleEvidence(run)
      let struck = evidence.sessions.filter { $0.value.strikes.contains { $0.effect.hasPrefix("refused ") } }
      #expect(Set(struck.keys) == strikes)
      #expect(sim.harnessErrors == [])
    }
  }

  /// A load that the store refuses throws, and launchd starts sbd again 10 seconds later. The restart is the start of
  /// the load that finished, so what the store refused during the load that threw came before it.
  @Test(arguments: [1, 2, 3]) func aRestartIsTheStartOfTheLoadThatFinished(refusing first: Int) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idle(sim)
      defer { run.close() }
      let asked = sim.now
      run.perform([LifecycleStep(.restart, 9, .refuseWrites(first: first, count: 1))])
      let refused = run.world.faults.strikes.filter { $0.effect.hasPrefix("refused ") }.map(\.t)
      let restart = try #require(run.restartTimes.last)
      // The load of an idle run makes two writes.
      #expect(refused.count == (first < 3 ? 1 : 0))
      #expect(run.restarts == 1)
      #expect(run.loadTimes.count == 1 + refused.count)
      #expect(run.loadTimes.first == asked + 1000)
      #expect(restart == run.loadTimes.last)
      #expect(refused.allSatisfy { $0 < restart })
      #expect(run.newestEvents[restart] != nil)
      #expect(run.service != nil)
      #expect(sim.harnessErrors == [])
    }
  }

  /// A load that throws can have recorded `delivery_unknown` for a paste, so each load counts as a restart for a
  /// message that sbd left to the user. The times are 10 and 5 ms before the load that threw, 5 and 10 ms after its
  /// start, and 5 and 10 ms after the start of the load that finished.
  @Test(arguments: [(1, 2, true), (1, 4, true), (2, 4, true), (0, 1, false), (2, 3, false), (4, 5, false)])
  func aLoadThatThrewAlsoLeavesAMessageToTheUser(pasting: Int, unknown: Int, left: Bool) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idle(sim)
      defer { run.close() }
      run.perform([LifecycleStep(.restart, 9, .refuseWrites(first: 1, count: 1))])
      try #require(run.loadTimes.count == 2)
      let (threw, finished) = (run.loadTimes[0], run.loadTimes[1])
      try #require(finished - threw > 10)
      let times = [threw - 10, threw - 5, threw + 5, threw + 10, finished + 5, finished + 10]
      let text = JSON.object(["text": .string("Do \(second)")])
      let log = [
        Event(id: 1, session: "s1", t: times[pasting], kind: "pasting", data: text),
        Event(id: 2, session: "s1", t: times[unknown], kind: "delivery_unknown", data: text),
      ]
      #expect(run.leftToTheUser(log) == (left ? [second] : []))
    }
  }

  /// `Service.stop` goes by its snapshot, so sbd can send a second SIGTERM to a claude that it stopped and that has
  /// not ended yet. A claude that ends by itself is not stopped.
  @Test(arguments: [
    ("while the claude that sbd stopped ends", [0, 5]), ("after it ended", [0]),
    ("a closed pane while it ends", [0, 5]),
    ("while claude ends by itself", []),
  ]) func eachStopOfAClaudeIsNoted(_ second: String, after: [Int64]) throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idle(sim)
      defer { run.close() }
      let (world, mac) = (run.world, run.world.mac)
      let claude = try #require(world.claude("s1"))
      let first = sim.now
      if second == "while claude ends by itself" {
        claude.ending = true
      } else {
        world.signal(claude.pid, SIGTERM, on: mac)
      }
      run.advance(seconds: second == "after it ended" ? 1 : 0.005)
      if second == "a closed pane while it ends" {
        let server = ["-S", "\(mac.sbFolder)/tmux.sock", "-f", "\(mac.sbFolder)/tmux.conf"]
        #expect(
          world.run(mac.tmuxPath, server + ["kill-session", "-t", "=s1-claude"], input: nil, on: mac).status == 0)
      } else {
        world.signal(claude.pid, SIGTERM, on: mac)
      }
      let launch = try #require(world.history["s1"]?.launches.last)
      #expect(launch.stops == after.map { first + $0 })
      #expect(launch.stoppedAt == (after.isEmpty ? nil : first))
      #expect(sim.harnessErrors == [])
    }
  }

  /// sbd itself sends that second SIGTERM when the user stops the session twice.
  @Test func sbdCanStopAClaudeTwice() throws {
    try Simulation.onItsThread { sim in
      let run = try LifecycleRun.idle(sim)
      defer { run.close() }
      run.perform([LifecycleStep(.stop), LifecycleStep(.stop)])
      #expect(run.world.history["s1"]?.launches.last?.stops.count == 2)
      #expect(run.events("s1").count { $0.kind == "stopped" } == 2)
      #expect(sim.harnessErrors == [])
    }
  }

  @Test func sbdTicksByItselfOnlyWhenAskedTo() throws {
    for ticks in [true, false] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun(sim)
        defer { run.close() }
        run.ticksByItself = ticks
        run.perform([
          LifecycleStep(.open), LifecycleStep(.exit(reports: false)), LifecycleStep(.advance(milliseconds: 3000)),
        ])
        #expect((run.world.history["s1"]!.launches[0].endSeen != nil) == ticks)
        #expect(sim.harnessErrors == [])
      }
    }
  }

  @Test func aClaudeWithAPaceWorksByItselfAndCanHang() throws {
    for reliability in [1.0, 0] {
      try Simulation.onItsThread { sim in
        let run = try LifecycleRun(sim)
        defer { run.close() }
        run.world.pace = ClaudePace(reliability: reliability)
        #expect(run.sendsToFirst(first))
        run.advance(seconds: 10)
        let claude = run.world.claude("s1")!
        #expect(claude.reported == (reliability == 1))
        #expect(claude.steps == (reliability == 1 ? 3 : 0))
        // A step of the plan moves a claude that hangs.
        if reliability == 0 { run.claude("s1") { run.world.reportStart($0) } }
        #expect(claude.reported)
        #expect(sim.harnessErrors == [])
      }
    }
  }

  @Test func manyRestartsLeaveNoFileOpen() throws {
    let counts = try Simulation.onItsThread { sim in
      let run = try LifecycleRun(sim)
      defer { run.close() }
      #expect(run.sendsToFirst(first))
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

/// The writes of each row, of which the store refuses the last, and the sessions that the refusal strikes.
private let refusedWrites: [([String], Set<String>)] = [
  (["event s1"], ["s1"]), (["BEGIN", "event s1", "COMMIT"], ["s1"]),
  (["BEGIN", "event s1", "host cleanup", "COMMIT"], ["s1"]), (["BEGIN", "event s1", "event s2"], ["s1", "s2"]),
  (["BEGIN", "event s2", "host cleanup"], ["s2"]), (["host cleanup"], []),
  (["BEGIN", "host cleanup", "host cleanup", "COMMIT"], []), (["BEGIN", "event s1", "COMMIT", "host cleanup"], []),
  (["BEGIN", "event s1", "ROLLBACK", "event s2"], ["s2"]), (["BEGIN", "event s1", "COMMIT", "BEGIN", "COMMIT"], []),
]
