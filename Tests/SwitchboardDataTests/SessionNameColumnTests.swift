import Foundation
import Testing

@testable import SwitchboardCore

private func session(_ name: String, host: String? = nil) -> SessionSummary {
  var s = SessionSummary(
    id: "s1", name: name, cwd: "/tmp/s1", repo: nil, branch: nil, claudeSessionId: "c1", state: .working, reason: "",
    since: 0, lastActivity: 0, live: true, claudePid: nil, attached: false, lastReply: nil, waits: [], notes: [])
  s.host = host
  return s
}

private let longName = "abcdefghijklmnopqrstuvwxyz0123456789"

@Suite struct SessionNameColumnTests {
  // MARK: Local sessions

  @Test func localNamesArePaddedToTheLongestWithNoMarker() {
    #expect(sessionNameColumn([session("fix-cache"), session("docs")]) == ["fix-cache", "docs     "])
  }

  @Test func theColumnIsAtLeastFourWide() {
    #expect(sessionNameColumn([session("ab")]) == ["ab  "])
  }

  @Test func aLongLocalNameIsCutTo28CharactersWithAnEllipsis() {
    #expect(sessionNameColumn([session(longName)]) == ["abcdefghijklmnopqrstuvwxyz0…"])
  }

  @Test func aLocalNameWithLineBreaksIsPrintedAndMeasuredAsOneLine() {
    #expect(sessionNameColumn([session("fix\n\n\ncache"), session("docs")]) == ["fix cache", "docs     "])
  }

  /// A terminal draws a common emoji in two columns, and the emoji is two UTF-16 units.
  @Test(arguments: [("🚀", "🚀  "), ("❤️", "❤️  "), ("🚀 a", "🚀 a"), ("🚀🚀🚀🚀", "🚀🚀🚀🚀")])
  func anEmojiNameTakesTheColumnsThatATerminalDraws(_ name: String, _ cell: String) {
    let width = max(4, cell.utf16.count)

    #expect(
      sessionNameColumn([session(name), session("docs")])
        == [cell, "docs" + String(repeating: " ", count: width - 4)])
  }

  @Test func aLocalNameThatLooksRemoteIsPrintedAsItIs() {
    #expect(
      sessionNameColumn([session("deploy @mini"), session("a", host: "mini")]) == ["deploy @mini", "a @mini     "])
  }

  // MARK: Remote sessions

  @Test func aRemoteNameIsFollowedByItsHost() {
    #expect(sessionNameColumn([session("devbox-smoke-test", host: "devbox")]) == ["devbox-smoke-test @devbox"])
  }

  @Test func aLongRemoteNameIsCutBeforeTheMarkerToFit28Characters() {
    #expect(sessionNameColumn([session(longName, host: "devbox")]) == ["abcdefghijklmnopqrs… @devbox"])
  }

  @Test func aLongRemoteNameKeeps12CharactersBeforeTheLongestHost() {
    let host = String(repeating: "h", count: 32)

    #expect(sessionNameColumn([session(longName, host: host)]) == ["abcdefghijk… @\(host)"])
  }

  /// Each of these emoji is one `Character` and five UTF-16 units, so padding to a width in characters would cut the
  /// host.
  @Test func aRemoteEmojiNameThatSetsTheWidthKeepsItsWholeMarker() {
    let name = String(repeating: "👩‍💻", count: 10)

    let cells = sessionNameColumn([session(name, host: "devbox"), session("docs")])

    #expect(cells == ["\(name) @devbox", "docs" + String(repeating: " ", count: 54)])
  }

  // MARK: Lists

  @Test func aMixedListKeepsTheSessionsOrderAndPadsEveryCellToOneWidth() {
    let host = String(repeating: "h", count: 32)
    let sessions = [
      session("zeta"), session("api", host: "mini"), session(longName, host: host), session("👩‍💻 pairing"),
      session(longName),
    ]

    let cells = sessionNameColumn(sessions)

    let labels = ["zeta", "api @mini", "abcdefghijk… @\(host)", "👩‍💻 pairing", "abcdefghijklmnopqrstuvwxyz0…"]
    #expect(cells.map { $0.trimmingCharacters(in: .whitespaces) } == labels)
    #expect(cells.map(\.utf16.count) == Array(repeating: 46, count: sessions.count))
  }

  @Test func anEmptyListGivesNoCells() {
    #expect(sessionNameColumn([]).isEmpty)
  }
}
