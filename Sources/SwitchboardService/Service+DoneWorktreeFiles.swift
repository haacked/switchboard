import Foundation
import SwitchboardCore

/// What a resume needs to know about the removal of a session's worktree. The record says it first. `done` and `undone`
/// replace the record, and the session's last `done-worktree-removed` event says it then.
private struct RemovalFacts {
  var branch: String?
  /// Without it, each folder that sbd made stays private, and so does each one that it joins.
  var folderAccess: [String: FolderAccess]?
  var gitFolderAccess: FolderAccess?
  /// Empty for a removal that sbd broke off, because the event is then from an earlier removal, or missing. It is also
  /// empty once a resume reported the paths.
  var deleted: [String]

  /// `event` is the data of the last removal, and `isReported` says that a resume reported its paths.
  init(record: DoneWorktree?, event: JSON?, isReported: Bool) {
    func convert<T: Decodable>(_ key: String) -> T? {
      event?[key].flatMap { try? JSONCoding.convert($0, to: T.self) }
    }
    branch = record?.branch ?? event?["branch"]?.string
    folderAccess = record?.folderAccess ?? convert("folderAccess")
    gitFolderAccess = record?.gitFolderAccess ?? convert("gitFolderAccess")
    deleted = record?.isFinished != false && !isReported ? event?["deleted"]?.strings ?? [] : []
  }
}

/// The files that no tool makes again, which sbd moves out of a Done session's worktree before it deletes the
/// worktree, and back when a resume recreates it. Each file is at exactly one place at any time, because every move is
/// one rename, and no move replaces anything. What is on the disk decides what is left to move, because an older sbd
/// drops the record.
extension Service {
  /// Whether the session's saved folder holds anything. A folder that sbd can't read counts.
  func hasSavedFiles(_ id: String) -> Bool { !savedFolders(id).isEmpty }

  /// `savedFiles` and `savedGitFiles` of the session, without the ones that are missing or empty.
  private func savedFolders(_ id: String) -> [String] {
    guard linkStatus(home.savedWorktree(id)) != nil else { return [] }
    return [home.savedFiles(id), home.savedGitFiles(id)].filter { folder in
      linkStatus(folder) != nil && (try? FileManager.default.contentsOfDirectory(atPath: folder))?.isEmpty != true
    }
  }

  /// Whether files of the session are saved and no put-back ended since. Claude would start without them.
  func savedFilesWait(_ session: Session) -> Bool { session.savedFilesSettled != true && hasSavedFiles(session.id) }

  /// Whether the worktree that sbd removed is back, or something else is at its path, and no resume finished with it
  /// since. The folder can then be open to more users than before. sbd can stop in the middle of a resume, and the user
  /// can add the worktree. It runs on the state queue.
  func resumeIsUnfinished(_ session: Session) -> Bool {
    guard session.doneWorktree?.state == .removed || session.worktreeResuming == true,
      // Only a resume that could recreate the folder finishes.
      let e = entries[session.id], canRecreateWorktree(e)
    else { return false }
    return linkStatus(session.cwd) != nil
  }

  /// Why sbd removes no worktree whose resume is unfinished. A removal would take the mode that git gave the folder for
  /// the user's own.
  func unfinishedResumeReason(_ session: Session) -> String {
    "sbd keeps \(session.cwd), because the last resume of \(session.mention) didn't finish with it. Finish it with: sb resume \(session.id). Then mark the session Done again."
  }

  /// Throws while the last resume of the session is unfinished.
  func requireFinishedResume(_ session: Session) throws {
    try queue.sync {
      guard let current = entries[session.id]?.session, resumeIsUnfinished(current) else { return }
      throw DoneWorktreeKept(cause: .unfinishedResume, description: unfinishedResumeReason(current))
    }
  }

  /// The refusal to start another session than `id` in a folder on this Mac, or in a folder inside it, while the folder
  /// waits for a resume, or nil. While a stop of sbd broke off that resume, it covers every start. A folder that was
  /// there before a new session also waits for the resume that puts the saved files back, and for the first resume after
  /// the removal. sbd makes a new worktree for a new session without waiting. It runs on the state queue.
  func unfinishedResumeRefusal(folder: String, except id: String? = nil, existing: Bool = false) -> APIError? {
    let owner = entries.values.first { e in
      guard e.session.id != id, e.session.host == nil else { return false }
      let waits =
        e.session.worktreeResuming == true && canRecreateWorktree(e)
        || existing && (savedFilesWait(e.session) || resumeIsUnfinished(e.session))
      // The look at the paths resolves both on the disk, so it comes last.
      return waits && Self.folder(folder, isAtOrInside: e.session.cwd)
    }?.session
    return owner.map {
      APIError(
        "\($0.cwd) is the worktree of \($0.mention), and no resume has finished with it since sbd removed it. Finish it with: sb resume \($0.id). Or remove that session with: sb rm \($0.id)"
      )
    }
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

  /// Throws while a resume must finish with the session's folder before claude or a shell starts there, whether the
  /// resume is the session's own or that of another session in the folder. It runs on the state queue.
  func requireResumedFolder(_ session: Session) throws {
    if let refusal = unfinishedResumeRefusal(session) { throw refusal }
    guard session.host == nil else { return }
    if let refusal = unfinishedResumeRefusal(folder: session.cwd, except: session.id) { throw refusal }
  }

  /// Whether `unfinishedResumeRefusal` refuses the session, which runs on this Mac. `hasFiles` is what `hasSavedFiles`
  /// says. It runs on the state queue.
  func waitsForResume(_ session: Session, hasFiles: Bool) -> Bool {
    hasFiles && session.savedFilesSettled != true || resumeIsUnfinished(session)
  }

  /// Whether a resume has to finish something that the state `removed` doesn't already say. That is the case when
  /// `unfinishedResumeRefusal` refuses the session, except after an ordinary removal. It is also the case when sbd kept
  /// the worktree but its folder is gone, because a resume makes it again. It is false while sbd removes the worktree
  /// and while the folder is set aside, because sbd refuses a resume too then. `hasFiles` is as in `waitsForResume`. It runs on the state queue.
  func waitsToFinishResume(_ session: Session, hasFiles: Bool, isSetAside: Bool) -> Bool {
    let state = session.doneWorktree?.state
    guard session.host == nil, session.doneWorktree?.holdsFolder != true, !isSetAside else { return false }
    if state == .removed || state == .kept, linkStatus(session.cwd) == nil {
      if state == .removed { return false }
      if session.removal == nil, let e = entries[session.id], canRecreateWorktree(e) { return true }
    }
    return waitsForResume(session, hasFiles: hasFiles)
  }

  /// Throws while files of an earlier removal are still saved, because a new move would mix two versions of them.
  func requireNoSavedFiles(_ session: Session) throws {
    guard hasSavedFiles(session.id) else { return }
    let fix =
      queue.sync { entries[session.id].map { savedFilesWait($0.session) } } == true
      ? "Stop the session and put them back with: sb resume \(session.id). Or move them to another place."
      : "Move or delete them."
    throw DoneWorktreeKept(
      cause: .savedFiles,
      description:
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
    let gitFolder = try requireTrashHoldsWorktree(session, session.cwd)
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
  /// resume then continues. `isNew` says that this resume just made the worktree. The caller holds the session. It runs
  /// off the state queue.
  func putBackDoneFiles(_ session: Session, isNew: Bool) throws -> ReturnedFiles? {
    let id = session.id
    let (record, isResuming, hasFiles, removal, last) = try queue.sync {
      (
        entries[id]?.session.doneWorktree?.value, entries[id]?.session.worktreeResuming == true,
        entries[id].map { savedFilesWait($0.session) } == true,
        try lastRemoval(id),
        entries[id]?.facts.worktreeHead?.branch
      )
    }
    var report = ReturnedFiles()
    report.deleted = removal.deleted
    if hasFiles {
      do {
        try moveFilesIntoWorktree(
          session, removedFrom: removal.branch ?? last, listed: record, removal.folderAccess ?? [:],
          removal.gitFolderAccess, &report)
      } catch {
        throw APIError(
          "sbd can't put the files of \(session.mention) back into \(session.cwd), so claude doesn't start. The files that are not back are in \(home.savedWorktree(id)). \(Wait.sentence("\(error)")) To start claude without them, move \(home.savedWorktree(id)) to another place."
        )
      }
    } else {
      // A resume records the branch before it makes the worktree, and the user can have switched it since the removal.
      let branch = isResuming ? last : removal.branch ?? last
      if isNew || !isOtherFolder(session, on: branch, isResuming: isResuming) {
        try narrowWorktree(session, to: removal.folderAccess ?? [:])
      }
    }
    guard hasFiles || record?.state == .removed || isResuming || (isNew && record?.state == .kept) else { return nil }
    try queue.sync {
      try update(id) {
        if !report.kept.isEmpty { $0.savedFilesSettled = true }
        $0.worktreeResuming = nil
        // A folder that is set aside can hold the user's files, and `returned` would let sbd delete it.
        if var record = $0.doneWorktree?.value,
          record.isFinished || (record.state == .kept && doneWorktreeAside(id) == nil)
        {
          // sbd can have kept the folder after `releasing` stored the paths, or an earlier resume reported them.
          if report.deleted.isEmpty { record.deleted = nil }
          record.state = .returned
          record.reason = nil
          record.cause = nil
          $0.doneWorktree = Box(record)
        }
      }
      // It comes after the record, which still names the deleted paths when sbd stops before it stores the event.
      if !report.isEmpty { try recordStored(id, "files-returned", try JSON(encoding: report)) }
    }
    return report.isEmpty ? nil : report
  }

  /// Gives the folder at `cwd`, and each folder in it that `access` lists, no more permissions than `access`. The user
  /// can have moved the saved files away, and the folders above them would stay open.
  private func narrowWorktree(_ session: Session, to access: [String: FolderAccess]) throws {
    guard !access.isEmpty else { return }
    do {
      try OpenFolder(session.cwd).narrowFolders(to: access)
    } catch {
      throw APIError(
        "sbd can't make \(session.cwd) as private as it was before the removal, so claude doesn't start. \(Wait.sentence("\(error)")) Fix that, or move the folder to another place, and then run: sb resume \(session.id)"
      )
    }
  }

  /// What the session's record and its last `done-worktree-removed` event say. It runs on the state queue.
  private func lastRemoval(_ id: String) throws -> RemovalFacts {
    func newest(_ kind: String) throws -> Event? {
      try store.events(session: id, kinds: [kind], limit: 1, newest: true).last
    }
    let event = try newest(Self.doneWorktreeRemovedEvent)
    let report = try newest("files-returned")
    return RemovalFacts(
      record: entries[id]?.session.doneWorktree?.value, event: event?.data,
      isReported: (report?.id ?? 0) > (event?.id ?? 0))
  }

  /// Stores that a resume starts to recreate the worktree, when sbd knows who could open it before a removal. It runs
  /// on the state queue.
  func markWorktreeResuming(_ session: Session) throws {
    guard try lastRemoval(session.id).folderAccess != nil else { return }
    try store.durably { try update(session.id) { $0.worktreeResuming = true } }
  }

  /// Drops the mark that `markWorktreeResuming` stored, after a resume that left nothing at the session's path. The
  /// user can still put the folder back there as it was.
  func unmarkWorktreeResuming(_ id: String) throws {
    guard let session = entries[id]?.session, session.worktreeResuming == true, linkStatus(session.cwd) == nil else {
      return
    }
    try update(id) { $0.worktreeResuming = nil }
  }

  /// Whether the user put something else than the session's worktree at its path, whose mode is then the user's choice:
  /// a symlink, a file, a folder without a `.git` entry, a checkout of another repository, or one that isn't on
  /// `branch`. Once the session's repository is gone, a checkout that git can read is another one, because git can't
  /// read a worktree without its repository. `isResuming` says that sbd was making the worktree, so git's record of it
  /// can be in a repository that the session doesn't name. The answer is false when git can't tell.
  private func isOtherFolder(_ session: Session, on branch: String?, isResuming: Bool) -> Bool {
    let folder = session.cwd
    guard let repo = session.repo else { return false }
    guard folderExists(folder), linkStatus("\(folder)/.git") != nil else { return true }
    let common = { [self] in
      try gitOutput($0, ["rev-parse", "--path-format=absolute", "--git-common-dir"], at: mac)
    }
    guard let its = try? common(folder) else { return false }
    if let own = try? common(repo) {
      if (try? mac.samePath(own, its)) == false { return true }
    } else if !isResuming, linkStatus("\(repo)/.git") == nil {
      return true
    }
    guard let branch, let head = try? headRef(folder) else { return false }
    return head != "refs/heads/\(branch)"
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
    let overlap = { (a: String, b: String) in isPath(a, atOrBelow: b) || isPath(b, atOrBelow: a) }
    let back = listed.filter { path in !moves.stayed.contains { overlap($0, path) } }
    let parts = moves.moved.filter { path in !back.contains { overlap($0, path) } }
    return back + parts
  }

  /// git's folder of the worktree at `cwd`, or throws unless that is a worktree of the session's repository with
  /// `branch` checked out. The files would otherwise land in someone else's work.
  private func gitFolderOfOwnWorktree(_ session: Session, on branch: String) throws -> String {
    let cwd = session.cwd
    guard let repo = session.repo else { throw APIError("sbd doesn't know the repository of \(cwd).") }
    let common = try gitOutput(repo, ["rev-parse", "--path-format=absolute", "--git-common-dir"], at: mac)
    guard try isWorktree(cwd, common: common) else { throw APIError("\(cwd) is not a worktree of \(repo).") }
    guard try headRef(cwd) == "refs/heads/\(branch)" else {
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
    let failure = trashDoneFolder(home.savedWorktree(id), of: id)
    guard failure == 0 else {
      logLine("can't move \(home.savedWorktree(id)) to the trash: \(UnixSocket.errnoText(failure))")
      return tellAboutSavedFiles(id, session.name, "sbd couldn't delete them: \(UnixSocket.errnoText(failure)).")
    }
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
