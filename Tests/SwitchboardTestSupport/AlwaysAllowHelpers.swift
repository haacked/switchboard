import Testing

@testable import SwitchboardCore

/// A held card for the write-restart.json request with other suggestions, or
/// with none when `suggestions` is nil. Its id is 3.
public func suggestionCard(_ suggestions: JSON?, mode: String = "default") throws -> Card {
  var data = try #require(try eventFixture("write-restart").object)
  data["permission_suggestions"] = suggestions
  data["permission_mode"] = .string(mode)
  let request = Event(id: 3, session: "s1", t: 2, kind: "PermissionRequest", data: .object(data))
  return try #require(SessionReplay.replaying([request], session: session()).facts.cards.first)
}
