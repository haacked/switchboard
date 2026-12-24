import Foundation

/// Who paused a session, why, and what resumes it. While a session has one, sbd starts no claude for it and
/// pastes nothing into it. Every message waits in its queue until the resume.
public struct Pause: Codable, Equatable, Sendable {
  /// The session that paused another, as it was at the pause, so that the label outlives it.
  public struct Pauser: Codable, Equatable, Sendable {
    public var id: String
    /// The session's name. For a group chat, it is the group's name.
    public var name: String
    public var kind: SessionKind
    /// A group chat's own name. It is nil for a chat with its group's default name and for every other kind.
    public var conversation: String?

    public init(id: String, name: String, kind: SessionKind, conversation: String? = nil) {
      self.id = id
      self.name = name
      self.kind = kind
      self.conversation = conversation
    }

    enum CodingKeys: String, CodingKey { case id, name, kind, conversation, operatorChat }

    public init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      id = try c.decode(String.self, forKey: .id)
      name = try c.decode(String.self, forKey: .name)
      kind = try c.decode(SessionKind.self, forKey: .kind)
      conversation = try c.decodeIfPresent(String.self, forKey: .conversation)
      if try c.decodeIfPresent(Bool.self, forKey: .operatorChat) == true { kind = .operatorChat }
    }

    /// An sbd from before the Operator chat can't decode the chat's kind and would fail to load every session. So the
    /// chat is stored as a Manager conversation with `operatorChat` set, which that sbd reads as a Manager pause.
    public func encode(to encoder: any Encoder) throws {
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode(id, forKey: .id)
      try c.encode(name, forKey: .name)
      try c.encode(kind == .operatorChat ? .manager : kind, forKey: .kind)
      try c.encodeIfPresent(conversation, forKey: .conversation)
      if kind == .operatorChat { try c.encode(true, forKey: .operatorChat) }
    }
  }

  public var by: Author
  /// The session whose Claude paused this one, or nil when the user paused it or sbd doesn't know the session.
  public var from: Pauser?
  /// True when the session paused itself. A pause doesn't know its own session, so `from` can't tell.
  public var itself: Bool?
  public var reason: String?
  /// When the session was first paused, in ms since the epoch. A second pause keeps it.
  public var since: Int64
  /// The condition that resumes the session on its own.
  public var until: Wait?
  /// The message that the resume sends, verbatim, unless the resume names its own.
  public var message: String?
  /// When the pause moves the session to Needs you, in ms since the epoch. The session stays paused.
  public var remindAt: Int64?
  /// The duration that the user gave for the reminder, in ms. It is nil when the user gave a time.
  public var remindAfter: Int64?
  /// The reply that sbd found in the thread of a Slack condition. The session stays paused.
  public var answer: Answer?

  /// A reply in a Slack condition's thread, from someone who is neither you nor a bot.
  public struct Answer: Codable, Equatable, Sendable {
    public var ts: String
    public var user: String
    public var name: String
    /// The reply's link, which only `LinkTarget.slackReplyURL` builds.
    public var link: String
    /// False when sbd surfaced the reply without a judgment that it answers the question.
    public var judged: Bool
    /// Why the reply counts as the answer, in one line.
    public var note: String?

    public init(ts: String, user: String, name: String, link: String, judged: Bool, note: String? = nil) {
      self.ts = ts
      self.user = user
      self.name = name
      self.link = link
      self.judged = judged
      self.note = note
    }

    /// "<name> answered in Slack: <link>", or for a reply that sbd surfaced without a judgment, "<name> replied in
    /// Slack, and sbd couldn't check whether it answers: <link>". It leaves out `note`, because sbd copies this line
    /// into events, digests, and the resume message, which a remote host can read.
    public var line: String {
      let action = judged ? "answered in Slack" : "replied in Slack, and sbd couldn't check whether it answers"
      return Wait.slackReplyLine(name: name, action: action, link: link)
    }

    /// The answer without its note. The note is the Slack judge's sentence, or the error of its failed call, which
    /// can quote claude's output. The judge reads Slack with this Mac's login, and a session on a host can name the
    /// thread and the question in a card's `pause` option. The note could then tell the host what a private reply
    /// says.
    public var withoutJudgeNote: Answer {
      var answer = self
      answer.note = nil
      return answer
    }
  }

  /// The longest reason, in characters.
  public static let reasonLimit = 280

  public init(
    by: Author, from: Pauser? = nil, itself: Bool? = nil, reason: String? = nil, since: Int64, until: Wait? = nil,
    message: String? = nil, remindAt: Int64? = nil, remindAfter: Int64? = nil
  ) {
    self.by = by
    self.from = from
    self.itself = itself
    self.reason = reason
    self.since = since
    self.until = until
    self.message = message
    self.remindAt = remindAt
    self.remindAfter = remindAfter
  }

  /// "itself" for a session that paused itself, else "you", "Manager", "Follow-through", "Operator", "the <group> chat"
  /// with the chat's own name after it, a work session's name, or "Claude" when no session is known.
  public var byText: String {
    if itself == true { return "itself" }
    guard by == .claude else { return "you" }
    guard let from else { return "Claude" }
    switch from.kind {
    case .manager: return "Manager"
    case .operator: return Manager.operatorName
    case .operatorChat: return Manager.operatorChatName
    case .chat: return "the \(Chat.title(group: from.name, name: from.conversation))"
    case .work: return from.name
    }
  }

  /// "Paused by <who>", then the reason, the condition, and the reminder.
  public var line: String { "Paused by \(byText)\(detail)" }

  /// The part of `line` after who paused: ": <reason>", "; resumes when <condition>", and "; reminds you at
  /// <time>", each when set.
  public var detail: String {
    reasonAndCondition + (remindAt.map { "; reminds you at \(Wait.formatTime($0))" } ?? "")
  }

  private var reasonAndCondition: String {
    let condition = until.map { until in
      until.kind.surfacesAnswer
        ? "; waits for an answer in \(until.replyThread?.title ?? "a Slack thread")"
        : "; resumes when \(Pause.condition(until))"
    }
    return reasonText + (condition ?? "")
  }

  /// ": <reason>", or nothing without a reason.
  private var reasonText: String { reason.map { ": \($0)" } ?? "" }

  /// Why the pause needs you at `now`, or nil while it waits. An answer outranks the reminder.
  public func due(now: Int64) -> PauseDue? {
    if answer != nil { return .answer }
    guard let remindAt, remindAt <= now else { return nil }
    return .reminder
  }

  /// The line that the verdict and the Board card show at `now`: the answer or the reminder once the pause is due,
  /// else `line`. Each names only fixed values, because `Verdict ==` compares the reason, and a reason that changed
  /// on each tick would read as a new verdict.
  public func line(now: Int64) -> String { line(due: due(now: now)) }

  /// The line for `due`, the value that `due(now:)` gave. The Board card and the app take it from sbd's verdict.
  public func line(due: PauseDue?) -> String {
    switch due {
    case .answer:
      return "\(answer?.line ?? "") (paused by \(byText)\(reasonText))"
    case .reminder:
      let when = remindAfter.map { "after \(Pause.interval($0))" } ?? "at \(Wait.formatTime(remindAt ?? 0))"
      let what = until?.kind.surfacesAnswer == true ? "no answer" : "still paused"
      return "Reminder: \(what) \(when): paused by \(byText)\(reasonAndCondition)"
    case nil:
      return line
    }
  }

  /// `ms` in the largest unit that holds it whole, such as "5d", "36h", or "90s". `Wait.durationMs` reads one unit,
  /// so a duration that the user gave comes back as it was written, or in a larger unit.
  public static func interval(_ ms: Int64) -> String {
    let units: [(String, Int64)] = [("d", Attention.dayMs), ("h", 3_600_000), ("m", 60_000), ("s", 1000)]
    guard let (unit, size) = units.first(where: { ms >= $0.1 && ms % $0.1 == 0 }) else { return compactDuration(ms) }
    return "\(ms / size)\(unit)"
  }

  /// Reads the reminder time that `flag` gives, as `Wait.parseTime` reads it on sbd's clock: the time, and the
  /// duration when the text is one. It refuses a time that has passed, and a time at or after the time that
  /// `until` resumes the session.
  public static func parseReminder(_ text: String, flag: String, until: Wait?, now: Int64) throws -> (
    at: Int64, after: Int64?
  ) {
    guard let at = try Wait.parseFutureTime(text, now: now, name: "\(flag) \(text)") else {
      throw APIError("can't read \(flag) \(text). Use a duration such as 5d or a time such as 2026-11-15 09:00")
    }
    if let until, until.kind == .date, let resume = until.until, resume <= at {
      throw APIError(
        "the pause resumes at \(Wait.formatTime(resume)), before the reminder at \(Wait.formatTime(at))")
    }
    return (at, Wait.durationMs(text.trimmingCharacters(in: .whitespaces)))
  }

  /// "#123 merges", "<name> reaches <State>", or "at 2026-11-15 09:00".
  static func condition(_ until: Wait) -> String {
    switch until.kind {
    case .merge: return "\(until.pr?.text ?? "the session's PR") merges"
    case .session: return "\(until.session?.name ?? "another session") reaches \((until.state ?? .done).title)"
    case .date: return "at " + (until.until.map { Wait.formatTime($0) } ?? "a date")
    default: return until.summary
    }
  }

  /// The note that a woken session's Inbox title and reason line carry, such as "paused, woke: CI failed".
  static func wakeNote(_ why: String) -> String { "paused, woke: \(why)" }

  /// The reason of sbd's deny of a paused session's PreToolUse, which claude reads.
  public static let toolDenial =
    "This session is paused in Switchboard, so no tool call runs until it resumes. End your turn now without another tool call."

  /// Why sbd delivers nothing to the session on its own, or nil when it isn't paused. A session marked done
  /// keeps its pause, so it keeps the blocker too.
  public static func blocker(_ session: Session) -> String? {
    session.pause.map { "paused by \($0.byText)" }
  }

  /// The pause with its answer's `withoutJudgeNote`.
  public var withoutJudgeNote: Pause {
    var pause = self
    pause.answer = answer?.withoutJudgeNote
    return pause
  }

  /// The message that the resume sends: `override` verbatim, else the stored message verbatim, else
  /// `defaultMessage`. `outcome` says why the session resumes, such as "#123 merged". Without one, the answer that
  /// sbd found in Slack says why.
  public func resumeText(outcome: String?, override: String?) -> String {
    override ?? message ?? defaultMessage(outcome: outcome ?? answer?.line)
  }

  private func defaultMessage(outcome: String?) -> String {
    let why = reason.map { " (\($0))" } ?? ""
    let because = outcome.map { " You resume because \(Wait.sentence($0))" } ?? ""
    let what = itself == true ? "You paused yourself" : "You were paused by \(byText)"
    return "Switchboard: \(what)\(why).\(because) Continue where you left off."
  }

  /// Reads the `--until` condition as the `wait` request that builds it. `session:<ref>[=<state>]` is a `session`
  /// wait. A Slack message link of a thread or a reply is a `reply` wait. A PR (`pr:123`, `#123`, `owner/name#123`,
  /// or a PR URL) is a `merge` wait. A time that `Wait.parseTime` reads is a `date` wait. `makeWait` then checks the
  /// state, the session, and that the time hasn't passed.
  public static func parseUntil(_ text: String, now: Int64) throws -> WaitRequest {
    let text = text.trimmingCharacters(in: .whitespaces)
    let forms =
      "Use a time such as 2h or 2026-11-15 09:00, a PR such as #123, a Slack thread link, or session:<name>[=<state>]"
    guard !text.isEmpty else { throw APIError("--until needs a condition. \(forms)") }
    // Wait.PullRequest reads a bare number as a PR, so this refusal comes first.
    if text.allSatisfy({ $0.isASCII && $0.isNumber }) {
      throw APIError("--until \(text) could be a PR or a time. Write #\(text) for a PR or \(text)m for minutes")
    }
    if text.hasPrefix("session:") {
      let rest = text.dropFirst("session:".count)
      let parts = rest.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard let ref = parts.first, !ref.isEmpty else {
        throw APIError("--until \(text) needs a session after session:")
      }
      return WaitRequest(
        kind: Wait.Kind.session.rawValue, target: String(ref), state: parts.dropFirst().first.map(String.init))
    }
    if SlackThreadRef.link(text) != nil { return WaitRequest(kind: Wait.Kind.reply.rawValue, target: text) }
    let url = URL(string: text).flatMap(\.scheme).map { ["http", "https"].contains($0.lowercased()) } ?? false
    if text.hasPrefix("pr:") || text.contains("#") || url {
      guard Wait.PullRequest(parsing: text) != nil else { throw APIError("--until \(text) isn't a PR. \(forms)") }
      return WaitRequest(kind: Wait.Kind.merge.rawValue, target: text)
    }
    guard Wait.parseTime(text, now: now) != nil else { throw APIError("can't read --until \(text). \(forms)") }
    return WaitRequest(kind: Wait.Kind.date.rawValue, until: text)
  }

  /// The reason on one line, or nil when nothing remains. It refuses text over `reasonLimit`.
  public static func cleanReason(_ text: String?) throws -> String? {
    try SessionGroup.cleanLine(text, limit: reasonLimit, noun: "a pause reason")
  }
}

extension Wait.Kind {
  /// Whether a pause condition of this kind never resumes the session. When it is met, sbd sets the pause's answer
  /// and the session moves to Needs you. Only a Slack thread's condition does this.
  public var surfacesAnswer: Bool { self == .reply }
}

extension WaitRequest {
  /// Whether the condition that the request builds is one whose kind `surfacesAnswer`.
  public var surfacesAnswer: Bool { kind.flatMap(Wait.Kind.init(rawValue:))?.surfacesAnswer == true }
}

/// Why a paused session needs you while it stays paused.
public enum PauseDue: String, Codable, Equatable, Sendable {
  /// The reminder's time came.
  case reminder
  /// sbd found an answer in the thread of the Slack condition.
  case answer
}

extension Session {
  /// The open waits, then the pause condition. A resolver checks the condition as it checks a wait.
  public var resolvableWaits: [Wait] {
    guard let until = pause?.until else { return waits ?? [] }
    return (waits ?? []) + [until]
  }

  /// The items that ending the session as a Manager conversation drops.
  public var ownItems: [OwnItem] { OwnItem.list(waits: waits ?? [], pause: pause, schedules: allSchedules) }
}

extension SessionSummary {
  /// The items that ending the conversation drops.
  public var ownItems: [OwnItem] { OwnItem.list(waits: waits, pause: pause, schedules: allSchedules) }

  /// When a paused session's agent still runs, when it stops: "stops after the current tool call", or "stops when
  /// its turn ends" on a host or for Codex. Nil for a session that isn't paused or whose agent doesn't run.
  public var pauseStopNote: String? {
    guard pause != nil, claudePid != nil else { return nil }
    switch PauseStopGate(host: host, agent: agent) {
    case .toolBoundary: return "stops after the current tool call"
    case .turnEnd: return "stops when its turn ends"
    }
  }
}

/// One of a Manager conversation's own waits, its pause condition, or one of its schedules. Ending the
/// conversation drops it, so sbd refuses the end until the request names its id.
public struct OwnItem: Equatable, Sendable {
  public var id: String
  public var line: String

  /// The waits, then the pause condition, then the schedules.
  static func list(waits: [Wait], pause: Pause?, schedules: [Schedule]) -> [OwnItem] {
    let condition = pause.flatMap { p in p.until.map { OwnItem(id: $0.id, line: p.endLine) } }
    return waits.map { OwnItem(id: $0.id, line: $0.line) } + (condition.map { [$0] } ?? [])
      + schedules.map { OwnItem(id: $0.id, line: "Loop: \(oneLine($0.prompt))") }
  }
}

extension Pause {
  /// The pause's line, then the message that the resume would send.
  public var endLine: String { line + (message.map { ". The resume would send: \(oneLine($0))" } ?? "") }
}

/// A session as a group pause or resume sees it. sbd decides each member's row with this rule, and the app shows
/// Pause All and Resume All with it.
public protocol GroupPauseMember {
  var kind: SessionKind { get }
  var runsClaude: Bool { get }
  /// True when `sb done` or the app marked the session done. A merged PR alone doesn't mark it.
  var markedDone: Bool { get }
  var pause: Pause? { get }
  var atTurnEnd: Box<TurnEndAction>? { get }
}

extension Session: GroupPauseMember {
  public var markedDone: Bool { done }
}

extension SessionSummary: GroupPauseMember {}

extension GroupPauseMember {
  /// Whether the pause is in effect. A session marked done keeps its pause, but shows in Done.
  public var isPausedNotDone: Bool { pause != nil && !markedDone }

  /// The row that a group pause gives the member without pausing it, or nil when it pauses the member. It skips a
  /// member that hasn't started or is marked done.
  /// It keeps the pause that a member already has.
  public var groupPauseSkip: PauseRow.Result? {
    if !runsClaude || markedDone { return .skipped }
    return pause == nil ? nil : .alreadyPaused
  }

  /// The row that a group resume gives the member without resuming it, or nil when it resumes the member or cancels
  /// the pause that the member asked for.
  public var groupResumeSkip: PauseRow.Result? { pause == nil && pendingPause == nil ? .skipped : nil }
}

extension Sequence where Element: GroupPauseMember {
  /// The members that a group pause or resume gives a row. A Manager conversation or a group chat gets none.
  public var workMembers: [Element] { filter { $0.kind == .work } }
}

/// sbd's answer to a `pause` or `resume` request that names a group: one row for each session in the group.
public struct PauseReport: Codable, Equatable, Sendable {
  public var group: String
  public var name: String
  public var sessions: [PauseRow]

  public init(group: String, name: String, sessions: [PauseRow]) {
    self.group = group
    self.name = name
    self.sessions = sessions
  }
}

/// What a group pause or resume did to one session of the group.
public struct PauseRow: Codable, Equatable, Sendable {
  public enum Result: String, Codable, Sendable {
    case paused
    /// A group pause keeps the pause that the session already had.
    case alreadyPaused = "already_paused"
    /// A pause skips a session that hasn't started or is marked done. A resume skips a session that isn't paused.
    case skipped
    case resumed
    case failed
    /// The session that asked for the group pause pauses once its turn ends.
    case atTurnEnd = "at_turn_end"
  }

  public var session: String
  public var name: String
  public var result: Result
  public var error: String?

  public init(session: String, name: String, result: Result, error: String? = nil) {
    self.session = session
    self.name = name
    self.result = result
    self.error = error
  }
}
