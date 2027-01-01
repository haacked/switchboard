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
    /// The folders of sessions on this Mac that a start can make.
    var makes: Set<String> = []

    /// Whether the action can make or remove the folder of a session on this Mac. A start's folders are those of
    /// sessions, so the text of `folder` tells whether it is one of them. Another session's folder that the app can't
    /// read then holds no action back.
    func changes(_ folder: String) -> Bool {
      makes.contains(folder) || target.slow == .changesFolder && ActionOrder.isInside(folder, target.folder)
    }
  }

  private let worker: DispatchQueue
  private let apart = OperationQueue()
  /// Only code on `worker` uses it.
  private var left: [Left] = []
  /// The last read of the list of repositories that left `worker`. Only code on `worker` uses it.
  private weak var repoRead: Operation?

  init(worker: DispatchQueue) {
    self.worker = worker
    apart.qualityOfService = .userInitiated
  }

  func run(_ reach: Reach, _ body: @escaping @Sendable () -> Void) {
    worker.async { [self] in
      left.removeAll { $0.action?.isFinished ?? true }
      switch reach {
      case .repoList:
        // The app keeps the answer that arrives last, so a read also waits for an earlier read that still runs.
        let reading = repoRead.flatMap { $0.isFinished ? nil : $0 }
        let earlier = left.filter(\.target.startsSession).compactMap(\.action) + [reading].compactMap { $0 }
        if earlier.isEmpty { body() } else { repoRead = run(after: earlier, body) }
      case .only(let target): run(target, body)
      case .any:
        apart.waitUntilAllOperationsAreFinished()
        body()
      }
    }
  }

  private func run(_ target: Target, _ body: @escaping @Sendable () -> Void) {
    guard let slow = target.slow else {
      let waiting = left.filter { $0.target.slow == nil }
      let slow = left.filter { $0.target.slow != nil && Self.waits(target, for: $0) }
      guard !slow.isEmpty || waiting.contains(where: { Self.waits(target, for: $0) }) else { return body() }
      // The action also waits for each earlier one that waits, so sbd gets the two in the user's order.
      left.append(Left(action: run(after: (waiting + slow).compactMap(\.action), body), target: target))
      return
    }
    // The app can't tell whether two slow actions ask one repository for the same branch. A slow action also waits for
    // a read of the list of repositories, which isn't in `left`.
    let earlier = apart.operations
    var makes: Set<String> = []
    if case .startsSession(let folders) = slow { makes = canMake(folders) }
    left.append(Left(action: run(after: earlier, body), target: target, makes: makes))
  }

  /// The folders that a start can make: those that are missing at its turn, and those that an unfinished earlier action
  /// can still remove. An earlier start that fails removes the folder that it made. git makes a new worktree's folder
  /// long before the checkout ends, so a later look could find a half-made folder. The app doesn't see a folder that
  /// something else removes after the turn (#1221).
  private func canMake(_ folders: [String]) -> Set<String> {
    let removed = left.filter { $0.target.slow == .changesFolder }.compactMap(\.target.folder)
    // `isMissing` is true for a folder that the app can't read. The removal of one adds no other folder, because it
    // would add every folder. A symlink in a folder that the app can't read can still lead to another session's folder.
    return Set(
      folders.filter { folder in
        Self.isMissing(folder) || left.contains { $0.makes.contains(folder) }
          || removed.contains { isFolderPath(folder, atOrInside: $0) }
      })
  }

  @discardableResult
  private func run(after earlier: [Operation], _ body: @escaping @Sendable () -> Void) -> Operation {
    let action = BlockOperation(block: body)
    for operation in earlier { action.addDependency(operation) }
    apart.addOperation(action)
    return action
  }

  /// Whether sbd must get an action that isn't slow after an earlier one that left `worker`. Two actions on one session
  /// wait in order. An action on a session in a folder that a slow action changes waits for it. The app can't compare
  /// folders on a host, so an action on any session there waits. An action that sbd can run on the operator waits for
  /// every action that isn't slow, and every later action waits for it.
  private static func waits(_ action: Target, for earlier: Left) -> Bool {
    if action.session == earlier.target.session { return true }
    guard earlier.target.slow != nil else { return action.orOperator || earlier.target.orOperator }
    guard action.site == earlier.target.site else { return false }
    if action.site != nil { return true }
    guard let folder = action.folder else { return false }
    return earlier.changes(folder)
  }

  /// Also true for a folder that the app can't read.
  private static func isMissing(_ folder: String) -> Bool { !FileManager.default.fileExists(atPath: folder) }

  /// Whether the folder is `root` or below it, as sbd compares them. A folder that the app can't read counts as
  /// inside.
  static func isInside(_ folder: String?, _ root: String?) -> Bool {
    guard let folder, let root else { return false }
    return folder.isEmpty || root.isEmpty || isFolderPath(folder, atOrInside: root, unreadIsInside: true)
  }
}

extension ActionOrder.Reach {
  /// The requests whose handler in sbd acts only on the session in `args`, except in the cases that `staysInSession`
  /// excludes. `init` also reads `repos`, `new`, and the allow of a `localStart` card, and it excludes an `rm` that isn't slow. Any other request waits for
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
    case "answer" where Self.allowsLocalStart(args, sessions: sessions):
      // The new session is on this Mac. The session that asked is on a host and has no part in the start.
      self = .only(ActionOrder.Target(slow: starts(on: nil)))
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

  /// Whether the answer allows a listed `localStart` card. sbd answers it once the new session started.
  private static func allowsLocalStart(_ args: [String: JSON], sessions: [SessionSummary]) -> Bool {
    args["behavior"]?.string == "allow" && listedCard(args, sessions: sessions)?.kind == .localStart
  }

  /// The open card that the answer names.
  private static func listedCard(_ args: [String: JSON], sessions: [SessionSummary]) -> Card? {
    sessions.first { $0.id == args["session"]?.string }?.cards.first { .number(Double($0.id)) == args["card"] }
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
      return listedCard(args, sessions: [session]).map { [.permission, .question].contains($0.kind) } ?? false
    default: return true
    }
  }
}
