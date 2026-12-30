import Foundation
import SwitchboardCore
import os

/// The commands that run beside a host's shared shell.
enum HostChannelUse: Sendable {
  /// A git command that answers at once in most repos. Such commands share a few shells, and each shell stays open for
  /// the next one.
  case git
  /// A command that can take long. It has a shell for itself, which closes after it.
  case long

  /// How many of these commands run at once on one connection. The host's sshd limits the sessions of a connection, to
  /// 10 by default, and the shared shell and each terminal take one too.
  var limit: Int {
    switch self {
    case .git: 2
    case .long: 3
    }
  }

  /// Whether a shell stays open for the next command of this use.
  var reusesShells: Bool { self == .git }
}

/// The end of a shell before its handshake, so no command went there.
private struct HostShellRefused: Error {
  var reason: String
}

/// The shells that run beside the shared shell of one connection of a `HostLink`. Each is a session of its own on the
/// connection's ssh master. Every connection has a new `HostChannels`, so a command never runs on a later connection.
final class HostChannels: @unchecked Sendable {
  /// How long git commands go to the shared shell after a shell for one did not open. Each try costs a round trip, or
  /// the whole wait for the handshake.
  static let retryMs: Int64 = 60_000

  /// Starts ssh for one shell. Its arguments are the `onReady` and `onClose` of `RemoteShell.init`.
  typealias Start = (
    _ onReady: @escaping @Sendable (RemoteShellProtocol.Ready) -> Void, _ onClose: @escaping @Sendable (String) -> Void
  ) throws -> any HostShell

  private enum Place {
    /// The connection's shared shell.
    case shared
    /// An open shell that no other command uses.
    case idle(any HostShell)
    /// The command may open one shell.
    case new
  }

  private let host: String
  /// How long a new shell has for its handshake.
  private let handshakeSeconds: Double
  private let now: @Sendable () -> Int64
  /// Guards every `var` below it. A change that can let a waiting command go on wakes them all.
  private let state = NSCondition()
  private var open: [any HostShell] = []
  /// The shells in `open` that no command uses.
  private var idle: [any HostShell] = []
  /// The commands of each use that have a shell or are opening one.
  private var running: [HostChannelUse: Int] = [:]
  private var retryAt: Int64?
  private var ended = false

  init(host: String, handshakeSeconds: Double, now: @escaping @Sendable () -> Int64) {
    self.host = host
    self.handshakeSeconds = handshakeSeconds
    self.now = now
  }

  private var dropped: APIError { APIError("\(host)'s link dropped before the command was sent") }

  /// Runs `body` with a shell that an earlier command left open, or with a new one that `start` starts. It waits while
  /// `use` is at its limit. It runs `body` with `shared`, the shell of the connection's ssh master, when the new shell
  /// does not start or ends before its handshake, and for `retryMs` after a git shell did not open. It throws, and does
  /// not run `body`, when the connection ends first, when `seconds` pass before another command ends, and when no
  /// handshake comes within `handshakeSeconds` or `seconds`, whichever is shorter.
  func withShell<T>(
    for use: HostChannelUse, within seconds: Double?, shared: any HostShell, start: Start,
    _ body: (any HostShell) throws -> T
  ) throws -> T {
    let shell: any HostShell
    switch try place(for: use, within: seconds) {
    case .shared: return try body(shared)
    case .idle(let idle): shell = idle
    case .new:
      do {
        shell = try openShell(beside: shared, within: seconds, start: start)
      } catch {
        openFailed(use)
        guard let refusal = error as? HostShellRefused else { throw error }
        logLine(
          "host \(host): a \(use) command runs in the connection's shell, as no other one opened: \(refusal.reason)")
        return try body(shared)
      }
    }
    defer { giveBack(shell, from: use) }
    return try body(shell)
  }

  /// Starts a shell and waits for its handshake. It throws `HostShellRefused` when the shell does not start or ends
  /// first.
  private func openShell(beside shared: any HostShell, within deadline: Double?, start: Start) throws -> any HostShell {
    let settled = DispatchSemaphore(value: 0)
    let closeReason = OSAllocatedUnfairLock(initialState: "")
    let shell: any HostShell
    do {
      shell = try start(
        { _ in settled.signal() },
        { reason in
          closeReason.withLock { $0 = reason }
          settled.signal()
        })
    } catch {
      throw HostShellRefused(reason: "\(error)")
    }
    let seconds = min(handshakeSeconds, deadline ?? handshakeSeconds)
    do {
      try add(shell)
      let settledInTime = settled.wait(timeout: .now() + seconds) == .success
      // The link learns of its master's end up to a second late, and another host's master can take the control path
      // then. The shell went through this link's master when that one still runs.
      guard !state.withLock({ ended }), shared.isRunning else { throw dropped }
      guard settledInTime else { throw APIError("\(host) opened no second session within \(Int(seconds)) s") }
      guard shell.ready != nil else { throw HostShellRefused(reason: closeReason.withLock { $0 }) }
      return shell
    } catch {
      close(shell)
      throw error
    }
  }

  private func place(for use: HostChannelUse, within seconds: Double?) throws -> Place {
    let deadline = seconds.map { Date().addingTimeInterval($0) }
    state.lock()
    defer { state.unlock() }
    while true {
      if ended { throw dropped }
      if let shell = takeIdle(for: use) {
        running[use, default: 0] += 1
        return .idle(shell)
      }
      if use.reusesShells, let retryAt, now() < retryAt { return .shared }
      if running[use, default: 0] < use.limit {
        running[use, default: 0] += 1
        return .new
      }
      if let deadline, Date() >= deadline {
        throw APIError(
          "\(host) ran \(use.limit) other \(use) commands until the deadline, so sbd did not send this one")
      }
      _ = state.wait(until: deadline ?? .distantFuture)
    }
  }

  /// The caller holds the lock.
  private func takeIdle(for use: HostChannelUse) -> (any HostShell)? {
    guard use.reusesShells else { return nil }
    while let shell = idle.popLast() {
      if shell.isOpen { return shell }
      open.removeAll { $0 === shell }
    }
    return nil
  }

  /// Adds a new shell, which `end` returns while it is open. It throws once the connection ended.
  private func add(_ shell: any HostShell) throws {
    try state.withLock {
      if ended { throw dropped }
      open.append(shell)
    }
  }

  private func giveBack(_ shell: any HostShell, from use: HostChannelUse) {
    let kept = state.withLock {
      let keeps = use.reusesShells && !ended && shell.isOpen
      if keeps { idle.append(shell) } else { open.removeAll { $0 === shell } }
      endUse(use)
      return keeps
    }
    if !kept { shell.close() }
  }

  /// Closes a shell that never got a command.
  private func close(_ shell: any HostShell) {
    state.withLock { open.removeAll { $0 === shell } }
    shell.close()
  }

  private func openFailed(_ use: HostChannelUse) {
    state.withLock {
      if use.reusesShells { retryAt = now() + Self.retryMs }
      endUse(use)
    }
  }

  /// The caller holds the lock.
  private func endUse(_ use: HostChannelUse) {
    running[use, default: 0] -= 1
    state.broadcast()
  }

  /// Ends the use of the connection's shells and returns the open ones, which the caller closes. Each waiting command
  /// fails.
  func end() -> [any HostShell] {
    state.withLock {
      defer {
        open = []
        idle = []
      }
      ended = true
      state.broadcast()
      return open
    }
  }
}
