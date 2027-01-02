import Foundation

/// What sbd watches for while a session is paused, from its last `paused` event until its `unpaused` event.
public struct PauseWatch: Codable, Equatable, Sendable {
  /// What made the session show its own state again while it stays paused.
  struct Wake: Codable, Equatable, Sendable {
    var why: WakeReason
    /// The time of the event that woke the session, in ms since the epoch.
    var at: Int64
    /// The tool_use_id of the AskUserQuestion call whose PreToolUse woke the session, "" for a call without an id, or
    /// nil when something else woke it. The deny of that call ends the wake.
    var question: String?
  }

  /// The prompts that no longer keep the session woken: the ones that were open at the pause, that the user
  /// acknowledged, or that the user refused in the terminal.
  var settled = OpenPrompts()
  /// Nil while the pause hides the session.
  var wake: Wake?
  /// Whether the pause denied a tool call, which makes claude end its turn. A second pause without a resume keeps it.
  public internal(set) var deniedCall = false

  /// Why the session woke, or nil while the pause hides it.
  public var woke: String? { wake?.why.rawValue }
  public var wokeAt: Int64? { wake?.at }

  /// The watch without a wake that came from the PR.
  public var withoutGitHub: PauseWatch {
    var out = self
    if wake?.why.fromGitHub == true { out.wake = nil }
    return out
  }
}

/// Why a paused session woke. The raw value is the text that the wake's note shows.
enum WakeReason: String, Codable, Sendable {
  case newPrompt = "a new prompt"
  case ciFailed = "CI failed"
  case merged = "the PR merged"

  /// Whether sbd learned the reason from GitHub, which a host may not see.
  var fromGitHub: Bool {
    switch self {
    case .newPrompt: false
    case .ciFailed, .merged: true
    }
  }
}

/// The facts that can wake a paused session, read before an event so that the facts after it show what the event
/// changed.
struct WakeTriggers {
  var prompts: OpenPrompts
  var ciFailed: Bool
  var merged: Bool

  init(_ facts: SessionFacts) {
    prompts = facts.openPrompts
    ciFailed = facts.pr?.ciFailed == true
    merged = facts.pr?.state == .merged
  }

  /// Why the facts in `after` wake the session, or nil when they don't. When two rules hold, the first one names the
  /// wake.
  func wake(after: WakeTriggers) -> WakeReason? {
    if after.prompts.opened(since: prompts) { return .newPrompt }
    if after.ciFailed && !ciFailed { return .ciFailed }
    if after.merged && !merged { return .merged }
    return nil
  }
}

extension SessionFacts {
  /// The kinds that end a wake once no prompt is unanswered, besides an event that moves `lastTouched`. Each one can
  /// mean that the user acted on the session.
  static let wakeClearingKinds: Set = ["dialog_closed", "card_closed", "ack"]

  /// The kinds that show that the prompt was answered: its call finished, or its card got a decision. They end only the
  /// wake of a new prompt, because a call can finish while nobody has seen a CI failure or a merge.
  private static let promptAnsweredKinds: Set = [
    "PostToolUse", "PostToolUseFailure", "send_decided", "mcp_decided", "script_decided", "local_start_decided",
    "trust_closed", "account_closed", "servers_closed",
  ]

  /// Folds the pause events, and wakes a paused session on an event after which `before.wake(after:)` names a reason.
  /// The first reason stays until someone acts on the session. A prompt that opened during the pause then still keeps
  /// it woken until the user answers or acknowledges that prompt. A later event can wake it again. `before` is nil
  /// unless the session was paused and had not woken before the event. `touchedBefore` is `lastTouched` before the
  /// event.
  mutating func applyPauseWake(_ event: Event, before: WakeTriggers?, touchedBefore: Int64) {
    switch event.kind {
    case "paused":
      pauseWatch = Box(PauseWatch(settled: openPrompts, deniedCall: pauseWatch?.value.deniedCall == true))
    case "unpaused":
      pauseWatch = nil
    default:
      guard var watch = pauseWatch?.value else { return }
      if event.kind == "pause-denied" {
        watch.deniedCall = true
        pauseWatch = Box(watch)
      }
      if let before {
        guard let why = before.wake(after: WakeTriggers(self)) else { return }
        let question = event.kind == "PreToolUse" ? event.data["tool_use_id"]?.string ?? "" : nil
        watch.wake = .init(why: why, at: event.t, question: question)
        // The wake raises a new item, whose reason can repeat the acknowledged one.
        acknowledgment = nil
      } else {
        guard let wake = watch.wake, canEndWake(event, wake, touchedBefore: touchedBefore) else { return }
        let open = openPrompts
        if event.kind == "ack" {
          watch.settled = open
        } else if event.kind == "dialog_closed" {
          // No and Escape leave the prompt in the facts until the turn ends.
          watch.settled.permission = open.permission
          watch.settled.question = open.question
        }
        if !open.opened(since: watch.settled) {
          watch.wake = nil
        } else if wake.why != .newPrompt {
          watch.wake = .init(why: .newPrompt, at: event.t)
        }
      }
      pauseWatch = Box(watch)
    }
  }

  /// Whether the event ends the wake when no prompt from the pause is unanswered.
  private func canEndWake(_ event: Event, _ wake: PauseWatch.Wake, touchedBefore: Int64) -> Bool {
    if lastTouched != touchedBefore || SessionFacts.wakeClearingKinds.contains(event.kind) { return true }
    // sbd folds a PreToolUse before the pause denies it, and the user never sees a denied question.
    if event.kind == "pause-denied" { return wake.question == event.data["tool_use_id"]?.string ?? "" }
    return wake.why == .newPrompt && !event.fromSubagent && SessionFacts.promptAnsweredKinds.contains(event.kind)
  }
}

extension Attention {
  /// Whether a paused session shows its unpaused verdict because it woke. A due pause keeps its own verdict, because
  /// its line says what to do. `verdict` is the one that `evaluate` gave.
  public static func pauseWoke(_ session: Session, _ facts: SessionFacts, _ verdict: Verdict) -> Bool {
    session.isPausedNotDone && verdict.pauseDue == nil && facts.pauseWatch?.woke != nil
  }

  /// The pause layer of `shown`. A paused session that woke shows `base`, its unpaused verdict, whatever its state,
  /// with the reason that it woke. `base` is nil unless `pauseWoke` holds.
  static func pauseWoken(_ verdict: Verdict, base: Verdict?, _ facts: SessionFacts) -> Verdict {
    guard var out = base else { return verdict }
    out.pauseWake = facts.pauseWatch?.woke
    return out
  }
}
