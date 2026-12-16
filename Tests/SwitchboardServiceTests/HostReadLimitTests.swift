import Foundation
import Testing
import os

@testable import SwitchboardCore
@testable import SwitchboardService

/// A machine whose every path exists. It counts the calls of `exists`.
private struct CountingMachine: InertMachine {
  let calls = OSAllocatedUnfairLock(initialState: 0)

  func run(_ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?) throws
    -> CommandResult
  {
    CommandResult(status: 0, stdout: "", stderr: "", timedOut: false)
  }

  func exists(_ path: String) -> Bool {
    calls.withLock { $0 += 1 }
    return true
  }
}

@Suite struct HostReadLimitTests {
  @Test func aReadThatEndsInTimeReturnsItsResult() {
    let limit = HostReadLimit(seconds: 5)

    #expect(limit.run { "read" } == "read")
  }

  @Test func aReadThatOutlastsTheLimitReturnsNilAtTheDeadline() {
    let limit = HostReadLimit(seconds: 0.5)
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }

    let started = Date()
    let result = limit.run { () -> String in
      release.wait()
      return "late"
    }

    #expect(result == nil)
    #expect(Date().timeIntervalSince(started) < 3)
  }

  @Test func aGatedMachineSendsNothingOnceTheLimitPassed() throws {
    let base = CountingMachine()
    let limit = HostReadLimit(seconds: 0.2)
    let gated = limit.gate(base)
    #expect(gated.exists("/a"))

    Thread.sleep(forTimeInterval: 0.3)

    #expect(!gated.exists("/a"))
    #expect(throws: APIError.self) { try gated.run("/bin/true", [], env: nil, input: nil, timeout: nil) }
    #expect(base.calls.withLock { $0 } == 1)
  }

  @Test func theErrorTextNamesTheLimit() {
    #expect(HostReadLimit(seconds: 20).missed("the read") == "the read did not finish within 20 s")
  }
}
