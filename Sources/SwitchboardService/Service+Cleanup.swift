import Foundation
import SwitchboardCore

extension Service {
  /// Removes the worktree and the local branch of a session whose PR merged,
  /// and keeps the session in Done. Every check of `checkCleanup` runs first,
  /// and a turn that is running also refuses, so a refusal changes nothing.
  /// The checks run again after `finishPaneStop` returns, which waits for
  /// claude to exit, stops the session's own processes, and refuses while
  /// another process uses the folder. A refusal at that point
  /// leaves the session, the folder, and the branch.
  /// After the worktree is gone, the session records the cleanup whatever
  /// happens to the branch, because its folder is missing. A failed delete
  /// keeps the branch and throws. A caller inside the session is refused
  /// before anything stops, as `beginPaneStop` describes. So is a session
  /// that the removal job holds, or that `rm` or another `cleanup` is removing.
  func cleanup(_ args: JSON, caller: Caller) throws -> JSON {
    let command = "sb cleanup"
    let ancestry = try caller.ancestry(command: command)
    let (session, pr, sharedWith): (Session, PullRequest?, String?) = try queue.sync {
      let id = try lookup(args)
      guard !starting.contains(id) else { throw APIError("\(mention(id)) is starting") }
      if let refusal = removalRefusal(id) ?? boxDeleteRefusal(id) { throw refusal }
      let e = entries[id]!
      if e.facts.cleanedUp != nil { throw APIError("\(mention(id)) is already cleaned up") }
      try requireNoTurn(e)
      if let refusal = removingRefusal(id) { throw refusal }
      removing.insert(id)
      return (e.session, e.facts.pr, sharedSession(e.session))
    }
    defer { queue.sync { _ = removing.remove(session.id) } }
    let site = self.site(for: session)
    return try withSiteUse(site) {
      try awaitSite(site)
      var branchName = session.branch ?? ""
      var remote: String?
      // On a host, every check and every git command runs on one connection, and the scope's machine refuses
      // each command once one got no answer. After the worktree is gone, the cleanup is recorded even when the
      // scope's final check fails.
      let released = try releaseInScope("the cleanup of \(session.id)", at: site) { scope in
        let at = scope.site
        let (repo, branch, supacode, pr) = try checkCleanup(session, pr: pr, sharedWith: sharedWith, at: at)
        branchName = branch?.name ?? session.branch ?? ""
        // The branch's git config goes with the branch, and the worktree's own config goes with the worktree.
        // A branch that stays has its remote read too, because a later delete can remove both.
        remote = branchName.isEmpty ? nil : try trackedRemote(session.cwd, branchName, at: at)
        try stopPanes(
          of: session, in: scope, ancestry: ancestry, command: command, again: "run `\(command)` again",
          cancelRunsFirst: false,
          beforeInstall: {
            guard let e = entries[session.id], e.session.cwd == session.cwd, !starting.contains(session.id) else {
              throw APIError("\(session.mention) changed while it was being cleaned up")
            }
            try requireNoTurn(e)
          })
        _ = try checkCleanup(session, pr: pr, sharedWith: sharedWith, at: at)
        return try releaseFiles(
          session, repo: repo, branch: branch, supacode: supacode, pr: pr, branchName: branchName,
          tracked: remote.map { (repo, $0, branchName) }, folderGone: false, remoteBranch: nil, at: at)
      }
      let cleaned: [String: JSON] = [
        "worktree": .string(session.cwd), "branch": .string(branchName), "branch_removed": .bool(released.branch),
        // A later `sb rm --delete-remote-branch` deletes the branch from this remote.
        "remote": Self.remoteRecord(remote),
      ]
      queue.sync { _ = record(session.id, "cleanup", .object(cleaned)) }
      if let kept = released.keptBranch {
        throw APIError("Removed the worktree of \(session.mention), and kept \(branchName): \(kept.error)")
      }
      return ["cleaned": .string(session.id), "worktree": .string(session.cwd), "branch": .string(branchName)]
    }
  }

  /// The message of the first cleanup check that fails for the session with
  /// this PR, or nil when cleanup can run. The poller passes the PR it just
  /// read, because the session's facts may still hold the PR's earlier state.
  /// It runs git, so it runs off the state queue. For a session on a host, it
  /// does not wait for the host, and a host that is not ready blocks cleanup. `gitSeconds` caps each git read, as
  /// `SessionSite.gitSeconds` does. It throws `GitUnanswered` when a git read didn't answer, so the caller can ask
  /// again later.
  func cleanupBlocker(_ id: String, pr: PullRequest, gitSeconds: Double? = nil) throws -> String? {
    let (found, gone): ((Session, String?)?, String?) = queue.sync {
      guard let e = entries[id] else { return (nil, "\(mention(id)) is gone") }
      if let refusal = boxDeleteRefusal(id) { return (nil, "\(refusal)") }
      return ((e.session, sharedSession(e.session)), nil)
    }
    guard let (session, sharedWith) = found else { return gone }
    // This check is sbd's own read, so it takes no site use.
    do {
      _ = try site(for: session).scoped("the cleanup check of \(session.mention)") {
        try checkCleanup(
          session, pr: pr, sharedWith: sharedWith,
          at: CheckedSite($0.site, machine: $0.site.machine, gitSeconds: gitSeconds))
      }
      return nil
    } catch let unanswered as GitUnanswered {
      throw unanswered
    } catch {
      return "\(error)"
    }
  }

  /// Returns the repo, the branch with its tip, and the PR, or throws unless
  /// the PR merged the session's branch, sbd made the session's worktree and
  /// its folder exists, and `checkWorktreeIsLossless` and `checkBranchIsMerged`
  /// pass. Those two refuse a shared, locked, or dirty worktree, ignored files
  /// that are not build output, and a branch whose tip is not the merged PR's
  /// head commit. A worktree that Supacode locked passes the lock check, and
  /// its branch follows `supacodeBranch`, which may keep it. On a host, the PR
  /// counts only as `provenPR` finds it. The checks run git at `site`.
  private func checkCleanup(_ session: Session, pr: PullRequest?, sharedWith: String?, at site: any SessionSite)
    throws -> (repo: String, branch: (name: String, tip: String)?, supacode: Bool, pr: PullRequest)
  {
    guard let pr, pr.state != .open else {
      throw APIError("\(session.mention) has no merged PR.")
    }
    guard pr.state == .merged else {
      throw APIError("#\(pr.number) closed without merging, so its branch may hold the only copy of the work.")
    }
    guard session.repo != nil else {
      throw APIError(
        "sbd didn't make the worktree of \(session.mention) at \(session.cwd), so cleanup leaves it alone."
      )
    }
    guard try !folderIsGone(session.cwd, at: site) else {
      throw APIError("\(session.cwd) is gone. `sb rm --worktree` removes the session and the worktree's record.")
    }
    guard let proven = try provenPR(pr, of: session, in: session.cwd, at: site) else {
      throw APIError(
        "#\(pr.number) is not a PR of \(session.branch ?? "the branch") in the repo that \(session.cwd) pushes to, so it is no proof that the work merged."
      )
    }
    let (repo, supacode) = try checkWorktreeIsLossless(
      session, mergedPR: true, sharedWith: sharedWith, onlyBuildOutputIgnored: true, at: site)
    let branch =
      supacode
      ? try supacodeBranch(session, pr: proven, at: site) : try checkBranchIsMerged(session, pr: proven, at: site)
    return (repo, branch, supacode, proven)
  }

  /// Throws for a follow-up that hasn't started, and for a session whose
  /// folder is gone. tmux starts a pane whose folder is missing in the home
  /// folder. For a session on a host, it throws `HostUnread` unless the host answered the check, so a folder
  /// is reported gone only when the host said so. It throws `FolderGone` only when the site confirms that the
  /// folder does not exist. A folder that the site can't read throws an error that a later retry can pass, and so does
  /// a folder whose worktree `resume` is recreating or sbd is removing because the session was marked Done.
  func requireFolder(_ session: Session) throws {
    try refuseNotStarted(session)
    if let refusal = recreatingRefusal(session.id) ?? doneWorktreeRefusal(session.id) { throw refusal }
    let site = site(for: session)
    let exists: Bool
    do { exists = try site.confirmed("the folder of \(session.id)") { $0.exists(session.cwd) } } catch {
      // Every start checks the folder first, so the next one would wait for the same busy shell.
      if (error as? HostUnread)?.unsent == true { noteUnsentStart(session.id) }
      throw error
    }
    guard !exists else { return }
    guard try site.folderGone(session.cwd) else {
      throw APIError("\(session.cwd) can't be read, so \(session.mention) can't start there.")
    }
    if entries[session.id]?.facts.cleanedUp != nil {
      throw FolderGone(description: "\(session.mention) was cleaned up, and its worktree is gone.")
    }
    if worktreeSetAside(session) != nil, let refusal = doneWorktreeRefusal(folder: session.cwd) { throw refusal }
    let recreate =
      entries[session.id].map(canRecreateWorktree) == true
      ? " Resume the session to recreate its worktree: sb resume \(session.id)" : ""
    throw FolderGone(description: "\(session.cwd) is gone, so \(session.mention) can't start there.\(recreate)")
  }

  private func requireNoTurn(_ e: Entry) throws {
    if e.facts.turnRunning {
      throw APIError(
        "\(e.session.mention) is running a turn. Clean it up once the turn ends.")
    }
  }
}

/// `requireFolder` throws it when the session's site confirmed that the session's folder does not exist.
struct FolderGone: Error, CustomStringConvertible {
  var description: String
}
