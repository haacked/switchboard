import Foundation
import SwitchboardCore

/// What the check found in a worktree that a resume can bring back.
struct DoneWorktreeCheck {
  /// The main checkout of the repository.
  var repo: String
  var head: WorktreeHead
  var branch: String
  /// The ignored paths that a tool makes again, as git listed them.
  var deleted: [String]
}

/// The check before sbd removes the worktree of a session that was marked Done. Every function here throws unless it
/// can show its part of one property: a resume brings back the path, the branch, the commit, and each file that no
/// tool makes again. An entry that sbd doesn't know, and a read that fails, throw too.
extension Service {
  /// Runs every check on the worktree whose files are in `folder`, which is `cwd` or the path where sbd set the folder
  /// aside. git's record names `cwd` in both cases. `last` is the HEAD of an earlier check, which must not have
  /// changed. `searching` is false for a check that a later one repeats, because the search for what git status leaves
  /// out takes 5 s in a folder of 270,000 files. It reads only, and it runs off the state queue.
  func checkDoneWorktree(
    _ session: Session, in folder: String, last: WorktreeHead? = nil, searching: Bool = true
  ) throws -> DoneWorktreeCheck {
    let cwd = session.cwd
    try requirePlainFolder(folder, naming: cwd)
    let repo = try mainRepo(of: session)
    try queue.sync { try requireAlone(session) }
    try requireUnlockedAndEmptyOfWorktrees(session, repo: repo)
    try requireTrashHoldsWorktree(session, folder)
    let admin = try gitOutput(folder, ["rev-parse", "--absolute-git-dir"], at: mac)
    if let entry = DoneWorktree.unknownEntry(inGitFolder: try gitFolderEntries(admin)) {
      throw APIError(
        "git's folder of the worktree holds \(entry), which sbd can't bring back. A git operation may be in progress. The folder is \(admin)."
      )
    }
    let ignored = try requireNoChangedFiles(
      folder, naming: cwd, listingIgnored: true, strict: true, at: mac)
    try requireNoSubmodules(folder, naming: cwd)
    try requireNoFilteredFiles(folder, naming: cwd)
    let (head, branch) = try checkedOutHead(folder, naming: cwd, last: last)
    try requireSafeCommit(session, head.commit, on: branch, in: folder)
    try requireNoLostCommits(headLog: "\(admin)/logs/HEAD", on: branch, in: repo)
    try requireResumable(session, head, on: branch, repo: repo)
    try requireRebuildable(ignored, in: folder, naming: cwd)
    if searching { try requireNothingHidden(besides: ignored, in: folder, naming: cwd) }
    return DoneWorktreeCheck(repo: repo, head: head, branch: branch, deleted: ignored)
  }

  /// The GitHub owner/name of the folder's origin remote, or nil when it has no origin or one elsewhere. It throws
  /// when git can't read the remote.
  func doneRepository(_ folder: String) throws -> String? {
    let r = try runGit(folder, ["remote", "get-url", "origin"], at: mac)
    // git exits 2 when the checkout has no origin remote.
    if r.status == 2 { return nil }
    guard r.status == 0 else { throw APIError("git can't read the origin of \(folder): \(r.problem)") }
    return GitHub.repo(remoteURL: r.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  /// Whether `commit` is `other` or one of its ancestors. It throws when git can't say.
  func isAncestor(_ commit: String, of other: String, in folder: String) throws -> Bool {
    let r = try runGit(folder, ["merge-base", "--is-ancestor", commit, other], at: mac)
    guard r.status == 0 || r.status == 1 else {
      throw APIError("git can't tell whether \(other) contains \(commit): \(r.problem)")
    }
    return r.status == 0
  }

  /// Throws unless the folder is a folder of its own that sbd can rename into its home and that git still finds there.
  private func requirePlainFolder(_ folder: String, naming cwd: String) throws {
    guard let status = linkStatus(folder) else { throw APIError("\(cwd) is gone.") }
    guard status.st_mode & S_IFMT == S_IFDIR else { throw APIError("\(cwd) is a symlink or a file, not a folder.") }
    guard trashShares(volumeOf: status) else {
      throw APIError("\(cwd) is on another volume than \(home.path), so sbd can't move it in one step.")
    }
    guard let volumes = Self.mountedFolders() else {
      throw APIError("sbd can't list the mounted volumes, so it can't tell whether one is inside \(cwd).")
    }
    // After a rename of the folder, macOS still lists a volume at its old path.
    let inside = { (path: String) in Self.folder(path, isAtOrInside: folder) || Self.folder(path, isAtOrInside: cwd) }
    if let volume = volumes.first(where: inside) {
      throw APIError("a volume is mounted at \(volume), inside \(cwd).")
    }
    // `worktree.useRelativePaths` writes a path that names nothing once the folder moves.
    guard mac.machine.text("\(folder)/.git")?.hasPrefix("gitdir: /") == true else {
      throw APIError("the .git file of \(cwd) doesn't name git's folder of the worktree by its full path.")
    }
  }

  /// The session's repository, or throws unless it is there and is the main checkout. A resume adds the worktree back
  /// from it.
  private func mainRepo(of session: Session) throws -> String {
    guard let repo = session.repo, mac.machine.isFolder(repo) else {
      throw APIError("the repository of the worktree, \(session.repo ?? "which sbd doesn't know"), is gone.")
    }
    guard let main = try worktreeEntries(repo, at: mac).first?.path, try mac.samePath(main, repo) else {
      throw APIError("the session's repository \(repo) is not the main checkout, so a resume can lose it.")
    }
    return repo
  }

  /// Throws unless a resume may recreate the worktree, and nothing else of sbd needs the folder: no other session in
  /// it, below it, or made from it, and no reclaim or schedule of the session. It runs on the state queue.
  func requireAlone(_ session: Session) throws {
    guard let e = entries[session.id], canRecreateWorktree(e), e.session.cwd == session.cwd else {
      throw APIError("sbd couldn't recreate the worktree of \(session.mention) on a resume.")
    }
    if let other = sessionInFolder(of: session) {
      throw APIError("\(mention(other.id)) also runs in \(other.cwd).")
    }
    let made = entries.values.first {
      $0.session.id != session.id && $0.session.host == nil
        && $0.session.repo.map { Self.folder($0, isAtOrInside: session.cwd) } == true
    }
    if let made { throw APIError("the worktree of \(mention(made.session.id)) was made from \(session.cwd).") }
    if e.session.reclaim != nil {
      throw APIError("a reclaim of \(mention(session.id)) freed the disk space of its rebuildable files.")
    }
    if let schedule = e.session.allSchedules.first {
      throw APIError("\(mention(session.id)) has the schedule \(schedule.id), which needs the folder.")
    }
  }

  /// Throws when git locks the worktree, whoever locked it, and when another worktree of the repository is inside it.
  private func requireUnlockedAndEmptyOfWorktrees(_ session: Session, repo: String) throws {
    let entry = try linkedWorktreeEntry(repo, of: session, at: mac)
    if entry.locked { throw APIError("git keeps the worktree \(entry.path) locked.") }
    let inner = try worktreeEntries(repo, at: mac).first {
      $0.path != entry.path && Self.folder($0.path, isAtOrInside: session.cwd)
    }
    if let inner { throw APIError("another worktree of the repository is inside the folder, at \(inner.path).") }
  }

  /// What is in the worktree's git folder, with the names inside each folder. It throws when it can't read one.
  private func gitFolderEntries(_ admin: String) throws -> [String: GitFolderEntry] {
    func entries(_ folder: String, depth: Int) throws -> [String: GitFolderEntry] {
      var found: [String: GitFolderEntry] = [:]
      for name in try FileManager.default.contentsOfDirectory(atPath: folder) {
        let path = "\(folder)/\(name)"
        guard let status = linkStatus(path) else { throw APIError("\(path) went away while sbd read it.") }
        found[name] =
          switch status.st_mode & S_IFMT {
          case S_IFREG: .file(size: Int(status.st_size))
          case S_IFDIR: .folder(depth > 0 ? try entries(path, depth: depth - 1) : [:])
          default: .other
          }
      }
      return found
    }
    return try entries(admin, depth: 1)
  }

  /// Throws when the index holds a submodule, whose own folder sbd doesn't check, whether or not it is populated.
  private func requireNoSubmodules(_ folder: String, naming cwd: String) throws {
    let index = try strictGitOutput(folder, ["ls-files", "--stage", "-z"], at: mac)
    let link = index.split(separator: "\0").first { $0.hasPrefix("160000 ") }
    guard let link else { return }
    throw APIError("\(cwd) has the submodule \(link.drop { $0 != "\t" }.dropFirst()).")
  }

  /// Throws when a tracked file has a git filter other than LFS. A filter such as nbstripout removes text before git
  /// compares the file, so `git status` doesn't show that text and no commit holds it.
  private func requireNoFilteredFiles(_ folder: String, naming cwd: String) throws {
    let filtered = try strictGitOutput(
      folder,
      [
        "ls-files", "-z", "--", ".", ":(exclude,attr:!filter)", ":(exclude,attr:-filter)",
        ":(exclude,attr:filter=lfs)",
      ], at: mac)
    guard let file = filtered.split(separator: "\0").first else { return }
    throw APIError("a git filter applies to \(file) in \(cwd), so git status can miss a change in it.")
  }

  private func checkedOutHead(
    _ folder: String, naming cwd: String, last: WorktreeHead?
  ) throws -> (WorktreeHead, String) {
    let r = try runGit(folder, WorktreeHead.revParseArgs, at: mac)
    guard r.status == 0, let head = WorktreeHead(revParse: r.stdout) else {
      throw APIError("git can't read what \(cwd) has checked out: \(r.problem)")
    }
    guard let branch = head.branch else {
      throw APIError("\(cwd) has a detached HEAD at \(head.commit.prefix(7)), so no branch keeps its commit.")
    }
    guard last == nil || last == head else {
      throw APIError("\(cwd) has another commit or branch checked out than sbd checked before.")
    }
    return (head, branch)
  }

  /// Throws unless a remote-tracking branch or the head of the branch's merged PR contains the commit. A squash merge
  /// leaves the commits on no remote.
  private func requireSafeCommit(_ session: Session, _ commit: String, on branch: String, in folder: String) throws {
    let unpushed = try gitOutput(folder, ["rev-list", "-n", "1", commit, "--not", "--remotes"], at: mac)
    if unpushed.isEmpty { return }
    let pr = mergedPR(queue.sync { entries[session.id]?.facts.pr }, of: branch)
    if let merged = pr?.headSha, try runGit(folder, ["cat-file", "-e", "\(merged)^{commit}"], at: mac).status == 0,
      try isAncestor(commit, of: merged, in: folder)
    {
      return
    }
    throw APIError("the commit \(commit.prefix(7)) on \(branch) is on no remote branch and in no merged PR.")
  }

  /// Throws when the worktree's HEAD log names a commit that git keeps nowhere else, because the log goes with the
  /// worktree. The branch's own log stays, so a commit that an amend replaced doesn't count.
  private func requireNoLostCommits(headLog path: String, on branch: String, in repo: String) throws {
    guard linkStatus(path) != nil else {
      throw APIError("git keeps no log of the worktree's HEAD, so sbd can't tell whether the removal loses a commit.")
    }
    let common = try gitOutput(repo, ["rev-parse", "--path-format=absolute", "--git-common-dir"], at: mac)
    let branchLog = mac.machine.text("\(common)/logs/refs/heads/\(branch)").flatMap(HeadLog.commits(in:)) ?? []
    guard let log = mac.machine.text(path), let named = HeadLog.commits(in: log) else {
      throw APIError("sbd can't read git's log of the worktree at \(path).")
    }
    let candidates = named.subtracting(branchLog).sorted()
    var unreachable: Set<String> = []
    // The chunks keep git's arguments under the kernel's limit. `--ignore-missing` skips a commit that git already
    // deleted.
    for start in stride(from: 0, to: candidates.count, by: 500) {
      let chunk = candidates[start..<min(start + 500, candidates.count)]
      let found = try gitOutput(
        repo, ["rev-list", "--ignore-missing"] + chunk + ["--not", "--branches", "--remotes", "--tags"], at: mac)
      unreachable.formUnion(found.split(separator: "\n").map(String.init))
    }
    guard let lost = HeadLog.lost(in: log, reaches: { !unreachable.contains($0) }) else {
      throw APIError("sbd can't read git's log of the worktree at \(path).")
    }
    guard lost.isEmpty else {
      throw APIError(
        "only the log of the worktree's HEAD names \(lost.prefix(5).map { String($0.prefix(7)) }.joined(separator: ", ")), so the removal would lose those commits. Put a branch or a tag on them."
      )
    }
  }

  /// Throws unless a resume would add the worktree back on the same branch and commit.
  private func requireResumable(_ session: Session, _ head: WorktreeHead, on branch: String, repo: String) throws {
    let target: RecreateTarget
    do {
      target = try recreateTarget(session, last: head, lastBranch: branch, assumingNoRecord: true)
    } catch let error as APIError {
      throw APIError("a resume couldn't recreate the worktree: \(error)")
    }
    guard target.branch == branch, target.commit == head.commit, try mac.samePath(target.repo, repo) else {
      throw APIError("a resume would start at \(target.commit.prefix(7)) on \(target.branch) and not where it is now.")
    }
  }

  /// Throws unless a tool makes every ignored path again: when a keep rule of config.json matches one, and when sbd
  /// knows no tool that makes one.
  private func requireRebuildable(_ ignored: [String], in folder: String, naming cwd: String) throws {
    guard !ignored.isEmpty else { return }
    // `currentConfig` can hold the defaults, which lack the user's keep rules.
    guard let settings = doneWorktreeConfig()?.reclaim, settings.unread.isEmpty else {
      throw APIError("sbd can't read the reclaim section of \(home.config), which says which files to keep.")
    }
    let repo = try doneRepository(folder).flatMap(settings.repo)
    let keep = settings.keep + (repo?.keep ?? [])
    let rebuildable = Set(repo?.rebuildable ?? [])
    let stays = ignored.filter { IgnoredPath.classify($0, keep: keep, rebuildable: rebuildable) != .rebuildable }
    guard stays.isEmpty else {
      throw APIError(
        "\(cwd) has ignored files that no tool makes again, or that a keep rule names (\(stays.count)): \(preview(stays)). Move or delete them."
      )
    }
  }

  /// Throws when the folder holds something that `git status` leaves out: an entry that can't be read, a `.git` entry
  /// outside the ignored paths, and a repository inside them that holds work of its own. git shows the files of a bare
  /// repository outside the ignored paths, because it takes them for ordinary files.
  private func requireNothingHidden(besides ignored: [String], in folder: String, naming cwd: String) throws {
    let found = try FolderSearch(folder, besides: ".git")
    if let unreadable = found.unreadable {
      throw APIError(
        "sbd can't read \(unreadable.path) in \(cwd), so it can't tell what the removal would lose: \(unreadable.problem)."
      )
    }
    let roots = ignored.map { ReclaimPlan.absolute($0, in: folder) }
    let isIgnored = { (path: String) in roots.contains { path == $0 || path.hasPrefix($0 + "/") } }
    if let bare = found.bareRepositories.first(where: { isIgnored("\(folder)/\($0)") }) {
      throw APIError("\(bare) in \(cwd) holds a git checkout with work of its own.")
    }
    for entry in found.gitEntries {
      let path = "\(folder)/\(entry)"
      guard isIgnored(path) else {
        throw APIError(
          "\(cwd) holds \(entry), and git status shows nothing about it. Move or delete it if you don't need it.")
      }
      let checkout = (path as NSString).deletingLastPathComponent
      guard !checkoutHoldsWork(checkout) else {
        throw APIError(
          "\((entry as NSString).deletingLastPathComponent) in \(cwd) holds a git checkout with work of its own.")
      }
    }
  }
}
