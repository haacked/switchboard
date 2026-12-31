import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

@Suite struct RunningCommandServiceTests {
  private static let command = "swift test --filter ChargeRetryTests --parallel --num-workers 4"

  private func summaries(
    _ change: (inout Service.Entry) -> Void = { _ in }
  ) throws -> (mac: SessionSummary, host: SessionSummary) {
    var session = Session(id: "m1", name: "m1", cwd: "/srv/repo", claudeSessionId: "u-m1", created: 5)
    session.host = "mini"
    session.started = true
    var entry = Service.Entry(session: session)
    let input: JSON = ["command": .string(Self.command), "description": "Run the charge retry tests"]
    let now = nowMs()
    for event in [
      Event(session: "m1", t: now - 3, kind: "SessionStart", data: [:]),
      Event(session: "m1", t: now - 2, kind: "UserPromptSubmit", data: ["prompt": "go"]),
      Event(
        session: "m1", t: now - 1, kind: "PreToolUse",
        data: ["tool_name": "Bash", "tool_use_id": "t1", "tool_input": input]),
    ] { entry.facts.apply(event) }
    change(&entry)
    var result: (SessionSummary, SessionSummary)?
    try withHostService(hosts: miniHosts(listing: "acme/widgets")) { service, _ in
      result = service.queue.sync {
        service.entries["m1"] = entry
        return (service.summary("m1"), service.summary("m1", for: .remote(.host("mini"))))
      }
    }
    return try #require(result)
  }

  @Test func onlyThisMacGetsTheWholeCommand() throws {
    let (mac, host) = try summaries()

    #expect(mac.runningCommand == RunningCommand(command: Self.command, description: "Run the charge retry tests"))
    #expect(host.runningCommand == nil)
    #expect(mac.reason == host.reason && !mac.reason.contains(Self.command))
  }

  /// The start of the session waits in line, so its reason is not the command that ran before.
  @Test func aReasonThatReplacesTheCommandGivesNone() throws {
    let (mac, _) = try summaries { $0.queuedSince = 1 }

    #expect(mac.runningCommand == nil, "\(mac.reason)")
  }
}
