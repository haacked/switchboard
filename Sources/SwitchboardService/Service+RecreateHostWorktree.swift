import Foundation
import SwitchboardCore

/// `resume` of a session on a host whose worktree folder is gone.
///
/// git can run on after the link drops, after its timeout, and after sbd stops. So git never fills the session's own
/// folder. It fills a staged folder beside it, and one rename puts that folder at the session's path once git's answer
/// arrived and the checks passed. Anything that finds a folder at the session's path then finds a finished checkout.
extension Service {
  struct HostRecreate {
    var session: Session
    var site: any SessionSite
    /// The branch that sbd last read for the session.
    var branch: String?
    /// Why claude couldn't start in the folder.
    var refusal: String?
  }

  /// The session on a host whose worktree the request may recreate, or nil. It runs on the state queue.
  private func hostSessionToResume(_ request: Request, origin: RequestOrigin) -> Entry? {
    guard case .session(let id)? = (try? resumeArguments(request.args))?.target, let e = entries[id],
      e.session.host != nil, resumeRecreatesWorktree(e), origin.reaches(e.session.siteKey),
      beingDeletedRefusal(id) == nil,
      reclaimedFolderRefusal(e.session) == nil
    else { return nil }
    // A request that `resumeRequest` refuses must not leave a worktree behind.
    if case .remote = origin, onlyMacCanResume(e.session) { return nil }
    return e
  }

  /// Holds the session, as `beginRecreate` does for one on this Mac, when its host confirms that its folder is gone. It
  /// returns nil when the request needs no worktree. It waits for the host, so it runs off the state queue.
  func beginRecreateOnHost(_ request: Request, origin: RequestOrigin) throws -> HostRecreate? {
    let found = queue.sync { hostSessionToResume(request, origin: origin).map { ($0.session, site(for: $0.session)) } }
    guard let (session, site) = found else { return nil }
    let folderGone = { (limit: HostReadLimit) in
      try limit.run("the check of \(session.cwd)") { try site.folderGone(session.cwd) }
    }
    let limit = HostReadLimit(seconds: config.hostReadSeconds, work: work)
    let gone: Bool
    do {
      gone = try folderGone(limit)
    } catch {
      // A connected host that doesn't answer has used the request's whole wait.
      if limit.hasPassed { throw error }
      // `readHost` waits for a host that is not ready.
      _ = try readHost(for: request)
      gone = try folderGone(HostReadLimit(seconds: config.hostReadSeconds, work: work))
    }
    // The snapshot has to be newer than the folder check, because claude can start in between.
    guard gone, let read = try readHost(for: request) else { return nil }
    return try queue.sync {
      if let panes = read.snapshot { install(panes, onSite: read.site) }
      guard let e = hostSessionToResume(request, origin: origin), e.session.cwd == session.cwd else { return nil }
      let id = session.id
      if let refusal = busyRefusal(id) { throw refusal }
      try requireFolderNotBeingDeleted(e.session)
      try requireRead(id)
      recreating.insert(id)
      starting.insert(id)
      return HostRecreate(session: e.session, site: site, branch: e.branch, refusal: stillRunsRefusal(id))
    }
  }

  /// Recreates the worktree, as `recreateWorktree` does on this Mac. It returns why it can't, and nil when it did. It
  /// throws an error that a retry can pass, such as `HostUnread`. It runs off the state queue.
  func recreateOnHost(_ begun: HostRecreate) throws -> FolderGone? {
    let (session, site) = (begun.session, begun.site)
    do {
      if let refusal = begun.refusal { throw APIError(refusal) }
      try withSiteUse(site) {
        let made = try site.scoped("the checkout of \(session.cwd)") {
          try checkOutOnHost(session, lastBranch: begun.branch, at: $0.site)
        }
        // The worktree is in place, and `scoped` would fail the resume for a count that got no answer.
        let dirty = dirtyCount(session.cwd, at: site)
        queue.sync { recordRecreated(session, branch: made.branch, commit: made.commit, dirty: dirty) }
      }
      return nil
    } catch let unread as HostUnread {
      throw unread
    } catch let unanswered as GitUnanswered {
      throw unanswered
    } catch {
      return FolderGone(description: "\(session.cwd) is gone, and sbd can't recreate it: \(error)")
    }
  }

  /// Checks the session's branch out in a staged folder and moves that folder to the session's path. `site` belongs to
  /// a `scoped` call, so no command goes out after one that got no answer.
  private func checkOutOnHost(
    _ session: Session, lastBranch: String?, at site: any SessionSite
  ) throws -> (branch: String, commit: String) {
    let cwd = session.cwd
    try removeStagedWorktrees(of: session, at: site)
    // sbd reads no HEAD of a host's worktree, so only git's own record of the folder can name the branch.
    let target = try recreateTarget(session, last: nil, lastBranch: lastBranch, assumingNoRecord: false, at: site)
    let (repo, common, branch, commit) = (target.repo, target.common, target.branch, target.commit)
    let madeAt = nowMs()
    let staged = StagedWorktree(of: session, madeAt: madeAt).path
    try site.machine.createFolder((cwd as NSString).deletingLastPathComponent)
    // `-f` allows a branch that git's record of the gone folder also names. git's own check that no other worktree has
    // the branch doesn't run then, so that check runs again below.
    let added = try runGit(repo, ["worktree", "add", "-f", staged, branch], at: site, limit: .unlimited)
    do {
      guard try isWorktree(staged, common: common, at: site) else {
        throw APIError("git worktree add: \(added.problem)")
      }
      try requireCheckout(staged, of: branch, at: commit, site)
      let after = try worktreeEntries(repo, at: site)
      let listed = after.first { StagedWorktree(listedAt: $0.path, of: session)?.madeAt == madeAt }
      guard listed?.locked == false else {
        throw APIError("git didn't finish the checkout: \(added.problem)")
      }
      if let other = try otherUser(of: branch, in: repo, common, after, besides: [cwd, staged], at: site) {
        throw branchInUse(branch, in: other)
      }
      try publishWorktree(staged, to: cwd, common: common, at: site)
    } catch {
      logFailure("can't remove \(staged)") {
        _ = try gitOutput(repo, ["worktree", "remove", "--force", staged], at: site, limit: .unlimited)
      }
      throw error
    }
    // git exits with the status of a `post-checkout` hook.
    if added.status != 0 { logLine("git worktree add for \(session.id) made \(cwd), then failed: \(added.problem)") }
    return (branch, commit)
  }

  /// A folder that git fills for one try of a resume. Its name holds the session's id and the time of the try, so sbd
  /// can find what an earlier try left.
  struct StagedWorktree {
    /// How long git can still fill a folder after sbd named it: the wait for a session of the host and then the
    /// command each take up to `worktreeChangeSeconds`, and a minute covers the rest.
    static let busyMs = Int64(2 * TimedMachine.worktreeChangeSeconds + 60) * 1000

    var path: String
    var madeAt: Int64

    private static func prefix(_ session: Session) -> String { "\(session.cwd).sb-\(session.id)-" }

    init(of session: Session, madeAt: Int64) {
      path = Self.prefix(session) + String(madeAt)
      self.madeAt = madeAt
    }

    /// The staged folder of the session at a path that git lists, or nil for any other folder. git resolves the
    /// symlinks in the path, so only its last part is compared.
    init?(listedAt path: String, of session: Session) {
      let name = (path as NSString).lastPathComponent
      let prefix = (Self.prefix(session) as NSString).lastPathComponent
      guard name.hasPrefix(prefix), let madeAt = Int64(name.dropFirst(prefix.count)) else { return nil }
      self.path = path
      self.madeAt = madeAt
    }
  }

  /// Removes the staged folders that earlier tries left. git keeps a worktree locked while it checks it out, so this
  /// throws for a locked one that git can still fill. A lock that is older belongs to a git that was killed. git
  /// unlocks the worktree before it runs a `post-checkout` hook, so this also throws for a folder of any age while a
  /// process uses it, or when the host can't check that.
  private func removeStagedWorktrees(of session: Session, at site: any SessionSite) throws {
    // `recreateTarget` reports a repository that is gone or that git can't read.
    guard let repo = try? worktreeRepo(session, at: site), let entries = try? worktreeEntries(repo, at: site) else {
      return
    }
    for entry in entries {
      guard let staged = StagedWorktree(listedAt: entry.path, of: session) else { continue }
      if entry.locked, (0..<StagedWorktree.busyMs).contains(nowMs() - staged.madeAt) {
        throw GitUnanswered(
          description:
            "git still checks out the worktree of \(session.mention) for an earlier resume, in \(staged.path). Resume again in a few minutes."
        )
      }
      if let user = try site.folderUsers(staged.path).first {
        throw GitUnanswered(
          description:
            "process \(user.pid) still uses \(staged.path), which an earlier resume of \(session.mention) left. It can be a git hook. Resume again when it ends, or end it yourself."
        )
      }
      // git refuses to remove a worktree whose `.git` is gone, as after a removal that broke off. It accepts one whose
      // folder is gone.
      if site.machine.isFolder(staged.path), !site.machine.exists("\(staged.path)/.git") {
        let deleted = try site.machine.run(
          "/bin/rm", ["-rf", "--", staged.path], env: nil, input: nil, timeout: TimedMachine.worktreeChangeSeconds)
        guard deleted.status == 0 else {
          throw APIError("sbd can't delete \(staged.path), which an earlier resume left: \(deleted.problem)")
        }
      }
      // git removes a locked worktree only with a second `--force`.
      let force = entry.locked ? ["--force", "--force"] : ["--force"]
      let removed = try runGit(repo, ["worktree", "remove"] + force + [staged.path], at: site, limit: .unlimited)
      guard removed.status == 0 else {
        throw APIError("sbd can't remove \(staged.path), which an earlier resume left: \(removed.problem)")
      }
    }
  }

  /// Renames the staged worktree `$1` to `$2`, points git's record of it in the common folder `$3` at the new path, and
  /// removes the record of the folder that was at `$2` before. It exits 4, and changes nothing, when something is at
  /// `$2` or `$1` is not a linked worktree of that repository. `git worktree move` doesn't fit: it refuses a repository
  /// with submodules, and it moves the folder into one that is at `$2`.
  static let publishScript = #"""
    import os, shutil, sys
    join, real = os.path.join, os.path.realpath
    staged, cwd, common = map(os.fsencode, sys.argv[1:4])
    records = join(common, b"worktrees")

    def read(path):
        with open(path, "rb") as f:
            return f.read().rstrip(b"\r\n")

    def refuse(why):
        sys.stderr.buffer.write(why)
        sys.exit(4)

    pointer = read(join(staged, b".git"))
    record = real(join(staged, pointer[len(b"gitdir: "):]))
    if not pointer.startswith(b"gitdir: ") or os.path.dirname(record) != real(records):
        refuse(staged + b" is not a worktree of " + common)
    gitdir = join(record, b"gitdir")
    old = os.path.dirname(read(gitdir))
    if os.path.basename(old) != os.path.basename(staged):
        refuse(b"git's record of " + staged + b" names " + old)
    if os.path.lexists(cwd):
        refuse(cwd + b" exists now, and sbd didn't make it, so sbd left it as it is")
    with open(gitdir + b".sb", "wb") as f:
        f.write(join(os.path.dirname(old), os.path.basename(cwd), b".git") + b"\n")
    os.rename(staged, cwd)
    try:
        os.replace(gitdir + b".sb", gitdir)
    except OSError:
        os.rename(cwd, staged)
        raise
    for name in os.listdir(records):
        other = join(records, name)
        try:
            same = real(join(other, read(join(other, b"gitdir")))) == real(join(cwd, b".git"))
        except OSError:
            continue
        if same and real(other) != record and not os.path.lexists(join(other, b"locked")):
            shutil.rmtree(other, ignore_errors=True)
    """#

  private func publishWorktree(_ staged: String, to cwd: String, common: String, at site: any SessionSite) throws {
    let r = try site.runPython(Self.publishScript, [staged, cwd, common])
    guard r.status == 0 else { throw APIError("sbd can't move the new worktree to \(cwd): \(r.problem)") }
  }

  /// Prints each folder of the repository whose common folder is `$2` with a file of `$3` and on that names the branch
  /// `$1`, and the text of its `gitdir`, then `done`. In place of that, it prints `unread`, a path, and the reason when
  /// it can't read something that exists. A NUL follows each text.
  static let branchHoldersScript = #"""
    import os, sys
    join = os.path.join
    branch, common = map(os.fsencode, sys.argv[1:3])
    files = [os.fsencode(f) for f in sys.argv[3:]]
    out = []

    def read(path, how):
        try:
            return how(path)
        except (FileNotFoundError, NotADirectoryError):
            return None
        except OSError as e:
            sys.stdout.buffer.write(b"unread\0" + path + b"\0" + os.fsencode(e.strerror or str(e)) + b"\0")
            sys.exit(0)

    def text(path):
        with open(path, "rb") as f:
            return f.read()

    records = join(common, b"worktrees")
    for folder in [common] + [join(records, n) for n in read(records, os.listdir) or []]:
        lines = [l for f in files for l in (read(join(folder, f), text) or b"").split(b"\n")]
        if branch in lines or b"refs/heads/" + branch in lines:
            out += [folder, read(join(folder, b"gitdir"), text) or b""]
    sys.stdout.buffer.write(b"".join(t + b"\0" for t in out + [b"done"]))
    """#

  /// `foldersHolding` on a host, in one command.
  func hostFoldersHolding(_ branch: String, _ common: String, at site: any SessionSite) throws -> [BranchHolder] {
    let what = "the check for another worktree that rebases or bisects \(branch)"
    let r = try site.runPython(Self.branchHoldersScript, [branch, common] + Self.branchStateFiles)
    guard r.status == 0 else { throw APIError("\(what) failed: \(r.problem)") }
    var fields = try RemoteSite.fields(Data(r.stdout.utf8), of: what)
    if fields.first == "unread", fields.count == 3 { throw Self.unreadState(fields[1], of: branch, fields[2]) }
    guard fields.popLast() == "done", fields.count % 2 == 0 else { throw APIError("\(what) is cut short") }
    return stride(from: 0, to: fields.count, by: 2).map {
      BranchHolder(admin: fields[$0], gitdir: fields[$0 + 1].isEmpty ? nil : fields[$0 + 1])
    }
  }
}
