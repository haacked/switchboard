import Foundation
import SwitchboardCore

/// The order of the user's actions. Each one takes its turn on `worker`. A Resume that can recreate a worktree can wait
/// minutes for `git worktree add`, so at its turn it leaves `worker`. A later action doesn't wait for it when
/// `Reach` shows that the action has nothing to do with the resumed session. An action on that session waits for the
/// Resume apart from `worker` too. Any other action waits on `worker`, so the actions after it also wait.
final class ActionOrder: @unchecked Sendable {
  /// What a request acts on.
  enum Reach: Equatable, Sendable {
    /// No session that a Resume can recreate a worktree for.
    case noSession
    /// One session and nothing else.
    case only(Target)
    /// Other sessions than the request names, or not known.
    case any
  }

  struct Target: Equatable, Sendable {
    var session: String
    /// The session's folder, or nil when it is on a host.
    var folder: String?
    /// Whether the request is a Resume that can recreate the folder.
    var recreates = false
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
    let earlier = left.filter { Self.meet(target, $0.target) }.compactMap(\.action)
    guard target.recreates || !earlier.isEmpty else { return body() }
    let action = BlockOperation(block: body)
    for operation in earlier { action.addDependency(operation) }
    left.append(Left(action: action, target: target))
    apart.addOperation(action)
  }

  /// Whether two actions are on one session, or one recreates the folder that the other's session is in. sbd refuses
  /// to start a session in a folder that it is recreating.
  private static func meet(_ a: Target, _ b: Target) -> Bool {
    a.session == b.session || (a.recreates && isInside(b.folder, a.folder))
      || (b.recreates && isInside(a.folder, b.folder))
  }

  /// Whether the folder is `root` or below it, as text or with the symlinks resolved, which is how sbd compares them.
  /// A folder that this can't place counts as inside.
  static func isInside(_ folder: String?, _ root: String?) -> Bool {
    guard let folder, let root else { return false }
    if isPath(folder, atOrBelow: root) { return true }
    guard let folder = place(folder), let root = place(root) else { return true }
    return isPath(folder, atOrBelow: root)
  }

  /// The path with its symlinks resolved, in lower case, because the volume can't say how it spells a name that is
  /// gone. It is nil when the path isn't absolute or goes through a symlink whose target is gone.
  private static func place(_ path: String) -> String? {
    guard path.hasPrefix("/") else { return nil }
    var rest = path
    var gone: [String] = []
    while true {
      if let real = realPath(rest) {
        return gone.reduce(real) { ($0 as NSString).appendingPathComponent($1) }.lowercased()
      }
      let link = try? FileManager.default.destinationOfSymbolicLink(atPath: rest)
      guard rest != "/", link == nil else { return nil }
      gone.insert((rest as NSString).lastPathComponent, at: 0)
      rest = (rest as NSString).deletingLastPathComponent
    }
  }
}

extension ActionOrder.Reach {
  /// The requests whose handler in sbd acts only on the session in `args`, except in the cases that `staysInSession`
  /// excludes. A request in neither list waits for every Resume.
  private static let onOneSession: Set<String> = [
    "send", "stop", "resume", "open", "pause", "pause-reminder", "pause-keep-waiting", "ack", "highlight", "shell",
    "brief", ChatActivity.readEvent, "note", "resolve-note", "link-open", "decision-answer", "choose", "answer",
  ]

  /// The requests that read or change no session with a worktree. A chat or a Manager conversation has none.
  private static let onNoSession: Set<String> = [
    "repos", "chat", "manager", "operator", "group-describe", "group-describe-approve",
  ]

  init(_ op: String, _ args: [String: JSON], sessions: [SessionSummary]) {
    if Self.onNoSession.contains(op) {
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
        recreates: op == "resume" && local && session.repo != nil && session.kind == .work))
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
