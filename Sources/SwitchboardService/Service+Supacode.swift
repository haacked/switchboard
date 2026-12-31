import Foundation
import SwitchboardCore

/// Supacode locks the worktrees that `sb new` makes, and `git worktree
/// remove` refuses a locked worktree. sbd asks Supacode to delete such a
/// worktree instead, and never unlocks one or forces git.
extension Service {
  /// True when the reason that `git worktree list --porcelain -z` prints
  /// after `locked` is Supacode's JSON, whose `owner` is `supacode`.
  static func isSupacodeLock(_ reason: Substring) -> Bool {
    JSON.parse(reason.trimmingCharacters(in: .whitespaces))?["owner"]?.string == "supacode"
  }

  /// Throws unless Supacode can delete the worktree at `path`: the site is this Mac, where Supacode runs, and
  /// sbd can find supacode.
  func requireSupacode(for path: String, at site: any SessionSite) throws {
    if let host = site.hostName {
      throw APIError(
        "Supacode locked \(path) on \(host), and Supacode runs on this Mac, so sbd can't delete it. Unlock it with `git worktree unlock` on \(host) first."
      )
    }
    _ = try supacodeExecutable()
  }

  /// The supacode program, or throws when sbd can't find it.
  func supacodeExecutable() throws -> String {
    guard let path = findExecutable(config.supacode) else {
      throw APIError("Supacode locked the worktree, and sbd can't find \(config.supacode) to delete it.")
    }
    return path
  }

  /// Removes the linked worktree that git lists at `path`. A worktree that
  /// Supacode locked goes through `supacode worktree delete`, and any other
  /// through `git worktree remove`, which refuses every other lock. It reads
  /// the lock again, so it acts on the lock that git lists now. Supacode runs `git branch -D` on the
  /// worktree's branch when its `deleteBranchOnDeleteWorktree` setting is on.
  /// sbd's checks decide whether the branch goes, so a branch that Supacode
  /// deleted comes back at the tip and with the config that it had.
  func removeWorktree(_ repo: String, _ path: String, at site: any SessionSite) throws {
    guard let entry = try worktreeEntry(repo, holding: path, at: site), entry.lockedBySupacode else {
      _ = try gitOutput(repo, ["worktree", "remove", path], at: site, limit: .unlimited)
      return
    }
    try requireSupacode(for: entry.path, at: site)
    let kept: (name: String, tip: String, config: [(String, String)])? = try {
      guard let name = entry.branch, let tip = entry.head else { return nil }
      return (name, tip, try branchConfig(repo, name, at: site))
    }()
    // Supacode runs on this Mac, not at `site`.
    let result = try runCommand(
      try supacodeExecutable(), ["worktree", "delete", "--worktree", Self.supacodeID(entry.path), "--background"],
      timeout: 200)
    guard result.status == 0 else {
      let output = (result.stderr + result.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
      throw APIError(
        "supacode couldn't delete the worktree \(entry.path): \(output.isEmpty ? "exit \(result.status)" : output)")
    }
    // sbd restores the branch before the check below, which can fail. The empty old value makes git refuse when
    // the ref exists, so no read of the ref comes first that could fail and skip the restore.
    if let kept {
      let restored = try runGit(
        repo, ["update-ref", "refs/heads/\(kept.name)", kept.tip, ""], at: site, limit: .unlimited)
      if restored.status == 0 {
        restoreBranchConfig(repo, kept.name, kept.config, at: site)
      } else if try !branchExists(repo, kept.name, at: site) {
        throw APIError("sbd couldn't restore \(kept.name) at \(kept.tip): \(restored.problem)")
      }
    }
    guard try worktreeEntry(repo, holding: path, at: site) == nil else {
      throw APIError("supacode reported that it deleted \(entry.path), but git still lists the worktree.")
    }
  }

  /// Puts back the config entries that the branch had before Supacode deleted it, when none are left. `git branch -D`
  /// removes them together, or leaves them all when the config is locked. It logs each entry that git can't write, and
  /// stops when the config stays locked or git doesn't answer. After a lock, it writes only while the branch's settings are the entries that
  /// it added, because another process can give the branch new settings during the wait.
  private func restoreBranchConfig(
    _ repo: String, _ branch: String, _ config: [(String, String)], at site: any SessionSite
  ) {
    var added: [(String, String)] = []
    func hasOnlyAdded() -> Bool {
      do {
        // `==` on strings ignores the Unicode form of a value, and git keeps it.
        return try branchConfig(repo, branch, at: site, limit: .unlimited).elementsEqual(added) {
          $0.0 == $1.0 && $0.1.utf8.elementsEqual($1.1.utf8)
        }
      } catch {
        logLine("sbd stops restoring the settings of \(branch) in the git config of \(repo): \(error)")
        return false
      }
    }
    guard hasOnlyAdded() else { return }
    for (key, value) in config {
      let args = ["config", "--local", "--add", key, value]
      do {
        let r = try writeGitConfig(repo, args, at: site, again: hasOnlyAdded)
        if r.status == 0 {
          added.append((key, value))
          continue
        }
        logLine("sbd couldn't restore \(key) in the git config of \(repo): \(r.problem)")
        if Self.configLocked(r, repo, args) { return }
      } catch {
        logLine("sbd couldn't restore \(key) in the git config of \(repo): \(error)")
        return
      }
    }
  }

  /// Supacode's id for a worktree: its absolute path with a trailing slash, percent-encoded.
  static func supacodeID(_ path: String) -> String {
    let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    let folder = path.hasSuffix("/") ? path : path + "/"
    return folder.addingPercentEncoding(withAllowedCharacters: unreserved) ?? folder
  }

  /// The branch to delete with a worktree that Supacode locked, and its tip.
  /// It is nil, so the branch stays, unless origin/main contains the tip. A
  /// squash merge leaves the tip outside origin/main. It is nil too when `mayBeBase` holds. Throws when the
  /// worktree doesn't have the session's branch checked out, and when `pr`
  /// merged but is not the branch's own PR.
  func supacodeBranch(
    _ session: Session, pr: PullRequest?, at site: any SessionSite
  ) throws -> (name: String, tip: String)? {
    let branch = try checkedOutBranch(session, at: site)
    // A PR that the transcript linked from another checkout can be merged
    // while the session's own branch has none.
    if pr?.state == .merged { _ = try requireMergedPR(pr, of: branch.name) }
    guard try !mayBeBase(branch.name, pr: pr, in: session.cwd, at: site) else { return nil }
    return try isInMain(session.cwd, branch.tip, at: site) ? branch : nil
  }

  /// `mayBeBase(_:pr:originHead:)` with the ref that git's `origin/HEAD` names in `dir`.
  private func mayBeBase(_ branch: String, pr: PullRequest?, in dir: String, at site: any SessionSite) throws -> Bool {
    let head = try runGit(dir, ["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"], at: site)
    return Self.mayBeBase(
      branch, pr: pr, originHead: head.status == 0 ? head.stdout.trimmingCharacters(in: .newlines) : nil)
  }

  /// Whether `branch` is main, a base branch of `pr`, or the repo's default branch, or sbd can't tell which branch is
  /// the default. `originHead` is the ref that `origin/HEAD` names, or nil when git has none. It names the default
  /// branch. `pr` can be a PR of another repo that the transcript linked, so it never shows that `branch` is no base
  /// branch.
  static func mayBeBase(_ branch: String, pr: PullRequest?, originHead: String?) -> Bool {
    if branch == "main" || pr?.isBase(branch) == true { return true }
    guard let originHead else { return true }
    return originHead == "refs/remotes/origin/\(branch)"
  }

  /// Deletes the branch that `supacodeBranch` returned, after the worktree is
  /// gone, when origin/main still contains its tip and no worktree has it
  /// checked out. Returns false when the branch stays.
  func deleteBranchInMain(
    _ repo: String, _ branch: (name: String, tip: String), at site: any SessionSite
  ) throws -> Bool {
    guard try branchExists(repo, branch.name, at: site) else { throw APIError("\(branch.name) no longer exists.") }
    guard try isInMain(repo, branch.tip, at: site) else { return false }
    try requireNotCheckedOut(repo, branch.name, at: site)
    try deleteBranchRef(repo, branch, at: site)
    return true
  }
}
