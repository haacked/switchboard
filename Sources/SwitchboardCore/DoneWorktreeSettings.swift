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

  /// Reads the section and never fails. It logs each key that it can't read and lists it in `unread`. A missing or
  /// null section gives the defaults.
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
