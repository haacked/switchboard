import Foundation
import SwitchboardCore

/// `resume` of a session whose worktree folder is gone.
extension Service {
  /// Runs a `resume` request, and first recreates the worktree of the session that it names when `beginRecreate`, or
  /// `beginRecreateOnHost` for a session on a host, says that the request needs one. It also puts back the files that
  /// sbd saved when it removed the worktree, and then the answer lists them in `returned_files` and `note`. It runs off
  /// the state queue.
  func resume(_ request: Request, origin: RequestOrigin) throws -> JSON {
    var request = request
    let begun = try queue.sync {
      // A rename while the request waits for the checkout or for an MCP server can give its ref to another session.
      if case .session(let id)? = (try? resumeArguments(request.args))?.target {
        request.args = .object((request.args.object ?? [:]).merging(["session": .string(id)]) { $1 })
      }
      return try beginRecreate(request, origin: origin)
    }
    var held = begun?.session.id
    defer { if let held { queue.sync { endRecreate(held) } } }
    var files: ReturnedFiles?
    var gone: FolderGone?
    if let onHost = try beginRecreateOnHost(request, origin: origin) {
      held = onHost.session.id
      gone = try recreateOnHost(onHost)
    }
    if let begun {
      let session = begun.session
      if begun.folderGone {
        gone = try recreateWorktree(
          session, last: begun.last, lastBranch: begun.lastBranch, refusal: begun.refusal)
      }
      if gone != nil {
        try queue.sync { try unmarkWorktreeResuming(session.id) }
      } else {
        files = try putBackDoneFiles(session, isNew: begun.folderGone)
        if !begun.folderGone { cancelRemovedBranch(session) }
      }
    }
    let answer = try prepared(request, origin: origin) {
      // The hold ends in the block that starts claude. Otherwise a tick could start claude first for a due wait or a
      // queued message, and this resume would fail with "already running".
      guard let id = held else { return try resumeRequest(request.args, origin: origin, gone: gone) }
      endRecreate(id)
      held = nil
      // `beginRestore` starts no failed restore again. A failed one may have failed because the folder was gone.
      let failed = gone == nil && entries[id]?.session.reclaim?.state == .failed
      if failed { try updateReclaim(id) { $0?.state = .reclaimed } }
      do {
        return try resumeRequest(request.args, origin: origin, gone: gone)
      } catch {
        // A resume that sbd refuses starts no restore, so the failed restore waits for `sb restore` as before.
        if failed, entries[id]?.session.reclaim?.state == .reclaimed {
          logFailure("can't keep the failed restore of \(id)") {
            try updateReclaim(id, keepUnsaved: true) { $0?.state = .failed }
          }
        }
        throw error
      }
    }
    guard let files else { return answer }
    return .object(
      (answer.object ?? [:]).merging(["returned_files": try JSON(encoding: files), "note": .string(files.note)]) { $1 })
  }

  /// Records the branch of a folder that an earlier resume made before it broke off, so that a later delete ignores the
  /// branch that the removal recorded. A detached HEAD keeps the branch that sbd last read. It runs off the state queue.
  private func cancelRemovedBranch(_ session: Session) {
    guard removedBranch(session) != nil else { return }
    let current = try? currentBranch(session.cwd, at: mac).name
    queue.sync {
      guard let branch = current ?? entries[session.id]?.branch else { return }
      record(session.id, "branch", ["branch": .string(branch)])
    }
  }

  /// Ends the hold that `beginRecreate` or `beginRecreateOnHost` took, and starts the queued restores that waited for
  /// it. It runs on the state queue.
  private func endRecreate(_ id: String) {
    recreating.remove(id)
    starting.remove(id)
    // The restores start after the caller's block. `startRestore` puts off the restore of a paused session, and the
    // caller's block can end the pause.
    queue.async { [self] in startQueuedRestores() }
  }

  /// Recreates the worktree of a stopped session, whose folder is gone. The new folder has the path of the old one,
  /// and the branch that the old one had checked out, at that branch's tip. It never creates a branch and never takes
  /// one from a remote, because a remote's branch can lack commits that the session made.
  ///
  /// It returns why it can't recreate the worktree, such as `refusal`, and nil when it did. It throws an error that a
  /// retry can pass, such as `GitUnanswered`. It runs off the state queue.
  private func recreateWorktree(
    _ session: Session, last: WorktreeHead?, lastBranch: String?, refusal: String?
  ) throws -> FolderGone? {
    do {
      if let refusal { throw APIError(refusal) }
      let made = try addWorktree(session, last: last, lastBranch: lastBranch)
      let main = try? mainCheckout(of: session.cwd)
      // A `post-checkout` hook can change the folder's files.
      let dirty = dirtyCount(session.cwd, at: mac)
      queue.sync {
        if let main { memoryCheckouts[session.cwd] = main }
        recordRecreated(session, branch: made.branch, commit: made.commit, dirty: dirty)
      }
      return nil
    } catch let unanswered as GitUnanswered {
      throw unanswered
    } catch {
      return FolderGone(description: "\(session.cwd) is gone, and sbd can't recreate it: \(error)")
    }
  }

  /// The number of uncommitted files in the folder, or nil when git can't tell.
  func dirtyCount(_ folder: String, at site: any SessionSite) -> Int? {
    try? gitOutput(folder, ["--no-optional-locks", "status", "--porcelain"], at: site).split(separator: "\n").count
  }

  /// Records that a resume made the session's worktree again. It runs on the state queue.
  func recordRecreated(_ session: Session, branch: String, commit: String, dirty: Int?) {
    // The folder can switch branches again, so a later delete must not use the branch that an earlier one recorded
    // as it removed the old folder. `removedBranch` ignores a record that is older than this event.
    record(session.id, "branch", ["branch": .string(branch)])
    record(
      session.id, "worktree",
      [
        "dirty": dirty.map { .number(Double($0)) } ?? .null, "gone": false, "recreated": .string(session.cwd),
        "branch": .string(branch), "commit": .string(commit),
      ])
  }

  /// Whether a resume recreates the session's worktree, here or on its host, once its folder is gone. Only a session
  /// whose worktree sbd made has a `repo`.
  func resumeRecreatesWorktree(_ e: Entry) -> Bool { e.session.repo != nil && e.facts.cleanedUp == nil }

  /// Whether a resume recreates the session's worktree on this Mac once its folder is gone.
  func canRecreateWorktree(_ e: Entry) -> Bool { e.session.host == nil && resumeRecreatesWorktree(e) }

  /// Throws while sbd removes another session with the same folder. It runs on the state queue.
  func requireFolderNotBeingDeleted(_ session: Session) throws {
    guard let deleting = deletingInPlace.flatMap({ entries[$0]?.session }), deleting.siteKey == session.siteKey,
      deleting.cwd == session.cwd
    else { return }
    throw APIError("sbd is removing \(deleting.mention), which has the same folder. Resume again when it is gone.")
  }

  /// Why a resume can't recreate the worktree of a session whose claude hasn't stopped, or nil.
  func stillRunsRefusal(_ id: String) -> String? {
    claudeState(id) == .stopped ? nil : "claude still runs there. Stop it with: sb stop \(id), and resume again."
  }

  /// The session whose worktree the request may recreate, with the commit and the branch that sbd last read from its
  /// folder and why claude couldn't start there, or nil when the request needs no worktree. It holds the session, so
  /// no start and no removal reaches the folder while git fills it. It also holds a stopped session whose folder exists
  /// while its last resume is unfinished, with `folderGone` false. It runs on the state queue.
  private func beginRecreate(
    _ request: Request, origin: RequestOrigin
  ) throws -> (session: Session, folderGone: Bool, last: WorktreeHead?, lastBranch: String?, refusal: String?)? {
    // A request that `resumeRequest` refuses must not leave a worktree behind.
    // A host can name only its own sessions, whose worktrees `beginRecreateOnHost` handles.
    guard case .mac = origin,
      case .session(let id)? = (try? resumeArguments(request.args))?.target, let e = entries[id],
      canRecreateWorktree(e), beingDeletedRefusal(id) == nil, reclaimedFolderRefusal(e.session) == nil
    else { return nil }
    let folderGone = (try? mac.folderGone(e.session.cwd)) == true
    let filesWait = savedFilesWait(e.session)
    guard folderGone || ((filesWait || resumeIsUnfinished(e.session)) && claudeState(id) == .stopped) else {
      return nil
    }
    // A reclaim that still moves its files and a restore that runs both work in the folder. The restore of a finished
    // reclaim needs the folder back. A restore that waits for a slot has started no command, and it keeps its place in
    // the queue.
    if e.session.reclaim?.state == .reclaiming || restoresInFlight.contains(id) { return nil }
    if let refusal = busyRefusal(id) { throw refusal }
    try requireFolderNotBeingDeleted(e.session)
    // sbd can't keep a run or a restore that it already dispatched from starting its command in the folder. A job
    // outlives its removed session by up to its kill grace, and a folder that is gone can have another spelling here.
    let mayWorkHere = { [self] (other: String) -> Bool in
      guard let session = entries[other]?.session else { return true }
      // This session's folder is gone, so a folder that sbd can see is another one.
      return session.host == nil && !mac.machine.isFolder(session.cwd)
    }
    if let run = runsInFlight.values.first(where: { mayWorkHere($0.session) }) {
      throw APIError(
        "a schedule of \(mention(run.session)) runs a command, and sbd can't rule out that it works in \(e.session.cwd). Resume again when that run ends."
      )
    }
    if let restore = restoresInFlight.first(where: mayWorkHere) {
      throw APIError(
        "the restore of \(mention(restore)) runs a command, and sbd can't rule out that it works in \(e.session.cwd). Resume again when that restore ends."
      )
    }
    // The user's files may be in the folder that sbd set aside, and a new worktree would take its place.
    if folderGone, doneWorktreeAside(id) != nil, e.session.doneWorktree?.value.isFinished != true,
      let refusal = doneWorktreeRefusal(folder: e.session.cwd)
    {
      throw refusal
    }
    if !folderGone {
      if filesWait, let other = sessionInFolder(of: e.session) {
        throw APIError(
          "\(mention(other.id)) also has the folder \(other.cwd), so sbd doesn't put the files of \(mention(id)) there. They are in \(home.savedWorktree(id)). To start claude without them, move \(home.savedWorktree(id)) to another place."
        )
      }
      if let refusal = launchCheck(id).refusal { throw APIError("\(mention(id)) can't start: \(refusal)") }
    }
    let refusal = stillRunsRefusal(id) ?? launchCheck(id).refusal
    if folderGone, refusal == nil { try markWorktreeResuming(e.session) }
    recreating.insert(id)
    starting.insert(id)
    let last = e.facts.worktreeHead?.value
    return (e.session, folderGone, last, last?.branch ?? e.branch, refusal)
  }

  /// Where a resume adds the session's worktree back.
  struct RecreateTarget {
    var repo: String
    /// The repository's common folder.
    var common: String
    var branch: String
    /// The tip of `branch`.
    var commit: String
    /// git's record of the gone worktree. It is nil when git has none, and always with `assumingNoRecord`.
    var old: WorktreeEntry?
  }

  /// The repository, branch, and commit that a resume adds the session's worktree back from, or throws why it can't.
  /// git's own record of the gone worktree names the branch. Without a record, it is `lastBranch`, which sbd last read
  /// from the folder, and the branch must contain the commit of `last`. With `assumingNoRecord`, it answers as if git
  /// had no record of the worktree at `cwd`, so it ignores that record's lock. It changes nothing. On a host, the
  /// caller runs it in a `scoped` call. It runs off the state queue.
  func recreateTarget(
    _ session: Session, last: WorktreeHead?, lastBranch: String?, assumingNoRecord: Bool, at site: any SessionSite
  ) throws -> RecreateTarget {
    let cwd = session.cwd
    let repo = try repoOfGoneWorktree(session, branch: lastBranch, assumingNoRecord: assumingNoRecord, at: site)
    let entries: [WorktreeEntry]
    do {
      entries = try worktreeEntries(repo, at: site)
    } catch let error as APIError {
      throw APIError("git can't read its repository \(repo): \(error)")
    }
    // git reads the repository of a parent folder when the folder itself holds none.
    guard try entry(at: repo, in: entries, site) != nil else {
      throw APIError("its repository \(repo) no longer holds a git checkout.")
    }
    let old = try assumingNoRecord ? nil : entry(at: cwd, in: entries, site)
    if old?.locked == true {
      throw APIError("git keeps its worktree locked. Unlock it with \(gitCommand(repo, "worktree", "unlock", cwd)).")
    }
    let branch = try branchOfGoneWorktree(old, last: last, lastBranch: lastBranch, in: repo, cwd, at: site)
    let common = try commonGitFolder(repo, at: site)
    if let other = try otherUser(of: branch, in: repo, common, entries, besides: [cwd], at: site) {
      throw branchInUse(branch, in: other)
    }
    let commit = try gitOutput(repo, ["rev-parse", "refs/heads/\(branch)"], at: site)
    if old == nil { try requireLastCommit(last, of: branch, at: commit, in: repo, cwd, at: site) }
    return RecreateTarget(repo: repo, common: common, branch: branch, commit: commit, old: old)
  }

  /// The entry at `path`. Equal bytes decide first, because each comparison of two paths on a host is a command.
  func entry(at path: String, in entries: [WorktreeEntry], _ site: any SessionSite) throws -> WorktreeEntry? {
    try entries.first { sameBytes($0.path, path) } ?? entries.first { try site.samePath($0.path, path) }
  }

  /// Whether the two texts have the same bytes. `==` also holds for two spellings of one text, such as a composed and
  /// a decomposed "é", and a host keeps folders with those two names apart.
  func sameBytes(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

  func branchInUse(_ branch: String, in other: String) -> APIError {
    APIError("its branch \(branch) is in use in \(other). Free the branch there and resume again.")
  }

  /// Adds the session's worktree back at its path, as `recreateTarget` finds it, and returns the branch and commit that
  /// it has checked out. A refusal of `recreateTarget` changes nothing in the repo.
  private func addWorktree(
    _ session: Session, last: WorktreeHead?, lastBranch: String?
  ) throws -> (branch: String, commit: String) {
    let cwd = session.cwd
    let target = try recreateTarget(session, last: last, lastBranch: lastBranch, assumingNoRecord: false, at: mac)
    let (repo, common, branch, commit) = (target.repo, target.common, target.branch, target.commit)
    // git drops its record of the gone folder even when the checkout then fails. `worktree-head` keeps the
    // branch and its commit for the next resume, and `branch` is the one that the session shows.
    queue.sync {
      if branch != self.entries[session.id]?.branch { record(session.id, "branch", ["branch": .string(branch)]) }
      recordWorktreeHead(session.id, WorktreeHead(commit: commit, branch: branch))
    }
    try mac.machine.createFolder((cwd as NSString).deletingLastPathComponent)
    // `-f` replaces the record of the gone folder. It also skips git's own check that no other worktree has the
    // branch, so that check runs again below.
    let added = try runGit(
      repo, ["worktree", "add"] + (target.old == nil ? [] : ["-f"]) + [cwd, branch], at: mac, limit: .unlimited)
    do {
      guard try isWorktree(cwd, common: common, at: mac) else {
        throw APIError(
          mac.machine.exists(cwd)
            ? "\(cwd) is not a worktree of \(repo). git worktree add: \(added.problem)"
            : "git worktree add: \(added.problem)")
      }
      try requireCheckout(cwd, of: branch, at: commit, mac)
      let after = try worktreeEntries(repo, at: mac)
      if let other = try otherUser(of: branch, in: repo, common, after, besides: [cwd], at: mac) {
        throw branchInUse(branch, in: other)
      }
    } catch {
      guard mac.machine.exists(cwd) else { throw error }
      // git exits 128 when it refuses a folder that something else made there first, and also when a `post-checkout`
      // hook exits 128 in a folder that git made. That folder may not be sbd's, so it stays as it is.
      let kept =
        added.status == 128
        ? "sbd left \(cwd) as it is, because git's status doesn't say whether sbd made that folder."
        : setAside(cwd, common: common)
      guard let unanswered = error as? GitUnanswered else { throw APIError("\(error) \(kept)") }
      logLine("the resume of \(session.id) can't check \(cwd): \(unanswered) \(kept)")
      throw GitUnanswered(description: "\(unanswered) \(kept)")
    }
    if added.status != 0 { logLine("git worktree add for \(session.id) made \(cwd), then failed: \(added.problem)") }
    return (branch, commit)
  }

  /// The branch that the gone folder had: the one in git's record `old`, else `lastBranch`. Throws when the folder had
  /// no branch, or when the repository no longer has it.
  private func branchOfGoneWorktree(
    _ old: WorktreeEntry?, last: WorktreeHead?, lastBranch: String?, in repo: String, _ cwd: String,
    at site: any SessionSite
  ) throws -> String {
    let detached = { (commit: String) in
      APIError(
        "it had \(commit.prefix(8)) checked out and no branch. To start at that commit, run \(self.gitCommand(repo, "worktree", "add", "-f", "--detach", cwd, commit)) and resume again."
      )
    }
    if let old, old.branch == nil { throw detached(old.head ?? "HEAD") }
    if old == nil, let last, last.branch == nil {
      let add = gitCommand(repo, "worktree", "add", cwd)
      try requireCommit(
        last.commit, in: repo, at: site,
        orElse:
          "The folder had no branch. To start elsewhere, run \(add) with the branch that you want and resume again.")
      throw detached(last.commit)
    }
    guard let branch = old?.branch ?? lastBranch else { throw APIError("sbd doesn't know which branch it had.") }
    guard try branchExists(repo, branch, at: site) else { throw try missingBranch(branch, in: repo, at: site) }
    return branch
  }

  /// Throws unless the branch, whose tip is `tip`, contains the last commit that sbd read in the folder. The repository
  /// can be a new clone at the old path, whose branch of the same name lacks commits that were never pushed.
  private func requireLastCommit(
    _ last: WorktreeHead?, of branch: String, at tip: String, in repo: String, _ cwd: String,
    at site: any SessionSite
  ) throws {
    let accept = "run \(gitCommand(repo, "worktree", "add", cwd, branch)) and resume again."
    guard let last else {
      throw APIError(
        "git has no record of it in \(repo), and sbd doesn't know the last commit it had, so it can't check that the branch \(branch) still has that commit. The branch is at \(tip.prefix(8)). To start there, \(accept)"
      )
    }
    try requireCommit(
      last.commit, in: repo, at: site,
      orElse: "Its branch \(branch) is at \(tip.prefix(8)). To start there, \(accept)")
    if try isAncestor(last.commit, of: tip, in: repo, at: site) { return }
    throw APIError(
      "its branch \(branch) is at \(tip.prefix(8)) in \(repo), which doesn't contain \(last.commit), the last commit that sbd read in the folder. If the branch is right, as after an amend or a rebase, \(accept)"
    )
  }

  /// Throws when the repository doesn't have the last commit that sbd read in the gone folder. `orElse` ends the error.
  private func requireCommit(_ commit: String, in repo: String, at site: any SessionSite, orElse: String) throws {
    guard try runGit(repo, ["cat-file", "-e", "\(commit)^{commit}"], at: site).status != 0 else { return }
    throw APIError(
      "\(repo) doesn't have \(commit), the last commit that sbd read in the folder. It can be a new clone that lacks commits that were never pushed. \(orElse)"
    )
  }

  /// Whether the folder is the top of a worktree of the repository whose common folder is `common`.
  func isWorktree(_ folder: String, common: String, at site: any SessionSite) throws -> Bool {
    guard site.machine.isFolder(folder) else { return false }
    let top = try runGit(folder, ["rev-parse", "--show-toplevel"], at: site)
    let its = try runGit(folder, ["rev-parse", "--path-format=absolute", "--git-common-dir"], at: site)
    guard top.status == 0, its.status == 0 else { return false }
    let trimmed = { (r: CommandResult) in r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
    return try site.samePath(trimmed(top), folder) && site.samePath(trimmed(its), common)
  }

  /// Throws unless the new worktree at `folder` has the branch checked out at `commit`. The repository's list can name
  /// a branch that the folder's own `.git` file doesn't lead to.
  func requireCheckout(_ folder: String, of branch: String, at commit: String, _ site: any SessionSite) throws {
    let head = try gitOutput(folder, ["rev-parse", "HEAD"], at: site)
    let ref = try headRef(folder, at: site)
    guard head == commit, ref == "refs/heads/\(branch)" else {
      // The next resume starts at the new commit, which can be a remote's copy: git makes a branch from one when
      // the local branch goes away just before the add.
      let heads = "refs/heads/"
      let on = ref.hasPrefix(heads) ? String(ref.dropFirst(heads.count)) : "no branch"
      throw APIError(
        "\(branch) changed while git checked it out. sbd expected \(branch) at \(commit.prefix(8)), and the folder got \(on) at \(head.prefix(8)). Check that you want that commit before you resume again."
      )
    }
  }

  /// Moves the folder at the session's path, which sbd rejects after `git worktree add`, to the first unused path
  /// beside it, and returns the sentence that names that path. sbd deletes nothing in it except a `.git` file that
  /// names a folder in the `worktrees` folder of `common`. Nothing can start in the session's folder after that, and
  /// the next resume adds the worktree again.
  private func setAside(_ cwd: String, common: String) -> String {
    var n = 0
    var copy: String
    var failure: Int32
    repeat {
      n += 1
      copy = "\(cwd).rejected-\(n)"
      failure = rename(cwd, to: copy)
    } while failure == EEXIST
    guard failure == 0 else {
      return
        "sbd can't move the folder aside (\(String(cString: strerror(failure)))), so \(cwd) is still there with a worktree that sbd didn't accept. Check it before you resume again."
    }
    // The next `worktree add -f` can give the new worktree the same folder in the repository. git in the copy would
    // then read and write the new worktree's index. A `.git` that names anything else may hold someone's work.
    let pointer = "\(copy)/.git"
    let prefix = "gitdir: "
    let named = mac.machine.text(pointer).flatMap {
      $0.hasPrefix(prefix) ? GitStalls.resolve(String($0.dropFirst(prefix.count)), from: copy) : nil
    }
    // The rename moves a symlink itself, and its `.git` is then the file of the folder that it points to.
    let isRealFolder = linkStatus(copy).map { $0.st_mode & S_IFMT == S_IFDIR } == true
    guard let named, isRealFolder,
      (try? mac.samePath((named as NSString).deletingLastPathComponent, "\(common)/worktrees")) == true
    else {
      return
        "sbd moved the folder with every file in it to \(copy), and changed nothing in it, because sbd can't tell that its .git is a file of this worktree."
    }
    // `unlink` can't delete a folder.
    guard unlink(pointer) == 0 else {
      return
        "sbd moved the folder to \(copy), but can't delete \(pointer) (\(String(cString: strerror(errno)))). Delete that file before you run git there."
    }
    return "sbd moved the folder with every file in it to \(copy), which is no longer a git worktree."
  }

  /// The folder of another worktree that has the branch checked out, or that rebases or bisects it, or nil. git lists
  /// a worktree in a rebase or a bisect as detached, so `foldersHolding` finds those. `common` is the repository's
  /// common folder, and `own` lists the worktrees that don't count as another one.
  func otherUser(
    of branch: String, in repo: String, _ common: String, _ entries: [WorktreeEntry], besides own: [String],
    at site: any SessionSite
  ) throws -> String? {
    let isOther = { (path: String) in try !own.contains { try self.sameBytes($0, path) || site.samePath($0, path) } }
    if let other = try entries.first(where: { try $0.branch == branch && isOther($0.path) }) { return other.path }
    for holder in try foldersHolding(branch, common, at: site) {
      // The main checkout keeps its state in the common folder. A linked worktree's `gitdir` file names its `.git`.
      // With `worktree.useRelativePaths`, the path is relative to the linked worktree's folder in the repository.
      let git = holder.gitdir.map { GitStalls.resolve($0, from: holder.admin) }
      let folder =
        holder.admin == common
        ? entries.first?.path ?? repo : git.map { ($0 as NSString).deletingLastPathComponent } ?? holder.admin
      if try isOther(folder) { return folder }
    }
    return nil
  }

  /// A folder in the repository that keeps the state of a worktree's rebase or bisect, and the text of its `gitdir`.
  struct BranchHolder {
    var admin: String
    var gitdir: String?
  }

  /// The files that name the branch of a rebase or a bisect. `rebase --update-refs` also moves each branch that
  /// `update-refs` lists.
  static let branchStateFiles = [
    "rebase-merge/head-name", "rebase-merge/update-refs", "rebase-apply/head-name", "BISECT_START",
  ]

  /// Each worktree that rebases or bisects the branch. git keeps that state in the repository's own folders, which sbd
  /// can read when it can't read the worktree's folder. It throws when one of them exists and sbd can't read it,
  /// because that state may hold the branch.
  private func foldersHolding(_ branch: String, _ common: String, at site: any SessionSite) throws -> [BranchHolder] {
    guard site.hostName == nil else { return try hostFoldersHolding(branch, common, at: site) }
    func readable(_ path: String) throws {
      guard access(path, R_OK) != 0 else { return }
      let failure = errno
      if failure == ENOENT || failure == ENOTDIR { return }
      throw Self.unreadState(path, of: branch, String(cString: strerror(failure)))
    }
    try readable("\(common)/worktrees")
    let linked = mac.machine.list("\(common)/worktrees").map { "\(common)/worktrees/\($0)" }
    return try ([common] + linked).compactMap { admin in
      let names = try Self.branchStateFiles.contains { file in
        try readable("\(admin)/\(file)")
        let lines = mac.machine.text("\(admin)/\(file)")?.split(separator: "\n") ?? []
        return lines.contains { $0 == "refs/heads/\(branch)" || $0 == branch }
      }
      return names ? BranchHolder(admin: admin, gitdir: mac.machine.text("\(admin)/gitdir")) : nil
    }
  }

  static func unreadState(_ path: String, of branch: String, _ why: String) -> APIError {
    APIError("sbd can't read \(path) (\(why)), so it can't tell whether another worktree rebases or bisects \(branch).")
  }

  /// The checkout to add the session's worktree to: the one that sbd made the worktree from, else the known checkout
  /// that still lists the worktree. With `assumingNoRecord`, no checkout counts as listing it.
  private func repoOfGoneWorktree(_ session: Session, branch: String?, assumingNoRecord: Bool, at site: any SessionSite)
    throws -> String
  {
    if assumingNoRecord {
      if let repo = session.repo, site.machine.isFolder(repo) { return repo }
    } else if let found = try? worktreeRepo(session, at: site) {
      return found
    }
    throw APIError(
      "its repository \(session.repo ?? "") is gone too, and no single other checkout that sbd knows lists the worktree. Put that repository back with the branch \(branch ?? "") and resume again."
    )
  }

  /// The error for a branch that the repo no longer has. It names each remote's copy, which sbd doesn't use.
  private func missingBranch(_ branch: String, in repo: String, at site: any SessionSite) throws -> APIError {
    let copies = try gitOutput(
      repo, ["for-each-ref", "--format=%(refname:lstrip=2) at %(objectname:short)", "refs/remotes/*/\(branch)"],
      at: site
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
    guard let session = entries[id]?.session else { return nil }
    return recreatingRefusal(folder: session.cwd, site: session.siteKey)
  }

  /// The refusal for a folder that `resume` is recreating, or a folder inside it, or nil. `site` is nil for this Mac.
  /// Paths on a host match as text, because this Mac can't resolve them. It runs on the state queue.
  func recreatingRefusal(folder: String, site: SiteKey?) -> APIError? {
    let holder = recreating.first { id in
      guard let session = entries[id]?.session, session.siteKey == site else { return false }
      return site == nil
        ? isFolderPath(folder, atOrInside: session.cwd) : isPath(folder, atOrBelow: session.cwd)
    }
    return holder.map { APIError("sbd is recreating the worktree of \(mention($0))") }
  }
}
