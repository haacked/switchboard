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
    return holds.first(where: \.0).map { .hold("\(holdPrefix)\($0.1)") } ?? .go
  }

  /// How the reason of a removal that waits starts.
  public static let holdPrefix = "sbd waits to remove the worktree: "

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

/// An entry of the folder that git keeps for one linked worktree.
public enum GitFolderEntry: Equatable, Sendable {
  case file(size: Int)
  case folder([String: GitFolderEntry])
  /// A symlink, or anything else that is neither a file nor a folder.
  case other

  /// The names in the folder, or nil when the entry is no folder.
  public var names: Set<String>? {
    if case .folder(let inside) = self { Set(inside.keys) } else { nil }
  }
}

extension DoneWorktree {
  /// The files that git leaves in the folder while no operation runs. `AUTO_MERGE` and `REBASE_HEAD` outlive their
  /// operation, and each running operation also leaves a name that is not listed here.
  private static let gitFiles: Set<String> = [
    "HEAD", "index", "gitdir", "commondir", "ORIG_HEAD", "FETCH_HEAD", "COMMIT_EDITMSG", "AUTO_MERGE", "REBASE_HEAD",
  ]

  /// Names that git and its scripts use in a git folder besides `gitFiles`, in lower case, from git 2.54's source. The
  /// volume can ignore letter case.
  private static let otherGitNames = Set(
    [
      "config.worktree", "locked", "shallow", "config", "description", "packed-refs", "gc.pid", "gc.log",
      "logs", "refs", "info", "hooks", "objects", "modules", "worktrees", "branches", "remotes", "reftable",
      "rebase-merge", "rebase-apply", "sequencer", "add_edit.patch", "addp-hunk-edit.diff", "rebased-patches", "common",
      "lost-found", "rr-cache", "svn", "cvs-authors", "cvs-revisions", "archimport", "subtree-cache", "cloneurl",
      "ctags", "gitweb", "git-daemon-export-ok",
    ]
      + gitFiles.map { $0.lowercased() })

  /// How the names of git's temporary and numbered files start, in lower case.
  private static let gitPrefixes = [
    "sharedindex", "fsmonitor--daemon", "next-index-", "index.stash.", "fast_import_crash_", "shallow_",
  ]

  /// Whether another tool wrote the file. A name that could be git's gives false: git's own names, a lock, and a name
  /// without a lower-case letter, because git names its state files so.
  private static func isToolFile(_ name: String) -> Bool {
    let lower = name.lowercased()
    return name != name.uppercased() && !otherGitNames.contains(lower) && !lower.hasSuffix(".lock")
      && !gitPrefixes.contains(where: lower.hasPrefix)
  }

  /// The files in the worktree's git folder that a tool left there, sorted. sbd saves them. `entries` is as
  /// `unknownEntry` takes it.
  public static func toolFiles(inGitFolder entries: [String: GitFolderEntry]) -> [String] {
    entries.compactMap { name, entry in
      if case .file = entry, isToolFile(name) { name } else { nil }
    }.sorted()
  }

  /// The first entry, by name, that sbd can't show to be safe to delete with the worktree or to be a tool's
  /// file, or nil. `entries` holds what is in the worktree's git folder.
  public static func unknownEntry(inGitFolder entries: [String: GitFolderEntry]) -> String? {
    for (name, entry) in entries.sorted(by: { $0.key < $1.key }) {
      switch (name, entry) {
      case (_, .file) where gitFiles.contains(name) || isToolFile(name): continue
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

  /// The first entry, by name, that git doesn't leave in the git folder of a clone while no operation runs, or nil.
  /// `entries` holds what is in the git folder of a repository that a tool made, or of one of its submodules. sbd
  /// deletes such a folder, so a hook, a file of attributes, the text of a commit message, and a tool's file are named
  /// too. A mirror has no index, and git can list its refs in `info/refs` for a web server. The caller checks what is
  /// below `objects`, `refs`, `logs/refs`, and `modules`, and the text of the files.
  public static func unknownEntry(
    inToolsGitFolder entries: [String: GitFolderEntry], isMirror: Bool = false
  ) -> String? {
    let files = Set(
      ["HEAD", "config", "description", "packed-refs", "ORIG_HEAD", "FETCH_HEAD"] + (isMirror ? [] : ["index"]))
    func isExpected(_ name: String, _ entry: GitFolderEntry, in folder: String) -> Bool {
      switch (folder, entry) {
      case ("hooks", .file): name.hasSuffix(".sample")
      case ("info", .file): name == "exclude" || (isMirror && name == "refs")
      case ("logs", .file): name == "HEAD"
      case ("logs", .folder): name == "refs"
      case ("objects", .folder): ["info", "pack"].contains(name) || GitObjectId.isHex(name, [2])
      case ("refs", _), ("modules", _): true
      default: false
      }
    }
    for (name, entry) in entries.sorted(by: { $0.key < $1.key }) {
      switch entry {
      case .file where files.contains(name): continue
      case .folder(let inside)
      where ["hooks", "info", "logs", "objects", "refs", "branches", "modules"].contains(name):
        let other = inside.sorted { $0.key < $1.key }.first { !isExpected($0.key, $0.value, in: name) }
        if let other { return "\(name)/\(other.key)" }
      default: return name
      }
    }
    return nil
  }

  /// Whether git names a file so in the `objects` folder. `path` is relative to that folder. The temporary file of a
  /// write that failed gives false, and so does the `.keep` file of a pack, which can hold a user's text.
  public static func isObjectFile(_ path: String) -> Bool {
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    guard let folder = parts.first, let name = parts.last else { return false }
    let words = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
    let (stem, suffix) = (words[0], words.count > 1 ? String(words[1]) : "")
    switch (folder, parts.count) {
    case ("info", 2): return ["alternates", "packs", "commit-graph"].contains(name)
    case ("info", 3) where parts[1] == "commit-graphs":
      return name == "commit-graph-chain"
        || (stem.hasPrefix("graph-") && GitObjectId.isWhole(stem.dropFirst(6)) && suffix == "graph")
    case ("pack", 2):
      return name == "multi-pack-index"
        || (stem.hasPrefix("pack-") && GitObjectId.isWhole(stem.dropFirst(5))
          && ["pack", "idx", "rev", "bitmap", "mtimes", "promisor"].contains(suffix))
    default: return parts.count == 2 && GitObjectId.isHex(folder, [2]) && GitObjectId.isHex(name, [38, 62])
    }
  }
}

/// The text files in the git folder of a repository that a tool cloned.
public enum ToolsGitText {
  /// What git writes in `description`.
  public static let description = "Unnamed repository; edit this file 'description' to name the repository.\n"

  /// The settings that git writes on a clone, a fetch, and a checkout, and those that SwiftPM adds. A `*` stands for
  /// the part between the first and the last dot.
  private static let settings: Set<String> = [
    "core.repositoryformatversion", "core.filemode", "core.bare", "core.logallrefupdates", "core.ignorecase",
    "core.precomposeunicode", "core.symlinks", "core.fsmonitor", "core.longpaths",
    "extensions.objectformat", "extensions.partialclone", "remote.origin.url", "remote.origin.fetch",
    "remote.origin.mirror", "remote.origin.tagopt", "remote.origin.promisor", "remote.origin.partialclonefilter",
    "branch.*.remote", "branch.*.merge", "branch.*.rebase", "submodule.active", "submodule.*.url",
    "submodule.*.active",
  ]

  /// The first name that no clone gets by itself, or nil. The part between the dots can hold a token, as in
  /// `url.<url>.insteadOf`, so the answer has a `*` there. git names the folder of a submodule in `core.worktree`. In
  /// another repository, that setting makes `git status` compare another folder.
  public static func unknownSetting(_ names: [String], isModule: Bool = false) -> String? {
    for name in names {
      let parts = name.split(separator: ".", omittingEmptySubsequences: false)
      guard let section = parts.first, let key = parts.last, parts.count > 1 else { return "without a section" }
      let short = parts.count == 2 ? name : "\(section).*.\(key)"
      if isModule, name == "core.worktree" { continue }
      if !settings.contains(name), !settings.contains(short) { return short }
    }
    return nil
  }

  /// Whether the text of a config file holds a comment, which `git config` doesn't list. git puts a value or a name
  /// with a `#` or a `;` in quotes.
  public static func holdsComment(config text: String) -> Bool {
    var (isQuoted, isEscaped) = (false, false)
    for character in text.unicodeScalars {
      if isEscaped {
        isEscaped = false
        continue
      }
      switch character {
      case "\\": isEscaped = true
      case "\"": isQuoted.toggle()
      case "\n": isQuoted = false
      case "#" where !isQuoted, ";" where !isQuoted: return true
      default: break
      }
    }
    return false
  }

  /// Whether each line of the text of `info/exclude` is empty or a comment, as in the file that git writes.
  public static func isExcludeWithoutPatterns(_ text: String) -> Bool {
    text.split(whereSeparator: \.isNewline).allSatisfy { $0.hasPrefix("#") }
  }

  /// Whether each line of the text of `info/refs` is an id, a tab, and the name of a ref.
  public static func isRefList(_ text: String) -> Bool {
    text.split(separator: "\n").allSatisfy { line in
      let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
      return fields.count == 2 && GitObjectId.isWhole(fields[0]) && fields[1].hasPrefix("refs/")
        && !fields[1].contains(" ")
    }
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
    guard var reason = record?.reason else { return outcome }
    if reason.hasPrefix(DoneWorktree.holdPrefix) { reason.removeFirst(DoneWorktree.holdPrefix.count) }
    return "\(outcome): \(reason)"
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
