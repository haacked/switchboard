import Foundation
import SwitchboardCore

extension Service {
  /// The `ack` request, which marks the Inbox item of `session` as seen, or
  /// with `undo` puts it back. It changes nothing else about the session.
  /// `caller` is the asking session's id, which `lookupOther` refuses. A
  /// session that acknowledged itself could hide its own question from the user.
  func acknowledgeRequest(_ args: JSON) throws -> JSON {
    let id = try lookupOther(args, refusing: "acknowledge itself out of the Inbox")
    let e = entries[id]!
    let now = nowMs()
    let verdict = evaluate(e.session, e.facts, now: now)
    if args["undo"]?.bool == true {
      // The operator's reports reopen even while a wait or a prompt gives it an item that hides Undo Acknowledge.
      let reopensReports = e.session.kind == .operator && !e.facts.acknowledgedReports.isEmpty
      // An acknowledgment that finished a session without a PR shows as Done, not as acknowledged.
      let finished = Attention.finishedWithoutPR(kind: e.session.kind, e.facts, now: now) != nil
      let shown = shown(id, verdict, now: now)
      guard
        shown.acknowledged || shown.replacesAcknowledged || verdict.requested || reopensReports || finished
      else {
        throw APIError("\(e.session.name) isn't acknowledged")
      }
      record(id, "unack")
    } else if let op = operatorID(),
      let ref = Triage.item(e.facts, shown(id, verdict, now: now), kind: e.session.kind)?.ref, Triage.isReportRef(ref)
    {
      try closeAsks(id, on: op, args)
    } else {
      // An ack closes the operator's open reports. Claude Code may not ack them for the user, as with `choose`.
      let closesReports = e.session.kind == .operator && e.facts.ackClosesReports
      if closesReports { try Service.refuseClaude(args, "an ack closes the operator's reports") }
      // A report from before routing shows on the session that it is about, so the operator can be out of the
      // Inbox. An ack on the operator still closes it (Decision 51 in the notes repo's
      // `plans/410-invisible-operator.md`).
      if closesReports, !AttentionState.inbox.contains(verdict.state) {
        record(id, "ack", try JSON(encoding: Acknowledgment(verdict, e.facts)))
      } else {
        try acknowledge(id, verdict, for: args["ref"]?.string)
      }
    }
    return try JSON(encoding: summary(id))
  }

  /// Closes the asks that the user saw on `id`'s item with a `report-closed` event on the operator `op`, which has
  /// no undo. It records no `ack` on `id`, so the item that the ask hid shows again (Decision 40 in the notes repo's
  /// `plans/410-invisible-operator.md`).
  private func closeAsks(_ id: String, on op: String, _ args: JSON) throws {
    try Service.refuseClaude(args, "an ack closes the operator's question")
    let ids = entries[id]!.facts.operatorItems.asks.map { JSON.number(Double($0.id)) }
    try recordStored(op, SessionFacts.reportClosedEvent, ["reports": .array(ids)])
  }

  /// Records the acknowledgment of the Inbox item that the session shows, unless the user already acknowledged it.
  /// `verdict` is the one that `evaluate` gave. A request that names `ref` acknowledges only the item with that ref,
  /// so sbd refuses it once the session shows another item. sbd also refuses a session that shows no Inbox item.
  func acknowledge(_ id: String, _ verdict: Verdict, for ref: String? = nil) throws {
    let e = entries[id]!
    let shown = shown(id, verdict, now: nowMs())
    guard !shown.acknowledged else { return }
    if verdict.loginFailed {
      throw APIError(
        "\(e.session.name) stays in Needs you until its Claude login works again. Run /login in it, send it a message, or mark it done"
      )
    }
    guard AttentionState.inbox.contains(verdict.state) else {
      throw APIError("\(e.session.name) isn't in the Inbox: \(verdict.reason)")
    }
    if shown.snoozed {
      throw APIError("\(e.session.name) isn't in the Inbox while it is snoozed. Unsnooze it to acknowledge its item")
    }
    guard AttentionState.inbox.contains(shown.state) else {
      throw APIError("\(e.session.name) isn't in the Inbox while a queued message is about to start its turn")
    }
    let item = Triage.item(e.facts, shown, kind: e.session.kind)
    if let ref, ref != item?.ref {
      throw APIError("\(e.session.name) has a new item since you looked. Look again")
    }
    record(id, "ack", try JSON(encoding: Acknowledgment(verdict, e.facts, item: item)))
  }

  /// The dismissal that a `merge` or a `review` request asks for, where `rule` is the verdict that the request
  /// checked. It acknowledges the item that the request's `ref` names. A request without a ref stands for the rule's
  /// own item, whose ref follows the reason that the session shows.
  func dismiss(_ id: String, _ rule: Verdict, _ args: JSON) throws {
    try acknowledge(id, rule, for: args["ref"]?.string ?? Triage.ruleRef(shown(id, rule, now: nowMs())))
  }

  /// The request that a message sent with `ref` makes, or nil when `ref`
  /// doesn't name the session's current item or the message answers no rule
  /// that offers a send option. On a rule's item any message answers the
  /// rule. On the item of a reply that asks something, only the message of a
  /// send option of a rule beside the ask does. It records the rule's verdict
  /// without the current request's hold, so a second click on an item whose
  /// hold ended matches the rule again.
  func inboxRequest(_ id: String, ref: String, message: String) -> InboxRequest? {
    let e = entries[id]!
    let now = nowMs()
    let shownVerdict = shown(id, evaluate(e.session, e.facts, now: now), now: now)
    guard let item = Triage.item(e.facts, shownVerdict, kind: e.session.kind), item.ref == ref else { return nil }
    let verdict = unheldVerdict(e.session, e.facts, now: now)
    guard AttentionState.inbox.contains(verdict.state) else { return nil }
    let rules = (verdict.source == .rule ? [verdict] : []) + verdict.also
    // Only a rule that asks the session to do something holds. A permission or question prompt and Ready to merge
    // offer no send option.
    let anyMessage = item.source == .rule
    guard
      let rule = rules.first(where: {
        $0.options.contains { $0.action == .send && (anyMessage || $0.message == message) }
      })
    else { return nil }
    return InboxRequest(
      rule, e.facts, message: message, until: now + config.recheck.requestedMs,
      readMs: Int64(config.github.pollSeconds * 2000))
  }

  /// The verdict that the app and `sb` show for `id`, given the verdict that
  /// `evaluate` gave at `now`. Every caller goes through here, so the
  /// acknowledgment rules read the same settings everywhere. `facts` replaces the session's facts, as for a host's view.
  func shown(_ id: String, _ verdict: Verdict, now: Int64, facts: SessionFacts? = nil) -> Verdict {
    let e = entries[id]!
    return Attention.shown(
      verdict, facts ?? e.facts, now: now, acknowledgedMs: config.recheck.acknowledgedMs, kind: e.session.kind,
      messageStartsTurn: messageStartsTurn(e, now: now))
  }
}
