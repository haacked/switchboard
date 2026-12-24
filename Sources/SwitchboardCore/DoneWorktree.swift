import Foundation

/// config.json's `doneWorktrees` section: whether sbd removes the worktree of a session that is marked Done.
public struct DoneWorktreeSettings: Codable, Equatable, Sendable {
  /// One repository's setting, keyed by the `owner/name` of its origin remote.
  public struct Repo: Codable, Equatable, Sendable {
    public var remove: Bool
  }

  /// What the settings say about one worktree.
  public enum Decision: Equatable, Sendable {
    case remove
    /// The user turned the removal off.
    case off
    /// The settings can't tell what the user wants, for the reason given.
    case keep(String)
  }

  /// Read `decision`, not this value, to decide about a worktree. This one ignores `repos` and `unread`.
  public var remove = true
  public var repos: [String: Repo] = [:]
  /// The keys of the section that sbd couldn't read, such as `doneWorktrees.removed`, and each misspelled name of the
  /// section, in quotes. The default is on, so any of them may be the one that keeps a worktree.
  public private(set) var unread: [String] = []

  private enum CodingKeys: String, CodingKey, CaseIterable { case remove, repos }

  public init() {}

  public init(from decoder: Decoder) throws {
    self.init(parsing: try JSON(from: decoder))
  }

  /// Reads the section and never fails. A key that it can't read is logged and listed in `unread`. A missing or null
  /// section gives the defaults.
  public init(parsing json: JSON?) {
    let name = "doneWorktrees"
    guard let section = SettingsSection(json, name: name) else {
      if let json, json != .null { unread = [name] }
      return
    }
    skipUnknownKeys(section, known: CodingKeys.allCases.map(\.rawValue))
    remove = bool(section, "remove") ?? remove
    let overrides = section.field("repos", must: "an object of owner/name keys") { $0.object }
    if overrides == nil, section.fields["repos"] != nil { unread.append("\(name).repos") }
    var seen: Set<String> = []
    for (repository, value) in (overrides ?? [:]).sorted(by: { $0.key < $1.key }) {
      let key = "\(name).repos.\(repository)"
      if !Self.canMatch(repository) {
        skip(key, "its name must be the owner/name of a GitHub repository")
      } else if !seen.insert(repository.lowercased()).inserted {
        skip(key, "another key names the same repository")
      }
      guard let override = SettingsSection(value, name: key) else {
        // `SettingsSection` logs every value that is not an object, except null.
        if value == .null { skip(key, "its value must be an object") } else { unread.append(key) }
        continue
      }
      skipUnknownKeys(override, known: ["remove"])
      if let remove = bool(override, "remove") {
        repos[repository] = Repo(remove: remove)
      } else if override.fields["remove"] == nil {
        skip(key, "it has no remove")
      }
    }
  }

  /// Whether `repository` can equal a name that `GitHub.repo(remoteURL:)` returns, which drops a trailing `.git`.
  private static func canMatch(_ repository: String) -> Bool {
    Issues.validRepo(repository) && GitHub.repo(remoteURL: "https://github.com/\(repository)") == repository
  }

  private mutating func skip(_ key: String, _ problem: String) {
    logLine("skipping \(key): \(problem)")
    unread.append(key)
  }

  private mutating func skipUnknownKeys(_ section: SettingsSection, known: [String]) {
    for key in section.fields.keys.sorted() where !known.contains(key) {
      skip("\(section.name).\(key)", "sbd knows no such key")
    }
  }

  private mutating func bool(_ section: SettingsSection, _ key: String) -> Bool? {
    let value = section.field(key, must: "true or false", \.bool)
    if value == nil, section.fields[key] != nil { unread.append("\(section.name).\(key)") }
    return value
  }

  /// Lists each top-level key of `config` that looks like a misspelled `doneWorktrees` in `unread`: one that differs
  /// only by letter case, by whitespace, `-`, or `_` anywhere in it, or by one final s more or less.
  public mutating func skipMisspelledSections(of config: JSON) {
    for key in (config.object ?? [:]).keys.sorted() where key != "doneWorktrees" {
      let name = key.lowercased().filter { !$0.isWhitespace && $0 != "-" && $0 != "_" }
      if ["doneworktree", "doneworktrees", "doneworktreess"].contains(name) {
        skip(JSON.string(key).text, "its name must be doneWorktrees")
      }
    }
  }

  /// Why sbd keeps every worktree, or nil when it could read the whole section.
  public var problem: String? {
    unread.isEmpty
      ? nil : "sbd can't read \(unread.joined(separator: ", ")) in config.json, so it keeps every session's worktree"
  }

  /// What to do with a worktree of `repository`, the `owner/name` of its origin remote. A nil `repository` has no
  /// origin on GitHub.
  public func decision(repository: String?) -> Decision {
    if let problem { return .keep(problem) }
    guard let repository else {
      guard repos.isEmpty else {
        return .keep(
          "the repository has no origin on GitHub, so sbd can't tell whether doneWorktrees.repos in config.json names it"
        )
      }
      return remove ? .remove : .off
    }
    let override = repos.first { Dependencies.sameRepo($0.key, repository) }?.value
    return override?.remove ?? remove ? .remove : .off
  }
}

/// What the `done-worktree` request answers: config.json's `doneWorktrees`.
public struct DoneWorktreeStatus: Codable, Equatable, Sendable {
  /// The setting for a repository that `repos` doesn't name. It doesn't apply while `problem` is set.
  public var remove: Bool
  public var repos: [String: DoneWorktreeSettings.Repo]
  /// Why sbd keeps every worktree whatever `remove` and `repos` say, or nil.
  public var problem: String?

  public init(_ settings: DoneWorktreeSettings) {
    remove = settings.remove
    repos = settings.repos
    problem = settings.problem
  }

  /// The lines that `sb done-worktree` prints.
  public var lines: [String] {
    if let problem { return ["\(problem)."] }
    let global =
      remove
      ? "sbd removes a session's worktree when the session is marked Done. The session and its branch stay."
      : "sbd keeps a session's worktree when the session is marked Done."
    return [global]
      + repos.sorted { $0.key < $1.key }.map { "  \($0.key): \($0.value.remove ? "removes" : "keeps") the worktree" }
  }
}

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
    /// A resume recreated the worktree that sbd had removed.
    case returned
  }

  public var state = State.waiting
  /// When the session was marked Done, in ms since the epoch.
  public var marked: Int64
  /// When sbd next acts on the record, in ms since the epoch.
  public var notBefore: Int64
  public var reason: String?
  /// The commit and the branch that the worktree had checked out. They are set from `movingAside` on.
  public var commit: String?
  public var branch: String?
  /// The ignored paths that sbd deleted with the worktree because a tool makes them again, as git listed them. They
  /// are set from `releasing` on.
  public var deleted: [String]?
  /// Why the user still wants the session, when a prompt or a message came while the folder was set aside.
  public var cancelled: String?
  /// True once the removal told the session's claude to exit. Every later reason to keep the worktree says so.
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
    /// `next` ignores the jobs, because a dev server never ends and would hold the removal forever.
    public var backgroundJobs = 0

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
  /// their mind.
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
    return holds.first(where: \.0).map { .hold("sbd waits to remove the worktree: \($0.1)") } ?? .go
  }

  public static let promptReason = "a prompt or a message came after the session was marked Done"
}

/// An entry of the folder that git keeps for one linked worktree.
public enum GitFolderEntry: Equatable, Sendable {
  case file(size: Int)
  case folder([String: GitFolderEntry])
  /// A symlink, or anything else that is neither a file nor a folder.
  case other
}

extension DoneWorktree {
  /// The files that git leaves in the folder while no operation runs. `AUTO_MERGE` and `REBASE_HEAD` outlive their
  /// operation, and each running operation also leaves a name that is not listed here.
  private static let gitFiles: Set<String> = [
    "HEAD", "index", "gitdir", "commondir", "ORIG_HEAD", "FETCH_HEAD", "COMMIT_EDITMSG", "AUTO_MERGE", "REBASE_HEAD",
  ]

  /// The first entry, by name, that sbd can't show to be safe to delete with the worktree, or nil. `entries` holds
  /// what is in the worktree's git folder.
  public static func unknownEntry(inGitFolder entries: [String: GitFolderEntry]) -> String? {
    for (name, entry) in entries.sorted(by: { $0.key < $1.key }) {
      switch (name, entry) {
      case (_, .file) where gitFiles.contains(name): continue
      case ("MERGE_RR", .file(size: 0)): continue
      case ("logs", .folder(let logs)):
        let other = logs.sorted { $0.key < $1.key }.first { log in
          if case ("HEAD", .file) = log { false } else { true }
        }
        if let other { return "logs/\(other.key)" }
      case ("refs", .folder(let refs)):
        if let ref = refs.keys.min() { return "refs/\(ref)" }
      default: return name
      }
    }
    return nil
  }
}
