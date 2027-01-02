import Dispatch
import Foundation
import os

@testable import SwitchboardCore
@testable import SwitchboardService

/// The clock and the queued work of one simulated run. The thread that makes it runs everything.
final class Simulation: @unchecked Sendable {
  /// `owner` is nil for work of the simulated machine, which goes on while sbd is down.
  private struct Job {
    var due: Int64
    var order: Int
    var queue: DispatchQueue
    var owner: SimSbd?
    var body: () -> Void
  }

  static let start: Int64 = 1_800_000_000_000
  private(set) var microseconds = start * 1000
  private var jobs: [Job] = []
  private var sent = 0
  private var busy: Set<ObjectIdentifier> = []
  /// The job that runs now, and when it was due in milliseconds. A job that runs inside another one's wait hides it.
  private(set) var running: (number: Int, due: Int64)?
  private let thread = pthread_self()
  private let errors = OSAllocatedUnfairLock<[String]>(initialState: [])
  /// Runs at each point where sbd waits outside its state queue.
  var atWait: (() -> Void)?

  var now: Int64 { microseconds / 1000 }

  /// When the store last took a write, or something last happened in the world.
  private(set) var lastActivity = start
  func noteActivity() { lastActivity = now }

  /// What went wrong in the simulation itself. A run with one says nothing about sbd.
  var harnessErrors: [String] { errors.withLock { $0 } }

  func fail(_ error: String) { errors.withLock { if !$0.contains(error) { $0.append(error) } } }

  /// Reports work that reached the simulated machine on a thread that the simulation doesn't control.
  func checkThread(_ what: @autoclosure () -> String) -> Bool {
    if pthread_equal(pthread_self(), thread) != 0 { return true }
    fail("\(what()) ran off the simulation's thread")
    return false
  }

  /// Runs `body` with this clock on a thread whose stack holds nested requests.
  static func onItsThread<T: Sendable>(_ body: @escaping @Sendable (Simulation) throws -> T) throws -> T {
    let result = OSAllocatedUnfairLock<Result<T, any Error>?>(initialState: nil)
    let done = DispatchSemaphore(value: 0)
    let thread = Thread {
      let sim = Simulation()
      let value = Result { try Clock.$source.withValue({ sim.now }) { try body(sim) } }
      result.withLock { $0 = value }
      done.signal()
    }
    thread.stackSize = 64 << 20
    thread.start()
    done.wait()
    return try result.withLock { $0! }.get()
  }

  /// Runs after each job and before the clock moves, so that it can note what happened at the time that the clock
  /// still shows.
  var afterEachStep: (() -> Void)?

  /// Every machine command and store write takes this long, so no two events share a time.
  func takeOneMillisecond() {
    afterEachStep?()
    microseconds += 1000
  }

  func send(on queue: DispatchQueue, after seconds: Double = 0, owner: SimSbd?, _ body: @escaping () -> Void) {
    send(on: queue, at: microseconds + Int64(max(0, seconds) * 1_000_000), owner: owner, body)
  }

  /// `due` is a time of this clock in microseconds, which a count of seconds can miss by one.
  func send(on queue: DispatchQueue, at due: Int64, owner: SimSbd?, _ body: @escaping () -> Void) {
    sent += 1
    jobs.append(Job(due: due, order: sent, queue: queue, owner: owner, body: body))
  }

  func drop(jobsOf owner: SimSbd) { jobs.removeAll { $0.owner === owner } }

  /// Runs the jobs that are due by `end` in the order of their times, and then moves the clock to `end`.
  func advance(to end: Int64) {
    while let i = nextJob(by: end) {
      let job = jobs.remove(at: i)
      afterEachStep?()
      microseconds = max(microseconds, job.due)
      run(job)
    }
    advanceClockOnly(to: end)
  }

  /// Moves the clock without running the jobs that become due, as while the only free thread is blocked.
  func advanceClockOnly(to end: Int64) {
    afterEachStep?()
    microseconds = max(microseconds, end)
  }

  /// Runs no job of the queue during `body`, as while the calling thread holds the queue or a lock that its jobs need.
  func holding(_ queue: DispatchQueue, _ body: () -> Void) {
    let new = busy.insert(ObjectIdentifier(queue)).inserted
    body()
    if new { busy.remove(ObjectIdentifier(queue)) }
  }

  func isBusy(_ queue: DispatchQueue) -> Bool { busy.contains(ObjectIdentifier(queue)) }

  func runDue() { while let i = nextJob(by: microseconds) { run(jobs.remove(at: i)) } }

  private func nextJob(by end: Int64) -> Int? {
    jobs.indices.filter { jobs[$0].due <= end && !busy.contains(ObjectIdentifier(jobs[$0].queue)) }
      .min { (jobs[$0].due, jobs[$0].order) < (jobs[$1].due, jobs[$1].order) }
  }

  /// Runs `body` as the job that began the work that `body` finishes, although another job runs now.
  func run(as job: (number: Int, due: Int64)?, _ body: () -> Void) {
    let outer = running
    running = job
    body()
    running = outer
  }

  private func run(_ job: Job) {
    let queue = ObjectIdentifier(job.queue)
    let serial = job.queue !== DispatchQueue.global()
    if serial { busy.insert(queue) }
    let outer = running
    running = (job.order, job.due / 1000)
    job.queue.sync(execute: job.body)
    running = outer
    if serial { busy.remove(queue) }
    afterEachStep?()
  }
}

/// One process of sbd: its scheduler, its view of the machine, and its store hook. Once it dies, its commands, its
/// queued work, and the writes of `Service.store` do nothing. The files that sbd writes itself, such as `claude.sh`, and the
/// token reader's own connection to the database get no faults and no such check.
final class SimSbd: WorkScheduler, Machine, @unchecked Sendable {
  struct Died: Error, CustomStringConvertible { var description: String { "sbd died" } }

  private static let onStateQueue = DispatchSpecificKey<Bool>()
  private static let onHostQueue = DispatchSpecificKey<Bool>()
  let world: LifecycleWorld
  private(set) var service: Service!
  private(set) var dead = false
  /// Whether other work may run while sbd waits. `load` runs before any other work.
  private var loaded = false
  private var sim: Simulation { world.sim }

  init(_ world: LifecycleWorld) throws {
    self.world = world
    service = try Service(
      home: world.home, sbPath: "/usr/bin/true",
      runtime: ServiceRuntime(
        work: self, machine: self,
        processes: { [world] in world.sim.checkThread("a process read") ? world.mac.processTable() : ProcessTable() },
        processExists: { [world] in world.sim.checkThread("a process check") && world.runs(pid: $0) },
        ssh: self))
    hostQueue?.setSpecific(key: Self.onHostQueue, value: true)
    service.queue.setSpecific(key: Self.onStateQueue, value: true)
    service.store.beforeWrite = { [unowned self] in try willWrite($0, $1) }
    do {
      try service.load()
    } catch {
      discard()
      throw error
    }
    guard !dead else {
      discard()
      throw Died()
    }
    loaded = true
  }

  /// Ends the process where it is. The calls that it is in return an error to nobody.
  func die() {
    dead = true
    sim.drop(jobsOf: self)
    // The end of sbd ends its ssh.
    world.link.end(of: self)
  }

  /// Breaks the reference cycle with the service, so that its SQLite connections close.
  func discard() {
    die()
    service = nil
  }

  // MARK: WorkScheduler

  func async(on queue: DispatchQueue, _ work: @escaping @Sendable () -> Void) { async(on: queue, after: 0, work) }

  func async(on queue: DispatchQueue, after seconds: Double, _ work: @escaping @Sendable () -> Void) {
    guard sim.checkThread("async"), !dead else { return }
    sim.send(on: queue, after: seconds, owner: self, work)
  }

  func sleep(microseconds: UInt32) {
    guard sim.checkThread("sleep") else { return }
    pass(Int64(microseconds))
  }

  /// Lets the time pass for the calling thread, and runs what other threads would do meanwhile. `inSetup` says that the
  /// caller holds the setup lock of the host's site, which the jobs of the host's queue need.
  func pass(_ microseconds: Int64, inSetup: Bool = false) {
    let end = sim.microseconds + microseconds
    if mayWait {
      let others = { [self] in
        sim.atWait?()
        if !dead { sim.advance(to: end) }
      }
      if let hostQueue, inSetup || DispatchQueue.getSpecific(key: Self.onHostQueue) == true {
        sim.holding(hostQueue, others)
      } else {
        others()
      }
    }
    sim.advanceClockOnly(to: end)
  }

  /// The queue that the host's reconcile runs on, or nil in a run without a host.
  private var hostQueue: DispatchQueue? { service?.sites.queue(LifecycleWorld.hostKey) }

  /// Whether a request that needs the host would wait for a thread that this one runs inside.
  var holdsHost: Bool { hostQueue.map(sim.isBusy) ?? false }

  func now() -> Date { Date(timeIntervalSince1970: Double(sim.microseconds) / 1_000_000) }

  func uptimeMs() -> Int64 { sim.now }

  func uptime() -> DispatchTime { DispatchTime(uptimeNanoseconds: UInt64(sim.microseconds) * 1000) }

  /// The caller waits until `body` returns, also past the deadline. The real caller goes on at the deadline while `body`
  /// still runs, which one thread can't do.
  func run<T: Sendable>(until deadline: DispatchTime, _ body: @escaping @Sendable () -> T) -> T? { body() }

  func mapAtOnce<T, U>(_ items: [T], _ transform: (T) -> U) -> [U] { items.map(transform) }

  /// Whether sbd holds no state queue, so another thread of the real sbd could run now.
  private var mayWait: Bool { loaded && !dead && !Self.isOnStateQueue }

  static var isOnStateQueue: Bool { DispatchQueue.getSpecific(key: onStateQueue) == true }

  /// What sbd holds of the session, or nil when it is dead. `Service.startClaude` sends tmux's start on the state
  /// queue and waits there for the answer, so nothing else changes the session meanwhile.
  func holds(_ session: String, onStateQueue: Bool) -> Service.Entry? {
    guard !dead, let service else { return nil }
    guard onStateQueue else {
      sim.fail("tmux started claude for \(session) off the state queue")
      return nil
    }
    return service.entries[session]
  }

  // MARK: The store

  private func willWrite(_ sql: String, _ args: [Any]) throws {
    guard sim.checkThread("a store write") else { return }
    // A dead sbd that kept its transaction open would lock the next one out of the database.
    if sql == "ROLLBACK" { return world.faults.noteTransaction(open: false) }
    if dead { throw Died() }
    if sql.hasPrefix("BEGIN") { return world.faults.noteTransaction(open: true) }
    if sql.hasPrefix("PRAGMA") { return }
    sim.takeOneMillisecond()
    sim.noteActivity()
    try world.faults.beforeWrite(sql, args, of: self)
  }

  // MARK: Machine

  private let files = LocalMachine()

  func run(
    _ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?
  ) throws -> CommandResult {
    guard sim.checkThread("the command \(args.prefix(6))") else { throw Died() }
    if dead { throw Died() }
    sim.takeOneMillisecond()
    world.noteSent(executable, args, to: world.mac)
    let name = LifecycleWorld.name([executable] + args)
    let isTmux = executable == world.mac.tmuxPath
    if let refused = try world.faults.beforeCommand(name, isTmux: isTmux, for: world.session(in: args), of: self) {
      return refused
    }
    let result = world.sent(by: self, onStateQueue: Self.isOnStateQueue) {
      world.run(executable, args, input: input, on: world.mac)
    }
    let showAnswer = world.takeSightings()
    world.faults.afterCommand(name, of: self)
    showAnswer { _ in !dead }
    pass(0)
    if dead { throw Died() }
    return result
  }

  private var reads: Bool { sim.checkThread("a file read") && !dead }

  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? {
    reads ? files.read(path, from: offset, count: count) : nil
  }
  func size(_ path: String) -> UInt64? { reads ? files.size(path) : nil }
  func exists(_ path: String) -> Bool { reads && files.exists(path) }
  func isFolder(_ path: String) -> Bool { reads && files.isFolder(path) }
  func modified(_ path: String) -> Date? { reads && files.exists(path) ? world.modified(path) : nil }
  func list(_ folder: String) -> [String] { reads ? files.list(folder).sorted() : [] }
  func find(_ name: String, inFoldersOf parent: String) -> String? {
    reads ? files.find(name, inFoldersOf: parent) : nil
  }
  func createFolder(_ path: String) throws {
    guard reads else { throw Died() }
    try files.createFolder(path)
  }
  func signal(_ pid: Int, _ signal: Int32) {
    guard reads else { return }
    world.signal(pid, signal, on: world.mac)
    world.takeSightings()({ _ in true })
  }
}
