import Foundation
import SwitchboardCore

/// The time that one request gives its reads of a session's files while its client waits. A remote host runs one
/// command at a time, and each command has a deadline of its own, so a read of several commands can outlast the
/// client. The request stops waiting at `deadline` and answers without the read.
struct HostReadLimit: Sendable {
  let seconds: Double
  let deadline: Date

  init(seconds: Double) {
    self.seconds = seconds
    deadline = Date().addingTimeInterval(seconds)
  }

  /// `machine`, except that each member sends nothing once the deadline passed. A read that no request waits for
  /// then ends at its next command, so the host's shell is free for other commands sooner.
  func gate(_ machine: any Machine) -> any Machine {
    GatedMachine(base: machine) { [deadline, seconds] in
      if Date() > deadline { throw APIError("the read passed its limit of \(Int(seconds)) s") }
    }
  }

  /// Runs `body` on its own thread, and returns its result, or nil when `body` does not return by the deadline.
  func run<T: Sendable>(_ body: @escaping @Sendable () -> T) -> T? { LargeStackThread.run(until: deadline, body) }

  /// The error text for `what` when `run` returned nil.
  func missed(_ what: String) -> String { "\(what) did not finish within \(Int(seconds)) s" }
}
