import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// An older sbd named the background session Operator. At start, sbd renames it to Follow-through once, so that the
/// Operator chat can take the name. The rename changes only the name, so the session's id still addresses its waits,
/// schedules, reports, and events.
@Suite struct OperatorChatMigrationTests {
  static let opId = "sop001"
  static let workId = "swork1"
  static let chatId = "schat1"
  static let waitId = "w1"
  static let scheduleId = "sch001"
  static let report: JSON = ["text": "PR #12 is green. Merge it?", "needsYou": true]

  /// A background session that an older sbd stored as Operator, with a wait, a schedule, and an open report.
  func olderOperator() throws -> Session {
    var op = Session(
      id: Self.opId, name: Manager.operatorChatName, cwd: "/tmp", claudeSessionId: "c-op", created: 0)
    op.manager = true
    op.isOperator = true
    op.mcp = []
    op.mcpScoped = true
    op.waits = [Wait(id: Self.waitId, kind: .manual, note: "ask Alex", created: 1, then: .notify)]
    op.addSchedule(
      try ScheduleRequest(every: "30m", prompt: "check the queue", by: nil).makeSchedule(id: Self.scheduleId, now: 1))
    return op
  }

  /// Seeds the store of a fresh home with the older operator and its events, then starts `starts` sbds on that home
  /// in turn. It hands the body the last one.
  func afterStarts(
    _ starts: Int, seed: (Store) throws -> Void = { _ in }, _ body: (Service, Store) throws -> Void
  ) throws {
    try withService { service, home in
      try service.store.save(try olderOperator())
      _ = try service.store.append(Event(session: Self.opId, t: 10, kind: "report", data: Self.report))
      try seed(service.store)
      var last: Service?
      for _ in 0..<starts {
        let started = try Service(home: home, sbPath: "/usr/bin/true")
        defer { for site in started.sites.all.values { site.link.disconnect() } }
        try started.load()
        started.queue.sync {}
        last = started
      }
      try body(try #require(last), service.store)
    }
  }

  func renamedEvents(_ store: Store) throws -> [Event] {
    try store.events(session: Self.opId, kinds: ["renamed"])
  }

  @Test(.timeLimit(.minutes(1)))
  func theStartRenamesTheOperatorToFollowThrough() throws {
    try afterStarts(1) { service, _ in
      #expect(service.queue.sync { service.entries[Self.opId]?.session.name } == Manager.operatorName)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theStartSavesTheNewName() throws {
    try afterStarts(1) { _, store in
      let name = try store.sessions().first { $0.id == Self.opId }?.name
      #expect(name == Manager.operatorName)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theStartRecordsOneRenamedEventWithTheNewName() throws {
    try afterStarts(1) { _, store in
      let renamed = try renamedEvents(store)
      #expect(renamed.count == 1)
      #expect(renamed.first?.data["name"]?.string == Manager.operatorName, "\(renamed.map(\.data.text))")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theRenamedSessionKeepsItsIdAndKind() throws {
    try afterStarts(1) { service, _ in
      let renamed = service.queue.sync {
        service.entries.values.map(\.session).filter { $0.name == Manager.operatorName }
      }
      #expect(renamed.map(\.id) == [Self.opId])
      #expect(renamed.map(\.kind) == [.operator])
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theRenamedSessionKeepsItsWait() throws {
    try afterStarts(1) { service, _ in
      let waits = service.queue.sync { service.entries[Self.opId]?.session.waits ?? [] }
      #expect(waits.map(\.id) == [Self.waitId])
      #expect(waits.map(\.kind) == [.manual])
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theRenamedSessionKeepsItsSchedule() throws {
    try afterStarts(1) { service, _ in
      let schedules = service.queue.sync { service.entries[Self.opId]?.session.allSchedules ?? [] }
      #expect(schedules.map(\.id) == [Self.scheduleId])
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theRenamedSessionKeepsItsEvents() throws {
    try withService { service, home in
      try service.store.save(try olderOperator())
      _ = try service.store.append(Event(session: Self.opId, t: 10, kind: "report", data: Self.report))
      let before = try service.store.events(session: Self.opId)
      let started = try Service(home: home, sbPath: "/usr/bin/true")
      defer { for site in started.sites.all.values { site.link.disconnect() } }

      try started.load()
      started.queue.sync {}

      let after = try service.store.events(session: Self.opId)
      #expect(Array(after.prefix(before.count)) == before, "\(after.map(\.kind))")
    }
  }

  /// The report stays open: sbd closes it only for the user's message or acknowledgment.
  @Test(.timeLimit(.minutes(1)))
  func theRenamedSessionsReportStaysOpen() throws {
    try afterStarts(1) { service, _ in
      #expect(service.queue.sync { service.entries[Self.opId]?.facts.openReports.count } == 1)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aSecondStartRecordsNoSecondRename() throws {
    try afterStarts(2) { service, store in
      let renamed = try renamedEvents(store)
      #expect(renamed.count == 1)
      #expect(service.queue.sync { service.entries[Self.opId]?.session.name } == Manager.operatorName)
    }
  }

  /// Only the background session takes the new name. A work session that an older sbd let keep the name Operator
  /// is not the operator.
  @Test(.timeLimit(.minutes(1)))
  func theStartLeavesAWorkSessionNamedOperator() throws {
    let seed = { (store: Store) in
      try store.save(
        Session(id: Self.workId, name: Manager.operatorChatName, cwd: "/tmp", claudeSessionId: "c-work", created: 0))
    }
    try afterStarts(1, seed: seed) { service, store in
      #expect(service.queue.sync { service.entries[Self.workId]?.session.name } == Manager.operatorChatName)
      let renamed = try store.events(session: Self.workId, kinds: ["renamed"])
      #expect(renamed.isEmpty)
    }
  }

  /// An older sbd let a work session take a name that is now reserved. The name still finds the reserved kind's
  /// session.
  @Test(.timeLimit(.minutes(1)))
  func followThroughFindsTheOperatorBesideAWorkSessionWithTheName() throws {
    let seed = { (store: Store) in
      try store.save(
        Session(id: Self.workId, name: Manager.operatorName, cwd: "/tmp", claudeSessionId: "c-work", created: 0))
    }
    try afterStarts(1, seed: seed) { service, _ in
      let found = try service.queue.sync { try service.lookup(["session": .string(Manager.operatorName)]) }
      #expect(found == Self.opId)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func operatorFindsTheChatBesideAWorkSessionWithTheName() throws {
    let seed = { (store: Store) in
      try store.save(
        Session(id: Self.workId, name: Manager.operatorChatName, cwd: "/tmp", claudeSessionId: "c-work", created: 0))
      var chat = Session(
        id: Self.chatId, name: Manager.operatorChatName, cwd: "/tmp", claudeSessionId: "c-chat", created: 2)
      chat.manager = true
      chat.operatorChat = true
      try store.save(chat)
    }
    try afterStarts(1, seed: seed) { service, _ in
      let found = try service.queue.sync { try service.lookup(["session": .string(Manager.operatorChatName)]) }
      #expect(found == Self.chatId)
    }
  }

  /// A reserved name finds only its kind's session, so a retried `sb rm Follow-through` can't remove the work
  /// session. The work session's id still finds it.
  @Test(.timeLimit(.minutes(1)))
  func followThroughFindsNoWorkSessionWithTheNameWhenNoOperatorExists() throws {
    try withService { service, home in
      try service.store.save(
        Session(id: Self.workId, name: Manager.operatorName, cwd: "/tmp", claudeSessionId: "c-work", created: 0))
      let started = try Service(home: home, sbPath: "/usr/bin/true")
      defer { for site in started.sites.all.values { site.link.disconnect() } }

      try started.load()
      started.queue.sync {}

      #expect(throws: (any Error).self) {
        try started.queue.sync { try started.lookup(["session": .string(Manager.operatorName)]) }
      }
      let byId = try started.queue.sync { try started.lookup(["session": .string(Self.workId)]) }
      #expect(byId == Self.workId)
    }
  }

  /// An operator that already has its new name gets no rename.
  @Test(.timeLimit(.minutes(1)))
  func theStartLeavesFollowThroughAsItIs() throws {
    try withService { service, home in
      var op = try olderOperator()
      op.name = Manager.operatorName
      try service.store.save(op)
      let started = try Service(home: home, sbPath: "/usr/bin/true")
      defer { for site in started.sites.all.values { site.link.disconnect() } }

      try started.load()
      started.queue.sync {}

      #expect(try renamedEvents(service.store).isEmpty)
      #expect(started.queue.sync { started.entries[Self.opId]?.session.name } == Manager.operatorName)
    }
  }
}
