import Foundation

/// What one session's event log builds: its facts and the messages that wait
/// for a turn to end. `Snapshots` saves it so that sbd replays only the
/// events after it.
public struct SessionReplay: Codable, Equatable, Sendable {
  public var facts = SessionFacts()
  /// Messages that sbd accepted and has not started to paste. sbd pastes
  /// them after a restart.
  public var pending: [WaitingMessage] = []
  /// Messages whose paste started without a `delivered` or a `requeued`
  /// after it. The paste may or may not have reached claude, so after a
  /// restart sbd never pastes them again on its own.
  public var uncertain: [WaitingMessage] = []
  /// The pasted messages that claude has not submitted.
  public var unconfirmedPastes = UnconfirmedPastes()
  /// The id of the last event applied, or 0 before any.
  public var lastEvent: Int64 = 0
  /// How many events were applied.
  public var events = 0

  public init() {}

  /// The replay of `events`, which are one session's whole log.
  public static func replaying(_ events: [Event], session: Session) -> SessionReplay {
    var replay = SessionReplay()
    for event in events { replay.apply(event, session: session) }
    return replay
  }

  /// Folds one event in, and evaluates the session under `session` at the
  /// event's time.
  public mutating func apply(_ event: Event, session: Session) {
    unconfirmedPastes.apply(event, with: &facts, now: event.t)
    Attention.track(session, &facts, now: event.t)
    let text = event.data["text"]?.string ?? ""
    switch event.kind {
    case "card_message":
      pending.append(WaitingMessage(text: text, card: event.id))
    case "withdrawn":
      // A log from an older sbd names no `card_message`.
      let card = event.data["cardMessage"]?.int.map(Int64.init)
      if let i = pending.lastIndex(where: { $0.text == text && (card == nil || $0.card == card) }) {
        pending.remove(at: i)
      }
    case "sent" where Delivery.awaitsDelivered(event):
      let sent = event.id > 0 ? event.id : nil
      // A `card_message` already queued the message of a `sent` that names one.
      if let card = event.data["cardMessage"]?.int.map(Int64.init) {
        if let i = pending.firstIndex(where: { $0.card == card }) { pending[i].sent = sent }
        break
      }
      let message = WaitingMessage(text: text, sent: sent)
      // A resume message goes ahead of the held messages, as `Service.unpause` puts it.
      if event.data["first"]?.bool == true { pending.insert(message, at: 0) } else { pending.append(message) }
    case "pasting":
      if let i = event.messageIndex(in: pending) {
        var message = pending.remove(at: i)
        // An older sbd put a launch's prompt back without its id, and its paste can still name it.
        message.sent = message.sent ?? event.namedSent
        message.pasting = event.id
        uncertain.append(message)
      }
    case "delivered":
      if let i = event.messageIndex(in: uncertain) {
        uncertain.remove(at: i)
      } else if let i = event.messageIndex(in: pending) {
        pending.remove(at: i)
      }
    case "delivery_unknown":
      if let i = event.messageIndex(in: uncertain) { uncertain.remove(at: i) }
    case "requeued":
      // A failed paste goes back to the front of the queue, where `Service.requeue` puts it.
      // A log from before `pasting` existed records `requeued` after a
      // direct paste whose `sent` added nothing to `pending`.
      if let i = event.messageIndex(in: uncertain) {
        pending.insert(uncertain.remove(at: i), at: 0)
      } else if event.messageIndex(in: pending) == nil {
        pending.append(WaitingMessage(text: text, sent: event.namedSent))
      }
    default:
      // `Service.requeueLaunchPrompt` puts the prompt at the front too.
      if let prompt = event.unreadPrompt {
        pending.insert(WaitingMessage(text: prompt, sent: event.namedSent), at: 0)
      }
    }
    events += 1
    if event.id > 0 { lastEvent = event.id }
  }

  /// A restart ended every held request, as `card_closed` does for one.
  /// Claude Code keeps each dialog open. A card that outlives its turn has
  /// no held request. A snapshot holds the state before this step.
  public mutating func restarted() {
    for i in facts.cards.indices.reversed() where !facts.cards[i].outlivesTurn {
      facts.closeHook(at: i)
    }
  }
}

extension Event {
  /// The launch's prompt that the event puts back in the queue, or nil for any other event. claude exited at a startup
  /// dialog, or refused the resume, before it read the prompt.
  var unreadPrompt: String? {
    switch kind {
    case "trust_closed", "account_closed", "servers_closed", "code_mode_refused":
      data["prompt"]?.string.flatMap { $0.isEmpty ? nil : $0 }
    default: nil
    }
  }
}

/// A session's replay at one event, with what must still hold for sbd to use it.
public struct SessionSnapshot: Codable, Equatable, Sendable {
  /// The sbd build that made it. Another build may apply events differently.
  var build: String
  /// The session that `Attention.track` evaluated. A full replay evaluates
  /// every event under the current session, so a snapshot made under another
  /// one holds different state timestamps.
  var session: Session
  public var replay: SessionReplay
}

public enum SnapshotOutcome: Equatable, Sendable {
  /// The snapshot was valid, and `tail` events came after it.
  case snapshot(tail: Int)
  /// Every event was applied, because of `reason`.
  case replay(String, events: Int)

  public var text: String {
    switch self {
    case .snapshot(let tail): return "snapshot + \(tail) events"
    case .replay(let reason, let events): return "replay of \(events) events (\(reason))"
    }
  }
}

public enum Snapshots {
  /// Brings the session's saved snapshot up to the end of its log, and saves
  /// the result when it changed.
  @discardableResult
  public static func refresh(_ store: Store, _ session: Session, build: String) throws
    -> (snapshot: SessionSnapshot, outcome: SnapshotOutcome)
  {
    let (snapshot, outcome) = try current(store, session, build: build)
    if case .snapshot(0) = outcome { return (snapshot, outcome) }
    try store.save(snapshot: JSONCoding.encode(snapshot), session: session.id)
    return (snapshot, outcome)
  }

  /// The session's saved snapshot at the end of its log. It applies only the events after a valid
  /// snapshot, and every event when there is none or it may be stale. It only reads the store.
  public static func current(_ store: Store, _ session: Session, build: String) throws
    -> (snapshot: SessionSnapshot, outcome: SnapshotOutcome)
  {
    var snapshot = SessionSnapshot(build: build, session: session, replay: SessionReplay())
    let outcome: SnapshotOutcome
    switch try usable(store, session, build: build) {
    case .success(let saved):
      snapshot = saved
      let tail = try store.events(since: saved.replay.lastEvent, session: session.id)
      for event in tail { snapshot.replay.apply(event, session: session) }
      outcome = .snapshot(tail: tail.count)
    case .failure(let why):
      let events = try store.events(session: session.id)
      snapshot.replay = .replaying(events, session: session)
      outcome = .replay(why.reason, events: events.count)
    }
    return (snapshot, outcome)
  }

  struct Unusable: Error {
    let reason: String
  }

  /// The saved snapshot, when it shows that it equals a full replay up to its
  /// last event.
  static func usable(_ store: Store, _ session: Session, build: String) throws -> Result<SessionSnapshot, Unusable> {
    guard let text = try store.snapshot(session: session.id) else { return .failure(Unusable(reason: "no snapshot")) }
    guard let saved = try? JSONCoding.decode(SessionSnapshot.self, from: text) else {
      return .failure(Unusable(reason: "snapshot does not decode"))
    }
    guard saved.build == build else {
      return .failure(Unusable(reason: "snapshot is from another build"))
    }
    guard saved.session == session else { return .failure(Unusable(reason: "session changed since the snapshot")) }
    guard try saved.replay.lastEvent == 0 || store.hasEvent(saved.replay.lastEvent, session: session.id) else {
      return .failure(Unusable(reason: "snapshot names an event the log lacks"))
    }
    return .success(saved)
  }
}
