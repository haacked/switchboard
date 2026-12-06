import Foundation
import SwitchboardCore

extension Service {
  /// The session's verdict, which reads every other session's tracked state and `recheckSeconds.requested`. Every
  /// live verdict goes through these three functions, so each one reads the same config. Startup replay evaluates
  /// with the default limit.
  func evaluate(_ session: Session, _ facts: SessionFacts, now: Int64) -> Verdict {
    Attention.evaluate(session, facts, now: now, stateOf: lastState, requestedMs: config.recheck.requestedMs)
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
