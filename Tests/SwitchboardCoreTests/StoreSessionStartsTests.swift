import Foundation
import Testing

@testable import SwitchboardCore

/// A stored session of `kind`, made at `created`.
private func storedSession(_ id: String, created: Int64, started: Bool, kind: SessionKind = .work) -> Session {
  var s = kindSession(kind)
  s.id = id
  s.created = created
  s.started = started
  return s
}

/// The `session_starts` table: the first time sbd started claude in each session. It outlives the session, so the
/// You panel can count sessions after they are removed.
@Suite struct StoreSessionStartsTests {
  @Test func aRecordedStartIsReadBack() throws {
    try withStore { store in
      try store.recordSessionStart(id: "s1", t: 100, kind: .work)

      #expect(try store.sessionStarts(since: 0, kind: .work) == [100])
    }
  }

  /// INSERT OR IGNORE keeps the first time, so a relaunch never moves a session's start.
  @Test func aSecondRecordKeepsTheFirstTime() throws {
    try withStore { store in
      try store.recordSessionStart(id: "s1", t: 200, kind: .work)

      try store.recordSessionStart(id: "s1", t: 100, kind: .work)
      try store.recordSessionStart(id: "s1", t: 300, kind: .work)

      #expect(try store.sessionStarts(since: 0, kind: .work) == [200])
    }
  }

  @Test func sinceIncludesAStartAtThatTime() throws {
    try withStore { store in
      for (id, t) in [("a", Int64(100)), ("b", 200), ("c", 300)] {
        try store.recordSessionStart(id: id, t: t, kind: .work)
      }

      #expect(try store.sessionStarts(since: 200, kind: .work).sorted() == [200, 300])
    }
  }

  @Test func aReadReturnsOnlyTheStartsOfItsKind() throws {
    try withStore { store in
      try store.recordSessionStart(id: "w", t: 100, kind: .work)
      try store.recordSessionStart(id: "m", t: 150, kind: .manager)
      try store.recordSessionStart(id: "o", t: 175, kind: .operator)

      #expect(try store.sessionStarts(since: 0, kind: .work) == [100])
      #expect(try store.sessionStarts(since: 0, kind: .manager) == [150])
    }
  }

  @Test func aStartOutlivesTheSessionsDeletion() throws {
    try withStore { store in
      let s = storedSession("s1", created: 50, started: true)
      try store.save(s)
      try store.recordSessionStart(id: s.id, t: 100, kind: .work)

      try store.delete(session: SessionRemoval(id: s.id, name: s.name))

      #expect(try store.sessions().isEmpty)
      #expect(try store.sessionStarts(since: 0, kind: .work) == [100])
    }
  }

  @Test func aStartOutlivesTheConnection() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    do {
      let store = try Store(path: "\(dir)/sb.db")
      try store.recordSessionStart(id: "s1", t: 100, kind: .work)
    }

    let reopened = try Store(path: "\(dir)/sb.db")

    #expect(try reopened.sessionStarts(since: 0, kind: .work) == [100])
  }

  // MARK: Oldest

  @Test func anEmptyTableHasNoOldestStart() throws {
    try withStore { store in
      let oldest = try store.oldestSessionStart(kind: .work)

      #expect(oldest == nil)
    }
  }

  @Test func theOldestStartIsTheEarliestOfItsKind() throws {
    try withStore { store in
      try store.recordSessionStart(id: "a", t: 300, kind: .work)
      try store.recordSessionStart(id: "b", t: 100, kind: .work)
      try store.recordSessionStart(id: "m", t: 50, kind: .manager)

      #expect(try store.oldestSessionStart(kind: .work) == 100)
    }
  }

  @Test func aKindWithNoStartsHasNoOldestStart() throws {
    try withStore { store in
      try store.recordSessionStart(id: "m", t: 50, kind: .manager)

      #expect(try store.oldestSessionStart(kind: .work) == nil)
    }
  }

  // MARK: Backfill

  @Test func backfillRecordsAStartedWorkSessionAtItsCreation() throws {
    try withStore { store in
      try store.backfillSessionStarts([storedSession("s1", created: 1_000, started: true)])

      #expect(try store.sessionStarts(since: 0, kind: .work) == [1_000])
    }
  }

  @Test func backfillSkipsASessionThatNeverStarted() throws {
    try withStore { store in
      try store.backfillSessionStarts([storedSession("s1", created: 1_000, started: false)])

      #expect(try store.sessionStarts(since: 0, kind: .work).isEmpty)
    }
  }

  /// v1 counts work sessions only, so a started conversation must not count as one.
  @Test(arguments: [SessionKind.manager, .chat, .operator, .operatorChat])
  func backfillCountsNoOtherKindAsWork(_ kind: SessionKind) throws {
    try withStore { store in
      try store.backfillSessionStarts([storedSession("s1", created: 1_000, started: true, kind: kind)])

      #expect(try store.sessionStarts(since: 0, kind: .work).isEmpty)
    }
  }

  @Test func backfillTakesOnlyTheStartedWorkSessionsOfAMix() throws {
    try withStore { store in
      try store.backfillSessionStarts([
        storedSession("a", created: 1_000, started: true),
        storedSession("b", created: 2_000, started: false),
        storedSession("c", created: 3_000, started: true, kind: .manager),
        storedSession("d", created: 4_000, started: true),
      ])

      #expect(try store.sessionStarts(since: 0, kind: .work).sorted() == [1_000, 4_000])
    }
  }

  /// An imported session started outside Switchboard. Its `imported` event marks it, also on an install that stored
  /// the import before sbd recorded starts.
  @Test func backfillSkipsAnImportedSession() throws {
    try withStore { store in
      try store.append(Event(session: "s1", t: 1_000, kind: "imported"))

      try store.backfillSessionStarts([
        storedSession("s1", created: 1_000, started: true), storedSession("s2", created: 2_000, started: true),
      ])

      #expect(try store.sessionStarts(since: 0, kind: .work) == [2_000])
    }
  }

  @Test func backfillKeepsAStartThatSbdRecorded() throws {
    try withStore { store in
      try store.recordSessionStart(id: "s1", t: 5_000, kind: .work)

      try store.backfillSessionStarts([storedSession("s1", created: 1_000, started: true)])

      #expect(try store.sessionStarts(since: 0, kind: .work) == [5_000])
    }
  }
}
