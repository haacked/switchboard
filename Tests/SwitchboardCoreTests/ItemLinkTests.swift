import Foundation
import SQLite3
import Testing

@testable import SwitchboardCore

/// A row of `selfdriving_claims` with every field, as sbd stores it.
private let fullRow = #"""
  {"attachedPRs":["https://github.com/acme/ledger/pull/1"],"claimId":"c1","createdMs":1000,"finalPR":"https://github.com/acme/ledger/pull/2","projectId":7,"reportId":"0a1b","session":"swb_1","state":"held","url":"https://mcp.example.com/mcp"}
  """#
/// A row with only the fields that every claim has.
private let bareRow = #"""
  {"attachedPRs":[],"projectId":7,"reportId":"0a1b","state":"claiming","url":"https://mcp.example.com/mcp"}
  """#

private func link(_ state: ItemLink.State = .starting, source: String = SelfDriving.sourceId, project: Int? = 7)
  -> ItemLink
{
  var link = ItemLink(
    source: source, itemId: "0a1b", server: "https://mcp.example.com/mcp", state: state, createdMs: nil)
  link.project = project
  return link
}

private let fullLink = {
  var full = link(.held)
  full.session = "swb_1"
  full.sentPRs = ["https://github.com/acme/ledger/pull/1"]
  full.finalPR = "https://github.com/acme/ledger/pull/2"
  full.token = "c1"
  full.createdMs = 1000
  return full
}()

@Suite struct ItemLinkTests {
  /// Runs `body` with a store and a second connection to its database.
  private func withStore(_ body: (Store, OpaquePointer) throws -> Void) throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let store = try Store(path: "\(dir)/sb.db")
    var opened: OpaquePointer?
    defer { sqlite3_close(opened) }
    try #require(sqlite3_open("\(dir)/sb.db", &opened) == SQLITE_OK)
    try body(store, try #require(opened))
  }

  /// The JSON of the one row of `selfdriving_claims`.
  private func storedRow(_ db: OpaquePointer) throws -> JSON {
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    try #require(sqlite3_prepare_v2(db, "SELECT json FROM selfdriving_claims", -1, &statement, nil) == SQLITE_OK)
    try #require(sqlite3_step(statement) == SQLITE_ROW)
    let text = String(cString: try #require(sqlite3_column_text(statement, 0)))
    return try JSONCoding.decode(JSON.self, from: text)
  }

  @Test(arguments: [fullRow, bareRow])
  func aClaimMapsToALinkAndBackWithoutAChange(_ row: String) throws {
    let claim = try JSONCoding.decode(SelfDrivingClaim.self, from: row)

    #expect(try SelfDrivingClaim(ItemLink(claim)) == claim)
  }

  @Test(arguments: [(fullRow, fullLink), (bareRow, link())])
  func aRowThatAnEarlierSbdWroteReadsAsALink(_ row: String, _ expected: ItemLink) throws {
    try withStore { store, db in
      try #require(
        sqlite3_exec(db, "INSERT INTO selfdriving_claims VALUES ('0a1b', '\(row)')", nil, nil, nil) == SQLITE_OK)

      #expect(try store.links(source: SelfDriving.sourceId) == [expected])
      #expect(try store.link(source: SelfDriving.sourceId, item: "0a1b") == expected)
      #expect(try store.link(session: "swb_1") == (expected.session == nil ? nil : expected))
    }
  }

  /// An earlier sbd reads the row after a rollback, so the keys and the state names stay.
  @Test(arguments: [(fullLink, fullRow), (link(), bareRow)])
  func aSavedLinkKeepsTheStoredKeysAndStateNames(_ link: ItemLink, _ row: String) throws {
    try withStore { store, db in
      try store.save(link: link)

      #expect(try storedRow(db) == JSONCoding.decode(JSON.self, from: row))
    }
  }

  @Test(arguments: [(ItemLink.State.starting, "claiming"), (.held, "held"), (.ending, "releasing")])
  func eachStateIsStoredUnderItsClaimName(_ state: ItemLink.State, _ name: String) throws {
    try withStore { store, db in
      try store.save(link: link(state))

      #expect(try storedRow(db)["state"] == .string(name))
      #expect(try store.link(source: SelfDriving.sourceId, item: "0a1b")?.state == state)
    }
  }

  @Test func aDeletedLinkIsGone() throws {
    try withStore { store, _ in
      try store.save(link: fullLink)
      try store.deleteLink(source: SelfDriving.sourceId, item: "0a1b")

      #expect(try store.links(source: SelfDriving.sourceId).isEmpty)
    }
  }

  /// The claims table has no column for the source, so another source's link there would read back as Self-driving's.
  @Test func aLinkThatTheClaimsTableCannotHoldIsRefused() throws {
    try withStore { store, _ in
      #expect(throws: APIError.self) { try store.save(link: link(source: "com.example.tickets")) }
      #expect(throws: APIError.self) { try store.save(link: link(project: nil)) }
      try store.save(link: fullLink)

      #expect(throws: APIError.self) { try store.links(source: "com.example.tickets") }
      #expect(throws: APIError.self) { try store.link(source: "com.example.tickets", item: "0a1b") }
      #expect(throws: APIError.self) { try store.deleteLink(source: "com.example.tickets", item: "0a1b") }
      #expect(try store.links(source: SelfDriving.sourceId) == [fullLink])
    }
  }

  @Test func aPullRequestNeedsSendingOnceAndOnlyFromGitHub() {
    #expect(fullLink.needsSending("https://github.com/acme/ledger/pull/3"))
    #expect(!fullLink.needsSending("https://github.com/acme/ledger/pull/1"))
    #expect(!fullLink.needsSending("https://gitlab.com/acme/ledger/-/merge_requests/3"))
  }

  /// An app that predates `claimId` reads the same JSON for every source that gives none.
  @Test func aHolderWithoutAClaimIdLeavesItOutOfTheJSON() throws {
    let holder = WorkItemHolder(name: "Ana")

    #expect(try JSON(encoding: holder) == ["name": "Ana", "isYou": false])
  }
}
