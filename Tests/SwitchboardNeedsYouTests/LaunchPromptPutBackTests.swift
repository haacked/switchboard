import Foundation
import Testing

@testable import SwitchboardCore

/// `SessionFacts.putBackPrompts` holds the prompts that went back to the queue since the last launch (#1210).
@Suite struct LaunchPromptPutBackTests {
  static let prompt = "/go x"

  static func event(_ kind: String, _ data: [String: JSON] = [:], t: Int64 = 0) -> Event {
    Event(session: "s1", t: t, kind: kind, data: .object(data))
  }

  static func sent(_ extra: [String: JSON] = [:], t: Int64 = 0) -> Event {
    event("sent", ["text": .string(prompt), "delivery": "queued"].merging(extra) { $1 }, t: t)
  }

  static let launch = event("resumed", ["prompt": .string(prompt)])
  static let hold = sent(["held": true, "first": true])
  static let closed = event("trust_closed", ["card": 1, "prompt": .string(prompt)])

  struct Row: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var log: [Event]
    var putBack: Set<String>
  }

  static let rows: [Row] =
    [
      Row(testDescription: "a launch alone", log: [launch], putBack: []),
      Row(testDescription: "a hold", log: [launch, hold], putBack: [prompt]),
      Row(
        testDescription: "a hold that names the prompt's sent event",
        log: [launch, sent(["held": true, "first": true, "resends": 7])], putBack: [prompt]),
      Row(
        testDescription: "a hold at a time before the launch's",
        log: [
          event("started", ["prompt": .string(prompt)], t: 10_000), sent(["held": true, "first": true], t: 9_000),
        ],
        putBack: [prompt]),
      Row(testDescription: "a queued message", log: [launch, sent()], putBack: []),
      Row(testDescription: "a message held for a pause", log: [launch, sent(["held": true])], putBack: []),
      Row(testDescription: "a resume message", log: [launch, sent(["first": true])], putBack: []),
      Row(
        testDescription: "another event with the hold's fields",
        log: [launch, event("pasting", ["text": .string(prompt), "held": true, "first": true])], putBack: []),
      Row(
        testDescription: "an account dialog that left the screen",
        log: [launch, event("account_closed", ["card": 1, "left": true])], putBack: []),
      Row(
        testDescription: "a refusal of a launch without a prompt",
        log: [launch, event("code_mode_refused", ["cause": "off", "prompt": .null])], putBack: []),
      Row(
        testDescription: "a closed dialog with an empty prompt",
        log: [launch, event("trust_closed", ["card": 1, "prompt": ""])], putBack: []),
      Row(testDescription: "a launch after a hold", log: [launch, hold, launch], putBack: []),
      Row(testDescription: "a launch after a closed dialog", log: [launch, closed, launch], putBack: []),
      Row(testDescription: "a hold of each of two launches", log: [launch, hold, launch, hold], putBack: [prompt]),
      Row(
        testDescription: "put-backs of two prompts since one launch",
        log: [launch, event("trust_closed", ["card": 1, "prompt": "another prompt"]), hold],
        putBack: [prompt, "another prompt"]),
    ]
    + ["trust_closed", "account_closed", "servers_closed", "code_mode_refused"].map {
      Row(
        testDescription: "\($0) with the prompt", log: [launch, event($0, ["card": 1, "prompt": .string(prompt)])],
        putBack: [prompt])
    }

  static func facts(_ log: [Event]) -> SessionFacts {
    var facts = SessionFacts()
    for event in log { facts.apply(event) }
    return facts
  }

  @Test(arguments: rows)
  func theLogSaysWhichPromptsWentBackSinceTheLastLaunch(_ row: Row) {
    #expect(Self.facts(row.log).putBackPrompts == row.putBack)
  }

  /// A snapshot holds the facts, and sbd applies only the later events to it.
  @Test(arguments: rows)
  func aSnapshotBetweenTheEventsChangesNothing(_ row: Row) throws {
    for cut in row.log.indices {
      var facts = try JSONCoding.convert(Self.facts(Array(row.log[..<cut])), to: SessionFacts.self)
      for event in row.log[cut...] { facts.apply(event) }
      #expect(facts.putBackPrompts == row.putBack)
    }
  }
}
