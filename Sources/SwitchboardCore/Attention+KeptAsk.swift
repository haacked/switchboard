import Foundation

/// A reply that asked something, kept after a turn that a background job's report or a subagent's result started
/// replaced `lastReply`.
public struct KeptAsk: Codable, Equatable, Sendable {
  public var reply: String
  /// The model's summary of the reply's turn, or nil when none arrived.
  public var triage: TriageSummary?
  /// The id of the reply's Stop. A `triage` event for that Stop can arrive after the report's turn started.
  public var stop: Int64
}

extension SessionFacts {
  /// The reply whose ask the session's verdict and item read: the kept ask, else `lastReply`.
  public var askReply: String? { keptAsk?.reply ?? lastReply }

  /// Keeps an unanswered ask when a job's report or a subagent's result starts a turn, unless a prompt came since the
  /// ask's reply. Any other prompt drops it. A reply that asks something replaces it once the reply's turn has ended:
  /// a main Stop's reply whatever its text, and a reply that a `reconciled` event carried when it differs from the
  /// kept reply. An event that carries `agent_id` writes no `lastReply`, ends no turn, and changes no kept ask. It
  /// runs before `applyTriage`, which sets `triage` to nil and `lastStop` to 0 at a prompt, so it can copy both
  /// first. `promptedBefore` and `turnWasRunning` are `promptSinceReply` and `turnRunning` before the event.
  mutating func applyKeptAsk(_ event: Event, promptedBefore: Bool, turnWasRunning: Bool) {
    guard !event.fromSubagent else { return }
    switch event.kind {
    case "UserPromptSubmit":
      guard Attention.isSubagentResult(event.data["prompt"]?.string ?? "") else {
        keptAsk = nil
        return
      }
      guard keptAsk == nil, !promptedBefore, let reply = lastReply, Attention.classify(reply) != .other
      else { return }
      keptAsk = Box(KeptAsk(reply: reply, triage: triage?.value, stop: lastStop))
    case "triage":
      guard var kept = keptAsk?.value, kept.triage == nil, let summary = Triage.summary(event, forStop: kept.stop)
      else { return }
      kept.triage = summary
      keptAsk = Box(kept)
    case "imported", ConversationReset.event:
      keptAsk = nil
    default:
      guard !turnRunning, let kept = keptAsk?.value else { return }
      // The transcript's tail can hold text from the middle of a running turn, or the kept reply itself.
      let stopped = event.kind == "Stop"
      guard stopped || ((turnWasRunning || event.kind == "reconciled") && lastReply != kept.reply),
        Attention.classify(lastReply ?? "") != .other
      else { return }
      keptAsk = nil
    }
  }
}
