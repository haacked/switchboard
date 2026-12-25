import Foundation

/// The file of a marketplace: a path in a GitHub repository, written `owner/name:path`. sbd reads the file at the
/// repository's default branch.
public struct MarketplaceRef: Hashable, Codable, Sendable {
  public static let builtIn = try! MarketplaceRef("haacked/switchboard:extensions/marketplace.json")

  /// The ref as written.
  public let text: String
  public let repo: String
  public let path: String

  public init(_ text: String) throws {
    guard let colon = text.firstIndex(of: ":") else {
      throw APIError("a marketplace needs the form owner/name:path, such as acme/extensions:marketplace.json")
    }
    repo = String(text[..<colon])
    path = String(text[text.index(after: colon)...])
    try RepoFile.check(repo: repo, path: path)
    self.text = text
  }

  /// The file's path for `gh api`.
  public var apiPath: String { RepoFile.apiPath(repo: repo, path: path) }

  /// GitHub ignores the case of a repository's name.
  private var identity: [String] { [repo.lowercased(), path] }

  public static func == (a: Self, b: Self) -> Bool { a.identity == b.identity }

  public func hash(into hasher: inout Hasher) { hasher.combine(identity) }

  public init(from decoder: Decoder) throws {
    try self.init(try decoder.singleValueContainer().decode(String.self))
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.singleValueContainer()
    try c.encode(text)
  }
}

/// One version of a manifest in a GitHub repository.
public struct ExtensionPin: Codable, Equatable, Sendable {
  public let repo: String
  public let path: String
  /// 40 lowercase hex digits, so a branch or a tag, which can move, is no pin.
  public let commit: String
  /// The SHA-256 of the file's bytes, as 64 lowercase hex digits.
  public let sha256: String

  public init(repo: String, path: String, commit: String, sha256: String) throws {
    try RepoFile.check(repo: repo, path: path)
    guard Self.isHex(commit, digits: 40) else { throw APIError("commit isn't 40 lowercase hex digits") }
    guard Self.isHex(sha256, digits: 64) else { throw APIError("sha256 isn't 64 lowercase hex digits") }
    self.repo = repo
    self.path = path
    self.commit = commit
    self.sha256 = sha256
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      repo: try c.decode(String.self, forKey: .repo), path: try c.decode(String.self, forKey: .path),
      commit: try c.decode(String.self, forKey: .commit), sha256: try c.decode(String.self, forKey: .sha256))
  }

  /// The file's path for `gh api`, at the pinned commit.
  public var apiPath: String { "\(RepoFile.apiPath(repo: repo, path: path))?ref=\(commit)" }

  /// The path for `gh api` that compares the default branch with the pinned commit. GitHub lists the changed files on
  /// page 1 only, so page 2 keeps the answer small.
  public var comparePath: String {
    DeployedAncestry.comparePath(repository: repo, deployed: "HEAD", merge: commit) + "?per_page=1&page=2"
  }

  private static func isHex(_ text: String, digits: Int) -> Bool {
    text.utf8.count == digits && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
  }
}

/// A file in a GitHub repository, as `gh api` names it.
private enum RepoFile {
  /// Throws unless both hold only letters, digits, and `_.-` between their slashes, with no empty, `.`, or `..` part.
  /// Any other text could change which file or which query `gh api` asks for.
  static func check(repo: String, path: String) throws {
    guard Issues.validRepo(repo) else { throw APIError("repo isn't a GitHub repository, such as acme/extensions") }
    guard GitLab.validPath(path, minParts: 1) else {
      throw APIError("path isn't the path of a file in the repository, in letters, digits, and _.-/")
    }
  }

  static func apiPath(repo: String, path: String) -> String { "repos/\(repo)/contents/\(path)" }
}

/// Where an installed extension came from. In JSON, the pin's fields are beside the other two.
public struct ExtensionOrigin: Codable, Equatable, Sendable {
  public let marketplace: MarketplaceRef
  public let publisher: String
  public let pin: ExtensionPin

  public init(marketplace: MarketplaceRef, publisher: String, pin: ExtensionPin) {
    self.marketplace = marketplace
    self.publisher = publisher
    self.pin = pin
  }

  private enum CodingKeys: CodingKey { case marketplace, publisher }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    marketplace = try c.decode(MarketplaceRef.self, forKey: .marketplace)
    publisher = try c.decode(String.self, forKey: .publisher)
    pin = try ExtensionPin(from: decoder)
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(marketplace, forKey: .marketplace)
    try c.encode(publisher, forKey: .publisher)
    try pin.encode(to: encoder)
  }
}

/// One extension that a marketplace offers.
public struct MarketplaceEntry: Codable, Equatable, Sendable {
  public let id: String
  public let name: String
  public let description: String
  public let publisher: String
  public let source: ExtensionPin
}

/// An entry that sbd can't offer.
public struct SkippedEntry: Codable, Equatable, Sendable {
  /// nil when the entry has no valid id.
  public let id: String?
  /// Why sbd skipped it. The text starts with the id, or with the entry's place in the file.
  public let text: String
}

/// What a marketplace's file says.
public struct MarketplaceFile: Equatable, Sendable {
  public static let maxBytes = 256 * 1024
  public static let maxEntries = 500

  public let name: String
  public let entries: [MarketplaceEntry]
  public let problems: [SkippedEntry]

  /// Reads a file of schema 1. An entry that breaks a rule is skipped, and any other error fails the file.
  public init(text: String) throws {
    var r = try ManifestReader(file: text, "the marketplace", maxBytes: Self.maxBytes)
    name = try r.text("name", max: 60)
    guard let values = try r.require("extensions").array else { throw APIError("extensions isn't a list") }
    guard values.count <= Self.maxEntries else {
      throw APIError("extensions holds more than \(Self.maxEntries) entries")
    }
    do { try r.finish() } catch { throw APIError(ExtensionManifest.plainError(error)) }

    // The bad entries count too, so whether an id is offered doesn't depend on what else is wrong with its twin.
    let uses = Dictionary(values.compactMap { $0["id"]?.string }.map { ($0, 1) }, uniquingKeysWith: +)
    var entries: [MarketplaceEntry] = []
    var problems: [SkippedEntry] = []
    for (index, value) in values.enumerated() {
      do {
        let entry = try ManifestReader.read(value, at: "", Self.entry)
        guard uses[entry.id] == 1 else { throw APIError("the marketplace has more than one entry with this id") }
        entries.append(entry)
      } catch {
        let id = value["id"]?.string.flatMap { ExtensionManifest.idProblem($0) == nil ? $0 : nil }
        let text = "\(id ?? "extensions[\(index)]"): \(error)"
        problems.append(SkippedEntry(id: id, text: ExtensionManifest.plainError(APIError(text))))
      }
    }
    self.entries = entries
    self.problems = problems
  }

  private static func entry(_ r: inout ManifestReader) throws -> MarketplaceEntry {
    let id = try r.extensionId()
    // An entry with code can have other keys, so its reason comes before theirs.
    if try r.bool("runsCode", default: false) {
      throw APIError("runs code on this Mac, which Switchboard doesn't support yet")
    }
    let source = try ManifestReader.read(try r.require("source"), at: "source") { r in
      let (repo, path) = (try r.text("repo"), try r.text("path"))
      let (commit, sha256) = (try r.text("commit"), try r.text("sha256"))
      do {
        return try ExtensionPin(repo: repo, path: path, commit: commit, sha256: sha256)
      } catch {
        throw APIError("source.\(error)")
      }
    }
    return MarketplaceEntry(
      id: id, name: try r.text("name", max: 60), description: try r.optionalText("description", max: 500) ?? "",
      publisher: try r.text("publisher", max: 60), source: source)
  }
}

/// What the last read of one marketplace gave.
public struct MarketplaceListing: Codable, Equatable, Sendable {
  public let marketplace: MarketplaceRef
  /// nil when the read failed.
  public let name: String?
  public let entries: [MarketplaceEntry]
  public let problems: [SkippedEntry]
  /// Why the read failed, or nil.
  public let error: String?

  public init(marketplace: MarketplaceRef, file: MarketplaceFile) {
    self.marketplace = marketplace
    name = file.name
    entries = file.entries
    problems = file.problems
    error = nil
  }

  public init(marketplace: MarketplaceRef, error: String) {
    self.marketplace = marketplace
    name = nil
    entries = []
    problems = []
    self.error = error
  }

  /// Why the listing can't say what it offers for the id, or nil.
  public func problem(of id: String) -> String? { error ?? problems.first { $0.id == id }?.text }
}

/// GitHub's answer for `repos/<repo>/contents/<path>`.
public enum GitHubContents {
  /// The exact bytes of the file, of which there can be `maxBytes`. It refuses the answer for a folder, and for a file
  /// over 1 MB, which GitHub gives without its content.
  public static func data(_ answer: String, maxBytes: Int) throws -> Data {
    guard let answer = JSON.parse(answer) else { throw APIError("GitHub's answer isn't JSON") }
    guard answer["type"]?.string == "file" else { throw APIError("GitHub's answer isn't about a file") }
    guard answer["encoding"]?.string == "base64", let content = answer["content"]?.string,
      // GitHub breaks the base64 into lines. `.ignoreUnknownCharacters` would also skip characters that are wrong.
      let data = Data(base64Encoded: Data(content.utf8.filter { $0 != 0x0A && $0 != 0x0D }))
    else { throw APIError("GitHub's answer doesn't hold the file's content in base64") }
    guard data.count <= maxBytes else { throw APIError("the file is over \(maxBytes / 1024) KB") }
    return data
  }
}

/// What an install or an update would put in place, for the person who approves it.
public struct ExtensionOffer: Codable, Equatable, Sendable {
  /// The installed extension that the offer replaces.
  public struct Replaced: Codable, Equatable, Sendable {
    /// nil for a local file.
    public let source: ExtensionOrigin?
  }

  public let id: String
  public let name: String
  public let version: String
  public let description: String
  /// nil for a local file.
  public let source: ExtensionOrigin?
  /// The SHA-256 of the manifest's bytes.
  public let sha256: String
  public let permissions: ExtensionPermissions
  /// nil when no extension with the id is installed.
  public let replaces: Replaced?
  /// The set of the installed manifest, or nil unless the user approved it.
  public let approvedPermissions: ExtensionPermissions?
  /// False only when the user approved the same set, from the same repository and the same publisher.
  public let needsReview: Bool

  /// `installed` is the entry of the extension with the manifest's id, and `installedPermissions` is the set of its
  /// manifest. Both are nil for a new extension.
  public init(
    manifest: ExtensionManifest, source: ExtensionOrigin?, sha256: String, installed: InstalledExtension?,
    installedPermissions: ExtensionPermissions?
  ) {
    id = manifest.id
    name = manifest.name
    version = manifest.version
    description = manifest.description
    self.source = source
    self.sha256 = sha256
    permissions = manifest.permissions
    replaces = installed.map { Replaced(source: $0.source) }
    // The hashes decide, because `==` calls two sets equal that differ only in how a letter with an accent is encoded.
    let approved = installedPermissions.flatMap { $0.hash == installed?.approved ? $0 : nil }
    approvedPermissions = approved
    if let source, let old = installed?.source {
      needsReview =
        approved?.hash != permissions.hash || source.pin.repo != old.pin.repo || source.publisher != old.publisher
    } else {
      needsReview = true
    }
  }
}
