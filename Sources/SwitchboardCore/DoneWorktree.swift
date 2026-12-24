import Foundation

/// What sbd did with the worktree of a session that was marked Done.
public struct DoneWorktree: Codable, Equatable, Sendable {
  public enum State: String, Codable, Sendable {
    /// sbd removes the worktree after `notBefore`. `reason` says what holds the removal, if anything does.
    case waiting
    /// sbd is about to set the folder aside, or it did and checks it there. git still lists the worktree.
    case movingAside
    /// Every check passed. git is about to drop its record of the worktree, or it did.
    case releasing
    /// The folder and git's record of the worktree are gone.
    case removed
    /// sbd kept the worktree. `reason` says why.
    case kept
    /// A resume brought the worktree back, and sbd put back each saved file whose place was free.
    case returned
  }

  /// What a kept record's `reason` describes that can end without sbd. It is nil for every other reason.
  public enum Cause: String, Codable, Sendable {
    /// The folder is set aside.
    case setAside
    /// Files that sbd moved out of the folder are still saved. The reason stays when they are gone.
    case movedOut
    /// Files of an earlier removal are still saved.
    case savedFiles
    /// No resume finished with the folder.
    case unfinishedResume
  }

  public var state = State.waiting
  /// When the session was marked Done, in ms since the epoch.
  public var marked: Int64
  /// When sbd next acts on the record, in ms since the epoch.
  public var notBefore: Int64
  /// Why sbd waits, or why it kept the worktree. In a summary, a kept record's reason also names the folders that
  /// `cause` stands for, and it says that sbd stopped claude when `claudeStopped` is true.
  public var reason: String?
  public var cause: Cause?
  /// The commit and the branch that the worktree had checked out. They are set from `movingAside` on.
  public var commit: String?
  public var branch: String?
  /// The name of the remote that `branch` tracked, set with it. It is nil for a remote that is a URL, which can hold a
  /// token.
  public var remote: String?
  /// The ignored paths that sbd deleted with the worktree because a tool makes them again, as git listed them. They
  /// are set from `releasing` on.
  public var deleted: [String]?
  /// The ignored paths that sbd moves to its saved folder, and the tools' files that it moves there from git's folder
  /// of the worktree. sbd stores both before the first move, and only while it has any.
  public var saved: [String]?
  public var savedGitFiles: [String]?
  /// Who could open the worktree's folder, under the empty path, and each folder above a saved path. A resume gives a
  /// folder no more than that. sbd stores it once the folder passed the check at the path where it is set aside.
  public var folderAccess: [String: FolderAccess]?
  /// The same for git's folder of the worktree. sbd stores it with `savedGitFiles`.
  public var gitFolderAccess: FolderAccess?
  /// True once a prompt or a message came while the folder was set aside, so the user still wants the session.
  public var promptedWhileAside: Bool?
  /// True once the removal told the session's claude to exit.
  public var claudeStopped: Bool?

  public init(marked: Int64, notBefore: Int64) {
    self.marked = marked
    self.notBefore = notBefore
  }

  /// Whether the folder may be set aside, so only the removal and its recovery may change the state.
  public var holdsFolder: Bool { state == .movingAside || state == .releasing }

  /// Whether a removal finished, so a folder that is still set aside is safe to delete.
  public var isFinished: Bool { state == .removed || state == .returned }

  /// Whether sbd still has work to do for the record.
  public var isOpen: Bool { state == .waiting || holdsFolder }

  /// Whether the text names `path` or something below it. A path beside it whose name only starts the same, such as
  /// `<path>-2` or `<path>.old`, doesn't count.
  public static func names(_ path: String, in text: String) -> Bool {
    let pattern = NSRegularExpression.escapedPattern(for: path) + "(?![\\w-]|\\.[\\w-])"
    return text.range(of: pattern, options: .regularExpression) != nil
  }
}

extension DoneWorktree {
  /// What decides whether a removal goes on, without git or the file system.
  public struct Facts: Sendable {
    public var done = true
    public var launchedSinceMark = false
    public var removalQueued = false
    public var paused = false
    public var promptedSinceMark = false
    public var turnRunning = false
    public var subagentRunning = false
    public var messageWaits = false
    /// Why sbd can't stop the session now, such as "is merging its PR", or nil.
    public var busy: String?
    public var scheduleRunning = false
    public var restoring = false

    public init() {}
  }

  public enum Next: Equatable, Sendable {
    case go
    /// The removal waits, for the reason given.
    case hold(String)
    /// The user no longer wants the removal, so the record goes.
    case clear
    /// The worktree stays, for the reason given.
    case keep(String)
  }

  /// What a removal does next. A cancel comes before a hold, so a held removal can't start after the user changed
  /// their mind. A background job holds nothing, because a dev server never ends and would hold the removal forever.
  public static func next(_ facts: Facts) -> Next {
    guard facts.done, !facts.launchedSinceMark, !facts.removalQueued, !facts.paused else {
      return .clear
    }
    if facts.promptedSinceMark { return .keep(promptReason) }
    let holds: [(Bool, String)] = [
      (facts.turnRunning, "a turn runs"), (facts.subagentRunning, "a subagent runs"),
      (facts.messageWaits, "a message is on its way"), (facts.scheduleRunning, "a schedule's run is in flight"),
      (facts.restoring, "a restore is in flight"), (facts.busy != nil, facts.busy ?? ""),
    ]
    return holds.first(where: \.0).map { .hold($0.1) } ?? .go
  }

  public static let promptReason = "a prompt or a message came after the session was marked Done"
}

/// The mode bits and the group of a file or a folder.
public struct FolderAccess: Codable, Equatable, Sendable {
  public var mode: Int
  public var group: Int

  public init(mode: Int, group: Int) {
    self.mode = mode
    self.group = group
  }

  /// Whether the group or others lack a permission that they get on an entry that a program with `umask` makes with
  /// `mode`.
  public func isMorePrivate(thanMadeWith mode: Int, umask: Int) -> Bool { mode & ~umask & 0o077 & ~self.mode != 0 }

  /// The bits for the group and for others that a folder of the group `other` may have, so that it lets in nobody whom
  /// this folder kept out. A member of another group can be in either class here, so both classes then get only the
  /// bits that both have.
  public func openBits(forGroup other: Int) -> Int {
    guard other != group else { return mode & 0o077 }
    let both = (mode >> 3) & mode & 0o007
    return both << 3 | both
  }
}

/// What a resume did with the files of a worktree that sbd had removed. The answer of `resume` has it as
/// `returned_files`, and the `files-returned` event holds it.
public struct ReturnedFiles: Codable, Equatable, Sendable {
  /// A saved entry that stays in sbd's saved folder.
  public struct Kept: Codable, Equatable, Sendable {
    /// Its place in the worktree.
    public var path: String
    public var saved: String
    public var reason: String

    public init(path: String, saved: String, reason: String) {
      self.path = path
      self.saved = saved
      self.reason = reason
    }
  }

  /// The paths that are back, relative to the worktree. A tool's file in git's folder has its full path.
  public var returned: [String] = []
  public var kept: [Kept] = []
  /// The ignored paths that sbd deleted with the worktree because a tool makes them again.
  public var deleted: [String] = []

  public init() {}

  public var isEmpty: Bool { returned.isEmpty && kept.isEmpty && deleted.isEmpty }

  /// The lines that `sb resume` prints. A path can hold a line break, so each path is `printable`.
  public var note: String {
    var lines: [String] = []
    if !returned.isEmpty { lines.append("sbd put back \(Self.list(returned)).") }
    lines += kept.map {
      "sbd left \($0.saved.printable) where it saved it, because \($0.reason.printable)."
    }
    if !deleted.isEmpty {
      lines.append("sbd deleted these with the worktree, because a tool makes them again: \(Self.list(deleted)).")
    }
    return lines.joined(separator: "\n")
  }

  /// The first 20 paths on one line, each `printable`, and how many more there are.
  static func list(_ paths: [String]) -> String {
    paths.prefix(20).map(\.printable).joined(separator: ", ")
      + (paths.count > 20 ? ", and \(paths.count - 20) more" : "")
  }
}

extension SessionSummary {
  /// What happened to the worktree since the session was marked Done, and why, such as "waiting to be removed: a turn
  /// runs". It is nil when sbd has nothing to say about the worktree. `sb get` and the app print it after the word "worktree".
  public var doneWorktreeOutcome: String? {
    // `sb cleanup` can remove a worktree that sbd kept or brought back, and the record stays as it was.
    guard cleanup?.state != .removed else { return nil }
    let record = doneWorktree?.value
    let outcome: String
    switch record?.state {
    // A finished removal has a reason only when `done` came while a resume was unfinished.
    case _ where resumeUnfinished == true || (record?.isFinished == true && record?.reason != nil):
      outcome = "waiting for a resume to finish"
    case nil: return nil
    case .waiting: outcome = "waiting to be removed"
    case .movingAside, .releasing: outcome = "being removed"
    case .removed: outcome = "removed"
    case .kept: outcome = "kept"
    case .returned: outcome = "back after a resume"
    }
    if let worktreeSetAside {
      let place = "The folder is at \(worktreeSetAside)."
      let known = record?.cause == .setAside
      return "\(outcome): "
        + [
          record?.reason.map(Wait.sentence), known ? nil : place,
          "Move that folder to another place, because it can hold the only copy of your work, and then resume the session.",
        ].compactMap(\.self).joined(separator: " ")
    }
    guard let reason = record?.reason else { return outcome }
    return "\(outcome): \(reason)"
  }

  /// The summary without the paths in `doneWorktree`. A large worktree has over a thousand, and the app reads the
  /// summary of every session each second.
  public var withoutDoneWorktreePaths: SessionSummary {
    guard var record = doneWorktree?.value else { return self }
    record.deleted = nil
    record.saved = nil
    record.savedGitFiles = nil
    record.folderAccess = nil
    var summary = self
    summary.doneWorktree = Box(record)
    return summary
  }

  /// The lines that `sb get` and `sb done` print about the worktree. Each one is `printable`.
  public var doneWorktreeLines: [String] {
    guard var text = doneWorktreeOutcome else { return [] }
    let resume = "sb resume \(id)"
    if needsWorktreeResume, !text.contains(resume) { text = Wait.sentence(text) + " Bring it back with: \(resume)" }
    var lines = ["worktree: \(text)".printable]
    if let record = doneWorktree?.value, record.isFinished, let deleted = record.deleted, !deleted.isEmpty {
      lines.append("deleted with the worktree, because a tool makes them again: \(ReturnedFiles.list(deleted))")
    }
    return lines
  }
}
