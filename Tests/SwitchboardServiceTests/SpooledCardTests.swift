import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let mini = SiteKey.host("mini")

/// A PermissionRequest hook of a claude on the host mini. The shim there appends it to the spool before it sends it.
private struct Hook {
  var session = "s1"
  var id = String(format: "%020llu-4242-abcd", UInt64(Date().timeIntervalSince1970 - 60) * 1_000_000_000)

  private var payload: JSON { .object(touch.merging(["hook_event_name": "PermissionRequest"]) { $1 }) }

  var line: Data {
    let fields: JSON = ["v": 1, "id": .string(id), "session": .string(session), "payload": payload]
    return Data((fields.text + "\n").utf8)
  }

  var args: JSON { ["session": .string(session), "id": .string(id), "payload": payload] }
}

/// A hook's request on the host's socket, which waits on a thread of its own.
private struct LiveHook {
  /// Whether the client's end is closed, as after the drop of the link.
  let closed: LockedFlag
  private let worker: Worker<Response>

  init(_ service: Service, _ hook: Hook) {
    let closed = LockedFlag()
    self.closed = closed
    worker = Worker { try onLargeStack { try service.handleHostHook(hook.args, from: mini) { closed.value } } }
  }

  func response() throws -> Response { try worker.get(within: 20) }
}

/// A PermissionRequest hook that arrives on the host's socket when a reconcile records its spool line first.
@Suite struct SpooledCardTests {
  /// When the hook arrives.
  enum Arrival: String, CaseIterable, CustomTestStringConvertible {
    case beforeTheReconcile, afterItsLine, afterItsLineAndAFailedReconcile
  }

  /// Runs `body` with the sessions `s1` and `s2` on the connected host, whose spool holds the line of `hook`.
  private func withSpool(_ hook: Hook, _ body: (Service, _ recordSpool: () throws -> Void) throws -> Void) throws {
    try withReadyService(config: ["sessionNames": ["enabled": false]]) { _, service, facts in
      try write(hook.line, to: "\(facts.folder)/spool.jsonl")
      service.queue.sync {
        for id in ["s1", "s2"] { service.entries[id] = Service.Entry(session: remoteSession(id)) }
      }
      let site = try #require(service.sites.site(mini))
      let reconciles = try #require(service.sites.queue(mini))
      try body(service) { try reconciles.sync { try service.reconcileSpool(mini, site, facts) } }
    }
  }

  private func cards(_ service: Service) -> [Card] {
    service.queue.sync { service.entries["s1"]?.facts.cards ?? [] }
  }

  private func isHeld(_ service: Service, _ card: Card) -> Bool {
    service.queue.sync { service.held[card.id] != nil }
  }

  private func isReconciled(_ service: Service) -> Bool {
    service.queue.sync { service.isReconciled(mini, on: service.sites.link(mini)?.status.connection) }
  }

  /// Allows the card as the user, and returns where the answer went.
  private func allow(_ service: Service, _ card: Card) throws -> String? {
    let args: JSON = [
      "session": "s1", "card": .number(Double(card.id)), "behavior": "allow", "by": "you",
    ]
    return try onQueue(service) { try service.answer(args, origin: .mac, caller: .inProcess)["delivery"]?.string }
  }

  @Test(.timeLimit(.minutes(1)), arguments: Arrival.allCases)
  func theAnswerGoesToTheHookThatItsSpoolLineOvertook(_ arrival: Arrival) throws {
    let hook = Hook()
    try withSpool(hook) { service, recordSpool in
      if arrival != .beforeTheReconcile { try recordSpool() }
      if arrival == .afterItsLineAndAFailedReconcile {
        let connection = try #require(service.sites.link(mini)?.status.connection)
        service.queue.sync { service.siteStates[mini]?.reconcileFailure = (connection, nowMs()) }
      }
      // A hook whose card is open must not wait for the host's reconcile, so none can run here.
      let gate = Gate()
      defer { gate.open() }
      if arrival == .afterItsLine {
        try #require(service.sites.queue(mini)).async { try? gate.pass() }
        try gate.waitForEntry()
      }

      let request = LiveHook(service, hook)
      _ = waitUntil(seconds: 10) { cards(service).contains { isHeld(service, $0) } }
      let card = try #require(cards(service).first)
      try #require(isHeld(service, card), "sbd holds no request for the card")

      #expect(try allow(service, card) == "hook")
      let answer = try request.response().result
      #expect(answer?["hookSpecificOutput"]?["decision"]?["behavior"] == "allow", "\(String(describing: answer))")
      #expect(cards(service).isEmpty)
      let recorded = try service.queue.sync { try service.store.events(session: "s1", kinds: ["PermissionRequest"]) }
      #expect(recorded.count == 1)
    }
  }

  /// The link drops once the line is recorded, so the reconcile that the hook waits for fails.
  @Test(.timeLimit(.minutes(1)))
  func aReconcileThatFailsBehindTheLineLeavesTheHookItsCard() throws {
    let hook = Hook()
    try withSpool(hook) { service, _ in
      let request = LiveHook(service, hook)
      _ = waitUntil(seconds: 10) { !cards(service).isEmpty }
      service.sites.link(mini)?.disconnect()

      _ = waitUntil(seconds: 10) { cards(service).contains { isHeld(service, $0) } }
      #expect(!isReconciled(service))
      let card = try #require(cards(service).first)
      try #require(isHeld(service, card), "sbd holds no request for the card")
      #expect(try allow(service, card) == "hook")
      #expect(try request.response().ok)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aSecondHookWithTheIdDoesNotReplaceTheHeldRequest() throws {
    let hook = Hook()
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      let first = LiveHook(service, hook)
      let card = try #require(cards(service).first)
      try #require(waitUntil(seconds: 10) { isHeld(service, card) })

      let second = try LiveHook(service, hook).response()

      #expect(second.ok)
      #expect(second.result == [:])
      #expect(try allow(service, card) == "hook")
      #expect(try first.response().result != [:])
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aHookWhoseCardClosedGetsAnEmptyAnswer() throws {
    let hook = Hook()
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      let card = try #require(cards(service).first)
      service.queue.sync { _ = service.record("s1", "dialog_closed", ["card": .number(Double(card.id))]) }

      try #require(cards(service).isEmpty)

      let answer = try LiveHook(service, hook).response()

      #expect(answer.result == [:])
      #expect(service.queue.sync { service.held.isEmpty && service.spooledCards.isEmpty })
    }
  }

  /// The host makes the ids, so another session's hook can carry the same one.
  @Test(.timeLimit(.minutes(1)))
  func aHookOfAnotherSessionDoesNotTakeTheCard() throws {
    let hook = Hook()
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      let card = try #require(cards(service).first)

      let other = try LiveHook(service, Hook(session: "s2", id: hook.id)).response()

      #expect(other.result == [:])
      #expect(!isHeld(service, card))
      let request = LiveHook(service, hook)
      #expect(waitUntil(seconds: 10) { isHeld(service, card) })
      #expect(try allow(service, card) == "hook")
      #expect(try request.response().result != [:])
    }
  }

  /// The drop of the link closes the hook's request. The dialog still waits on the host, so the card must stay.
  @Test(.timeLimit(.minutes(1)))
  func aHookWhoseLinkReconnectedDuringItsWaitLeavesTheCardOpen() throws {
    let hook = Hook()
    try withSpool(hook) { service, _ in
      let link = try #require(service.sites.link(mini))
      let reconciles = try #require(service.sites.queue(mini))
      let gate = Gate()
      reconciles.async { try? gate.pass() }
      try gate.waitForEntry()
      let arrived = link.status.connection
      let request = LiveHook(service, hook)
      // No state shows that the hook waits for the host's queue.
      Thread.sleep(forTimeInterval: 0.5)
      request.closed.set(true)
      link.disconnect()
      link.connect()
      let back = waitUntil(seconds: 15) { link.status.state == .connected && link.status.connection != arrived }
      gate.open()
      try #require(back, "\(link.status)")

      _ = try request.response()

      #expect(isReconciled(service))
      #expect(cards(service).count == 1)
      let closed = try service.queue.sync { try service.store.events(session: "s1", kinds: ["card_closed"]) }
      #expect(closed.isEmpty)
    }
  }
}
