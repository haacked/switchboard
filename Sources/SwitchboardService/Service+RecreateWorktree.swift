import Foundation
import SwitchboardCore

/// `resume` of a session whose worktree folder is gone.
extension Service {
  /// Runs a `resume` request, and first recreates the worktree of the session that it names when `beginRecreate` says
  /// that the request needs one. It runs off the state queue.
  func resume(_ request: Request, origin: RequestOrigin) throws -> JSON {
    guard let (session, lastBranch, refusal) = try queue.sync(execute: { try beginRecreate(request, origin: origin) })
    else { return try prepared(request, origin: origin) { try resumeRequest(request.args, origin: origin, gone: nil) } }
    var held = true
    defer { if held { queue.sync { endRecreate(session.id) } } }
    let gone = try recreateWorktree(session, lastBranch: lastBranch, refusal: refusal)
    return try prepared(request, origin: origin) {
      // The hold ends in the block that starts claude. Otherwise a tick could start claude first for a due wait or a
      // queued message, and this resume would fail with "already running".
      endRecreate(session.id)
      held = false
      return try resumeRequest(request.args, origin: origin, gone: gone)
    }
  }

  /// Ends the hold that `beginRecreate` took. It runs on the state queue.
  private func endRecreate(_ id: String) {
    recreating.remove(id)
    starting.remove(id)
  }

  /// Recreates the worktree of a stopped session, whose folder is gone. The new folder has the path of the old one,
  /// and the branch that the old one had checked out, at that branch's tip. It never creates a branch and never takes
  /// one from a remote, because a remote's branch can lack commits that the session made.
  ///
  /// It returns why it can't recreate the worktree, such as `refusal`, and nil when it did. It throws an error that a
  /// retry can pass, such as `GitUnanswered`. It runs off the state queue.
  private func recreateWorktree(_ session: Session, lastBranch: String?, refusal: String?) throws -> FolderGone? {
    do {
      if let refusal { throw APIError(refusal) }
      let made = try addWorktree(session, lastBranch: lastBranch)
      let main = try? mainCheckout(of: session.cwd)
      queue.sync {
        if let main { memoryCheckouts[session.cwd] = main }
        record(
          session.id, "worktree",
          [
            "dirty": 0, "gone": false, "recreated": .string(session.cwd), "branch": .string(made.branch),
            "commit": .string(made.commit),
          ])
      }
      return nil
    } catch let unanswered as GitUnanswered {
      throw unanswered
    } catch {
      return FolderGone(description: "\(session.cwd) is gone, and sbd can't recreate it: \(error)")
    }
  }

  /// Whether a resume recreates the session's worktree once its folder is gone.
  func canRecreateWorktree(_ e: Entry) -> Bool {
    e.session.repo != nil && e.session.host == nil && e.facts.cleanedUp == nil
  }

  /// The session whose worktree the request may recreate, with the branch that sbd last read from its folder and why
  /// claude couldn't start there, or nil when the request needs no worktree. It holds the session, so no start and no
  /// removal reaches the folder while git fills it. It runs on the state queue.
  private func beginRecreate(
    _ request: Request, origin: RequestOrigin
  ) throws -> (session: Session, lastBranch: String?, refusal: String?)? {
    // A request that `resumeRequest` refuses must not leave a worktree behind.
    // A host can name only its own sessions, and sbd recreates only this Mac's worktrees.
    guard case .mac = origin,
      case .session(let id)? = (try? resumeArguments(request.args))?.target, let e = entries[id],
      canRecreateWorktree(e), beingDeletedRefusal(id) == nil, e.session.reclaim == nil,
      reclaimedFolderRefusal(e.session) == nil, (try? mac.folderGone(e.session.cwd)) == true
    else { return nil }
    if let refusal = busyRefusal(id) { throw refusal }
    let refusal =
      claudeState(id) == .stopped
      ? launchCheck(id).refusal : "claude still runs there. Stop it with: sb stop \(id), and resume again."
    recreating.insert(id)
    starting.insert(id)
    return (e.session, e.branch, refusal)
  }

  /// Adds the session's worktree back at its path and returns the branch and commit that it has checked out. git's
  /// own record of the gone worktree names the branch, else `lastBranch`, which sbd last read from the folder. A
  /// refusal changes nothing in the repo.
  private func addWorktree(_ session: Session, lastBranch: String?) throws -> (branch: String, commit: String) {
    let cwd = session.cwd
    let repo = try repoOfGoneWorktree(session, branch: lastBranch)
    let entries: [WorktreeEntry]
    do {
      entries = try worktreeEntries(repo, at: mac)
    } catch let error as APIError {
      throw APIError("git can't read its repository \(repo): \(error)")
    }
    // git reads the repository of a parent folder when the folder itself holds none.
    guard try entries.contains(where: { try mac.samePath($0.path, repo) }) else {
      throw APIError("its repository \(repo) no longer holds a git checkout.")
    }
    let old = try entries.first { try mac.samePath($0.path, cwd) }
    if old?.locked == true {
      throw APIError("git keeps its worktree locked. Unlock it with \(gitCommand(repo, "worktree", "unlock", cwd)).")
    }
    if let old, old.branch == nil {
      let commit = old.head ?? "HEAD"
      throw APIError(
        "it had \(commit.prefix(8)) checked out and no branch. To start at that commit, run \(gitCommand(repo, "worktree", "add", "-f", "--detach", cwd, commit)) and resume again."
      )
    }
    guard let branch = old?.branch ?? lastBranch else { throw APIError("sbd doesn't know which branch it had.") }
    guard try branchExists(repo, branch, at: mac) else { throw try missingBranch(branch, in: repo) }
    if let other = try entries.first(where: { try uses($0, branch) && !mac.samePath($0.path, cwd) }) {
      throw APIError("its branch \(branch) is in use in \(other.path). Free the branch there and resume again.")
    }
    let commit = try gitOutput(repo, ["rev-parse", "refs/heads/\(branch)"], at: mac)
    // git drops its record of the gone folder even when the checkout then fails. The event keeps the branch for the
    // next resume.
    if branch != lastBranch { queue.sync { _ = record(session.id, "branch", ["branch": .string(branch)]) } }
    try mac.machine.createFolder((cwd as NSString).deletingLastPathComponent)
    // `-f` replaces the record of the gone folder. It also lets git check out a branch that another worktree has,
    // which the check above refused.
    let added = try runGit(
      repo, ["worktree", "add"] + (old == nil ? [] : ["-f"]) + [cwd, branch], at: mac, limit: .unlimited)
    // git exits 128 when something else made the folder first, and that folder isn't sbd's to use or remove. A failed
    // `post-checkout` hook gives git its own status and leaves the new folder.
    guard added.status != 128, mac.machine.isFolder(cwd) else {
      throw APIError("git worktree add: \(added.problem)")
    }
    let head = try worktreeEntry(repo, holding: cwd, at: mac)
    guard head?.branch == branch, head?.head == commit else {
      _ = try? gitOutput(repo, ["worktree", "remove", "--force", cwd], at: mac, limit: .unlimited)
      throw APIError("\(branch) changed while git checked it out. Resume again.")
    }
    if added.status != 0 { logLine("git worktree add for \(session.id) made \(cwd), then failed: \(added.problem)") }
    return (branch, commit)
  }

  /// Whether the worktree has the branch checked out, or is in the middle of a rebase or a bisect of it. git lists a
  /// worktree in a rebase or a bisect as detached.
  private func uses(_ entry: WorktreeEntry, _ branch: String) throws -> Bool {
    if entry.branch == branch { return true }
    // Neither a rebase nor a bisect can continue in a folder that lost its `.git`, and git can't read that folder.
    guard entry.branch == nil, mac.machine.exists("\(entry.path)/.git") else { return false }
    let admin = try gitOutput(entry.path, ["rev-parse", "--absolute-git-dir"], at: mac)
    // `rebase --update-refs` also moves each branch that `update-refs` lists.
    let files = ["rebase-merge/head-name", "rebase-merge/update-refs", "rebase-apply/head-name", "BISECT_START"]
    return files.contains { file in
      let lines = (try? String(contentsOfFile: "\(admin)/\(file)", encoding: .utf8))?.split(separator: "\n") ?? []
      return lines.contains { $0 == "refs/heads/\(branch)" || $0 == branch }
    }
  }

  /// The checkout to add the session's worktree to: the one that sbd made the worktree from, else the known checkout
  /// that still lists the worktree.
  private func repoOfGoneWorktree(_ session: Session, branch: String?) throws -> String {
    if let found = try? worktreeRepo(session, at: mac) { return found }
    throw APIError(
      "its repository \(session.repo ?? "") is gone too, and no single other checkout that sbd knows lists the worktree. Put that repository back with the branch \(branch ?? "") and resume again."
    )
  }

  /// The error for a branch that the repo no longer has. It names each remote's copy, which sbd doesn't use.
  private func missingBranch(_ branch: String, in repo: String) throws -> APIError {
    let copies = try gitOutput(
      repo, ["for-each-ref", "--format=%(refname:lstrip=2) at %(objectname:short)", "refs/remotes/*/\(branch)"], at: mac
    ).split(separator: "\n").map(String.init)
    guard let ref = copies.first?.prefix(while: { $0 != " " }) else {
      return APIError(
        "its branch \(branch) is no longer in \(repo), and no remote had it at the last fetch. Restore the branch and resume again."
      )
    }
    return APIError(
      "its branch \(branch) is no longer in \(repo). At the last fetch there was \(englishList(copies)), which may lack commits that the session never pushed. To use it anyway, run \(gitCommand(repo, "branch", branch, String(ref))) and resume again."
    )
  }

  private func gitCommand(_ repo: String, _ args: String...) -> String {
    "`" + (["git", "-C", repo] + args).map(shellWord).joined(separator: " ") + "`"
  }

  /// The refusal while `resume` recreates the session's folder, or nil. Two sessions can share a folder, so
  /// it covers each session in the folder. It runs on the state queue.
  func recreatingRefusal(_ id: String) -> APIError? {
    guard let session = entries[id]?.session, session.host == nil else { return nil }
    return recreatingRefusal(folder: session.cwd)
  }

  /// The refusal for a folder on this Mac that `resume` is recreating, or a folder inside it, or nil. It runs on the
  /// state queue.
  func recreatingRefusal(folder: String) -> APIError? {
    let holder = recreating.first { id in
      entries[id].map { Self.folder(folder, isAtOrInside: $0.session.cwd) } == true
    }
    return holder.map { APIError("sbd is recreating the worktree of \(mention($0))") }
  }
}
