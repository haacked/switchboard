import Foundation

/// The suggestion in a Manager conversation's header to end it, or the Operator chat's offer to start a new task.
public struct EndHint: Codable, Equatable, Sendable {
  public enum Reason: String, Codable, Sendable {
    /// Every session that the conversation spawned is Done or gone.
    case done
    /// The conversation's context reached the threshold.
    case context
    /// The Operator chat's task ended.
    case task
  }

  public var reason: Reason
  /// What the hint said. A dismissal hides the hint until its key changes: `done:<spawned sessions>`,
  /// `context:<tokens / threshold>`, or `task:<time the task ended>`.
  public var key: String
  public var text: String
  /// The context size, for the context reason only.
  public var tokens: Int?

  /// The key of the hint for the Operator chat's task that ended at `t`, the time of its `task-done` event.
  public static func taskKey(_ t: Int64) -> String { "task:\(t)" }

  /// What a hint offers to end.
  public enum Subject: Sendable {
    /// A Manager conversation. `spawned` maps each session that it spawned to its state, or to nil once sbd no longer
    /// holds it. `hasOwnItems` is true while it has waits, a pause condition, or schedules of its own.
    case conversation(spawned: [String: AttentionState?], hasOwnItems: Bool)
    /// The Operator chat's current task, with its end once the task is done.
    case task(TaskDone?)
  }

  /// The hint that `subject` shows, or nil. The done hint needs at least one spawned session, each of them
  /// Done or gone, and no items of the conversation's own. The task hint needs a finished task. The context hint
  /// needs `contextTokens` at or above `threshold`, which 0 turns off. When the done or task hint holds, the context
  /// hint does not show. No hint shows while a turn or a background job runs, while a message is on its way to the
  /// conversation, or while it needs the user. The hint that holds shows only when its key differs from `dismissed`.
  public static func evaluate(
    _ subject: Subject, inTurnOrJob: Bool, messageOnItsWay: Bool, needsMe: Bool, contextTokens: Int?, threshold: Int,
    dismissed: String?
  ) -> EndHint? {
    guard !inTurnOrJob, !messageOnItsWay, !needsMe else { return nil }
    let hint: EndHint
    switch subject {
    case .conversation(let spawned, let hasOwnItems)
    where !spawned.isEmpty && spawned.values.allSatisfy({ $0 == nil || $0 == .done }) && !hasOwnItems:
      hint = EndHint(
        reason: .done, key: "done:\(spawned.count)",
        text: "Every session this conversation started is done. End it to start fresh.")
    case .task(let done?):
      hint = EndHint(
        reason: .task, key: taskKey(done.t),
        text: "\(Wait.sentence(done.summary)) Type a follow-up, or start a new task.")
    default:
      guard threshold > 0, let tokens = contextTokens, tokens >= threshold else { return nil }
      let (noun, action) =
        if case .task = subject { ("task", "Start a new task.") } else { ("conversation", "End it to start fresh.") }
      hint = EndHint(
        reason: .context, key: "context:\(tokens / threshold)",
        text: "This \(noun)'s context is \(tokens / 1000)k tokens, and each turn re-reads it. \(action)",
        tokens: tokens)
    }
    return hint.key == dismissed ? nil : hint
  }
}
