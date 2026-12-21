import Foundation
import os

/// Starts threads with more stack than the 512 KB that a secondary thread gets by default.
enum LargeStackThread {
  /// A debug build of a request such as a poll that clears a PR's conflict has used more than 512 KB.
  static let stackSize = 8 << 20

  static func start(_ body: @escaping @Sendable () -> Void) {
    let thread = Thread(block: body)
    thread.stackSize = stackSize
    thread.start()
  }

  /// Runs `body` on a new thread and returns its result. The calling thread waits.
  static func run<T: Sendable>(_ body: @escaping @Sendable () -> T) -> T { run(until: nil, body)! }

  /// Runs `body` on a new thread and returns its result, or nil when `body` has not returned by `deadline`. The
  /// calling thread waits only until then. A late `body` runs on, and its result is dropped.
  static func run<T: Sendable>(until deadline: Date?, _ body: @escaping @Sendable () -> T) -> T? {
    let result = OSAllocatedUnfairLock<T?>(initialState: nil)
    let done = DispatchSemaphore(value: 0)
    start {
      let value = body()
      result.withLock { $0 = value }
      done.signal()
    }
    if let deadline {
      guard done.wait(timeout: .now() + max(0, deadline.timeIntervalSinceNow)) == .success else { return nil }
    } else {
      done.wait()
    }
    return result.withLock { $0 }
  }
}
