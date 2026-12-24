import Glibc

/// The parts of Apple's `OSAllocatedUnfairLock` that Switchboard uses, over a pthread mutex.
public struct OSAllocatedUnfairLock<State>: @unchecked Sendable {
  private final class Storage {
    var state: State
    let mutex = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)

    init(_ state: State) {
      self.state = state
      let status = pthread_mutex_init(mutex, nil)
      precondition(status == 0, "pthread_mutex_init failed with \(status)")
    }

    deinit {
      pthread_mutex_destroy(mutex)
      mutex.deallocate()
    }
  }

  private let storage: Storage

  public init(initialState: State) { storage = Storage(initialState) }

  public init(uncheckedState: State) { storage = Storage(uncheckedState) }

  public func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
    pthread_mutex_lock(storage.mutex)
    defer { pthread_mutex_unlock(storage.mutex) }
    return try body(&storage.state)
  }

  public func withLockUnchecked<R>(_ body: (inout State) throws -> R) rethrows -> R { try withLock(body) }
}

/// The compiler looks this up in any module named `os` and warns when it is missing. The value is its default.
public let osLogStringSectionName = "__TEXT,__oslogstring,cstring_literals"
