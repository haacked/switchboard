import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// The app draws diagrams over a session's terminal only while its summary has no `awaitsReply`.
@Suite struct AwaitedReplySummaryTests {
  @Test(.timeLimit(.minutes(1)))
  func theSummarySaysWhileASessionAwaitsAReply() throws {
    let home = Home(path: try makeShortTempFolder())
    defer { try? FileManager.default.removeItem(atPath: home.path) }
    let service = try makeService(home: home)
    var session = Session(id: "s1", name: "s1", cwd: "/tmp", claudeSessionId: "u-s1", created: 5)
    session.started = true
    let hooks: [JSON] = [
      ["hook_event_name": "UserPromptSubmit", "prompt": "go"],
      ["hook_event_name": "Stop", "last_assistant_message": "Done."],
      ["hook_event_name": "UserPromptSubmit", "prompt": "next"],
    ]

    let awaits = try service.queue.sync {
      service.entries["s1"] = Service.Entry(session: session)
      return try hooks.map { payload in
        _ = try service.hook(["session": "s1", "payload": payload])
        return service.summary("s1").awaitsReply
      }
    }

    #expect(awaits == [true, nil, true])
  }
}
