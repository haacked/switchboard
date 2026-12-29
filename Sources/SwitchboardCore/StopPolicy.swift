import Foundation

/// When sbd stops an idle claude, and the order in which the live cap stops
/// idle claudes to free a slot.
public struct StopPolicy: Sendable {
  /// A session whose claude runs, as the stop rules see it.
  public struct Claude {
    public var session: Session
    public var facts: SessionFacts
    /// When the tick last saw a background job under claude.
    public var lastJobSeen: Int64
    /// The background jobs under claude now, or nil while sbd has not counted them since the last turn ended.
    public var jobs: Int?
    /// Whether a message is queued for the session or on its way.
    public var messageWaiting: Bool
    /// Whether a terminal shows the session's Claude pane.
    public var attached: Bool
    /// The session's `LivePriority` rank, or nil while sbd hasn't read the
    /// repository that would rank it. The live cap doesn't stop a session
    /// whose rank is unknown.
    public var rank: Int? = 0
    /// When a terminal last showed the session or the user last opened it, or 0.
    public var lastViewed: Int64 = 0
    /// Whether the user opened this session after every other one.
    public var openedLast = false
    /// Whether a check found text on the launch's screen that sbd can't read, and sbd has yet to record the screen.
    public var startupScreenPending = false

    public init(
      session: Session, facts: SessionFacts, lastJobSeen: Int64 = 0, jobs: Int? = 0, messageWaiting: Bool = false,
      attached: Bool = false
    ) {
      self.session = session
      self.facts = facts
      self.lastJobSeen = lastJobSeen
      self.jobs = jobs
      self.messageWaiting = messageWaiting
      self.attached = attached
    }

    var id: String { session.id }

    /// The time that the idle wait counts from. A background job sends no
    /// hooks while it runs. Its process exits up to 1.3 s before claude starts
    /// the turn that reports it, so the wait counts from the tick that last
    /// saw a job.
    var idleSince: Int64 { max(facts.lastActivity, lastJobSeen) }
  }

  /// How long after the tick last saw a background job the live cap leaves
  /// the session running. A stop before claude reports the job loses the report.
  public static let capJobGraceMs: Int64 = 5_000

  public var idleStopSeconds: Int

  public init(idleStopSeconds: Int) { self.idleStopSeconds = idleStopSeconds }

  var idleStopMs: Int64 { Int64(idleStopSeconds) * 1000 }

  /// Whether claude sits idle with nothing that a stop would lose: no turn, prompt, startup dialog, startup screen
  /// that sbd can't read or has yet to record, queued or in-flight message, or background job, and no terminal on
  /// screen. A claude whose jobs sbd has not counted is not quiet. The idle stop and the live cap both need it.
  public func isQuiet(_ c: Claude) -> Bool {
    let f = c.facts
    return f.live && !f.turnRunning && f.openPermission == nil && f.openQuestion == nil
      && !f.atStartupDialog && !c.startupScreenPending
      && !c.messageWaiting && !c.attached && c.jobs == 0
  }

  /// Whether the idle stop is due for a running claude. A session with an
  /// open wait idles as long as any other before it stops.
  public func idleStopDue(_ c: Claude, now: Int64) -> Bool {
    guard isQuiet(c) else { return false }
    let idle = now - c.idleSince
    guard idle >= idleStopMs else { return false }
    // A running subagent's tool calls fire hooks. A subagent with no event
    // for twice the idle time lost its SubagentStop, as when sbd was down.
    return c.facts.subagents.isEmpty || idle >= 2 * idleStopMs
  }

  /// The running claudes that sbd may stop to free a slot, in the order to
  /// stop them. Each one is quiet, with no card open except a deferred one,
  /// no subagent, and no background job seen in the last `capJobGraceMs`.
  /// A paused one is left to `pauseStopDue`, which knows when its facts can miss a call.
  /// Its rank is known, and the user didn't open it last. The lowest rank
  /// goes first, then the one the user touched or viewed longest ago, then
  /// the one idle longest.
  public func capOrder(_ claudes: [Claude], now: Int64) -> [String] {
    let candidates = claudes.filter { c in
      now - c.lastJobSeen >= StopPolicy.capJobGraceMs && isQuiet(c) && c.facts.cards.allSatisfy(\.deferred)
        && c.facts.subagents.isEmpty && !c.openedLast && c.rank != nil && c.session.pause == nil
    }
    func key(_ c: Claude) -> (Int, Int64, Int64, String) {
      (c.rank ?? 0, c.facts.lastSeen(viewed: c.lastViewed), c.idleSince, c.id)
    }
    return candidates.sorted { key($0) < key($1) }.map(\.id)
  }

  /// How long a paused claude that sbd has not confirmed keeps running after sbd's start or its last hook, whichever
  /// came later. A turn sends a hook at least at the end of each tool call, so a claude that sends none for this long
  /// runs one long call that started while sbd was down, or no turn.
  public static let unconfirmedPauseMs: Int64 = 5 * 60_000

  /// Whether a paused session's claude is at a stopping point, where a stop loses no tool call that runs. When the
  /// facts can't show that no call runs, the stop waits, and Stop Now or `sb stop` stops claude at once.
  ///
  /// `confirmed` says whether the facts hold every call of this claude. It is true once this run of sbd, which
  /// started at `sinceStart`, launched the claude or got from it a SessionStart that starts a new claude. A main Stop
  /// that lists no running task that makes tool calls also confirms it, while the facts hold no subagent. Until then
  /// the facts can miss a call that started while sbd was down. Such a claude is due only when three things hold. No
  /// call in the facts is open, whether sbd folded its PreToolUse before or after its start. No main Stop since its
  /// start listed a running task that makes tool calls (`callerListedAt`). `unconfirmedPauseMs` passed since
  /// `sinceStart` and since its last hook at `lastHook`.
  ///
  /// A confirmed claude is at a stopping point when no call of the main session or a subagent is open, or when the
  /// only open call waits on the main session's open question. At `.toolBoundary` that is enough, because sbd denies
  /// each new call. At `.turnEnd` no new call is denied, so the main session's turn must have ended or wait on that
  /// question, no prompt that sbd sent may wait for its UserPromptSubmit, no subagent may have sent an event within
  /// `Attention.subagentQuietMs`, and the last main Stop must list no running task that makes tool calls. A `/clear`
  /// empties the facts' subagents while such a task runs. An open permission prompt does not excuse its call, because
  /// claude sends no hook when the user allows it in the terminal, and the tool then runs.
  public static func pauseStopDue(
    _ facts: SessionFacts, gate: PauseStopGate, confirmed: Bool, sinceStart: Int64, lastHook: Int64?, now: Int64
  ) -> Bool {
    let unpaired = facts.unpairedCall || !facts.unpairedAgents.isEmpty
    guard confirmed else {
      return (facts.callerListedAt ?? .min) < sinceStart && facts.openCalls.isEmpty && !unpaired
        && now - max(sinceStart, lastHook ?? sinceStart) >= unconfirmedPauseMs
    }
    // A question known only from its PermissionRequest carries no id, so it excuses no call.
    var running = facts.openCalls
    if let id = facts.openQuestion?.id, running[id]?.agent == nil { running[id] = nil }
    guard !unpaired, running.isEmpty else { return false }
    switch gate {
    case .toolBoundary:
      return true
    case .turnEnd:
      return (facts.openQuestion != nil || !facts.turnRunning) && facts.promptOnItsWaySince == nil
        && !facts.subagentsRunning(now: now) && facts.callerListedAt == nil
    }
  }
}

/// Where a paused session's claude may stop.
public enum PauseStopGate: Sendable {
  /// Between two tool calls. sbd denies each PreToolUse of the paused session, and claude waits on that answer.
  case toolBoundary
  /// Only once the turn ends. A host's PreToolUse hook doesn't wait on sbd's answer, and Codex ignores it.
  case turnEnd

  public init(host: String?, agent: Agent?) {
    self = host == nil && agent != .codex ? .toolBoundary : .turnEnd
  }
}
