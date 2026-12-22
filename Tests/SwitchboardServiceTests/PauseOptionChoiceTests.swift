import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let label = "Pause until Ana replies"

extension Service {
  /// Adds the live session s1 whose stored card has one pause option with `until`. The event skips
  /// `TriageCard.clean`, as a card that another build stored does.
  fileprivate func addStoredPauseOption(until: String?) throws {
    try addLive("s1", name: "s1")
    let option = TriageOption(label: label, action: .pause, until: until)
    let card = TriageSummary(title: "t", kind: .approval, summary: "It waits on Ana.", options: [option])
    let event = try store.append(
      Event(session: "s1", t: nowMs(), kind: Triage.sessionEvent, data: try JSON(encoding: card)))
    queue.sync { entries["s1"]?.facts.apply(event) }
    try #require(try shownItem("s1").options.map(\.action) == [.pause])
  }

  fileprivate func choosePause(text: String?) throws -> Response {
    var args: [String: JSON] = [
      "session": "s1", "ref": .string(try shownItem("s1").ref), "option": "1", "action": "pause",
    ]
    if let text { args["text"] = .string(text) }
    return handleOnLargeStack(Request(op: "choose", args: .object(args)))
  }

  fileprivate func storedPause() -> Pause? { queue.sync { entries["s1"]?.session.pause } }
}

/// `choose` checks the link of a pause option itself. Without the check, `2h` would pause the session until a time.
@Suite(.timeLimit(.minutes(1))) struct PauseOptionChoiceTests {
  static let otherConditions = ["2h", "#12", "https://github.com/acme/widgets/pull/12", "session:s1"]

  @Test(arguments: otherConditions)
  func aStoredOptionWhoseLinkIsNotASlackThreadIsRefused(_ until: String) throws {
    try withService { service, _ in
      try service.addStoredPauseOption(until: until)

      let response = try service.choosePause(text: nil)

      #expect(!response.ok)
      #expect(response.error?.contains("Copy link") == true, "\(response.error ?? "chosen")")
      #expect(service.storedPause() == nil)
    }
  }

  @Test(arguments: otherConditions)
  func aTypedTextThatIsNotASlackThreadIsRefused(_ text: String) throws {
    try withService { service, _ in
      try service.addStoredPauseOption(until: nil)

      let response = try service.choosePause(text: text)

      #expect(!response.ok)
      #expect(response.error?.contains("Copy link") == true, "\(response.error ?? "chosen")")
      #expect(service.storedPause() == nil)
    }
  }

  @Test(arguments: [nil, "", " \n"] as [String?])
  func anOptionWithoutALinkAndWithoutATextAsksForTheLink(_ text: String?) throws {
    try withService { service, _ in
      try service.addStoredPauseOption(until: nil)

      let response = try service.choosePause(text: text)

      #expect(!response.ok)
      #expect(response.error?.contains(label) == true, "\(response.error ?? "chosen")")
      #expect(response.error?.contains("link") == true, "\(response.error ?? "chosen")")
      #expect(service.storedPause() == nil)
    }
  }
}
