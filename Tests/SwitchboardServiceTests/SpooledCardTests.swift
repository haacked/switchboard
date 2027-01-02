import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let mini = SiteKey.host("mini")

/// A call whose dialog sbd can't find on the screen, so a restart removes its card.
private let fetch = tool("WebFetch", ["url": "https://example.com"])

/// The `touch` call with a suggestion, so that a card whose hook is open offers auto mode and always-allow.
private let touchWithSuggestion = touch.merging([
  "permission_suggestions": [
    [
      "type": "addRules", "rules": [["toolName": "Bash", "ruleContent": "touch:*"]], "behavior": "allow",
      "destination": "localSettings",
    ]
  ]
]) { $1 }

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

  init(_ service: Service, _ hook: Hook, on connection: Int? = nil, gone: Bool = false) {
    self.init(service, hook.args, on: connection, gone: gone)
  }

  /// With no `connection`, the request takes the path of one that arrives on the host's socket now.
  init(_ service: Service, _ args: JSON, on connection: Int? = nil, gone: Bool = false) {
    let closed = LockedFlag()
    closed.set(gone)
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
  private func withSpool(
    _ hook: Hook, snapshotEvery: Int = 500, _ body: (Service, _ recordSpool: () throws -> Void) throws -> Void
  ) throws {
    let config: [String: JSON] = [
      "sessionNames": ["enabled": false], "snapshotEvery": .number(Double(snapshotEvery)),
    ]
    try withReadyService(config: config) { _, service, facts in
      try spool(hook, for: service)
      service.queue.sync {
        for id in ["s1", "s2"] { service.entries[id] = Service.Entry(session: remoteSession(id)) }
      }
      for id in ["s1", "s2"] { try service.store.save(remoteSession(id)) }
      let site = try #require(service.sites.site(mini))
      let reconciles = try #require(service.sites.queue(mini))
      try body(service) { try reconciles.sync { try service.reconcileSpool(mini, site, facts) } }
    }
  }

  private func cards(_ service: Service, of session: String = "s1") -> [Card] {
    service.queue.sync { service.entries[session]?.facts.cards ?? [] }
  }

  /// Leaves the hook's line alone in the host's spool.
  private func spool(_ hook: Hook, for service: Service) throws {
    let folder = try #require(service.sites.site(mini)?.facts?.folder)
    try write(hook.line, to: "\(folder)/spool.jsonl")
  }

  /// Whether the session has no card and says to answer its prompt in the terminal.
  private func saysToAnswerInTheTerminal(_ service: Service) -> Bool {
    service.queue.sync {
      guard let facts = service.entries["s1"]?.facts else { return false }
      return facts.cards.isEmpty && facts.cardGone == .unreadable && facts.cardlessPromptReason != nil
    }
  }

  /// Waits until sbd holds a request for a card of `s1`, and returns the card.
  private func heldCard(_ service: Service) throws -> Card {
    _ = waitUntil(seconds: 10) { cards(service).contains { isHeld(service, $0) } }
    let held = cards(service).first { isHeld(service, $0) }
    return try #require(held, "sbd holds no request for a card")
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
      let card = try heldCard(service)

      #expect(try allow(service, card) == "hook")
      let answer = try request.response().result
      #expect(answer?["hookSpecificOutput"]?["decision"]?["behavior"] == "allow", "\(String(describing: answer))")
      #expect(cards(service).isEmpty)
      let recorded = try service.queue.sync { try service.store.events(session: "s1", kinds: ["PermissionRequest"]) }
      #expect(recorded.count == 1)
    }
  }

  /// The calls of a command, a question, and a tool whose dialog sbd can't find on the screen.
  @Test(.timeLimit(.minutes(1)), arguments: [touchWithSuggestion, ask(id: nil), fetch])
  func aCardWhoseHookHasNotArrivedOffersNoExtra(_ call: [String: JSON]) throws {
    try withSpool(Hook(call: call)) { service, recordSpool in
      try recordSpool()

      let card = try #require(cards(service).first)
      #expect(card.hookClosed)
      #expect(card.offeredExtras.isEmpty)
      #expect(!isHeld(service, card))
      #expect(try service.queue.sync { try service.store.events(session: "s1", kinds: ["card_closed"]) }.isEmpty)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aLateHookTakesItsCardAfterScreensWithoutADialogAndCanApplyAutoMode() throws {
    let hook = Hook(call: touchWithSuggestion)
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      let opened = try #require(cards(service).first)
      readBlankScreens(service, 3)
      #expect(cards(service).map(\.id) == [opened.id])

      try expectTheHookAppliesAutoMode(service, hook, offers: [.autoMode, .always])
    }
  }

  /// After a restart, sbd can't tell whether the hook of a card arrived before it.
  @Test(.timeLimit(.minutes(1)))
  func aCardFromBeforeARestartClosesAfterTwoScreensWithoutADialog() throws {
    try withSpool(Hook()) { service, recordSpool in
      try recordSpool()
      try restart(service)
      readBlankScreens(service, 1)
      #expect(cards(service).count == 1)
      readBlankScreens(service, 1)
      #expect(cards(service).isEmpty)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aCardWhoseLateHookLostItsLinkClosesAfterTwoScreensWithoutADialog() throws {
    let hook = Hook()
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      readBlankScreens(service, 3)
      let connection = try #require(service.sites.link(mini)?.status.connection)
      // A hook of another connection never counts as closed by Claude Code.
      _ = try LiveHook(service, hook, on: connection - 1, gone: true).response()
      #expect(cards(service).map(\.hookClosed) == [true])

      readBlankScreens(service, 1)
      #expect(cards(service).count == 1)
      readBlankScreens(service, 1)
      #expect(cards(service).isEmpty)
    }
  }

  /// Expects the hook to take its card and the card's allow to switch the session to auto mode.
  private func expectTheHookAppliesAutoMode(
    _ service: Service, _ hook: Hook, offers extras: [AllowExtra] = [.autoMode]
  ) throws {
    let request = LiveHook(service, hook)
    let card = try heldCard(service)
    #expect(!card.hookClosed)
    #expect(Set(card.offeredExtras) == Set(extras))
    #expect(try allow(service, card, autoMode: true) == "hook")
    let decision = try request.response().result?["hookSpecificOutput"]?["decision"]
    #expect(
      decision?["updatedPermissions"] == [["type": "setMode", "mode": "auto", "destination": "session"]],
      "\(String(describing: decision))")
  }

  /// Checks the cards of `s1` against screens that show no dialog.
  private func readBlankScreens(_ service: Service, _ count: Int) {
    service.queue.sync {
      for _ in 0..<count { service.closeGoneDialogs(of: "s1", screen: "") }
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

      try expectTheHookAppliesAutoMode(service, hook)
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

  /// What happens between the record of the hook's line and the first hook.
  enum BeforeTwoHooks: String, CaseIterable, CustomTestStringConvertible {
    case nothing, aFailedReconcile, aRestartThatRemovesTheCard
  }

  @Test(.timeLimit(.minutes(1)), arguments: BeforeTwoHooks.allCases)
  func aSecondHookWithTheIdDoesNotReplaceTheHeldRequest(after before: BeforeTwoHooks) throws {
    let hook = Hook(call: before == .aRestartThatRemovesTheCard ? fetch : touch)
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      if before == .aFailedReconcile { try failReconcile(service) }
      if before == .aRestartThatRemovesTheCard { try restart(service) }
      let first = LiveHook(service, hook)
      let card = try heldCard(service)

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
      case .otherSession: Hook(session: "s2", id: hook.id, call: hook.call).args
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

  @Test(.timeLimit(.minutes(1)), arguments: [1, 2], [500, 0])
  func aHookOpensTheCardThatARestartRemoved(restarts: Int, snapshotEvery: Int) throws {
    let hook = Hook(call: fetch)
    try withSpool(hook, snapshotEvery: snapshotEvery) { service, recordSpool in
      try recordSpool()
      let removed = try #require(cards(service).first)
      for _ in 0..<restarts {
        try restart(service)
        try #require(saysToAnswerInTheTerminal(service))
      }

      let request = LiveHook(service, hook)
      let card = try heldCard(service)
      #expect(cards(service).map(\.id) == [removed.id])
      #expect(!card.hookClosed)
      #expect(service.queue.sync { service.entries["s1"]?.facts.cardlessPromptReason } == nil)

      #expect(try allow(service, card) == "hook")
      let answer = try request.response().result
      #expect(answer?["hookSpecificOutput"]?["decision"]?["behavior"] == "allow", "\(String(describing: answer))")
      #expect(cards(service).isEmpty)
      let recorded = try service.queue.sync { try service.store.events(session: "s1", kinds: ["PermissionRequest"]) }
      #expect(recorded.count == 1)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aRemovedCardOpensAgainAheadOfANewerCard() throws {
    let hook = Hook(call: fetch)
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      let removed = try #require(cards(service).first)
      let kept = service.queue.sync { service.record("s1", "PermissionRequest", .object(touch)) }
      try restart(service)
      try #require(cards(service).map(\.id) == [kept.id])

      let request = LiveHook(service, hook)
      let card = try heldCard(service)
      #expect(card.id == removed.id)
      #expect(cards(service).map(\.id) == [removed.id, kept.id])

      #expect(try allow(service, card) == "hook")
      #expect(try request.response().result != [:])
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aRemovedCardStaysRemovedWhenOnlyItsLineArrivesAgain() throws {
    let hook = Hook(call: fetch)
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      try restart(service)
      try spool(hook, for: service)
      try recordSpool()

      #expect(saysToAnswerInTheTerminal(service))
    }
  }

  /// An event that closes the card of the WebFetch call.
  enum ClosingEvent: String, CaseIterable, CustomTestStringConvertible {
    case result = "PostToolUse"
    case stop = "Stop"
    case prompt = "UserPromptSubmit"

    fileprivate var data: JSON {
      switch self {
      case .result: .object(fetch)
      case .stop: [:]
      case .prompt: ["prompt": "Never mind"]
      }
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: ClosingEvent.allCases, [false, true])
  func aHookWhosePromptClosedOpensNoCard(_ closing: ClosingEvent, afterTheRestart: Bool) throws {
    let hook = Hook(call: fetch)
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      try #require(cards(service).count == 1)
      if afterTheRestart { try restart(service) }
      service.queue.sync { _ = service.record("s1", closing.rawValue, closing.data) }
      if !afterTheRestart { try restart(service) }

      #expect(try LiveHook(service, hook).response().result == [:])
      #expect(cards(service).isEmpty)
      #expect(service.queue.sync { service.held.isEmpty })
    }
  }

  /// What sbd records between the restart and the hook that leaves the hook's prompt open.
  enum OtherEvent: String, CaseIterable, CustomTestStringConvertible {
    case spooledCardOfAnotherSession, resultOfAnotherCall, rejectedEventOfAnotherSession
  }

  @Test(.timeLimit(.minutes(1)), arguments: OtherEvent.allCases)
  func anEventThatLeavesThePromptOpenLeavesTheHookItsRemovedCard(_ other: OtherEvent) throws {
    let hook = Hook(call: fetch)
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      try restart(service)
      switch other {
      case .spooledCardOfAnotherSession:
        let second = Hook(session: "s2", id: hook.id.replacingOccurrences(of: "abcd", with: "abce"))
        try spool(second, for: service)
        try recordSpool()
        try #require(cards(service, of: "s2").count == 1)
      case .resultOfAnotherCall:
        service.queue.sync { _ = service.record("s1", "PostToolUse", .object(touch)) }
      case .rejectedEventOfAnotherSession:
        rejectEvent("idle", of: "s2", in: service)
      }
      try #require(saysToAnswerInTheTerminal(service))

      let request = LiveHook(service, hook)
      #expect(try allow(service, heldCard(service)) == "hook")
      #expect(try request.response().result != [:])
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: Impostor.allCases)
  func onlyTheCardsOwnHookOpensARemovedCard(_ impostor: Impostor) throws {
    let hook = Hook(call: fetch)
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      try restart(service)

      let other = try LiveHook(service, impostor.args(hook)).response()
      #expect(other.ok == (impostor != .noPayload))
      if other.ok { #expect(other.result == [:]) }
      #expect(saysToAnswerInTheTerminal(service))
      #expect(cards(service, of: "s2").isEmpty)

      let request = LiveHook(service, hook)
      #expect(try allow(service, heldCard(service)) == "hook")
      #expect(try request.response().result != [:])
    }
  }

  /// A card that opened for the hook would leave a `card_closed` event when sbd saw that the hook is gone.
  @Test(.timeLimit(.minutes(1)))
  func aHookThatIsAlreadyGoneOpensNoRemovedCard() throws {
    let hook = Hook(call: fetch)
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      try restart(service)

      #expect(try LiveHook(service, hook, gone: true).response().result == [:])
      #expect(saysToAnswerInTheTerminal(service))
      #expect(service.queue.sync { service.held.isEmpty })
      let closed = try service.queue.sync { try service.store.events(session: "s1", kinds: ["card_closed"]) }
      #expect(closed.isEmpty)
    }
  }

  /// The shim sends one request for each event, so a later request with the id is not the card's hook.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func aHookThatArrivesGoneLeavesItsCardToNoLaterRequest(removedByTheRestart: Bool) throws {
    let hook = Hook(call: removedByTheRestart ? fetch : touch)
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      try restart(service)

      #expect(try LiveHook(service, hook, gone: true).response().result == [:])
      #expect(try LiveHook(service, hook).response().result == [:])

      #expect(cards(service).isEmpty == removedByTheRestart)
      #expect(service.queue.sync { service.held.isEmpty && service.spooledCards.isEmpty })
    }
  }

  /// The log's replay lacks an event that the store rejected, and the live session applied that event.
  @Test(.timeLimit(.minutes(1)), arguments: ["idle", "note"])
  func aHookOpensNoRemovedCardAfterTheStoreRejectedAnEventOfItsSession(_ kind: String) throws {
    let hook = Hook(call: fetch)
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      try restart(service)
      rejectEvent(kind, of: "s1", in: service)

      #expect(try LiveHook(service, hook).response().result == [:])
      #expect(cards(service).isEmpty)
      #expect(service.queue.sync { service.held.isEmpty })
    }
  }

  /// Records an event that the store refuses, so only the live session applies it.
  private func rejectEvent(_ kind: String, of session: String, in service: Service) {
    service.queue.sync {
      service.store.beforeWrite = { sql, _ in
        if sql.hasPrefix("INSERT INTO events") { throw APIError("the test refuses the event") }
      }
      _ = service.record(session, kind)
      service.store.beforeWrite = nil
    }
  }

  /// The check of the log only reads the store, so a store that can't save a snapshot costs the hook nothing.
  @Test(.timeLimit(.minutes(1)))
  func aHookOpensItsRemovedCardWhileTheStoreRefusesSnapshots() throws {
    let hook = Hook(call: fetch)
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      try restart(service)
      service.queue.sync {
        // The snapshot from the restart is one event behind the log, so a refresh would save it.
        _ = service.record("s1", "PostToolUse", .object(touch))
        service.store.beforeWrite = { sql, _ in
          if sql.contains("INTO snapshots") { throw APIError("the test refuses the snapshot") }
        }
      }

      let request = LiveHook(service, hook)
      #expect(try allow(service, heldCard(service)) == "hook")
      #expect(try request.response().result != [:])
    }
  }

  /// The read of the log takes time, and the link can drop during it. A hook whose prompt closed needs no check.
  @Test(.timeLimit(.minutes(1)))
  func sbdReadsTheLogBeforeItChecksThatTheHookIsOpen() throws {
    let hook = Hook(call: fetch)
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      try restart(service)
      service.queue.sync { _ = service.record("s1", "Stop") }
      let checked = LockedFlag()

      let response = try onLargeStack {
        service.handle(Request(op: "hook", args: hook.args), origin: .remote(mini)) {
          checked.set(true)
          return false
        }
      }

      #expect(response.result == [:])
      #expect(!checked.value)
    }
  }

  /// The session's open prompt is the newer call's, and its card stays removed.
  @Test(.timeLimit(.minutes(1)))
  func anAnsweredCardLeavesTheReasonOfAnotherRemovedCardsPrompt() throws {
    let hook = Hook(call: fetch)
    try withSpool(hook) { service, recordSpool in
      try recordSpool()
      let newer = Hook(
        id: hook.id.replacingOccurrences(of: "abcd", with: "abce"),
        call: tool("WebFetch", ["url": "https://example.org"]))
      try spool(newer, for: service)
      try recordSpool()
      try #require(cards(service).count == 2)
      try restart(service)
      try #require(saysToAnswerInTheTerminal(service))

      let request = LiveHook(service, hook)
      #expect(try allow(service, heldCard(service)) == "hook")
      #expect(try request.response().result != [:])

      #expect(saysToAnswerInTheTerminal(service))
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
      #expect(cards(service).map(\.hookClosed) == [true])
      let closed = try service.queue.sync { try service.store.events(session: "s1", kinds: ["card_closed"]) }
      #expect(closed.isEmpty == reconnected)
    }
  }
}
