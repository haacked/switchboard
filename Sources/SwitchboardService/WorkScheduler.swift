import Foundation
import SwitchboardCore

/// Queues the work that moves a session's messages, and waits for it. sbd uses `DispatchScheduler`. Only tests use
/// another one.
protocol WorkScheduler: Sendable {
  func async(on queue: DispatchQueue, _ work: @escaping @Sendable () -> Void)
  func async(on queue: DispatchQueue, after seconds: Double, _ work: @escaping @Sendable () -> Void)
  func sleep(microseconds: UInt32)
  /// The time that ends a wait. `sb clock` does not move it.
  func now() -> Date
}

struct DispatchScheduler: WorkScheduler {
  func async(on queue: DispatchQueue, _ work: @escaping @Sendable () -> Void) { queue.async(execute: work) }

  func async(on queue: DispatchQueue, after seconds: Double, _ work: @escaping @Sendable () -> Void) {
    queue.asyncAfter(deadline: .now() + seconds, execute: work)
  }

  func sleep(microseconds: UInt32) { usleep(microseconds) }

  func now() -> Date { Date() }
}

/// What `Service` runs on. Only tests change a field.
struct ServiceRuntime: Sendable {
  var work: any WorkScheduler = DispatchScheduler()
  /// Runs this Mac's programs and reads its files.
  var machine: any Machine = LocalMachine()
  /// Reads this Mac's processes for its site.
  var processes: @Sendable () -> ProcessTable = { ProcessTable.readLocal() }
  /// Whether a process of this Mac runs.
  var processExists: @Sendable (Int) -> Bool = { Processes.exists($0) }
}
