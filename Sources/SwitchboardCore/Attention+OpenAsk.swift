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
  var summaryAskWaits: Bool { acknowledgedAsk != lastStop && summaryAsk != nil }

  /// The `Acknowledgment.ask` of an acknowledgment at the PR's current head commit. A new head commit ends an
  /// acknowledgment, so the ask then waits again.
  var acknowledgedAsk: Int64? {
    guard let acknowledgment, acknowledgment.head == pr?.headSha else { return nil }
    return acknowledgment.ask
  }

  /// The ref of the item of the session's card while the card asks. Nil on a session of a kind whose Inbox never
  /// shows its card.
  func cardAskRef(kind: SessionKind) -> String? {
    guard Triage.summarizes(kind), sessionSummary?.value.asks == true else { return nil }
    return Triage.summaryRef(sessionSummaryId)
  }

  /// `cardAskRef` when the item of `verdict` is that card. A prompt, a due pause, or a held ask gives another item.
  func cardAsk(_ verdict: Verdict, kind: SessionKind) -> String? {
    guard let ref = cardAskRef(kind: kind), Triage.item(self, verdict, kind: kind)?.ref == ref else { return nil }
    return ref
  }

  /// Whether a card, a question, or an offer of the session waits for the user, who has neither answered nor
  /// acknowledged it. The last reply of an imported session that sbd never started doesn't count, because an import
  /// can bring in a transcript that the user left long ago. `reply` is `Attention.classify` of `askReply`.
  func openAskWaits(_ reply: ReplyKind, kind: SessionKind) -> Bool {
    guard lastStop != 0 || lastLaunch != nil else { return false }
    if let card = cardAskRef(kind: kind) { return acknowledgment?.item != card }
    if reply != .other {
      guard !promptSinceReply || openAsk != nil else { return false }
      // An acknowledgment without kinds can be of a prompt from earlier in the turn, so its reason must be the reply's.
      guard let ack = acknowledgment, ack.kinds != nil || ack.reason == Attention.replyVerdict(reply).reason else {
        return true
      }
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
}
