import Foundation
import SwitchboardCore

extension Service {
  /// The session's verdict, which reads every other session's tracked state and `recheckSeconds.requested`. Every
  /// live verdict goes through these functions, so each one reads the same config. Startup replay evaluates
  /// with the default limit.
  func evaluate(_ session: Session, _ facts: SessionFacts, now: Int64) -> Verdict {
    Attention.evaluate(session, facts, now: now, stateOf: lastState, requestedMs: config.recheck.requestedMs)
  }

  /// The verdict that `evaluate` gives the session when it isn't paused.
  func unpaused(_ session: Session, _ facts: SessionFacts, now: Int64) -> Verdict {
    Attention.unpaused(session, facts, now: now, stateOf: lastState, requestedMs: config.recheck.requestedMs)
  }

  /// The unpaused verdict of a paused session that woke, or nil for any other session and while the pause is due.
  /// `verdict` is the one that `evaluate` gave at `now`.
  func wokenVerdict(_ session: Session, _ facts: SessionFacts, _ verdict: Verdict, now: Int64) -> Verdict? {
    Attention.pauseWoke(session, facts, verdict) ? unpaused(session, facts, now: now) : nil
  }

  /// The verdict that gives the session's Inbox item: the unpaused one for a paused session that woke, else
  /// `evaluate`'s.
  func itemVerdict(_ e: Entry, now: Int64) -> Verdict {
    let verdict = evaluate(e.session, e.facts, now: now)
    return wokenVerdict(e.session, e.facts, verdict, now: now) ?? verdict
  }

  /// The verdict without the hold of the user's request.
  func unheldVerdict(_ session: Session, _ facts: SessionFacts, now: Int64) -> Verdict {
    Attention.unheld(session, facts, now: now, stateOf: lastState, requestedMs: config.recheck.requestedMs)
  }

  /// Evaluates the session and records in `facts` when its state changed.
  @discardableResult
  func track(_ session: Session, _ facts: inout SessionFacts, now: Int64) -> Verdict {
    Attention.track(session, &facts, now: now, stateOf: lastState, requestedMs: config.recheck.requestedMs)
  }
}
