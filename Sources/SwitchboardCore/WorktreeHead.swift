import Foundation

/// What a worktree has checked out.
public struct WorktreeHead: Codable, Equatable, Sendable {
  /// The kind of the event that records it.
  public static let event = "worktree-head"

  /// The full id of the commit.
  public var commit: String
  /// nil when HEAD is detached.
  public var branch: String?

  public init(commit: String, branch: String?) {
    self.commit = commit
    self.branch = branch
  }

  /// Parses the output of `git rev-parse` with `revParseArgs`. It is nil when the folder is not the top of its checkout,
  /// because git then read the repository of a parent folder. It is also nil when git names no ref for HEAD, as when a
  /// tag has the name HEAD.
  public init?(revParse output: String) {
    let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
    guard lines.count >= 3, lines[0].isEmpty, !lines[1].isEmpty, !lines[2].isEmpty else { return nil }
    let heads = "refs/heads/"
    commit = String(lines[1])
    branch = lines[2].hasPrefix(heads) ? String(lines[2].dropFirst(heads.count)) : nil
  }

  /// One command reads both values, so a checkout between two commands can't pair a commit with another branch.
  public static let revParseArgs = ["rev-parse", "--show-prefix", "HEAD", "--symbolic-full-name", "HEAD"]
}
