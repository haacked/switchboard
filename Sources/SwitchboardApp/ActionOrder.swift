import Foundation
import SwitchboardCore

/// The order of the user's actions. Each one takes its turn on `worker`. A slow one can wait minutes for git to make or
/// remove a worktree, so at its turn it leaves `worker`. A later action doesn't wait for it when `Reach` shows that the
/// two have nothing to do with each other. An action that `waits` for one that left `worker` leaves `worker` too, and
/// sbd gets the actions that left in the user's order. Any other action waits on `worker`, so the actions after it also
/// wait.
final class ActionOrder: @unchecked Sendable {
  /// What a request acts on.
  enum Reach: Equatable, Sendable {
    /// The list of repositories, which the request reads. A slow action that starts a session changes the list.
    case repoList
    /// One session and nothing else, or the operator in its place when the target says so.
    case only(Target)
    /// Other sessions than the request names, or not known.
    case any
  }

  struct Target: Equatable, Sendable {
    /// Nil for the session that `new` makes.
    var session: String?
    /// Where the session runs, or nil for this Mac and for a request that uses no folder.
    var site: SiteKey?
    /// The session's folder on this Mac, or nil when it has none there or the request doesn't use it.
    var folder: String?
    /// Set when sbd can take minutes to answer the request.
    var slow: Slow?
    /// Whether sbd can run the request on the operator in place of the session.
    var orOperator = false

    var startsSession: Bool {
      if case .startsSession = slow { true } else { false }
    }
  }

  /// What a slow request does to folders on this Mac.
  enum Slow: Equatable, Sendable {
    /// It makes or removes the session's folder.
    case changesFolder
    /// It starts a session in a folder that sbd picks. sbd can pick one of `folders`, the folders of the other
    /// sessions on this Mac, when that folder is gone. A start on a host has no `folders`.
    case startsSession(folders: [String])
  }

  /// An action that left `worker`. The reference is weak, because an operation that ended still holds its request,
  /// which can carry a message's images.
  private struct Left {
    weak var action: Operation?
    var target: Target
    /// The folders on this Mac that the action can make or remove.
    var changes: [String]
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
      left.removeAll { $0.action?.isFinished ?? true }
      switch reach {
      case .repoList:
        let starts = left.filter(\.target.startsSession).compactMap(\.action)
        if starts.isEmpty { body() } else { run(after: starts, body) }
      case .only(let target): run(target, body)
      case .any:
        apart.waitUntilAllOperationsAreFinished()
        body()
      }
    }
  }

  private func run(_ target: Target, _ body: @escaping @Sendable () -> Void) {
    let earlier: [Operation]
    if target.slow != nil {
      // The app can't tell whether two slow actions ask one repository for the same branch. A slow action also waits for
      // a read of the list of repositories, which isn't in `left`.
      earlier = apart.operations
    } else {
      let waiting = left.filter { $0.target.slow == nil }
      let slow = left.filter { $0.target.slow != nil && Self.waits(target, for: $0) }
      guard !slow.isEmpty || waiting.contains(where: { Self.waits(target, for: $0) }) else { return body() }
      // The action also waits for each earlier one that waits, so sbd gets the two in the user's order.
      earlier = (waiting + slow).compactMap(\.action)
    }
    let changes = changes(of: target)
    left.append(Left(action: run(after: earlier, body), target: target, changes: changes))
  }

  @discardableResult
  private func run(after earlier: [Operation], _ body: @escaping @Sendable () -> Void) -> Operation {
    let action = BlockOperation(block: body)
    for operation in earlier { action.addDependency(operation) }
    apart.addOperation(action)
    return action
  }

  /// The folders on this Mac that the action can make or remove. It runs at the action's turn, because git makes a new
  /// worktree's folder long before the checkout ends. An unfinished earlier action can still remove a folder that
  /// exists.
  private func changes(of target: Target) -> [String] {
    switch target.slow {
    case nil: []
    case .changesFolder: target.folder.map { [$0] } ?? []
    case .startsSession(let folders):
      folders.filter { folder in
        !FileManager.default.fileExists(atPath: folder)
          || left.contains { $0.changes.contains { Self.isInside(folder, $0) } }
      }
    }
  }

  /// Whether sbd must get an action that isn't slow after an earlier one that left `worker`. Two actions on one session
  /// wait in order. An action on a session in a folder that a slow action changes waits for it. The app can't compare
  /// folders on a host, so an action on any session there waits. An action that sbd can run on the operator waits for
  /// every action that isn't slow, and every later action waits for it.
  private static func waits(_ action: Target, for earlier: Left) -> Bool {
    if action.session == earlier.target.session { return true }
    guard earlier.target.slow != nil else { return action.orOperator || earlier.target.orOperator }
    guard action.site == earlier.target.site else { return false }
    return action.site != nil || earlier.changes.contains { isInside(action.folder, $0) }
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
  /// excludes. `init` also reads `repos` and `new`, and it excludes an `rm` that isn't slow. Any other request waits for
  /// every slow one.
  private static let onOneSession: Set<String> = [
    "send", "stop", "resume", "open", "pause", "pause-reminder", "pause-keep-waiting", "ack", "highlight", "shell",
    "brief", ChatActivity.readEvent, "note", "resolve-note", "link-open", "decision-answer", "choose", "answer",
    "restore", "rm", "cleanup", "followup-start",
  ]

  init(_ op: String, _ args: [String: JSON], sessions: [SessionSummary]) {
    func starts(on site: SiteKey?) -> ActionOrder.Slow {
      let local = site == nil ? sessions.filter { $0.host == nil && !$0.cwd.isEmpty } : []
      return .startsSession(folders: Array(Set(local.map(\.cwd))))
    }
    switch op {
    case "repos":
      self = .repoList
      return
    case "new":
      // The parent's project and account decide the new session's. Every request that changes them is `any`.
      let host = args["host"]?.string.flatMap { SessionHost.namesRemote($0) ? $0 : nil }
      let site: SiteKey? = host.map { .host($0) }
      self = .only(ActionOrder.Target(site: site, slow: starts(on: site)))
      return
    default: break
    }
    guard Self.onOneSession.contains(op), let session = sessions.first(where: { $0.id == args["session"]?.string }),
      Self.staysInSession(op, args, session)
    else {
      self = .any
      return
    }
    switch op {
    case "ack":
      // sbd only records an event for an ack, so the ack uses no folder. sbd closes the operator's question when the
      // session's item is one by then, and the request names no item.
      self = .only(ActionOrder.Target(session: session.id, orOperator: true))
      return
    // A removal that keeps the worktree takes seconds and keeps its turn. A conversation has no worktree.
    case "rm" where session.kind != .work || args["worktree"]?.bool != true:
      self = .any
      return
    default: break
    }
    let local = session.host == nil
    let slow: ActionOrder.Slow? =
      switch op {
      // sbd recreates only a worktree that it made on this Mac, and only such a session has a `repo`.
      case "resume": local && session.kind == .work && session.repo != nil ? .changesFolder : nil
      case "rm", "cleanup": .changesFolder
      case "followup-start": starts(on: session.siteKey)
      default: nil
      }
    self = .only(
      ActionOrder.Target(
        session: session.id, site: session.siteKey,
        // A follow-up that hasn't started and a docket row have no folder.
        folder: local && !session.cwd.isEmpty ? session.cwd : nil,
        slow: slow))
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
