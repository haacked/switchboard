import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let workspace = "devbox-tester"
private let devbox: [String: JSON] = ["devbox": ["kind": "hogli", "workspace": .string(workspace)]]
private let mini: JSON = ["kind": "ssh", "destination": .string(LinkBench.destination)]

/// A `coder list` whose first call returns nothing until `open`.
private struct BlockedList {
  private let gate = Gate()
  private let started = LockedList()

  /// How many calls started.
  var calls: Int { started.values.count }

  func open() { gate.open() }

  func wait() throws {
    started.append("list")
    try gate.pass()
  }
}

/// The `hosts` request answers from the last read of `coder list` and never waits for the next one.
@Suite struct ServiceHostsRequestTests {
  enum LastRead: CaseIterable { case none, stale }

  /// Runs the body with a service whose `coder list` blocks until the body opens it or ends.
  private func withBlockedList(
    hosts: [String: JSON] = devbox,
    answer: @escaping @Sendable () throws -> [CoderWorkspace] = { try listing("stopped") },
    _ body: (Service, BlockedList) throws -> Void
  ) throws {
    let list = BlockedList()
    defer { list.open() }
    let tools: (Config) -> BoxTools = { _ in
      BoxTools(
        list: {
          try list.wait()
          return try answer()
        }, start: { _ in throw APIError("this test starts no box") })
    }
    try withHostService(hosts: hosts, boxTools: tools) { service, _ in try body(service, list) }
  }

  /// The rows of the `hosts` request by name, with sbd's clock at `now` when it is given. `onClockRead` runs each
  /// time the request reads that clock. It throws when the request has no answer after 10 s.
  private func hosts(
    _ service: Service, now: Int64? = nil, onClockRead: @escaping @Sendable () -> Void = {}
  ) throws -> [String: HostStatus] {
    nonisolated(unsafe) let service = service
    let answer = LargeStackThread.run(until: .now() + 10) { () -> Response in
      guard let now else { return service.handle(Request(op: "hosts")) }
      let clock: @Sendable () -> Int64 = {
        onClockRead()
        return now
      }
      return Clock.$source.withValue(clock) { service.handle(Request(op: "hosts")) }
    }
    let response = try #require(answer, "the hosts request waited for coder list")
    let result = try #require(response.result, "\(response.error ?? "no error")")
    let rows = try JSONCoding.convert(result, to: [HostStatus].self)
    return Dictionary(rows.map { ($0.name, $0) }) { first, _ in first }
  }

  private func devboxRow(_ service: Service, now: Int64? = nil) throws -> HostStatus {
    try #require(try hosts(service, now: now)["devbox"])
  }

  /// Gives the service a read of `coder list` that started `age` ms ago and took `took` ms, and returns when it
  /// started.
  @discardableResult
  private func keepRead(_ service: Service, age: Int64, took: Int64 = 0) throws -> Int64 {
    let at = nowMs() - age
    service.coderList.keep(CoderList.Read(at: at, workspaces: try listing("running"), ended: at + took))
    return at
  }

  private func waitForBox(_ service: Service, _ box: String) -> Bool {
    waitUntil(seconds: 15) { (try? devboxRow(service))?.box == box }
  }

  /// Whether more than `count` calls start. A background read starts on another queue, so this gives it half a second.
  private func startsMoreThan(_ count: Int, _ list: BlockedList) -> Bool {
    waitUntil(seconds: 0.5) { list.calls > count }
  }

  // MARK: No read

  @Test(.timeLimit(.minutes(1)))
  func withNoReadTheRowHasNoBoxAndOneReadStarts() throws {
    try withBlockedList { service, list in
      let row = try devboxRow(service)

      #expect(row.box == nil)
      #expect(row.boxReadAt == nil)
      #expect(row.error == nil)
      #expect(row.link == .disconnected)
      #expect(waitUntil(seconds: 10) { list.calls == 1 })
    }
  }

  // MARK: A stale read

  @Test(.timeLimit(.minutes(1)), arguments: LastRead.allCases)
  func theRowShowsTheNextReadOnceItEnds(last: LastRead) throws {
    try withBlockedList { service, list in
      if last == .stale { try keepRead(service, age: 31_000) }
      _ = try hosts(service)
      list.open()

      #expect(waitForBox(service, "stopped"))
      #expect(try devboxRow(service).boxReadAt == nil)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aStaleFailedReadAnswersWithItsErrorAndItsTime() throws {
    try withBlockedList { service, _ in
      let at = nowMs() - 31_000
      service.coderList.keep(CoderList.Read(at: at, error: "no such host", ended: at))

      let row = try devboxRow(service)

      #expect(row.box == "unread")
      #expect(row.error == "no such host")
      #expect(row.boxReadAt == at)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aFailedReadReplacesTheStaleBoxWithItsError() throws {
    try withBlockedList(answer: { throw APIError("no such host") }) { service, list in
      try keepRead(service, age: 31_000)
      let before = try devboxRow(service)
      list.open()

      #expect(before.error == nil)
      #expect(waitForBox(service, "unread"))
      let after = try devboxRow(service)
      #expect(after.error?.contains("no such host") == true, "\(after)")
      #expect(after.boxReadAt == nil)
    }
  }

  // MARK: Freshness

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      (29_999, 0, false), (30_000, 0, true), (29_999, 20_000, false), (30_000, 20_000, true),
    ] as [(Int64, Int64, Bool)])
  func aReadIsStaleFrom30SecondsAfterItStarted(age: Int64, took: Int64, stale: Bool) throws {
    try withBlockedList { service, list in
      let at = try keepRead(service, age: 0, took: took)

      let row = try devboxRow(service, now: at + age)

      #expect(row.box == "running")
      #expect(row.boxReadAt == (stale ? at : nil))
      if stale {
        #expect(waitUntil(seconds: 10) { list.calls == 1 })
      } else {
        #expect(!startsMoreThan(0, list))
      }
    }
  }

  // MARK: One read at a time

  /// A background read can end while a request runs. The test keeps the fresh read when the request reads the
  /// clock, which is after the request starts and before it answers.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func aRequestStartsNoReadWhenAFreshOneEndsWhileItRuns(ends: Bool) throws {
    try withBlockedList { service, list in
      let at = try keepRead(service, age: 31_000)
      let now = at + 31_000
      let fresh = CoderList.Read(at: now - 1_000, workspaces: try listing("stopped"), ended: now)
      let coderList = service.coderList

      let row = try #require(try hosts(service, now: now) { if ends { coderList.keep(fresh) } }["devbox"])

      if ends {
        #expect(row.box == "stopped")
        #expect(row.boxReadAt == nil)
        #expect(!startsMoreThan(0, list))
      } else {
        #expect(row.box == "running")
        #expect(row.boxReadAt == at)
        #expect(waitUntil(seconds: 10) { list.calls == 1 })
      }
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: LastRead.allCases)
  func aRequestDuringAReadStartsNoSecondRead(last: LastRead) throws {
    try withBlockedList { service, list in
      if last == .stale { try keepRead(service, age: 31_000) }
      let first = try devboxRow(service)
      try #require(waitUntil(seconds: 10) { list.calls == 1 })

      let second = try devboxRow(service)

      #expect(second == first)
      #expect(!startsMoreThan(1, list))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aStaleReadAfterAnEndedReadStartsAnother() throws {
    try withBlockedList { service, list in
      _ = try hosts(service)
      list.open()
      try #require(waitForBox(service, "stopped"))
      let later = nowMs() + 60_000

      // sbd keeps a read just before it lets the next one start, so one request can come between the two.
      #expect(
        waitUntil(seconds: 10) {
          _ = try? hosts(service, now: later)
          return list.calls > 1
        })
    }
  }

  // MARK: Other hosts

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      [:],
      ["mini": mini],
      ["boxes": ["kind": "hogli", "layout": "perSession"]],
      // An invalid host: a shared hogli host needs a workspace.
      ["typo": ["kind": "hogli"]],
    ] as [[String: JSON]])
  func withNoSharedHogliHostNoReadStarts(config: [String: JSON]) throws {
    try withBlockedList(hosts: config) { service, list in
      let rows = try hosts(service)

      #expect(Set(rows.keys) == Set(config.keys))
      #expect(rows.values.allSatisfy { $0.box == nil && $0.boxReadAt == nil }, "\(rows)")
      #expect(!startsMoreThan(0, list))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func onlyTheSharedHogliRowShowsTheTimeOfAStaleRead() throws {
    let config = devbox.merging(["mini": mini, "boxes": ["kind": "hogli", "layout": "perSession"]]) { $1 }
    try withBlockedList(hosts: config) { service, _ in
      let at = try keepRead(service, age: 31_000)

      let rows = try hosts(service)

      #expect(rows.mapValues(\.boxReadAt) == ["devbox": at, "mini": nil, "boxes": nil])
    }
  }
}
