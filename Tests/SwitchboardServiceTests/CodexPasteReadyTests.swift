import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// `readyForPaste` for a Codex session with no SessionStart since its launch and no prompt on its way. The paste
/// settle wait counts from the launch. Codex's own dialog sends no hook and starts no turn. Only an open permission
/// or question keeps a paste from pressing Enter on it.
@Suite struct CodexPasteReadyTests {
  static let launch: Int64 = 10 * 60_000

  /// A live Codex session whose launch had no prompt, after `events`.
  static func entry(_ events: [(String, JSON)]) -> Service.Entry {
    var session = Session(id: "s1", name: "t", cwd: "/tmp", branch: nil, claudeSessionId: "", model: nil, created: 0)
    session.agent = .codex
    var e = Service.Entry(session: session)
    for (i, (kind, data)) in ([("started", [:]), ("running", [:])] + events).enumerated() {
      e.facts.apply(Event(id: Int64(i + 1), session: "s1", t: launch + Int64(i), kind: kind, data: data))
    }
    return e
  }

  static func ready(_ e: Service.Entry) throws -> Bool {
    var result = false
    try withService { service, _ in
      result = service.queue.sync {
        service.entries["s1"] = e
        return service.readyForPaste("s1", now: launch + 60_000)
      }
    }
    return result
  }

  @Test func aSessionWithNothingOpenTakesAPaste() throws {
    let e = Self.entry([])
    try #require(Service.awaitsFirstThread(e))

    #expect(try Self.ready(e))
  }

  /// A codex that runs none of sbd's hooks sends no UserPromptSubmit, so the paste waits until the rollout shows the
  /// prompt's turn ended.
  @Test func aHooklessSessionTakesAPasteOnceTheRolloutShowsThePromptsTurnEnded() throws {
    let pasted = Self.entry([("pasting", ["text": "hello"]), ("hooks-missing", [:])])
    try #require(!Service.awaitsFirstThread(pasted))
    #expect(try !Self.ready(pasted))

    let ended = Self.entry([("pasting", ["text": "hello"]), ("hooks-missing", [:]), ("rollout-turn-ended", [:])])

    #expect(try Self.ready(ended))
  }

  @Test func codexsOwnDialogRefusesAPaste() throws {
    let e = Self.entry([("action-required", ["shown": true])])
    try #require(e.facts.openPermission != nil && !e.facts.turnRunning)

    #expect(try !Self.ready(e))
  }

  @Test func anOpenQuestionRefusesAPaste() throws {
    let question: JSON = [
      "hook_event_name": "PermissionRequest", "tool_name": "AskUserQuestion",
      "tool_input": ["questions": [["question": "Which?", "options": [["label": "a"]]]]],
    ]
    let e = Self.entry([("PermissionRequest", question)])
    try #require(e.facts.openQuestion != nil && !e.facts.turnRunning)

    #expect(try !Self.ready(e))
  }
}

/// Codex 0.172 titles its pane `[ ! ] Action Required | <title> | <folder>` while its approval dialog shows, with the
/// `!` blinking to `.`, and puts `● ` before it while its microphone listens.
@Suite struct CodexActionTitle {
  @Test(arguments: [
    "[ ! ] Action Required | project", "[ . ] Action Required | fix it | project", "● [ ! ] Action Required | project",
    "● [ . ] Action Required",
  ])
  func codexsApprovalTitleIsTheDialog(_ title: String) {
    #expect(Service.isCodexActionTitle(title))
  }

  @Test(arguments: [
    "[ x ] Action Required | project", "project", "fix [ ! ] Action Required | project", "● project",
    "[ ! ] Action Requiredness | project", "●[ ! ] Action Required | project",
  ])
  func anotherTitleIsNotTheDialog(_ title: String) {
    #expect(!Service.isCodexActionTitle(title))
  }
}
