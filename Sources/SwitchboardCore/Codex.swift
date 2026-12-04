import Foundation

/// A Codex account is a CODEX_HOME folder, such as ~/.codex or
/// ~/.codex-work. Codex keeps its login, settings, and rollouts there. The
/// folder counts as an account even when it holds no login file, because a
/// keyring login leaves none.
public struct CodexAccount: Hashable, Sendable {
  /// The normalized folder.
  public let folder: String

  public init(folder: String) { self.folder = ClaudeAccount.normalize(folder) }

  /// The folder's name without its leading dot when it is named like a Codex
  /// folder, so ~/.codex is "codex" and ~/.codex-work is "codex-work". The
  /// agent stays in the name, so a Claude and a Codex folder with the same
  /// suffix get different names. Any other folder's name is its last path
  /// component.
  public var name: String {
    let last = (folder as NSString).lastPathComponent
    return Self.isNamedLikeCodex(folder) ? String(last.dropFirst()) : last
  }

  /// Sets CODEX_HOME to the folder.
  public func apply(to env: inout [String: String]) {
    env["CODEX_HOME"] = folder
  }

  /// The command that signs the account in, for the user to run. Login is
  /// interactive, so sbd never runs it.
  public var loginCommand: String { "CODEX_HOME=\(shellQuote(folder)) codex login" }

  /// Why the folder can't be a Codex account although something names it
  /// one: it holds a Claude login, or it is named like a Claude folder. Such
  /// a folder matches both kinds, so sbd refuses it instead of guessing its
  /// kind.
  public var clash: String? {
    if ClaudeAccount.isNamedLikeClaude(folder) {
      return "\(folder) is named like a Claude folder, so it is no Codex account"
    }
    if ClaudeAccount(folder: folder).holdsAccount {
      return "\(folder) holds a Claude login (.claude.json), so it is no Codex account"
    }
    return nil
  }

  /// Whether the folder is named ~/.codex or ~/.codex-<something>. A Mac's
  /// file system usually ignores case, so ~/.Codex-x can be the folder
  /// ~/.codex-x. A guard that keeps Claude out of Codex folders passes
  /// `ignoringCase`.
  public static func isNamedLikeCodex(_ folder: String, ignoringCase: Bool = false) -> Bool {
    let name = (ClaudeAccount.normalize(folder) as NSString).lastPathComponent
    let last = ignoringCase ? name.lowercased() : name
    return last == ".codex" || (last.hasPrefix(".codex-") && last.count > ".codex-".count)
  }

  /// Why a guard counts the folder as a Codex folder, or nil when it doesn't: the folder is named like a Codex
  /// folder in any case, or `codexHomes` lists it. A folder that also holds a Claude login counts.
  public static func whyCodex(_ folder: String, codexHomes: [String]?) -> String? {
    let folder = ClaudeAccount.normalize(folder)
    if isNamedLikeCodex(folder, ignoringCase: true) { return "\(folder) is named like a Codex folder" }
    let listed = codexHomes?.contains { home in
      let home = ClaudeAccount.normalize(home)
      return home == folder || (home.caseInsensitiveCompare(folder) == .orderedSame && sameFolder(home, folder))
    }
    if listed == true { return "codexHomes lists \(folder)" }
    return nil
  }

  /// Whether both paths name one folder on disk. A case-insensitive volume gives two paths that differ only in
  /// case one folder, and a case-sensitive volume gives them two.
  private static func sameFolder(_ a: String, _ b: String) -> Bool {
    func identity(_ path: String) -> [AnyHashable]? {
      guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
        let volume = attributes[.systemNumber] as? AnyHashable, let file = attributes[.systemFileNumber] as? AnyHashable
      else { return nil }
      return [volume, file]
    }
    guard let first = identity(a) else { return false }
    return first == identity(b)
  }

  /// Each ~/.codex and ~/.codex-* folder among `names`, by name. `names` holds the entries of the home folder.
  /// `Account.survey` leaves out the ones with a `clash`.
  static func discover(_ names: [String], in home: String) -> [CodexAccount] {
    names.filter { isNamedLikeCodex($0) }.sorted().map { "\(home)/\($0)" }.filter(isDirectory)
      .map(CodexAccount.init(folder:))
  }
}
