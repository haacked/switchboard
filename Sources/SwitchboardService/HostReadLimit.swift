import Foundation
import SwitchboardCore

/// A command that sbd did not send, so the host never ran it.
struct HostCommandNotSent: Error, CustomStringConvertible {
  let description: String
}

/// A command that can't be written for a host's shell, so sbd did not send it. A retry fails the same way.
struct HostCommandInvalid: Error, CustomStringConvertible {
  let description: String
}

/// A command that ssh took whole and that got no answer before its deadline, though the shell stayed open. The host
/// ends a command that runs past its timeout and then answers, so the command's program may be one that the host can't
/// end.
struct HostCommandUnanswered: Error, CustomStringConvertible {
  let description: String
}

extension Error {
  /// Whether the host never got the command that failed with this error. False means that the command may have run.
  var sentNothingToHost: Bool {
    self is HostCommandNotSent || self is HostCommandInvalid || (self as? HostUnread)?.unsent == true
  }
}

/// The time that one request gives its reads of a host or of a session's files while its client waits. A remote host
/// runs one command at a time, and each command has a deadline of its own, so a read of several commands can outlast
/// the client. The request stops waiting for a read at `deadline`. As `request`, the limit also covers every command
/// that the request's body sends to the host, such as a start or a signal.
struct HostReadLimit: Sendable {
  /// The limit of the request whose body runs on this thread. `SSHMachine` applies it to each command. Work that the
  /// body queues runs without it.
  @TaskLocal static var request: HostReadLimit?

  let seconds: Double
  /// Whether a poller of sbd made the request, and not a client.
  var isOwn = false
  /// The caller's wait and the gate both read the uptime clock, so a change of the wall clock moves neither.
  let deadline: DispatchTime
  private let work: any WorkScheduler

  init(seconds: Double, work: any WorkScheduler = DispatchScheduler()) {
    self.seconds = seconds
    self.work = work
    deadline = work.uptime() + seconds
  }

  /// `machine`, except that a call that starts after the deadline sends nothing. A read that no request waits for
  /// then ends after the call that it is in, so the host's shell is free for other commands sooner.
  func gate(_ machine: any Machine) -> any Machine {
    GatedMachine(base: machine) { [self] in
      try requireTime()
    }
  }

  /// Throws once the deadline passed.
  func requireTime() throws {
    if hasPassed { throw missed("the read") }
  }

  /// Runs `body` on its own thread and returns its result or throws its error. It throws an error that names `what`
  /// when `body` does not end by the deadline, and does not start `body` once the deadline passed.
  func run<T: Sendable>(_ what: String, _ body: @escaping @Sendable () throws -> T) throws -> T {
    let read = work.run(until: deadline) { [self] () -> Result<T, any Error>? in
      // The thread can begin after the deadline.
      if hasPassed { return nil }
      let value = Result { try body() }
      // A gated machine answers nil, false, or none after the deadline, so a late result can be cut short.
      return hasPassed ? nil : value
    }
    guard case .some(.some(let value)) = read else { throw missed(what) }
    return try value.get()
  }

  var hasPassed: Bool { work.uptime() > deadline }

  /// Runs `body`, which answers a poller's request, with the request's limit marked `isOwn`.
  static func asOwn<T>(_ body: () throws -> T) rethrows -> T {
    var limit = request
    limit?.isOwn = true
    return try $request.withValue(limit, operation: body)
  }

  /// Whether the limit of the request on this thread passed, so sbd refused its commands and the host may be free.
  static var requestPassed: Bool { request?.hasPassed == true }

  /// The seconds until the deadline, which are negative once it passed.
  var remaining: Double {
    (Double(deadline.uptimeNanoseconds) - Double(work.uptime().uptimeNanoseconds)) / 1e9
  }

  /// Throws once the deadline passed, for a command that the request would send to a host.
  func requireTimeToSend() throws {
    guard hasPassed else { return }
    throw HostCommandNotSent(
      description: "the request reached its limit of \(length), so sbd sent the host nothing more")
  }

  private func missed(_ what: String) -> APIError {
    APIError("\(what) did not finish within \(length)")
  }

  private var length: String { "\(Int(exactly: seconds).map(String.init) ?? "\(seconds)") s" }
}
