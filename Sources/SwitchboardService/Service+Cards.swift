import Foundation
import SwitchboardCore

/// A PermissionRequest hook that sbd holds open until its card gets an
/// answer. Its `sb hook` process waits on sbd's socket the whole time.
final class HeldRequest {
  let session: String
  /// Reports whether Claude Code closed the request, which ends the hook.
  let hookGone: () -> Bool
  /// What the hook prints. Only sbd's state queue sets it.
  private(set) var reply: JSON?
  private let answered = DispatchSemaphore(value: 0)

  init(session: String, hookGone: @escaping () -> Bool) {
    self.session = session
    self.hookGone = hookGone
  }

  /// Sets the reply once. A later call changes nothing.
  func resolve(_ reply: JSON) {
    guard self.reply == nil else { return }
    self.reply = reply
    answered.signal()
  }

  /// Waits until the request has a reply or Claude Code closed it.
  func wait() {
    while answered.wait(timeout: .now() + 0.25) == .timedOut, !hookGone() {}
  }
}

extension Service {
  /// Records a hook event. When the event opened a card, it holds the hook
  /// off the state queue until the card gets an answer. When the hook goes
  /// away first, it records `card_closed`. No or Escape in the terminal ends
  /// the hook. Any other hook gets what `hook` answers.
  func handleHook(_ args: JSON, caller: Caller, hookGone: @escaping () -> Bool) throws -> Response {
    // A claude can exit, and kill its hook, while the request waits for the state queue. sbd reads the hook's
    // parents first, so that it still sees which claude sent the hook.
    let ancestry = caller.pid.map(ProcessTable.ancestors)
    let (answer, opened): (JSON, (card: Int64, request: HeldRequest)?) = try queue.sync {
      guard let (event, answer) = try hook(args, ancestry: ancestry) else { return ([:], nil) }
      return (answer, hold(event, hookGone: hookGone))
    }
    return .success(awaitAnswer(opened, else: answer) { true })
  }

  /// Holds the hook of an event that opened a card. It returns nil for any other event. It runs on the state
  /// queue.
  func hold(_ event: Event, hookGone: @escaping () -> Bool) -> (card: Int64, request: HeldRequest)? {
    hold(event.id, of: event.session, hookGone: hookGone)
  }

  /// Holds a hook for the session's card. It returns nil when the card is not open. It runs on the state queue.
  func hold(_ card: Int64, of session: String, hookGone: @escaping () -> Bool) -> (card: Int64, request: HeldRequest)? {
    guard let i = entries[session]?.facts.cards.firstIndex(where: { $0.id == card }) else { return nil }
    // A restart of sbd and `keepSpooledCard` mark a card's hook closed, and a host's hook can arrive after either.
    entries[session]?.facts.cards[i].hookClosed = false
    let request = HeldRequest(session: session, hookGone: hookGone)
    held[card] = request
    return (card, request)
  }

  /// Whether the session's facts hold the card. It runs on the state queue.
  func isOpen(_ card: Int64, of session: String) -> Bool {
    entries[session]?.facts.cards.contains { $0.id == card } == true
  }

  /// What the hook prints: `answer` for a hook that sbd does not hold, else the held request's reply. A held
  /// request that closes with no reply is dropped. `closedByClaude` then says, off the state queue, whether
  /// Claude Code closed it, and only then does this record `card_closed`. This also covers a card that left while
  /// its hook was already gone, because `releaseCards` replies only to a request whose hook is still open.
  /// Otherwise the prompt may still be open on the host, so the card stays, with its hook marked closed. The log needs
  /// no event for that, because a restart of sbd closes every hook.
  func awaitAnswer(
    _ opened: (card: Int64, request: HeldRequest)?, else answer: JSON, closedByClaude: () -> Bool
  ) -> JSON {
    guard let (card, request) = opened else { return answer }
    request.wait()
    if let reply = queue.sync(execute: { request.reply }) { return reply }
    let closed = closedByClaude()
    return queue.sync {
      if let reply = request.reply { return reply }
      if held[card] === request {
        held[card] = nil
        if !closed, let i = entries[request.session]?.facts.cards.firstIndex(where: { $0.id == card }) {
          entries[request.session]?.facts.cards[i].hookClosed = true
        }
      }
      if closed, entries[request.session] != nil {
        record(request.session, "card_closed", ["card": .number(Double(card))])
      }
      return [:]
    }
  }

  /// Drops the session's held requests whose card is gone or deferred. A
  /// request whose hook is still open gets an empty body, which Claude Code
  /// reads as no decision. A request whose hook is already gone gets no
  /// reply, so `awaitAnswer` still checks the close and records `card_closed`.
  func releaseCards(_ id: String) {
    guard !held.isEmpty else { return }
    let open = Set(entries[id]?.facts.cards.filter { !$0.deferred }.map(\.id) ?? [])
    for (card, request) in held where request.session == id && !open.contains(card) {
      if !request.hookGone() { request.resolve([:]) }
      held[card] = nil
    }
  }

  /// The card that `args` names: its `card` id, or the session's only card.
  func chosenCard(_ args: JSON) throws -> Card {
    let id = try lookup(args)
    return try Card.choose(args["card"]?.int, from: entries[id]?.facts.cards ?? [], session: id)
  }

  /// Answers a card: allow, deny with an optional message, or `answers`, one
  /// per question. A held card answers through its hook. A deferred question
  /// answers with a message to the session. A card whose hook closed answers
  /// by typing into the terminal. An allow with an extra's argument, such as
  /// `autoMode` or `always`, also applies that extra, which only a held card's
  /// hook can do. An allow takes at most one extra. Only the user answers a card, as `isUser` decides, because each
  /// answer decides for the user. `caller` sent the request. The phone page may answer only a question card. A
  /// `script` card also reads the caller, because sbd's own code never allows a script.
  func answer(_ args: JSON, origin: RequestOrigin, caller: Caller) throws -> JSON {
    try requireUser(args, "only you can answer a card, from the Switchboard app")
    let card = try chosenCard(args)
    if caller.isWeb, card.kind != .question {
      throw APIError("card \(card.id) can't be answered from the phone page. Answer it on your Mac")
    }
    // An answer to a prompt goes to the session. A project message goes to its targets, and `deliver` checks each.
    if card.kind == .permission || card.kind == .question {
      try requireReachable(card.session, because: "the user answered its card")
    } else if let refusal = removalRefusal(card.session) {
      throw refusal
    }
    let extras = AllowExtra.allCases.filter { args[$0.argument]?.bool == true }
    if extras.count > 1 { throw APIError("card \(card.id): pick one of \(englishList(extras.map(\.argument)))") }
    let extra = extras.first
    if let extra {
      guard args["answers"] == nil, args["behavior"]?.string == "allow" else {
        throw APIError("card \(card.id): \(extra.argument) goes only with a behavior of allow")
      }
      let session = entries[card.session]?.session
      if let session, !supports(extra.feature, session) {
        throw refused(agentRefusal(session, "which has no \(extra.withoutPhrase)"), extra)
      }
      if let refusal = card.refusal(extra, sessionName: session?.name) { throw refused(refusal, extra) }
    }
    switch card.kind {
    case .send: return try answerGroupMessage(card, args)
    case .trust:
      return try answerStartupDialog(
        card, args, refusal: "asks to trust a folder. Trust it with allow, or exit with deny and no message"
      ) {
        try typeTrust($0, card)
      }
    case .account:
      return try answerStartupDialog(
        card, args,
        refusal:
          "asks which account continues the session. Copy and continue with allow, or exit with deny and no message"
      ) { try typeAccount($0, card) }
    case .projectServers:
      return try answerStartupDialog(
        card, args,
        refusal: "asks about new MCP servers. Enable them with allow, or reject them with deny and no message"
      ) { try typeServers($0, card) }
    case .mcp: return try answerMCPRequest(card, args)
    case .script: return try answerScriptProposal(card, args, origin: origin, caller: caller)
    case .localStart:
      // `perform` passes it to `answerLocalStart`, because the start takes the state queue itself and this runs on it.
      throw APIError("card \(card.id) asks to start a session on this Mac, which can't be answered this way")
    case .permission, .question: return try answerPrompt(card, args, extra: extra)
    }
  }

  private func answerScriptProposal(_ card: Card, _ args: JSON, origin: RequestOrigin, caller: Caller) throws -> JSON {
    // The session's turn already ended, so a deny message has no one to read it.
    guard args["answers"] == nil, let behavior = args["behavior"]?.string, behavior == "allow" || behavior == "deny"
    else { throw APIError("card \(card.id) proposes a script schedule. Allow it or deny it") }
    return try decideScriptProposal(card, allow: behavior == "allow", args: args, origin: origin, caller: caller)
  }

  private func answerMCPRequest(_ card: Card, _ args: JSON) throws -> JSON {
    guard let request = card.mcpRequest else { throw APIError("card \(card.id) has no MCP server request") }
    // The conversation's turn already ended, so a deny message has no one to read it.
    guard args["answers"] == nil, let behavior = args["behavior"]?.string, behavior == "allow" || behavior == "deny"
    else { throw APIError("card \(card.id) asks to add an MCP server. Allow it or deny it") }
    return try decideMCPRequest(card, request, allow: behavior == "allow")
  }

  private func answerGroupMessage(_ card: Card, _ args: JSON) throws -> JSON {
    guard let message = card.send else { throw APIError("card \(card.id) has no project message") }
    switch args["behavior"]?.string {
    case "allow": return try decideGroupMessage(card, message, send: true)
    case "deny": return try decideGroupMessage(card, message, send: false)
    default: throw APIError("card \(card.id) is a project message. Send it with allow, or cancel it with deny")
    }
  }

  /// Answers a startup dialog's card in the terminal. `type` picks the dialog's item for allow (true) or for deny.
  /// When deny exits claude, the launch's prompt goes back to the queue.
  private func answerStartupDialog(
    _ card: Card, _ args: JSON, refusal: String, _ type: (Bool) throws -> Void
  ) throws -> JSON {
    let message = args["message"]?.string ?? ""
    guard args["answers"] == nil, message.isEmpty, let behavior = args["behavior"]?.string,
      behavior == "allow" || behavior == "deny"
    else { throw APIError("card \(card.id) \(refusal)") }
    let allow = behavior == "allow"
    try type(allow)
    let result = recordAnswer(card, ["card": .number(Double(card.id)), "behavior": .string(behavior)], "terminal")
    if !allow, card.kind.denyExits { closeStartupDialog(card) }
    return result
  }

  /// Records the `answered` event and returns the answer's result.
  private func recordAnswer(_ card: Card, _ data: [String: JSON], _ delivery: String) -> JSON {
    record(card.session, "answered", .object(data))
    return ["card": .number(Double(card.id)), "session": .string(card.session), "delivery": .string(delivery)]
  }

  private func answerPrompt(_ card: Card, _ args: JSON, extra: AllowExtra?) throws -> JSON {
    let id = card.session
    var data: [String: JSON] = ["card": .number(Double(card.id)), "behavior": "allow"]
    func answered(_ delivery: String) -> JSON { recordAnswer(card, data, delivery) }
    // What the hook prints, and what sbd types when Claude Code no longer
    // waits on the hook.
    let reply: (decision: Decision, typed: TypedAnswer)
    if let given = args["answers"]?.array {
      guard card.kind == .question else { throw APIError("card \(card.id) is a permission prompt. Allow or deny it") }
      let answers = try card.match(given.map { $0.string ?? "" })
      data["answers"] = .array(answers.map(JSON.string))
      if card.deferred {
        return answered(try deliver(id, card.answerMessage(answers), by: .sbd, trigger: .card).delivery.rawValue)
      }
      reply = (card.decision(answers: answers), .escape(then: card.answerMessage(answers)))
    } else {
      let message = args["message"]?.string.flatMap { $0.isEmpty ? nil : $0 }
      switch args["behavior"]?.string {
      case "allow" where card.kind == .permission:
        let allow = card.allow(extra, autoMode: entries[id]?.session.autoMode == true)
        if let mode = allow.mode { data["permission_mode"] = .string(mode) }
        if extra == .always { data["always"] = true }
        reply = (allow.decision, .yes)
      case "allow":
        throw APIError("card \(card.id) is a question. Answer it")
      case "deny":
        data["behavior"] = "deny"
        data["message"] = message.map(JSON.string)
        reply = (.deny(message: message), .escape(then: message))
      default:
        throw APIError("answer needs answers, or a behavior of allow or deny")
      }
    }
    // The hook's thread notices a closed request only every 0.25 s, so this
    // checks again first.
    if let request = held[card.id], !request.hookGone() {
      if case .deny(message: nil) = reply.decision, !adapter(of: id).features.contains(.denyInterrupts) {
        data["continues"] = true
      }
      request.resolve(hookOutput(reply.decision, for: id))
      if extra == .autoMode {
        logFailure("can't save auto mode of \(id)") { try update(id, keepUnsaved: true) { $0.autoMode = true } }
      }
      return answered("hook")
    }
    // The hook can close after the check above.
    if let extra { throw refused(card.hookClosedRefusal(extra), extra) }
    guard !card.deferred else {
      throw APIError("card \(card.id) was deferred, so answer its questions or send \(mention(id)) a message")
    }
    switch reply.typed {
    case .yes:
      try type(.yes, card)
      return answered("terminal")
    case .escape(let message):
      data["interrupted"] = true
      guard let message else {
        try type(.escape(then: nil), card)
        return answered("terminal")
      }
      let stored = try escape(card, storing: message)
      let result = answered("terminal")
      queueCardMessage(id, message, stored: stored)
      return result
    }
  }

  /// Cancels the card's dialog and returns the `card_message` event that holds `message`. The log holds the message
  /// before the Escape, because a store that refuses it later would lose it. Only the queue that a restart rebuilds
  /// reads that event. When this throws, a `withdrawn` event follows, so the user can answer again without a second
  /// copy. When the store refuses `withdrawn`, a restart does send the message.
  private func escape(_ card: Card, storing message: String) throws -> Event {
    let id = card.session
    try requireTakesMessage(id)
    let stored = try recordStored(
      id, "card_message", ["card": .number(Double(card.id)), "text": .string(message)])
    do {
      // The store can wait on a lock while the user answers the dialog in the terminal, so this check comes after it.
      let (pane, _) = try shownDialog(card)
      let press = Result { try site(of: id).terminals().press(pane, ["Escape"]) }
      // sbd did not send the key, so the dialog still shows.
      if case .failure(let error) = press, error.sentNothingToHost { throw error }
      // A host can type the key and lose its reply, so the screen decides, not the error. The message stays queued when
      // the screen doesn't show the card's dialog, because its paste waits for an empty prompt box.
      if case .dialog(let dialog) = screenAfterEscape(card), ClaudeScreen.mayShow(card, dialog) {
        try press.get()
        throw APIError(
          "card \(card.id)'s dialog still shows after Escape, so sbd didn't send the message. Answer it in the terminal"
        )
      }
      return stored
    } catch {
      record(id, "withdrawn", ["text": .string(message), "cardMessage": .number(Double(stored.id))])
      throw error
    }
  }

  /// Queues the message that the `card_message` event `stored` holds. The message goes out even when the store refuses
  /// its `sent` event.
  private func queueCardMessage(_ id: String, _ message: String, stored: Event) {
    let sent = record(
      id, "sent",
      [
        "text": .string(message), "delivery": .string(Delivery.queued.rawValue),
        "by": .string(MessageAuthor.sbd.rawValue), "cardMessage": .number(Double(stored.id)),
      ])
    entries[id]?.pending.append(QueuedMessage(text: message, sent: sent.id > 0 ? sent : nil))
    deliverPending(id, after: 0)
  }

  /// What the session's held PermissionRequest hook prints for the decision, in its agent's form.
  private func hookOutput(_ decision: Decision, for id: String) -> JSON {
    adapter(of: id).hookOutput(decision)
  }

  private func refused(_ reason: String, _ extra: AllowExtra) -> APIError {
    APIError("\(reason). Allow it without \(extra.withoutPhrase)")
  }

  /// Defers each held question that has been open for `idleStopSeconds`,
  /// unless a terminal shows its session. The stop rule then leaves claude
  /// running, so a deferral would only close the dialog the user reads.
  func deferDueQuestions(now: Int64) {
    let wait = Int64(config.idleStopSeconds) * 1000
    for (card, request) in heldQuestions() where now - card.since >= wait && !attached(card.session) {
      deferQuestion(card, request)
    }
  }

  /// Whether a terminal shows the session's Claude pane.
  func attached(_ id: String) -> Bool {
    (paneRow(id, .claude)?.clients ?? 0) > 0
  }

  /// Defers the session's held questions at once, so that its claude can
  /// stop without losing them.
  func deferQuestions(_ id: String) {
    for (card, request) in heldQuestions() where card.session == id {
      deferQuestion(card, request)
    }
  }

  private func heldQuestions() -> [(Card, HeldRequest)] {
    held.compactMap { number, request in
      entries[request.session]?.facts.cards.first { $0.id == number && $0.kind == .question }.map { ($0, request) }
    }
  }

  /// Denies the question's held request with a message that tells Claude to
  /// end its turn. The card stays, and its answer resumes the session.
  private func deferQuestion(_ card: Card, _ request: HeldRequest) {
    request.resolve(hookOutput(.deny(message: Card.deferMessage), for: card.session))
    record(card.session, "deferred", ["card": .number(Double(card.id))])
  }
}

/// A card that waits for the user's decision, while it is open or after a stored decision closed it.
enum DecisionCard {
  case open(Card)
  /// The event that opened the card, and the event that closed it.
  case decided(opened: Event, decision: Event)
}

extension Service {
  /// The open card `id` of `kind`, else the `opened` event with that id and the `decided` event that closed its
  /// card, or nil when sbd has neither. It runs on the state queue.
  func decisionCard(_ id: Int64, kind: Card.Kind, opened: String, decided: String) throws -> DecisionCard? {
    if let card = entries.values.lazy.flatMap(\.facts.cards).first(where: { $0.id == id && $0.kind == kind }) {
      return .open(card)
    }
    guard let event = try store.event(id: id), event.kind == opened,
      let decision = try store.decision(card: id, session: event.session, kind: decided)
    else { return nil }
    return .decided(opened: event, decision: decision)
  }
}
