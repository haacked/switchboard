import Foundation
import Testing

@testable import SwitchboardCore

private let turn = [event("SessionStart", 0), event("UserPromptSubmit", 1000, ["prompt": "go"])]

private func call(_ name: String, _ input: [String: JSON], id: String = "t1", at t: Int64 = 2000) -> Event {
  event("PreToolUse", t, tool(name, input, id: id))
}

private func bash(_ command: String, _ description: String? = nil, id: String = "t1", at t: Int64 = 2000) -> Event {
  var input: [String: JSON] = ["command": .string(command)]
  input["description"] = description.map { .string($0) }
  return call("Bash", input, id: id, at: t)
}

private func verdict(_ events: [Event]) -> Verdict {
  Attention.evaluate(session(), facts(events), now: 3 * 60_000)
}

/// What sbd puts in the session's summary after `events`.
private func shown(_ events: [Event]) -> (description: String?, command: String)? {
  guard verdict(events).namesTool else { return nil }
  return facts(events).runningTool.flatMap(RunningCommand.init).map { ($0.description, $0.command) }
}

@Suite struct RunningCommandTests {
  /// Longer than the 50 characters that the reason keeps.
  private static let command = "swift test --filter ChargeRetryTests --parallel --num-workers 4"

  @Test func aRunningBashCallGivesItsDescriptionAndWholeCommand() throws {
    let running = try #require(shown(turn + [bash(Self.command, "Run the charge retry tests")]))

    #expect(running.description == "Run the charge retry tests")
    #expect(running.command == Self.command)
  }

  @Test(arguments: [String?.none, "", "  "])
  func aCallWithoutADescriptionGivesOnlyItsCommand(_ description: String?) throws {
    let running = try #require(shown(turn + [bash("make test", description)]))

    #expect(running.description == nil)
    #expect(running.command == "make test")
  }

  @Test func capsTheDescriptionAndTheCommand() throws {
    let long = String(repeating: "x", count: 200_000)
    let running = try #require(shown(turn + [bash(long, long)]))
    let description = try #require(running.description)

    for text in [description, running.command] {
      #expect(text.hasPrefix(String(repeating: "x", count: 50)))
    }
    #expect(description.count == RunningCommand.descriptionMax)
    #expect(running.command.count == RunningCommand.commandMax)
  }

  @Test func ofTwoRunningCallsItIsTheOneThatTheReasonNames() throws {
    let events = turn + [bash("make first", "First", id: "t1"), bash("make second", "Second", id: "t2", at: 2001)]
    let running = try #require(shown(events))

    #expect(verdict(events).reason.contains(running.command))
    #expect(running.description == (running.command == "make first" ? "First" : "Second"))
  }

  /// In the last case the Bash call still runs, and the reason names the Edit call.
  @Test(arguments: [
    turn,
    turn + [call("Edit", ["file_path": "/x/Main.swift", "description": "Edit it"])],
    turn + [bash("make test", "Run the tests"), event("PostToolUse", 3000, tool("Bash", [:], id: "t1"))],
    turn + [
      bash("make test", "Run the tests"),
      event("PermissionRequest", 3000, tool("Edit", ["file_path": "/x/Main.swift"])),
    ],
  ])
  func aReasonThatIsNotABashCallGivesNone(_ events: [Event]) {
    #expect(shown(events) == nil, "\(verdict(events).reason)")
  }

  /// `sb ls`, permission titles, acknowledgments, and item refs read the reason.
  @Test func theReasonKeepsTheRawCommand() {
    #expect(verdict(turn + [bash("make test", "Run the tests")]).reason.hasPrefix("`make test`"))
  }
}
