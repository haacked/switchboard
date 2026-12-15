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

  /// Keeps an unanswered ask when a job's report or a subagent's result starts a turn. Any other prompt drops it. A
  /// reply that asks something replaces it. It runs before `applyTriage`, which sets `triage` to nil and `lastStop`
  /// to 0 at a prompt, so it can copy both first.
  mutating func applyKeptAsk(_ event: Event) {
    switch event.kind {
    case "UserPromptSubmit":
      guard Attention.isSubagentResult(event.data["prompt"]?.string ?? "") else {
        keptAsk = nil
        return
      }
      guard keptAsk == nil, userPromptSinceReply != true, let reply = lastReply, Attention.classify(reply) != .other
      else { return }
      keptAsk = Box(KeptAsk(reply: reply, triage: triage?.value, stop: lastStop))
    case "Stop" where !event.fromSubagent, "reconciled":
      // A `reconciled` event in the report's turn can carry the kept reply itself, which must not drop the ask.
      if let kept = keptAsk?.value, lastReply != kept.reply, Attention.classify(lastReply ?? "") != .other {
        keptAsk = nil
      }
    case "triage":
      guard var kept = keptAsk?.value, kept.triage == nil, let summary = Triage.summary(event, forStop: kept.stop)
      else { return }
      kept.triage = summary
      keptAsk = Box(kept)
    case "imported", ConversationReset.event:
      keptAsk = nil
    default:
      break
    }
  }
}
