import Foundation
import SwitchboardCore
import Testing

/// What sbd does with the user's ignored files when it removes the worktree of a session that is marked Done. It moves
/// them to a private folder in its home, and a resume moves them back. Each file is at exactly one place at any time.
@Suite(.blocking(timeLimit: .seconds(180))) struct DoneWorktreeFilesTests {
  /// Counts of finished moves at which a test stops sbd: after the first move, in the middle, and before the last.
  static let stops = [1, 4, UserFiles.moves - 1]

  private static let branch = "haacked/feature"

  private struct Bench {
    let sbd: Instance
    let repo: String
    let s: SessionSummary
    let tip: String
    let files: UserFiles
  }

  /// A session whose worktree holds `UserFiles`, in an sbd that removes worktrees at once.
  private func removable(config: [String: JSON] = [:]) throws -> Bench {
    let sbd = try Instance.removingDoneWorktrees(config: config)
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let files = try sbd.addUserFiles(repo, s)
    return Bench(sbd: sbd, repo: repo, s: s, tip: try sbd.tip(s), files: files)
  }

  /// `removable` after the removal, with every file saved.
  private func removed() throws -> Bench {
    let b = try removable()
    try b.sbd.sb("done", b.s.id)
    try b.sbd.expectDoneRemoved(b.repo, b.s, at: b.tip)
    b.sbd.expectFilesSaved(b.files, b.s)
    return b
  }

  /// Resumes the session, waits for claude's reply, and returns what `sb resume` printed.
  private func resume(_ b: Bench) throws -> String { try resume(b.sbd, b.s) }

  private func resume(_ sbd: Instance, _ s: SessionSummary) throws -> String {
    let printed = try sbd.sb("resume", s.id, "--message", "go on")
    try sbd.waitFor(s.id, "the reply after the resume", timeout: 30) { $0.lastReply?.hasSuffix("go on") == true }
    return printed
  }

  /// Makes each later checkout in the repository run `script` in the new worktree.
  private func afterCheckout(_ b: Bench, _ script: String) throws {
    try writeScript("\(b.repo)/.git/hooks/post-checkout", script)
  }

  /// Adds a commit to the session's branch from another worktree while the session's own is gone. It returns the
  /// branch's new tip.
  private func commitElsewhere(_ b: Bench, _ change: (String) throws -> Void) throws -> String {
    let side = "\(b.sbd.home.path)/side"
    try b.sbd.git(b.repo, "worktree", "add", "-q", side, Self.branch)
    try change(side)
    try Repos.git(side, Repos.identity + ["commit", "-q", "-m", "from elsewhere"])
    let tip = try b.sbd.git(side, "rev-parse", "HEAD")
    try b.sbd.git(b.repo, "worktree", "remove", "--force", side)
    return tip
  }

  private func setMode(_ mode: Int, _ path: String) throws {
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
  }

  // MARK: The round trip

  @Test func everyFileComesBackAsItWas() throws {
    let b = try removed()

    try b.sbd.expectResumeWorks(b.s, at: b.tip)

    b.sbd.expectFilesInPlace(b.files, b.s)
    #expect(try b.sbd.doneWorktreeState(b.s.id) == "returned")
  }

  @Test func theResumeListsWhatCameBackAndWhatWasDeleted() throws {
    let b = try removable()
    try write("x", to: "\(b.s.cwd)/node_modules/dep/index.js")
    try b.sbd.sb("done", b.s.id)
    try b.sbd.expectDoneRemoved(b.repo, b.s, at: b.tip)
    #expect(!b.sbd.leftInSavedFolder(b.s.id).contains { $0.contains("node_modules") })

    let printed = try resume(b)

    let lines = printed.split(separator: "\n")
    let back = try #require(lines.first { $0.hasPrefix("sbd put back ") }, Comment(rawValue: printed))
    #expect(back.contains("two words\\u{a}and a line.local"))
    #expect(lines.contains { $0.hasPrefix("sbd deleted ") && $0.contains("node_modules") }, Comment(rawValue: printed))
    #expect(lines.filter { $0.contains("node_modules") }.count == 1, Comment(rawValue: printed))
    #expect(try b.sbd.sb("get", b.s.id).contains("node_modules"))
    let event = try #require(try b.sbd.events(b.s.id, kind: "files-returned").last).data.text
    for path in [".env", ".notes", "config/app.local", UserFiles.toolFile, "node_modules"] {
      #expect(printed.contains(path), Comment(rawValue: printed))
      #expect(event.contains(path), Comment(rawValue: event))
    }
    #expect(!itemExists(at: "\(b.s.cwd)/node_modules"))
  }

  /// What happens between the removal that deleted `node_modules` and the last resume.
  enum BeforeResume: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case nothing, undone
    case aResume = "a resume"
    case aResumeAndUndone = "a resume and undone"
    case aWorktreeAddedByHand = "a worktree added by hand"
    case aResumeAndAnotherRemoval = "a resume and another removal"

    var testDescription: String { rawValue }
    var isFirstReport: Bool { [.nothing, .undone, .aResumeAndAnotherRemoval].contains(self) }
  }

  @Test(arguments: BeforeResume.allCases)
  func onlyTheFirstResumeAfterARemovalListsWhatWasDeleted(_ before: BeforeResume) throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    try sbd.ignore("node_modules", in: repo)
    func remove() throws {
      try write("x", to: "\(s.cwd)/node_modules/dep/index.js")
      try sbd.sb("done", s.id)
      try sbd.expectDoneRemoved(repo, s, at: tip)
    }
    try remove()
    switch before {
    case .nothing: break
    case .undone: try sbd.sb("undone", s.id)
    case .aResume, .aResumeAndUndone, .aResumeAndAnotherRemoval:
      #expect(try resume(sbd, s).contains("node_modules"))
    case .aWorktreeAddedByHand:
      try sbd.sb("undone", s.id)
      try sbd.git(repo, "worktree", "add", "-q", s.cwd, Self.branch)
      #expect(try resume(sbd, s).contains("node_modules"))
    }
    if before == .aResumeAndAnotherRemoval {
      try sbd.waitFor(s.id, "the turn to end") { $0.state == .done }
      try remove()
    }
    if before == .aResumeAndUndone {
      sbd.hold(DoneGate.check)
      try sbd.sb("done", s.id)
      try sbd.sb("undone", s.id)
      try sbd.release(DoneGate.check)
      #expect(try sbd.doneWorktreeState(s.id) == nil)
    }
    if !before.isFirstReport {
      try sbd.closePanes(s.id)
      try sbd.git(repo, "worktree", "remove", "--force", s.cwd)
    }
    let reports = try sbd.events(s.id, kind: "files-returned").count

    let printed = try resume(sbd, s)

    #expect(try sbd.tip(s) == tip)
    #expect(printed.contains("node_modules") == before.isFirstReport, Comment(rawValue: printed))
    #expect(try sbd.sb("get", s.id).contains("node_modules") == before.isFirstReport)
    #expect(try sbd.events(s.id, kind: "files-returned").count == reports + (before.isFirstReport ? 1 : 0))
  }

  /// `.env` holds secrets, and `config` is a folder that sbd makes for `config/app.local`.
  @Test func onlyTheUserCanOpenTheSavedFolders() throws {
    let b = try removed()

    let saved = b.sbd.savedFolder(b.s.id)
    for folder in [
      (saved as NSString).deletingLastPathComponent, saved, b.sbd.savedFiles(b.s.id), b.sbd.savedGitFiles(b.s.id),
      "\(b.sbd.savedFiles(b.s.id))/config", "\(b.sbd.savedFiles(b.s.id))/.claude",
    ] {
      #expect(FileCopy(at: folder)?.mode == 0o700, Comment(rawValue: folder))
    }
  }

  /// `cleanupDeletes` names files that `sb cleanup` deletes. `BuildOutput` counts `.notes` as build output. Neither
  /// shows that a tool makes the file again.
  @Test(arguments: [".env", ".notes/plan.md", "scratch.bin"])
  func aFileThatCleanupDeletesIsSaved(_ path: String) throws {
    let sbd = try Instance.removingDoneWorktrees(config: ["cleanupDeletes": [".notes", ".env", "scratch.bin"]])
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    try sbd.ignore(".env", ".notes", "scratch.bin", in: repo)
    try write("mine", to: "\(s.cwd)/\(path)")
    let copy = try #require(FileCopy(at: "\(s.cwd)/\(path)"))

    try sbd.sb("done", s.id)

    try sbd.expectDoneRemoved(repo, s, at: tip)
    #expect(FileCopy(at: "\(sbd.savedFiles(s.id))/\(path)") == copy)
    try sbd.expectResumeWorks(s, at: tip)
    #expect(FileCopy(at: "\(s.cwd)/\(path)") == copy)
  }

  /// git lists the whole folder as one path, so a glob for a part of it saves the folder.
  @Test(arguments: ["node_modules", "node_modules/patched"])
  func aRebuildableFolderThatAKeepGlobNamesIsSaved(_ glob: String) throws {
    let sbd = try Instance.removingDoneWorktrees(config: ["reclaim": ["keep": [.string(glob)]]])
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    try sbd.ignore("node_modules", in: repo)
    let path = "node_modules/patched/index.js"
    try write("mine", to: "\(s.cwd)/\(path)")
    let copy = try #require(FileCopy(at: "\(s.cwd)/\(path)"))

    try sbd.sb("done", s.id)

    try sbd.expectDoneRemoved(repo, s, at: tip)
    #expect(FileCopy(at: "\(sbd.savedFiles(s.id))/\(path)") == copy)
    try sbd.expectResumeWorks(s, at: tip)
    #expect(FileCopy(at: "\(s.cwd)/\(path)") == copy)
  }

  /// Another worktree takes the name of the old folder in `.git/worktrees`, so git gives the new one another name.
  @Test(arguments: ["hogli-preflight-fetched", "lint-staged_unstaged.patch"])
  func aToolsFileInTheGitFolderComesBackToTheNewGitFolder(_ name: String) throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    let old = try sbd.gitFolder(s)
    try write("mine", to: "\(old)/\(name)")
    let copy = try #require(FileCopy(at: "\(old)/\(name)"))
    try sbd.sb("done", s.id)
    try sbd.expectDoneRemoved(repo, s, at: tip)
    #expect(FileCopy(at: "\(sbd.savedGitFiles(s.id))/\(name)") == copy)
    let other = "\(sbd.home.path)/elsewhere/\((s.cwd as NSString).lastPathComponent)"
    try sbd.git(repo, "worktree", "add", "-q", "-b", "haacked/other", other, "main")
    try #require(try sbd.git(other, "rev-parse", "--absolute-git-dir") == old)

    try sbd.expectResumeWorks(s, at: tip)

    let new = try sbd.gitFolder(s)
    #expect(new != old)
    #expect(FileCopy(at: "\(new)/\(name)") == copy)
    #expect(!itemExists(at: "\(old)/\(name)"))
    #expect(sbd.leftInSavedFolder(s.id).isEmpty)
  }

  /// An empty saved folder that a resume left behind must not count as files from an earlier removal.
  @Test func doneAfterAResumeSavesTheFilesAgain() throws {
    let b = try removed()
    try b.sbd.expectResumeWorks(b.s, at: b.tip)
    try b.sbd.waitFor(b.s.id, "the turn to end") { $0.state == .done }

    try b.sbd.sb("done", b.s.id)

    try b.sbd.expectDoneRemoved(b.repo, b.s, at: b.tip)
    b.sbd.expectFilesSaved(b.files, b.s)
    _ = try resume(b)
    b.sbd.expectFilesInPlace(b.files, b.s)
  }

  /// An sbd without this feature drops the record when it saves the session.
  @Test func filesComeBackWithoutARecord() throws {
    let b = try removed()
    try b.sbd.editStoredSession(b.s.id) { $0.doneWorktree = nil }

    try b.sbd.expectResumeWorks(b.s, at: b.tip)

    b.sbd.expectFilesInPlace(b.files, b.s)
  }

  // MARK: The modes of the folders

  private func mode(_ path: String) -> Int? { FileCopy(at: path)?.mode }

  /// A file that others may read is private while a folder above it is. The new worktree has `config` and the root with
  /// the mode of a new folder, and the hook makes `.notes`.
  @Test func eachFolderGetsItsModeBackBeforeAFileGoesIn() throws {
    let b = try removable()
    let modes = ["": 0o700, "/config": 0o710, "/.claude": 0o750, "/.notes": 0o700]
    for (folder, mode) in modes { try setMode(mode, b.s.cwd + folder) }
    try setMode(0o700, b.files.gitFolder)
    try b.sbd.sb("done", b.s.id)
    try b.sbd.expectDoneRemoved(b.repo, b.s, at: b.tip)
    try afterCheckout(b, "mkdir .notes")

    let held = try resumeHeld(b, after: 1)

    #expect(mode(b.s.cwd) == 0o700, "a file is in the folder that others can open")
    try b.sbd.release(DoneGate.putBack(1))
    let r = try held.finish(within: 60)
    #expect(r.status == 0, Comment(rawValue: r.stderr))
    for (folder, expected) in modes { #expect(mode(b.s.cwd + folder) == expected, Comment(rawValue: folder)) }
    #expect(mode(try b.sbd.gitFolder(b.s)) == 0o700)
  }

  /// The `done-worktree-removed` event has the modes when an sbd without this feature dropped the record.
  @Test func aFolderThatTheBranchNoLongerHasGetsItsModeBackWithoutARecord() throws {
    let b = try removable()
    try setMode(0o750, "\(b.s.cwd)/config")
    try b.sbd.sb("done", b.s.id)
    try b.sbd.expectDoneRemoved(b.repo, b.s, at: b.tip)
    _ = try commitElsewhere(b) { try b.sbd.git($0, "rm", "-q", "config/tracked.txt") }
    try b.sbd.editStoredSession(b.s.id) { $0.doneWorktree = nil }

    _ = try resume(b)

    #expect(mode("\(b.s.cwd)/config") == 0o750)
    #expect(mode(b.s.cwd) == 0o755)
  }

  /// A delete that a late to-do stopped records its own removal of the worktree. It must not hide the access and the
  /// deleted paths of the first removal.
  @Test func aDeleteThatStoppedPartwayHidesNothingFromTheResume() throws {
    let b = try removable()
    try setMode(0o700, b.s.cwd)
    try write("x", to: "\(b.s.cwd)/node_modules/dep/index.js")
    try b.sbd.sb("done", b.s.id)
    try b.sbd.expectDoneRemoved(b.repo, b.s, at: b.tip)
    b.sbd.hold("hold-removal-forget")
    let delete = try BackgroundSb(b.sbd, ["rm", b.s.id, "--worktree"])
    try b.sbd.waitFor("the delete to record the removal", timeout: 60) {
      try !b.sbd.events(b.s.id, kind: "worktree-removed").isEmpty
    }
    _ = try b.sbd.addTodo(b.s.id, "close the incident")
    try b.sbd.release("hold-removal-forget")
    #expect(try delete.finish(within: 60).status != 0)
    try b.sbd.editStoredSession(b.s.id) { $0.doneWorktree = nil }

    let printed = try resume(b)

    #expect(printed.contains("node_modules"), Comment(rawValue: printed))
    #expect(mode(b.s.cwd) == 0o700)
    b.sbd.expectFilesInPlace(b.files, b.s)
  }

  /// The refusal of a put-back tells the user to move the saved files. The folder above them must stay private then.
  @Test(arguments: ["every file", "the files of the folder"])
  func aFolderGetsItsModeBackWhenTheUserMovedItsFilesAway(_ moved: String) throws {
    let b = try removable()
    try setMode(0o750, "\(b.s.cwd)/config")
    try b.sbd.sb("done", b.s.id)
    try b.sbd.expectDoneRemoved(b.repo, b.s, at: b.tip)
    let saved = b.sbd.savedFolder(b.s.id)
    try FileManager.default.moveItem(
      atPath: moved == "every file" ? saved : "\(saved)/files/config", toPath: "\(b.sbd.home.path)/my-files")

    _ = try resume(b)

    #expect(mode("\(b.s.cwd)/config") == 0o750)
    #expect(mode(b.s.cwd) == 0o755)
  }

  @Test func aFolderThatIsNowNarrowerStaysSo() throws {
    let b = try removed()
    try afterCheckout(b, "chmod 700 config")

    _ = try resume(b)

    #expect(mode("\(b.s.cwd)/config") == 0o700)
    #expect(mode(b.s.cwd) == 0o755)
  }

  /// The root comes back private too when sbd saved no file from the worktree's folder.
  @Test(arguments: ["no file", "a tool's file", "no record"])
  func theRootGetsItsModeBackWithoutASavedIgnoredFile(_ kind: String) throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    if kind == "a tool's file" { try write("mine", to: "\(sbd.gitFolder(s))/\(UserFiles.toolFile)") }
    try setMode(0o700, s.cwd)
    try sbd.sb("done", s.id)
    try sbd.expectDoneRemoved(repo, s, at: tip)
    if kind == "no record" { try sbd.editStoredSession(s.id) { $0.doneWorktree = nil } }

    try sbd.expectResumeWorks(s, at: tip)

    #expect(mode(s.cwd) == 0o700)
  }

  // MARK: A resume that didn't finish

  /// `removed` for a session with a private root and without a file that sbd saves.
  private func removedPrivate() throws -> Bench {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    try setMode(0o700, s.cwd)
    try sbd.sb("done", s.id)
    try sbd.expectDoneRemoved(repo, s, at: tip)
    let none = UserFiles(copies: [:], tool: try #require(FileCopy(at: repo)), gitFolder: "", outside: "")
    return Bench(sbd: sbd, repo: repo, s: s, tip: tip, files: none)
  }

  /// Kills sbd while git recreates the worktree for a resume, and starts it again once git ended.
  private func stopDuringTheCheckout(_ b: Bench) throws {
    let home = b.sbd.home.path
    let (begun, go, ended) = ("\(home)/hook-begun", "\(home)/hook-go", "\(home)/hook-ended")
    try afterCheckout(
      b,
      "touch '\(begun)'; i=0; while [ ! -e '\(go)' ] && [ $i -lt 1200 ]; do sleep 0.05; i=$((i+1)); done; touch '\(ended)'"
    )
    let resume = try BackgroundSb(b.sbd, ["resume", b.s.id, "--message", "go on"])
    try b.sbd.waitFor("git's hook", timeout: 60) { itemExists(at: begun) }
    b.sbd.killSbd()
    try write("", to: go)
    _ = try resume.finish()
    try b.sbd.waitFor("the hook to end") { itemExists(at: ended) }
    try b.sbd.startSbd()
    try #require(mode(b.s.cwd) == 0o755)
  }

  /// Expects that only a resume starts claude, and that the root is private then.
  private func expectOnlyAResumeStarts(_ b: Bench) throws {
    for command in [["open", b.s.id], ["send", b.s.id, "hello"]] {
      let mark = try b.sbd.lastEventId(b.s.id)
      let r = try b.sbd.run(command)
      #expect(r.status != 0, Comment(rawValue: command[0]))
      #expect(r.stderr.contains("sb resume \(b.s.id)"), Comment(rawValue: r.stderr))
      #expect(try b.sbd.launchEvents(b.s.id, after: mark).isEmpty)
    }
    try b.sbd.expectResumeWorks(b.s, at: b.tip)
    #expect(mode(b.s.cwd) == 0o700)
    #expect(try b.sbd.doneWorktreeState(b.s.id) == "returned")
  }

  @Test func aStopWhileGitRecreatesTheWorktreeLeavesNoOpenRoot() throws {
    let b = try removedPrivate()
    try stopDuringTheCheckout(b)

    try expectOnlyAResumeStarts(b)
  }

  /// The folder can switch branches later. A delete then uses the branch that the removal recorded, unless a newer
  /// `branch` event says that the folder came back.
  @Test func aResumeThatFinishesABrokenOffOneCancelsTheRecordedBranch() throws {
    let b = try removedPrivate()
    try stopDuringTheCheckout(b)

    _ = try resume(b)

    let last = try b.sbd.events(b.s.id).last { ["branch", "done-worktree-removed"].contains($0.kind) }
    #expect(last?.kind == "branch")
    #expect(last?.data["branch"]?.string == Self.branch)
  }

  /// A shell in the folder could add files before the resume limits who may open the folder. `sb open` of a paused
  /// session passes the checks that a start of claude makes.
  @Test(arguments: ["stopped", "paused"])
  func noShellStartsBeforeTheResumeFinishes(_ kind: String) throws {
    let b = try removedPrivate()
    try stopDuringTheCheckout(b)
    if kind == "paused" { try b.sbd.sb("pause", b.s.id) }
    let shell = "\(b.s.id)-shell"

    for command in [["shell", b.s.id, "--open"], ["open", b.s.id, "--terminals"]] {
      let r = try b.sbd.run(command)
      #expect(r.status != 0, Comment(rawValue: "\(command)"))
      #expect(r.stderr.contains("sb resume \(b.s.id)"), Comment(rawValue: r.stderr))
      #expect(try !b.sbd.hasTmuxSession(shell), Comment(rawValue: "\(command)"))
    }
    let refused = #expect(throws: (any Error).self) { try b.sbd.client.terminals(b.s.id) }
    #expect(refused.map { "\($0)" }?.contains("sb resume \(b.s.id)") == true)
    #expect(try !b.sbd.hasTmuxSession(shell))

    try b.sbd.sb("shell", b.s.id, "--close")
    try b.sbd.sb("resume", b.s.id, "--message", "go on")
    #expect(mode(b.s.cwd) == 0o700)
    try b.sbd.sb("shell", b.s.id, "--open")
    #expect(try b.sbd.hasTmuxSession(shell))
  }

  @Test func aSessionWhoseClaudeRunsOpensItsShellWhileTheResumeIsUnfinished() throws {
    let b = try removable()
    try b.sbd.editStoredSession(b.s.id) { $0.worktreeResuming = true }
    let claude = try b.sbd.waitForClaudePid(b.s.id)
    let shell = "\(b.s.id)-shell"

    try b.sbd.sb("shell", b.s.id, "--close")
    #expect(try !b.sbd.hasTmuxSession(shell))
    try b.sbd.sb("open", b.s.id, "--terminals")
    try b.sbd.sb("shell", b.s.id, "--open")

    #expect(try b.sbd.hasTmuxSession(shell))
    #expect(try b.sbd.get(b.s.id).claudePid == claude)
  }

  /// The record says `returned` after the first resume, and the user deletes the folder later.
  @Test func aStopWhileGitRecreatesAReturnedWorktreeLeavesNoOpenRoot() throws {
    let b = try removedPrivate()
    try b.sbd.expectResumeWorks(b.s, at: b.tip)
    try #require(try b.sbd.doneWorktreeState(b.s.id) == "returned")
    try b.sbd.closePanes(b.s.id)
    try FileManager.default.removeItem(atPath: b.s.cwd)
    try stopDuringTheCheckout(b)

    try expectOnlyAResumeStarts(b)
  }

  /// `returned` for a session with a private root, whose claude is stopped and whose folder is gone.
  private func returnedPrivateWithoutFolder() throws -> Bench {
    let b = try removedPrivate()
    try b.sbd.expectResumeWorks(b.s, at: b.tip)
    try b.sbd.closePanes(b.s.id)
    try FileManager.default.removeItem(atPath: b.s.cwd)
    return b
  }

  /// `done` drops the record of a worktree whose folder is gone, and only the `done-worktree-removed` event has the mode.
  @Test(arguments: ["no record", "kept"])
  func aStopWhileGitRecreatesAWorktreeWithANewerRecordLeavesNoOpenRoot(_ record: String) throws {
    let b = try returnedPrivateWithoutFolder()
    try b.sbd.sb("done", b.s.id)
    try #require(try b.sbd.doneWorktreeState(b.s.id) == nil)
    if record == "kept" {
      try b.sbd.editStoredSession(b.s.id) {
        var kept = DoneWorktree(marked: 1, notBefore: 1)
        kept.state = .kept
        kept.reason = "a reason"
        $0.doneWorktree = Box(kept)
      }
    }
    try stopDuringTheCheckout(b)

    for command in ["open", "resume"] {
      let mark = try b.sbd.lastEventId(b.s.id)
      let r = try b.sbd.run(command, b.s.id)
      #expect((r.status == 0) == (command == "resume"), Comment(rawValue: r.stderr))
      if command == "open" {
        #expect(r.stderr.contains("sb resume \(b.s.id)"), Comment(rawValue: r.stderr))
        #expect(try b.sbd.launchEvents(b.s.id, after: mark).isEmpty)
      }
    }
    #expect(mode(b.s.cwd) == 0o700)
    #expect(try b.sbd.doneWorktreeState(b.s.id) == (record == "kept" ? "returned" : nil))
  }

  /// The record of the removal names the old branch. The folder is the session's own worktree in both cases.
  @Test(arguments: ["a stop during the resume", "no stop"])
  func aWorktreeOnABranchFromAfterTheRemovalGetsTheModeOfTheRoot(_ kind: String) throws {
    let b = try removedPrivate()
    try b.sbd.expectResumeWorks(b.s, at: b.tip)
    try b.sbd.closePanes(b.s.id)
    try b.sbd.git(b.s.cwd, "switch", "-q", "-c", "haacked/later")
    try FileManager.default.removeItem(atPath: b.s.cwd)
    if kind != "no stop" { try stopDuringTheCheckout(b) }

    try b.sbd.sb("resume", b.s.id)

    #expect(try b.sbd.git(b.s.cwd, "branch", "--show-current") == "haacked/later")
    #expect(mode(b.s.cwd) == 0o700)
  }

  /// `done` can't remove the worktree then, and its record says why. After the resume it can.
  @Test(arguments: ["no record", "returned", "removed"])
  func doneSaysThatTheResumeIsUnfinished(_ record: String) throws {
    let b = record == "removed" ? try removedPrivate() : try returnedPrivateWithoutFolder()
    if record == "no record" { try b.sbd.sb("done", b.s.id) }
    try stopDuringTheCheckout(b)

    let r = try b.sbd.run("done", b.s.id, "--json")

    let reason = try JSONCoding.decoder.decode(JSON.self, from: Data(r.stdout.utf8))["doneWorktree"]?["reason"]?.string
    #expect(reason?.contains("sb resume \(b.s.id)") == true, Comment(rawValue: r.stdout))
    #expect(try b.sbd.doneWorktree(b.s.id)?["cause"] == "unfinishedResume")
    #expect(itemExists(at: b.s.cwd))
    // An earlier resume can have sent the message of `expectResumeWorks`, and its old reply would end the wait early.
    try b.sbd.sb("resume", b.s.id, "--message", "finish it")
    #expect(try b.sbd.doneWorktree(b.s.id)?["reason"]?.string == nil)
    try b.sbd.waitFor(b.s.id, "the turn to end", timeout: 30) {
      $0.state == .done && $0.lastReply?.hasSuffix("finish it") == true
    }
    try b.sbd.sb("done", b.s.id)
    try b.sbd.expectDoneRemoved(b.repo, b.s, at: b.tip)
    try b.sbd.expectResumeWorks(b.s, at: b.tip)
    #expect(mode(b.s.cwd) == 0o700)
  }

  /// A removal that waits when the folder goes away must not store the mode of the folder that git made.
  @Test func aRemovalThatWaitedKeepsAWorktreeWhoseResumeIsUnfinished() throws {
    let b = try returnedPrivateWithoutFolder()
    try stopDuringTheCheckout(b)
    try b.sbd.editStoredSession(b.s.id) {
      $0.done = true
      $0.doneWorktree = Box(DoneWorktree(marked: nowMs(), notBefore: 1))
    }

    let kept = try b.sbd.waitForDoneWorktree(b.s.id, "kept")

    #expect(kept["reason"]?.string?.contains("sb resume \(b.s.id)") == true, Comment(rawValue: kept.text))
    #expect(kept["cause"] == "unfinishedResume", Comment(rawValue: kept.text))
    try b.sbd.expectResumeWorks(b.s, at: b.tip)
    #expect(mode(b.s.cwd) == 0o700)
  }

  @Test(arguments: ["claude runs", "another worktree has the branch"])
  func aRefusedResumeLeavesTheSessionReadyForDone(_ kind: String) throws {
    let b = try removedPrivate()
    try b.sbd.expectResumeWorks(b.s, at: b.tip)
    try b.sbd.waitFor(b.s.id, "the turn to end") { $0.state == .done }
    let (away, side) = ("\(b.sbd.home.path)/away", "\(b.sbd.home.path)/side")
    if kind != "claude runs" { try b.sbd.closePanes(b.s.id) }
    try FileManager.default.moveItem(atPath: b.s.cwd, toPath: away)
    if kind != "claude runs" { try b.sbd.git(b.repo, "worktree", "add", "-q", "-f", side, Self.branch) }
    let r = try b.sbd.run("resume", b.s.id)
    try #require(r.status != 0)
    if kind != "claude runs" { try b.sbd.git(b.repo, "worktree", "remove", "--force", side) }
    try FileManager.default.moveItem(atPath: away, toPath: b.s.cwd)

    try b.sbd.sb("done", b.s.id)

    try b.sbd.expectDoneRemoved(b.repo, b.s, at: b.tip)
  }

  /// Another session would start claude while the root is open, or without the saved files.
  @Test(arguments: ["a stop during the resume", "a worktree that the user added", "saved files"])
  func aNewSessionInAFolderWaitsForItsResume(_ kind: String) throws {
    let b = try kind == "saved files" ? removed() : removedPrivate()
    if kind == "a stop during the resume" {
      try stopDuringTheCheckout(b)
    } else {
      try b.sbd.git(b.repo, "worktree", "add", "-q", b.s.cwd, Self.branch)
    }
    for args in [["new", b.s.cwd], ["new", b.repo, "--branch", Self.branch]] {
      let r = try b.sbd.run(args)
      #expect(r.status != 0)
      #expect(r.stderr.contains("sb resume \(b.s.id)"), Comment(rawValue: r.stderr))
    }
    #expect(try b.sbd.listedIds() == [b.s.id])
    #expect(itemExists(at: b.s.cwd))

    try b.sbd.sb("rm", b.s.id)

    try b.sbd.sb("new", b.s.cwd)
  }

  /// A script run starts in the folder without a start of claude.
  @Test func aScriptRunWaitsForTheResumeOfAWorktreeThatTheUserAdded() throws {
    let b = try removed()
    let ran = "\(b.sbd.home.path)/script-ran"
    try b.sbd.sb("undone", b.s.id)
    try b.sbd.git(b.repo, "worktree", "add", "-q", b.s.cwd, Self.branch)
    try b.sbd.sb("schedule", b.s.id, "--every", "1h", "--script", "cat .env > '\(ran)'")

    try b.sbd.advanceClock(2 * 3_600_000)
    try b.sbd.tickThrice()

    #expect(!itemExists(at: ran))
    _ = try resume(b)
    try b.sbd.waitFor("the script's run", timeout: 30) {
      (try? String(contentsOfFile: ran, encoding: .utf8)) == "mine: .env"
    }
  }

  /// Both sessions had the folder before it went away.
  @Test func anOldSessionInTheFolderWaitsForTheResumeOfTheOther() throws {
    let b = try removedPrivate()
    try b.sbd.expectResumeWorks(b.s, at: b.tip)
    let other = try b.sbd.worktreeSession(b.repo, branch: Self.branch)
    try #require(other.cwd == b.s.cwd)
    try b.sbd.closePanes(other.id)
    try b.sbd.closePanes(b.s.id)
    try FileManager.default.removeItem(atPath: b.s.cwd)
    try stopDuringTheCheckout(b)

    let early = try b.sbd.run("open", other.id)

    #expect(early.status != 0)
    #expect(early.stderr.contains("sb resume \(b.s.id)"), Comment(rawValue: early.stderr))
    try b.sbd.sb("resume", b.s.id)
    #expect(mode(b.s.cwd) == 0o700)
    try b.sbd.sb("open", other.id)
  }

  /// A new removal would take the mode that git gave the folder for the user's own.
  @Test func doneBeforeTheResumeFinishedKeepsTheModeOfTheRoot() throws {
    let b = try removedPrivate()
    try stopDuringTheCheckout(b)
    try b.sbd.sb("undone", b.s.id)

    try b.sbd.sb("done", b.s.id)

    #expect(try b.sbd.doneWorktreeState(b.s.id) == "removed")
    #expect(itemExists(at: b.s.cwd))
    try expectOnlyAResumeStarts(b)
  }

  @Test func aWorktreeThatTheUserAddedGetsTheModeOfTheRoot() throws {
    let b = try removedPrivate()
    try b.sbd.git(b.repo, "worktree", "add", "-q", b.s.cwd, Self.branch)

    try expectOnlyAResumeStarts(b)
  }

  /// The user put the folder there, so its mode is the user's own choice. sbd looks at it only in a resume, so an open
  /// waits for one.
  @Test(arguments: [
    "another repository", "a plain folder", "a symlink", "another branch", "no branch",
    "a clone without the repository",
  ])
  func aFolderThatIsNotTheSessionsWorktreeKeepsItsMode(_ kind: String) throws {
    let b = try removedPrivate()
    var folder = b.s.cwd
    switch kind {
    case "another repository":
      try b.sbd.git(b.sbd.home.path, "clone", "-q", "\(b.sbd.home.path)/origin.git", folder)
    case "a symlink":
      folder = "\(b.sbd.home.path)/elsewhere"
      try b.sbd.git(b.repo, "worktree", "add", "-q", folder, Self.branch)
      try FileManager.default.createSymbolicLink(atPath: b.s.cwd, withDestinationPath: folder)
    case "another branch": try b.sbd.git(b.repo, "worktree", "add", "-q", "-b", "haacked/elsewhere", folder, "main")
    case "no branch": try b.sbd.git(b.repo, "worktree", "add", "-q", "--detach", folder, Self.branch)
    case "a clone without the repository":
      // It has the session's branch, so only the missing repository shows that it is another one.
      try b.sbd.git(b.sbd.home.path, "clone", "-q", "-b", Self.branch, "\(b.sbd.home.path)/origin.git", folder)
      try FileManager.default.removeItem(atPath: b.repo)
    default: try write("theirs", to: "\(folder)/theirs.txt")
    }
    let early = try b.sbd.run("open", b.s.id)
    #expect(early.status != 0)
    #expect(early.stderr.contains("sb resume \(b.s.id)"), Comment(rawValue: early.stderr))

    _ = try resume(b)

    #expect(mode(folder) == 0o755)
  }

  /// git can't tell whose worktree the folder is then.
  @Test func aWorktreeWhoseRepositoryMovedGetsTheModeOfTheRoot() throws {
    let b = try removedPrivate()
    try b.sbd.git(b.repo, "worktree", "add", "-q", b.s.cwd, Self.branch)
    try FileManager.default.moveItem(atPath: b.repo, toPath: "\(b.repo)-moved")

    _ = try resume(b)

    #expect(mode(b.s.cwd) == 0o700)
  }

  /// No file could land in the other session's work.
  @Test func aFolderWhereAnotherSessionRunsStopsNoResumeWithoutSavedFiles() throws {
    let b = try removedPrivate()
    let other = try b.sbd.worktreeSession(b.repo, branch: Self.branch)
    try #require(other.cwd == b.s.cwd)

    _ = try resume(b)

    #expect(mode(b.s.cwd) == 0o700)
  }

  // MARK: Mirror clones that SwiftPM makes

  private static let mirrorURL = "https://github.com/acme/dep.git"
  private static let mirror = ".build/repositories/dep-1c482571"
  private static let checkout = ".build/checkouts/dep"
  /// A tracked file of the mirror and of the checkout.
  private static let dependencyFile = "dep.txt"

  /// A session whose worktree holds a mirror clone where SwiftPM keeps one.
  private func removableWithMirror(
    config: [String: JSON] = [:]
  ) throws -> (sbd: Instance, repo: String, s: SessionSummary, mirror: String) {
    let sbd = try Instance.removingDoneWorktrees(config: config)
    let repo = try sbd.repoWithOrigin()
    try sbd.commit(repo, Self.dependencyFile)
    try sbd.git(repo, "push", "-q", "origin", "main")
    let s = try sbd.pushedSession(repo)
    try sbd.ignore(".build", in: repo)
    let mirror = "\(s.cwd)/\(Self.mirror)"
    try sbd.git(sbd.home.path, "clone", "-q", "--mirror", "\(sbd.home.path)/origin.git", mirror)
    try fetchFromNetwork(sbd, mirror)
    try #require(try sbd.git(mirror, "config", "remote.origin.mirror") == "true")
    try #require(try sbd.git(mirror, "config", "--get-all", "remote.origin.fetch") == "+refs/*:refs/*")
    return (sbd, repo, s, mirror)
  }

  /// Leaves what a fetch from `mirrorURL` leaves. git names the URL in `FETCH_HEAD` without its `.git`.
  private func fetchFromNetwork(_ sbd: Instance, _ mirror: String) throws {
    let origin = "\(sbd.home.path)/origin"
    try sbd.git(mirror, "config", "remote.origin.url", "\(origin).git")
    try sbd.git(mirror, "fetch", "-q", "origin")
    let fetched = try String(contentsOfFile: "\(mirror)/FETCH_HEAD", encoding: .utf8)
    try #require(fetched.contains(origin))
    try write(
      fetched.replacingOccurrences(of: origin, with: "https://github.com/acme/dep"), to: "\(mirror)/FETCH_HEAD")
    try sbd.git(mirror, "config", "remote.origin.url", Self.mirrorURL)
  }

  /// Pushes a commit with `change` to the branch `extra` of the dependency, fetches it into the mirror, and adds a
  /// checkout of it.
  private func addCheckout(
    _ sbd: Instance, _ s: SessionSummary, of mirror: String, with change: (String) throws -> Void
  ) throws -> String {
    let (origin, clone) = ("\(sbd.home.path)/origin.git", "\(sbd.home.path)/extra")
    try sbd.git(sbd.home.path, "clone", "-q", "-b", "main", origin, clone)
    try change(clone)
    try Repos.git(clone, Repos.identity + ["commit", "-q", "-m", "extra"])
    try sbd.git(clone, "push", "-q", "origin", "HEAD:refs/heads/extra")
    try fetchFromNetwork(sbd, mirror)
    return try addCheckout(sbd, s, of: mirror, branch: "extra")
  }

  /// Adds the checkout that SwiftPM makes beside the mirror. It borrows the mirror's objects.
  private func addCheckout(
    _ sbd: Instance, _ s: SessionSummary, of mirror: String, branch: String = "main"
  ) throws -> String {
    let checkout = "\(s.cwd)/\(Self.checkout)"
    try sbd.git(sbd.home.path, "clone", "-q", "--shared", "-b", branch, mirror, checkout)
    try #require(itemExists(at: "\(checkout)/.git/objects/info/alternates"))
    try sbd.git(checkout, "switch", "-q", "--detach")
    return checkout
  }

  /// Makes a commit on top of HEAD that no ref and no log names, and returns its id.
  private static func looseCommit(_ repository: String) throws -> String {
    try Repos.git(
      repository, Repos.identity + ["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "work that no remote has"])
  }

  @Test func aMirrorCloneInABuildFolderDoesNotKeepTheWorktree() throws {
    let (sbd, repo, s, _) = try removableWithMirror()
    let tip = try sbd.tip(s)

    try sbd.sb("done", s.id)

    try sbd.expectDoneRemoved(repo, s, at: tip)
    #expect(sbd.leftInSavedFolder(s.id).isEmpty)
  }

  /// SwiftPM's checkouts borrow the mirror's objects through its full path, which names nothing once sbd set the
  /// folder aside.
  @Test func aCheckoutThatBorrowsTheMirrorsObjectsDoesNotKeepTheWorktree() throws {
    let (sbd, repo, s, mirror) = try removableWithMirror()
    let tip = try sbd.tip(s)
    let checkout = try addCheckout(sbd, s, of: mirror)
    // A package can be pinned to a commit before the tip that the mirror fetched.
    try sbd.git(checkout, "checkout", "-q", "--detach", "main~1")

    try sbd.sb("done", s.id)

    try sbd.expectDoneRemoved(repo, s, at: tip)
    try sbd.expectResumeWorks(s, at: tip)
    #expect(!itemExists(at: "\(s.cwd)/.build"))
  }

  @Test(arguments: [dependencyFile, "patch.txt"])
  func aVisibleChangeInACheckoutKeepsTheWorktree(_ file: String) throws {
    let (sbd, repo, s, mirror) = try removableWithMirror()
    let checkout = try addCheckout(sbd, s, of: mirror)
    try write("mine", to: "\(checkout)/\(file)")

    try sbd.expectDoneKeeps(repo, s, because: ["a changed, an ignored, or a hidden file"]) {
      try sbd.git(checkout, "reset", "-q", "--hard")
      try sbd.git(checkout, "clean", "-fdq")
    }
  }

  /// `git status` runs a clean filter on a file whose time changed. A package can bring both the filter and the file.
  @Test func aFilterThatACheckoutsConfigNamesNeverRuns() throws {
    let (sbd, repo, s, mirror) = try removableWithMirror()
    let checkout = try addCheckout(sbd, s, of: mirror) {
      try write("\(Self.dependencyFile) filter=dep\n", to: "\($0)/.gitattributes")
      try Repos.git($0, "add", ".gitattributes")
    }
    let marker = "\(sbd.home.path)/filter-ran"
    try sbd.git(checkout, "config", "filter.dep.clean", "touch '\(marker)'; cat")
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: "\(checkout)/\(Self.dependencyFile)")

    try sbd.expectDoneKeeps(repo, s, because: [Self.checkout])

    #expect(!itemExists(at: marker))
  }

  /// The list of settings that a checkout may have includes `core.fsmonitor`, so the setting alone keeps nothing.
  @Test func aFileWatcherThatACheckoutsConfigNamesNeverRuns() throws {
    let (sbd, repo, s, mirror) = try removableWithMirror()
    let tip = try sbd.tip(s)
    let checkout = try addCheckout(sbd, s, of: mirror)
    let (watcher, marker) = ("\(sbd.home.path)/watcher", "\(sbd.home.path)/watcher-ran")
    try writeScript(watcher, "touch '\(marker)'")
    try sbd.git(checkout, "config", "core.fsmonitor", watcher)

    try sbd.sb("done", s.id)

    try sbd.expectDoneRemoved(repo, s, at: tip)
    #expect(!itemExists(at: marker))
  }

  @Test func whatAStoppedFileWatcherLeftInACheckoutKeepsNothing() throws {
    let (sbd, repo, s, mirror) = try removableWithMirror()
    let tip = try sbd.tip(s)
    let checkout = try addCheckout(sbd, s, of: mirror)
    try FileManager.default.createDirectory(
      atPath: "\(checkout)/.git/fsmonitor--daemon/cookies", withIntermediateDirectories: true)

    try sbd.sb("done", s.id)

    try sbd.expectDoneRemoved(repo, s, at: tip)
  }

  /// git answers in the worktree itself, so only the check of the checkout meets the command that hangs.
  @Test func aGitCommandThatDoesNotAnswerInACheckoutHoldsTheRemoval() throws {
    let (sbd, repo, s, mirror) = try removableWithMirror(config: ["gitTimeoutSeconds": 1])
    let tip = try sbd.tip(s)
    _ = try addCheckout(sbd, s, of: mirror)
    let holdGit = "hold-git"
    sbd.stopSbd()
    try sbd.putBeforeGit(
      "case \"$*\" in *'/\(Self.checkout)'*' status '*) while [ -e '\(sbd.gate(holdGit))' ]; do sleep 0.05; done;; esac"
    )
    try sbd.startSbd()
    sbd.hold(holdGit)

    try sbd.sb("done", s.id)

    let record = try sbd.waitForDoneWorktreeReason(s.id, "\(Self.checkout) didn't answer")
    #expect(record["state"] == "waiting", Comment(rawValue: record.text))
    try sbd.release(holdGit)
    try sbd.passGitPauses(s.id)
    try sbd.expectDoneRemoved(repo, s, at: tip)
  }

  /// One property that a mirror clone needs, with the git commands in the mirror that break it and restore it.
  struct MirrorFlaw: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let breaking: @Sendable (Instance) -> [String]
    let restoring: @Sendable (Instance) -> [String]
  }

  private static func url(_ name: String, _ url: @escaping @Sendable (Instance) -> String) -> MirrorFlaw {
    MirrorFlaw(
      testDescription: name, breaking: { ["config", "remote.origin.url", url($0)] },
      restoring: { _ in ["config", "remote.origin.url", mirrorURL] })
  }

  static let mirrorFlaws = [
    MirrorFlaw(
      testDescription: "not a mirror", breaking: { _ in ["config", "--unset", "remote.origin.mirror"] },
      restoring: { _ in ["config", "remote.origin.mirror", "true"] }),
    MirrorFlaw(
      testDescription: "a second remote",
      breaking: { _ in ["remote", "add", "fork", "https://github.com/ann/dep.git"] },
      restoring: { _ in ["config", "--remove-section", "remote.fork"] }),
    url("a full path as its URL") { "\($0.home.path)/origin.git" },
    url("a relative path as its URL") { _ in "../origin.git" },
    url("a file URL") { "file://\($0.home.path)/origin.git" },
    MirrorFlaw(
      testDescription: "a worktree of its own",
      breaking: { ["worktree", "add", "-q", "--detach", "\($0.home.path)/mirror-tree", "main"] },
      restoring: { ["worktree", "remove", "--force", "\($0.home.path)/mirror-tree"] }),
    MirrorFlaw(
      testDescription: "a refspec for branches only",
      breaking: { _ in ["config", "remote.origin.fetch", "+refs/heads/*:refs/heads/*"] },
      restoring: { _ in ["config", "remote.origin.fetch", "+refs/*:refs/*"] }),
    MirrorFlaw(
      testDescription: "a second refspec",
      breaking: { _ in ["config", "--add", "remote.origin.fetch", "+refs/heads/*:refs/kept/*"] },
      restoring: { _ in ["config", "--replace-all", "remote.origin.fetch", "+refs/*:refs/*"] }),
  ]

  /// A fetch into such a repository can leave a ref of its own, so it may hold work that no remote has.
  @Test(arguments: mirrorFlaws)
  func aBareRepositoryThatIsNotAPlainMirrorKeepsTheWorktree(_ flaw: MirrorFlaw) throws {
    let (sbd, repo, s, mirror) = try removableWithMirror()
    try Repos.git(mirror, flaw.breaking(sbd))

    try sbd.expectDoneKeeps(repo, s, because: [Self.mirror]) { try Repos.git(mirror, flaw.restoring(sbd)) }
  }

  /// The user works in SwiftPM's checkout and pushes, and the commit goes only to the mirror beside it.
  @Test func aCommitPushedFromACheckoutToTheMirrorKeepsTheWorktree() throws {
    let (sbd, repo, s, mirror) = try removableWithMirror()
    let checkout = try addCheckout(sbd, s, of: mirror)
    try sbd.git(checkout, "switch", "-q", "-c", "fix")
    try Repos.commit(checkout, "fix")
    try sbd.git(checkout, "push", "-q", "origin", "fix")
    try sbd.git(checkout, "checkout", "-q", "--detach", "origin/main")
    try sbd.git(checkout, "branch", "-q", "-D", "fix")

    try sbd.expectDoneKeeps(repo, s, because: [Self.mirror, Self.checkout])
  }

  /// A commit that only the mirror holds, or a mirror that can't show where its refs come from. Each closure gets the
  /// mirror's path.
  static let mirrorWork: [Named<@Sendable (String) throws -> Void>] = [
    Named("a new branch") { try Repos.git($0, "update-ref", "refs/heads/fix", looseCommit($0)) },
    Named("a branch that a push moved") { try Repos.git($0, "update-ref", "refs/heads/main", looseCommit($0)) },
    Named("a tag on a fetched commit") { try Repos.git($0, Repos.identity + ["tag", "-a", "-m", "mine", "mine"]) },
    Named("a detached HEAD") { try Repos.git($0, "update-ref", "--no-deref", "HEAD", looseCommit($0)) },
    Named("a commit that only a log names") {
      let main = try Repos.git($0, "rev-parse", "main")
      try Repos.git($0, "update-ref", "--create-reflog", "refs/heads/main", looseCommit($0))
      try Repos.git($0, "update-ref", "refs/heads/main", main)
    },
    Named("no FETCH_HEAD") { try FileManager.default.removeItem(atPath: "\($0)/FETCH_HEAD") },
    Named("a fetch from this Mac") {
      let file = "\($0)/FETCH_HEAD"
      let text = try String(contentsOfFile: file, encoding: .utf8)
      try write(text.replacingOccurrences(of: "https://github.com/acme/dep", with: "/srv/dep"), to: file)
    },
  ]

  @Test(arguments: mirrorWork)
  func aMirrorWithARefThatNoFetchBroughtKeepsTheWorktree(_ work: Named<@Sendable (String) throws -> Void>) throws {
    let (sbd, repo, s, mirror) = try removableWithMirror()
    let clean = "\(sbd.home.path)/clean"
    try FileManager.default.copyItem(atPath: mirror, toPath: clean)
    try work.value(mirror)

    try sbd.expectDoneKeeps(repo, s, because: [Self.mirror]) {
      try FileManager.default.removeItem(atPath: mirror)
      try FileManager.default.moveItem(atPath: clean, toPath: mirror)
    }
  }

  /// Adds the repository of a submodule that the checkout no longer has, and returns its git folder. A fetch from the
  /// network brought each of its refs.
  @discardableResult
  private static func addModule(_ checkout: String) throws -> String {
    let (clone, module) = ("\(checkout)/../../module", "\(checkout)/.git/modules/group/sub")
    try Repos.git(checkout, "clone", "-q", ".", clone)
    try FileManager.default.createDirectory(
      atPath: "\(checkout)/.git/modules/group", withIntermediateDirectories: true)
    try FileManager.default.moveItem(atPath: "\(clone)/.git", toPath: module)
    try FileManager.default.removeItem(atPath: clone)
    try Repos.git(module, "config", "remote.origin.url", "https://github.com/acme/sub.git")
    let ids = try Repos.git(module, "for-each-ref", "--format=%(objectname)").split(separator: "\n")
    try write(
      ids.map { "\($0)\t\tbranch 'main' of https://github.com/acme/sub\n" }.joined(), to: "\(module)/FETCH_HEAD")
    return module
  }

  @Test func aSubmodulesRepositoryThatAFetchBroughtDoesNotKeepTheWorktree() throws {
    let (sbd, repo, s, mirror) = try removableWithMirror()
    let tip = try sbd.tip(s)
    let module = try Self.addModule(try addCheckout(sbd, s, of: mirror))
    // git writes this, and the folder of the submodule is gone.
    try Repos.git(module, "config", "core.worktree", "../../../../sub")

    try sbd.sb("done", s.id)

    try sbd.expectDoneRemoved(repo, s, at: tip)
  }

  /// Leaves the only copy of an edit where a rebase with `--autostash` keeps it.
  private static func autostash(_ gitFolder: String) throws {
    try write(try looseCommit(gitFolder), to: "\(gitFolder)/rebase-merge/autostash")
  }

  /// The user's own text or files in a git folder, whose path each closure gets.
  static let gitFolderWork: [Named<@Sendable (String) throws -> Void>] = [
    Named("the autostash of a rebase") { try autostash($0) },
    Named("a patch of lint-staged") { try write("mine", to: "\($0)/lint-staged_unstaged.patch") },
    Named("a hook") { try write("mine", to: "\($0)/hooks/pre-receive") },
    Named("a lock") { try write("", to: "\($0)/packed-refs.lock") },
    Named("a lock among the refs") { try write(try looseCommit($0), to: "\($0)/refs/heads/fix.lock") },
    Named("a pattern of its own") { try write("# git's comment\n*.mine\n", to: "\($0)/info/exclude") },
    Named("attributes of its own") { try write("*.mine -diff\n", to: "\($0)/info/attributes") },
    Named("ORIG_HEAD") { try write(try looseCommit($0), to: "\($0)/ORIG_HEAD") },
    Named("the text of a commit message") { try write("a long message\n", to: "\($0)/COMMIT_EDITMSG") },
    Named("a description") { try write("mine\n", to: "\($0)/description") },
    Named("the description of a branch") { try Repos.git($0, "config", "branch.main.description", "a long plan") },
    Named("a comment in the config") {
      let config = try String(contentsOfFile: "\($0)/config", encoding: .utf8)
      try write(config + "# mine\n", to: "\($0)/config")
    },
    Named("a comment after a setting") {
      let config = try String(contentsOfFile: "\($0)/config", encoding: .utf8)
      let isBare = !$0.hasSuffix("/.git")
      try write(config + "[core]\n\tbare = \(isBare) ; mine\n", to: "\($0)/config")
    },
    Named("a remote of its own") { try Repos.git($0, "remote", "add", "fork", "https://github.com/ann/dep.git") },
    Named("a folder among the objects") { try write("mine", to: "\($0)/objects/notes/plan.txt") },
    Named("an empty folder among the objects") {
      try FileManager.default.createDirectory(atPath: "\($0)/objects/notes", withIntermediateDirectories: false)
    },
    Named("a file among the packs") { try write("mine", to: "\($0)/objects/pack/plan.txt") },
    Named("a file among the loose objects") { try write("mine", to: "\($0)/objects/ab/plan.txt") },
    Named("a file with the information about objects") { try write("mine", to: "\($0)/objects/info/plan.txt") },
  ]

  @Test(arguments: gitFolderWork, [mirror, checkout])
  func workInTheGitFolderOfAToolsRepositoryKeepsTheWorktree(
    _ work: Named<@Sendable (String) throws -> Void>, _ path: String
  ) throws {
    let (sbd, repo, s, mirror) = try removableWithMirror()
    let checkout = try addCheckout(sbd, s, of: mirror)
    let gitFolder = path == Self.mirror ? mirror : "\(checkout)/.git"
    let clean = "\(sbd.home.path)/clean"
    try FileManager.default.copyItem(atPath: gitFolder, toPath: clean)
    try work.value(gitFolder)

    try sbd.expectDoneKeeps(repo, s, because: [path]) {
      try FileManager.default.removeItem(atPath: gitFolder)
      try FileManager.default.moveItem(atPath: clean, toPath: gitFolder)
    }
  }

  /// A bare repository has no index, so one there holds files that somebody staged.
  @Test(arguments: ["an index", "text in info/refs"])
  func workThatOnlyAMirrorCanHoldKeepsTheWorktree(_ kind: String) throws {
    let (sbd, repo, s, mirror) = try removableWithMirror()
    try sbd.git(mirror, "update-server-info")
    let refs = "\(mirror)/info/refs"
    let text = try String(contentsOfFile: refs, encoding: .utf8)
    if kind == "an index" { try sbd.git(mirror, "read-tree", "main") } else { try write(text + "mine\n", to: refs) }

    try sbd.expectDoneKeeps(repo, s, because: [Self.mirror]) {
      if kind == "an index" {
        try FileManager.default.removeItem(atPath: "\(mirror)/index")
      } else {
        try write(text, to: refs)
      }
    }
  }

  /// git writes packs, graphs, and lists of them when it tidies up a repository.
  @Test func repositoriesThatGitTidiedUpDoNotKeepTheWorktree() throws {
    let (sbd, repo, s, mirror) = try removableWithMirror()
    let tip = try sbd.tip(s)
    let checkout = try addCheckout(sbd, s, of: mirror)
    // With the user's `rerere.enabled`, it also makes a folder that sbd refuses.
    try sbd.git(mirror, "-c", "rerere.enabled=false", "gc", "-q")
    try sbd.git(checkout, "pack-refs", "--all")
    try FileManager.default.removeItem(atPath: "\(mirror)/objects/info/commit-graph")
    try sbd.git(mirror, "commit-graph", "write", "--reachable", "--split")
    try sbd.git(mirror, "multi-pack-index", "write")
    try sbd.git(mirror, "update-server-info")
    try #require(itemExists(at: "\(mirror)/objects/info/commit-graphs/commit-graph-chain"))

    try sbd.sb("done", s.id)

    try sbd.expectDoneRemoved(repo, s, at: tip)
  }

  /// The part of a setting's name between its dots can hold a URL with a token.
  @Test func theReasonNamesASettingWithoutTheTokenInIt() throws {
    let (sbd, repo, s, mirror) = try removableWithMirror()
    try sbd.git(mirror, "config", "url.https://ann:s3cret@github.com/.insteadOf", "https://s3cret.example/")

    try sbd.expectDoneKeeps(repo, s, because: ["insteadof"])

    #expect(try sbd.doneWorktree(s.id)?["reason"]?.string?.contains("s3cret") == false)
  }

  /// git compares what a filter or the `ident` attribute makes of the file, so `git status` shows no edit.
  @Test(arguments: ["filter=strip", "ident"])
  func anEditInACheckoutThatAnAttributeHidesKeepsTheWorktree(_ attribute: String) throws {
    let (sbd, repo, s, mirror) = try removableWithMirror()
    let checkout = try addCheckout(sbd, s, of: mirror) {
      try write("*.id \(attribute)\n", to: "\($0)/.gitattributes")
      try write("$Id$\n", to: "\($0)/a.id")
      try Repos.git($0, "add", ".")
    }
    try write(attribute == "ident" ? "$Id: mine $\n" : "$Id$!\n", to: "\(checkout)/a.id")
    // git compares the text again of a file that is as new as its index.
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: "\(checkout)/a.id")
    try sbd.git(checkout, "-c", "filter.strip.clean=tr -d '!'", "add", "a.id")
    try #require(try sbd.git(checkout, "status", "--porcelain") == "")

    try sbd.expectDoneKeeps(repo, s, because: ["a.id"]) { try FileManager.default.removeItem(atPath: checkout) }
  }

  /// Work that only the checkout or its git folder holds, with a mirror that holds only what a fetch brought. Each
  /// closure gets the checkout's path.
  static let checkoutWork: [Named<@Sendable (String) throws -> Void>] = [
    Named("a tracking branch of the mirror") {
      try Repos.git($0, "update-ref", "refs/remotes/origin/fix", looseCommit($0))
    },
    Named("a tag") { try Repos.git($0, "update-ref", "refs/tags/mine", looseCommit($0)) },
    Named("the log of HEAD") {
      try Repos.git($0, "checkout", "-q", "--detach", looseCommit($0))
      try Repos.git($0, "checkout", "-q", "--detach", "origin/main")
    },
    Named("a branch") { try Repos.git($0, "update-ref", "refs/heads/fix", looseCommit($0)) },
    Named("a stash") { try Repos.git($0, "update-ref", "refs/stash", looseCommit($0)) },
    Named("an older stash") {
      try Repos.git($0, "update-ref", "--create-reflog", "refs/stash", looseCommit($0))
      try Repos.git($0, "update-ref", "refs/stash", "origin/main")
    },
    Named("another ref") { try Repos.git($0, "update-ref", "refs/mine/x", looseCommit($0)) },
    Named("a repository of a submodule") {
      let module = "\($0)/.git/modules/sub"
      try Repos.git($0, "clone", "-q", "--bare", ".", module)
      try Repos.git(module, "update-ref", "refs/heads/fix", looseCommit(module))
    },
    Named("an edit that core.worktree hides") {
      let elsewhere = URL(fileURLWithPath: "\($0)/../../../../elsewhere").standardizedFileURL.path
      try FileManager.default.copyItem(atPath: $0, toPath: elsewhere)
      try FileManager.default.removeItem(atPath: "\(elsewhere)/.git")
      try Repos.git($0, "config", "core.worktree", elsewhere)
      try write("mine", to: "\($0)/\(dependencyFile)")
    },
    Named("no log of HEAD") { try FileManager.default.removeItem(atPath: "\($0)/.git/logs/HEAD") },
    Named("a worktree of its own") {
      try Repos.git($0, "worktree", "add", "-q", "--detach", "\($0)/../../../../dep-tree", "origin/main")
    },
    Named("a tracking branch of a remote with a new URL") {
      try Repos.git($0, "update-ref", "refs/remotes/origin/fix", looseCommit($0))
      try Repos.git($0, "remote", "set-url", "origin", mirrorURL)
    },
    Named("an annotated tag on a fetched commit") {
      try Repos.git($0, Repos.identity + ["tag", "-a", "-m", "mine", "mine"])
    },
    Named("a ref to a file") {
      try write("mine", to: "\($0)/../mine.txt")
      let blob = try Repos.git($0, "hash-object", "-w", "\($0)/../mine.txt")
      try FileManager.default.removeItem(atPath: "\($0)/../mine.txt")
      try Repos.git($0, "update-ref", "refs/mine/x", blob)
    },
    Named("a fetch from this Mac") {
      let line = "\(try looseCommit($0))\t\tbranch 'fix' of /srv/dep\n"
      try write(line, to: "\($0)/.git/FETCH_HEAD")
    },
    Named("a lock") { try write("", to: "\($0)/.git/index.lock") },
    Named("a file among the logs") { try write("mine", to: "\($0)/.git/logs/refs/notes.txt") },
    Named("a file among the objects") { try write("mine", to: "\($0)/.git/objects/notes.txt") },
    Named("the autostash in a submodule's repository") { try autostash(addModule($0)) },
    Named("a patch in a submodule's repository") { try write("mine", to: "\(addModule($0))/mine.patch") },
    Named("a lock in a submodule's repository") { try write("", to: "\(addModule($0))/index.lock") },
    Named("a commit in a submodule's repository") {
      let module = try addModule($0)
      try Repos.git(module, "update-ref", "refs/remotes/origin/fix", looseCommit(module))
    },
    Named("a staged change in a submodule's repository") {
      let module = try addModule($0)
      let blob = try Repos.git(module, "rev-parse", "HEAD:\(dependencyFile)")
      try Repos.git(module, "--git-dir=.", "update-index", "--add", "--cacheinfo", "100644,\(blob),mine.txt")
    },
    Named("a file beside a submodule's repository") {
      try addModule($0)
      try write("mine", to: "\($0)/.git/modules/notes.txt")
    },
  ]

  @Test(arguments: checkoutWork)
  func aCheckoutThatIsNotAsTheToolLeftItKeepsTheWorktree(
    _ work: Named<@Sendable (String) throws -> Void>
  ) throws {
    let (sbd, repo, s, mirror) = try removableWithMirror()
    let checkout = try addCheckout(sbd, s, of: mirror)
    let clean = "\(sbd.home.path)/clean"
    try FileManager.default.copyItem(atPath: checkout, toPath: clean)
    try work.value(checkout)
    try #require(try sbd.git(checkout, "status", "--porcelain") == "")

    try sbd.expectDoneKeeps(repo, s, because: [Self.checkout]) {
      try FileManager.default.removeItem(atPath: checkout)
      try FileManager.default.moveItem(atPath: clean, toPath: checkout)
    }
  }

  /// The URL of a remote can change after git wrote its tracking branches, so only `FETCH_HEAD` shows that a commit
  /// came from the network.
  @Test(arguments: [nil, mirrorURL])
  func aCheckoutOfARepositoryOnThisMacKeepsTheWorktree(_ newURL: String?) throws {
    let (sbd, repo, s, _) = try removableWithMirror()
    let checkout = "\(s.cwd)/\(Self.checkout)"
    try sbd.git(sbd.home.path, "clone", "-q", "-b", "main", "\(sbd.home.path)/origin.git", checkout)
    if let newURL { try sbd.git(checkout, "remote", "set-url", "origin", newURL) }

    try sbd.expectDoneKeeps(repo, s, because: [Self.checkout]) { try fetchFromNetwork(sbd, "\(checkout)/.git") }
  }

  /// `git status` shows nothing about a file in the folder of a submodule that git didn't clone.
  @Test func aFileInAnEmptySubmoduleOfACheckoutKeepsTheWorktree() throws {
    let (sbd, repo, s, mirror) = try removableWithMirror()
    let checkout = try addCheckout(sbd, s, of: mirror) {
      let main = try Repos.git($0, "rev-parse", "main")
      try Repos.git($0, "update-index", "--add", "--cacheinfo", "160000,\(main),sub")
    }
    try write("mine", to: "\(checkout)/sub/mine.txt")
    try #require(try sbd.git(checkout, "status", "--porcelain", "--ignored") == "")

    try sbd.expectDoneKeeps(repo, s, because: [Self.checkout]) {
      try FileManager.default.removeItem(atPath: checkout)
    }
  }

  // MARK: What sbd can't save

  /// A move breaks the links between a repository and its worktrees, so even a clean and pushed one stays.
  @Test(arguments: ["a checkout", "a bare repository", "a mirror clone"])
  func aRepositoryInASavedFolderKeepsTheWorktree(_ kind: String) throws {
    let b = try removable()
    let nested = "\(b.s.cwd)/.notes/library"
    let options = kind == "a checkout" ? ["-b", "main"] : [kind == "a mirror clone" ? "--mirror" : "--bare"]
    try Repos.git(b.sbd.home.path, ["clone", "-q"] + options + ["\(b.sbd.home.path)/origin.git", nested])
    if kind != "a checkout" { try b.sbd.git(nested, "config", "remote.origin.url", Self.mirrorURL) }

    try b.sbd.expectDoneKeeps(b.repo, b.s, because: [".notes/library"]) {
      try FileManager.default.removeItem(atPath: nested)
    }
  }

  /// sbd can't tell whether such a repository holds work that no remote has.
  @Test(arguments: [".hg", ".svn", ".jj", ".sl", ".bzr", "_darcs", ".pijul"])
  func aRepositoryOfAnotherToolInARebuildableFolderKeepsTheWorktree(_ name: String) throws {
    let b = try removable()
    let nested = "\(b.s.cwd)/node_modules/library/\(name)"
    try write("mine", to: "\(nested)/store/data")

    try b.sbd.expectDoneKeeps(b.repo, b.s, because: ["node_modules/library"]) {
      try FileManager.default.removeItem(atPath: nested)
    }
  }

  /// Fossil keeps the state of a checkout in a file.
  @Test(arguments: [".fslckout", "_FOSSIL_"])
  func aFossilCheckoutInARebuildableFolderKeepsTheWorktree(_ name: String) throws {
    let b = try removable()
    let file = "\(b.s.cwd)/node_modules/library/\(name)"
    try write("mine", to: file)

    try b.sbd.expectDoneKeeps(b.repo, b.s, because: ["node_modules/library"]) {
      try FileManager.default.removeItem(atPath: file)
    }
  }

  @Test(arguments: ["pipe", "socket"])
  func aSpecialFileInASavedFolderKeepsTheWorktree(_ kind: String) throws {
    let b = try removable()
    let path = "\(b.s.cwd)/.notes/\(kind)"
    if kind == "pipe" {
      try #require(mkfifo(path, 0o600) == 0)
    } else {
      close(try UnixSocket.listen(path: path))
    }

    try b.sbd.expectDoneKeeps(b.repo, b.s, because: [".notes/\(kind)"]) {
      try FileManager.default.removeItem(atPath: path)
    }
  }

  /// A move to another volume copies the files, and a stop in the middle of a copy leaves half of one.
  @Test func filesOnAnotherVolumeThanTheSavedFolderStay() throws {
    let b = try removable(config: ["testTrashOtherVolume": true])

    try b.sbd.expectDoneKeeps(b.repo, b.s, because: ["volume"])

    b.sbd.expectFilesInPlace(b.files, b.s)
  }

  /// A new move would mix two versions of the user's files.
  @Test(arguments: ["files/.env", "files/old/plan.md", "admin/hogli-preflight-fetched"])
  func aFileLeftFromAnEarlierPutBackKeepsTheWorktree(_ path: String) throws {
    let b = try removable()
    let saved = b.sbd.savedFolder(b.s.id)
    try write("older", to: "\(saved)/\(path)")
    let older = FileCopy(at: "\(saved)/\(path)")

    try b.sbd.expectDoneKeeps(b.repo, b.s, because: [saved]) {
      #expect(FileCopy(at: "\(saved)/\(path)") == older)
      try FileManager.default.removeItem(atPath: saved)
    }
  }

  /// Only a resume puts the files back, so the reason must name it before it says to move them.
  @Test func theReasonForWaitingFilesNamesTheResume() throws {
    let b = try removable()
    try write("older", to: "\(b.sbd.savedFiles(b.s.id))/.env")

    try b.sbd.expectDoneKeeps(b.repo, b.s, because: ["sb resume \(b.s.id)"])
  }

  /// The part that sbd can't read may be the rule for one of the files.
  @Test func aKeepListThatCannotBeReadKeepsTheWorktree() throws {
    let b = try removable(config: ["reclaim": ["keep": ".env"]])

    try b.sbd.expectDoneKeeps(b.repo, b.s, because: [b.sbd.home.config]) {
      try b.sbd.set("reclaim", to: ["keep": [".env"]])
    }
  }

  // MARK: A put-back that meets something else

  /// What a `post-checkout` hook leaves at `.env`, by the command that makes it.
  static let newEnvs = [
    Named("a file", "echo theirs > .env"),
    Named("a folder", "mkdir .env && echo theirs > .env/theirs.txt"),
    Named("a dangling symlink", "ln -s /nowhere .env"),
  ]

  @Test(arguments: newEnvs)
  func aFileThatTheNewWorktreeHasStaysAndTheSavedOneStaysSaved(_ made: Named<String>) throws {
    let b = try removed()
    let probe = "\(b.sbd.home.path)/probe"
    try writeScript("\(probe)/make", "cd '\(probe)' && \(made.value)")
    _ = try runCommand("\(probe)/make", [])
    let theirs = try #require(FileCopy(at: "\(probe)/.env"))
    try afterCheckout(b, made.value)

    let printed = try resume(b)

    #expect(FileCopy(at: "\(b.s.cwd)/.env") == theirs)
    if theirs.type == .typeDirectory {
      #expect(try FileManager.default.contentsOfDirectory(atPath: "\(b.s.cwd)/.env") == ["theirs.txt"])
    }
    #expect(b.sbd.leftInSavedFolder(b.s.id) == ["files/.env"])
    #expect(FileCopy(at: "\(b.sbd.savedFiles(b.s.id))/.env") == b.files.copies[".env"])
    #expect(FileCopy(at: "\(b.s.cwd)/run.local") == b.files.copies["run.local"])
    #expect(printed.contains("\(b.s.cwd)/.env"), Comment(rawValue: printed))
    #expect(printed.contains("\(b.sbd.savedFiles(b.s.id))/.env"), Comment(rawValue: printed))
  }

  /// The put-back ran, so the file that stays saved must not hold later starts.
  @Test func aSessionWithAFileThatStaysSavedStartsAgain() throws {
    let b = try removed()
    try afterCheckout(b, "echo theirs > .env")
    _ = try resume(b)
    try b.sbd.stop(b.s.id)
    let mark = try b.sbd.lastEventId(b.s.id)

    try b.sbd.sb("open", b.s.id)

    try b.sbd.waitFor("claude to start") { try !b.sbd.launchEvents(b.s.id, after: mark).isEmpty }
    #expect(FileCopy(at: "\(b.sbd.savedFiles(b.s.id))/.env") == b.files.copies[".env"])
    #expect(try String(contentsOfFile: "\(b.s.cwd)/.env", encoding: .utf8) == "theirs\n")
  }

  /// `done` replaces the session's record, and `undone` deletes it. Neither may make the file hold later starts.
  @Test func aFileThatStaysSavedKeepsTheWorktreeAndHoldsNoLaterStart() throws {
    let b = try removed()
    try afterCheckout(b, "echo theirs > .env")
    _ = try resume(b)
    try b.sbd.waitFor(b.s.id, "the turn to end") { $0.state == .done }

    try b.sbd.sb("done", b.s.id)

    let record = try b.sbd.waitForDoneWorktree(b.s.id, "kept")
    #expect(record["reason"]?.string?.contains(b.sbd.savedFolder(b.s.id)) == true, Comment(rawValue: record.text))
    #expect(record["cause"] == "savedFiles", Comment(rawValue: record.text))
    try b.sbd.sb("undone", b.s.id)
    #expect(try b.sbd.doneWorktree(b.s.id) == nil)
    try b.sbd.stop(b.s.id)
    try b.sbd.sb("open", b.s.id)
    #expect(try String(contentsOfFile: "\(b.s.cwd)/.env", encoding: .utf8) == "theirs\n")
    #expect(FileCopy(at: "\(b.sbd.savedFiles(b.s.id))/.env") == b.files.copies[".env"])
  }

  /// The first resume settled the saved files, although one stayed saved. The files of the next removal are new.
  @Test func aRemovalAfterAFileStayedSavedPutsItsOwnFilesBack() throws {
    let b = try removed()
    try afterCheckout(b, "echo theirs > .env")
    _ = try resume(b)
    try b.sbd.waitFor(b.s.id, "the turn to end") { $0.state == .done }
    try FileManager.default.removeItem(atPath: b.sbd.savedFolder(b.s.id))
    try b.sbd.sb("done", b.s.id)
    try b.sbd.expectDoneRemoved(b.repo, b.s, at: b.tip)

    _ = try resume(b)

    // The hook writes `.env` again, so another saved file shows the put-back.
    #expect(FileCopy(at: "\(b.s.cwd)/run.local") == b.files.copies["run.local"])
  }

  @Test func aSavedPathThatTheBranchNowTracksStaysSaved() throws {
    let b = try removed()
    let tip = try commitElsewhere(b) {
      try write("tracked now", to: "\($0)/.env")
      try b.sbd.git($0, "add", "-f", ".env")
    }

    try b.sbd.expectResumeWorks(b.s, at: tip)

    #expect(try String(contentsOfFile: "\(b.s.cwd)/.env", encoding: .utf8) == "tracked now")
    #expect(b.sbd.leftInSavedFolder(b.s.id) == ["files/.env"])
    #expect(FileCopy(at: "\(b.sbd.savedFiles(b.s.id))/.env") == b.files.copies[".env"])
  }

  @Test func aFolderThatBothSidesHaveGetsOnlyTheMissingEntries() throws {
    let b = try removed()
    try afterCheckout(b, "mkdir -p .notes/private\necho theirs > .notes/plan.md\necho new > .notes/new.md")

    _ = try resume(b)

    let notes = "\(b.s.cwd)/.notes"
    #expect(try String(contentsOfFile: "\(notes)/plan.md", encoding: .utf8) == "theirs\n")
    #expect(try String(contentsOfFile: "\(notes)/new.md", encoding: .utf8) == "new\n")
    #expect(FileCopy(at: "\(notes)/private/key") == b.files.copies[".notes/private/key"])
    #expect(b.sbd.leftInSavedFolder(b.s.id) == ["files/.notes/plan.md"])
    #expect(FileCopy(at: "\(b.sbd.savedFiles(b.s.id))/.notes/plan.md") == b.files.copies[".notes/plan.md"])
  }

  #if os(Linux)
    /// macOS makes no such name. sbd must open the folder by its bytes, because the name as text has different bytes.
    @Test func aFolderWhoseNameIsNotUTF8ComesBackIntoOneOnBothSides() throws {
      let b = try removable()
      let make = "d=.notes/$(printf '\\377') && mkdir -p \"$d\""
      func run(_ script: String) throws {
        let r = try runCommand("/bin/sh", ["-c", "cd '\(b.s.cwd)' && \(script)"])
        try #require(r.status == 0, Comment(rawValue: r.stderr))
      }
      try run("\(make) && echo mine > \"$d/x\"")
      try b.sbd.sb("done", b.s.id)
      try b.sbd.expectDoneRemoved(b.repo, b.s, at: b.tip)
      try afterCheckout(b, make)

      _ = try resume(b)

      try run("\(make) && grep -q mine \"$d/x\"")
      #expect(b.sbd.leftInSavedFolder(b.s.id).isEmpty)
    }
  #endif

  /// A rename follows a symlink in the path of its target's folder, so the file would land outside the worktree.
  @Test(arguments: ["config", ".claude", ".notes"])
  func aFolderThatIsNowASymlinkOutOfTheWorktreeGetsNothing(_ folder: String) throws {
    let b = try removed()
    let outside = "\(b.sbd.home.path)/not-the-worktree"
    try write("theirs", to: "\(outside)/theirs.txt")
    try afterCheckout(b, "rm -rf \(folder)\nln -s '\(outside)' \(folder)")

    _ = try resume(b)

    #expect(try FileManager.default.subpathsOfDirectory(atPath: outside) == ["theirs.txt"])
    #expect(FileCopy(at: "\(b.s.cwd)/\(folder)")?.target == outside)
    for (path, copy) in b.files.copies where path == folder || path.hasPrefix(folder + "/") {
      #expect(FileCopy(at: "\(b.sbd.savedFiles(b.s.id))/\(path)") == copy, Comment(rawValue: path))
    }
    #expect(FileCopy(at: "\(b.s.cwd)/.env") == b.files.copies[".env"])
  }

  @Test func aFileWhoseFolderTheBranchNoLongerHasComesBack() throws {
    let b = try removed()
    let tip = try commitElsewhere(b) { try b.sbd.git($0, "rm", "-q", "config/tracked.txt") }

    try b.sbd.expectResumeWorks(b.s, at: tip)

    b.sbd.expectFilesInPlace(b.files, b.s)
  }

  // MARK: A worktree that the resume did not make

  @Test(arguments: [["open"], ["send", "hello"]])
  func aStartInAWorktreeThatTheUserAddedWaitsForTheFiles(_ command: [String]) throws {
    let b = try removed()
    try b.sbd.git(b.repo, "worktree", "add", "-q", b.s.cwd, Self.branch)
    let mark = try b.sbd.lastEventId(b.s.id)

    let r = try b.sbd.run([command[0], b.s.id] + command.dropFirst())

    #expect(r.status != 0)
    #expect(r.stderr.contains("resume to put its files back"), Comment(rawValue: r.stderr))
    #expect(try b.sbd.launchEvents(b.s.id, after: mark).isEmpty)
    b.sbd.expectFilesSaved(b.files, b.s)
  }

  @Test func aResumePutsTheFilesInAWorktreeThatTheUserAdded() throws {
    let b = try removed()
    try b.sbd.git(b.repo, "worktree", "add", "-q", b.s.cwd, Self.branch)

    try b.sbd.expectResumeWorks(b.s, at: b.tip)

    b.sbd.expectFilesInPlace(b.files, b.s)
  }

  /// `.env` would land in a folder that belongs to other work.
  @Test(arguments: ["another branch", "no branch", "another repository", "a plain folder", "a symlink"])
  func aFolderThatIsNotTheSessionsWorktreeGetsNoFile(_ kind: String) throws {
    let b = try removed()
    switch kind {
    case "another branch": try b.sbd.git(b.repo, "worktree", "add", "-q", "-b", "haacked/elsewhere", b.s.cwd, "main")
    case "no branch": try b.sbd.git(b.repo, "worktree", "add", "-q", "--detach", b.s.cwd, Self.branch)
    case "another repository":
      try b.sbd.git(b.sbd.home.path, "clone", "-q", "-b", Self.branch, "\(b.sbd.home.path)/origin.git", b.s.cwd)
    case "a symlink":
      let elsewhere = "\(b.sbd.home.path)/elsewhere"
      try b.sbd.git(b.repo, "worktree", "add", "-q", elsewhere, Self.branch)
      try FileManager.default.createSymbolicLink(atPath: b.s.cwd, withDestinationPath: elsewhere)
    default: try write("theirs", to: "\(b.s.cwd)/theirs.txt")
    }
    let mark = try b.sbd.lastEventId(b.s.id)

    let r = try b.sbd.run("resume", b.s.id, "--message", "go on")

    #expect(r.status != 0)
    #expect(r.stderr.contains(b.s.cwd), Comment(rawValue: r.stderr))
    #expect(try b.sbd.launchEvents(b.s.id, after: mark).isEmpty)
    b.sbd.expectFilesSaved(b.files, b.s)
    #expect(r.stderr.contains("move \(b.sbd.savedFolder(b.s.id)) to another place"), Comment(rawValue: r.stderr))
    guard kind == "another branch" else { return }
    try FileManager.default.moveItem(atPath: b.sbd.savedFolder(b.s.id), toPath: "\(b.sbd.home.path)/my-files")
    try b.sbd.sb("resume", b.s.id, "--message", "go on")
  }

  @Test func aWorktreeWhereAnotherSessionRunsGetsNoFile() throws {
    let b = try removed()
    let other = try b.sbd.worktreeSession(b.repo, branch: Self.branch)
    try #require(other.cwd == b.s.cwd)

    let r = try b.sbd.run("resume", b.s.id, "--message", "go on")

    #expect(r.status != 0)
    #expect(r.stderr.contains(other.id), Comment(rawValue: r.stderr))
    #expect(r.stderr.contains("move \(b.sbd.savedFolder(b.s.id)) to another place"), Comment(rawValue: r.stderr))
    b.sbd.expectFilesSaved(b.files, b.s)
    try b.sbd.sb("rm", other.id)
    try b.sbd.expectResumeWorks(b.s, at: b.tip)
    b.sbd.expectFilesInPlace(b.files, b.s)
  }

  // MARK: A move that fails

  /// Makes every move of an entry directly in `folder` fail. The returned closure restores the folder's mode.
  private func block(_ folder: String) throws -> () -> Void {
    let mode = try #require(FileCopy(at: folder)?.mode)
    try setMode(0o500, folder)
    return { try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder) }
  }

  /// A path that sbd has not moved yet and whose folder only holds it and tracked files.
  private func unmovedPath(_ held: HeldDoneWorktree) throws -> String {
    let saved = held.sbd.savedPaths(held.s.id)
    return try #require(["config/app.local", ".claude/settings.local.json"].first { !saved.contains($0) })
  }

  @Test func aMoveThatFailsBringsEveryFileBack() throws {
    let held = try HeldDoneWorktree(afterSaving: 1)
    let (sbd, s, files) = (held.sbd, held.s, try #require(held.files))
    let path = try unmovedPath(held)
    let folder = (path as NSString).deletingLastPathComponent
    let unblock = try block("\(sbd.asideFolder(s.id))/\(folder)")
    defer { unblock() }

    try sbd.release(DoneGate.save(1))

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains(path), Comment(rawValue: reason))
    #expect(reason.contains("stopped"), Comment(rawValue: reason))
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    sbd.expectFilesInPlace(files, s)
    try setMode(0o755, "\(s.cwd)/\(folder)")
  }

  /// Something new is at the place of the file that sbd already moved, so the move back can't happen either.
  @Test func aFileThatCannotMoveBackStaysSavedAndTheReasonNamesBothFolders() throws {
    let held = try HeldDoneWorktree(afterSaving: 1)
    let (sbd, s, files) = (held.sbd, held.s, try #require(held.files))
    let aside = sbd.asideFolder(s.id)
    let moved = try #require(sbd.savedPaths(s.id).first)
    let isTools = moved == UserFiles.toolFile
    let saved = isTools ? "\(sbd.savedGitFiles(s.id))/\(moved)" : "\(sbd.savedFiles(s.id))/\(moved)"
    let copy = try #require(isTools ? files.tool : files.copies[moved])
    let place = isTools ? "\(files.gitFolder)/\(moved)" : "\(aside)/\(moved)"
    try write("theirs", to: place)
    let path = try unmovedPath(held)
    let folder = (path as NSString).deletingLastPathComponent
    let unblock = try block("\(aside)/\(folder)")
    defer { unblock() }

    try sbd.release(DoneGate.save(1))

    let kept = try sbd.waitForDoneWorktree(s.id, "kept")
    #expect(kept["cause"] == "setAside", Comment(rawValue: kept.text))
    let reason = kept["reason"]?.string ?? ""
    #expect(!itemExists(at: s.cwd))
    #expect(reason.contains(s.cwd), Comment(rawValue: reason))
    #expect(reason.contains(sbd.savedFolder(s.id)), Comment(rawValue: reason))
    #expect(reason.contains(aside), Comment(rawValue: reason))
    #expect(try sbd.folderNumber(aside) == held.folder)
    #expect(FileCopy(at: saved) == copy)
    let left = isTools ? place : "\(aside)/\(moved)"
    #expect(try String(contentsOfFile: left, encoding: .utf8) == "theirs")
    for (path, copy) in files.copies where path != moved && !path.hasPrefix(moved + "/") {
      #expect(FileCopy(at: "\(aside)/\(path)") == copy, Comment(rawValue: path))
    }
    try setMode(0o755, "\(aside)/\(folder)")
    // The user does what the reason asks for. No removal finished, so no event names the branch.
    try FileManager.default.removeItem(atPath: left)
    try FileManager.default.moveItem(atPath: aside, toPath: s.cwd)
    #expect(try sbd.run("open", s.id).stderr.contains("resume to put its files back"))
    try sbd.expectResumeWorks(s, at: held.tip)
    let record = try #require(try sbd.doneWorktree(s.id))
    #expect(record["state"] == "returned", Comment(rawValue: record.text))
    #expect((record["reason"] ?? .null) == .null, Comment(rawValue: record.text))
    sbd.expectFilesInPlace(files, s)
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
  }

  /// Only the list of the ignored files after the moves can find it.
  @Test func aFileWrittenBetweenTwoMovesBringsEveryFileBack() throws {
    let held = try HeldDoneWorktree(afterSaving: 1)
    let (sbd, s, files) = (held.sbd, held.s, try #require(held.files))
    try write("late", to: "\(sbd.asideFolder(s.id))/late.local")

    try sbd.release(DoneGate.save(1))

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("late.local"), Comment(rawValue: reason))
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    #expect(try String(contentsOfFile: "\(s.cwd)/late.local", encoding: .utf8) == "late")
    sbd.expectFilesInPlace(files, s)
  }

  @Test func undoneBetweenTwoMovesBringsEveryFileBack() throws {
    let held = try HeldDoneWorktree(afterSaving: 4)
    let (sbd, s, files) = (held.sbd, held.s, try #require(held.files))

    try sbd.sb("undone", s.id)
    try sbd.release(DoneGate.save(4))

    try held.expectBackAndResumes()
    sbd.expectFilesInPlace(files, s)
  }

  /// Every file has left the folder by then. git still has its record of the worktree.
  @Test func aBranchThatMovesAfterTheLastMoveBringsEveryFileBack() throws {
    let held = try HeldDoneWorktree(withFilesAt: DoneGate.releasing)
    let (sbd, repo, s, files) = (held.sbd, held.repo, held.s, try #require(held.files))
    let moved = try Repos.git(
      repo, Repos.identity + ["commit-tree", "\(held.tip)^{tree}", "-p", held.tip, "-m", "from elsewhere"])
    try sbd.git(repo, "update-ref", "refs/heads/\(Self.branch)", moved)

    try sbd.release(DoneGate.releasing)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("moved to the commit \(moved.prefix(7))"), Comment(rawValue: reason))
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    sbd.expectFilesInPlace(files, s)
  }

  /// The tool's file then has no git folder to go back to. The other files may only be where sbd saved them.
  @Test func aPruneAfterTheLastMoveLosesNoFile() throws {
    let held = try HeldDoneWorktree(afterSaving: UserFiles.moves)
    let (sbd, s, files) = (held.sbd, held.s, try #require(held.files))
    try sbd.git(held.repo, "worktree", "prune")
    try #require(try !sbd.listsWorktree(held.repo, s))

    try sbd.release(DoneGate.save(UserFiles.moves))

    try sbd.waitForDoneWorktree(s.id, "kept")
    sbd.expectEachFileOnce(files, s)
    let folder = itemExists(at: s.cwd) ? s.cwd : sbd.asideFolder(s.id)
    #expect(try sbd.folderNumber(folder) == held.folder)
  }

  /// claude would start without the user's files, so the resume fails and the next one continues.
  @Test func aPutBackThatFailsStopsTheResumeAndTheNextOneFinishes() throws {
    let b = try removed()
    try afterCheckout(b, "chmod 500 config")
    let mark = try b.sbd.lastEventId(b.s.id)

    let r = try b.sbd.run("resume", b.s.id, "--message", "go on")

    defer { try? setMode(0o755, "\(b.s.cwd)/config") }
    #expect(r.status != 0)
    #expect(r.stderr.contains("config/app.local"), Comment(rawValue: r.stderr))
    #expect(try b.sbd.launchEvents(b.s.id, after: mark).isEmpty)
    b.sbd.expectEachFileOnce(b.files, b.s)
    try setMode(0o755, "\(b.s.cwd)/config")
    try b.sbd.expectResumeWorks(b.s, at: b.tip)
    b.sbd.expectFilesInPlace(b.files, b.s)
  }

  // MARK: A stop of sbd between two moves

  /// The next sbd can only move back what the record lists or the disk shows.
  @Test func theRecordListsEveryPathBeforeItsMove() throws {
    let held = try HeldDoneWorktree(afterSaving: 1)

    let record = try #require(try held.sbd.doneWorktree(held.s.id))

    #expect(record["state"] == "movingAside")
    for path in UserFiles.listed + [UserFiles.toolFile] where path != UserFiles.oddName {
      #expect(record.text.contains(path), "\(path) is not in \(record.text)")
    }
  }

  @Test(arguments: stops)
  func aStopBetweenTwoMovesOutBringsEveryFileBack(_ count: Int) throws {
    let held = try HeldDoneWorktree(afterSaving: count)
    let (sbd, s, files) = (held.sbd, held.s, try #require(held.files))
    sbd.expectEachFileOnce(files, s)
    let folders = ["", "/config", "/.claude"]
    let modes = folders.map { mode(sbd.asideFolder(s.id) + $0) }

    try held.restart(from: DoneGate.save(count), holding: DoneGate.check)

    try sbd.waitFor("the folder to be back", timeout: 60) {
      try itemExists(at: s.cwd) && sbd.doneWorktreeState(s.id) == "waiting"
    }
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    sbd.expectFilesInPlace(files, s)
    #expect(folders.map { mode(s.cwd + $0) } == modes)
    try sbd.release(DoneGate.check)
    try sbd.expectDoneRemoved(held.repo, s, at: held.tip)
    sbd.expectFilesSaved(files, s)
    try sbd.expectResumeWorks(s, at: held.tip)
    sbd.expectFilesInPlace(files, s)
  }

  /// A power loss can keep the moves and lose the record that names them.
  @Test func aStopThatLosesTheRecordBringsEveryFileBack() throws {
    let held = try HeldDoneWorktree(afterSaving: 4)
    let (sbd, s, files) = (held.sbd, held.s, try #require(held.files))
    sbd.hold(DoneGate.check)

    try held.restart(from: DoneGate.save(4)) { $0.doneWorktree = nil }

    try sbd.waitFor("the folder to be back", timeout: 60) { itemExists(at: s.cwd) }
    try sbd.waitUntilDoneWorktreeSettles(s.id)
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    sbd.expectFilesInPlace(files, s)
    try sbd.release(DoneGate.check)
  }

  /// The first restart finds every file saved, and sbd stops again while it moves them back.
  @Test(arguments: stops)
  func aStopBetweenTwoMovesOfTheRecoveryLosesNoFile(_ count: Int) throws {
    let held = try HeldDoneWorktree(withFilesAt: DoneGate.releasing)
    let (sbd, s, files) = (held.sbd, held.s, try #require(held.files))
    sbd.expectFilesSaved(files, s)
    try held.restart(from: DoneGate.releasing, holding: DoneGate.rollback(count))
    try sbd.waitForSavedPaths(s.id, UserFiles.moves - count)
    sbd.expectEachFileOnce(files, s)

    try held.restart(from: DoneGate.rollback(count), holding: DoneGate.check)

    try sbd.waitFor("the folder to be back", timeout: 60) {
      try itemExists(at: s.cwd) && sbd.doneWorktreeState(s.id) == "waiting"
    }
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    sbd.expectFilesInPlace(files, s)
    try sbd.release(DoneGate.check)
    try sbd.expectDoneRemoved(held.repo, s, at: held.tip)
  }

  /// The record says `releasing` when the recovery starts, and the removal finishes from there once git lists no
  /// worktree. The files that are back in the folder would go with it.
  @Test func aPruneInTheMiddleOfTheRecoveryLosesNoFile() throws {
    let held = try HeldDoneWorktree(withFilesAt: DoneGate.releasing)
    let (sbd, s, files) = (held.sbd, held.s, try #require(held.files))
    try held.restart(from: DoneGate.releasing, holding: DoneGate.rollback(4))
    try sbd.waitForSavedPaths(s.id, UserFiles.moves - 4)

    try held.restart(from: DoneGate.rollback(4)) { try sbd.git(held.repo, "worktree", "prune") }

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains(sbd.savedGitFiles(s.id)), Comment(rawValue: reason))
    sbd.expectEachFileOnce(files, s)
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
  }

  /// `git worktree prune` deletes git's folder of a worktree whose folder is not at its place. The tool's file goes
  /// with it.
  @Test func aPruneAfterTheLastMoveOfTheRecoveryLosesNoFile() throws {
    let held = try HeldDoneWorktree(withFilesAt: DoneGate.releasing)
    let (sbd, s, files) = (held.sbd, held.s, try #require(held.files))
    try held.restart(from: DoneGate.releasing, holding: DoneGate.rollback(UserFiles.moves))
    try sbd.waitForSavedPaths(s.id, 0)

    try sbd.git(held.repo, "worktree", "prune")

    sbd.expectEachFileOnce(files, s)
    try held.restart(from: DoneGate.rollback(UserFiles.moves), holding: DoneGate.check)
    try sbd.waitFor("the recovery to end", timeout: 60) { try sbd.doneWorktreeState(s.id) == "waiting" }
    sbd.expectFilesInPlace(files, s)
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
  }

  /// sbd stops after the folder went back and before the tool's file did. Something new is at the file's place then.
  @Test func aToolsFileThatCannotMoveBackStaysSavedAndAResumeBringsItBack() throws {
    let held = try HeldDoneWorktree(withFilesAt: DoneGate.releasing)
    let (sbd, s, files) = (held.sbd, held.s, try #require(held.files))
    let place = "\(files.gitFolder)/\(UserFiles.toolFile)"

    try held.restart(from: DoneGate.releasing) { try write("theirs", to: place) }

    let record = try sbd.waitForDoneWorktree(s.id, "kept")
    #expect(record["cause"] == "movedOut", Comment(rawValue: record.text))
    let reason = record["reason"]?.string ?? ""
    #expect(reason.contains(place), Comment(rawValue: reason))
    #expect(reason.contains(sbd.savedFolder(s.id)), Comment(rawValue: reason))
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    #expect(sbd.savedPaths(s.id) == [UserFiles.toolFile])
    #expect(try String(contentsOfFile: place, encoding: .utf8) == "theirs")
    try FileManager.default.removeItem(atPath: place)
    try sbd.expectResumeWorks(s, at: held.tip)
    sbd.expectFilesInPlace(files, s)
  }

  /// git has no record to put the folder back under, so the removal finishes and the files wait for the resume.
  @Test func aStopAfterGitDroppedTheWorktreeKeepsTheFilesSaved() throws {
    let held = try HeldDoneWorktree(withFilesAt: DoneGate.dropped)
    let (sbd, s, files) = (held.sbd, held.s, try #require(held.files))

    try held.restart(from: DoneGate.dropped)

    try sbd.expectDoneRemoved(held.repo, s, at: held.tip)
    sbd.expectFilesSaved(files, s)
    try sbd.expectResumeWorks(s, at: held.tip)
    sbd.expectFilesInPlace(files, s)
  }

  /// Starts a resume that sbd holds after `count` moves back into the worktree.
  private func resumeHeld(_ b: Bench, after count: Int) throws -> BackgroundSb {
    b.sbd.hold(DoneGate.putBack(count))
    let resume = try BackgroundSb(b.sbd, ["resume", b.s.id, "--message", "go on"])
    try b.sbd.waitFor("\(count) files to be back", timeout: 60) {
      guard resume.isRunning else { throw TestError(description: "the resume ended early: \(text(resume.result()))") }
      return b.sbd.savedPaths(b.s.id).count == UserFiles.moves - count
    }
    return resume
  }

  @Test(arguments: stops)
  func aStopBetweenTwoMovesOfAPutBackLosesNoFile(_ count: Int) throws {
    let b = try removed()
    let mark = try b.sbd.lastEventId(b.s.id)
    let held = try resumeHeld(b, after: count)
    b.sbd.expectEachFileOnce(b.files, b.s)

    b.sbd.killSbd()
    try b.sbd.release(DoneGate.putBack(count))
    try b.sbd.startSbd()

    _ = try held.finish()
    #expect(try b.sbd.run("open", b.s.id).status != 0, "claude started without the user's files")
    #expect(try b.sbd.launchEvents(b.s.id, after: mark).isEmpty)
    b.sbd.expectEachFileOnce(b.files, b.s)
    try b.sbd.expectResumeWorks(b.s, at: b.tip)
    b.sbd.expectFilesInPlace(b.files, b.s)
  }

  /// `rm --worktree` deletes the saved folder. `new` takes a folder that is there.
  @Test func nothingElseUsesTheWorktreeOrTheSavedFilesDuringAPutBack() throws {
    let b = try removed()
    let mark = try b.sbd.lastEventId(b.s.id)
    let held = try resumeHeld(b, after: 1)

    for command in [
      ["open", b.s.id], ["resume", b.s.id], ["rm", b.s.id], ["rm", b.s.id, "--worktree"],
      ["new", b.repo, "--branch", Self.branch, "--json"],
    ] {
      #expect(try b.sbd.run(command).status != 0, "\(command)")
    }

    b.sbd.expectEachFileOnce(b.files, b.s)
    #expect(try b.sbd.launchEvents(b.s.id, after: mark).isEmpty)
    try b.sbd.release(DoneGate.putBack(1))
    let r = try held.finish(within: 60)
    #expect(r.status == 0, Comment(rawValue: r.stderr))
    b.sbd.expectFilesInPlace(b.files, b.s)
  }

  // MARK: The session's removal

  /// `sb rm --done` prints the notice and dismisses it.
  @Test(arguments: [[], ["--done", "--yes"]])
  func rmWithoutTheWorktreeLeavesTheFilesAndNamesTheirFolder(_ flags: [String]) throws {
    let b = try removed()

    let r = try b.sbd.run(["rm"] + (flags.isEmpty ? [b.s.id] : flags), timeout: 120)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    try b.sbd.waitUntilGone(b.s.id)
    let said = r.stdout + r.stderr + (try b.sbd.removalNotice(for: b.s.id)?.message ?? "")
    #expect(said.contains(b.sbd.savedFiles(b.s.id)), Comment(rawValue: said))
    b.sbd.expectFilesSaved(b.files, b.s)
  }

  /// The Remove dialog showed only the saved files, and another client resumed the session before the click.
  @Test func rmOfOnlyTheSavedFilesRefusesAWorktreeThatIsBack() throws {
    let b = try removed()
    let args: [String: JSON] = [
      "session": .string(b.s.id), "worktree": true, "branch": false, "only_saved_files": true,
    ]
    try b.sbd.expectResumeWorks(b.s, at: b.tip)
    let claude = try b.sbd.waitForClaudePid(b.s.id)

    #expect(throws: (any Error).self) { try b.sbd.client.call("rm", args) }

    #expect(try b.sbd.get(b.s.id).claudePid == claude)
    b.sbd.expectFilesInPlace(b.files, b.s)
  }

  @Test func rmOfOnlyTheSavedFilesDeletesThemWhileTheWorktreeIsGone() throws {
    let b = try removed()

    _ = try b.sbd.client.call(
      "rm", ["session": .string(b.s.id), "worktree": true, "branch": false, "only_saved_files": true])

    #expect(!itemExists(at: b.sbd.savedFolder(b.s.id)))
  }

  /// The user confirms the plan, so it names every file that the removal deletes.
  @Test func rmDoneNamesTheSavedFilesOnlyWhenItDeletesThem() throws {
    let b = try removed()

    let with = try b.sbd.run("rm", "--done", "--worktree")
    let without = try b.sbd.run("rm", "--done")

    let folder = b.sbd.savedFolder(b.s.id)
    #expect((with.stdout + with.stderr).contains("saved files \(folder)"), Comment(rawValue: with.stderr))
    #expect(!(without.stdout + without.stderr).contains(folder), Comment(rawValue: without.stderr))
    let plan = try #require(JSON.parse(try b.sbd.sb("rm", "--done", "--worktree", "--json")))
    #expect(plan["remove"]?.array?.first?["savedFiles"]?.string == folder, Comment(rawValue: plan.text))
    b.sbd.expectFilesSaved(b.files, b.s)
  }

  /// `partial` means that a part of the removal failed.
  @Test func rmDoneListsSavedFilesApartFromAPartialRemoval() throws {
    let b = try removed()

    let result = try #require(JSON.parse(try b.sbd.sb("rm", "--done", "--yes", "--json")))

    #expect(result["partial"] == .array([]))
    #expect(result["savedFiles"]?.array?.first?["id"]?.string == b.s.id, Comment(rawValue: result.text))
    #expect(result["savedFiles"]?.text.contains(b.sbd.savedFiles(b.s.id)) == true, Comment(rawValue: result.text))
  }

  /// The session is gone by then, so only a notice can say that the files stayed.
  @Test func aFailedDeleteOfTheFilesLeavesANotice() throws {
    let b = try removed()
    let all = (b.sbd.savedFolder(b.s.id) as NSString).deletingLastPathComponent
    let unblock = try block(all)
    defer { unblock() }

    _ = try b.sbd.run("rm", b.s.id, "--worktree")

    try b.sbd.waitUntilGone(b.s.id)
    let notice = try #require(try b.sbd.removalNotice(for: b.s.id))
    #expect(notice.message.contains(b.sbd.savedFiles(b.s.id)), Comment(rawValue: notice.message))
    #expect(notice.savedFiles != true)
    b.sbd.expectFilesSaved(b.files, b.s)
  }

  /// The user asked sbd to delete the files, so a part of the removal failed.
  @Test func rmDoneListsAFailedDeleteOfTheFilesAsPartial() throws {
    let b = try removed()
    let all = (b.sbd.savedFolder(b.s.id) as NSString).deletingLastPathComponent
    let unblock = try block(all)
    defer { unblock() }

    let r = try b.sbd.run(["rm", "--done", "--worktree", "--yes", "--json"], timeout: 120)

    let result = try #require(JSON.parse(r.stdout), Comment(rawValue: r.stderr))
    #expect(result["partial"]?.array?.first?["id"]?.string == b.s.id, Comment(rawValue: result.text))
    #expect(result["partial"]?.text.contains(b.sbd.savedFiles(b.s.id)) == true, Comment(rawValue: result.text))
    #expect(result["savedFiles"]?.array?.isEmpty != false, Comment(rawValue: result.text))
    b.sbd.expectFilesSaved(b.files, b.s)
  }

  @Test func aStartOfSbdStoresNoNoticeForASessionThatItStillHas() throws {
    let b = try removed()
    b.sbd.stopSbd()

    try b.sbd.startSbd()

    #expect(try b.sbd.listedIds().contains(b.s.id))
    #expect(try b.sbd.removalNotice(for: b.s.id) == nil)
    b.sbd.expectFilesSaved(b.files, b.s)
  }

  /// sbd deletes the record first, so a stop right after it leaves files that no session names.
  @Test(arguments: [[], ["--worktree"]])
  func aStopRightAfterTheRecordGoesTellsAboutTheFilesOnce(_ flags: [String]) throws {
    let b = try removed()
    b.sbd.hold("hold-selfdriving-removed")
    let rm = try BackgroundSb(b.sbd, ["rm", b.s.id] + flags)
    try b.sbd.waitFor("the record to go", timeout: 60) {
      try !Store(path: b.sbd.home.database).sessions().contains { $0.id == b.s.id }
    }
    b.sbd.killSbd()
    _ = try rm.finish()
    try b.sbd.release("hold-selfdriving-removed")

    try b.sbd.startSbd()

    let notice = try b.sbd.waitFor("the notice", fetch: { try b.sbd.removalNotice(for: b.s.id) }) { _ in true }
    #expect(notice.message.contains(b.sbd.savedFiles(b.s.id)), Comment(rawValue: notice.message))
    b.sbd.expectFilesSaved(b.files, b.s)
    _ = try b.sbd.client.call("removal-notice-dismiss", ["id": .number(Double(notice.id))])
    b.sbd.stopSbd()
    try b.sbd.startSbd()
    #expect(try b.sbd.removalNotice(for: b.s.id) == nil)
  }

  @Test func rmOfASessionWithoutSavedFilesStoresNoNotice() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    try sbd.sb("done", s.id)
    try sbd.waitForDoneWorktree(s.id, "removed")

    try sbd.sb("rm", s.id)

    try sbd.waitUntilGone(s.id)
    #expect(try sbd.removalNotice(for: s.id) == nil)
  }

  @Test(arguments: [[], ["--done", "--yes"]])
  func rmWithTheWorktreeDeletesTheFiles(_ flags: [String]) throws {
    let b = try removed()

    let r = try b.sbd.run(["rm", "--worktree"] + (flags.isEmpty ? [b.s.id] : flags), timeout: 120)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    try b.sbd.waitUntilGone(b.s.id)
    try b.sbd.waitFor("sbd to delete the saved folder", timeout: 60) { !itemExists(at: b.sbd.savedFolder(b.s.id)) }
    #expect(try b.sbd.localBranch(b.repo, Self.branch))
    #expect(try String(contentsOfFile: "\(b.files.outside)/theirs.txt", encoding: .utf8) == "not in the worktree")
  }

  @Test func theDoneSweepDeletesTheFiles() throws {
    let b = try removed()
    let sweeps = AutoRemoveDoneTests()
    try sweeps.setDays(b.sbd, 1)

    let run = try sweeps.sweep(b.sbd, after: 2 * AutoRemoveDoneTests.dayMs)

    #expect(run.queued == [b.s.id], Comment(rawValue: "\(run)"))
    try b.sbd.waitUntilGone(b.s.id)
    try b.sbd.waitFor("sbd to delete the saved folder", timeout: 60) { !itemExists(at: b.sbd.savedFolder(b.s.id)) }
  }

  /// The session is the only way back to the files, so they go after its record.
  @Test func aRemovalThatTheStoreRefusesKeepsTheFiles() throws {
    let b = try removed()
    try b.sbd.block("DELETE", on: "sessions")

    let r = try b.sbd.run("rm", b.s.id, "--worktree")

    #expect(r.status != 0)
    #expect(try b.sbd.listedIds().contains(b.s.id))
    b.sbd.expectFilesSaved(b.files, b.s)
    try b.sbd.expectResumeWorks(b.s, at: b.tip)
    b.sbd.expectFilesInPlace(b.files, b.s)
  }
}
