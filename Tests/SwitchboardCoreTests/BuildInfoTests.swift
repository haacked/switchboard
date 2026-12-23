import Foundation
import Testing

@testable import SwitchboardCore

private let commit = "f80770812c4b5d6e7f8091a2b3c4d5e6f7a8b9c0"

private func build(_ commit: String?, dirty: Bool? = nil) -> String? {
  var info: [String: Any] = [:]
  if let commit { info["SBBuildCommit"] = commit }
  if let dirty { info["SBBuildDirty"] = dirty }
  return BuildInfo.read(info)
}

@Suite struct BuildInfoTests {
  // MARK: Reading

  @Test func aBundleWithNoCommitHasNoBuild() {
    #expect(build(nil) == nil)
  }

  @Test func aDirtyBundleWithNoCommitHasNoBuild() {
    #expect(build(nil, dirty: true) == nil)
  }

  @Test(arguments: [nil, false] as [Bool?])
  func aCleanBundleIsNamedByItsCommit(_ dirty: Bool?) throws {
    let clean = try #require(build(commit, dirty: dirty))

    #expect(commit.hasPrefix(clean))
  }

  @Test func aDirtyBuildDiffersFromItsCleanCommit() throws {
    let clean = try #require(build(commit, dirty: false))
    let dirty = try #require(build(commit, dirty: true))

    #expect(dirty != clean)
    #expect(dirty.hasPrefix(clean))
  }

  @Test(arguments: ["", "not a commit"])
  func aCommitThatIsNotHexIsNoBuild(_ text: String) {
    #expect(build(text) == nil)
  }

  // MARK: Validation

  @Test(arguments: [true, false])
  func sbdAcceptsTheBuildThatTheAppReads(_ dirty: Bool) throws {
    #expect(BuildInfo.isValid(try #require(build(commit, dirty: dirty))))
  }

  @Test(arguments: [
    "", " ", "unknown", "main", "ghijklm", "/Users/me/src", "f8077081\n", " f8077081", "f8077081 fix the login page",
    "f8077081;", String(repeating: "a", count: 500),
  ])
  func sbdRefusesABuildThatIsNotACommit(_ text: String) {
    #expect(!BuildInfo.isValid(text))
  }

  @Test func sbdRefusesADirtyMarkWithNoCommit() throws {
    #expect(!BuildInfo.isValid(try dirtyMark()))
  }

  @Test func sbdRefusesASecondDirtyMark() throws {
    let mark = try dirtyMark()

    #expect(!BuildInfo.isValid(try #require(build(commit, dirty: true)) + mark))
  }

  private func dirtyMark() throws -> String {
    let clean = try #require(build(commit, dirty: false))
    let mark = String(try #require(build(commit, dirty: true)).dropFirst(clean.count))
    try #require(!mark.isEmpty)
    return mark
  }

  // MARK: Storage

  @Test(arguments: ["f8077081", nil] as [String?])
  func anEventKeepsItsBuild(_ build: String?) throws {
    try withStore { store in
      var event = ActivityEvent(t: 1, kind: "nav")
      event.build = build

      try store.append(activity: event)

      #expect(try store.activity().map(\.build) == [build])
    }
  }

  /// The table as builds from before this column wrote it.
  private static let olderTable =
    "CREATE TABLE activity (id INTEGER PRIMARY KEY AUTOINCREMENT, t INTEGER NOT NULL, kind TEXT NOT NULL, session TEXT, data TEXT NOT NULL);"
    + "INSERT INTO activity (t, kind, data) VALUES (5, 'nav', '{\"to\":\"board\"}');"

  @Test func anOlderDatabaseKeepsItsRowsWithNoBuild() throws {
    try withOlderDatabase { path in
      let rows = try Store(path: path).activity()

      #expect(rows.map(\.t) == [5])
      #expect(rows.map(\.build) == [nil])
    }
  }

  @Test func anOlderDatabaseTakesABuildAfterItOpensTwice() throws {
    try withOlderDatabase { path in
      _ = try Store(path: path)
      let store = try Store(path: path)
      var event = ActivityEvent(t: 6, kind: "nav")
      event.build = "f8077081"

      try store.append(activity: event)

      #expect(try store.activity().map(\.build) == [nil, "f8077081"])
    }
  }

  private func withOlderDatabase(_ body: (String) throws -> Void) throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let r = try runCommand("/usr/bin/sqlite3", ["\(dir)/sb.db", Self.olderTable])
    try #require(r.status == 0, Comment(rawValue: r.stderr))
    try body("\(dir)/sb.db")
  }
}
