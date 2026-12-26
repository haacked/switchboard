import Foundation

/// Which sessions a removal plan may take. `done` is Delete All's rule,
/// `isRemovableDone`. `work` is a multi-select delete's rule, `isRemovableWork`.
public enum RemovalScope: String, Sendable {
  case done
  case work
}

/// What a removal would remove, and the sessions it skips with the reason
/// that `rm` gives.
public struct RemovalPlan: Codable, Equatable, Sendable {
  public struct Item: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var pr: Int?
    /// The worktree's path, or nil when the worktree stays.
    public var worktree: String?
    /// The local branch, or nil when the branch stays.
    public var branch: String?
    public var remoteBranch: Bool
    /// The folder with the files that sbd saved from the worktree, or nil when there are none or they stay.
    public var savedFiles: String?

    public init(
      id: String, name: String, pr: Int?, worktree: String?, branch: String?, remoteBranch: Bool,
      savedFiles: String? = nil
    ) {
      self.id = id
      self.name = name
      self.pr = pr
      self.worktree = worktree
      self.branch = branch
      self.remoteBranch = remoteBranch
      self.savedFiles = savedFiles
    }
  }

  public struct Skip: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var reason: String

    public init(id: String, name: String, reason: String) {
      self.id = id
      self.name = name
      self.reason = reason
    }
  }

  public var remove: [Item]
  public var skip: [Skip]

  public init(remove: [Item], skip: [Skip]) {
    self.remove = remove
    self.skip = skip
  }
}

public struct RemovalResult: Codable, Equatable, Sendable {
  public var removed: [String]
  public var skipped: [RemovalPlan.Skip]
  /// Sessions that were removed while their branch or remote branch stayed,
  /// with the reason. Their ids are in `removed` too.
  public var partial: [RemovalPlan.Skip]
  /// Sessions that were removed while sbd still has files of their worktree, with the message that names the folders.
  /// Their ids are in `removed` too.
  public var savedFiles: [RemovalPlan.Skip]

  public init(
    removed: [String], skipped: [RemovalPlan.Skip], partial: [RemovalPlan.Skip], savedFiles: [RemovalPlan.Skip] = []
  ) {
    self.removed = removed
    self.skipped = skipped
    self.partial = partial
    self.savedFiles = savedFiles
  }
}

extension SessionSummary {
  /// A session that a multi-select delete may remove, in any state: a work
  /// session, not the Manager or a chat, and not a follow-up that hasn't started.
  public var isRemovableWork: Bool { kind == .work && !waitsToStart }

  /// A Done session that the Done delete icon, Delete All, and the `removeDoneAfterDays` sweep may remove. A merged PR
  /// shows a paused session in Done while it can still hold messages, so a paused session needs the user's Done mark.
  public var isRemovableDone: Bool { state == .done && isRemovableWork && !isPausedNotDone }

  /// True while sbd's removal job holds the session. The app leaves such a session out of every list.
  public var isBeingRemoved: Bool { removal?.holdsSession == true }
}

/// What the `auto-remove` request answers: config.json's `removeDoneAfterDays` and the last sweep since sbd started.
public struct AutoRemoveStatus: Codable, Equatable, Sendable {
  /// How many days a work session stays Done before sbd removes it, or 0 for never.
  public var days: Int
  public var lastRun: AutoRemoveRun?

  public init(days: Int, lastRun: AutoRemoveRun?) {
    self.days = days
    self.lastRun = lastRun
  }

  /// The ages that the Settings window offers.
  public static let presets = [1, 3, 7, 14, 30]

  /// Never, the presets, and `days` when it is none of them, in order.
  public static func choices(including days: Int) -> [Int] {
    Array(Set([0] + presets + [days])).sorted()
  }

  /// How the Settings window names an age.
  public static func label(_ days: Int) -> String { days == 0 ? "Never" : "After \(age(days))" }

  /// The sentence that `sb auto-remove` prints for the setting.
  public static func sentence(_ days: Int) -> String {
    guard days > 0 else { return "Done sessions stay until you remove them." }
    let age = age(days)
    return "sbd removes each work session that has been Done for \(age), as `sb rm --done --worktree` does."
  }
}

extension AutoRemoveStatus {
  fileprivate static func age(_ days: Int) -> String { days == 1 ? "1 day" : "\(days) days" }
}

/// One sweep of `removeDoneAfterDays`.
public struct AutoRemoveRun: Codable, Equatable, Sendable {
  /// When the sweep started, in ms since the epoch.
  public var at: Int64
  /// The sessions that the sweep handed to the removal job.
  public var queued: [String]
  /// The sessions past the age that the sweep left, with the reason.
  public var skipped: [RemovalPlan.Skip]

  public init(at: Int64, queued: [String], skipped: [RemovalPlan.Skip]) {
    self.at = at
    self.queued = queued
    self.skipped = skipped
  }
}

/// A session's place in sbd's removal job, stored in the session's JSON.
/// `worktree`, `branch`, and `remoteBranch` are the `rm` arguments that the
/// job runs with.
public struct Removal: Codable, Equatable, Sendable {
  public enum State: String, Codable, Sendable {
    case queued
    case running
    /// The job stopped before it forgot the session. `error` says why.
    case failed
  }

  public var state: State
  /// When `rm-queue` queued the session, in ms since the epoch.
  public var requested: Int64
  /// The time before which the job does not start the session, in ms since the epoch.
  public var notBefore: Int64
  public var worktree: Bool
  public var branch: Bool
  public var remoteBranch: Bool
  /// `rm`'s message for a failed removal.
  public var error: String?
  /// The trash path of the worktree's folder, written before the folder moves there.
  public var trash: String?
  /// True once the trash check passed and git dropped the worktree's record,
  /// before the branch deletes. A restart then continues without the check,
  /// because the record that the check needs is gone.
  public var released = false
  /// The ids of the session's open to-dos that the removal resolves.
  public var resolve: [String]
  /// True when the `removeDoneAfterDays` sweep queued the removal, until the user retries it. While the folder is
  /// still in place, the job drops such a removal for a session that is no longer Done, whose turn runs, or that a
  /// message waits for.
  public var auto = false
  /// The session's `SessionFacts.outsidePrompts` when it asked for its own removal, or nil for every other removal.
  /// While the folder is still in place, a prompt since then drops the removal.
  public var prompts: Int?

  public init(
    requested: Int64, notBefore: Int64, worktree: Bool, branch: Bool, remoteBranch: Bool, resolve: [String],
    auto: Bool = false, prompts: Int? = nil
  ) {
    self.state = .queued
    self.requested = requested
    self.notBefore = notBefore
    self.worktree = worktree
    self.branch = branch
    self.remoteBranch = remoteBranch
    self.resolve = resolve
    self.auto = auto
    self.prompts = prompts
  }

  /// It fills in a missing `released`, `notBefore`, or `resolve`, because a store row that fails to decode stops
  /// sbd from loading every session.
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    state = try c.decode(State.self, forKey: .state)
    requested = try c.decode(Int64.self, forKey: .requested)
    notBefore = try c.decodeIfPresent(Int64.self, forKey: .notBefore) ?? requested
    worktree = try c.decode(Bool.self, forKey: .worktree)
    branch = try c.decode(Bool.self, forKey: .branch)
    remoteBranch = try c.decode(Bool.self, forKey: .remoteBranch)
    error = try c.decodeIfPresent(String.self, forKey: .error)
    trash = try c.decodeIfPresent(String.self, forKey: .trash)
    released = try c.decodeIfPresent(Bool.self, forKey: .released) ?? false
    resolve = try c.decodeIfPresent([String].self, forKey: .resolve) ?? []
    auto = try c.decodeIfPresent(Bool.self, forKey: .auto) ?? false
    prompts = try c.decodeIfPresent(Int.self, forKey: .prompts)
  }

  /// True while the job holds the session: queued or running.
  public var holdsSession: Bool { state != .failed }

  /// True while the removal is queued and `now` is before its `notBefore`, so the job does not start it yet and
  /// `rm-cancel` brings the session back with nothing stopped.
  public func startsAfter(_ now: Int64) -> Bool { state == .queued && now < notBefore }
}

/// A branch or remote branch that a removal kept after it forgot the session, or files that sbd saved from its
/// worktree. No session is left to show either.
public struct RemovalNotice: Codable, Equatable, Sendable {
  public var id: Int64
  public var session: String
  public var name: String
  public var message: String
  /// True when the message names files that sbd saved from the worktree and that the removal was meant to leave. No
  /// part of the removal failed then. A failed delete of such files is a failed part, so it is not true for one.
  public var savedFiles: Bool?
}

/// What `rm-queue` returns: the sessions it queued, and those it skipped with the reason.
public struct RemovalQueued: Codable, Equatable, Sendable {
  public var queued: [String]
  public var skipped: [RemovalPlan.Skip]

  public init(queued: [String], skipped: [RemovalPlan.Skip]) {
    self.queued = queued
    self.skipped = skipped
  }
}

/// What `rm-cancel` returns: the sessions whose queued removal it cleared, and those it refused with the reason.
public struct RemovalCancelled: Codable, Equatable, Sendable {
  public var cancelled: [String]
  public var refused: [RemovalPlan.Skip]

  public init(cancelled: [String], refused: [RemovalPlan.Skip]) {
    self.cancelled = cancelled
    self.refused = refused
  }
}
