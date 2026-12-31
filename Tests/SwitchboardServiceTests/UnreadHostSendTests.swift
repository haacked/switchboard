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

  /// What `install` does with the read that shows claude.
  enum Taken: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case kept = "sbd keeps the read"
    case olderThanHeld = "sbd holds a later read of the dead pane"
    case olderThanPaneChange = "sbd changed a pane on the host after the read began"
  }

  private static let host = SiteKey.host("mini")

  /// Makes the session s1 on the host and stores a message for it while sbd has no read of the host. It runs on the
  /// state queue.
  private func storeUnreadMessage(_ service: Service) throws -> Event {
    let s = remoteSession("s1")
    try service.store.save(s)
    service.entries["s1"] = Service.Entry(session: s)
    service.record("s1", "started")
    // A read 1 ms before the message must begin between the two messages.
    let earlier = try service.queueMessage("s1", "earlier", by: .you)
    while nowMs() <= earlier.t + 1 { Thread.sleep(forTimeInterval: 0.001) }
    return try service.queueMessage("s1", "next", by: .you)
  }

  /// A read of the host that began at `taken` and shows the session's Claude pane.
  private func read(_ service: Service, at taken: Int64, dead: Bool = false) -> Service.Snapshot {
    var read = Service.Snapshot()
    read.taken = taken
    read.panes[service.paneName("s1", .claude)] = PaneRow(pid: 4242, dead: dead, clients: 0)
    if !dead { read.claudePids["s1"] = 4242 }
    return read
  }

  private func launchSeenEvents(_ service: Service) throws -> Int {
    try service.store.events(session: "s1", kinds: [SessionFacts.launchSeenEvent]).count
  }

  /// A read that began before the message can end after it, and says nothing about claude at the send. A read that
  /// began after it shows that claude ran then, also when sbd doesn't keep the read.
  @Test(arguments: [(-1, false), (0, false), (1, true)], Taken.allCases)
  func onlyAReadThatBeganAfterTheMessageShowsThatItWaited(_ began: (offset: Int64, waited: Bool), _ taken: Taken)
    throws
  {
    try withHostService { service, _ in
      try service.queue.sync {
        let sent = try storeUnreadMessage(service)
        switch taken {
        case .kept: break
        case .olderThanHeld: service.install(read(service, at: sent.t + 2, dead: true), onSite: Self.host)
        case .olderThanPaneChange: service.siteStates[Self.host, default: SiteState()].paneChangedAt = sent.t + 2
        }
        for _ in 0..<2 { service.install(read(service, at: sent.t + began.offset), onSite: Self.host) }

        service.record("s1", "exited")

        #expect(service.entries["s1"]?.facts.launchEnd == (began.waited ? .ended : .sentSince))
      }
      #expect(try launchSeenEvents(service) == (began.waited ? 1 : 0))
    }
  }

  /// The mark stays while the log lacks the event, so a replay of the log decides as the running sbd does.
  @Test(arguments: [false, true])
  func aReadWhoseEventTheStoreRefusesLeavesTheNextReadToRecordIt(readsAgain: Bool) throws {
    try withHostService { service, home in
      try service.queue.sync {
        let sent = try storeUnreadMessage(service)
        try changeSchema(
          home,
          "CREATE TRIGGER refuse_seen BEFORE INSERT ON events WHEN NEW.kind = '\(SessionFacts.launchSeenEvent)' "
            + "BEGIN SELECT RAISE(ABORT, 'refused by the test'); END")
        service.install(read(service, at: sent.t + 1), onSite: Self.host)
        #expect(service.entries["s1"]?.facts.launchEnd == .sentUnread)
        try changeSchema(home, "DROP TRIGGER refuse_seen")
        if readsAgain { service.install(read(service, at: sent.t + 2), onSite: Self.host) }

        service.record("s1", "exited")

        #expect(service.entries["s1"]?.facts.launchEnd == (readsAgain ? .ended : .sentSince))
      }
      #expect(try launchSeenEvents(service) == (readsAgain ? 1 : 0))
    }
  }

  /// The Mac's clock can move back while sbd is down. Each read of the next run began after the message, whatever
  /// its time says.
  @Test(arguments: [(-60_000, true, true), (0, true, true), (1, true, true), (1, false, false)])
  func aReadAfterARestartCountsWhateverItsTime(_ offset: Int64, _ running: Bool, _ waited: Bool) throws {
    try withHostService { service, home in
      let sent = try service.queue.sync { try storeUnreadMessage(service) }
      let restarted = try Service(home: home, sbPath: "/usr/bin/true")
      defer { for link in restarted.sites.all.values.map(\.link) { link.disconnect() } }
      try onLargeStack { try restarted.load() }
      restarted.queue.sync {
        restarted.install(read(restarted, at: sent.t + offset, dead: !running), onSite: Self.host)

        restarted.record("s1", "exited")

        #expect(restarted.entries["s1"]?.facts.launchEnd == (waited ? .ended : .sentSince))
      }
      #expect(try launchSeenEvents(restarted) == (waited ? 1 : 0))
    }
  }
}
