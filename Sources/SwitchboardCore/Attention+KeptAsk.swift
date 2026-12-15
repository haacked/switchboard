import Foundation

/// A reply that asked something, kept after a turn that a background job's report or a subagent's result started
/// replaced `lastReply`.
public struct KeptAsk: Codable, Equatable, Sendable {
  public var reply: String
  /// The model's summary of the reply's turn, or nil when none arrived.
  public var triage: TriageSummary?
  /// The id of the reply's Stop. A `triage` event for that Stop can arrive after the report's turn started.
  public var stop: Int64
  /// The time of the report's or result's prompt that kept the ask, or that kept it again after a prompt without a
  /// reply. `MergeGuard.checkFacts` sends its message once per value.
  public var since: Int64
  /// Whether a prompt that is neither a job's report nor a subagent's result came after the ask was kept, and neither
  /// a reply to it nor a later report's prompt has come since.
  public var prompted = false
}

extension SessionFacts {
  /// The kept ask, or nil while a prompt that can answer it has no reply.
  public var openAsk: KeptAsk? { keptAsk.flatMap { $0.value.prompted ? nil : $0.value } }

  /// The reply whose ask the session's verdict and item read: the open kept ask, else `lastReply`.
  public var askReply: String? { openAsk?.reply ?? lastReply }

  /// Keeps an unanswered ask when a job's report or a subagent's result starts a turn, unless a prompt came since the
  /// ask's reply.
  ///
  /// Any other prompt marks the kept ask `prompted`, and a reply to that prompt drops it: a main Stop's reply, or a
  /// reply that a `reconciled` event carried while no turn ran. Text that a `reconciled` event carries while a turn
  /// runs can come from the middle of the turn, so it is no reply. A report's prompt keeps a `prompted` ask again,
  /// even while a turn seems to run: sbd records an Escape as `idle` 10 to 60 s after it, so the next Stop can be the
  /// report's own. When a `reconciled` event carried a different ask since the other prompt, the report keeps that
  /// ask instead.
  ///
  /// A reply that asks something replaces a kept ask once the reply's turn has ended: a main Stop's reply whatever
  /// its text, and a reply that a `reconciled` event carried when it differs from the kept reply. An event that
  /// carries `agent_id` writes no `lastReply`, ends no turn, and changes no kept ask. It runs before `applyTriage`,
  /// which sets `triage` to nil and `lastStop` to 0 at a prompt, so it can copy both first. `promptedBefore`,
  /// `turnWasRunning`, and `replyBefore` are `promptSinceReply`, `turnRunning`, and `lastReply` before the event.
  mutating func applyKeptAsk(_ event: Event, promptedBefore: Bool, turnWasRunning: Bool, replyBefore: String?) {
    guard !event.fromSubagent else { return }
    switch event.kind {
    case "UserPromptSubmit":
      let result = Attention.isSubagentResult(event.data["prompt"]?.string ?? "")
      if var kept = keptAsk?.value {
        let newAsk =
          result && kept.prompted && !promptedBefore && lastReply != kept.reply
          && Attention.classify(lastReply ?? "") != .other
        if !newAsk {
          switch (result, kept.prompted) {
          case (false, false):
            kept.prompted = true
          case (true, true):
            kept.prompted = false
            kept.since = event.t
          default:
            return
          }
          keptAsk = Box(kept)
          return
        }
        keptAsk = nil
      }
      guard result, !promptedBefore, let reply = lastReply, Attention.classify(reply) != .other else { return }
      keptAsk = Box(KeptAsk(reply: reply, triage: triage?.value, stop: lastStop, since: event.t))
    case "triage":
      guard var kept = keptAsk?.value, kept.triage == nil, let summary = Triage.summary(event, forStop: kept.stop)
      else { return }
      kept.triage = summary
      keptAsk = Box(kept)
    case "imported", ConversationReset.event:
      keptAsk = nil
    default:
      guard !turnRunning, let kept = keptAsk?.value else { return }
      if kept.prompted {
        let reconciledReply = event.kind == "reconciled" && !turnWasRunning && lastReply != replyBefore
        if event.kind == "Stop" || reconciledReply { keptAsk = nil }
        return
      }
      // The transcript's tail can hold text from the middle of a running turn, or the kept reply itself.
      let stopped = event.kind == "Stop"
      guard stopped || ((turnWasRunning || event.kind == "reconciled") && lastReply != kept.reply),
        Attention.classify(lastReply ?? "") != .other
      else { return }
      keptAsk = nil
    }
  }
}
