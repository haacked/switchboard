import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// sbd takes no message for a session that a running `rm` is about to delete, because the message would go with the
/// session (#1156). These tests never move `Clock`, because it is global to the test process.
@Suite(.timeLimit(.minutes(1))) struct RemovalMessageTests {
  enum Target: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case stopped = "a stopped session"
    case paused = "a paused session marked done"
    case reclaimed = "a reclaimed session"
    case pendingPause = "a session that pauses when its turn ends"

    func apply(_ s: inout Session) {
      switch self {
      case .stopped: break
      case .paused:
        s.pause = pauseOf(by: .you, since: 1)
        s.done = true
      case .reclaimed:
        s.reclaim = Box(Reclaim(state: .reclaimed, at: 1, repository: "acme/widgets", paths: ["node_modules/"]))
      case .pendingPause: s.atTurnEnd = Box(.pause(pauseOf(by: .claude, since: 1), requested: 1))
      }
    }
  }

  enum Way: String, CaseIterable, Sendable { case send, resumeWithAMessage, sbdsOwn, kept }

  private func withSession(_ target: Target, _ body: (Service, Home) throws -> Void) throws {
    try withService(config: ["testClock": true]) { service, home in
      var s = session("s1", .work)
      s.cwd = "\(home.path)/work"
      s.started = true
      target.apply(&s)
      try FileManager.default.createDirectory(atPath: s.cwd, withIntermediateDirectories: true)
      try service.queue.sync { try service.addEntry(s) }
      try body(service, home)
    }
  }

  /// Sends "note" in the given way, and returns the refusal, or nil when sbd took the message.
  private func send(_ way: Way, _ service: Service) throws -> String? {
    try onLargeStack {
      service.queue.sync {
        do {
          switch way {
          case .send: _ = try service.sendRequest(["session": "s1", "text": "note"], by: .you)
          case .resumeWithAMessage:
            _ = try service.resumeRequest(["session": "s1", "message": "note"], origin: .mac, gone: nil)
          case .sbdsOwn: _ = try service.deliver("s1", "note", by: .sbd, trigger: .wait)
          case .kept: try service.deliverKept("s1", "note", trigger: .merge)
          }
          return nil
        } catch { return "\(error)" }
      }
    }
  }

  private func pending(_ service: Service) -> [String]? {
    service.queue.sync { service.entries["s1"]?.pending.map(\.text) }
  }

  /// Runs `rm` and calls `body` once `forgetting` holds the session. The removal doesn't forget the session until
  /// `body` returns.
  private func duringRemoval(
    _ service: Service, _ home: Home, whileIdle: Bool, _ body: () throws -> Void
  ) throws {
    let gate = "\(home.path)/hold-removal-forget"
    try Data().write(to: URL(fileURLWithPath: gate))
    let ended = DispatchSemaphore(value: 0)
    nonisolated(unsafe) let service = service
    LargeStackThread.start {
      _ = try? service.remove(["session": "s1"], caller: .inProcess, whileIdle: whileIdle)
      ended.signal()
    }
    defer {
      try? FileManager.default.removeItem(atPath: gate)
      ended.wait()
    }
    try #require(waitUntil(seconds: 10) { service.queue.sync { service.forgetting.contains("s1") } })
    try body()
  }

  private func expectRefusal(_ target: Target, _ way: Way, whileIdle: Bool) throws {
    try withSession(target) { service, home in
      try duringRemoval(service, home, whileIdle: whileIdle) {
        let refusal = try send(way, service)
        let sent = try service.queue.sync { try service.store.events(session: "s1", kinds: ["sent"]) }

        #expect(refusal?.contains("is being deleted") == true, "\(String(describing: refusal))")
        #expect(sent.isEmpty)
        #expect(pending(service) == [])
      }
      #expect(pending(service) == nil)
    }
  }

  @Test(arguments: Target.allCases, Way.allCases)
  func aSessionThatTheUserRemovesRefusesEachMessage(_ target: Target, _ way: Way) throws {
    try expectRefusal(target, way, whileIdle: false)
  }

  @Test(arguments: [Target.stopped, .paused, .reclaimed], Way.allCases)
  func aSessionThatAWaitsRemovalStoppedRefusesEachMessage(_ target: Target, _ way: Way) throws {
    try expectRefusal(target, way, whileIdle: true)
  }

  /// A session that starts makes the removal fail after its stop.
  @Test func aSessionWhoseRemovalFailedTakesMessagesAgain() throws {
    try withSession(.paused) { service, home in
      try duringRemoval(service, home, whileIdle: true) {
        service.queue.sync { _ = service.starting.insert("s1") }
      }
      service.queue.sync { _ = service.starting.remove("s1") }

      let refusal = try send(.send, service)

      #expect(refusal == nil)
      #expect(pending(service) == ["note"])
    }
  }

  /// `sb cleanup` puts the session in `removing` and keeps it.
  @Test func aSessionThatCleanupKeepsTakesMessages() throws {
    try withSession(.paused) { service, _ in
      service.queue.sync { _ = service.removing.insert("s1") }

      let refusal = try send(.send, service)

      #expect(refusal == nil)
      #expect(pending(service) == ["note"])
    }
  }
}
