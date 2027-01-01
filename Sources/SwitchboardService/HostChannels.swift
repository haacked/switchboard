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

  /// How many ssh sessions one connection has for this use at once. A command that runs in the shared shell takes none
  /// of them. The host's sshd limits the sessions of a connection, to 10 by default, and the shared shell and each
  /// terminal take one too.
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
  /// How long git commands go to the shared shell after the host did not open a shell for one. Each try costs a round
  /// trip, or the whole wait for the handshake.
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
    /// The command may open one shell. `waited` says whether it first waited for a session.
    case new(waited: Bool)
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
  /// The shells that left `open` and whose ssh process may still run. Each one holds a session of the host until its
  /// process ends, so it counts toward the limit of its use until then.
  private var closing: [(shell: any HostShell, use: HostChannelUse)] = []
  private var retryAt: Int64?
  private var ended = false

  init(host: String, handshakeSeconds: Double, now: @escaping @Sendable () -> Int64) {
    self.host = host
    self.handshakeSeconds = handshakeSeconds
    self.now = now
  }

  private var dropped: HostCommandNotSent {
    HostCommandNotSent(description: "\(host)'s link dropped before the command was sent")
  }

  /// Runs `body` with a shell that an earlier command left open, or with a new one that `start` starts. It waits while
  /// the sessions of `use` are at their limit. It runs `body` with `shared`, the shell of the connection's ssh master,
  /// when the new shell does not start or ends before its handshake. It throws `HostCommandNotSent`, and does not run
  /// `body`, when the connection ends first, when `deadline` passes before a session of `use` is free, and when no
  /// handshake comes within `handshakeSeconds` or by `deadline`, whichever is first. After the host refused a git
  /// shell, or gave no handshake in the whole `handshakeSeconds` or by the deadline of a command that did not wait for
  /// a session, git commands run with `shared` for `retryMs`, unless a git shell is idle.
  func withShell<T>(
    for use: HostChannelUse, until deadline: Date?, shared: any HostShell, start: Start,
    _ body: (any HostShell) throws -> T
  ) throws -> T {
    let shell: any HostShell
    switch try place(for: use, until: deadline) {
    case .shared: return try body(shared)
    case .idle(let idle): shell = idle
    case .new(let waited):
      do {
        shell = try openShell(for: use, beside: shared, until: deadline, afterWait: waited, start: start)
      } catch {
        if error is HostShellRefused { backOff(use) }
        state.withLock { endUse(use) }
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
  private func openShell(
    for use: HostChannelUse, beside shared: any HostShell, until deadline: Date?, afterWait waited: Bool, start: Start
  ) throws -> any HostShell {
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
    let seconds = max(0, min(handshakeSeconds, deadline?.timeIntervalSinceNow ?? handshakeSeconds))
    do {
      try add(shell)
      let settledInTime = settled.wait(timeout: .now() + seconds) == .success
      // The link learns of its master's end up to a second late, and another host's master can take the control path
      // then. The shell went through this link's master when that one still runs.
      guard !state.withLock({ ended }), shared.isRunning else { throw dropped }
      guard settledInTime else {
        // A command that waited for a session can have too little time left for any host to answer.
        if seconds >= handshakeSeconds || !waited { backOff(use) }
        throw HostCommandNotSent(description: "\(host) opened no second session within \(Int(seconds)) s")
      }
      guard shell.ready != nil else { throw HostShellRefused(reason: closeReason.withLock { $0 }) }
      return shell
    } catch {
      close(shell, of: use)
      throw error
    }
  }

  private func place(for use: HostChannelUse, until deadline: Date?) throws -> Place {
    var dead: [any HostShell] = []
    defer { dead.forEach { $0.close() } }
    state.lock()
    defer { state.unlock() }
    var waited = false
    while true {
      if ended { throw dropped }
      if let deadline, Date() >= deadline {
        throw HostCommandNotSent(
          description:
            "\(host) had its \(use.limit) \(use) sessions in use until the deadline, so sbd did not send this command")
      }
      if let shell = takeIdle(for: use, dropping: &dead) {
        running[use, default: 0] += 1
        return .idle(shell)
      }
      if use.reusesShells, let retryAt, now() < retryAt { return .shared }
      closing.removeAll { !$0.shell.isRunning }
      if running[use, default: 0] + closing.filter({ $0.use == use }).count < use.limit {
        running[use, default: 0] += 1
        return .new(waited: waited)
      }
      // Nothing reports the end of a closed shell's process, so the wait looks again every 50 ms while one runs.
      let wake = closing.isEmpty ? Date.distantFuture : Date().addingTimeInterval(0.05)
      waited = true
      _ = state.wait(until: min(deadline ?? .distantFuture, wake))
    }
  }

  /// The caller holds the lock. An idle shell whose ssh process ended is not used, also when a child of that process
  /// keeps the shell open. Each such shell goes to `dead`, which the caller closes after it unlocks.
  private func takeIdle(for use: HostChannelUse, dropping dead: inout [any HostShell]) -> (any HostShell)? {
    guard use.reusesShells else { return nil }
    while let shell = idle.popLast() {
      if shell.isOpen, shell.isRunning { return shell }
      retire(shell, from: use)
      dead.append(shell)
    }
    return nil
  }

  /// The caller holds the lock, and closes the shell after it unlocks.
  private func retire(_ shell: any HostShell, from use: HostChannelUse) {
    open.removeAll { $0 === shell }
    closing.append((shell, use))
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
      if keeps { idle.append(shell) } else { retire(shell, from: use) }
      endUse(use)
      return keeps
    }
    if !kept { shell.close() }
  }

  /// Closes a shell that never got a command.
  private func close(_ shell: any HostShell, of use: HostChannelUse) {
    state.withLock { retire(shell, from: use) }
    shell.close()
  }

  /// Sends git commands to the shared shell for `retryMs`, because the host did not open a shell.
  private func backOff(_ use: HostChannelUse) {
    guard use.reusesShells else { return }
    state.withLock { retryAt = now() + Self.retryMs }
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
