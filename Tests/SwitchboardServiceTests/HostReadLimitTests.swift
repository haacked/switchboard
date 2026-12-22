import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

@Suite struct HostReadLimitTests {
  @Test func aReadThatEndsInTimeReturnsItsResult() throws {
    let limit = HostReadLimit(seconds: 5)

    #expect(try limit.run("the read") { "read" } == "read")
  }

  @Test func aReadThatOutlastsTheLimitThrowsAtTheDeadline() {
    let limit = HostReadLimit(seconds: 1)
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }

    let started = Date()
    let error = #expect(throws: APIError.self) { try limit.run("the read") { release.wait() } }

    #expect(error.map { "\($0)" } == "the read did not finish within 1 s")
    #expect(Date().timeIntervalSince(started) < 4)
  }

  @Test func aReadThatFindsNothingInTimeIsNotATimeout() throws {
    let limit = HostReadLimit(seconds: 5)

    #expect(try limit.run("the read") { nil as String? } == nil)
  }

  @Test func aGatedMachineSendsNothingOnceTheLimitPassed() {
    let base = CallRecorder()
    #expect(HostReadLimit(seconds: 60).gate(base).exists("/a"))

    let gated = HostReadLimit(seconds: -1).gate(base)

    #expect(!gated.exists("/a"))
    #expect(throws: APIError.self) { try gated.run("/bin/true", [], env: nil, input: nil, timeout: nil) }
    #expect(base.calls == ["exists /a"])
    #expect(base.runs.isEmpty)
  }
}

@Suite struct RequestReadLimitTests {
  private func expectTimeout(_ op: String, of service: Service) {
    let response = service.handleOnLargeStack(Request(op: op, args: ["session": "s1", "role": "assistant"]))

    #expect(!response.ok)
    #expect(response.error?.contains("did not finish within") == true, "\(response.error ?? "")")
  }

  /// The session has no reply from a Stop hook, so `reply` has nothing to fall back on.
  @Test(arguments: ["reply", "item-context", "chat-log"])
  func aTranscriptReadThatOutlastsTheLimitFails(_ op: String) throws {
    try withHostService(config: ["hostReadSeconds": 0]) { service, _ in
      try service.addLive("s1", name: "s1")

      expectTimeout(op, of: service)
    }
  }

  @Test func aCommandsReadThatOutlastsTheLimitFails() throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      service.slashReadSeconds = 0

      expectTimeout("slash-commands", of: service)
    }
  }

  @Test func aListingReadThatTheLimitCutOffKeepsTheSavedListing() throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      var state = SkillListing.State()
      state.commands = []
      state.offset = 42
      let saved = (path: "/t/u-s1.jsonl", state: state)
      service.queue.sync { service.slashListings["s1"] = saved }
      let machine = HostReadLimit(seconds: -1).gate(CallRecorder())
      let transcript = ClaudeTranscript(path: saved.path, machine: machine)

      _ = service.skillListing("s1", findTranscript: { transcript }, cached: saved)

      #expect(service.queue.sync { service.slashListings["s1"]?.state } == saved.state)
    }
  }
}
