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

  @Test func aSelfDrivingLinkWithoutAProjectIsRefused() throws {
    try withStore { store, _ in
      #expect(throws: APIError.self) { try store.save(link: link(project: nil)) }
    }
  }

  // MARK: Extensions

  private static let tickets = "com.example.tickets"
  private static let desk = "com.example.desk"

  private func extensionLink(_ source: String = tickets, session: String? = nil) -> ItemLink {
    var made = link(.held, source: source, project: nil)
    made.session = session
    return made
  }

  /// Two sources can have an item with the same id.
  @Test func eachSourceKeepsItsOwnLinks() throws {
    try withStore { store, db in
      let (ticket, other) = (extensionLink(), extensionLink(Self.desk))
      for saved in [ticket, other, fullLink] { try store.save(link: saved) }

      #expect(try store.links(source: Self.tickets) == [ticket])
      #expect(try store.link(source: Self.desk, item: "0a1b") == other)
      #expect(try store.links(source: SelfDriving.sourceId) == [fullLink])
      #expect(
        try storedRow(db) == JSONCoding.decode(JSON.self, from: fullRow), "the claims table holds no other source")

      try store.deleteLink(source: Self.tickets, item: "0a1b")
      #expect(try store.links(source: Self.tickets).isEmpty)
      #expect(try store.links(source: Self.desk) == [other])
      #expect(try store.links(source: SelfDriving.sourceId) == [fullLink])
    }
  }

  @Test func aSessionsLinkIsFoundWhateverItsSource() throws {
    try withStore { store, _ in
      let ticket = extensionLink(session: "swb_2")
      try store.save(link: ticket)
      try store.save(link: fullLink)

      #expect(try store.link(session: "swb_2") == ticket)
      #expect(try store.link(session: "swb_1") == fullLink)
      #expect(try store.link(session: "swb_3") == nil)
    }
  }

  @Test func aRemovalSavesTheLinkOfAnExtension() throws {
    try withStore { store, _ in
      var ending = extensionLink(session: "s1")
      ending.state = .ending
      ending.finalPR = "https://github.com/acme/ledger/pull/2"

      try store.delete(session: SessionRemoval(id: "s1", name: "one", link: ending))

      #expect(try store.links(source: Self.tickets) == [ending])
    }
  }

  /// Each field decides what a retry sends after a restart.
  @Test(arguments: ["withoutPullRequest", "withPullRequest", "merged"])
  func everyFieldOfAnExtensionsLinkSurvivesTheStore(_ end: String) throws {
    let row: JSON = [
      "source": .string(Self.tickets), "itemId": "T-1", "server": "https://mcp.example.com/mcp", "session": "swb_2",
      "state": "ending", "sentPRs": ["https://github.com/acme/ledger/pull/1"],
      "finalPR": "https://github.com/acme/ledger/pull/2", "token": "C-1", "createdMs": 1000,
      "values": ["item.id": "T-1", "session.name": "Rotate the key"], "mark": #"["Robin",null,"TAKEN"]"#,
      "progress": ["step": "end", "calls": "5f0c", "done": 1, "unsure": true], "took": true, "end": .string(end),
    ]
    try withStore { store, _ in
      try store.save(link: JSONCoding.decode(ItemLink.self, from: row.text))

      let saved = try #require(try store.link(source: Self.tickets, item: "T-1"))

      #expect(try JSON(encoding: saved) == row)
    }
  }

  /// A record without the key belongs to a link that isn't guarded, and an earlier sbd can write one.
  @Test(arguments: [true, nil] as [Bool?])
  func aLinkKeepsWhetherItIsGuarded(_ isGuarded: Bool?) throws {
    var row: [String: JSON] = [
      "source": .string(Self.tickets), "itemId": "T-1", "server": "https://mcp.example.com/mcp", "session": "swb_2",
      "state": "held", "sentPRs": [], "token": "C-1", "createdMs": 1000, "values": ["item.id": "T-1"],
      "mark": #"["Robin",null,"TAKEN"]"#, "took": true,
    ]
    row["guarded"] = isGuarded.map(JSON.bool)
    try withStore { store, _ in
      try store.save(link: JSONCoding.decode(ItemLink.self, from: JSON.object(row).text))

      let saved = try #require(try store.link(source: Self.tickets, item: "T-1"))

      #expect(try JSON(encoding: saved) == .object(row))
    }
  }

  @Test func aPullRequestNeedsSendingOnceAndOnlyFromGitHub() {
    #expect(fullLink.needsSending("https://github.com/acme/ledger/pull/3"))
    #expect(!fullLink.needsSending("https://github.com/acme/ledger/pull/1"))
    #expect(!fullLink.needsSending("https://gitlab.com/acme/ledger/-/merge_requests/3"))
  }

  /// How a session's PR ends its link. `pr` is the PR's URL and its state, or nil for a session without one.
  struct Ending: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var pr: (url: String, state: PRState)?
    var sent: [String] = []
    var end: ItemLink.End
    var lastPR: String?
  }

  private static let gitHubPR = "https://github.com/acme/ledger/pull/3"
  private static let gitLabPR = "https://gitlab.com/acme/ledger/-/merge_requests/3"

  @Test(arguments: [
    Ending(testDescription: "no PR", end: .withoutPullRequest),
    Ending(testDescription: "an open PR", pr: (gitHubPR, .open), end: .withPullRequest, lastPR: gitHubPR),
    Ending(testDescription: "a closed PR", pr: (gitHubPR, .closed), end: .withPullRequest, lastPR: gitHubPR),
    Ending(testDescription: "a merged PR", pr: (gitHubPR, .merged), end: .merged, lastPR: gitHubPR),
    Ending(testDescription: "a PR sent earlier", sent: [gitHubPR], end: .withPullRequest, lastPR: gitHubPR),
    Ending(testDescription: "an open GitLab PR", pr: (gitLabPR, .open), end: .withPullRequest, lastPR: gitLabPR),
    Ending(testDescription: "a merged GitLab PR", pr: (gitLabPR, .merged), end: .merged, lastPR: gitLabPR),
  ])
  func theSessionsPullRequestDecidesTheEnd(_ ending: Ending) {
    var link = extensionLink(session: "s1")
    link.sentPRs = ending.sent

    link.finish(
      with: ending.pr.map { PullRequest(id: "PR_3", number: 3, url: $0.url, repo: "acme/ledger", state: $0.state) })

    #expect(link.state == .ending)
    #expect(link.end == ending.end)
    #expect(link.lastPR == ending.lastPR)
  }

  /// An app that predates `claimId` reads the same JSON for every source that gives none.
  @Test func aHolderWithoutAClaimIdLeavesItOutOfTheJSON() throws {
    let holder = WorkItemHolder(name: "Ana")

    #expect(try JSON(encoding: holder) == ["name": "Ana", "isYou": false])
  }
}
