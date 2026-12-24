import Foundation
import Testing
import os

@testable import SwitchboardCore

/// `Store.init` moves the rows of the old `groups` table into `projects`. Each fixture is written with raw SQL
/// through sqlite3 in WAL mode, as an sbd from before the rename left it.
@Suite struct ProjectsTableMigrationTests {
  static let flags = Row("g1", "Flags")
  static let billing = Row("g2", "Rob's \"billing\" ✓")
  static let search = Row("g3", "Search")

  struct Row: Equatable, Sendable {
    var id: String
    var json: String

    init(_ id: String, _ name: String) {
      self.id = id
      // The description holds a newline and an escaped quote, so a copy that rewrites the json text shows.
      let group = SessionGroup(id: id, name: name, description: "Ship the \"cache\".\nThen check it.", created: 5)
      json = (try? JSONCoding.encode(group)) ?? ""
    }

    func renamed(_ name: String) -> Row { Row(id, name) }
  }

  /// The databases that an sbd from before the rename can leave, and that a later open must migrate.
  enum OldShape: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case onlyGroups
    case bothWithNewIds
    case bothWithCollision

    var testDescription: String { rawValue }

    var groups: [Row] {
      typealias T = ProjectsTableMigrationTests
      return switch self {
      case .onlyGroups: [T.flags, T.billing]
      case .bothWithNewIds: [T.billing, T.search]
      case .bothWithCollision: [T.flags.renamed("Old flags"), T.search]
      }
    }

    var projects: [Row]? {
      switch self {
      case .onlyGroups: nil
      case .bothWithNewIds, .bothWithCollision: [ProjectsTableMigrationTests.flags]
      }
    }

    /// The rows that `projects` holds after the migration.
    var migrated: [String: String] {
      var rows = byId(groups)
      for row in projects ?? [] { rows[row.id] = row.json }
      return rows
    }

    func write(_ path: String) throws { try makeDatabase(path, groups: groups, projects: projects) }
  }

  // MARK: Input shapes

  @Test func aFreshDatabaseHasAProjectsTableAndNoGroupsTable() throws {
    let path = try databasePath()
    defer { removeFolder(path) }

    _ = try Store(path: path)

    #expect(try groupTables(path) == ["projects"])
  }

  /// The user can still have notices that an older sbd stored.
  @Test func anOlderNoticesTableKeepsItsRowsAndTakesNoticesOfSavedFiles() throws {
    let path = try databasePath()
    defer { removeFolder(path) }
    try sqlite(
      path,
      """
      CREATE TABLE removal_notices (id INTEGER PRIMARY KEY, session TEXT NOT NULL, name TEXT NOT NULL, message TEXT NOT NULL);
      INSERT INTO removal_notices (session, name, message) VALUES ('a', 'old', 'the branch stayed');
      """)

    let store = try Store(path: path)
    try store.addRemovalNotice(session: "b", name: "new", message: "files", savedFiles: true)

    let notices = try store.removalNotices()
    #expect(notices.map(\.session) == ["a", "b"])
    #expect(notices.map(\.savedFiles) == [nil, true])
  }

  @Test func aPopulatedGroupsTableBecomesTheProjectsTable() throws {
    let path = try databasePath()
    defer { removeFolder(path) }
    let shape = OldShape.onlyGroups
    try shape.write(path)

    let store = try Store(path: path)

    #expect(try groupTables(path) == ["projects"])
    #expect(try rows("projects", path) == shape.migrated)
    #expect(try store.groups().map(\.id) == ["g1", "g2"])
  }

  @Test func anEmptyGroupsTableBecomesAnEmptyProjectsTable() throws {
    let path = try databasePath()
    defer { removeFolder(path) }
    try makeDatabase(path, groups: [])

    let store = try Store(path: path)

    #expect(try groupTables(path) == ["projects"])
    #expect(try store.groups().isEmpty)
  }

  @Test func aMigratedDatabaseOpensWithItsProjectsUnchangedAndNoGroupsTable() throws {
    let path = try databasePath()
    defer { removeFolder(path) }
    try makeDatabase(path, projects: [Self.flags, Self.billing])

    let store = try Store(path: path)

    #expect(try groupTables(path) == ["projects"])
    #expect(try rows("projects", path) == byId([Self.flags, Self.billing]))
    #expect(try store.groups().map(\.id) == ["g1", "g2"])
  }

  /// An older build that ran after the migration recreates an empty `groups` table.
  @Test func anEmptyGroupsTableBesideProjectsIsDropped() throws {
    let path = try databasePath()
    defer { removeFolder(path) }
    try makeDatabase(path, groups: [], projects: [Self.flags])

    _ = try Store(path: path)

    #expect(try groupTables(path) == ["projects"])
    #expect(try rows("projects", path) == byId([Self.flags]))
  }

  /// An older build that ran after the migration stored new groups in a recreated `groups` table.
  @Test func groupsRowsMissingFromProjectsAreCopiedAndGroupsIsDropped() throws {
    let path = try databasePath()
    defer { removeFolder(path) }
    try OldShape.bothWithNewIds.write(path)

    let store = try Store(path: path)

    #expect(try groupTables(path) == ["projects"])
    #expect(try rows("projects", path) == OldShape.bothWithNewIds.migrated)
    #expect(try store.groups().map(\.id) == ["g1", "g2", "g3"])
  }

  /// A row that is the same in both tables loses nothing when `groups` goes, so it needs no backup.
  @Test func aGroupsRowThatMatchesItsProjectsRowIsDroppedWithoutABackup() throws {
    let path = try databasePath()
    defer { removeFolder(path) }
    try makeDatabase(path, groups: [Self.flags, Self.search], projects: [Self.flags])

    _ = try Store(path: path)

    #expect(try groupTables(path) == ["projects"])
    #expect(try rows("projects", path) == byId([Self.flags, Self.search]))
  }

  @Test func aCollidingGroupsRowKeepsTheProjectsJSONAndCopiesTheOtherRows() throws {
    let path = try databasePath()
    defer { removeFolder(path) }
    try OldShape.bothWithCollision.write(path)

    let store = try Store(path: path)

    #expect(try rows("projects", path) == byId([Self.flags, Self.search]))
    #expect(try store.groups().first { $0.id == "g1" }?.name == "Flags")
  }

  /// The losing json of a colliding id stays in a backup table that no later open reads as `groups`.
  @Test func aCollidingGroupsRowSurvivesInABackupTable() throws {
    let path = try databasePath()
    defer { removeFolder(path) }
    try OldShape.bothWithCollision.write(path)

    _ = try Store(path: path)

    let tables = try groupTables(path)
    let backups = tables.filter { $0.hasPrefix("groups_backup_") }
    #expect(!tables.contains("groups"))
    #expect(backups.count == 1)
    let backup = try #require(backups.first)
    #expect(try rows(backup, path) == byId(OldShape.bothWithCollision.groups))
  }

  /// INSERT OR IGNORE skips a row that breaks the NOT NULL constraint of `projects`, so the copy alone does not
  /// show that `projects` holds every row.
  @Test func aGroupsRowThatTheCopySkipsSurvivesInABackupTable() throws {
    let path = try databasePath()
    defer { removeFolder(path) }
    try makeDatabase(path, projects: [Self.flags])
    try sqlite(path, "CREATE TABLE groups (id TEXT PRIMARY KEY, json TEXT); INSERT INTO groups VALUES ('g9', NULL);")

    _ = try Store(path: path)

    let tables = try groupTables(path)
    #expect(!tables.contains("groups"))
    let backup = try #require(tables.first { $0.hasPrefix("groups_backup_") })
    #expect(try sqliteJSON(path, "SELECT id FROM \(backup)").compactMap { $0["id"]?.string } == ["g9"])
    #expect(try rows("projects", path) == byId([Self.flags]))
  }

  /// SQLite allows a NULL id in a `TEXT PRIMARY KEY` column. The row is not one that `projects` holds unchanged.
  @Test func aGroupsRowWithANullIdSurvivesInABackupTable() throws {
    let path = try databasePath()
    defer { removeFolder(path) }
    try makeDatabase(path, groups: [], projects: [])
    try sqlite(path, "INSERT INTO groups (id, json) VALUES (NULL, \(literal(Self.flags.json)));")

    _ = try Store(path: path)

    let tables = try groupTables(path)
    #expect(!tables.contains("groups"))
    let backup = try #require(tables.first { $0.hasPrefix("groups_backup_") })
    #expect(try sqliteJSON(path, "SELECT json FROM \(backup) WHERE id IS NULL").count == 1)
    #expect(try sqliteJSON(path, "SELECT json FROM projects WHERE id IS NULL").isEmpty)
  }

  /// A json column declared `COLLATE NOCASE` compares json that differs only in case as equal. The comparison
  /// must still see the conflict.
  @Test func aCollidingRowThatDiffersOnlyInCaseSurvivesInABackupTable() throws {
    let path = try databasePath()
    defer { removeFolder(path) }
    let old = Self.flags
    try makeDatabase(path, projects: [Self.flags.renamed("FLAGS")])
    try sqlite(
      path,
      "CREATE TABLE Groups (id TEXT PRIMARY KEY, json TEXT COLLATE NOCASE NOT NULL); INSERT INTO Groups (id, json) VALUES (\(literal(old.id)), \(literal(old.json)));"
    )

    _ = try Store(path: path)

    let tables = try groupTables(path)
    let backup = try #require(tables.first { $0.hasPrefix("groups_backup_") })
    #expect(try rows(backup, path) == byId([old]))
    #expect(try rows("projects", path) == byId([Self.flags.renamed("FLAGS")]))
  }

  /// SQLite matches table names in any case, so an old build's `SELECT ... FROM groups` read a table declared as
  /// `Groups`.
  @Test(arguments: [nil, [ProjectsTableMigrationTests.billing]])
  func aGroupsTableDeclaredWithACapitalIsMigrated(_ projects: [Row]?) throws {
    let path = try databasePath()
    defer { removeFolder(path) }
    try makeDatabase(path, projects: projects)
    try sqlite(
      path,
      "CREATE TABLE Groups (id TEXT PRIMARY KEY, json TEXT NOT NULL); INSERT INTO Groups (id, json) VALUES (\(literal(Self.flags.id)), \(literal(Self.flags.json)));"
    )

    let store = try Store(path: path)

    #expect(try store.groups().map(\.id) == ([Self.flags] + (projects ?? [])).map(\.id))
    #expect(try sqliteJSON(path, "SELECT name FROM sqlite_master WHERE lower(name) = 'groups'").isEmpty)
  }

  // MARK: Guards

  /// A project that the user deletes after the migration stays deleted on the next open.
  @Test(arguments: OldShape.allCases)
  func aDeletedProjectStaysDeletedAfterReopening(_ shape: OldShape) throws {
    let path = try databasePath()
    defer { removeFolder(path) }
    try shape.write(path)
    let store = try Store(path: path)
    for group in try store.groups() { try store.delete(group: group.id) }

    let reopened = try Store(path: path)

    #expect(try reopened.groups().isEmpty)
    #expect(try rows("projects", path).isEmpty)
  }

  @Test(arguments: OldShape.allCases)
  func reopeningAMigratedDatabaseChangesNothing(_ shape: OldShape) throws {
    let path = try databasePath()
    defer { removeFolder(path) }
    try shape.write(path)
    _ = try Store(path: path)
    let migrated = try snapshot(path)

    _ = try Store(path: path)

    #expect(try snapshot(path) == migrated)
  }

  @Test func saveAndDeleteWriteTheProjectsTable() throws {
    let path = try databasePath()
    defer { removeFolder(path) }
    let store = try Store(path: path)

    try store.save(group: SessionGroup(id: "g1", name: "Flags", created: 5))
    try store.save(group: SessionGroup(id: "g2", name: "Billing", created: 6))
    try store.delete(group: "g1")

    #expect(try rows("projects", path).keys.sorted() == ["g2"])
    #expect(try groupTables(path) == ["projects"])
  }

  /// A trigger makes the copy fail on its second row, after it wrote the first. sbd must refuse to start rather
  /// than run on a half-migrated database.
  @Test func aMigrationThatFailsThrowsAndLeavesBothTablesAsTheyWere() throws {
    let path = try databasePath()
    defer { removeFolder(path) }
    try makeDatabase(path, groups: [Self.billing, Self.search], projects: [Self.flags])
    // FAIL keeps the rows that the statement already wrote, so only the transaction removes the first copied row.
    try sqlite(
      path,
      "CREATE TRIGGER fail_second BEFORE INSERT ON projects WHEN (SELECT count(*) FROM projects) >= 2 BEGIN SELECT RAISE(FAIL, 'second row'); END;"
    )

    #expect(throws: (any Error).self) { _ = try Store(path: path) }

    #expect(try groupTables(path) == ["groups", "projects"])
    #expect(try rows("groups", path) == byId([Self.billing, Self.search]))
    #expect(try sqliteJSON(path, "SELECT id FROM projects").compactMap { $0["id"]?.string } == ["g1"])
  }

  /// Two Stores that open the same old database at once, as a test beside a live sbd does, each see every
  /// project. Each round uses a new database, so each round races the migration itself.
  @Test(arguments: OldShape.allCases)
  func storesThatOpenAnOldDatabaseAtOnceEachSeeEveryProject(_ shape: OldShape) throws {
    for _ in 0..<20 {
      let path = try databasePath()
      defer { removeFolder(path) }
      try shape.write(path)
      let seen = OSAllocatedUnfairLock<[String]>(initialState: [])

      DispatchQueue.concurrentPerform(iterations: 2) { _ in
        let outcome: String
        do {
          outcome = try Store(path: path).groups().map(\.id).sorted().joined(separator: ",")
        } catch {
          outcome = "error: \(error)"
        }
        seen.withLock { $0.append(outcome) }
      }

      let expected = shape.migrated.keys.sorted().joined(separator: ",")
      #expect(seen.withLock { $0 } == [expected, expected])
      #expect(try groupTables(path).filter { !$0.hasPrefix("groups_backup_") } == ["projects"])
    }
  }
}

// MARK: Fixtures

/// A database path in a new temporary folder.
private func databasePath() throws -> String {
  "\(try tempFolder())/sb.db"
}

/// Removes the folder that `databasePath()` made for `path`.
private func removeFolder(_ path: String) {
  try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
}

/// Writes a database in WAL mode with a `groups` and a `projects` table of the old schema. A nil list leaves
/// that table out.
private func makeDatabase(
  _ path: String, groups: [ProjectsTableMigrationTests.Row]? = nil, projects: [ProjectsTableMigrationTests.Row]? = nil
) throws {
  var sql = "PRAGMA journal_mode = WAL;"
  for (table, rows) in [("groups", groups), ("projects", projects)] {
    guard let rows else { continue }
    sql += "CREATE TABLE \(table) (id TEXT PRIMARY KEY, json TEXT NOT NULL);"
    for row in rows { sql += "INSERT INTO \(table) (id, json) VALUES (\(literal(row.id)), \(literal(row.json)));" }
  }
  try sqlite(path, sql)
}

private func literal(_ text: String) -> String {
  "'\(text.replacingOccurrences(of: "'", with: "''"))'"
}

@discardableResult
private func sqlite(_ path: String, _ sql: String) throws -> String {
  let r = try runCommand("/usr/bin/sqlite3", [path, sql])
  try #require(r.status == 0, Comment(rawValue: r.stderr))
  return r.stdout
}

/// The result rows of a query, read through sqlite3's JSON output so a newline or a quote in a value survives.
private func sqliteJSON(_ path: String, _ sql: String) throws -> [JSON] {
  let r = try runCommand("/usr/bin/sqlite3", ["-json", path, sql])
  try #require(r.status == 0, Comment(rawValue: r.stderr))
  let text = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
  if text.isEmpty { return [] }
  return try #require(JSON.parse(text)?.array, Comment(rawValue: text))
}

/// The tables that hold groups or projects: `projects`, `groups`, and each `groups_backup_*`, sorted.
private func groupTables(_ path: String) throws -> [String] {
  try sqliteJSON(path, "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")
    .compactMap { $0["name"]?.string }
    .filter { $0 == "projects" || $0 == "groups" || $0.hasPrefix("groups_backup_") }
}

/// The json of each row of `table` by id.
private func rows(_ table: String, _ path: String) throws -> [String: String] {
  var out: [String: String] = [:]
  for row in try sqliteJSON(path, "SELECT id, json FROM \(table)") {
    out[try #require(row["id"]?.string)] = try #require(row["json"]?.string)
  }
  return out
}

/// Every group table and its rows.
private func snapshot(_ path: String) throws -> [String: [String: String]] {
  var out: [String: [String: String]] = [:]
  for table in try groupTables(path) { out[table] = try rows(table, path) }
  return out
}

private func byId(_ rows: [ProjectsTableMigrationTests.Row]) -> [String: String] {
  Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.json) })
}
