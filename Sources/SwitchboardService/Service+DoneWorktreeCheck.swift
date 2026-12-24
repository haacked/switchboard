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
  /// The other ignored paths, relative to the worktree and without the slash that git puts after a folder.
  var saved: [String]
  /// git's folder of the worktree, and the names of the files that other tools left in it.
  var gitFolder: String
  var savedGitFiles: [String]
  /// As the record of the session has them.
  var folderAccess: [String: FolderAccess]
  var gitFolderAccess: FolderAccess?
}

/// The check before sbd removes the worktree of a session that was marked Done. Every function here throws unless it
/// can show its part of one property: a resume brings back the path, the branch, the commit, and each file that no
/// tool makes again. sbd can move such a file only when it is a file, a folder, or a symlink, and in no repository. An
/// entry that sbd doesn't know, and a read that fails, throw too.
extension Service {
  /// Runs every check on the worktree whose files are in `folder`, which is `cwd` or the path where sbd set the folder
  /// aside. git's record names `cwd` in both cases. `last` is the HEAD of an earlier check, which must not have
  /// changed. `searching` is false for a check that a later one repeats, because the search for what git status leaves
  /// out takes 5 s in a folder of 270,000 files. `restored` are folders whose access the record already restores. It
  /// reads only, except for a file in sbd's home that shows the umask, and it runs off the state queue.
  func checkDoneWorktree(
    _ session: Session, in folder: String, last: WorktreeHead? = nil, searching: Bool = true,
    besides restored: Set<String> = []
  ) throws -> DoneWorktreeCheck {
    let cwd = session.cwd
    try requirePlainFolder(folder, naming: cwd)
    let (repo, worktrees) = try mainRepo(of: session)
    try queue.sync { try requireAlone(session) }
    try requireUnlockedAndEmptyOfWorktrees(session, repo: repo, worktrees)
    let admin = try requireTrashHoldsWorktree(session, folder)
    let gitFolder = try gitFolderEntries(admin)
    if let entry = DoneWorktree.unknownEntry(inGitFolder: gitFolder) {
      throw APIError(
        "git's folder of the worktree holds \(entry), which sbd can't bring back. A git operation may be in progress. The folder is \(admin)."
      )
    }
    let ignored = try requireNoChangedFiles(
      folder, naming: cwd, listingIgnored: true, strict: true, at: mac)
    let index = try stagedEntries(folder, at: mac)
    try requireNoSubmodules(index, naming: cwd)
    try requireNoHidingAttributes(folder, naming: cwd, at: mac)
    let (head, branch) = try checkedOutHead(folder, naming: cwd, last: last)
    try requireSafeCommit(session, head.commit, on: branch, in: folder)
    try requireNoLostCommits(headLog: "\(admin)/logs/HEAD", on: branch, in: repo)
    try requireResumable(session, head, on: branch, repo: repo)
    let (deleted, saved) = try sortIgnored(ignored, in: folder, naming: cwd)
    let folderAccess = try folderAccess(above: saved, in: folder)
    try requireAccessOfANewCheckout(index, in: folder, naming: cwd, besides: restored.union(folderAccess.keys))
    if searching { try requireNothingHidden(deleting: deleted, saving: saved, in: folder, naming: cwd) }
    let toolFiles = DoneWorktree.toolFiles(inGitFolder: gitFolder)
    if !toolFiles.isEmpty, linkStatus(admin).map(trashShares(volumeOf:)) != true {
      throw APIError(
        "\(admin) is on another volume than \(home.path), so sbd can't save \(preview(toolFiles)) from it.")
    }
    return DoneWorktreeCheck(
      repo: repo, head: head, branch: branch, deleted: deleted, saved: saved, gitFolder: admin,
      savedGitFiles: toolFiles, folderAccess: folderAccess,
      gitFolderAccess: toolFiles.isEmpty ? nil : try OpenFolder(admin).access())
  }

  /// Who may open the folder and each folder above one of the paths, by its path in the folder. A put-back makes them
  /// again. It throws when one has an access control list, which a put-back couldn't make again.
  private func folderAccess(above paths: [String], in folder: String) throws -> [String: FolderAccess] {
    let root = try OpenFolder(folder)
    var found = ["": try root.access()]
    for path in paths {
      var above = root
      var parts: [String] = []
      for part in OpenFolder.parts(path).dropLast() {
        above = try above.folder(part)
        parts.append(part)
        found[parts.joined(separator: "/")] = try above.access()
      }
    }
    return found
  }

  /// Throws when a tracked file, or a folder above one, keeps out users whom git would let in on a new checkout,
  /// because a resume would let them in. `restored` are the folders whose access a resume brings back.
  private func requireAccessOfANewCheckout(
    _ index: [Substring], in folder: String, naming cwd: String, besides restored: Set<String>
  ) throws {
    var made: [String: Int] = [:]
    for entry in index {
      let path = String(entry.drop { $0 != "\t" }.dropFirst())
      if entry.hasPrefix("100755 ") { made[path] = 0o777 } else if entry.hasPrefix("100") { made[path] = 0o666 }
      var above = OpenFolder.parts(path).dropLast()
      while !above.isEmpty, made.updateValue(0o777, forKey: above.joined(separator: "/")) == nil {
        above = above.dropLast()
      }
    }
    let umask = try OpenFolder(home.path).umask()
    for (path, mode) in made.sorted(by: { $0.key < $1.key }) where !restored.contains(path) {
      let access = try OpenFolder.access(at: "\(folder)/\(path)")
      guard access.isMorePrivate(thanMadeWith: mode, umask: umask) else { continue }
      throw APIError(
        "\(path) in \(cwd) has the mode \(String(access.mode, radix: 8)), and a resume would let more users read or change it. Give it the mode that git gives it, or move it out of the worktree."
      )
    }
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
    guard let status = linkStatus(folder) else { throw APIError("\(cwd) was gone.") }
    guard isFolder(status) else { throw APIError("\(cwd) is a symlink or a file, not a folder.") }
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
  /// from it. It also returns the worktrees that git lists.
  private func mainRepo(of session: Session) throws -> (path: String, worktrees: [WorktreeEntry]) {
    guard let repo = session.repo, mac.machine.isFolder(repo) else {
      throw APIError("the repository of the worktree, \(session.repo ?? "which sbd doesn't know"), is gone.")
    }
    let worktrees = try worktreeEntries(repo, at: mac)
    guard let main = worktrees.first?.path, try mac.samePath(main, repo) else {
      throw APIError("the session's repository \(repo) is not the main checkout, so a resume can lose it.")
    }
    return (repo, worktrees)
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
    let others = entries.values.map(\.session).filter { $0.id != session.id && $0.host == nil }
    // Many sessions share a repository, and each answer resolves its path on the disk.
    let inside = Set(others.compactMap(\.repo)).first { Self.folder($0, isAtOrInside: session.cwd) }
    if let made = others.first(where: { $0.repo != nil && $0.repo == inside }) {
      throw APIError("the worktree of \(mention(made.id)) was made from \(session.cwd).")
    }
    if e.session.reclaim != nil {
      throw APIError("a reclaim of \(mention(session.id)) freed the disk space of its rebuildable files.")
    }
    if let schedule = e.session.allSchedules.first {
      throw APIError("\(mention(session.id)) has the schedule \(schedule.id), which needs the folder.")
    }
  }

  /// Throws when git locks the worktree, whoever locked it, and when another worktree of the repository is inside it.
  private func requireUnlockedAndEmptyOfWorktrees(
    _ session: Session, repo: String, _ worktrees: [WorktreeEntry]
  ) throws {
    let entry = try linkedWorktreeEntry(repo, of: session, among: worktrees, at: mac)
    if entry.locked { throw APIError("git keeps the worktree \(entry.path) locked.") }
    let inner = worktrees.first {
      $0.path != entry.path && Self.folder($0.path, isAtOrInside: session.cwd)
    }
    if let inner { throw APIError("another worktree of the repository is inside the folder, at \(inner.path).") }
  }

  /// What is in a git folder, with the names inside each folder down to `depth`. It throws when it can't read one.
  private func gitFolderEntries(_ admin: String, depth: Int = 1) throws -> [String: GitFolderEntry] {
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
    return try entries(admin, depth: depth)
  }

  /// The entries of the index, each as `<mode> <id> <stage><tab><path>`.
  private func stagedEntries(_ folder: String, at site: any SessionSite) throws -> [Substring] {
    try strictGitOutput(folder, ["ls-files", "--stage", "-z"], at: site).split(separator: "\0")
  }

  /// Throws when the index holds a submodule, whose own folder sbd doesn't check, whether or not it is populated.
  private func requireNoSubmodules(_ index: [Substring], naming cwd: String) throws {
    let link = index.first { $0.hasPrefix("160000 ") }
    guard let link else { return }
    throw APIError("\(cwd) has the submodule \(link.drop { $0 != "\t" }.dropFirst()).")
  }

  /// Throws when a tracked file has the `ident` attribute or a git filter other than LFS. A filter such as nbstripout
  /// removes text before git compares the file, and `ident` removes the text of each `$Id$`. So `git status` doesn't
  /// show that text, and no commit holds it.
  private func requireNoHidingAttributes(_ folder: String, naming cwd: String, at site: any SessionSite) throws {
    for (attribute, harmless) in [("filter", [":(exclude,attr:filter=lfs)"]), ("ident", [])] {
      let files = try strictGitOutput(
        folder,
        ["ls-files", "-z", "--", ".", ":(exclude,attr:!\(attribute))", ":(exclude,attr:-\(attribute))"] + harmless,
        at: site)
      guard let file = files.split(separator: "\0").first else { continue }
      throw APIError(
        "the git attribute \(attribute) applies to \(file) in \(cwd), so git status can miss a change in it.")
    }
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

  /// Sorts the ignored paths into those that a tool makes again, which sbd deletes, and the others, which it saves. A
  /// path that a keep rule of config.json names is saved. It throws when a rule could be missing, and when git lists a
  /// path that isn't there.
  private func sortIgnored(
    _ ignored: [String], in folder: String, naming cwd: String
  ) throws -> (deleted: [String], saved: [String]) {
    guard !ignored.isEmpty else { return ([], []) }
    // `currentConfig` can hold the defaults, which lack the user's keep rules.
    guard let settings = doneWorktreeConfig()?.reclaim, settings.unread.isEmpty else {
      throw APIError("sbd can't read the reclaim section of \(home.config), which says which files to keep.")
    }
    let rules = settings.rules(for: try doneRepository(folder))
    var (deleted, saved): ([String], [String]) = ([], [])
    for path in ignored {
      if IgnoredPath.classify(path, keep: rules.keep, rebuildable: rules.rebuildable) == .rebuildable {
        deleted.append(path)
        continue
      }
      let entry = path.hasSuffix("/") ? String(path.dropLast()) : path
      guard linkStatus("\(folder)/\(entry)") != nil else {
        throw APIError("git lists \(entry) in \(cwd), and sbd can't find it, so sbd can't save it.")
      }
      saved.append(entry)
    }
    return (deleted, saved)
  }

  /// Throws when the folder holds something that `git status` leaves out: an entry that can't be read, a `.git` entry
  /// outside the ignored paths, a repository in a path that sbd deletes that may hold work of its own, and a git
  /// repository, a socket, a pipe, or a device in a path that sbd saves. sbd can't check a repository of another
  /// tool, so each one may hold work. A move breaks the links between a git repository and its worktrees. git shows
  /// the files of a bare repository outside the ignored paths, because it takes them for ordinary files.
  private func requireNothingHidden(
    deleting deleted: [String], saving saved: [String], in folder: String, naming cwd: String
  ) throws {
    let found = try FolderSearch(folder, besides: ".git")
    if let unreadable = found.unreadable {
      throw APIError(
        "sbd can't read \(unreadable.path) in \(cwd), so it can't tell what the removal would lose: \(unreadable.problem)."
      )
    }
    let (deleted, saved) = (
      deleted.map { ReclaimPlan.absolute($0, in: folder) }, saved.map { ReclaimPlan.absolute($0, in: folder) }
    )
    func isInside(_ entry: String, _ roots: [String]) -> Bool {
      roots.contains { isPath("\(folder)/\(entry)", atOrBelow: $0) }
    }
    if let special = found.specialFiles.first(where: { isInside($0, saved) }) {
      throw APIError("\(special) in \(cwd) is a socket, a pipe, or a device, which sbd can't save. Delete it.")
    }
    if let other = found.otherRepositories.first(where: { isInside($0, deleted) }) {
      throw APIError(
        "\(other) in \(cwd) belongs to a repository that sbd can't check for work of its own. Move or delete it if you don't need it."
      )
    }
    for bare in found.bareRepositories {
      if isInside(bare, saved) { throw savedRepositoryError(bare, cwd) }
      guard isInside(bare, deleted) else { continue }
      do {
        try requireUntouchedMirror("\(folder)/\(bare)", movedFrom: cwd, to: folder)
      } catch {
        throw APIError(
          "\(bare) in \(cwd) is a git repository that may have work of its own. \(Wait.sentence("\(error)"))")
      }
    }
    for entry in found.gitEntries {
      let checkout = (entry as NSString).deletingLastPathComponent
      if isInside(entry, saved) { throw savedRepositoryError(checkout, cwd) }
      guard isInside(entry, deleted) else {
        throw APIError(
          "\(cwd) holds \(entry), and git status shows nothing about it. Move or delete it if you don't need it.")
      }
      do {
        try requireUntouchedCheckout("\(folder)/\(checkout)", movedFrom: cwd, to: folder)
      } catch {
        throw APIError(
          "\(checkout) in \(cwd) holds a git checkout that may have work of its own. \(Wait.sentence("\(error)"))")
      }
    }
  }

  private func savedRepositoryError(_ path: String, _ cwd: String) -> APIError {
    APIError(
      "\(path) in \(cwd) holds a git repository, and sbd can't save one, because a move breaks its links. Move or delete it."
    )
  }

  // MARK: The clones that SwiftPM makes

  /// Throws unless the bare repository at `path` shows that it is a mirror clone as the tool left it. Its settings must
  /// be those of `git clone --mirror` from the network, it must pass `requireFetchedGitFolder`, and its last fetch must
  /// have brought the object of each ref and of HEAD. A push from a checkout beside it leaves a ref that no fetch
  /// brought. SwiftPM keeps such clones in `.build/repositories`.
  private func requireUntouchedMirror(_ path: String, movedFrom cwd: String, to folder: String) throws {
    let read = { [self] (args: [String]) in try gitOutput(path, Self.inGitFolder + args, at: mac) }
    let urls = try read(["remote", "get-url", "--all", "origin"]).split(separator: "\n").map(String.init)
    guard try read(["config", "--type=bool", "--get-all", "remote.origin.mirror"]) == "true",
      try read(["config", "--get-all", "remote.origin.fetch"]) == "+refs/*:refs/*", try read(["remote"]) == "origin",
      !urls.isEmpty, urls.allSatisfy(Self.isNetworkURL)
    else { throw APIError("it is no mirror of one repository on the network.") }
    let refs = try requireFetchedGitFolder(path, isMirror: true, movedFrom: cwd, to: folder)
    guard refs.isSubset(of: fetchedIds(path)) else {
      throw APIError("its last fetch from the network didn't bring each of its refs.")
    }
  }

  /// The ids that the last fetch of the repository whose git folder is `path` brought from the network. git writes
  /// `FETCH_HEAD` anew on each fetch, with a line `<id><tab><for merge><tab><what> of <URL>` for each ref. It is empty
  /// when git keeps no such file.
  private func fetchedIds(_ path: String) -> Set<String> {
    let lines = mac.machine.text("\(path)/FETCH_HEAD")?.split(separator: "\n") ?? []
    return Set(
      lines.compactMap { line in
        let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 3 else { return nil }
        let url = fields[2].range(of: "' of ", options: .backwards).map { String(fields[2][$0.upperBound...]) }
        return Self.isNetworkURL(url ?? fields[2]) ? fields[0] : nil
      })
  }

  // MARK: The checkouts that a tool makes

  /// The options that make git read the git folder where it runs and not the repository of a parent folder, with each
  /// commit as it was made. git otherwise stops when `core.worktree` names a folder that is gone, as for a submodule
  /// that the checkout no longer has.
  private static let inGitFolder = ["--no-replace-objects", "--git-dir=.", "--work-tree=."]

  /// Throws unless the checkout at `path` shows that it is as the tool left it: `git status` is clean, no file can
  /// hide a change from git, and its git folder passes `requireFetchedGitFolder`. `git status` shows nothing about a
  /// file in the folder of a submodule that git didn't clone, so a submodule throws.
  private func requireUntouchedCheckout(_ path: String, movedFrom cwd: String, to folder: String) throws {
    let gitFolder = try gitOutput(path, ["rev-parse", "--absolute-git-dir"], at: mac)
    let site = try siteForObjects(borrowedObjects(gitFolder, movedFrom: cwd, to: folder))
    guard !checkoutHoldsWork(path, at: site) else {
      throw APIError("git shows a changed, an ignored, or a hidden file in it, or a commit that no remote has.")
    }
    try requireNoSubmodules(stagedEntries(path, at: site), naming: path)
    try requireNoHidingAttributes(path, naming: path, at: site)
    try requireFetchedGitFolder(gitFolder, movedFrom: cwd, to: folder)
  }

  /// Throws unless the git folder at `path` holds only what git leaves there while no operation runs, and a fetch from
  /// the network brought every commit that a ref, HEAD, `ORIG_HEAD`, `FETCH_HEAD`, or a log names. A remote-tracking
  /// ref shows nothing, because the URL of its remote can have changed since git wrote it. The same holds for each
  /// repository below `modules`. Unless it is a mirror, HEAD must have a log, and the index must be the one of HEAD.
  /// Every rule for a git folder belongs here, so that it reaches mirrors, checkouts, and submodules. It returns the
  /// ids that the refs and HEAD name.
  @discardableResult
  private func requireFetchedGitFolder(
    _ path: String, isMirror: Bool = false, isModule: Bool = false, movedFrom cwd: String, to folder: String
  ) throws -> Set<String> {
    let entries = try gitFolderEntries(path)
    if let entry = DoneWorktree.unknownEntry(inToolsGitFolder: entries, isMirror: isMirror) {
      throw APIError("its git folder holds \(entry), which git doesn't leave there when no operation runs.")
    }
    if let object = try files(below: "\(path)/objects").first(where: { !DoneWorktree.isObjectFile($0) }) {
      throw APIError("its git folder holds objects/\(object), which git doesn't leave there.")
    }
    try requireToolsText(path, entries, isModule: isModule)
    guard isMirror || entries["logs"]?.names?.contains("HEAD") == true else {
      throw APIError("git keeps no log of its HEAD.")
    }

    let borrowed = try borrowedObjects(path, movedFrom: cwd, to: folder)
    let site = siteForObjects(borrowed)
    let git = Self.inGitFolder
    let refs = try strictGitOutput(path, git + ["for-each-ref", "--format=%(objectname) %(refname)"], at: site)
      .split(separator: "\n").map { $0.split(separator: " ", maxSplits: 1).map(String.init) }
    let names = Set(refs.map { $0[1] })
    // git passes over a lock and over any other file there that is no ref.
    if let other = try files(below: "\(path)/refs").first(where: { !names.contains("refs/\($0)") }) {
      throw APIError("its git folder holds refs/\(other), which is no ref.")
    }
    let head = try gitOutput(path, git + ["rev-parse", "--verify", "HEAD"], at: site)
    let current = Set(refs.map { $0[0] } + [head])
    var named = current.union(try loggedIds(path))
    if entries["ORIG_HEAD"] != nil {
      named.formUnion(try gitFolderText("\(path)/ORIG_HEAD").split(separator: "\n").map(String.init))
    }
    if entries["FETCH_HEAD"] != nil {
      let lines = try gitFolderText("\(path)/FETCH_HEAD").split(separator: "\n")
      named.formUnion(lines.map { String($0.prefix { $0 != "\t" }) })
    }
    let sources = borrowed.values.filter { $0.hasSuffix("/objects") }
      .map { ($0 as NSString).deletingLastPathComponent }
    try requireFetched(
      named, from: ([path] + sources).reduce(into: []) { $0.formUnion(fetchedIds($1)) }, in: path, at: site)

    if entries["index"] != nil {
      let r = try runGit(path, git + ["diff-index", "--cached", "--quiet", "HEAD", "--"], at: site)
      guard r.status == 0 else { throw APIError("the index in \(path) has staged changes, or git can't read it.") }
    }
    if entries["modules"] != nil { try requireFetchedModules("\(path)/modules", movedFrom: cwd, to: folder) }
    return current
  }

  /// Throws when a text file of the git folder at `path`, which `entries` lists, holds something that neither git nor
  /// the package manager writes there. The error names a setting and never its value.
  private func requireToolsText(_ path: String, _ entries: [String: GitFolderEntry], isModule: Bool) throws {
    let settings = try strictGitOutput(
      path, Self.inGitFolder + ["config", "--file", "config", "--no-includes", "--list", "--name-only", "-z"], at: mac)
    if let setting = ToolsGitText.unknownSetting(
      settings.split(separator: "\0").map(String.init), isModule: isModule)
    {
      throw APIError("its config has the setting \(setting), which the clone didn't write.")
    }
    if ToolsGitText.holdsComment(config: try gitFolderText("\(path)/config")) {
      throw APIError("its config holds a comment.")
    }
    if entries["description"] != nil, try gitFolderText("\(path)/description") != ToolsGitText.description {
      throw APIError("its description is not the text that git writes.")
    }
    let info = entries["info"]?.names ?? []
    if info.contains("exclude"), !ToolsGitText.isExcludeWithoutPatterns(try gitFolderText("\(path)/info/exclude")) {
      throw APIError("its info/exclude holds a pattern.")
    }
    if info.contains("refs"), !ToolsGitText.isRefList(try gitFolderText("\(path)/info/refs")) {
      throw APIError("its info/refs holds more than a list of refs.")
    }
  }

  /// Throws unless `folder`, a `modules` folder or a folder in one, holds only repositories that pass
  /// `requireFetchedGitFolder` and folders of such. A submodule's name can hold a slash.
  private func requireFetchedModules(_ modules: String, movedFrom cwd: String, to folder: String) throws {
    for (name, entry) in try gitFolderEntries(modules).sorted(by: { $0.key < $1.key }) {
      guard let inside = entry.names else { throw APIError("\(modules)/\(name) is no folder of a submodule.") }
      if inside.contains("HEAD") {
        try requireFetchedGitFolder("\(modules)/\(name)", isModule: true, movedFrom: cwd, to: folder)
      } else {
        try requireFetchedModules("\(modules)/\(name)", movedFrom: cwd, to: folder)
      }
    }
  }

  /// Throws unless each of `ids` is in `fetched` or is a commit that one of `fetched` reaches. An object that git can't
  /// find throws too.
  private func requireFetched(
    _ ids: Set<String>, from fetched: Set<String>, in path: String, at site: any SessionSite
  ) throws {
    let others = ids.subtracting(fetched).sorted()
    guard !others.isEmpty else { return }
    let git = Self.inGitFolder
    let input = { (lines: [String]) in Data(lines.map { "\($0)\n" }.joined().utf8) }
    let types = try gitOutput(
      path, git + ["cat-file", "--batch-check=%(objectname) %(objecttype)"], at: site, input: input(others))
    // git prints `<name> missing` for an object that it can't find.
    guard types.split(separator: "\n").map(String.init) == others.map({ "\($0) commit" }) else {
      throw APIError("it names an object that no fetch from the network brought and that is no commit.")
    }
    // The checkout can lack an object that the mirror fetched, and `--ignore-missing` passes over that one.
    let commit = try gitOutput(
      path, git + ["rev-list", "-n", "1", "--ignore-missing", "--stdin"], at: site,
      input: input(others + fetched.sorted().map { "^\($0)" }))
    guard commit.isEmpty else {
      throw APIError("no fetch from the network that git recorded brought its commit \(commit.prefix(7)).")
    }
  }

  /// Every id that a log in the git folder names. It throws when a file there is no log.
  private func loggedIds(_ gitFolder: String) throws -> Set<String> {
    let logs = "\(gitFolder)/logs"
    guard linkStatus(logs) != nil else { return [] }
    return try files(below: logs).reduce(into: []) { ids, name in
      guard let logged = HeadLog.commits(in: try gitFolderText("\(logs)/\(name)")) else {
        throw APIError("\(logs)/\(name) is no log of git.")
      }
      ids.formUnion(logged)
    }
  }

  private func gitFolderText(_ path: String) throws -> String {
    guard let text = mac.machine.text(path) else { throw APIError("sbd can't read \(path).") }
    return text
  }

  /// The path of every file at any depth below the folder. It throws when something there is neither a file nor a
  /// folder.
  private func files(below folder: String) throws -> [String] {
    func files(_ entries: [String: GitFolderEntry], _ prefix: String) throws -> [String] {
      try entries.sorted { $0.key < $1.key }.flatMap { name, entry in
        switch entry {
        case .file: return [prefix + name]
        case .folder(let inside): return try files(inside, "\(prefix)\(name)/")
        case .other: throw APIError("\(folder)/\(prefix)\(name) is neither a file nor a folder.")
        }
      }
    }
    return try files(gitFolderEntries(folder, depth: .max), "")
  }

  /// The path in `folder` of what was at `path` below `cwd` before sbd moved `cwd` there, or nil when `path` is not
  /// below `cwd`.
  private func copy(of path: String, movedFrom cwd: String, to folder: String) -> String? {
    let old = Self.resolved(cwd)
    // git writes the path with its symlinks resolved, and the user can write it as sbd has it.
    let places = [cwd, old.gone.reduce(old.real) { ($0 as NSString).appendingPathComponent($1) }]
    guard let place = places.first(where: { path.hasPrefix($0 + "/") }), !path.contains("/../") else { return nil }
    return folder + path.dropFirst(place.count)
  }

  /// Whether git reads the URL over the network: a known scheme, or `host:path` without a slash before the colon.
  static func isNetworkURL(_ url: String) -> Bool {
    if url.contains("://") { return ["https://", "http://", "ssh://", "git://"].contains(where: url.hasPrefix) }
    guard let colon = url.firstIndex(of: ":"), colon != url.startIndex else { return false }
    // `ext::command` names a transport program.
    return !url[..<colon].contains("/") && !url[colon...].hasPrefix("::")
  }

  /// The folders of objects that the repository of the git folder borrows, each with the place where it is now.
  /// SwiftPM's checkouts name their mirror's objects by the full path, and that path names nothing while the worktree
  /// is set aside.
  private func borrowedObjects(
    _ gitFolder: String, movedFrom cwd: String, to folder: String
  ) throws -> [String: String] {
    let list = "\(gitFolder)/objects/info/alternates"
    guard linkStatus(list) != nil else { return [:] }
    let lines = try gitFolderText(list).split(separator: "\n").map(String.init)
    guard lines.allSatisfy({ $0.hasPrefix("/") }) else { throw APIError("\(list) holds more than full paths.") }
    return Dictionary(lines.map { ($0, copy(of: $0, movedFrom: cwd, to: folder) ?? $0) }) { first, _ in first }
  }

  /// This Mac, with git reading each of the borrowed folders that moved at its new place. A folder that isn't there
  /// gets no such help, so git can't read the checkout.
  private func siteForObjects(_ borrowed: [String: String]) -> any SessionSite {
    let copies = borrowed.filter { old, new in
      // A colon separates the paths in git's variable, and a quote starts a quoted one.
      old != new && !new.contains(":") && !new.contains("\"") && mac.machine.isFolder(new)
    }
    return copies.isEmpty ? mac : CheckedSite(mac, machine: BorrowingMachine(base: mac.machine, copies: copies))
  }
}

/// This Mac, where git also reads the objects in each of `copies`, by the path that git no longer finds. It drops only
/// git's message about each such path. Every other message stays, and the strict checks refuse it.
private struct BorrowingMachine: Machine {
  let base: any Machine
  let copies: [String: String]

  func run(
    _ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?
  ) throws -> CommandResult {
    var env = env ?? ProcessInfo.processInfo.environment
    env["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = copies.values.sorted().joined(separator: ":")
    // git translates its messages.
    env["LC_ALL"] = "C"
    var result = try base.run(executable, args, env: env, input: input, timeout: timeout)
    // The version of git decides which of the two it prints.
    let expected = Set(
      copies.keys.flatMap {
        [
          "error: unable to normalize alternate object path: \($0)",
          "error: object directory \($0) does not exist; check .git/objects/info/alternates",
        ]
      })
    result.stderr = result.stderr.split(separator: "\n").filter { !expected.contains(String($0)) }
      .joined(separator: "\n")
    return result
  }

  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? { base.read(path, from: offset, count: count) }
  func size(_ path: String) -> UInt64? { base.size(path) }
  func exists(_ path: String) -> Bool { base.exists(path) }
  func isFolder(_ path: String) -> Bool { base.isFolder(path) }
  func modified(_ path: String) -> Date? { base.modified(path) }
  func list(_ folder: String) -> [String] { base.list(folder) }
  func createFolder(_ path: String) throws { try base.createFolder(path) }
  func signal(_ pid: Int, _ signal: Int32) { base.signal(pid, signal) }
}
