import Foundation
import SwitchboardCore

/// The order of the user's actions. An action runs on `worker`, one at a time, unless it is a Resume of one session,
/// which can wait minutes for `git worktree add`. A Resume leaves `worker` so that actions on other sessions don't
/// wait for it. A later action on the same session leaves `worker` too, and waits for the Resume there.
@MainActor
final class ActionOrder {
  private let worker: DispatchQueue
  private let apart = OperationQueue()
  private var left: [Left] = []

  /// An action that left `worker`, with the ids that it acts on. The reference is weak, because an operation that ended
  /// still holds its request, which can carry a message's images.
  private struct Left {
    weak var action: Operation?
    var targets: Set<String>
  }

  init(worker: DispatchQueue) {
    self.worker = worker
    apart.qualityOfService = .userInitiated
  }

  /// Runs `body` after every earlier action that acts on one of `targets`. With `slow`, later actions on other targets
  /// don't wait for it.
  func run(on targets: Set<String>, slow: Bool, _ body: @escaping @Sendable () -> Void) {
    left.removeAll { $0.action?.isFinished ?? true }
    let earlier = left.filter { !$0.targets.isDisjoint(with: targets) }.compactMap(\.action)
    guard slow || !earlier.isEmpty else { return worker.async(execute: body) }
    let action = BlockOperation(block: body)
    for operation in earlier { action.addDependency(operation) }
    left.append(Left(action: action, targets: targets))
    // The action also waits for every action that is on `worker` now.
    worker.async { [apart] in apart.addOperation(action) }
  }

  /// The ids of the sessions and the project that a request acts on. A project's members count only for a request that
  /// changes how they run, so opening a project's chat doesn't wait for a member's Resume. A Resume also counts the
  /// sessions that share its worktree, because sbd refuses to start them while it recreates the folder.
  nonisolated static func targets(_ op: String, _ args: [String: JSON], sessions: [SessionSummary]) -> Set<String> {
    if op == "account-move", args["sessions"] == nil { return Set(sessions.map(\.id)) }
    var ids = Set(["sessions", "targets"].flatMap { args[$0]?.strings ?? [] })
    if let session = args["session"]?.string { ids.insert(session) }
    if isSlow(op, args), let resumed = sessions.first(where: { $0.id == args["session"]?.string }) {
      ids.formUnion(sessions.filter { isInWorktree($0, of: resumed) }.map(\.id))
    }
    if op == "group-move" {
      for session in sessions where ids.contains(session.id) {
        if let source = session.group { ids.insert(membership(session.id, in: source)) }
      }
    }
    if let group = args["group"]?.string {
      ids.insert(group)
      if ["pause", "resume", "group-account"].contains(op) {
        ids.formUnion(sessions.filter { $0.group == group }.map(\.id))
        ids.formUnion(sessions.map { membership($0.id, in: group) })
      }
    }
    return ids
  }

  /// Stands for a session's place in a project. A move out of a project carries it, and so does an action on all of the
  /// project's members. That action then waits for the move, because sbd still counts the session as a member. Moves
  /// of two sessions don't wait for each other.
  private nonisolated static func membership(_ session: String, in group: String) -> String { "\(session) in \(group)" }

  /// Whether `session` runs at or below the folder of the worktree that a Resume of `resumed` can recreate. sbd
  /// recreates only a worktree on this Mac that it made, and such a session has a `repo`.
  private nonisolated static func isInWorktree(_ session: SessionSummary, of resumed: SessionSummary) -> Bool {
    guard resumed.repo != nil, resumed.host == nil, session.host == nil, !resumed.cwd.isEmpty else { return false }
    return session.cwd == resumed.cwd || session.cwd.hasPrefix(resumed.cwd + "/")
  }

  /// Whether the request is a Resume of one session. A project's Resume never recreates a worktree.
  nonisolated static func isSlow(_ op: String, _ args: [String: JSON]) -> Bool {
    op == "resume" && args["session"] != nil
  }
}
