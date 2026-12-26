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
  /// changes how they run, so opening a project's chat doesn't wait for a member's Resume.
  nonisolated static func targets(_ op: String, _ args: [String: JSON], sessions: [SessionSummary]) -> Set<String> {
    if op == "account-move", args["sessions"] == nil { return Set(sessions.map(\.id)) }
    var ids = Set(["sessions", "targets"].flatMap { args[$0]?.strings ?? [] })
    if let session = args["session"]?.string { ids.insert(session) }
    if let group = args["group"]?.string {
      ids.insert(group)
      if ["pause", "resume", "group-account"].contains(op) {
        ids.formUnion(sessions.filter { $0.group == group }.map(\.id))
      }
    }
    return ids
  }

  /// Whether the request is a Resume of one session. A project's Resume never recreates a worktree.
  nonisolated static func isSlow(_ op: String, _ args: [String: JSON]) -> Bool {
    op == "resume" && args["session"] != nil
  }
}
