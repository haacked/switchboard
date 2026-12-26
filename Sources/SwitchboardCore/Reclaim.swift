import Foundation

/// How a reclaim sorts a path that `git status --ignored=matching` lists.
public enum IgnoredPath {
  public enum Kind: String, Codable, Sendable {
    /// The path matches a keep glob, so a reclaim never deletes it.
    case keep
    /// A tool makes the path again, so a reclaim may delete it.
    case rebuildable
    /// Neither, so a reclaim leaves it in place.
    case unknown
  }

  /// Sorts `path`, which is relative to the worktree's root and ends in a slash when it is a folder. The keep check
  /// runs first. A keep glob matches the path or one of the folders above it, from the root, with `fnmatch` rules in
  /// which `*` does not cross a slash. So `.notes` keeps only the top-level folder. A folder that a longer keep glob
  /// may reach into is kept too, because git lists a wholly ignored folder as one path. A glob's leading and trailing
  /// slashes don't count, so `/build/` keeps what `build` keeps. A path is rebuildable when `BuildOutput.rebuildable`
  /// says so with `rebuildable` as its extra names.
  public static func classify(_ path: String, keep: [String], rebuildable: Set<String>) -> Kind {
    // The prefixes below have no leading or trailing slash. `fnmatch` matches no glob that has one.
    let path = asGitLists(path)
    let keep = keep.map { asGitLists($0).trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
      .filter { !$0.isEmpty }
    let parts = path.split(separator: "/").map(String.init)
    guard !parts.isEmpty else { return .unknown }
    for end in 1...parts.count {
      let prefix = parts[..<end].joined(separator: "/")
      if keep.contains(where: { fnmatch($0, prefix, FNM_PATHNAME) == 0 }) { return .keep }
    }
    if keep.contains(where: { reaches($0, into: parts) }) { return .keep }
    return BuildOutput.rebuildable(path, also: rebuildable) ? .rebuildable : .unknown
  }

  /// The path as git lists it. On macOS, git lists a name in its composed form, whatever form the disk or config.json
  /// has.
  public static func asGitLists(_ path: String) -> String {
    #if os(macOS)
      return path.utf8.allSatisfy { $0 < 0x80 } ? path : path.precomposedStringWithCanonicalMapping
    #else
      return path
    #endif
  }

  /// Whether `glob` has more parts than `parts` and its first parts match them, so it may name a path inside them.
  private static func reaches(_ glob: String, into parts: [String]) -> Bool {
    let globParts = glob.split(separator: "/").map(String.init)
    guard globParts.count > parts.count else { return false }
    return zip(globParts, parts).allSatisfy { fnmatch($0, $1, FNM_PATHNAME) == 0 }
  }
}

/// Whether `path` is `root` or a path below it. It resolves no symlink. On macOS, git lists the composed form of a name,
/// `readdir` gives the form on the disk, and a volume finds the file by either one. Swift joins a slash with a combining
/// mark that follows it, so `hasPrefix` misses a name that starts with one.
public func isPath(_ path: String, atOrBelow root: String) -> Bool {
  let (path, root) = (Array(IgnoredPath.asGitLists(path).utf8), Array(IgnoredPath.asGitLists(root).utf8))
  let slash = UInt8(ascii: "/")
  guard path.starts(with: root) else { return false }
  return path.count == root.count || root.last == slash || path[root.count] == slash
}

/// Whether `folder` is `root` or a folder inside it. A reclaim deletes ignored paths anywhere below its session's
/// folder. The paths match as text, or with their symlinks resolved on this Mac. Names that are gone match in any
/// letter case, because nothing can read how the volume spells them. With `unreadIsInside`, a path that has a part
/// that the process can't read is inside. Tests pass `resolve` to change a folder between two lookups.
public func isFolderPath(
  _ folder: String, atOrInside root: String, unreadIsInside: Bool = false,
  resolve: (String) -> ResolvedFolder = { resolvedFolder($0) }
) -> Bool {
  guard !folder.isEmpty, !root.isEmpty else { return false }
  if isPath(folder, atOrBelow: root) { return true }
  var inner = resolve(folder)
  var outer = resolve(root)
  // git can make the folder between the two lookups. The answers then describe two states of the disk.
  for _ in 0..<5 {
    let again = resolve(folder)
    if again == inner { break }
    inner = again
    outer = resolve(root)
  }
  if unreadIsInside, inner.unread || outer.unread { return true }
  // The whole paths still match when the folder appeared and went away again between the lookups.
  let whole = { (split: ResolvedFolder) in
    split.gone.reduce(split.real) { ($0 as NSString).appendingPathComponent($1) }
  }
  if isPath(whole(inner), atOrBelow: whole(outer)) { return true }
  guard !outer.gone.isEmpty else { return false }
  // A folder inside one that is gone has the same deepest folder that exists.
  return inner.real == outer.real && inner.gone.count >= outer.gone.count
    && zip(inner.gone, outer.gone).allSatisfy { $0.caseInsensitiveCompare($1) == .orderedSame }
}

/// `unread` says that a lookup failed for another reason than a missing file, or that the path isn't absolute, so
/// `gone` can hold a name that exists.
public typealias ResolvedFolder = (real: String, gone: [String], unread: Bool)

/// The deepest folder of the path that exists on this Mac, with every symlink resolved, and the names below it that
/// are gone. A symlink whose target is gone counts as the target's path.
public func resolvedFolder(_ path: String) -> ResolvedFolder {
  guard path.hasPrefix("/") else { return (path, [], true) }
  var rest = path
  var gone: [String] = []
  var unread = false
  var links = 0
  while true {
    if let real = realPath(rest) { return (real, gone, unread) }
    if errno != ENOENT { unread = true }
    guard rest != "/" else { return (path, [], true) }
    let parent = (rest as NSString).deletingLastPathComponent
    // The kernel follows at most 32 symlinks in one path.
    if links < 32, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: rest) {
      links += 1
      rest = target.hasPrefix("/") ? target : (parent as NSString).appendingPathComponent(target)
    } else {
      let name = (rest as NSString).lastPathComponent
      if name != "." { gone.insert(name, at: 0) }
      rest = parent
    }
  }
}

/// A slim reclaim of a session's worktree: sbd deleted the ignored paths that a tool makes again, and the session's
/// next start of claude first runs the repo's restore command.
public struct Reclaim: Codable, Equatable, Sendable {
  public enum State: String, Codable, Sendable {
    /// sbd recorded the paths and is moving them to the trash.
    case reclaiming
    /// The paths are gone. Nothing has asked for claude since.
    case reclaimed
    /// The restore command runs, or waits for a slot while `restoreSince` is nil.
    case restoring
    /// The restore command failed, timed out, or stopped when sbd did. `failure` says how.
    case failed
  }

  public var state: State
  /// When the reclaim started, in ms since the epoch.
  public var at: Int64
  /// The GitHub `owner/name` whose `reclaim.repos` entry names the restore command, read again at each restore.
  public var repository: String
  /// The paths that the reclaim moves to the trash, relative to the session's folder, as git listed them. The record
  /// drops them once the moves end.
  public var paths: [String]
  /// How much free space the volume gained once the trash's copy of the paths was deleted, or nil until then.
  public var freedBytes: Int64?
  /// When the restore's command started, or nil while the restore waits for a slot.
  public var restoreSince: Int64?
  /// The pid of the restore's first process, which leads the restore's process group, and that process's start time.
  /// A restart of sbd stops the group by them.
  public var restorePid: Int?
  public var restoreStart: Int64?
  /// Why the last restore failed.
  public var failure: String?
  /// The trigger of the launch that the end of the restore makes, set when something asked for claude while the
  /// reclaim held it.
  public var launch: LaunchTrigger?

  /// Whether the restore waits for a slot under `maxConcurrentRestores`.
  public var waitsForSlot: Bool { state == .restoring && restoreSince == nil }

  /// Forgets the restore that ran, so the record names no process and no start time.
  public mutating func endRestoreRun() {
    restoreSince = nil
    restorePid = nil
    restoreStart = nil
  }

  public init(state: State, at: Int64, repository: String, paths: [String]) {
    self.state = state
    self.at = at
    self.repository = repository
    self.paths = paths
  }
}

/// config.json's `reclaim` section: which ignored paths a reclaim keeps or may delete, and the command that puts the
/// deleted paths back.
public struct ReclaimSettings: Codable, Equatable, Sendable {
  /// One repository's settings, keyed by its GitHub `owner/name`.
  public struct Repo: Codable, Equatable, Sendable {
    /// The command that a login shell runs in the session's folder before claude starts, such as a dependency
    /// install. A repo without one can't be reclaimed.
    public var restore: String?
    /// Keep globs that apply besides the section's `keep`.
    public var keep: [String] = []
    /// Names that count as rebuildable besides `BuildOutput`'s.
    public var rebuildable: [String] = []

    public init(restore: String? = nil, keep: [String] = [], rebuildable: [String] = []) {
      self.restore = restore
      self.keep = keep
      self.rebuildable = rebuildable
    }
  }

  public var restoreTimeoutSeconds = 1800.0
  public var maxConcurrentRestores = 2
  public var keep = [".notes", ".env", ".env.*", ".claude/settings.local.json"]
  public var repos: [String: Repo] = [:]
  /// The fields of the section whose value sbd couldn't read, such as `reclaim.repos.acme/widgets.keep`. A reclaim
  /// refuses while one is listed, because a keep rule that sbd skipped protects no file.
  public var unread: [String] = []

  private enum CodingKeys: String, CodingKey { case restoreTimeoutSeconds, maxConcurrentRestores, keep, repos }

  static let maxRestoreTimeout = 86_400.0
  static let maxRestores = 16

  public init() {}

  public init(from decoder: Decoder) throws {
    self.init(parsing: try JSON(from: decoder))
  }

  /// Reads the section and never fails, as `SettingsSection` describes. A value that it can't read is logged, keeps
  /// its default, and is listed in `unread`.
  public init(parsing json: JSON?) {
    guard let section = SettingsSection(json, name: "reclaim") else {
      if let json, json != .null { unread.append("reclaim") }
      return
    }
    var skipped: [String] = []
    func field<T>(_ section: SettingsSection, _ key: String, must: String, _ read: (JSON) -> T?) -> T? {
      let value = section.field(key, must: must, read)
      if value == nil, section.fields[key] != nil { skipped.append("\(section.name).\(key)") }
      return value
    }
    restoreTimeoutSeconds =
      field(section, "restoreTimeoutSeconds", must: "a number of seconds from 1 to \(Int(Self.maxRestoreTimeout))") {
        $0.double.flatMap { (1...Self.maxRestoreTimeout).contains($0) ? $0 : nil }
      } ?? restoreTimeoutSeconds
    maxConcurrentRestores =
      field(section, "maxConcurrentRestores", must: "a whole number from 1 to \(Self.maxRestores)") {
        $0.int.flatMap { (1...Self.maxRestores).contains($0) ? $0 : nil }
      } ?? maxConcurrentRestores
    keep = field(section, "keep", must: "a list of globs", \.strings) ?? keep
    let repoFields = field(section, "repos", must: "an object of owner/name keys") { $0.object } ?? [:]
    for (name, value) in repoFields.sorted(by: { $0.key < $1.key }) {
      guard let repo = SettingsSection(value, name: "reclaim.repos.\(name)") else {
        skipped.append("reclaim.repos.\(name)")
        continue
      }
      repos[name] = Repo(
        restore: field(repo, "restore", must: "a command") {
          $0.string.flatMap { $0.allSatisfy(\.isWhitespace) ? nil : $0 }
        },
        keep: field(repo, "keep", must: "a list of globs", \.strings) ?? [],
        rebuildable: field(repo, "rebuildable", must: "a list of names", \.strings) ?? [])
    }
    unread = skipped
  }

  /// The settings of `repository`, an `owner/name` compared without case.
  public func repo(_ repository: String) -> Repo? {
    repos.first { Dependencies.sameRepo($0.key, repository) }?.value
  }

  /// What `IgnoredPath.classify` takes for a worktree of `repository`: the section's own rules and that repository's.
  public func rules(for repository: String?) -> (keep: [String], rebuildable: Set<String>) {
    let repo = repository.flatMap(repo)
    return (keep + (repo?.keep ?? []), Set(repo?.rebuildable ?? []))
  }
}

extension Session {
  /// Why claude can't start now, or nil: a pause, or a reclaim whose files come back first.
  public var startHold: String? {
    Pause.blocker(self) ?? reclaim.map { _ in "reclaimed; its files come back before claude starts" }
  }
}
