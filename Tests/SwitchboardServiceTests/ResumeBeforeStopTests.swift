import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// What a resume sends to a claude that the pause has not stopped yet. A denied call makes claude end its turn, so the
/// resume must tell it to continue. A claude that the pause never interrupted gets only a message that the resume or
/// the pause gives.
@Suite struct ResumeBeforeStopTests {
  struct Case: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var steps: [Step]
    var pauseMessage: String?
    var resumeMessage: String?
    /// The held messages after the resume, in order.
    var held: [String]
  }

  enum Step: Sendable {
    case pause, resume
    case call(String)
    case subagentCall(String)
    case rebuildFacts
  }

  static let resumeText = "Switchboard: You were paused by you. Continue where you left off."

  static let cases = [
    Case(testDescription: "no call since the pause", steps: [.pause], held: []),
    Case(testDescription: "no call, resume message", steps: [.pause], resumeMessage: "go on", held: ["go on"]),
    Case(testDescription: "no call, pause message", steps: [.pause], pauseMessage: "back", held: ["back"]),
    Case(testDescription: "a call before the pause", steps: [.call("t2"), .pause], held: []),
    Case(testDescription: "a denied call", steps: [.pause, .call("t2")], held: [resumeText]),
    Case(
      testDescription: "a denied call, resume message", steps: [.pause, .call("t2")], resumeMessage: "go on",
      held: ["go on"]),
    Case(
      testDescription: "a denied call, pause message", steps: [.pause, .call("t2")], pauseMessage: "back",
      held: ["back"]),
    Case(
      testDescription: "two denied calls", steps: [.pause, .call("t2"), .call("t3")], held: [resumeText]),
    Case(
      testDescription: "a subagent's denied call", steps: [.pause, .subagentCall("t2")], held: [resumeText]),
    Case(
      testDescription: "a denied call, then a second pause", steps: [.pause, .call("t2"), .pause], held: [resumeText]),
    Case(
      testDescription: "a denied call, then an sbd restart", steps: [.pause, .call("t2"), .rebuildFacts],
      held: [resumeText]),
    Case(
      testDescription: "a call that an earlier pause denied", steps: [.pause, .call("t2"), .resume, .pause],
      held: [resumeText]),
  ]

  @Test(.timeLimit(.minutes(1)), arguments: cases)
  func theResumeTellsAnInterruptedClaudeToContinue(_ c: Case) throws {
    try Self.withRunningClaude { service, child in
      for step in c.steps { try Self.run(step, c, service) }

      try Self.resume(service, message: c.resumeMessage)

      let entry = try #require(service.queue.sync { service.entries["s1"] })
      #expect(entry.session.pause == nil)
      #expect(entry.pending.map(\.text) == c.held)
      #expect(entry.resumeLaunch == nil)
      #expect(child.isRunning)
    }
  }

  /// Runs `body` with a service whose session s1 runs a stand-in for claude in the middle of a turn. The open call
  /// keeps a pause from stopping claude, so every resume comes before the stop.
  static func withRunningClaude(_ body: (Service, Process) throws -> Void) throws {
    try withSleepingChild { child in
      try withService { service, _ in
        try PauseHookGateTests.add(service, paused: false)
        let pid = Int(child.processIdentifier)
        service.queue.sync {
          service.mac.snapshot.panes[service.paneName("s1", .claude)] = live(pid)
          service.mac.snapshot.claudePids["s1"] = pid
          service.mac.snapshot.taken = .max
          _ = service.record("s1", "SessionStart", ["session_id": "c-s1"])
          _ = service.record("s1", "UserPromptSubmit", ["prompt": "go"])
          _ = service.record("s1", "PreToolUse", ["tool_name": "Bash", "tool_use_id": "t1"])
        }
        try body(service, child)
      }
    }
  }

  static func resume(_ service: Service, message: String? = nil) throws {
    try service.queue.sync {
      try service.unpause("s1", outcome: nil, message: message, trigger: .resume, by: .you, from: nil)
    }
  }

  static func run(_ step: Step, _ c: Case, _ service: Service) throws {
    switch step {
    case .pause:
      var args: [String: JSON] = ["session": "s1", "by": "you"]
      if let message = c.pauseMessage { args["message"] = .string(message) }
      let answer = service.handleOnLargeStack(Request(op: "pause", args: .object(args)))
      try #require(answer.ok, "\(answer)")
    case .resume: try resume(service)
    case .call(let id): _ = try PauseHookGateTests.answer(service, PauseHookGateTests.preToolUse(id: id))
    case .subagentCall(let id):
      _ = try PauseHookGateTests.answer(service, PauseHookGateTests.preToolUse(id: id, agent: "a1"))
    case .rebuildFacts:
      let events = try service.store.events(session: "s1")
      service.queue.sync {
        var facts = SessionFacts()
        for event in events { facts.apply(event) }
        service.entries["s1"]?.facts = facts
      }
    }
  }
}
