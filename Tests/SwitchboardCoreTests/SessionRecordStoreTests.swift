import Foundation
import Testing

@testable import SwitchboardCore

/// A removal that carries a closing record saves it in the transaction that deletes the session, so a session is
/// never gone without its record and never has a record while it lives.
@Suite struct SessionRecordStoreTests {
  static let session = Session(id: "s1", name: "flags-cache", cwd: "/tmp/a", claudeSessionId: "u1", created: 5)

  static func record(_ id: String = session.id, project: String? = "g1", projectName: String? = "Flags")
    -> SessionRecord
  {
    var r = SessionRecord(id: id, name: session.name, project: project, projectName: projectName, removed: 1_000)
    r.prompt = "Cache the flags."
    r.replies = [SessionRecord.Reply(t: 10, text: "It's done; 100% of \"flags\" are cached. ☕")]
    r.card = SessionRecord.Card(title: "Review the cache", summary: "The PR is ready.")
    r.pr = SessionRecord.PR(
      repo: "acme/widgets", number: 12, title: "Cache the flags", url: "https://github.com/acme/widgets/pull/12",
      state: .open)
    return r
  }

  static let removal = SessionRemoval(id: session.id, name: session.name, record: record())

  /// Runs `body` with a store that holds the session with an event and a snapshot, and the path of its database.
  private func withSeededStore(_ body: (Store, String) throws -> Void) throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/sb.db"
    let store = try Store(path: path)
    try store.save(Self.session)
    try store.append(Event(session: Self.session.id, t: 1, kind: "SessionStart"))
    try store.save(snapshot: "{}", session: Self.session.id)
    try body(store, path)
  }

  /// Checks through a new connection that the session still has all its rows and that nothing says it was removed.
  private func expectUntouched(_ path: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let store = try Store(path: path)
    #expect(try store.sessions() == [Self.session], sourceLocation: sourceLocation)
    #expect(try store.events(session: Self.session.id).count == 1, sourceLocation: sourceLocation)
    #expect(try store.snapshot(session: Self.session.id) == "{}", sourceLocation: sourceLocation)
    #expect(try store.removedSessions().isEmpty, sourceLocation: sourceLocation)
    #expect(try store.sessionRecords().isEmpty, sourceLocation: sourceLocation)
  }

  @Test func deleteSavesTheRecordAndDeletesTheSession() throws {
    try withSeededStore { store, path in
      try store.delete(session: Self.removal)

      let reopened = try Store(path: path)
      #expect(try reopened.sessionRecords() == [Self.record()])
      #expect(try reopened.sessions().isEmpty)
      #expect(try reopened.events(session: Self.session.id).isEmpty)
    }
  }

  @Test func aRecordInNoProjectReadsBackWithoutOne() throws {
    try withSeededStore { store, path in
      let record = Self.record(project: nil, projectName: nil)

      try store.delete(session: SessionRemoval(id: Self.session.id, name: Self.session.name, record: record))

      #expect(try Store(path: path).sessionRecords() == [record])
    }
  }

  /// A Manager conversation's removal has no record.
  @Test func aRemovalWithoutARecordSavesNone() throws {
    try withSeededStore { store, _ in
      try store.delete(session: SessionRemoval(id: Self.session.id, name: Self.session.name))

      #expect(try store.sessions().isEmpty)
      #expect(try store.sessionRecords().isEmpty)
    }
  }

  @Test func checkDeletableSavesNoRecord() throws {
    try withSeededStore { store, path in
      try store.checkDeletable(session: Self.removal)

      try expectUntouched(path)
    }
  }

  /// The check and the delete run the same statements, so a record that can't be saved throws from both.
  @Test(arguments: ["checkDeletable", "delete"])
  func aRecordThatCannotBeSavedThrowsAndChangesNothing(_ call: String) throws {
    try withSeededStore { store, path in
      try ResolvedTodoStoreTests.block("INSERT", on: "session_records", in: path)

      #expect(throws: APIError.self) {
        if call == "delete" {
          try store.delete(session: Self.removal)
        } else {
          try store.checkDeletable(session: Self.removal)
        }
      }

      try expectUntouched(path)
    }
  }

  /// A failure of any other statement of the removal takes the record back too.
  @Test(arguments: [
    ("DELETE", "sessions"), ("DELETE", "events"), ("DELETE", "snapshots"), ("INSERT", "removed_sessions"),
  ])
  func aRemovalThatFailsElsewhereLeavesNoRecord(_ statement: String, _ table: String) throws {
    try withSeededStore { store, path in
      try ResolvedTodoStoreTests.block(statement, on: table, in: path)

      #expect(throws: APIError.self) { try store.delete(session: Self.removal) }

      try expectUntouched(path)
    }
  }

  /// The `json` and `project_name` columns of the one stored row.
  private func columns(_ path: String) throws -> [JSON] {
    let sql = "SELECT json_array(json(json), project_name) FROM session_records"
    let r = try runCommand("/usr/bin/sqlite3", ["-cmd", ".timeout 5000", path, sql])
    try #require(r.status == 0, "sqlite3 failed: \(r.stderr)")
    return try #require(JSON.parse(r.stdout)?.array)
  }

  @Test func theJSONHoldsNoneOfTheColumns() throws {
    try withSeededStore { store, path in
      try store.delete(session: Self.removal)

      let keys = try #require(try columns(path)[0].object).keys
      #expect(keys.contains("prompt"))
      #expect(Set(keys).isDisjoint(with: ["id", "project", "projectName", "project_name", "removed"]))
    }
  }

  @Test(arguments: [false, true])
  func aRemovalReplacesTheRowOfItsId(forgotten: Bool) throws {
    try withSeededStore { store, _ in
      try store.delete(session: Self.removal)
      if forgotten { try #require(try store.forgetRecord(session: Self.session.id)) }
      try store.save(Self.session)
      var newer = Self.record(project: "g2", projectName: "Docs")
      newer.removed = 2_000
      newer.prompt = nil

      try store.delete(session: SessionRemoval(id: Self.session.id, name: Self.session.name, record: newer))

      #expect(try store.sessionRecords() == [newer])
    }
  }

  @Test func theNewestRecordComesFirst() throws {
    try withSeededStore { store, _ in
      for (id, removed) in [("a", 1_000), ("b", 3_000), ("c", 2_000), ("d", 2_000)] as [(String, Int64)] {
        var record = Self.record(id)
        record.removed = removed
        try store.delete(session: SessionRemoval(id: id, name: id, record: record))
      }

      #expect(try store.recordRows(project: "g1").map(\.id) == ["b", "d", "c", "a"])
    }
  }

  @Test func movedRecordsCarryTheKeptProject() throws {
    try withSeededStore { store, _ in
      let others = [
        Self.record("a", project: "g3", projectName: "Other"), Self.record("b", project: nil, projectName: nil),
      ]
      for record in others + [Self.record()] {
        try store.delete(session: SessionRemoval(id: record.id, name: record.name, record: record))
      }

      try store.moveRecords(from: "g1", to: SessionGroup(id: "g2", name: "It's \"Docs\"", created: 1))

      let moved = Self.record(project: "g2", projectName: "It's \"Docs\"")
      for (project, record) in [("g2", moved), ("g3", others[0]), (nil, others[1])] as [(String?, SessionRecord)] {
        #expect(try store.recordRows(project: project).map { try $0.record() } == [record])
      }
    }
  }

  /// Another backfill or a removal can write a row after the backfill looked for the sessions without one.
  @Test func aBackfilledRecordNeverReplacesARow() throws {
    try withSeededStore { store, _ in
      try store.delete(session: Self.removal)
      try store.delete(session: SessionRemoval(id: "s2", name: "s2", record: Self.record("s2")))
      try #require(try store.forgetRecord(session: Self.session.id))
      var changed = Self.record("s2")
      changed.prompt = "from the audit"

      #expect(try store.add(backfilled: [Self.record(), changed, Self.record("s3")]) == 1)

      #expect(try store.recordRow(session: Self.session.id) == nil)
      #expect(try store.recordRow(session: "s2")?.record() == Self.record("s2"))
      #expect(try store.recordRow(session: "s3")?.record() == Self.record("s3"))
    }
  }

  /// A forgotten record is never read, but it still holds its project's id, and a merge gives it no name.
  @Test func aForgottenRecordStaysForgottenThroughAMerge() throws {
    try withSeededStore { store, path in
      try store.delete(session: Self.removal)
      try #require(try store.forgetRecord(session: Self.session.id))
      #expect(try store.sessionRecords().isEmpty)
      #expect(try store.recordedProjects() == ["g1"])

      try store.moveRecords(from: "g1", to: SessionGroup(id: "g2", name: "Docs", created: 1))

      #expect(try store.recordedProjects() == ["g2"])
      #expect(try columns(path) == [.null, .null])
      #expect(try store.sessionRecords().isEmpty)
    }
  }
}
