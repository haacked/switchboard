import Foundation

/// The shells that run beside the shared shell of one connection of a `HostLink`. Each is a session of its own on the
/// connection's ssh master. Every connection has a new `HostChannels`, so a command never runs on a later connection.
final class HostChannels: @unchecked Sendable {
  /// Guards every `var` below it.
  private let lock = NSLock()
  private var open: [any HostShell] = []
  private var ended = false

  /// Whether the connection ended.
  var hasEnded: Bool { lock.withLock { ended } }

  /// Adds a shell that `end` returns while it is open. It returns false, and adds nothing, once the connection ended.
  func add(_ shell: any HostShell) -> Bool {
    lock.withLock {
      if !ended { open.append(shell) }
      return !ended
    }
  }

  func close(_ shell: any HostShell) {
    lock.withLock { open.removeAll { $0 === shell } }
    shell.close()
  }

  /// Ends the use of the connection's shells and returns the open ones, which the caller closes.
  func end() -> [any HostShell] {
    lock.withLock {
      defer { open = [] }
      ended = true
      return open
    }
  }
}
