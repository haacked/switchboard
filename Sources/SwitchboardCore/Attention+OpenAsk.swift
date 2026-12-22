import Foundation

extension TriageSummary {
  /// Whether the card or the summary asks the user for an answer and offers at least one.
  var asks: Bool {
    [.decision, .question, .approval].contains(kind) && !(options.isEmpty && decisions.isEmpty)
  }
}

extension SessionFacts {
  /// The id of the last turn's Stop while the model's summary of that turn asks something that no prompt answered and
  /// that `Attention.classify` doesn't find in the reply. The summary arrives after the turn ended, so it changes no
  /// verdict by itself. It only keeps an acknowledgment, the Stale rule, or `finishedWithoutPR` from hiding the ask.
  var summaryAsk: Int64? {
    guard lastStop != 0, !turnRunning, !promptSinceReply, sessionSummary == nil, triage?.value.asks == true,
      Attention.classify(askReply ?? "") == .other
    else { return nil }
    return lastStop
  }

  /// Whether the turn has a `summaryAsk` that the user hasn't acknowledged.
  var summaryAskWaits: Bool { acknowledgment?.ask != lastStop && summaryAsk != nil }

  /// Whether a card, a question, or an offer of the session waits for the user, who has neither answered nor
  /// acknowledged it. The last reply of an imported session that sbd never started doesn't count, because an import
  /// can bring in a transcript that the user left long ago. `reply` is `Attention.classify` of `askReply`.
  func openAskWaits(_ reply: ReplyKind) -> Bool {
    guard lastStop != 0 || lastLaunch != nil else { return false }
    // An acknowledgment without kinds can be of a prompt from earlier in the turn, so its reason must be the reply's.
    let ack = acknowledgment.flatMap {
      $0.kinds != nil || $0.reason == Attention.replyVerdict(reply).reason ? $0 : nil
    }
    if sessionSummary?.value.asks == true { return ack == nil }
    if reply != .other {
      guard !promptSinceReply || openAsk != nil else { return false }
      guard let ack else { return true }
      return ack.kinds?.contains(reply.holdKind) == false
    }
    return summaryAskWaits
  }
}

extension Attention {
  /// Whether the session's `summaryAsk` takes the item's place once the user acknowledges `verdict`. Only a verdict of
  /// the rules for an idle session gives way to the ask, so a prompt, a due pause, or a failed removal never does.
  static func askBehind(_ verdict: Verdict, _ facts: SessionFacts) -> Bool {
    verdict.replacedByTurn && !verdict.fromOperator && facts.summaryAskWaits
  }

  /// Whether the session's `summaryAsk` shows in place of `verdict`, which the user acknowledged. The shown verdict is
  /// then not acknowledged.
  public static func askReplacesAcknowledged(_ verdict: Verdict, _ facts: SessionFacts) -> Bool {
    facts.acknowledgment?.covers(verdict, facts) == true && askBehind(verdict, facts)
  }
}
