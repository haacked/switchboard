import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

// A `try` inside `#expect` fails to compile in these closures. Each check therefore binds the thrown value first.

private let hourMs: Int64 = 3_600_000

/// sbd's clock at the migration, on a whole second.
private let start: Int64 = nowMs() / 1000 * 1000

/// The end of the snoozes that still run. It is not on a whole second, because `sb snooze --for` never was.
private let ahead: Int64 = start + hourMs + 123

/// The `snooze` event as the released sbd stored it.
private func snooze(until: Int64) -> (String, JSON) { ("snooze", ["until": .number(Double(until))]) }
private let unsnoozeEvent: (String, JSON) = ("unsnooze", [:])
private let pausedEvent: (String, JSON) = ("paused", ["by": "you", "since": 1])
private let permissionRequest: (String, JSON) = (
  "PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "touch x"]]
)
private let unpausedEvent: (String, JSON) = ("unpaused", ["by": "you"])

/// Programs that do nothing, so that a resume or a start runs no claude and no tmux on this Mac.
private let inert: [String: JSON] = [
  "claude": "/usr/bin/true", "tmux": "/usr/bin/true", "triage": ["enabled": false],
]

private func started(_ id: String, _ kind: SessionKind = .work, host: String? = nil) -> Session {
  var s = session(id, kind)
  s.started = true
  s.host = host
  return s
}

extension Store {
  /// Stores the session with a log that holds `events`, one a millisecond.
  fileprivate func seed(_ s: Session, _ events: [(String, JSON)]) throws {
    try save(s)
    for (offset, (kind, data)) in events.enumerated() {
      _ = try append(Event(session: s.id, t: start - 10_000 + Int64(offset), kind: kind, data: data))
    }
  }

  fileprivate func count(_ id: String, _ kind: String) throws -> Int { try events(session: id, kinds: [kind]).count }
}

extension Service {
  /// Adds the session to the entries and to the store, with the facts that a replay of `events` gives.
  fileprivate func seed(_ s: Session, _ events: [(String, JSON)]) throws {
    try queue.sync {
      try store.seed(s, events)
      var entry = Entry(session: s)
      for event in try store.events(session: s.id) { entry.facts.apply(event) }
      entries[s.id] = entry
    }
  }

  /// Migrates every session when none is pending, as sbd's start does, and else the pending ones, as its tick does.
  fileprivate func migrate(at now: Int64 = start) {
    queue.sync { migrateSnoozes(pendingSnoozes.isEmpty ? Set(entries.keys) : pendingSnoozes, now: now) }
  }

  fileprivate func pause(of id: String) -> Pause? { queue.sync { entries[id]?.session.pause } }

  fileprivate func pausedEvents(_ id: String) throws -> Int { try queue.sync { try store.count(id, "paused") } }

  fileprivate func change(_ id: String, _ change: (inout Session) -> Void) throws {
    try queue.sync { try update(id, change) }
  }

  /// Shows sbd an answered read of mini, with no panes.
  fileprivate func readHost(_ facts: BoxFacts) {
    queue.sync {
      var read = Snapshot()
      read.taken = nowMs()
      read.connection = facts.epoch
      siteStates[.host("mini"), default: SiteState()].reconciledOn = facts.epoch
      install(read, onSite: .host("mini"))
    }
  }

  /// Ends the pause as the `resume` op does, without starting claude.
  fileprivate func endPause(_ id: String) throws {
    try queue.sync {
      try update(id) { $0.pause = nil }
      _ = record(id, "unpaused", unpausedEvent.1)
    }
  }
}

private func withMigration(_ body: (Service) throws -> Void) throws {
  try withHostService(config: inert) { service, _ in try body(service) }
}

/// A session that the migration leaves alone.
private struct LeftAlone: Sendable {
  var events: [(String, JSON)]
  var kind = SessionKind.work
  var done = false
}

/// A snooze that an older sbd left running becomes a pause with the same end. sbd deletes nothing from the old log.
@Suite struct SnoozeMigrationTests {
  // MARK: What the migration pauses

  @Test(.timeLimit(.minutes(1)))
  func aRunningSnoozeBecomesYourPauseNamedSnoozed() throws {
    try withMigration { service in
      try service.seed(started("s1"), [snooze(until: ahead)])

      service.migrate()

      let pause = try #require(service.pause(of: "s1"))
      #expect(pause.by == .you)
      #expect(pause.from == nil)
      #expect(pause.reason == "snoozed")
      #expect(pause.message == nil)
      #expect(pause.remindAt == nil)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theMigratedPauseEndsAtTheSnoozesOwnMillisecond() throws {
    try withMigration { service in
      try service.seed(started("s1"), [snooze(until: ahead)])

      service.migrate()

      let condition = try #require(service.pause(of: "s1")?.until)
      #expect(condition.kind == .date)
      #expect(condition.until == ahead)
      #expect(condition.by == .you)
      #expect(condition.then == .resume)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theMigrationStoresThePauseAndOnePausedEvent() throws {
    try withMigration { service in
      try service.seed(started("s1"), [snooze(until: ahead)])

      service.migrate()

      let stored = try service.store.sessions().first { $0.id == "s1" }?.pause
      let events = try service.pausedEvents("s1")
      #expect(stored?.until?.until == ahead)
      #expect(events == 1)
    }
  }

  private static let migrating: [Named<[(String, JSON)]>] = [
    Named("aLaterSnoozeReplacesAnExpiredOne", [snooze(until: start - 1), snooze(until: ahead)]),
    Named("aLaterSnoozeReplacesTheEnd", [snooze(until: ahead + hourMs), snooze(until: ahead)]),
    Named("aSnoozeAfterAnUnsnooze", [snooze(until: ahead + hourMs), unsnoozeEvent, snooze(until: ahead)]),
    Named("aSnoozeAfterAResume", [pausedEvent, unpausedEvent, snooze(until: ahead)]),
    Named(
      "anOrdinaryEventAfterTheSnooze",
      [snooze(until: ahead), ("note", ["text": "x"]), ("job", ["count": 0])]
    ),
  ]

  @Test(.timeLimit(.minutes(1)), arguments: migrating)
  private func theLastRunningSnoozeSetsTheEnd(_ log: Named<[(String, JSON)]>) throws {
    try withMigration { service in
      try service.seed(started("s1"), log.value)

      service.migrate()

      #expect(service.pause(of: "s1")?.until?.until == ahead)
    }
  }

  // MARK: What the migration leaves alone

  private static let leftAlone: [Named<LeftAlone>] = [
    Named("noSnooze", LeftAlone(events: [])),
    Named("expired", LeftAlone(events: [snooze(until: start - 1)])),
    Named("endsNow", LeftAlone(events: [snooze(until: start)])),
    Named("aLaterSnoozeExpired", LeftAlone(events: [snooze(until: ahead), snooze(until: start - 1)])),
    Named("unsnoozed", LeftAlone(events: [snooze(until: ahead), unsnoozeEvent])),
    Named("pausedAndResumedAfterIt", LeftAlone(events: [snooze(until: ahead), pausedEvent, unpausedEvent])),
    Named("snoozeWithoutUntil", LeftAlone(events: [("snooze", [:])])),
    Named("markedDone", LeftAlone(events: [snooze(until: ahead)], done: true)),
    Named("managerConversation", LeftAlone(events: [snooze(until: ahead)], kind: .manager)),
    Named("operator", LeftAlone(events: [snooze(until: ahead)], kind: .operator)),
    Named("operatorChat", LeftAlone(events: [snooze(until: ahead)], kind: .operatorChat)),
    Named("projectChat", LeftAlone(events: [snooze(until: ahead)], kind: .chat)),
  ]

  /// The second session shows that the migration ran.
  @Test(.timeLimit(.minutes(1)), arguments: leftAlone)
  private func aSessionWithoutARunningSnoozeIsNotPaused(_ shape: Named<LeftAlone>) throws {
    try withMigration { service in
      var s = started("s1", shape.value.kind)
      s.done = shape.value.done
      let log = shape.value.events
      try service.seed(s, log)
      try service.seed(started("control"), [snooze(until: ahead)])

      service.migrate()

      let events = try service.pausedEvents("s1")
      #expect(service.pause(of: "s1") == nil)
      #expect(events == log.filter { $0.0 == "paused" }.count)
      #expect(service.pause(of: "control") != nil)
    }
  }

  /// The older sbd let the user snooze a paused session, so the snooze can come after the pause.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      Named("pausedAfterTheSnooze", [snooze(until: ahead), pausedEvent]),
      Named("snoozedAfterThePause", [pausedEvent, snooze(until: ahead)]),
    ])
  private func aPausedSessionKeepsItsPause(_ log: Named<[(String, JSON)]>) throws {
    try withMigration { service in
      let own = Pause(by: .you, reason: "waiting on the deploy", since: 1, message: "check the deploy")
      var s = started("s1")
      s.pause = own
      try service.seed(s, log.value)
      try service.seed(started("control"), [snooze(until: ahead)])

      service.migrate()

      let events = try service.pausedEvents("s1")
      #expect(service.pause(of: "s1") == own)
      #expect(events == 1)
      #expect(service.pause(of: "control") != nil)
    }
  }

  // MARK: The migration runs once

  @Test(.timeLimit(.minutes(1)))
  func aSecondMigrationAddsNoPause() throws {
    try withMigration { service in
      try service.seed(started("s1"), [snooze(until: ahead)])
      service.migrate()
      let first = try #require(service.pause(of: "s1"))

      service.migrate(at: start + 1000)

      let events = try service.pausedEvents("s1")
      #expect(service.pause(of: "s1") == first)
      #expect(events == 1)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aMigratedSessionThatYouResumeEarlyStaysResumed() throws {
    try withMigration { service in
      try service.seed(started("s1"), [snooze(until: ahead)])
      service.migrate()
      try #require(service.pause(of: "s1") != nil)
      try service.endPause("s1")

      service.migrate(at: start + 1000)

      let events = try service.pausedEvents("s1")
      #expect(service.pause(of: "s1") == nil)
      #expect(events == 1)
    }
  }

  // MARK: A refused migration

  @Test(.timeLimit(.minutes(1)))
  func aSessionWhoseHostIsDownMigratesOnceSbdReadsTheHost() throws {
    try withReadyService(config: inert) { _, service, facts in
      try service.seed(started("s1", host: "mini"), [snooze(until: ahead)])
      service.migrate()
      let whileDown = try service.pausedEvents("s1")
      try #require(service.pause(of: "s1") == nil)
      try #require(whileDown == 0)
      service.readHost(facts)

      service.migrate(at: start + 5000)

      let events = try service.pausedEvents("s1")
      #expect(service.pause(of: "s1")?.until?.until == ahead)
      #expect(events == 1)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [Int64(0), 1])
  func aSnoozeThatEndsWhileItsHostIsDownIsNotMigrated(pastTheEnd: Int64) throws {
    try withReadyService(config: inert) { _, service, facts in
      try service.seed(started("s1", host: "mini"), [snooze(until: ahead)])
      try service.seed(started("control", host: "mini"), [snooze(until: ahead + hourMs)])
      service.migrate()
      service.readHost(facts)

      service.migrate(at: ahead + pastTheEnd)

      #expect(service.pause(of: "s1") == nil)
      #expect(service.pause(of: "control") != nil)
    }
  }

  /// A follow-up has no folder until it starts.
  @Test(.timeLimit(.minutes(1)))
  func aFollowupThatHasNotStartedMigratesOnceItHasAFolder() throws {
    try withMigration { service in
      var s = started("s1")
      s.started = false
      s.cwd = ""
      try service.seed(s, [snooze(until: ahead)])
      service.migrate()
      try #require(service.pause(of: "s1") == nil)
      try service.change("s1") {
        $0.cwd = "/tmp"
        $0.started = true
      }

      service.migrate(at: start + 5000)

      #expect(service.pause(of: "s1")?.until?.until == ahead)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aRefusedSessionDoesNotKeepTheNextOneFromMigrating() throws {
    try withMigration { service in
      try service.seed(started("a", host: "mini"), [snooze(until: ahead)])
      try service.seed(started("b"), [snooze(until: ahead)])

      service.migrate()

      #expect(service.pause(of: "a") == nil)
      #expect(service.pause(of: "b") != nil)
    }
  }

  /// The state of a pending session can change until sbd can pause it, so the retry reads the log again.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      Named("aPromptOpened", [permissionRequest]),
      Named("youPausedAndResumed", [pausedEvent, unpausedEvent]),
    ])
  private func aPendingSessionWhoseSnoozeEndedIsNotMigrated(_ later: Named<[(String, JSON)]>) throws {
    try withMigration { service in
      for id in ["s1", "control"] {
        var s = started(id)
        s.cwd = ""
        try service.seed(s, [snooze(until: ahead)])
      }
      service.migrate()
      try #require(service.queue.sync { service.pendingSnoozes } == ["s1", "control"])
      for (kind, data) in later.value { _ = service.queue.sync { service.record("s1", kind, data) } }
      for id in ["s1", "control"] { try service.change(id) { $0.cwd = "/tmp" } }

      service.migrate(at: start + 5000)

      #expect(service.pause(of: "s1") == nil)
      #expect(service.pause(of: "control") != nil)
      #expect(service.queue.sync { service.pendingSnoozes }.isEmpty)
    }
  }

  /// The removal job deletes a paused session with the messages it holds, so it must not find a new pause.
  @Test(.timeLimit(.minutes(1)))
  func aSessionBeingDeletedMigratesOnceItsRemovalEnds() throws {
    try withMigration { service in
      try service.seed(started("s1"), [snooze(until: ahead)])
      _ = service.queue.sync { service.removing.insert("s1") }
      service.migrate()
      let whileRemoving = service.pause(of: "s1")
      _ = service.queue.sync { service.removing.remove("s1") }

      service.migrate(at: start + 5000)

      #expect(whileRemoving == nil)
      #expect(service.pause(of: "s1")?.until?.until == ahead)
    }
  }

  // MARK: The stop

  /// Gives session `s1` a running claude with `child` as its process, which this run of sbd confirmed.
  private func withRunningClaude(_ body: (Service, Process) throws -> Void) throws {
    try withSleepingChild { child in
      try withMigration { service in
        // Without a SessionStart, sbd reads the claude as exiting and stops nothing.
        try service.seed(started("s1"), [("SessionStart", ["source": "startup"]), snooze(until: ahead)])
        service.queue.sync {
          service.mac.snapshot.panes["s1-claude"] = live(Int(child.processIdentifier))
          service.mac.snapshot.claudePids["s1"] = Int(child.processIdentifier)
          service.entries["s1"]?.callsConfirmed = true
        }
        try body(service, child)
      }
    }
  }

  private func hook(_ service: Service, _ kind: String) throws {
    let payload: JSON = [
      "hook_event_name": .string(kind), "session_id": "c-s1", "tool_name": "Bash", "tool_use_id": "t1",
      "tool_input": ["command": "make test"],
    ]
    _ = try service.queue.sync { try service.hook(["session": "s1", "payload": payload]) }
  }

  private func stopIssued(_ service: Service) -> Bool {
    service.queue.sync { service.entries["s1"]?.pauseStopIssued == true }
  }

  @Test(.timeLimit(.minutes(1)))
  func theMigrationStopsAnIdleClaude() throws {
    try withRunningClaude { service, _ in
      service.migrate()

      #expect(stopIssued(service))
    }
  }

  /// The stop comes `toolResultMs` after the call, once claude has saved the result.
  @Test(.timeLimit(.minutes(1)))
  func theMigrationLetsARunningToolCallFinish() throws {
    try withRunningClaude { service, child in
      try hook(service, "PreToolUse")

      service.migrate()

      #expect(service.pause(of: "s1") != nil)
      #expect(!stopIssued(service))
      #expect(child.isRunning)
      try hook(service, "PostToolUse")
      #expect(!stopIssued(service))
      service.queue.sync { service.enforcePause("s1", now: nowMs() + Service.toolResultMs) }
      #expect(stopIssued(service))
    }
  }

  // MARK: The end

  @Test(.timeLimit(.minutes(1)))
  func aMigratedSnoozeResumesAtItsEndWithItsCondition() throws {
    try withMigration { service in
      try service.seed(started("s1"), [snooze(until: ahead)])
      service.migrate()

      service.queue.sync { service.resolveDueWaits(now: ahead - 1) }
      let before = service.pause(of: "s1")
      service.queue.sync { service.resolveDueWaits(now: ahead) }

      #expect(before != nil)
      #expect(service.pause(of: "s1") == nil)
      let resumed = try service.store.events(session: "s1", kinds: ["unpaused"])
      #expect(resumed.count == 1)
      #expect(resumed.first?.data["by"] == "sbd")
      #expect(resumed.first?.data["pause"]?["until"]?["until"]?.int.map(Int64.init) == ahead)
      let sent = try service.store.events(session: "s1", kinds: ["sent"]).compactMap { $0.data["text"]?.string }
      #expect(sent.count == 1)
      #expect(sent.first?.hasPrefix("Switchboard: You were paused by you (snoozed).") == true, "\(sent)")
    }
  }

  // MARK: sbd's start

  /// Seeds a fresh home, then starts one sbd on it for each of `between`'s elements and one more. Each element runs
  /// on the store after the start before it.
  private func afterStarts(
    _ s: Session, _ events: [(String, JSON)], between: [(Store) throws -> Void] = [],
    _ body: (Service, Store) throws -> Void
  ) throws {
    try withHostService(hosts: [:], config: inert) { service, home in
      try service.store.seed(s, events)
      var last = try startSbd(home)
      for change in between {
        try change(service.store)
        last = try startSbd(home)
      }
      try body(last, service.store)
    }
  }

  private func startSbd(_ home: Home) throws -> Service {
    let service = try Service(home: home, sbPath: "/usr/bin/true")
    defer { for site in service.sites.all.values { site.link.disconnect() } }
    try service.load()
    service.queue.sync {}
    return service
  }

  @Test(.timeLimit(.minutes(1)))
  func sbdsStartMigratesARunningSnooze() throws {
    try afterStarts(started("s1"), [snooze(until: ahead)]) { service, store in
      let events = try store.count("s1", "paused")
      #expect(service.pause(of: "s1")?.until?.until == ahead)
      #expect(events == 1)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aSecondStartAfterTheMigrationAddsNoPause() throws {
    try afterStarts(started("s1"), [snooze(until: ahead)], between: [{ _ in }]) { service, store in
      let events = try store.count("s1", "paused")
      #expect(service.pause(of: "s1")?.until?.until == ahead)
      #expect(events == 1)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aStartAfterTheMigratedSessionResumedAddsNoPause() throws {
    let resume = { (store: Store) in
      var s = try #require(try store.sessions().first { $0.id == "s1" })
      try #require(s.pause != nil)
      s.pause = nil
      try store.save(s)
      _ = try store.append(Event(session: "s1", t: nowMs(), kind: "unpaused", data: unpausedEvent.1))
    }
    try afterStarts(started("s1"), [snooze(until: ahead)], between: [resume]) { service, store in
      let events = try store.count("s1", "paused")
      #expect(service.pause(of: "s1") == nil)
      #expect(events == 1)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aTickMigratesASessionThatTheStartCouldNotPause() throws {
    var s = started("s1")
    s.started = false
    s.cwd = ""
    try afterStarts(s, [snooze(until: ahead)]) { service, _ in
      try #require(service.pause(of: "s1") == nil)
      try service.change("s1") {
        $0.cwd = "/tmp"
        $0.started = true
      }

      service.tick()

      #expect(service.pause(of: "s1")?.until?.until == ahead)
    }
  }

  // MARK: Old logs

  @Test(arguments: [snooze(until: ahead), unsnoozeEvent])
  func anOldSnoozeEventMovesNoActivityAndNoVerdict(_ kind: String, _ data: JSON) {
    var facts = SessionFacts()
    facts.apply(Event(session: "s1", t: 0, kind: "UserPromptSubmit", data: ["prompt": "go"]))
    facts.apply(Event(session: "s1", t: 1, kind: "Stop", data: ["last_assistant_message": "Done."]))
    let late = 3 * Attention.staleAfterMs
    var withSnooze = facts

    withSnooze.apply(Event(session: "s1", t: late, kind: kind, data: data))

    let verdict = Attention.evaluate(started("s1"), withSnooze, now: late + 1)
    #expect(withSnooze.lastActivity == facts.lastActivity)
    #expect(verdict.state == .stale)
    #expect(verdict == Attention.evaluate(started("s1"), facts, now: late + 1))
  }

  /// The migration reads these kinds, so a hook must never be recorded as one of them.
  @Test func noHookIsRecordedAsASnooze() {
    #expect(Set(SessionFacts.hookKinds).isDisjoint(with: ["snooze", "unsnooze"]))
  }

  // MARK: The removed ops

  @Test(.timeLimit(.minutes(1)), arguments: ["snooze", "unsnooze"])
  func sbdRefusesTheRemovedOpAndRecordsNothing(_ op: String) throws {
    try withMigration { service in
      // A running snooze keeps an older `unsnooze` from refusing for another reason.
      try service.seed(started("s1"), [snooze(until: nowMs() + hourMs)])

      let response = service.handleOnLargeStack(Request(op: op, args: ["session": "s1"]))

      let events = try service.store.events(session: "s1").map(\.kind)
      #expect(!response.ok)
      #expect(response.error?.contains("unknown request \(op)") == true, "\(response.error ?? "no error")")
      #expect(events == ["snooze"])
    }
  }
}
