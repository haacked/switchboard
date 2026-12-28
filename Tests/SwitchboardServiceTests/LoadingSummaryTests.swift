import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

@Suite struct LoadingSummaryTests {
  /// `load` records events off the state queue. A summary block that those events queued would read `entries` while
  /// `load` still writes it, so no turn summary starts until `load` finishes.
  @Test func aTurnThatEndsWhileLoadingStartsNoSummaryUntilLoadFinishes() throws {
    let h = try PollerHarness()
    let service = h.service
    let cwd = "\(h.home.path)/work/s1"
    try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
    var s = Session(id: "s1", name: "widgets", cwd: cwd, claudeSessionId: "c-s1", created: 5)
    s.started = true
    s.claudeConfigDir = "\(cwd)/claude"
    try service.store.save(s)
    func turn() {
      _ = service.record("s1", "UserPromptSubmit", ["hook_event_name": "UserPromptSubmit", "prompt": "Open it."])
      _ = service.record("s1", "Stop", ["hook_event_name": "Stop", "last_assistant_message": "Opened #42."])
    }

    service.loading = true
    service.queue.sync { service.entries["s1"] = Service.Entry(session: s) }
    turn()
    #expect(service.entries["s1"]?.summaryAttempt == 0)

    service.queue.sync {
      service.loading = false
      turn()
    }
    service.queue.sync {}
    let e = try #require(service.queue.sync { service.entries["s1"] })
    #expect(e.summaryAttempt != 0 && e.summaryAttempt == e.facts.lastStop)
  }

  /// Text that sbd reads after a summary attempt can come from the middle of a turn whose hooks it missed.
  @Test(arguments: [("", true), ("\n", false), ("Opened #42.", false)])
  func onlyTheTextOfAStopWithoutTextGetsASummaryAttempt(_ stopped: String, _ attempted: Bool) throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      try service.queue.sync {
        _ = service.record("s1", "UserPromptSubmit", ["hook_event_name": "UserPromptSubmit", "prompt": "Open it."])
        _ = service.record("s1", "Stop", ["hook_event_name": "Stop", "last_assistant_message": .string(stopped)])
        let first = try #require(service.entries["s1"])
        try #require((first.summaryAttempt == 0) == attempted)

        service.applyTail(
          TranscriptTail(lastReply: "Want me to run the tests?", lastActivity: nowMs()), to: "s1", offset: 0)

        let second = try #require(service.entries["s1"])
        #expect((second.summaryAttempt != first.summaryAttempt) == attempted)
        #expect((second.summaryAttempt == second.facts.lastStop) == attempted)
      }
    }
  }
}
