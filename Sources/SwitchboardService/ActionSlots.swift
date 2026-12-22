import SwitchboardCore
import os

/// The keys that an action is in flight on. A key takes one action at a time.
final class ActionSlots: Sendable {
  private let taken = OSAllocatedUnfairLock<Set<String>>(initialState: [])

  /// Runs `body` while `key` holds its slot, and throws `busy` when another action holds it.
  func hold<T>(_ key: String, busy: String, _ body: () throws -> T) throws -> T {
    guard taken.withLock({ $0.insert(key).inserted }) else { throw APIError(busy) }
    defer { taken.withLock { _ = $0.remove(key) } }
    return try body()
  }

  func holds(_ key: String) -> Bool { taken.withLock { $0.contains(key) } }
}
