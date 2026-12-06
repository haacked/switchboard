import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let sessionId = "s1"

/// sbd's verdict reads `recheckSeconds.requested` from config.json for the busy hold. These tests never move
/// `Clock`, because it is global to the test process. They move the end of the turn back instead.
@Suite final class BusyHoldConfigTests {
  let home: Home
  let service: Service

  init() throws {
    home = Home(path: try makeShortTempFolder())
    let config: JSON = [
      "claude": "/usr/bin/false", "tmux": "/usr/bin/true", "github": ["pollSeconds": 0],
      "depot": ["enabled": false], "recheckSeconds": ["requested": 60],
    ]
    try config.text.write(toFile: home.config, atomically: true, encoding: .utf8)
    service = try Service(home: home, sbPath: "/usr/bin/true")
    let s = Session(id: sessionId, name: "widgets", cwd: home.path, claudeSessionId: "c-\(sessionId)", created: 5)
    let pr = PullRequest(
      id: StatusReads.prId, number: 42, url: "https://github.com/\(StatusReads.repo)/pull/42", repo: StatusReads.repo,
      title: "Count the DLQ lookups", head: "haacked/dlq", headSha: "abc123", mergeable: .conflicting,
      checks: "SUCCESS", author: "haacked")
    let prJSON = try JSON(encoding: pr)
    service.queue.sync {
      service.entries[sessionId] = Service.Entry(session: s)
      _ = service.record(sessionId, "UserPromptSubmit", ["hook_event_name": "UserPromptSubmit", "prompt": "Fix it."])
      _ = service.record(sessionId, "Stop", ["hook_event_name": "Stop", "last_assistant_message": "Tests running."])
      _ = service.record(sessionId, "pr", ["pr": prJSON, "comments": []])
      _ = service.record(sessionId, "job", ["count": 1])
    }
  }

  deinit { try? FileManager.default.removeItem(atPath: home.path) }

  /// The state when the turn ended `ago` ms before now.
  func state(turnEndedAgo ago: Int64) -> AttentionState {
    service.queue.sync {
      let now = nowMs()
      service.entries[sessionId]!.facts.lastTurnEnd = now - ago
      let e = service.entries[sessionId]!
      return service.evaluate(e.session, e.facts, now: now).state
    }
  }

  @Test func aRunningJobHoldsTheConflictUntilTheConfiguredTime() {
    #expect(state(turnEndedAgo: 30_000) == .waiting)
    #expect(state(turnEndedAgo: 61_000) == .needsYou)
  }
}
