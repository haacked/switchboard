import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// A message that sbd stores while it can't read the session's host, for a claude at a startup dialog (#1289).
@Suite(.timeLimit(.minutes(5))) struct UnreadHostSendTests {
  private static let first = MessageToken.text(1)
  private static let second = MessageToken.text(2)

  /// A claude on the host that shows `screen`, which sbd has recorded, while message 1 waits.
  private func atTheDialog(_ sim: Simulation, _ screen: SimScreen) throws -> LifecycleRun {
    let run = try LifecycleRun(sim, hosted: [1])
    run.perform([LifecycleStep(.show(screen)), LifecycleStep(.send, 1)])
    tick(run, seconds: screen == .unknown ? 45 : 5)
    let recorded = run.events("s1").contains { ["trust_dialog", "startup_screen"].contains($0.kind) }
    try #require(recorded, "\(run.trace("s1"))")
    try #require(run.queued("s1") == ["Do \(Self.first)"])
    return run
  }

  private func tick(_ run: LifecycleRun, seconds: Int) {
    for _ in 0..<seconds { run.perform([LifecycleStep(action: .tick, session: 1, token: 9, gap: 1000)]) }
  }

  /// Sends message 2 while the host doesn't answer sbd's read of its panes.
  private func sendUnread(_ run: LifecycleRun) throws {
    run.perform([
      LifecycleStep(
        action: .send, session: 1, token: 2, fault: .loseAnswer(1, ran: true, .timeout), command: "pane read")
    ])
    try #require(run.world.faults.missed.contains("pane read"))
    try #require(run.queued("s1").last == "Do \(Self.second)")
  }

  private func launches(_ run: LifecycleRun) -> Int { run.world.history["s1"]?.launches.count ?? 0 }

  /// What happens around the send.
  enum Around: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case tickReadTheDeadPane = "a tick read the dead pane before the send"
    case nothingReadTheDeadPane = "no read showed the dead pane before the send"
    case restart = "sbd restarts after the send"
  }

  @Test(arguments: [SimScreen.trust, .unknown], Around.allCases)
  func aMessageSentAfterTheExitStartsClaude(_ screen: SimScreen, _ around: Around) throws {
    try Simulation.onItsThread { sim in
      let run = try atTheDialog(sim, screen)
      defer { run.close() }
      run.perform([LifecycleStep(.exit(reports: false))])
      if around == .tickReadTheDeadPane {
        let service = try #require(run.service)
        let read = try service.readSnapshot(onSite: LifecycleWorld.hostKey)
        service.queue.sync { service.install(read, onSite: LifecycleWorld.hostKey) }
      }
      try sendUnread(run)
      if around == .restart { run.perform([LifecycleStep(.restart)]) }

      tick(run, seconds: 60)

      #expect(launches(run) == 2, "\(run.trace("s1"))")
      run.perform([LifecycleStep(.reportStart)])
      tick(run, seconds: 10)
      #expect(run.queued("s1") == ["Do \(Self.second)"], "\(run.trace("s1"))")
      #expect(sim.harnessErrors == [])
    }
  }

  /// The message waited at the dialog, so the exit leaves the start to the user.
  @Test(arguments: [SimScreen.trust, .unknown], [false, true])
  func aMessageThatWaitedAtTheDialogStartsNothing(_ screen: SimScreen, restarts: Bool) throws {
    try Simulation.onItsThread { sim in
      let run = try atTheDialog(sim, screen)
      defer { run.close() }
      try sendUnread(run)
      tick(run, seconds: 20)
      if restarts {
        run.perform([LifecycleStep(.restart)])
        tick(run, seconds: 5)
      }

      run.perform([LifecycleStep(.exit(reports: false))])
      tick(run, seconds: 60)

      #expect(launches(run) == 1, "\(run.trace("s1"))")
      #expect(run.queued("s1") == ["Do \(Self.first)", "Do \(Self.second)"])
      #expect(sim.harnessErrors == [])
    }
  }

  /// sbd can't tell the order of the exit and the send, so it starts claude again, but only once.
  @Test func aSecondExitAtTheDialogStartsNothing() throws {
    try Simulation.onItsThread { sim in
      let run = try atTheDialog(sim, .trust)
      defer { run.close() }
      run.perform([LifecycleStep(.exit(reports: false))])
      try sendUnread(run)
      run.perform([LifecycleStep(.show(.trust))])
      tick(run, seconds: 60)
      try #require(launches(run) == 2, "\(run.trace("s1"))")

      run.perform([LifecycleStep(.exit(reports: false))])
      tick(run, seconds: 60)

      #expect(launches(run) == 2, "\(run.trace("s1"))")
      #expect(sim.harnessErrors == [])
    }
  }

  /// A read that began before the message can end after it, and says nothing about claude at the send.
  @Test(arguments: [(-1, false), (0, false), (1, true)])
  func onlyAReadThatBeganAfterTheMessageShowsThatItWaited(_ offset: Int64, _ waited: Bool) throws {
    try withHostService { service, _ in
      let key = SiteKey.host("mini")
      let s = remoteSession("s1")
      try service.store.save(s)
      try service.queue.sync {
        service.entries["s1"] = Service.Entry(session: s)
        service.record("s1", "started")
        // The read at offset -1 must begin between the two messages.
        let earlier = try service.queueMessage("s1", "earlier", by: .you)
        while nowMs() <= earlier.t + 1 { Thread.sleep(forTimeInterval: 0.001) }
        let sent = try service.queueMessage("s1", "next", by: .you)
        var read = Service.Snapshot()
        read.taken = sent.t + offset
        read.panes[service.paneName("s1", .claude)] = live(4242)
        read.claudePids["s1"] = 4242
        for _ in 0..<2 { service.install(read, onSite: key) }

        service.record("s1", "exited")

        #expect(service.entries["s1"]?.facts.launchEnd == (waited ? .ended : .sentSince))
      }
      #expect(try service.store.events(session: "s1", kinds: [SessionFacts.launchSeenEvent]).count == (waited ? 1 : 0))
    }
  }
}
