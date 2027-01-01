import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let mini = SiteKey.host("mini")

/// A PermissionRequest hook of a claude on the host mini. The shim there appends it to the spool before it sends it.
private struct Hook {
  var session = "s1"
  var id = String(format: "%020llu-4242-abcd", UInt64(Date().timeIntervalSince1970 - 60) * 1_000_000_000)

  var call = touch

  private var payload: JSON {
    .object(call.merging(["hook_event_name": "PermissionRequest", "permission_mode": "default"]) { $1 })
  }

  var line: Data {
    let fields: JSON = ["v": 1, "id": .string(id), "session": .string(session), "payload": payload]
    return Data((fields.text + "\n").utf8)
  }

  /// A hook with the same id that waits for no answer.
  var notification: JSON {
    ["session": .string(session), "id": .string(id), "payload": ["hook_event_name": "Notification"]]
  }

  var args: JSON { ["session": .string(session), "id": .string(id), "payload": payload] }
}

/// A hook's request on the host's socket, which waits on a thread of its own.
private struct LiveHook {
  /// Whether the client's end is closed, as after the drop of the link.
  let closed: LockedFlag
  private let worker: Worker<Response>

  init(_ service: Service, _ hook: Hook, on connection: Int? = nil) {
    self.init(service, hook.args, on: connection)
  }

  /// With no `connection`, the request takes the path of one that arrives on the host's socket now.
  init(_ service: Service, _ args: JSON, on connection: Int? = nil) {
    let closed = LockedFlag()
    self.closed = closed
    worker = Worker {
      try onLargeStack {
        guard let connection else {
          return service.handle(Request(op: "hook", args: args), origin: .remote(mini)) { closed.value }
        }
        return try service.handleHostHook(args, from: mini, on: connection) { closed.value }
      }
    }
  }

  func response() throws -> Response { try worker.get(within: 20) }
}

/// A PermissionRequest hook that arrives on the host's socket when a reconcile records its spool line first.
@Suite struct SpooledCardTests {
  /// When the hook arrives.
  enum Arrival: String, CaseIterable, CustomTestStringConvertible {
    case beforeTheReconcile, afterItsLine, afterItsLineAndAFailedReconcile, afterItsLineAndARestart
  }

  /// Runs `body` with the sessions `s1` and `s2` on the connected host, whose spool holds the line of `hook`.
  private func withSpool(_ hook: Hook, _ body: (Service, _ recordSpool: () throws -> Void) throws -> Void) throws {
    try withReadyService(config: ["sessionNames": ["enabled": false]]) { _, service, facts in
      try write(hook.line, to: "\(facts.folder)/spool.jsonl")
      service.queue.sync {
        for id in ["s1", "s2"] { service.entries[id] = Service.Entry(session: remoteSession(id)) }
      }
      for id in ["s1", "s2"] { try service.store.save(remoteSession(id)) }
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

  /// Records that a reconcile failed just now, so no hook runs another one.
  private func failReconcile(_ service: Service) throws {
    let connection = try #require(service.sites.link(mini)?.status.connection)
    service.queue.sync { service.siteStates[mini, default: SiteState()].reconcileFailure = (connection, nowMs()) }
  }

  /// Drops what sbd holds only in memory and loads the sessions from the store, as a start of sbd does.
  private func restart(_ service: Service) throws {
    service.queue.sync {
      service.entries = [:]
      service.held = [:]
      service.hostEvents = [:]
      service.hostAsks = [:]
      service.spooledCards = [:]
    }
    try onLargeStack { try service.load() }
    service.queue.sync {}
  }

  /// Keeps every reconcile of the host from running until `gate` opens.
  private func blockReconciles(_ service: Service, on gate: Gate) throws {
    try #require(service.sites.queue(mini)).async { try? gate.pass() }
    try gate.waitForEntry()
  }

  /// Allows the card as the user, and returns where the answer went.
  private func allow(_ service: Service, _ card: Card, autoMode: Bool = false) throws -> String? {
    let args: JSON = [
      "session": "s1", "card": .number(Double(card.id)), "behavior": "allow", "by": "you",
      "autoMode": .bool(autoMode),
    ]
    return try onQueue(service) { try service.answer(args, origin: .mac, caller: .inProcess)["delivery"]?.string }
  }

  @Test(.timeLimit(.minutes(1)), arguments: Arrival.allCases)
  func theAnswerGoesToTheHookThatItsSpoolLineOvertook(_ arrival: Arrival) throws {
    let hook = Hook()
    try withSpool(hook) { service, recordSpool in
      if arrival != .beforeTheReconcile { try recordSpool() }
      if arrival == .afterItsLineAndAFailedReconcile { try failReconcile(service) }
      if arrival == .afterItsLineAndARestart { try restart(service) }
      // A hook whose card is open must not wait for the host's reconcile, so none can run here.
      let gate = Gate()
      defer { gate.open() }
      if arrival == .afterItsLine {
        try blockReconciles(service, on: gate)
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

  /// A restart marks the card's hook closed, which refuses auto mode. The hook that takes the card is open.
  @Test(.timeLimit(.minutes(1)))
  func aHookThatTakesItsCardAfterARestartCanApplyAutoMode() throws {
    let hook = Hook()
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      try restart(service)
      #expect(cards(service).map(\.hookClosed) == [true])

      let request = LiveHook(service, hook)
      try #require(waitUntil(seconds: 10) { cards(service).contains { isHeld(service, $0) } })
      let card = try #require(cards(service).first)
      #expect(!card.hookClosed)
      #expect(try allow(service, card, autoMode: true) == "hook")
      let decision = try request.response().result?["hookSpecificOutput"]?["decision"]
      #expect(decision?["updatedPermissions"]?.array?.isEmpty == false, "\(String(describing: decision))")
    }
  }

  /// A deferred question's answer goes to the session as a message, so its hook must not hold the card.
  @Test(.timeLimit(.minutes(1)))
  func aHookDoesNotTakeACardThatWasDeferredBeforeTheRestart() throws {
    let hook = Hook(call: ask(id: nil))
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      let card = try #require(cards(service).first)
      service.queue.sync { _ = service.record("s1", "deferred", ["card": .number(Double(card.id))]) }
      try restart(service)
      try #require(cards(service).map(\.deferred) == [true])
      try #require(cards(service).map(\.kind) == [.question])

      #expect(try LiveHook(service, hook).response().result == [:])
      #expect(!isHeld(service, card))
    }
  }

  /// An event from a build that stored no host id doesn't tell which hook its card waits for.
  @Test(.timeLimit(.minutes(1)))
  func aCardWhoseEventHasNoHostIdKeepsItsClosedHookAfterARestart() throws {
    let hook = Hook()
    try withSpool(hook) { service, _ in
      let id = try #require(HostEventID(hook.id))
      let payload = try #require(hook.args["payload"])
      let old = Event(session: "s1", t: nowMs(), kind: "PermissionRequest", data: payload)
      _ = try service.queue.sync { try service.store.append(old, hostEvent: id, host: mini.folder) }
      try restart(service)
      let card = try #require(cards(service).first)

      #expect(try LiveHook(service, hook).response().result == [:])
      #expect(!isHeld(service, card))
      #expect(cards(service).map(\.hookClosed) == [true])
    }
  }

  /// Drops the link in the state queue's first block after the one that opened the card, so before the next step of the
  /// reconcile. It gives up after 10 seconds.
  private func dropLink(
    _ link: HostLink, onceACardIsOpenOn service: Service, before deadline: Date = Date().addingTimeInterval(10)
  ) {
    service.queue.async {
      guard Date() < deadline else { return }
      guard service.entries["s1"]?.facts.cards.isEmpty != false else {
        DispatchQueue.global().async { link.disconnect() }
        _ = waitUntil(seconds: 10) { link.status.state != .connected }
        return
      }
      dropLink(link, onceACardIsOpenOn: service, before: deadline)
    }
  }

  /// The link drops once the line is recorded, so the reconcile that the hook waits for fails.
  @Test(.timeLimit(.minutes(1)))
  func aReconcileThatFailsBehindTheLineLeavesTheHookItsCard() throws {
    let hook = Hook()
    try withSpool(hook) { service, _ in
      let link = try #require(service.sites.link(mini))
      dropLink(link, onceACardIsOpenOn: service)
      let request = LiveHook(service, hook)

      _ = waitUntil(seconds: 10) { cards(service).contains { isHeld(service, $0) } }
      #expect(!isReconciled(service))
      let card = try #require(cards(service).first)
      try #require(isHeld(service, card), "sbd holds no request for the card")
      #expect(try allow(service, card) == "hook")
      #expect(try request.response().ok)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func aSecondHookWithTheIdDoesNotReplaceTheHeldRequest(afterAFailedReconcile: Bool) throws {
    let hook = Hook()
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      if afterAFailedReconcile { try failReconcile(service) }
      let first = LiveHook(service, hook)
      let card = try #require(cards(service).first)
      try #require(waitUntil(seconds: 10) { isHeld(service, card) })

      let gate = Gate()
      defer { gate.open() }
      try blockReconciles(service, on: gate)
      let second = try LiveHook(service, hook).response()
      gate.open()

      #expect(second.ok)
      #expect(second.result == [:])
      #expect(try allow(service, card) == "hook")
      #expect(try first.response().result != [:])
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func aHookWhoseCardClosedGetsAnEmptyAnswer(afterARestart: Bool) throws {
    let hook = Hook()
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      if afterARestart { try restart(service) }
      let card = try #require(cards(service).first)
      service.queue.sync { _ = service.record("s1", "dialog_closed", ["card": .number(Double(card.id))]) }

      try #require(cards(service).isEmpty)

      let answer = try LiveHook(service, hook).response()

      #expect(answer.result == [:])
      #expect(service.queue.sync { service.held.isEmpty && service.spooledCards.isEmpty })
    }
  }

  /// A request that carries the id of the card's hook and must not take its card.
  enum Impostor: String, CaseIterable, CustomTestStringConvertible {
    /// The host makes the ids, so another session's hook can carry the same one.
    case otherSession
    /// Its shim exits without reading an answer.
    case notification
    case noPayload

    fileprivate func args(_ hook: Hook) -> JSON {
      switch self {
      case .otherSession: Hook(session: "s2", id: hook.id).args
      case .notification: hook.notification
      case .noPayload: ["session": .string(hook.session), "id": .string(hook.id)]
      }
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: Impostor.allCases, [false, true])
  func onlyTheCardsOwnHookTakesIt(_ impostor: Impostor, afterARestart: Bool) throws {
    let hook = Hook()
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      if afterARestart { try restart(service) }
      let card = try #require(cards(service).first)

      let other = try LiveHook(service, impostor.args(hook)).response()
      #expect(other.ok == (impostor != .noPayload))
      if other.ok { #expect(other.result == [:]) }

      #expect(!isHeld(service, card))
      let request = LiveHook(service, hook)
      #expect(waitUntil(seconds: 10) { isHeld(service, card) })
      #expect(try allow(service, card) == "hook")
      #expect(try request.response().result != [:])
    }
  }

  /// The drop of the link closes the hook's request. The dialog still waits on the host, so the card must stay.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func aClosedHookClosesItsCardOnlyOnTheConnectionThatItArrivedOn(reconnected: Bool) throws {
    let hook = Hook()
    try withSpool(hook) { service, _ in
      let link = try #require(service.sites.link(mini))
      let arrived = link.status.connection
      if reconnected {
        link.disconnect()
        link.connect()
        try #require(
          waitUntil(seconds: 15) { link.status.state == .connected && link.status.connection != arrived },
          "\(link.status)")
      }

      let request = LiveHook(service, hook, on: reconnected ? arrived : nil)
      request.closed.set(true)
      _ = try request.response()

      #expect(isReconciled(service))
      #expect(cards(service).count == 1)
      let closed = try service.queue.sync { try service.store.events(session: "s1", kinds: ["card_closed"]) }
      #expect(closed.isEmpty == reconnected)
    }
  }
}
