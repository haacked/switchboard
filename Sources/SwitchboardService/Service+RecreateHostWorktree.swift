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
    let staged = StagedWorktree(of: session, madeAt: nowMs())
    let parent = (cwd as NSString).deletingLastPathComponent
    try requireNoGoneFolderAbove(parent, of: session, at: site)
    try site.machine.createFolder(parent)
    // With a branch's name, git makes the branch from a remote's copy when the branch went away since the check. So
    // git checks the commit out with no branch, and HEAD gets the branch after that. No check of git's own for
    // another worktree with the branch runs then, so that check runs again below.
    let added = try runGit(repo, ["worktree", "add", "--detach", staged.path, commit], at: site, limit: .unlimited)
    do {
      guard try isWorktree(staged.path, common: common, at: site) else {
        throw APIError("git worktree add: \(added.problem)")
      }
      // A `post-checkout` hook can move HEAD, and the branch's name would hide that.
      let head = try gitOutput(staged.path, ["rev-parse", "HEAD"], at: site)
      let hasBranch = try runGit(staged.path, ["symbolic-ref", "-q", "HEAD"], at: site).status == 0
      guard head == commit, !hasBranch else {
        throw APIError(
          "the new folder's HEAD changed while git checked out \(branch) at \(commit.prefix(8)). It is at \(head.prefix(8)). A git hook can do that. Check the hook before you resume again."
        )
      }
      _ = try gitOutput(staged.path, ["symbolic-ref", "HEAD", "refs/heads/\(branch)"], at: site)
      guard try branchExists(repo, branch, at: site) else {
        throw APIError("its branch \(branch) is no longer in \(repo). Restore the branch and resume again.")
      }
      try requireCheckout(staged.path, of: branch, at: commit, site)
      let after = try worktreeEntries(repo, at: site)
      guard try entry(at: staged.path, in: after, site)?.locked == false else {
        throw APIError("git didn't finish the checkout: \(added.problem)")
      }
      if let other = try otherUser(of: branch, in: repo, common, after, besides: [cwd, staged.path], at: site) {
        throw branchInUse(branch, in: other)
      }
      try publishWorktree(staged.path, to: cwd, common: common, at: site)
    } catch {
      // git refuses a folder that the publish left with a record that names the session's path.
      logFailure("can't delete \(staged.path)") { try deleteStaged(staged.path, at: site) }
      logFailure("can't remove \(staged.path)") {
        _ = try gitOutput(repo, ["worktree", "remove", "--force", staged.path], at: site, limit: .unlimited)
      }
      throw error
    }
    // git exits with the status of a `post-checkout` hook.
    if added.status != 0 { logLine("git worktree add for \(session.id) made \(cwd), then failed: \(added.problem)") }
    return (branch, commit)
  }

  /// Throws when `mkdir -p` of `parent` would make the folder of another session on the host. claude could then start
  /// in that folder, which holds no checkout. A folder that is missing has no symlink as its last part, so only a
  /// session's folder with the same name can be the same folder.
  private func requireNoGoneFolderAbove(_ parent: String, of session: Session, at site: any SessionSite) throws {
    var missing: [String] = []
    var folder = parent
    while folder.count > 1, !site.machine.isFolder(folder) {
      missing.append(folder)
      folder = (folder as NSString).deletingLastPathComponent
    }
    guard !missing.isEmpty else { return }
    let others = queue.sync {
      entries.values.map(\.session).filter { $0.id != session.id && $0.siteKey == session.siteKey && !$0.cwd.isEmpty }
    }
    let name = { (path: String) in (path as NSString).lastPathComponent }
    for other in others {
      for folder in missing where sameBytes(name(folder), name(other.cwd)) {
        guard try sameBytes(folder, other.cwd) || site.samePath(folder, other.cwd) else { continue }
        throw APIError(
          "it is inside \(other.cwd), the folder of \(other.mention), which is gone too. Resume \(other.mention) or make that folder, then resume again."
        )
      }
    }
  }

  /// A folder that git fills for one try of a resume. Its name holds the session's id and the time of the try, so sbd
  /// can find what an earlier try left.
  struct StagedWorktree {
    /// How long git can still fill a folder after sbd named it: the wait for a session of the host and then the
    /// command each take up to `worktreeChangeSeconds`, and a minute covers the rest.
    static let busyMs = Int64(2 * TimedMachine.worktreeChangeSeconds + 60) * 1000
    /// What a removal adds to the folder's name before it deletes the folder.
    static let removedSuffix = ".rm"
    /// The longest name that a folder can have on the file systems that hosts use, in bytes.
    private static let longestName = 255

    var path: String
    var madeAt: Int64

    var name: String { (path as NSString).lastPathComponent }

    /// The name of each staged folder of the session `id`, whose folder is `cwd`, up to the time. It cuts a long
    /// folder name so that the time, which has at most 19 digits, and `removedSuffix` still fit.
    private static func namePrefix(cwd: String, id: String) -> String {
      let tail = ".sb-\(id)-"
      var stem = (cwd as NSString).lastPathComponent
      while stem.utf8.count + tail.utf8.count + 19 + removedSuffix.utf8.count > longestName, !stem.isEmpty {
        stem.removeLast()
      }
      return stem + tail
    }

    init(of session: Session, madeAt: Int64) {
      let parent = (session.cwd as NSString).deletingLastPathComponent
      let name = Self.namePrefix(cwd: session.cwd, id: session.id) + String(madeAt)
      path = (parent as NSString).appendingPathComponent(name)
      self.madeAt = madeAt
    }

    /// The time in `name` when it is the name of a staged folder of one of the sessions `ids`, whose folder is `cwd`,
    /// with or without `removedSuffix`. It is nil for any other name. The time is plain digits, so it is never
    /// negative. The names compare as bytes, because a host keeps two spellings of one text apart.
    static func madeAt(inName name: String, cwd: String, ids: [String]) -> Int64? {
      var name = Array(name.utf8)
      let suffix = Array(removedSuffix.utf8)
      if name.suffix(suffix.count) == suffix[...] { name.removeLast(suffix.count) }
      for id in ids {
        let prefix = Array(namePrefix(cwd: cwd, id: id).utf8)
        guard name.starts(with: prefix) else { continue }
        let digits = name.dropFirst(prefix.count)
        guard !digits.isEmpty, digits.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }) else {
          continue
        }
        return Int64(String(decoding: digits, as: UTF8.self))
      }
      return nil
    }

    /// Whether git can still fill a locked staged folder that a try made at `madeAt`. A time after `now` says nothing
    /// about the folder's age, so it counts as one that git can still fill.
    static func isBusy(madeAt: Int64, now: Int64) -> Bool {
      guard madeAt >= 0, madeAt <= now else { return true }
      return now - madeAt < busyMs
    }
  }

  /// Takes the staged folder `$1` out of the reach of a publish and deletes it. The rename is the one step that
  /// decides between the two: after it, `publishScript` can't move the folder to the session's path, and when the
  /// publish renamed first, this finds nothing to delete. It also deletes what an earlier run that broke off left.
  /// Another run can delete the same folder at the same time, so a file that is already gone is no error.
  static let removeStagedScript = #"""
    import os, shutil, sys
    staged = os.fsencode(sys.argv[1])
    gone = staged + os.fsencode(sys.argv[2])

    def delete():
        for _ in range(3):
            shutil.rmtree(gone, ignore_errors=True)
            if not os.path.lexists(gone):
                return
        sys.exit("can't delete " + os.fsdecode(gone))

    delete()
    try:
        os.rename(staged, gone)
    except FileNotFoundError:
        pass
    delete()
    """#

  private func deleteStaged(_ staged: String, at site: any SessionSite) throws {
    let r = try site.runPython(
      Self.removeStagedScript, [staged, StagedWorktree.removedSuffix], timeout: TimedMachine.worktreeChangeSeconds)
    guard r.status == 0 else { throw APIError("sbd can't delete the staged folder \(staged): \(r.problem)") }
  }

  /// Removes the staged folders that earlier tries left for the session, or for another session with the same folder.
  /// git keeps a worktree locked while it checks it out, so this throws for a locked one that git can still fill. A
  /// lock that is older belongs to a git that was killed. git unlocks the worktree before it runs a `post-checkout`
  /// hook, so this also throws for a folder of any age while a process uses it, or when the host can't check that.
  ///
  /// A staged folder is one beside the session's folder with a staged folder's name. git lists a worktree that
  /// someone moved under its old name, and that one is not sbd's to remove. A publish that broke off leaves a folder
  /// that git no longer lists under its own name, so this also reads the names beside the session's folder.
  private func removeStagedWorktrees(of session: Session, at site: any SessionSite) throws {
    // `recreateTarget` reports a repository that is gone or that git can't read.
    guard let repo = try? worktreeRepo(session, at: site), let records = try? worktreeEntries(repo, at: site) else {
      return
    }
    let cwd = session.cwd
    let parent = (cwd as NSString).deletingLastPathComponent
    let ids = queue.sync {
      entries.values.map(\.session).filter { $0.siteKey == session.siteKey && sameBytes($0.cwd, cwd) }.map(\.id)
    }
    let suffix = StagedWorktree.removedSuffix
    let madeAt = { (name: String) in StagedWorktree.madeAt(inName: name, cwd: cwd, ids: ids) }
    var listed: [String: WorktreeEntry] = [:]
    for record in records {
      let name = (record.path as NSString).lastPathComponent
      let folder = (record.path as NSString).deletingLastPathComponent
      guard madeAt(name) != nil, !name.hasSuffix(suffix) else { continue }
      if try sameBytes(folder, parent) || site.samePath(folder, parent) { listed[name] = record }
    }
    let found = site.machine.list(parent).filter { madeAt($0) != nil }.map {
      $0.hasSuffix(suffix) ? String($0.dropLast(suffix.count)) : $0
    }
    for name in Set(found).union(listed.keys).sorted() {
      let record = listed[name]
      let staged = record?.path ?? (parent as NSString).appendingPathComponent(name)
      if record?.locked == true, let made = madeAt(name), StagedWorktree.isBusy(madeAt: made, now: nowMs()) {
        throw GitUnanswered(
          description:
            "git still checks out the worktree of \(session.mention) for an earlier resume, in \(staged). Resume again in a few minutes."
        )
      }
      for folder in [staged, staged + suffix] {
        guard let user = try site.folderUsers(folder).first else { continue }
        throw GitUnanswered(
          description:
            "process \(user.pid) still uses \(folder), which an earlier resume of \(session.mention) left. It can be a git hook. Resume again when it ends, or end it yourself."
        )
      }
      try deleteStaged(staged, at: site)
      guard let record else { continue }
      // git removes its record of a worktree whose folder is gone, and of a locked one only with a second `--force`.
      let force = record.locked ? ["--force", "--force"] : ["--force"]
      let removed = try runGit(repo, ["worktree", "remove"] + force + [staged], at: site, limit: .unlimited)
      guard removed.status == 0 else {
        throw APIError("sbd can't remove \(staged), which an earlier resume left: \(removed.problem)")
      }
    }
  }

  /// Moves the staged worktree `$1` to `$2` in the repository whose common folder is `$3`. It points git's record of
  /// the staged worktree at `$2`, removes each other record that names `$2`, which is the record of the folder that
  /// was there before, and renames the folder. One rename takes a record out of git's sight before its files go, so
  /// git never lists a record that is half deleted. So no folder is ever at `$2` while a second record names `$2`, and
  /// `git worktree prune` keeps the record of a folder that is there. `git worktree move` doesn't fit: it refuses a
  /// repository with submodules, and it moves the folder into one that is at `$2`.
  ///
  /// It exits 4, with nothing at `$2` that it put there, when:
  /// - `$1` is not a linked worktree of that repository.
  /// - Another record that names `$2` is locked, or holds the repositories of submodules, which only that record has.
  /// - The staged worktree's record holds the repositories of submodules. Each of them names the staged folder.
  /// - Something is at `$2`, or the host has no rename that fails when something is there.
  ///
  /// The first three and a look at `$2` come before any change. Once the record names `$2`, it stays git's record
  /// of `$2` when the rename fails or the script stops, and `removeStagedWorktrees` deletes the staged folder.
  static let publishScript = #"""
    import ctypes, errno, os, shutil, sys
    join, real = os.path.join, os.path.realpath
    staged, cwd, common = map(os.fsencode, sys.argv[1:4])
    records = join(common, b"worktrees")
    trash = join(common, b"sb-old-worktree")

    def read(path):
        with open(path, "rb") as f:
            return f.read()

    def refuse(why):
        sys.stderr.buffer.write(why)
        sys.exit(4)

    def rename_new(old, new):
        libc = ctypes.CDLL(None, use_errno=True)
        if sys.platform == "darwin":
            failed = libc.renamex_np(old, new, 4)
        else:
            failed = libc.renameat2(-100, old, -100, new, 1)
        if failed:
            raise OSError(ctypes.get_errno(), os.strerror(ctypes.get_errno()))

    pointer = read(join(staged, b".git")).rstrip(b"\r\n")
    record = real(join(staged, pointer[len(b"gitdir: "):]))
    if not pointer.startswith(b"gitdir: ") or os.path.dirname(record) != real(records):
        refuse(staged + b" is not a worktree of " + common)
    gitdir = join(record, b"gitdir")
    old = os.path.dirname(read(gitdir).rstrip(b"\r\n"))
    if os.path.basename(old) != os.path.basename(staged):
        refuse(b"git's record of " + staged + b" names " + old)
    if os.path.lexists(join(record, b"modules")):
        refuse(b"a git hook set up submodules in " + staged + b", and sbd can't move those to " + cwd)
    others = []
    for name in os.listdir(records):
        other = join(records, name)
        try:
            same = real(join(other, read(join(other, b"gitdir")).rstrip(b"\r\n"))) == real(join(cwd, b".git"))
        except (FileNotFoundError, NotADirectoryError):
            continue
        if same and real(other) != record:
            others.append(other)
    for other in others:
        if os.path.lexists(join(other, b"locked")):
            refuse(b"git keeps its record of " + cwd + b" locked, in " + other)
        if os.path.lexists(join(other, b"modules")):
            refuse(b"git's record of the folder that was at " + cwd + b" holds the repositories of its submodules, "
                   b"which a new worktree would delete. Move " + join(other, b"modules") + b" to another place")

    if os.path.lexists(cwd):
        refuse(cwd + b" exists now, and sbd didn't make it, so sbd left it as it is")
    with open(gitdir + b".sb", "wb") as f:
        f.write(join(os.path.dirname(old), os.path.basename(cwd), b".git") + b"\n")
    os.replace(gitdir + b".sb", gitdir)
    for other in others:
        shutil.rmtree(trash, ignore_errors=True)
        try:
            os.rename(other, trash)
        except OSError as e:
            refuse(b"sbd can't remove git's old record of " + cwd + b", " + other + b": " + os.fsencode(str(e)))
        shutil.rmtree(trash, ignore_errors=True)
    try:
        rename_new(staged, cwd)
    except AttributeError:
        refuse(b"the host's C library has no rename that fails when something is at the new path")
    except OSError as e:
        if e.errno in (errno.EEXIST, errno.ENOTEMPTY):
            refuse(cwd + b" exists now, and sbd didn't make it, so sbd left it as it is")
        refuse(b"the rename of " + staged + b" to " + cwd + b" failed: " + os.fsencode(str(e)))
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
