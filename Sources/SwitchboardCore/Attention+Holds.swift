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
    _ session: Session, _ facts: SessionFacts, now: Int64, stateOf: (String) -> AttentionState?,
    requestedMs: Int64 = RecheckSettings().requestedMs
  ) -> [Hold] {
    holds(kind: session.kind, waits: session.waits ?? [], facts, now: now, stateOf: stateOf, requestedMs: requestedMs)
  }

  /// The busy hold of a running job or subagent goes ahead of a PR rule that only sends and of Ready to merge, unless
  /// the reply asks a question or a request of the user's covers the rule, for `requestedMs` after the turn ended.
  /// `leadByReply` then puts the reply's ask ahead of the holds that it leads.
  static func holds(
    kind: SessionKind, waits: [Wait], _ facts: SessionFacts, now: Int64, stateOf: (String) -> AttentionState?,
    requestedMs: Int64 = RecheckSettings().requestedMs
  ) -> [Hold] {
    var out: [Hold] = []
    let reply = classify(facts.askReply ?? "")
    if let v = waitVerdict(waits, facts, now: now) {
      let oldest = waits.min { $0.created < $1.created }
      out.append(Hold(kind: .wait, verdict: v, line: oldest?.line, holder: oldest.flatMap(\.holder)))
    }
    if facts.prompts == 0 && facts.lastReply == nil {
      let v =
        if facts.firstPromptStarting(now: now) {
          Verdict(state: .working, reason: "starting with its first prompt")
        } else if facts.launchPromptUnread {
          Verdict(state: .needsYou, reason: "hasn't started on its first prompt. Check its terminal")
        } else {
          Verdict(state: .needsYou, reason: "give it a first prompt")
        }
      out.append(Hold(kind: .firstPrompt, verdict: v))
    }
    if let v = finishedWithoutPR(kind: kind, facts, now: now) { out.append(Hold(kind: .finished, verdict: v)) }
    if let v = blockedPR(facts, stateOf: stateOf) { out.append(Hold(kind: .dependency, verdict: v)) }
    if var v = openPR(facts) {
      if onlySends(v) || v.state == .readyToMerge, !reply.isQuestion,
        let busy = busyHold(beside: &v, facts, now: now, requestedMs: requestedMs)
      {
        out.append(busy)
      }
      out.append(Hold(kind: .pr, verdict: v))
    }
    if let v = awaitingReview(facts) { out.append(Hold(kind: .review, verdict: v)) }
    if let d = facts.dependencies.first(where: \.holds) {
      let line = d.waitLine(from: facts.pr?.repo ?? d.repo)
      let verdict = facts.pr?.state == .open && reply == .other ? Verdict(state: .waiting, reason: oneLine(line)) : nil
      out.append(Hold(kind: .dependency, verdict: verdict, line: line, holder: d.session == nil ? .machine : .session))
    }
    if let idle = facts.longIdle(now: now), !needsPRAction(facts), !facts.openAskWaits(reply, kind: kind) {
      out.append(Hold(kind: .stale, verdict: Verdict(state: .stale, reason: idle)))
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
    leadByReply(reply, &out)
    return out
  }

  /// Puts the reply's hold ahead of the first hold that its ask leads, with every hold that it leads in its `also`. A
  /// question leads a Waiting wait and an `openPR` verdict that is Waiting or only sends. An offer leads only a rule
  /// that only sends. A reply that leads nothing goes last.
  ///
  /// A prompt after the reply doesn't matter here. Its turn ended without a Stop, as after Escape, so the session
  /// never answered it and the ask is still open.
  private static func leadByReply(_ reply: ReplyKind, _ out: inout [Hold]) {
    guard reply != .other else { return }
    func leads(_ hold: Hold) -> Bool {
      guard let v = hold.verdict else { return false }
      switch hold.kind {
      case .wait: return reply.isQuestion && v.state == .waiting
      case .pr: return onlySends(v) || (reply.isQuestion && v.state == .waiting)
      default: return false
      }
    }
    guard let first = out.firstIndex(where: leads) else {
      out.append(Hold(kind: reply.holdKind, verdict: replyVerdict(reply)))
      return
    }
    // A Waiting hold that the reply doesn't lead, such as a stack base whose turn runs, keeps the holds after it
    // behind it.
    let led = out[first...].prefix { leads($0) || $0.verdict?.state != .waiting }.filter(leads)
    out.insert(replyHold(reply, beside: led), at: first)
  }

  /// Whether the rule's only buttons send the session a message, so the session's own ask comes first.
  static func onlySends(_ verdict: Verdict) -> Bool {
    !verdict.options.isEmpty && verdict.options.allSatisfy { $0.action == .send }
  }

  /// The reply's hold when it leads `holds`. Its state is the most urgent of them, so an offer beside a failed run
  /// stays in Needs you and auto-continue doesn't answer it. Its kinds leave out each Waiting hold, so an
  /// acknowledgment of the item doesn't cover that hold once it needs the user, such as running checks that fail.
  private static func replyHold(_ reply: ReplyKind, beside holds: [Hold]) -> Hold {
    var v = replyVerdict(reply)
    if holds.contains(where: { $0.verdict?.state == .needsYou }) { v.state = .needsYou }
    v.also = holds.compactMap(\.verdict)
    v.holdKinds = [reply.holdKind] + holds.filter { $0.verdict?.state != .waiting }.map(\.kind)
    return Hold(kind: reply.holdKind, verdict: v)
  }

  /// The Waiting hold of a background job or a subagent that runs beside `rule`, until `requestedMs` after the
  /// turn ended. A session whose turn end sbd didn't record gets none, so the rule leads. While the work runs past
  /// that limit, or while a request of the user's covers the rule, the rule leads with `busyHold` set to `.ended`.
  /// Once the request's hold runs out, the rule's reason ends with the request's "time to recheck" note. The hold
  /// has no Board line, because the job's own hold gives it.
  private static func busyHold(beside rule: inout Verdict, _ facts: SessionFacts, now: Int64, requestedMs: Int64)
    -> Hold?
  {
    guard let ended = facts.lastTurnEnd, let work = facts.backgroundWork(now: now) else { return nil }
    guard now < ended + requestedMs, facts.request?.covers(rule, facts) != true else {
      rule.busyHold = .ended
      return nil
    }
    var v = waiting(rule.reason, on: work.line)
    v.holdKinds = [work.kind, .pr]
    v.busyHold = .holds
    return Hold(kind: work.kind, verdict: v)
  }

  /// Waiting, with `reason` cut so that the line of the running work always shows.
  static func waiting(_ reason: String, on work: String) -> Verdict {
    let suffix = "; \(work)"
    return Verdict(state: .waiting, reason: oneLine(reason, max: 200 - suffix.count) + suffix)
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

extension SessionFacts {
  /// "idle for N days" once the session had no activity for more than `Attention.staleAfterMs`, else nil. `since` is
  /// the last activity that counts, which is `lastActivity` by default.
  func longIdle(now: Int64, since: Int64? = nil) -> String? {
    let idle = now - (since ?? lastActivity)
    return idle > Attention.staleAfterMs ? "idle for \(idle / Attention.dayMs) days" : nil
  }

  /// The background job that runs or that claude may still report, else the subagent that runs, with the line that
  /// says so. Nil when neither runs.
  func backgroundWork(now: Int64) -> (kind: Hold.Kind, line: String)? {
    if jobsRunning(now: now) {
      return (
        .job,
        jobs > 0
          ? "\(jobs) background job\(jobs == 1 ? "" : "s") running" : "claude has yet to report its background job"
      )
    }
    guard subagentsRunning(now: now) else { return nil }
    return (.subagent, "\(subagents.count) subagent\(subagents.count == 1 ? "" : "s") running")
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
