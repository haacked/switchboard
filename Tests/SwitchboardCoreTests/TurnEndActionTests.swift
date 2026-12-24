import Foundation
import Testing

@testable import SwitchboardCore

private let selfPause: Pause = {
  var pause = pauseOf(
    by: .claude, from: workPauser, reason: "wait for Alex",
    until: Wait(id: "w9", kind: .merge, pr: Wait.PullRequest(number: 123), created: 40), message: "go on",
    remindAt: reminderAt, remindAfter: 5 * reminderDayMs)
  pause.itself = true
  return pause
}()

private let storedPause: JSON = ["by": "claude", "reason": "wait for Alex", "since": 42]
private let storedRemoval: [String: JSON] = ["branch": true, "remoteBranch": false, "prompts": 3]

/// The stored form of `session()` with the value as its `atTurnEnd`.
private func stored(_ slot: JSON) throws -> JSON {
  var fields = try #require(try JSON(encoding: session()).object)
  fields["atTurnEnd"] = slot
  return .object(fields)
}

private func decodedSession(_ slot: JSON) throws -> Session {
  try JSONCoding.convert(try stored(slot), to: Session.self)
}

/// What a session asked for at the end of its turn, as sbd stores it. One row that doesn't decode stops sbd from
/// loading every session, so no stored value may throw.
@Suite struct TurnEndActionTests {
  static let actions: [TurnEndAction] = [
    .pause(selfPause, requested: 5), .pause(pauseOf(by: .claude), requested: 5),
    .removal(.init(branch: true, remoteBranch: false, prompts: 3), requested: 5),
    .removal(.init(branch: false, remoteBranch: true, prompts: 0), requested: 5),
  ]

  /// Each value holds no action that this version can carry out.
  static let malformed: [JSON] = [
    .null, "later", 7, true, [], [:],
    ["requested": 5],
    ["requested": 5, "restart": true],
    ["requested": 5, "pause": .null],
    ["requested": 5, "pause": "now"],
    ["requested": 5, "pause": [:]],
    ["requested": 5, "pause": ["by": "martian", "since": 42]],
    ["requested": 5, "pause": ["by": "claude"]],
    [
      "requested": 5,
      "pause": ["by": "claude", "since": 42, "until": ["id": "w1", "kind": "telepathy", "created": 0]],
    ],
    ["requested": 5, "removal": "now"],
    ["requested": 5, "removal": [:]],
    ["requested": 5, "pause": storedPause, "removal": .object(storedRemoval)],
    ["requested": 5, "pause": ["by": "martian", "since": 42], "removal": .object(storedRemoval)],
  ]

  @Test(arguments: actions)
  func aSessionWithAnActionRoundTrips(_ action: TurnEndAction) throws {
    var s = session()
    s.atTurnEnd = Box(action)

    let decoded = try JSONCoding.decode(Session.self, from: try JSONCoding.encode(s))

    #expect(decoded == s)
    #expect(decoded.atTurnEnd?.value == action)
    #expect((decoded.atTurnEnd?.value.pause == nil) != (decoded.atTurnEnd?.value.removal == nil))
  }

  @Test func aSessionWithoutAnActionEncodesNoKeyAndAnOlderRowDecodes() throws {
    let encoded = try JSON(encoding: session())

    #expect(encoded["atTurnEnd"] == nil)
    #expect(try JSONCoding.convert(encoded, to: Session.self).atTurnEnd == nil)
  }

  @Test(arguments: malformed)
  func aMalformedValueDecodesToNoActionAndKeepsTheSession(_ slot: JSON) throws {
    let decoded = try decodedSession(slot)

    #expect(decoded.atTurnEnd?.value.pause == nil)
    #expect(decoded.atTurnEnd?.value.removal == nil)
    var rest = decoded
    rest.atTurnEnd = nil
    #expect(rest == session())
  }

  @Test func aKeyThatThisVersionDoesNotKnowLeavesThePause() throws {
    let decoded = try decodedSession(["requested": 5, "pause": storedPause, "later": ["a": 1]])

    #expect(decoded.atTurnEnd?.value.pause?.reason == "wait for Alex")
  }

  // MARK: The removal decodes strictly

  @Test func aWholeRemovalDecodesWithItsFlagsAndCount() throws {
    let removal = try #require(
      try decodedSession(["requested": 5, "removal": .object(storedRemoval)]).atTurnEnd?.value.removal)

    #expect(removal.branch)
    #expect(!removal.remoteBranch)
    #expect(removal.prompts == 3)
  }

  /// A default for a missing flag could delete a branch that nobody asked to delete.
  @Test(arguments: ["branch", "remoteBranch", "prompts"], [nil, .null, "yes"] as [JSON?])
  func aRemovalWithAFieldMissingOrUnreadableIsNoRemoval(_ field: String, _ value: JSON?) throws {
    var removal = storedRemoval
    removal[field] = value

    let decoded = try decodedSession(["requested": 5, "removal": .object(removal)])

    #expect(decoded.atTurnEnd?.value.removal == nil)
    #expect(decoded.atTurnEnd?.value.pause == nil)
  }

  // MARK: The store

  @Test func theStoreLoadsEverySessionWhenRowsHoldMalformedActions() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/sb.db"
    let store = try Store(path: path)
    var good = session()
    good.id = "good"
    good.atTurnEnd = Box(TurnEndAction.pause(selfPause, requested: 5))
    try store.save(good)
    for (i, slot) in Self.malformed.enumerated() {
      var s = session()
      s.id = "bad\(i)"
      try store.save(s)
      let sql =
        "UPDATE sessions SET json = json_set(json, '$.atTurnEnd', json('\(slot.text)')) WHERE id = '\(s.id)'"
      let r = try runCommand("/usr/bin/sqlite3", [path, sql])
      try #require(r.status == 0, Comment(rawValue: r.stderr))
    }

    let loaded = try store.sessions()

    #expect(loaded.count == Self.malformed.count + 1)
    #expect(loaded.first { $0.id == "good" } == good)
    #expect(loaded.allSatisfy { $0.id == "good" || $0.atTurnEnd?.value.pause == nil })
    #expect(loaded.allSatisfy { $0.atTurnEnd?.value.removal == nil })
  }
}
