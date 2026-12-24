import Foundation
import SwitchboardCore

/// The files that no tool makes again, which sbd moves out of a Done session's worktree before it deletes the
/// worktree, and back when a resume recreates it. Each file is at exactly one place at any time, because every move is
/// one rename, and no move replaces anything. What is on the disk decides what is left to move, because an older sbd
/// drops the record.
extension Service {
  /// Whether the session's saved folder holds anything. A folder that sbd can't read counts.
  func hasSavedFiles(_ id: String) -> Bool { !savedFolders(id).isEmpty }

  /// `savedFiles` and `savedGitFiles` of the session, without the ones that are missing or empty.
  private func savedFolders(_ id: String) -> [String] {
    [home.savedFiles(id), home.savedGitFiles(id)].filter { folder in
      linkStatus(folder) != nil && (try? FileManager.default.contentsOfDirectory(atPath: folder))?.isEmpty != true
    }
  }

  /// Whether files of the session are saved and no put-back ended since. Claude would start without them.
  func savedFilesWait(_ session: Session) -> Bool { session.savedFilesSettled != true && hasSavedFiles(session.id) }

  /// Whether the worktree that sbd removed is back, or something else is at its path, and no resume finished with it
  /// since. The folder can then be open to more users than before. sbd can stop in the middle of a resume, and the user
  /// can add the worktree. It runs on the state queue.
  func resumeIsUnfinished(_ session: Session) -> Bool {
    guard let record = session.doneWorktree?.value, record.state == .removed || record.resuming == true,
      // Only a resume that could recreate the folder finishes.
      let e = entries[session.id], canRecreateWorktree(e)
    else { return false }
    return linkStatus(session.cwd) != nil
  }

  /// The refusal to start claude in a folder that a resume must finish first, or nil. It runs on the state queue.
  func unfinishedResumeRefusal(_ session: Session) -> APIError? {
    guard session.host == nil else { return nil }
    guard savedFilesWait(session) else {
      guard resumeIsUnfinished(session) else { return nil }
      return APIError(
        "sbd removed the worktree of \(session.mention), and no resume has finished with the folder that is at \(session.cwd) now. Finish it with: sb resume \(session.id)"
      )
    }
    return APIError(
      "sbd saved files of \(session.mention) in \(home.savedWorktree(session.id)) when it removed the worktree. Use resume to put its files back: sb resume \(session.id)"
    )
  }

  /// Throws while files of an earlier removal are still saved, because a new move would mix two versions of them.
  func requireNoSavedFiles(_ session: Session) throws {
    guard hasSavedFiles(session.id) else { return }
    let fix =
      queue.sync { entries[session.id].map { savedFilesWait($0.session) } } == true
      ? "Stop the session and put them back with: sb resume \(session.id). Or move them to another place."
      : "Move or delete them."
    throw APIError(
      "sbd still has files of \(session.cwd) from an earlier removal in \(home.savedWorktree(session.id)). \(fix)")
  }

  // MARK: Out of the worktree

  /// Moves the files that no tool makes again out of the folder that sbd set aside, and returns the check of what is
  /// left. It stores the paths and who may open the folders first. It throws when a file can't move, and when the check
  /// finds another one that sbd would have to save. The caller then runs `returnFilesToAside`.
  func saveDoneFiles(_ session: Session, _ checked: DoneWorktreeCheck) throws -> DoneWorktreeCheck {
    let id = session.id
    try requireNoSavedFiles(session)
    try queue.sync {
      try store.durably {
        try update(id) {
          var record = $0.doneWorktree?.value
          record?.saved = checked.saved.isEmpty ? nil : checked.saved
          record?.savedGitFiles = checked.savedGitFiles.isEmpty ? nil : checked.savedGitFiles
          record?.folderAccess = checked.folderAccess
          record?.gitFolderAccess = checked.gitFolderAccess
          $0.doneWorktree = record.map(Box.init)
          $0.savedFilesSettled = nil
        }
      }
    }
    guard !checked.saved.isEmpty || !checked.savedGitFiles.isEmpty else { return checked }
    let own = try openSavedWorktree(id)
    let afterMove = countedGate("hold-done-worktree-save")
    if !checked.saved.isEmpty {
      let (aside, files) = (try own.folder("worktree"), try own.privateFolder("files"))
      for path in checked.saved {
        try aside.move(path: path, toPrivate: files)
        afterMove()
      }
    }
    if !checked.savedGitFiles.isEmpty {
      let (gitFolder, admin) = (try OpenFolder(checked.gitFolder), try own.privateFolder("admin"))
      for name in checked.savedGitFiles {
        try gitFolder.move(path: name, toPrivate: admin)
        afterMove()
      }
    }
    // The files that made sbd store the access of these folders are gone now.
    let restored = Set(checked.folderAccess.keys)
    let left = try checkDoneWorktree(
      session, in: home.doneWorktreeFolder(id), last: checked.head, besides: restored)
    let new = left.saved + left.savedGitFiles
    guard new.isEmpty else {
      throw APIError("\(session.cwd) got ignored files while sbd saved the others: \(preview(new)).")
    }
    return left
  }

  /// The session's folder below `done-worktrees`. It makes both when they are missing, and only the user can open them.
  func openSavedWorktree(_ id: String) throws -> OpenFolder {
    let path = home.savedWorktree(id) as NSString
    let all = path.deletingLastPathComponent as NSString
    return try OpenFolder(mac.realPath(all.deletingLastPathComponent) ?? home.path)
      .privateFolder(all.lastPathComponent).privateFolder(path.lastPathComponent)
  }

  /// Holds at the test gate `<gate>-<n>` after the nth call.
  private func countedGate(_ gate: String) -> () -> Void {
    var count = 0
    return { [self] in
      count += 1
      waitAtGate("\(gate)-\(count)")
    }
  }

  // MARK: Back into the folder that is set aside

  /// Moves the saved ignored files back into the folder that sbd set aside. It throws when a place is taken or a move
  /// fails, and the other files can be back then. A later call continues.
  func returnFilesToAside(_ session: Session) throws {
    let id = session.id
    guard hasSavedFiles(id) else { return }
    try queue.sync {
      // `releasing` and a finished state let a recovery delete the folder once git lists no worktree.
      guard var record = entries[id]?.session.doneWorktree?.value, record.state == .releasing || record.isFinished
      else { return }
      record.state = .movingAside
      try store.durably { try update(id) { $0.doneWorktree = Box(record) } }
    }
    guard linkStatus(home.savedFiles(id)) != nil else { return }
    let own = try openSavedWorktree(id)
    let access = queue.sync { entries[id]?.session.doneWorktree?.value.folderAccess }
    try moveAllBack(own.folder("files"), to: own.folder("worktree"), access ?? [:], root: access?[""])
  }

  /// Moves the saved tools' files back into git's folder of the worktree. The worktree's folder must be at `cwd` again,
  /// because `git worktree prune` deletes git's folder of a worktree that isn't there. git's folder is gone when git
  /// dropped the worktree before. The files then stay saved, and it returns the sentence that names them. It throws as
  /// `returnFilesToAside` does.
  func returnGitFiles(_ session: Session) throws -> String? {
    let id = session.id
    guard linkStatus(home.savedGitFiles(id)) != nil else { return nil }
    let own = try openSavedWorktree(id)
    let admin = try own.folder("admin")
    let names = try admin.names().map(OpenFolder.text)
    guard !names.isEmpty else { return nil }
    guard try gitListsDoneWorktree(session) else {
      try queue.sync { try update(id) { $0.savedFilesSettled = true } }
      return
        "git dropped its record of the worktree, so sbd left the tools' files from git's folder in \(home.savedGitFiles(id)): \(preview(names))."
    }
    try requireTrashHoldsWorktree(session, session.cwd)
    let gitFolder = try gitOutput(session.cwd, ["rev-parse", "--absolute-git-dir"], at: mac)
    let access = queue.sync { entries[id]?.session.doneWorktree?.value.gitFolderAccess }
    try moveAllBack(admin, to: OpenFolder(gitFolder), [:], root: access)
    return nil
  }

  /// Moves every entry of `saved` back into `folder`, and throws when one stays. `access` and `root` are as
  /// `openMadeFolders` and `MoveBack.run` take them.
  private func moveAllBack(
    _ saved: OpenFolder, to folder: OpenFolder, _ access: [String: FolderAccess], root: FolderAccess?
  ) throws {
    try saved.openMadeFolders(access)
    var moves = MoveBack(afterMove: countedGate("hold-done-worktree-rollback"))
    try moves.run(from: saved, to: folder, access: root)
    guard let path = moves.stayed.first else { return }
    throw APIError("something new is at \(folder.path)/\(path).")
  }

  /// Deletes the session's saved folders that are empty.
  func removeEmptySavedFolders(_ id: String) {
    for folder in [home.savedFiles(id), home.savedGitFiles(id), home.savedWorktree(id)] { rmdir(folder) }
  }

  // MARK: Back into the worktree of a resume

  /// Moves the saved files into the session's worktree, which a resume recreated or found at `cwd`, and stores that the
  /// put-back ended. An entry whose place is taken stays saved, and no later resume tries it again. It returns what it
  /// did, or nil when sbd had removed no worktree. It throws, and claude must not start, when `cwd` is not the
  /// session's own worktree and files wait, when a move fails, and when it can't limit who may open `cwd`. The next
  /// resume then continues. The caller holds the session. It runs off the state queue.
  func putBackDoneFiles(_ session: Session) throws -> ReturnedFiles? {
    let id = session.id
    let (record, hasFiles, removal, last) = try queue.sync {
      (
        entries[id]?.session.doneWorktree?.value, entries[id].map { savedFilesWait($0.session) } == true,
        try store.events(session: id, kinds: ["worktree-removed"], limit: 1, newest: true).last?.data,
        entries[id]?.facts.worktreeHead?.branch
      )
    }
    var report = ReturnedFiles()
    // The files of a removal that sbd broke off can wait too. The event is then from an earlier removal, or missing.
    if record?.isFinished != false { report.deleted = removal?["deleted"]?.strings ?? [] }
    // Without any record of the folders, each one that sbd made stays private, and so does each one that it joins.
    let access =
      record?.folderAccess
      ?? removal?["folderAccess"].flatMap { try? JSONCoding.convert($0, to: [String: FolderAccess].self) }
    let gitAccess =
      record?.gitFolderAccess
      ?? removal?["gitFolderAccess"].flatMap { try? JSONCoding.convert($0, to: FolderAccess.self) }
    if hasFiles {
      do {
        try moveFilesIntoWorktree(
          session, removedFrom: record?.branch ?? removal?["branch"]?.string ?? last, listed: record, access ?? [:],
          gitAccess, &report)
      } catch {
        throw APIError(
          "sbd can't put the files of \(session.mention) back into \(session.cwd), so claude doesn't start. The files that are not back are in \(home.savedWorktree(id)). \("\(error)".sentence) To start claude without them, move \(home.savedWorktree(id)) to another place."
        )
      }
    } else {
      try narrowWorktree(session, to: access ?? [:])
    }
    let isFirst = record?.state == .removed
    guard hasFiles || isFirst || record?.resuming == true else { return nil }
    try queue.sync {
      if !report.isEmpty { try recordStored(id, "files-returned", try JSON(encoding: report)) }
      try update(id) {
        if !report.kept.isEmpty { $0.savedFilesSettled = true }
        if var record = $0.doneWorktree?.value, record.state == .removed || record.resuming == true {
          record.state = .returned
          record.resuming = nil
          $0.doneWorktree = Box(record)
        }
      }
    }
    return report.isEmpty ? nil : report
  }

  /// Gives the folder at `cwd`, and each folder in it that `access` lists, no more permissions than `access`. The user
  /// can have moved the saved files away, and the folders above them would stay open. A folder that is certainly not
  /// the session's own worktree keeps its mode, because the user put it there.
  private func narrowWorktree(_ session: Session, to access: [String: FolderAccess]) throws {
    guard !access.isEmpty, let repo = session.repo, !isOtherFolder(session.cwd, than: repo) else { return }
    do {
      try OpenFolder(session.cwd).narrowFolders(to: access)
    } catch {
      throw APIError(
        "sbd can't make \(session.cwd) as private as it was before the removal, so claude doesn't start. \("\(error)".sentence) Fix that, or move the folder to another place, and then run: sb resume \(session.id)"
      )
    }
  }

  /// Whether something else than a worktree of the repository is at `folder`: a symlink, a file, a folder without a
  /// `.git` entry, or a checkout of another repository. It is false when git can't tell, as when the repository moved.
  private func isOtherFolder(_ folder: String, than repo: String) -> Bool {
    guard let status = linkStatus(folder), status.st_mode & S_IFMT == S_IFDIR, linkStatus("\(folder)/.git") != nil
    else { return true }
    let common = { [self] in
      try gitOutput($0, ["rev-parse", "--path-format=absolute", "--git-common-dir"], at: mac)
    }
    guard let own = try? common(repo), let its = try? common(folder) else { return false }
    return (try? mac.samePath(own, its)) == false
  }

  /// The moves of `putBackDoneFiles`. `branch` is the one that the worktree had when sbd saved the files.
  private func moveFilesIntoWorktree(
    _ session: Session, removedFrom branch: String?, listed record: DoneWorktree?,
    _ access: [String: FolderAccess], _ gitAccess: FolderAccess?, _ report: inout ReturnedFiles
  ) throws {
    let id = session.id
    let worktree = try OpenFolder(session.cwd)
    guard let branch else { throw APIError("sbd doesn't know which branch the files belong to.") }
    let gitFolder = try gitFolderOfOwnWorktree(session, on: branch)
    guard worktree.isAt(session.cwd) else { throw APIError("\(session.cwd) changed while sbd checked it.") }
    try worktree.narrowFolders(to: access)
    let own = try openSavedWorktree(id)
    let afterMove = countedGate("hold-done-worktree-put-back")
    if linkStatus(home.savedFiles(id)) != nil {
      var moves = MoveBack(afterMove: afterMove)
      let files = try own.folder("files")
      try files.openMadeFolders(access)
      try moves.run(from: files, to: worktree, access: access[""])
      report.kept += moves.stayed.map { kept($0, in: home.savedFiles(id), placedIn: session.cwd) }
      report.returned += returnedPaths(moves, listed: record?.saved)
    }
    if linkStatus(home.savedGitFiles(id)) != nil {
      var moves = MoveBack(afterMove: afterMove)
      try moves.run(from: own.folder("admin"), to: OpenFolder(gitFolder), access: gitAccess)
      report.kept += moves.stayed.map { kept($0, in: home.savedGitFiles(id), placedIn: gitFolder) }
      report.returned += returnedPaths(moves, listed: record?.savedGitFiles).map { "\(gitFolder)/\($0)" }
    }
    removeEmptySavedFolders(id)
  }

  private func kept(_ path: String, in saved: String, placedIn folder: String) -> ReturnedFiles.Kept {
    ReturnedFiles.Kept(path: "\(folder)/\(path)", saved: "\(saved)/\(path)", reason: "\(folder)/\(path) exists")
  }

  /// The paths that are back. An interrupted put-back moved some of them before, so the paths that sbd listed when it
  /// saved the files count too, unless something of one stays saved. Without a list, only the moves count.
  private func returnedPaths(_ moves: MoveBack, listed: [String]?) -> [String] {
    guard let listed else { return moves.moved }
    func isInside(_ path: String, _ folder: String) -> Bool {
      path == folder || path.utf8.starts(with: (folder + "/").utf8)
    }
    let back = listed.filter { path in !moves.stayed.contains { isInside($0, path) || isInside(path, $0) } }
    let parts = moves.moved.filter { path in !back.contains { isInside(path, $0) || isInside($0, path) } }
    return back + parts
  }

  /// git's folder of the worktree at `cwd`, or throws unless that is a worktree of the session's repository with
  /// `branch` checked out. The files would otherwise land in someone else's work.
  private func gitFolderOfOwnWorktree(_ session: Session, on branch: String) throws -> String {
    let cwd = session.cwd
    guard let repo = session.repo else { throw APIError("sbd doesn't know the repository of \(cwd).") }
    let common = try gitOutput(repo, ["rev-parse", "--path-format=absolute", "--git-common-dir"], at: mac)
    guard try isWorktree(cwd, common: common) else { throw APIError("\(cwd) is not a worktree of \(repo).") }
    // git exits with status 1 and prints nothing when HEAD is detached.
    let head = try runGit(cwd, ["symbolic-ref", "-q", "HEAD"], at: mac).stdout
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard head == "refs/heads/\(branch)" else {
      throw APIError("\(cwd) doesn't have the branch \(branch) checked out, which the files belong to.")
    }
    return try gitOutput(cwd, ["rev-parse", "--absolute-git-dir"], at: mac)
  }

  // MARK: The session's removal

  /// The sentence that names the folders of the session's saved files, or nil when it has none.
  func savedFilesNote(_ id: String) -> String? {
    let folders = savedFolders(id)
    return folders.isEmpty ? nil : "sbd kept the files that it saved from the worktree in \(englishList(folders))."
  }

  /// Handles the saved files of a session whose record is gone. A removal with the worktree deletes them. Any other
  /// keeps them and stores a removal notice that names their folders. It runs on the state queue.
  func forgetSavedFiles(_ session: Session, withWorktree: Bool) {
    let id = session.id
    guard session.host == nil, let status = linkStatus(home.savedWorktree(id)) else { return }
    guard withWorktree else { return tellAboutSavedFiles(id, session.name) }
    // The purge at the next start deletes a trash entry that no removal names.
    _ = trashShares(volumeOf: status)
    let trash = "\(home.trash)/done-\(id)-\(UUID().uuidString)"
    let failure = rename(home.savedWorktree(id), to: trash)
    guard failure == 0 else {
      logLine("can't move \(home.savedWorktree(id)) to the trash: \(UnixSocket.errnoText(failure))")
      return tellAboutSavedFiles(id, session.name, "sbd couldn't delete them: \(UnixSocket.errnoText(failure)).")
    }
    purge(trash)
  }

  /// Stores a removal notice for each removed session whose saved files no notice named yet. sbd can stop between the
  /// delete of a session's record and `forgetSavedFiles`. It deletes nothing, because the record that says what the
  /// user asked for is gone. `load` calls it on the state queue.
  func tellAboutUnnamedSavedFiles() {
    let all = (home.savedWorktree("any") as NSString).deletingLastPathComponent
    for id in (try? FileManager.default.contentsOfDirectory(atPath: all)) ?? [] {
      guard entries[id] == nil, let name = removedNames[id], linkStatus(toldAboutSavedFiles(id)) == nil else {
        continue
      }
      tellAboutSavedFiles(id, name)
    }
  }

  /// An empty file in the session's saved folder, which says that a removal notice named the files. The user dismisses
  /// the notice, so the notice can't say it.
  private func toldAboutSavedFiles(_ id: String) -> String { "\(home.savedWorktree(id))/told" }

  /// `problem` says why a delete of the files failed. The notice then counts as a failed part of the removal.
  private func tellAboutSavedFiles(_ id: String, _ name: String, _ problem: String? = nil) {
    guard let note = savedFilesNote(id) else { return }
    let message = ["Removed \(sessionMention(name: name, id: id)).", note, problem].compactMap { $0 }
      .joined(separator: " ")
    logLine(message)
    logFailure("can't record the removal notice for \(id)") {
      try store.addRemovalNotice(session: id, name: name, message: message, savedFiles: problem == nil)
      try Data().write(to: URL(fileURLWithPath: toldAboutSavedFiles(id)))
    }
  }
}
