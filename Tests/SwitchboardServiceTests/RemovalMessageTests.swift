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

  enum Busy: String, CaseIterable, Sendable { case merging, starting }

  /// `rm` refuses such a session, so the message that a finished merge sends must not be refused with it.
  @Test(arguments: Busy.allCases, [false, true])
  func aRemovalThatRefusesABusySessionRefusesNoMessage(_ busy: Busy, whileIdle: Bool) throws {
    try withSession(.stopped) { service, home in
      service.queue.sync {
        switch busy {
        case .merging: _ = service.merging.insert("s1")
        case .starting: _ = service.starting.insert("s1")
        }
      }
      // `rm` clears this reason in the block that marks the session, so it shows that `rm` refused before that.
      service.queue.sync { service.entries["s1"]?.selfRemovalDropped = "a reason" }

      #expect(throws: APIError.self) {
        try service.remove(["session": "s1"], caller: .inProcess, whileIdle: whileIdle)
      }

      #expect(service.queue.sync { service.entries["s1"]?.selfRemovalDropped } == "a reason")
      service.queue.sync { _ = service.starting.remove("s1") }
      let refusal = try send(.kept, service)
      #expect(refusal == nil)
      #expect(pending(service) == ["note"])
    }
  }

  struct Answer: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let kind: String
    let args: [String: JSON]
    let sendsText: Bool
  }

  private static let answers = [
    Answer(testDescription: "allow", kind: "permission", args: ["behavior": "allow"], sendsText: false),
    Answer(testDescription: "deny", kind: "permission", args: ["behavior": "deny"], sendsText: false),
    Answer(
      testDescription: "deny with a message", kind: "permission", args: ["behavior": "deny", "message": "use rg"],
      sendsText: true),
    Answer(testDescription: "a question's answer", kind: "question", args: ["answers": ["Red"]], sendsText: true),
  ]

  /// The hook closed, so sbd types the answer into the terminal and sends its text as a message. The session has no
  /// pane, so an answer that passes the check fails as sbd looks for the dialog.
  @Test(arguments: answers)
  func anAnswerWhoseTextWouldBeRefusedTypesNothing(_ answer: Answer) throws {
    try withSession(.stopped) { service, _ in
      let json: JSON = [
        "id": 7, "session": "s1", "kind": .string(answer.kind), "tool": "Bash", "summary": "`ls`", "input": [:],
        "questions": [
          [
            "question": "Which?", "header": "Color", "multiSelect": false,
            "options": [["label": "Red"], ["label": "Blue"]],
          ]
        ],
        "since": 0, "deferred": false, "hookClosed": true,
      ]
      let card = try JSONCoding.convert(json, to: Card.self)
      let refusal: String? = try onLargeStack {
        service.queue.sync {
          service.entries["s1"]?.facts.cards = [card]
          service.forgetting.insert("s1")
          var args = answer.args
          args["card"] = 7
          args["session"] = "s1"
          do {
            _ = try service.answer(.object(args), origin: .mac, caller: .inProcess)
            return nil
          } catch { return "\(error)" }
        }
      }

      #expect(refusal != nil)
      #expect(refusal?.contains("is being deleted") == answer.sendsText, "\(String(describing: refusal))")
      let events = try service.queue.sync { try service.store.events(session: "s1", kinds: ["answered"]) }
      #expect(events.isEmpty)
      #expect(service.queue.sync { service.entries["s1"]?.facts.cards.count } == 1)
    }
  }
}
