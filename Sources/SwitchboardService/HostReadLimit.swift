import Foundation
import SwitchboardCore

/// The time that one request gives its reads of a host or of a session's files while its client waits. A remote host
/// runs one command at a time, and each command has a deadline of its own, so a read of several commands can outlast
/// the client. The request stops waiting at `deadline` and answers without the read.
struct HostReadLimit: Sendable {
  let seconds: Double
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

  private func missed(_ what: String) -> APIError {
    APIError("\(what) did not finish within \(Int(exactly: seconds).map(String.init) ?? "\(seconds)") s")
  }
}
