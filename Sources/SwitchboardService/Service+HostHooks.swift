import Foundation
import SwitchboardCore

/// The id, the site, and the time of a hook event that a site's shim made.
struct HostEventStamp {
  var id: HostEventID
  var site: SiteKey
  /// The event's time on sbd's clock.
  var t: Int64
  /// The time of the id's clock on sbd's clock when `t` is later, because the session already had a later event.
  var raisedFrom: Int64?
  /// When claude ran the hook, on sbd's clock.
  var ranAt: Int64 { raisedFrom ?? t }
}

extension Event {
  /// Holds the host's id of a prompt, and of a hook event whose hook waits for an answer.
  static let hostEventKey = "host_event"
}

/// The hook events of one session on a host that wait for their turn in id order.
struct HostEventBuffer {
  var order: HostEventOrder
  var payloads: [HostEventID: JSON] = [:]

  init(windowMs: Int64) { order = HostEventOrder(windowMs: windowMs) }

  mutating func add(_ id: HostEventID, _ payload: JSON, at now: Int64) {
    order.add(id, at: now)
    if payloads[id] == nil { payloads[id] = payload }
  }

  /// Releases the lowest held event, as `HostEventOrder.releaseLowest` does, with its payload.
  mutating func releaseLowest(dueAt now: Int64? = nil) -> (HostEventID, JSON)? {
    order.releaseLowest(dueAt: now).flatMap { id in payloads.removeValue(forKey: id).map { (id, $0) } }
  }

  /// Releases every held event, lowest id first, and drops every payload.
  mutating func flush() -> [(HostEventID, JSON)] {
    let due = order.flush().compactMap { id in payloads[id].map { (id, $0) } }
    payloads = [:]
    return due
  }

  /// Releases the events that `HostEventOrder.due` releases, lowest id first, with their payloads.
  mutating func due(now: Int64) -> [(HostEventID, JSON)] {
    order.due(now: now).compactMap { id in payloads.removeValue(forKey: id).map { (id, $0) } }
  }
}

/// A hook that waits for an answer and arrived while sbd recorded its site's spool. Its event waits in the session's
/// buffer, and its request waits off the state queue until the event is applied or the recording ends.
final class HostAsk {
  /// The host makes the event ids, so two sessions can have the same one.
  struct Key: Hashable {
    var session: String
    var event: HostEventID
  }

  typealias Taken = (answer: JSON, opened: (card: Int64, request: HeldRequest)?)

  let session: String
  let site: SiteKey
  let hookGone: () -> Bool
  /// Only sbd's state queue sets it.
  private var taken: Result<Taken, Error>?
  private let applied = DispatchSemaphore(value: 0)

  init(session: String, site: SiteKey, hookGone: @escaping () -> Bool) {
    self.session = session
    self.site = site
    self.hookGone = hookGone
  }

  /// Sets the result once. A later call changes nothing.
  func finish(_ result: Result<Taken, Error>) {
    guard taken == nil else { return }
    taken = result
    applied.signal()
  }

  /// Waits for the result: what the hook answers and the request that sbd holds for it, or the error of the event.
  func wait() throws -> Taken {
    applied.wait()
    return try taken!.get()
  }
}

/// A card that sbd keeps for its host's hook. An event from the host's spool opened it, or it opened before a restart
/// of sbd.
struct SpooledCard {
  enum State {
    /// The card opened since sbd started, so its hook can still be on its way.
    case awaitsHook
    /// The card was open before the restart of sbd and still is. Its hook may have arrived before the restart.
    case keptByRestart
    /// The restart of sbd removed the card, because sbd can't find its dialog on the screen.
    case removedByRestart
  }

  var id: Int64
  var state: State
}

/// The hooks that arrive on a remote host's socket. Everything here runs for a request whose origin is that
/// host, so each step checks the session against the host again and takes nothing about it from the request.
extension Service {
  /// The session that a request from site `key` names. It throws unless sbd holds a session with exactly that
  /// id and the session's site key is `key`. A name, an id prefix, a local session, and a session of another
  /// site all throw. It runs on the state queue.
  func hostSession(_ args: JSON, on key: SiteKey) throws -> Session {
    guard let id = args["session"]?.string, let session = entries[id]?.session, session.id == id,
      session.siteKey == key
    else { throw APIError("that session is not on \(key.host)") }
    return session
  }

  /// Takes a hook from the socket of `host`. While the link is connected and the reconcile has not finished on
  /// that connection, the hook waits for the reconcile. An event whose id sbd holds or recorded is answered
  /// and skipped. When the event came from the spool and its card is still open, `holdForSpooledCard` holds the hook's
  /// request for that card. It also does so for a card that the restart of sbd removed, if its prompt is still open.
  /// A hook that waits for an answer is applied at once, after the session's waiting events with lower ids,
  /// and holds its request when it opened a card. While sbd records the host's spool, such a hook waits in the
  /// session's buffer instead, and the recorder applies it in the order of its id. Any other hook waits
  /// `hostEventWindowMs` for events with lower ids and is answered at once.
  /// `connection` is the link's connection when the hook arrived. The link can drop and connect again while the hook
  /// waits. Without it, a hook that closes never counts as closed by Claude Code.
  func handleHostHook(
    _ args: JSON, from key: SiteKey, on connection: Int? = nil, hookGone: @escaping @Sendable () -> Bool
  ) throws -> Response {
    let host = key.host
    // The forward is up from the end of setup, before the reconcile has read the spool. A hook that arrives
    // then would be applied ahead of the earlier events that wait in the spool. So the reconcile runs first.
    // When it fails, the hook is refused, and its event stays in the spool for the next reconcile. A reconcile
    // that failed on this connection is not run again for each hook. The tick runs the next one.
    // A hook whose event is recorded doesn't wait.
    let (waits, failed) = try queue.sync { () -> (Bool, Bool) in
      _ = try hostSession(args, on: key)
      let status = sites.link(key)?.status
      let recorded = try args["id"]?.string.flatMap(HostEventID.init).map(store.hasHostEvent) ?? false
      return (
        !recorded && status?.state == .connected && siteStates[key]?.reconciledOn != status?.connection,
        reconcileFailedLately(key, now: nowMs())
      )
    }
    // The reconcile can fail after it recorded the hook's line, so its error is thrown only for an event that is not
    // recorded.
    let unread = waits ? reconcileForHook(key, failedLately: failed) : nil
    var ask: HostAsk?
    let taken: HostAsk.Taken = try queue.sync {
      let session = try hostSession(args, on: key)
      guard let payload = args["payload"], payload.object != nil else { throw APIError("a hook needs a payload") }
      guard HostHook.kind(payload) != nil else { throw Service.notAClaudeHook(host) }
      guard let id = args["id"]?.string.flatMap(HostEventID.init) else {
        throw APIError("a hook from \(host) needs an event id")
      }
      var buffer = hostEvents[session.id] ?? HostEventBuffer(windowMs: hostEventWindowMs)
      if try store.hasHostEvent(id) {
        return ([:], HostHook.waits(payload) ? try holdForSpooledCard(id, of: session.id, hookGone: hookGone) : nil)
      }
      if let unread { throw unread }
      if buffer.order.holds(id) { return ([:], nil) }
      if buffer.order.isLate(id) {
        logLine("host \(host): the hook event \(id) of \(session.id) is late. sbd applied a later one first")
      }
      // The order window is real time, which `sb clock` does not move.
      buffer.add(id, payload, at: work.uptimeMs())
      // The link dropped after the spool's read, or a new connection's reconcile began after the check above.
      if HostHook.waits(payload), siteStates[key]?.recordsSpool == true {
        hostEvents[session.id] = buffer
        let new = HostAsk(session: session.id, site: key, hookGone: hookGone)
        // A session that sbd removed and holds again has a new buffer, but its earlier hook can still wait.
        hostAsks.updateValue(new, forKey: HostAsk.Key(session: session.id, event: id))?.finish(.success(([:], nil)))
        ask = new
        return ([:], nil)
      }
      guard HostHook.waits(payload) else {
        hostEvents[session.id] = buffer
        work.async(on: queue, after: Double(buffer.order.windowMs + 1) / 1000) { [self] in
          releaseHostEvents(session.id)
        }
        return ([:], nil)
      }
      let due = buffer.flush()
      hostEvents[session.id] = buffer
      var asked: (event: Event, answer: JSON)?
      for (each, payload) in due {
        if each == id {
          asked = try applyHostEvent(session.id, each, payload)
        } else {
          applyWaitingHostEvent(session.id, each, payload)
        }
      }
      guard let asked else { return ([:], nil) }
      return (asked.answer, hold(asked.event, hookGone: hookGone))
    }
    let hook = try ask?.wait() ?? taken
    return .success(
      awaitAnswer(hook.opened, else: hook.answer) { [self] in hookClosedByClaude(key, since: connection) })
  }

  /// Reconciles the host for a hook that waits. It returns why sbd has not read the host, or nil when the reconcile
  /// finished. It runs no reconcile when one failed lately. It runs off the state queue.
  private func reconcileForHook(_ key: SiteKey, failedLately: Bool) -> Error? {
    guard !failedLately, let reconciles = sites.queue(key) else {
      return HostUnread(
        hostName: key.host, why: sites.site(key)?.reconcileError ?? "sbd has not read it since it connected")
    }
    do { try reconciles.sync { try reconcile(key) } } catch { return error }
    return nil
  }

  /// Holds a live hook's request when sbd recorded its event from the spool and the event's card is still open. A card
  /// that the restart of sbd removed opens again first. The first hook with the id takes the event's entry, so a second
  /// hook with the id gets no card and can't replace the first. It runs on the state queue.
  private func holdForSpooledCard(
    _ id: HostEventID, of session: String, hookGone: @escaping () -> Bool
  ) throws -> (card: Int64, request: HeldRequest)? {
    guard let card = spooledCards.removeValue(forKey: HostAsk.Key(session: session, event: id)) else { return nil }
    if card.state == .removedByRestart { try reopen(card.id, of: session, unless: hookGone) }
    return hold(card.id, of: session, hookGone: hookGone)
  }

  /// Opens a card that the restart of sbd removed, unless the session's log shows that an event closed it since, or the
  /// hook is gone. The log doesn't hold the removal, so its replay still has the card open. The read of the log takes
  /// time, so the check of the hook comes after it.
  private func reopen(_ card: Int64, of id: String, unless hookGone: () -> Bool) throws {
    guard let session = entries[id]?.session,
      let logged = try replayedLog(session).facts.cards.first(where: { $0.id == card }),
      !hookGone()
    else { return }
    entries[id]?.facts.reopen(logged)
  }

  /// Keeps the session's cards for their hooks again after a restart of sbd, by the ids that the store holds. `logged`
  /// holds the cards from before the restart removed any. A hook that arrived before the restart lost its connection and
  /// never comes back, so its card stays kept until it closes. One that the restart removed stays kept until the session
  /// is removed or the store rejects an event of the session. An event from a build that stored no id keeps no card.
  func keepSpooledCardsAfterRestart(of session: Session, logged: [Card]) throws {
    guard session.siteKey != nil else { return }
    for card in logged where !card.outlivesTurn {
      guard let id = try store.event(id: card.id)?.data[Event.hostEventKey]?.string.flatMap(HostEventID.init) else {
        continue
      }
      spooledCards[HostAsk.Key(session: session.id, event: id)] = SpooledCard(
        id: card.id, state: isOpen(card.id, of: session.id) ? .keptByRestart : .removedByRestart)
    }
  }

  /// Keeps the card that an event from the spool opened, for the event's hook, which has not arrived yet and may never
  /// arrive. Until `hold` gives the card that hook, sbd can't apply an extra, so this marks the card's hook closed. It
  /// also drops the kept cards that closed. It runs on the state queue.
  private func keepSpooledCard(_ event: Event, _ id: HostEventID) {
    guard let i = entries[event.session]?.facts.cards.firstIndex(where: { $0.id == event.id }) else { return }
    entries[event.session]?.facts.cards[i].hookClosed = true
    spooledCards = spooledCards.filter {
      $0.value.state == .removedByRestart || isOpen($0.value.id, of: $0.key.session)
    }
    spooledCards[HostAsk.Key(session: event.session, event: id)] = SpooledCard(id: event.id, state: .awaitsHook)
  }

  /// The session's cards whose hook can still be on its way from the host. It runs on the state queue.
  func cardsAwaitingHooks(of session: String) -> Set<Int64> {
    Set(spooledCards.filter { $0.key.session == session && $0.value.state == .awaitsHook }.map(\.value.id))
  }

  /// Applies the session's waiting events that are due, lowest id first. It releases nothing while sbd records the
  /// spool of the session's site, because the recorder releases them. It runs on the state queue.
  func releaseHostEvents(_ session: String) {
    guard var buffer = hostEvents[session], !recordsSpool(of: session) else { return }
    let due = buffer.due(now: work.uptimeMs())
    hostEvents[session] = buffer
    for (id, payload) in due { applyWaitingHostEvent(session, id, payload) }
  }

  /// Applies an event that left the session's buffer. A failure is logged. The event stays in the host's spool.
  func applyWaitingHostEvent(_ session: String, _ id: HostEventID, _ payload: JSON) {
    logFailure("can't record the hook event \(id) of \(session)") { try applyReleasedHostEvent(session, id, payload) }
  }

  /// Applies an event that left the session's buffer. When a hook waits for the event's answer, the hook gets the
  /// answer and the request that `hold` holds for it, or the error that this throws. When a hook that
  /// waits for an answer has not arrived yet, sbd keeps the event's card for it. It runs on the state queue.
  func applyReleasedHostEvent(_ session: String, _ id: HostEventID, _ payload: JSON) throws {
    guard let ask = hostAsks.removeValue(forKey: HostAsk.Key(session: session, event: id)) else {
      if let asked = try applyHostEvent(session, id, payload), HostHook.waits(payload) {
        keepSpooledCard(asked.event, id)
      }
      return
    }
    let result = Result<HostAsk.Taken, Error> {
      guard let asked = try applyHostEvent(session, id, payload) else { return ([:], nil) }
      return (asked.answer, hold(asked.event, hookGone: ask.hookGone))
    }
    ask.finish(result)
    _ = try result.get()
  }

  private static func notAClaudeHook(_ host: String) -> APIError {
    APIError("a hook from \(host) needs the name of a claude hook in hook_event_name")
  }

  /// Records the event through `hook`, with its id and its time. The time is the id's clock on sbd's clock,
  /// no lower than the session's last event and no higher than now. The event keeps the time that a later last event
  /// replaced. The result is nil when the id is already
  /// recorded or sbd no longer holds the session on a host. It throws, and records nothing, when the payload's
  /// kind is not one of `SessionFacts.hookKinds`. It runs on the state queue.
  func applyHostEvent(_ session: String, _ id: HostEventID, _ payload: JSON) throws -> (
    event: Event, answer: JSON
  )? {
    guard let key = entries[session]?.session.siteKey else { return nil }
    guard HostHook.kind(payload) != nil else { throw Service.notAClaudeHook(key.host) }
    let offset = sites.site(key)?.clockOffsetMs ?? 0
    let last = try store.lastEventTime(session: session) ?? 0
    let ranAt = id.ms &+ offset
    let t = min(max(ranAt, last), nowMs())
    return try hook(
      ["session": .string(session), "payload": payload],
      stamp: HostEventStamp(id: id, site: key, t: t, raisedFrom: ranAt < t ? ranAt : nil))
  }

  /// Whether a host's main hook other than a SessionStart belongs to an earlier turn than that of the newest main prompt
  /// in the log. The ids of both events carry the host's own clock, so this compares those. sbd measures that clock again
  /// on each connection, so the times that it gives the two events can be in the wrong order. A `prompt_id` that differs
  /// from the prompt's shows nothing alone, because a hook can name a prompt that never reached sbd. One that is equal
  /// shows that the hook is not late, also when someone set the host's clock back. A SessionStart always applies, because
  /// sbd reads from it which conversation claude has open.
  ///
  /// A new prompt never has an equal `prompt_id`, so a prompt is late only with two more signs. sbd records the spool when
  /// it applies the prompt, because claude waits for a prompt's hook and the prompts on the socket arrive in order. The
  /// prompt is also the older one by sbd's clock, which takes the host's offset from the new connection. It runs on the
  /// state queue.
  func isOfOlderTurn(_ id: String, _ kind: String, _ payload: JSON, stamp: HostEventStamp) throws -> Bool {
    let isPrompt = kind == "UserPromptSubmit"
    guard kind != "SessionStart", payload["agent_id"]?.string == nil, !isPrompt || recordsSpool(of: id),
      let prompt = try newestMainPrompt(id),
      let asked = prompt.data[Event.hostEventKey]?.string.flatMap(HostEventID.init), stamp.id < asked
    else { return false }
    if isPrompt, stamp.ranAt >= prompt.ranAt { return false }
    let turn = payload["prompt_id"]?.string
    return turn == nil || turn != prompt.data["prompt_id"]?.string
  }

  /// Whether the host wrote the tail's reply at or after the time that the newest main prompt ran. False means that it
  /// can't be the reply to that prompt: the transcript still ends with that text when no later turn wrote any. Both
  /// times come from the host's own clock. It is nil when sbd can't tell, as for a reply without a time. A prompt of
  /// another conversation says nothing about this transcript, as after a `/resume` in the pane. A failed read of the log
  /// counts as false, so the prompt stays unanswered. It runs on the state queue.
  func replyFollowsNewestPrompt(_ tail: TranscriptTail, of id: String) -> Bool? {
    guard let session = entries[id]?.session, session.host != nil, let written = tail.lastReplyAt else { return nil }
    do {
      guard let prompt = try newestMainPrompt(id),
        prompt.data["session_id"]?.string == session.claudeSessionId,
        let asked = prompt.data[Event.hostEventKey]?.string.flatMap(HostEventID.init)
      else { return nil }
      return written >= asked.ms
    } catch {
      return false
    }
  }

  /// Whether a held request from `host` that closed with no reply was closed by Claude Code. It is true only
  /// when the host answers a command on the connection that the request arrived on. A request that closed
  /// because the link dropped gets false: its card stays with its hook marked closed, and its answer is typed into the
  /// pane later. It runs off the state queue.
  private func hookClosedByClaude(_ key: SiteKey, since connection: Int?) -> Bool {
    guard let site = sites.site(key), let connection else { return false }
    let answered = try? site.confirmed("the check of a closed hook") { machine in
      let r = try machine.run("/bin/sh", ["-c", "exit 0"], env: nil, input: nil, timeout: RemoteSite.commandSeconds)
      return r.status == 0 && site.facts?.epoch == connection
    }
    return answered == true
  }

  /// Removes the recorded ids of each host's events that are too old to arrive again, at most once an hour. It
  /// keeps every id of a host whose spool no reconcile of this sbd has read, and every id at or above the
  /// host's spool floor: the lowest id whose line the last read left in the spool or that sbd recorded after the
  /// read began.
  func pruneHostEvents(now: Int64) {
    guard hostEventsPruned == 0 || now - hostEventsPruned >= 3_600_000 else { return }
    hostEventsPruned = now
    let clock = UInt64(max(0, work.now().timeIntervalSince1970) * 1_000_000_000)
    // A recorded id may be forgotten only when a read of the host's spool showed that its line is gone. sbd
    // knows what the spool holds only for a host whose spool a reconcile of this sbd read.
    for (key, floor) in siteStates.compactMapValues(\.spoolFloor) {
      logFailure("host \(key.folder)") { try store.pruneHostEvents(host: key.folder, nowNs: clock, keeping: floor) }
    }
  }
}
