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
        let run = try LifecycleRun.idle(sim)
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

  // MARK: Random runs

  /// It fails only for an error of the simulation. `LifecycleFaultTests` holds the long runs.
  @Test func randomRunsStayInsideTheSimulation() throws {
    for seed in UInt64(30_000)..<30_020 {
      let outcome = try LifecycleOutcome.of(LifecyclePlan(seed: seed))
      #expect(outcome.harnessErrors == [], "seed \(seed)")
      for v in outcome.violations { print("LIFECYCLE seed \(seed): \(v)") }
    }
  }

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
