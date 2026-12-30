import Dispatch
import Foundation
import Testing
import os

@testable import SwitchboardCore
@testable import SwitchboardService

/// The defaults of the seams that the lifecycle tests use, and the seams themselves.
@Suite(.timeLimit(.minutes(1))) struct SeamTests {
  private struct Refused: Error {}

  @Test func theDefaultSchedulerRunsWorkOnItsQueueInTheOrderSent() {
    let queue = DispatchQueue(label: "seam.order")
    let order = OSAllocatedUnfairLock<[Int]>(initialState: [])
    let work: any WorkScheduler = DispatchScheduler()
    queue.suspend()
    for i in 0..<20 {
      if i.isMultiple(of: 2) {
        work.async(on: queue) {
          dispatchPrecondition(condition: .onQueue(queue))
          order.withLock { $0.append(i) }
        }
      } else {
        queue.async { order.withLock { $0.append(i) } }
      }
    }
    queue.resume()
    queue.sync {}
    #expect(order.withLock { $0 } == Array(0..<20))
  }

  @Test func theDefaultSchedulerWaitsForTheDelayAndKeepsTheQueue() {
    let queue = DispatchQueue(label: "seam.delay")
    let ran = DispatchSemaphore(value: 0)
    let after = OSAllocatedUnfairLock<DispatchTime?>(initialState: nil)
    let sent = DispatchTime.now()
    DispatchScheduler().async(on: queue, after: 0.2) {
      dispatchPrecondition(condition: .onQueue(queue))
      after.withLock { $0 = .now() }
      ran.signal()
    }
    ran.wait()
    #expect(after.withLock { $0 }! >= sent + 0.2)
  }

  @Test func theDefaultSchedulerSleepsAndTellsTheRealTime() {
    let work = DispatchScheduler()
    let before = Date()
    work.sleep(microseconds: 20_000)
    #expect(work.now().timeIntervalSince(before) >= 0.02)
    let uptime = Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
    #expect((uptime...(uptime + 5000)).contains(work.uptimeMs()))
    #expect(work.mapAtOnce(Array(0..<50)) { $0 * 2 } == (0..<50).map { $0 * 2 })
    #expect(abs(work.now().timeIntervalSinceNow) < 5)
    #expect(work.uptime() <= .now())
  }

  @Test func theDefaultSchedulerRunsALimitedReadOnItsOwnThreadUntilTheDeadline() {
    let work = DispatchScheduler()
    let caller = UInt(bitPattern: pthread_self().hashValue)
    let ran = work.run(until: work.uptime() + 30) { UInt(bitPattern: pthread_self().hashValue) }
    #expect(ran != nil && ran != caller)
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    #expect(work.run(until: work.uptime() + 0.05) { release.wait() } == nil)
  }

  @Test func theDefaultRuntimeReadsThisMac() {
    let runtime = ServiceRuntime()
    let own = Int(getpid())
    #expect(runtime.machine is LocalMachine)
    #expect(runtime.work is DispatchScheduler)
    #expect(runtime.ssh is SSHProcess)
    #expect(runtime.processes().row(own) != nil)
    #expect(runtime.processExists(own))
    #expect(!runtime.processExists(0))
  }

  @Test func theClockOverrideFollowsSyncAndNoOtherThread() {
    let queue = DispatchQueue(label: "seam.clock")
    let other = OSAllocatedUnfairLock<Int64>(initialState: 0)
    Clock.$source.withValue({ 42 }) {
      #expect(Clock.now() == 42)
      #expect(queue.sync { Clock.now() } == 42)
      #expect(queue.sync { DispatchQueue.global().sync { nowMs() } } == 42)
      let done = DispatchSemaphore(value: 0)
      Thread.detachNewThread {
        other.withLock { $0 = Clock.now() }
        done.signal()
      }
      done.wait()
      queue.async { other.withLock { $0 = min($0, Clock.now()) } }
    }
    queue.sync {}
    #expect(other.withLock { $0 } > 1_000_000_000_000)
    #expect(Clock.now() > 1_000_000_000_000)
  }

  // MARK: Refused writes

  private func kinds(_ store: Store) throws -> [String] { try store.events(session: "s1").map(\.kind) }

  @Test func theHookRefusesTheSecondWriteAndKeepsTheOthers() throws {
    try withStore { store in
      var writes = 0
      store.beforeWrite = { sql, args in
        #expect(sql.hasPrefix("INSERT INTO events"))
        #expect(args.count == 4)
        writes += 1
        if writes == 2 { throw Refused() }
      }
      _ = try store.append(event("first", 1))
      #expect(throws: Refused.self) { try store.append(event("second", 1)) }
      _ = try store.append(event("third", 1))
      #expect(try kinds(store) == ["first", "third"])
    }
  }

  @Test(arguments: ["INSERT", "COMMIT"]) func aRefusalInATransactionRollsBackAllOfIt(_ refused: String) throws {
    try withStore { store in
      var statements: [String] = []
      var inserts = 0
      store.beforeWrite = { sql, _ in
        statements.append(String(sql.prefix(8)))
        if sql.hasPrefix("INSERT") { inserts += 1 }
        if sql.hasPrefix(refused), inserts == 2 { throw Refused() }
      }
      #expect(throws: Refused.self) {
        try store.transaction {
          _ = try store.append(event("first", 1))
          _ = try store.append(event("second", 1))
        }
      }
      #expect(statements.first == "BEGIN IM")
      #expect(statements.last == "ROLLBACK")
      store.beforeWrite = nil
      #expect(try kinds(store) == [])
      _ = try store.append(event("after", 1))
      #expect(try kinds(store) == ["after"])
    }
  }
}
