import Foundation

/// Something that keeps a session whose turn has ended from moving on, with what the Inbox and the Board each show
/// for it.
public struct Hold: Sendable {
  public enum Kind: String, Codable, Sendable {
    case wait
    case firstPrompt
    /// A work session that finished without a PR.
    case finished
    case dependency
    case pr
    case review
    /// Idle for longer than `Attention.staleAfterMs`.
    case stale
    case subagent
    case job
    case question
    case offer
  }

  public var kind: Kind
  /// The verdict that the Inbox gives for the hold, or nil when the Inbox does not show it. Its `holdKinds` names the
  /// hold's kind unless the verdict sets its own kinds.
  public var verdict: Verdict?
  /// The line of a Waiting card on the Board, or nil when the Board does not show the hold.
  public var line: String?
  /// Who holds a card that shows `line`. nil for a person, such as a reviewer.
  public var holder: BoardHolder?

  init(kind: Kind, verdict: Verdict? = nil, line: String? = nil, holder: BoardHolder? = nil) {
    self.kind = kind
    self.verdict = verdict
    self.line = line
    self.holder = holder
    if var v = verdict, v.holdKinds == nil {
      v.holdKinds = [kind]
      self.verdict = v
    }
  }
}

extension Attention {
  /// The holds of a session whose turn doesn't run and that no prompt, ask, or finished PR decides, in the order
  /// that `idleRules` reads them. The Board reads the same list and skips each hold without a line, which keeps the
  /// Board's own order: a wait, a dependency that holds the PR, a background job, then the PR.
  public static func holds(
    _ session: Session, _ facts: SessionFacts, now: Int64, stateOf: (String) -> AttentionState?
  ) -> [Hold] {
    holds(kind: session.kind, waits: session.waits ?? [], facts, now: now, stateOf: stateOf)
  }

  static func holds(
    kind: SessionKind, waits: [Wait], _ facts: SessionFacts, now: Int64, stateOf: (String) -> AttentionState?
  ) -> [Hold] {
    var out: [Hold] = []
    let reply = classify(facts.lastReply ?? "")
    if let v = waitVerdict(waits, facts, now: now) {
      let oldest = waits.min { $0.created < $1.created }
      out.append(Hold(kind: .wait, verdict: v, line: oldest?.line, holder: oldest.flatMap(\.holder)))
    }
    if facts.prompts == 0 && facts.lastReply == nil {
      let v =
        facts.launchPromptPending(now: now)
        ? Verdict(state: .working, reason: "starting with its first prompt")
        : Verdict(state: .needsYou, reason: "give it a first prompt")
      out.append(Hold(kind: .firstPrompt, verdict: v))
    }
    if let v = finishedWithoutPR(kind: kind, facts, now: now) { out.append(Hold(kind: .finished, verdict: v)) }
    if let v = blockedPR(facts, stateOf: stateOf) { out.append(Hold(kind: .dependency, verdict: v)) }
    var replyLeads = false
    if let v = openPR(facts) {
      let pr = Hold(kind: .pr, verdict: v)
      replyLeads = onlySends(v) && reply != .other && !facts.promptSinceReply
      if replyLeads { out.append(replyHold(reply, beside: pr)) }
      out.append(pr)
    }
    if let v = awaitingReview(facts) { out.append(Hold(kind: .review, verdict: v)) }
    if let d = facts.dependencies.first(where: \.holds) {
      let line = d.waitLine(from: facts.pr?.repo ?? d.repo)
      let verdict = facts.pr?.state == .open && reply == .other ? Verdict(state: .waiting, reason: oneLine(line)) : nil
      out.append(Hold(kind: .dependency, verdict: verdict, line: line, holder: d.session == nil ? .machine : .session))
    }
    if now - facts.lastActivity > staleAfterMs, !needsPRAction(facts) {
      let v = Verdict(state: .stale, reason: "idle for \((now - facts.lastActivity) / dayMs) days")
      out.append(Hold(kind: .stale, verdict: v))
    }
    if facts.subagentsRunning(now: now), reply == .other {
      let n = facts.subagents.count
      let v = Verdict(state: .waiting, reason: "waiting on \(n) subagent\(n == 1 ? "" : "s")")
      out.append(Hold(kind: .subagent, verdict: v))
    }
    if let job = jobHold(facts, reply, now: now) { out.append(job) }
    if let pr = facts.pr, pr.state == .open {
      if let line = pr.holdLine {
        out.append(Hold(kind: .pr, line: line, holder: .you))
      } else if pr.checksRunning {
        out.append(Hold(kind: .pr, line: "CI running", holder: .machine))
      }
    }
    if let v = unreviewedPR(facts) { out.append(Hold(kind: .review, verdict: v)) }
    if reply != .other, !replyLeads { out.append(Hold(kind: reply.holdKind, verdict: replyVerdict(reply))) }
    return out
  }

  /// Whether the rule's only buttons send the session a message, so the session's own ask comes first.
  static func onlySends(_ verdict: Verdict) -> Bool {
    !verdict.options.isEmpty && verdict.options.allSatisfy { $0.action == .send }
  }

  /// The reply's hold when it leads `rule`. Its state is the more urgent of the two, so an offer beside a failed run
  /// stays in Needs you and auto-continue doesn't answer it.
  private static func replyHold(_ reply: ReplyKind, beside rule: Hold) -> Hold {
    var v = replyVerdict(reply)
    if rule.verdict?.state == .needsYou { v.state = .needsYou }
    v.also = rule.verdict.map { [$0] } ?? []
    v.holdKinds = [reply.holdKind, rule.kind]
    return Hold(kind: reply.holdKind, verdict: v)
  }

  /// The background job hold. The Inbox shows it while a job runs or claude may still report one, unless the reply
  /// asks a question, which still needs the user's answer. The Board shows it while a job runs.
  private static func jobHold(_ facts: SessionFacts, _ reply: ReplyKind, now: Int64) -> Hold? {
    let verdict: Verdict? =
      facts.jobsRunning(now: now) && !reply.isQuestion
      ? Verdict(
        state: .waiting,
        reason: facts.jobs > 0
          ? "waiting on \(facts.jobs) background job\(facts.jobs == 1 ? "" : "s")"
          : "waiting for claude to report its background job")
      : nil
    let line: String? =
      facts.jobs > 0 ? (facts.jobs == 1 ? "a background job" : "\(facts.jobs) background jobs") : nil
    guard verdict != nil || line != nil else { return nil }
    return Hold(kind: .job, verdict: verdict, line: line, holder: .machine)
  }
}

extension Wait {
  /// Who holds a Board card that waits on this wait. A `review`, `approval`, or `reply` wait waits on a person.
  var holder: BoardHolder? {
    switch kind {
    case .session: .session
    case .manual: .you
    case .review, .approval, .reply: nil
    case .ci, .queue, .merge, .deploy, .date, .botReview: .machine
    }
  }
}
