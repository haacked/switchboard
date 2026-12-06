import Foundation
import Testing
import os

@testable import SwitchboardService

/// Starts a thread with `start` and returns the stack size that the thread reports for itself.
private func stackSize(ofThreadStartedBy start: (@escaping @Sendable () -> Void) -> Void) throws -> Int {
  let measured = OSAllocatedUnfairLock<Int?>(initialState: nil)
  let done = DispatchSemaphore(value: 0)
  start {
    let size = pthread_get_stacksize_np(pthread_self())
    measured.withLock { $0 = size }
    done.signal()
  }
  try #require(done.wait(timeout: .now() + 5) == .success, "the thread never ran")
  return try #require(measured.withLock { $0 })
}

@Suite struct LargeStackThreadTests {
  @Test func aLargeStackThreadHasTheLargeStackSize() throws {
    let detached = try stackSize(ofThreadStartedBy: { body in Thread.detachNewThread(body) })

    let large = try stackSize(ofThreadStartedBy: LargeStackThread.start)

    #expect(large >= LargeStackThread.stackSize, "the thread has \(large / 1024) KB of stack")
    #expect(large > detached, "large \(large / 1024) KB, detached \(detached / 1024) KB")
  }
}
