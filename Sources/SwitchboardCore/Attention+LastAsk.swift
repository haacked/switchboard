import Foundation

/// The newest main reply that asked something, until the user or a reply settles it.
public struct LastAsk: Codable, Equatable, Sendable {
  public var reply: String
  /// The model's summary of the reply's turn, or nil when none arrived.
  public var triage: TriageSummary?
  /// The id of the event that carried the reply: its Stop, or a `reconciled` or `imported` event. It names the ask's
  /// item. A `triage` event for a Stop or a `reconciled` event can arrive later.
  public var stop: Int64
  /// The id of the newest report's or result's prompt whose turn left the ask in place, as `applyLastAsk` describes,
  /// or nil before the first one. `MergeGuard.checkFacts` sends its message once per value.
  public var keptBy: Int64?
  /// The id of the newest main prompt since `reply`, when that prompt is a job's report or a subagent's result. Nil
  /// otherwise. sbd records an Escape as `idle` 10 to 60 s after it, so a report's prompt can arrive in what still
  /// reads as the turn of another prompt, and the next Stop can be the report's own.
  public var reportPrompt: Int64?
}

extension SessionFacts {
  /// The last ask once the turn of a job's report or a subagent's result ended and left it in place. Before that, a
  /// question reads as it does without `lastAsk`.
  public var keptAsk: LastAsk? { lastAsk.flatMap { $0.value.keptBy == nil ? nil : $0.value } }

  /// The kept ask, or nil while the newest prompt can answer it and has no reply.
  public var openAsk: LastAsk? { keptAsk.flatMap { $0.reportPrompt == nil ? nil : $0 } }

  /// The reply whose ask the session's verdict and item read: the open ask, else `lastReply`.
  public var askReply: String? { openAsk?.reply ?? lastReply }

  /// The text of the main session's reply that `event` carries, or nil. `apply` calls it before it writes `lastReply`.
  ///
  /// A reply is a Stop with text, or the `newReply` of a `reconciled` event while no turn runs. Text is at least one
  /// character that is not whitespace. Text that a `reconciled` event carries while a turn runs can come from the middle
  /// of the turn. A turn's end without a Stop, as after Escape or an API error, is no reply. Neither is an event that
  /// carries `agent_id`, which a subagent sent.
  func mainReply(_ event: Event) -> String? {
    guard !event.fromSubagent else { return nil }
    switch event.kind {
    case "Stop": return event.data["last_assistant_message"]?.string?.nonBlank
    case "reconciled" where !turnRunning: return newReply(event)
    default: return nil
    }
  }

  /// The field of a `reconciled` event that is true when its `lastReply` is a new reply with the text of the last one.
  public static let repeatedReplyKey = "repeatedReply"

  /// The text of a `reconciled` event when it is a new reply: text that sbd has not read, as `hasRead` says, or a
  /// repeat that `repeatedReplyKey` marks.
  func newReply(_ event: Event) -> String? {
    guard let text = event.data["lastReply"]?.string?.nonBlank else { return nil }
    return !hasRead(text) || event.data[Self.repeatedReplyKey]?.bool == true ? text : nil
  }

  /// Whether sbd already read `text` as the last main reply. It equals `lastReply` once the whitespace around each is
  /// trimmed, because a Stop keeps that whitespace and the transcript's text has none. When `lastReply` has no text,
  /// it equals `readReply` the same way: a Stop without text clears `lastReply`, and the transcript then still ends
  /// at `readReply`. When `lastReply` has other text, the session wrote `text` after it. Blank text is never a reply,
  /// so it counts as read. A new reply can repeat the text of the last one. Only the time of its line in the transcript
  /// shows that, so `Service.applyTail` checks the time and marks the event, and `newReply` reads the mark.
  public func hasRead(_ text: String) -> Bool {
    func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
    guard !text.isBlank else { return true }
    let last = trimmed(lastReply ?? "")
    return trimmed(text) == (last.isEmpty ? readReply.map(trimmed) : last)
  }

  public var lastReplyHasText: Bool { lastReply?.nonBlank != nil }

  /// The kinds of the events that can carry the session's reply.
  public static let replyKinds: Set<String> = ["Stop", "reconciled", "imported"]

  /// Replaces the id `old` of a reply's event with `id` in each fact that names the reply.
  public mutating func renameReply(_ old: Int64, to id: Int64) {
    if lastReplyEvent == old { lastReplyEvent = id }
    if lastStop == old { lastStop = id }
    if decisionList?.ref == Triage.stopRef(old) { decisionList?.ref = Triage.stopRef(id) }
    if var ask = lastAsk?.value, ask.stop == old {
      ask.stop = id
      lastAsk = Box(ask)
    }
  }

  /// Tracks `lastAsk` and `readReply`. `reply` is `mainReply(event)`, `turnEnded` says whether `event` ended a running
  /// main turn, and `userPrompt` is `isUserPrompt(event)`.
  ///
  /// A reply that asks something becomes the last ask. So does the last reply of an import, when it asks.
  ///
  /// When a main turn ends without a reply that asks, and the newest main prompt since the ask is a job's report or
  /// a subagent's result, the ask is kept: `keptBy` becomes that prompt's id. Such an end is a Stop with no text or
  /// with text that asks nothing, or an end without a Stop, as after Escape, an API error, or a blocked prompt. A
  /// reply that asks nothing and that a `reconciled` event carried keeps the ask the same way. `keptBy` changes once
  /// per report's prompt. A second Stop after a Stop hook continued the turn leaves it, and so does a Stop that
  /// arrives after `idle` already ended the turn.
  ///
  /// A prompt that the user wrote drops the ask. A message from another session or from sbd can answer the ask but
  /// does not settle it. A reply that asks nothing drops the ask when such a message is the newest main prompt since
  /// the ask, or when no prompt came since. A report's prompt that arrives before that reply keeps the ask in place. A
  /// turn's end without reply text drops no ask. Nothing else drops the ask but an import whose last reply asks
  /// nothing and a conversation reset. An acknowledgment changes nothing, so it covers the verdict that showed the
  /// ask, and `unack` shows that verdict again.
  ///
  /// A subagent's text and prompts change nothing. The reducer counts a subagent's `Interrupt` or `SessionEnd` as the
  /// end of the main turn, and that end keeps the ask as a main turn's end without a reply does.
  ///
  /// `readReply` becomes each reply, and the last reply of an import when it has text. A conversation reset clears it.
  ///
  /// It runs before `applyTriage`, which sets `triage` and `lastStop` at a Stop.
  mutating func applyLastAsk(_ event: Event, reply: String?, turnEnded: Bool, userPrompt: Bool) {
    guard !event.fromSubagent else {
      if turnEnded { keepAtTurnEnd() }
      return
    }
    switch event.kind {
    case "imported":
      readReply = event.data["lastReply"]?.string?.nonBlank
      lastAsk = ask(in: event.data["lastReply"]?.string, at: event)
      return
    case ConversationReset.event:
      readReply = nil
      lastAsk = nil
      return
    case "UserPromptSubmit":
      guard !userPrompt else {
        lastAsk = nil
        return
      }
      let report = Attention.isSubagentResult(event.data["prompt"]?.string ?? "") ? event.id : nil
      guard var ask = lastAsk?.value, ask.reportPrompt != report else { return }
      ask.reportPrompt = report
      lastAsk = Box(ask)
      return
    case "triage":
      guard var ask = lastAsk?.value, ask.triage == nil, let summary = Triage.summary(event, forStop: ask.stop)
      else { return }
      ask.triage = summary
      lastAsk = Box(ask)
      return
    default:
      break
    }
    if let reply { readReply = reply }
    if let asked = ask(in: reply, at: event) {
      lastAsk = asked
      return
    }
    if reply != nil, lastAsk?.value.reportPrompt == nil {
      lastAsk = nil
    } else if reply != nil || turnEnded {
      keepAtTurnEnd()
    }
  }

  /// Sets `keptBy` to the ask's report prompt, when it has one that did not keep it yet.
  private mutating func keepAtTurnEnd() {
    guard var ask = lastAsk?.value, let report = ask.reportPrompt, ask.keptBy != report else { return }
    ask.keptBy = report
    lastAsk = Box(ask)
  }

  /// The ask that `reply` makes, as `event` carried it, or nil when it asks nothing.
  private func ask(in reply: String?, at event: Event) -> Box<LastAsk>? {
    guard let reply, Attention.classify(reply) != .other else { return nil }
    return Box(LastAsk(reply: reply, stop: event.id))
  }
}

extension String {
  /// Whether the text has nothing left once whitespace and newline scalars are trimmed. A Stop's, a transcript's,
  /// or a rollout's blank reply is no reply.
  var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

  /// The text unchanged, or nil when it is blank.
  var nonBlank: String? { isBlank ? nil : self }
}
