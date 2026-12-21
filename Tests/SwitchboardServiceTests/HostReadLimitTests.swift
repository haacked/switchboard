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
    let limit = HostReadLimit(seconds: 0.2)
    let gated = limit.gate(base)
    #expect(gated.exists("/a"))

    Thread.sleep(forTimeInterval: 0.3)

    #expect(!gated.exists("/a"))
    #expect(throws: APIError.self) { try gated.run("/bin/true", [], env: nil, input: nil, timeout: nil) }
    #expect(base.calls == ["exists /a"])
    #expect(base.runs.isEmpty)
  }
}
