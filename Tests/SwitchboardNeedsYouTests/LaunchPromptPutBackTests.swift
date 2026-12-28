import Foundation
import Testing

@testable import SwitchboardCore

/// `SessionFacts.launchPromptPutBack` says whether the log holds a put-back of the last launch's unread prompt
/// (#1210).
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
    var putBack: Bool
  }

  static let rows: [Row] =
    [
      Row(testDescription: "a launch alone", log: [launch], putBack: false),
      Row(testDescription: "a hold", log: [launch, hold], putBack: true),
      Row(
        testDescription: "a hold that names the prompt's sent event",
        log: [launch, sent(["held": true, "first": true, "resends": 7])], putBack: true),
      Row(
        testDescription: "a hold at a time before the launch's",
        log: [
          event("started", ["prompt": .string(prompt)], t: 10_000), sent(["held": true, "first": true], t: 9_000),
        ],
        putBack: true),
      Row(testDescription: "a queued message", log: [launch, sent()], putBack: false),
      Row(testDescription: "a message held for a pause", log: [launch, sent(["held": true])], putBack: false),
      Row(testDescription: "a resume message", log: [launch, sent(["first": true])], putBack: false),
      Row(
        testDescription: "another event with the hold's fields",
        log: [launch, event("pasting", ["text": .string(prompt), "held": true, "first": true])], putBack: false),
      Row(
        testDescription: "an account dialog that left the screen",
        log: [launch, event("account_closed", ["card": 1, "left": true])], putBack: false),
      Row(
        testDescription: "a refusal of a launch without a prompt",
        log: [launch, event("code_mode_refused", ["cause": "off", "prompt": .null])], putBack: false),
      Row(
        testDescription: "a closed dialog with an empty prompt",
        log: [launch, event("trust_closed", ["card": 1, "prompt": ""])], putBack: false),
      Row(testDescription: "a launch after a hold", log: [launch, hold, launch], putBack: false),
      Row(testDescription: "a launch after a closed dialog", log: [launch, closed, launch], putBack: false),
      Row(testDescription: "a hold of each of two launches", log: [launch, hold, launch, hold], putBack: true),
    ]
    + ["trust_closed", "account_closed", "servers_closed", "code_mode_refused"].map {
      Row(
        testDescription: "\($0) with the prompt", log: [launch, event($0, ["card": 1, "prompt": .string(prompt)])],
        putBack: true)
    }
    + ["trust_dialog", "servers_dialog", "account_dialog"].flatMap { dialog in
      [
        Row(
          testDescription: "a hold, then \(dialog) of the same launch", log: [launch, hold, opens(dialog, 0)],
          putBack: true),
        Row(
          testDescription: "a hold, then \(dialog) of a launch that the store refused",
          log: [launch, hold, opens(dialog, 5_000)], putBack: false),
      ]
    }

  /// The event of a startup dialog of the launch at `launch`.
  static func opens(_ dialog: String, _ launch: Int64) -> Event {
    event(dialog, ["launch": .number(Double(launch)), "prompt": "another prompt"], t: 6_000)
  }

  static func facts(_ log: [Event]) -> SessionFacts {
    var facts = SessionFacts()
    for event in log { facts.apply(event) }
    return facts
  }

  @Test(arguments: rows)
  func theLogSaysWhetherTheLastLaunchsPromptWentBack(_ row: Row) {
    #expect(Self.facts(row.log).launchPromptPutBack == row.putBack)
  }

  /// A snapshot holds the facts, and sbd applies only the later events to it.
  @Test(arguments: rows)
  func aSnapshotBetweenTheEventsChangesNothing(_ row: Row) throws {
    for cut in row.log.indices {
      var facts = try JSONCoding.convert(Self.facts(Array(row.log[..<cut])), to: SessionFacts.self)
      for event in row.log[cut...] { facts.apply(event) }
      #expect(facts.launchPromptPutBack == row.putBack)
    }
  }
}
