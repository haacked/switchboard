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
  /// A clock that neither `sb clock` nor a change of the system's time moves, in ms.
  func uptimeMs() -> Int64
  /// Maps the items on concurrent threads and keeps their order.
  func mapAtOnce<T, U>(_ items: [T], _ transform: (T) -> U) -> [U]
}

struct DispatchScheduler: WorkScheduler {
  func async(on queue: DispatchQueue, _ work: @escaping @Sendable () -> Void) { queue.async(execute: work) }

  func async(on queue: DispatchQueue, after seconds: Double, _ work: @escaping @Sendable () -> Void) {
    queue.asyncAfter(deadline: .now() + seconds, execute: work)
  }

  func sleep(microseconds: UInt32) { usleep(microseconds) }

  func now() -> Date { Date() }

  func uptimeMs() -> Int64 { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) }

  func mapAtOnce<T, U>(_ items: [T], _ transform: (T) -> U) -> [U] { concurrentMap(items, transform) }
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
  /// Runs ssh for the links to the hosts.
  var ssh: any SSHRunner = SSHProcess()
}
