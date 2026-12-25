/// An entry of the folder that git keeps for one linked worktree.
public enum GitFolderEntry: Equatable, Sendable {
  case file(size: Int)
  case folder([String: GitFolderEntry])
  case socket
  /// A symlink, or anything else that is none of the above.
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

  /// Whether the entry is one that git's own file watcher keeps in a git folder: its socket, or the folder of the
  /// empty files that it writes to test the order of events. The folder stays when the watcher stops.
  private static func isWatchersOwn(_ name: String, _ entry: GitFolderEntry) -> Bool {
    switch (name, entry) {
    case ("fsmonitor--daemon.ipc", .socket): return true
    case ("fsmonitor--daemon", .folder(let inside)):
      return inside.allSatisfy { name, entry in
        guard name == "cookies", case .folder(let cookies) = entry else { return false }
        return cookies.values.allSatisfy { $0 == .file(size: 0) }
      }
    default: return false
    }
  }

  /// The first entry, by name, that sbd can't show to be safe to delete with the worktree or to be a tool's
  /// file, or nil. `entries` holds what is in the worktree's git folder.
  public static func unknownEntry(inGitFolder entries: [String: GitFolderEntry]) -> String? {
    for (name, entry) in entries.sorted(by: { $0.key < $1.key }) {
      switch (name, entry) {
      case _ where isWatchersOwn(name, entry): continue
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
  /// deletes such a folder, so this also names a hook, a file of attributes, the text of a commit message, and a tool's
  /// file. A mirror has no index, and git can list its refs in `info/refs` for a web server. The caller checks what is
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
      case _ where isWatchersOwn(name, entry): continue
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
