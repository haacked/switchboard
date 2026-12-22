import Foundation

extension Attention {
  /// The verdict that the app and `sb` show. It is the one place that turns
  /// `evaluate`'s verdict into the shown verdict, by applying each display
  /// layer in order. sbd's own rules, such as waits, parent notices, and
  /// auto-continue, read `evaluate`'s verdict and never this one. A display
  /// layer therefore changes nothing that sbd does. `messageStartsTurn` is true while a message waits for a start
  /// of claude that the live cap queued, or for the turn of a start that ran from that queue.
  public static func shown(
    _ verdict: Verdict, _ facts: SessionFacts, now: Int64, acknowledgedMs: Int64, messageStartsTurn: Bool = false
  ) -> Verdict {
    let queued = queuedTurn(verdict, messageStartsTurn: messageStartsTurn)
    let acknowledged = acknowledged(queued, facts, now: now, acknowledgedMs: acknowledgedMs)
    return snoozed(heldAsk(acknowledged, facts), facts, now: now)
  }

  /// The held-ask layer of `shown`. A clarifying turn can hold decisions that showed in place of an acknowledged
  /// rule. `evaluate` then keeps the rule's state, and the Inbox shows the state that the decisions had.
  static func heldAsk(_ verdict: Verdict, _ facts: SessionFacts) -> Verdict {
    guard verdict.savedAtAsk, AttentionState.inbox.contains(verdict.state), let state = facts.heldAsk?.verdict.shown
    else { return verdict }
    var out = verdict
    out.state = state
    return out
  }

  /// Whether a shown verdict is the turn's ask in place of a rule that the user acknowledged, also while a clarifying
  /// turn holds that ask.
  public static func askInPlace(_ shown: Verdict, _ facts: SessionFacts) -> Bool {
    shown.replacesAcknowledged || (shown.savedAtAsk && facts.heldAsk?.verdict.shown != nil)
  }

  /// The queued-turn layer of `shown`. The queued message will start the session's next turn, and that turn
  /// replaces an idle verdict, so such an Inbox verdict shows in Waiting until the turn starts. A verdict that
  /// outlasts a turn stays in the Inbox, such as an open card, an open question, or a decision list that waits
  /// for a clarifying answer.
  static func queuedTurn(_ verdict: Verdict, messageStartsTurn: Bool) -> Verdict {
    guard messageStartsTurn, verdict.replacedByTurn, AttentionState.inbox.contains(verdict.state) else {
      return verdict
    }
    var out = verdict
    out.state = .waiting
    out.queuedTurn = true
    return out
  }
}
