import Foundation
import SwitchboardCore

/// The order of the user's actions. Each one takes its turn on `worker`. A Resume that can recreate a worktree can wait
/// minutes for `git worktree add`, so at its turn it leaves `worker`. A later action doesn't wait for it when
/// `Reach` shows that the action has nothing to do with the resumed session. An action that `waits` for one that
/// left `worker` leaves `worker` too, and sbd gets the actions that left in the user's order. Any other action waits
/// on `worker`, so the actions after it also wait.
final class ActionOrder: @unchecked Sendable {
  /// What a request acts on.
  enum Reach: Equatable, Sendable {
    /// No session that a Resume can recreate a worktree for.
    case noSession
    /// One session and nothing else, or the operator in its place when the target says so.
    case only(Target)
    /// Other sessions than the request names, or not known.
    case any
  }

  struct Target: Equatable, Sendable {
    var session: String
    /// The session's folder, or nil when it is on a host.
    var folder: String?
    /// Whether the request is a Resume that can recreate the session's worktree.
    var recreates = false
    /// Whether sbd can run the request on the operator in place of the session.
    var orOperator = false
  }

  /// An action that left `worker`. The reference is weak, because an operation that ended still holds its request,
  /// which can carry a message's images.
  private struct Left {
    weak var action: Operation?
    var target: Target
  }

  private let worker: DispatchQueue
  private let apart = OperationQueue()
  /// Only code on `worker` uses it.
  private var left: [Left] = []

  init(worker: DispatchQueue) {
    self.worker = worker
    apart.qualityOfService = .userInitiated
  }

  func run(_ reach: Reach, _ body: @escaping @Sendable () -> Void) {
    worker.async { [self] in
      switch reach {
      case .noSession: body()
      case .only(let target): run(target, body)
      case .any:
        apart.waitUntilAllOperationsAreFinished()
        body()
      }
    }
  }

  private func run(_ target: Target, _ body: @escaping @Sendable () -> Void) {
    left.removeAll { $0.action?.isFinished ?? true }
    guard target.recreates || left.contains(where: { Self.waits(target, for: $0.target) }) else { return body() }
    let action = BlockOperation(block: body)
    // The action also waits for each earlier one that waits, so sbd gets the two in the user's order.
    for earlier in left where !earlier.target.recreates || Self.waits(target, for: earlier.target) {
      if let operation = earlier.action { action.addDependency(operation) }
    }
    left.append(Left(action: action, target: target))
    apart.addOperation(action)
  }

  /// Whether sbd must get the action after an earlier one that left `worker`. A Resume that recreates a worktree waits
  /// for every earlier one, because the app can't tell whether two Resumes ask one repository for the same branch.
  /// Two actions on one session wait in order. An action on a session in a folder that a Resume recreates waits for
  /// the Resume, because sbd refuses to start a session there. An action that sbd can run on the operator waits for
  /// every action that isn't such a Resume, and every later action waits for it.
  private static func waits(_ action: Target, for earlier: Target) -> Bool {
    if action.recreates || action.session == earlier.session { return true }
    if earlier.recreates { return isInside(action.folder, earlier.folder) }
    return action.orOperator || earlier.orOperator
  }

  /// Whether the folder is `root` or below it, as sbd compares them. A folder that the app can't read counts as
  /// inside.
  static func isInside(_ folder: String?, _ root: String?) -> Bool {
    guard let folder, let root else { return false }
    return folder.isEmpty || root.isEmpty || isFolderPath(folder, atOrInside: root, unreadIsInside: true)
  }
}

extension ActionOrder.Reach {
  /// The requests whose handler in sbd acts only on the session in `args`, except in the cases that `staysInSession`
  /// excludes. Any other request except `repos` waits for every Resume.
  private static let onOneSession: Set<String> = [
    "send", "stop", "resume", "open", "pause", "pause-reminder", "pause-keep-waiting", "ack", "highlight", "shell",
    "brief", ChatActivity.readEvent, "note", "resolve-note", "link-open", "decision-answer", "choose", "answer",
  ]

  init(_ op: String, _ args: [String: JSON], sessions: [SessionSummary]) {
    // It reads the list of repositories and no session.
    if op == "repos" {
      self = .noSession
      return
    }
    guard Self.onOneSession.contains(op), let session = sessions.first(where: { $0.id == args["session"]?.string }),
      Self.staysInSession(op, args, session)
    else {
      self = .any
      return
    }
    let local = session.host == nil
    self = .only(
      ActionOrder.Target(
        session: session.id, folder: local ? session.cwd : nil,
        // sbd recreates only a worktree that it made on this Mac, and only such a session has a `repo`.
        recreates: op == "resume" && local && session.kind == .work && session.repo != nil,
        // sbd closes the operator's question when the session's item is one by then, and the request names no item.
        orOperator: op == "ack"))
  }

  /// The choices on an Inbox item that act only on the item's session. Done can remove the session's worktree. Allow and
  /// Deny can answer a card that acts on other sessions.
  private static let sessionChoices: Set<TriageAction> = [
    .send, .reply, .dismiss, .answer, .evaluateThreads, .addressThreads,
  ]

  /// Whether a request in `onOneSession` acts only on that session. An answer to the operator's question, or an ack of
  /// it, goes to the operator. A card can send a message to other sessions or change another session's schedule.
  private static func staysInSession(_ op: String, _ args: [String: JSON], _ session: SessionSummary) -> Bool {
    let onReport = session.triage?.source == .report || args["ref"]?.string.map(Triage.isReportRef) == true
    switch op {
    case "ack": return !onReport
    case "choose":
      if onReport { return false }
      // A reply with several picks names no action.
      guard let action = args["action"]?.string else { return args["options"] != nil }
      return TriageAction(rawValue: action).map(sessionChoices.contains) ?? false
    case "answer":
      let card = session.cards.first { .number(Double($0.id)) == args["card"] }
      return card.map { [.permission, .question].contains($0.kind) } ?? false
    default: return true
    }
  }
}
