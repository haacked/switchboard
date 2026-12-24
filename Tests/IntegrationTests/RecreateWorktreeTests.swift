import Foundation
import SwitchboardCore
import Testing

/// Resuming a session whose worktree folder is gone.
@Suite(.blocking(timeLimit: .seconds(120))) struct RecreateWorktreeTests {
  private static let branch = "haacked/feature"
  private let branch = RecreateWorktreeTests.branch

  /// A session whose claude has stopped and whose worktree folder is deleted. The folder's branch has one commit that
  /// main lacks. `change` runs in the folder before the deletion. `tip` is the folder's last HEAD.
  private func goneSession(
    _ sbd: Instance, _ repo: String, paused: Bool = false, _ change: (SessionSummary) throws -> Void = { _ in }
  ) throws -> (s: SessionSummary, tip: String) {
    let s = try sbd.worktreeSession(repo, branch: branch)
    try sbd.commit(s.cwd, "a.txt")
    if paused {
      try sbd.waitFor(s.id, "claude's pid") { $0.claudePid != nil }
      try sbd.pauseJSON(s.id)
      try sbd.waitForPausedExit(s.id)
    } else {
      try sbd.stop(s.id)
    }
    try change(s)
    let tip = try sbd.git(s.cwd, "rev-parse", "HEAD")
    try FileManager.default.removeItem(atPath: s.cwd)
    return (s, tip)
  }

  private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

  /// Every ref and every worktree record of the repo.
  private func repoState(_ sbd: Instance, _ repo: String) throws -> String {
    try sbd.git(repo, "for-each-ref") + "\n" + sbd.git(repo, "worktree", "list", "--porcelain")
  }

  /// git refuses `branch -D` while a worktree record names the branch, even when the folder is gone.
  private func deleteLocalBranch(_ sbd: Instance, _ repo: String) throws {
    try sbd.git(repo, "update-ref", "-d", "refs/heads/\(branch)")
  }

  /// Makes a commit on top of `tip` with the same files, which no branch holds yet.
  private func childCommit(_ repo: String, of tip: String) throws -> String {
    try Repos.git(repo, Repos.identity + ["commit-tree", "\(tip)^{tree}", "-p", tip, "-m", "moved"])
  }

  /// Hides a file's object, so that a checkout that needs it fails. The returned closure puts it back.
  private func hideBlob(_ sbd: Instance, _ repo: String, _ file: String) throws -> () throws -> Void {
    let blob = try sbd.git(repo, "rev-parse", file)
    let object = "\(repo)/.git/objects/\(blob.prefix(2))/\(blob.dropFirst(2))"
    try FileManager.default.moveItem(atPath: object, toPath: object + ".away")
    return { try FileManager.default.moveItem(atPath: object + ".away", toPath: object) }
  }

  /// Checks that the folder is back on `branch` at `tip`, and that claude resumed the same conversation once and
  /// answered "go on".
  private func expectResumed(
    _ sbd: Instance, _ s: SessionSummary, after mark: Int64, on branch: String = branch, at tip: String,
    sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    let now = try sbd.waitFor(s.id, "the reply after the resume", timeout: 30) {
      $0.lastReply?.hasSuffix("go on") == true
    }
    #expect(now.cwd == s.cwd, sourceLocation: sourceLocation)
    #expect(now.claudeSessionId == s.claudeSessionId, sourceLocation: sourceLocation)
    #expect(try sbd.launchEvents(s.id, after: mark).map(\.kind) == ["resumed"], sourceLocation: sourceLocation)
    #expect(try sbd.git(s.cwd, "symbolic-ref", "--short", "HEAD") == branch, sourceLocation: sourceLocation)
    #expect(try sbd.git(s.cwd, "rev-parse", "HEAD") == tip, sourceLocation: sourceLocation)
    #expect(try sbd.git(s.cwd, "status", "--porcelain") == "", sourceLocation: sourceLocation)
  }

  private func resume(_ sbd: Instance, _ s: SessionSummary) throws {
    try sbd.sb("resume", s.id, "--message", "go on")
  }

  /// Restarts sbd with a `git` in front of the real one that runs `snippet` once, just before the next
  /// `git worktree add`. sbd runs no git between its own checks and that command.
  private func runBeforeWorktreeAdd(_ sbd: Instance, _ snippet: String) throws {
    let dir = "\(sbd.home.path)/git-wrapper"
    try writeScript(
      "\(dir)/git",
      """
      case " $* " in *" worktree add "*) if [ ! -e '\(dir)/ran' ]; then : > '\(dir)/ran'; \(snippet); fi;; esac
      exec /usr/bin/git "$@"
      """)
    sbd.stopSbd()
    sbd.sbdEnvironment["PATH"] = "\(dir):" + (ProcessInfo.processInfo.environment["PATH"] ?? "")
    try sbd.startSbd()
  }

  /// The data of the session's last `worktree` event after the mark.
  private func worktreeEvent(_ sbd: Instance, _ s: SessionSummary, after mark: Int64) throws -> JSON {
    try #require(try sbd.events(s.id, after: mark).last { $0.kind == "worktree" }).data
  }

  /// Resumes the session and checks that sbd refused, launched nothing, made no folder, and left the repo's refs and
  /// worktree records as they were. It returns the error without the session's folder and mention, because both can
  /// hold the branch's name.
  private func refusal(
    _ sbd: Instance, _ s: SessionSummary, repo: String? = nil, sourceLocation: SourceLocation = #_sourceLocation,
    justBefore: () throws -> Void = {}
  ) throws -> String {
    let mark = try sbd.lastEventId(s.id)
    let before = try repo.map { try repoState(sbd, $0) }
    try justBefore()

    let r = try sbd.run("resume", s.id, "--message", "go on")

    #expect(r.status != 0, sourceLocation: sourceLocation)
    #expect(!exists(s.cwd), sourceLocation: sourceLocation)
    #expect(try sbd.launchEvents(s.id, after: mark).isEmpty, sourceLocation: sourceLocation)
    #expect(try repo.map { try repoState(sbd, $0) } == before, sourceLocation: sourceLocation)
    return r.stderr.replacingOccurrences(of: s.cwd, with: "<folder>")
      .replacingOccurrences(of: "\(s.name) (\(s.id))", with: "<session>")
  }

  // MARK: Recreating

  @Test func aDeletedFolderComesBackOnItsBranchAndResumesTheConversation() throws {
    let sbd = try Instance()
    let (s, tip) = try goneSession(sbd, try sbd.makeRepo())
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    try expectResumed(sbd, s, after: mark, at: tip)
  }

  @Test(arguments: [false, true])
  func aPrunedFolderComesBack(parentsDeletedToo: Bool) throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo)
    try sbd.git(repo, "worktree", "prune")
    if parentsDeletedToo { try FileManager.default.removeItem(atPath: "\(sbd.home.path)/worktrees") }
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    try expectResumed(sbd, s, after: mark, at: tip)
  }

  @Test func aBranchThatMovedWhileTheFolderWasGoneComesBackAtItsNewTip() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo)
    let moved = try childCommit(repo, of: tip)
    try sbd.git(repo, "update-ref", "refs/heads/\(branch)", moved)
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    try expectResumed(sbd, s, after: mark, at: moved)
  }

  @Test func aFolderThatSwitchedBranchesComesBackOnTheBranchInGitsRecord() throws {
    let sbd = try Instance()
    let (s, tip) = try goneSession(sbd, try sbd.makeRepo()) { s in
      try sbd.git(s.cwd, "checkout", "-q", "-b", "haacked/other")
      try sbd.commit(s.cwd, "b.txt")
    }
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    try expectResumed(sbd, s, after: mark, on: "haacked/other", at: tip)
  }

  /// Without git's record, sbd uses the branch that the poller last read from the folder.
  @Test func aPrunedFolderThatSwitchedBranchesComesBackOnTheBranchThatSbdLastRead() throws {
    let sbd = try Instance.withGitHub(try FakeGitHub())
    let repo = try Repos.create("\(sbd.home.path)/posthog", origin: "https://github.com/PostHog/posthog.git")
    let other = "haacked/mcp-experiment-condition-ids"
    let (s, tip) = try goneSession(sbd, repo) { s in
      try sbd.git(s.cwd, "checkout", "-q", "-b", other)
      try sbd.commit(s.cwd, "b.txt")
      try sbd.poll(all: true)
      try #require(try sbd.get(s.id).branch == other)
    }
    try sbd.git(repo, "worktree", "prune")
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    try expectResumed(sbd, s, after: mark, on: other, at: tip)
  }

  /// git exits with the hook's status. 128 is also the status of a git that made no worktree.
  @Test(arguments: [1, 128])
  func aFailingPostCheckoutHookDoesNotStopTheResume(status: Int) throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo)
    let ran = "\(sbd.home.path)/hook-ran"
    let hook = "\(repo)/.git/hooks/post-checkout"
    try writeScript(hook, ": > '\(ran)'\nexit \(status)")
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    #expect(exists(ran))
    try expectResumed(sbd, s, after: mark, at: tip)
  }

  /// `git rev-parse` calls the name HEAD ambiguous in such a repository.
  @Test func aTagNamedHEADDoesNotStopTheResume() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo)
    try sbd.git(repo, "update-ref", "refs/tags/HEAD", "main")
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    try expectResumed(sbd, s, after: mark, at: tip)
  }

  @Test func anUnrelatedDetachedWorktreeThatLostItsGitFileDoesNotStopTheResume() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo)
    let broken = "\(sbd.home.path)/broken"
    try sbd.git(repo, "worktree", "add", "-q", "--detach", broken, "main")
    try FileManager.default.removeItem(atPath: "\(broken)/.git")
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    try expectResumed(sbd, s, after: mark, at: tip)
  }

  /// The hook's changes are in the folder before claude starts, so the session's count of uncommitted files has them.
  @Test(arguments: [(":", 0), ("echo changed >> a.txt", 1), ("echo new > new.txt", 1)])
  func theRecreatedFoldersCountOfUncommittedFilesIsWhatGitReports(_ hook: String, _ dirty: Int) throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo)
    try writeScript("\(repo)/.git/hooks/post-checkout", hook)
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    try sbd.waitFor(s.id, "the reply after the resume", timeout: 30) { $0.lastReply?.hasSuffix("go on") == true }
    let event = try worktreeEvent(sbd, s, after: mark)
    #expect(event["dirty"]?.int == dirty, "\(event)")
    #expect(event["gone"]?.bool == false, "\(event)")
    #expect(event["commit"]?.string == tip, "\(event)")
  }

  /// sbd counts a worktree at its own path as one that it made, whoever ran `git worktree add` there.
  @Test func aWorktreeAtSbdsPathThatTheSessionAdoptedComesBack() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let folder = "\(sbd.home.path)/worktrees/repo/\(branch)"
    try sbd.git(repo, "worktree", "add", "-q", "-b", branch, folder)
    let (s, tip) = try goneSession(sbd, repo)
    try #require(s.cwd == folder)
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    try expectResumed(sbd, s, after: mark, at: tip)
  }

  /// No tick runs after claude's exit, so only a read of the processes that the resume makes itself shows the exit.
  @Test func aClaudeThatExitedSinceTheLastTickDoesNotRefuseTheResume() throws {
    let sbd = try Instance(config: ["tickSeconds": 3600])
    let repo = try sbd.makeRepo()
    let s = try sbd.worktreeSession(repo, branch: branch)
    try sbd.commit(s.cwd, "a.txt")
    let tip = try sbd.git(s.cwd, "rev-parse", "HEAD")
    try sbd.advanceClock(1_000)
    let pid = try #require(try sbd.waitFor(s.id, "claude's pid") { $0.claudePid != nil }.claudePid)
    kill(pid_t(pid), SIGKILL)
    try sbd.waitFor("claude to exit") { kill(pid_t(pid), 0) != 0 }
    try FileManager.default.removeItem(atPath: s.cwd)
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    try expectResumed(sbd, s, after: mark, at: tip)
  }

  // MARK: Refusing

  /// The hook writes into the new folder and then moves the branch once, as an editor and a commit elsewhere could.
  /// `kept.log` is an ignored file. git reports no change in a file that it is told to skip.
  @Test(arguments: [
    ("echo mine > new.txt", "new.txt"), ("echo mine > kept.log", "kept.log"), ("echo mine >> a.txt", "a.txt"),
    ("echo mine > new.txt; git add new.txt", "new.txt"),
    ("echo mine >> a.txt; git update-index --skip-worktree a.txt", "a.txt"),
  ])
  func aRejectedFolderMovesAsideWithItsFilesAndTheNextResumeWorks(_ write: String, _ file: String) throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo)
    try "kept.log\n".write(toFile: "\(repo)/.git/info/exclude", atomically: true, encoding: .utf8)
    let moved = try childCommit(repo, of: tip)
    let once = "\(sbd.home.path)/hook-ran"
    try writeScript(
      "\(repo)/.git/hooks/post-checkout",
      "[ -e '\(once)' ] && exit 0\n: > '\(once)'\n\(write)\ngit update-ref 'refs/heads/\(branch)' \(moved)")
    let aside = s.cwd + ".rejected-1"
    var mark = try sbd.lastEventId(s.id)

    let r = try sbd.run("resume", s.id, "--message", "go on")
    let send = try sbd.run("send", s.id, "go on")

    #expect(r.status != 0)
    #expect(r.stderr.contains("changed while git checked it out"), "\(r.stderr)")
    #expect(r.stderr.contains(aside), "\(r.stderr)")
    #expect(!exists(s.cwd))
    #expect((try? String(contentsOfFile: "\(aside)/\(file)", encoding: .utf8))?.contains("mine") == true)
    #expect(!exists("\(aside)/.git"))
    #expect(send.status != 0, "\(send)")
    #expect(try sbd.launchEvents(s.id, after: mark).isEmpty)
    mark = try sbd.lastEventId(s.id)
    try resume(sbd, s)
    try expectResumed(sbd, s, after: mark, at: moved)
  }

  /// git exits 128 for a folder that something else made at the path first. That folder may hold someone's work.
  @Test func aWorktreeThatSomethingElseMakesAtThePathDuringTheResumeStaysAsItIs() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, _) = try goneSession(sbd, repo)
    try runBeforeWorktreeAdd(
      sbd,
      "/usr/bin/git -C '\(repo)' worktree prune; /usr/bin/git -C '\(repo)' worktree add -q -b theirs '\(s.cwd)' '\(branch)'"
    )
    let mark = try sbd.lastEventId(s.id)

    let r = try sbd.run("resume", s.id, "--message", "go on")

    #expect(r.status != 0)
    #expect(r.stderr.contains("sbd left \(s.cwd) as it is"), "\(r.stderr)")
    #expect(try sbd.git(s.cwd, "symbolic-ref", "--short", "HEAD") == "theirs")
    #expect(!exists(s.cwd + ".rejected-1"))
    #expect(try sbd.launchEvents(s.id, after: mark).isEmpty)
  }

  /// The hook puts something else at the session's path, as a person could while git runs. sbd deletes a `.git` only
  /// when it is the file that points into the repository's own worktrees.
  @Test(arguments: [
    "a clone", "another worktree's .git file", "another repository's .git file", "a symlink to another worktree",
  ])
  func aFolderThatSomethingReplacesDuringTheCheckoutIsRefusedAndKeepsAGitThatIsNotThisRepositorys(_ swap: String)
    throws
  {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, _) = try goneSession(sbd, repo)
    let other = "\(sbd.home.path)/other"
    try sbd.git(repo, "worktree", "add", "-q", "-b", "haacked/other", other)
    let foreign = "\(sbd.home.path)/foreign-tree"
    try sbd.git(try sbd.makeRepo("foreign"), "worktree", "add", "-q", "-b", "theirs", foreign)
    let clone = try sbd.makeRepo("clone")
    let unpushed = try sbd.git(clone, "rev-parse", "HEAD")
    let hooks = [
      "a clone": "cd / && mv '\(s.cwd)' '\(s.cwd).original' && mv '\(clone)' '\(s.cwd)'",
      "another worktree's .git file": "cp '\(other)/.git' '\(s.cwd)/.git'",
      "another repository's .git file": "cp '\(foreign)/.git' '\(s.cwd)/.git'",
      "a symlink to another worktree":
        "cd / && mv '\(s.cwd)' '\(s.cwd).original' && ln -s '\(other)' '\(s.cwd)'",
    ]
    try writeScript("\(repo)/.git/hooks/post-checkout", try #require(hooks[swap]))
    let aside = s.cwd + ".rejected-1"

    let error = try refusal(sbd, s)

    #expect(error.contains(".rejected-1"), "\(error)")
    switch swap {
    case "a clone":
      #expect(try sbd.git(aside, "rev-parse", "HEAD") == unpushed)
      #expect(try sbd.git(aside, "rev-parse", "--git-dir") == ".git")
    case "another worktree's .git file":
      #expect(error.contains("haacked/other"), "\(error)")
      #expect(!exists("\(aside)/.git"))
      #expect(try sbd.git(other, "symbolic-ref", "--short", "HEAD") == "haacked/other")
      #expect(try sbd.git(other, "status", "--porcelain") == "")
    case "a symlink to another worktree":
      #expect(try sbd.git(other, "symbolic-ref", "--short", "HEAD") == "haacked/other")
    default:
      #expect(
        try String(contentsOfFile: "\(aside)/.git", encoding: .utf8)
          == String(contentsOfFile: "\(foreign)/.git", encoding: .utf8))
    }
  }

  /// Earlier rejected folders keep their names, however many there are.
  @Test(arguments: [1, 100])
  func aRejectedFolderTakesTheFirstNameThatIsFree(taken: Int) throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo)
    try writeScript(
      "\(repo)/.git/hooks/post-checkout", "git update-ref 'refs/heads/\(branch)' \(try childCommit(repo, of: tip))")
    for n in 1...taken {
      try FileManager.default.createDirectory(atPath: "\(s.cwd).rejected-\(n)", withIntermediateDirectories: true)
    }

    let error = try refusal(sbd, s)

    #expect(error.contains(".rejected-\(taken + 1),"), "\(error)")
    #expect(exists("\(s.cwd).rejected-\(taken + 1)/a.txt"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: "\(s.cwd).rejected-\(taken)").isEmpty)
  }

  /// With `worktree.useRelativePaths`, git writes a worktree's path relative to that worktree's folder in the
  /// repository. A bisect that starts on a branch keeps the branch checked out.
  @Test func theSessionsOwnBisectInARepositoryWithRelativeWorktreePathsDoesNotStopTheResume() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    try sbd.git(repo, "config", "worktree.useRelativePaths", "true")
    let (s, tip) = try goneSession(sbd, repo) { try sbd.git($0.cwd, "bisect", "start") }
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    try expectResumed(sbd, s, after: mark, at: tip)
  }

  @Test func aRebaseInARepositoryWithRelativeWorktreePathsIsRefusedAndNamedByItsFullPath() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    try sbd.git(repo, "config", "worktree.useRelativePaths", "true")
    let (s, _) = try goneSession(sbd, repo)
    let other = "\(sbd.home.path)/other"
    try sbd.git(repo, "worktree", "add", "-q", "-f", other, branch)
    _ = try? Repos.git(other, Repos.identity + ["rebase", "-q", "--exec", "false", "HEAD~1"])
    try #require(try sbd.git(other, "rev-parse", "--abbrev-ref", "HEAD") == "HEAD")

    let error = try refusal(sbd, s, repo: repo)

    #expect(error.contains(other), "\(error)")
  }

  /// The other worktree takes the branch after sbd's check and before git's forced add, which skips git's own check.
  @Test func aBranchThatAnotherWorktreeTakesDuringTheResumeIsRefusedAndLeavesNoFolder() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo)
    let other = "\(sbd.home.path)/other-tree"
    try runBeforeWorktreeAdd(
      sbd,
      "/usr/bin/git -C '\(repo)' worktree prune; /usr/bin/git -C '\(repo)' worktree add -q '\(other)' '\(branch)'")

    let error = try refusal(sbd, s)

    #expect(error.contains(other), "\(error)")
    #expect(try sbd.git(other, "symbolic-ref", "--short", "HEAD") == branch)
    #expect(try sbd.git(repo, "rev-parse", branch) == tip)
  }

  /// git makes a branch that is gone again from a remote's copy. The remote lacks the session's last commit here, so
  /// the folder that git made is not at the commit that sbd read.
  @Test func aBranchDeletedDuringTheResumeNeverStartsTheSessionOnTheRemotesCopy() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let (s, tip) = try goneSession(sbd, repo) { s in
      try sbd.git(s.cwd, "push", "-q", "origin", branch)
      try sbd.commit(s.cwd, "b.txt")
    }
    let remote = try sbd.git(repo, "rev-parse", "origin/\(branch)")
    try sbd.git(repo, "worktree", "prune")
    try runBeforeWorktreeAdd(sbd, "/usr/bin/git -C '\(repo)' update-ref -d 'refs/heads/\(branch)'")
    let mark = try sbd.lastEventId(s.id)

    let r = try sbd.run("resume", s.id, "--message", "go on")

    #expect(r.status != 0)
    for text in ["changed while git checked it out", "\(tip.prefix(8))", "\(remote.prefix(8))"] {
      #expect(r.stderr.contains(text), "\(r.stderr)")
    }
    #expect(try sbd.launchEvents(s.id, after: mark).isEmpty)
  }

  /// The hook moves the branch after git checks it out, as a commit in another worktree could.
  @Test func aBranchThatMovesDuringTheCheckoutIsRefusedAndLeavesNoFolder() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo)
    let moved = try childCommit(repo, of: tip)
    try writeScript("\(repo)/.git/hooks/post-checkout", "git update-ref 'refs/heads/\(branch)' \(moved)")

    let error = try refusal(sbd, s)

    for text in ["changed while git checked it out", "\(tip.prefix(8))", "\(moved.prefix(8))"] {
      #expect(error.contains(text), "\(error)")
    }
  }

  @Test func aRequestThatResumeRefusesLeavesNoWorktree() throws {
    let sbd = try longUndoInstance()
    let repo = try sbd.makeRepo()
    let (s, _) = try goneSession(sbd, repo)
    let before = try repoState(sbd, repo)

    let both = failure(sbd, "resume", ["session": .string(s.id), "message": "go on", "prompt": "go on"])
    #expect(both.contains("not both"), "\(both)")
    let author = failure(sbd, "resume", ["session": .string(s.id), "by": "nobody"])
    #expect(author.contains("nobody"), "\(author)")
    try sbd.holdForRemoval(s.id)
    #expect(failure(sbd, "resume", ["session": .string(s.id)]) != "no error")

    #expect(!exists(s.cwd))
    #expect(try repoState(sbd, repo) == before)
  }

  /// The test runs the command that the error prints, between its backticks.
  @Test(arguments: [false, true])
  func aBranchThatIsOnlyOnTheRemoteIsRefusedUntilYouRestoreIt(pruned: Bool) throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let (s, tip) = try goneSession(sbd, repo) { try sbd.git($0.cwd, "push", "-q", "origin", branch) }
    if pruned { try sbd.git(repo, "worktree", "prune") }
    try deleteLocalBranch(sbd, repo)

    let error = try refusal(sbd, s, repo: repo)

    let remoteRef = "origin/\(branch)"
    #expect(error.contains(remoteRef), "\(error)")
    #expect(error.replacingOccurrences(of: remoteRef, with: "").contains(branch), "\(error)")
    #expect(error.contains(tip.prefix(7)), "\(error)")
    #expect(try sbd.git(repo, "branch", "--list", branch) == "")
    let quoted = error.split(separator: "`", omittingEmptySubsequences: false)
    let command = String(try #require(quoted.count == 3 ? quoted[1] : nil, "\(error)"))
    #expect(command.contains(" branch "), "\(command)")
    let restored = try runCommand("/bin/sh", ["-c", command])
    try #require(restored.status == 0, "\(command): \(restored.stderr)")
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    try expectResumed(sbd, s, after: mark, at: tip)
  }

  @Test(arguments: [false, true])
  func aBranchThatIsNowhereIsRefused(pruned: Bool) throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let (s, _) = try goneSession(sbd, repo)
    if pruned { try sbd.git(repo, "worktree", "prune") }
    try deleteLocalBranch(sbd, repo)

    let error = try refusal(sbd, s, repo: repo)

    #expect(error.contains(branch), "\(error)")
  }

  /// sbd knows the second clone, because a session runs in one of its worktrees.
  @Test func aDeletedCheckoutIsRefusedAndAnotherCloneIsLeftAlone() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let (s, _) = try goneSession(sbd, repo) { try sbd.git($0.cwd, "push", "-q", "origin", branch) }
    let clone = "\(sbd.home.path)/clone"
    try sbd.git(sbd.home.path, "clone", "-q", "-b", "main", "\(sbd.home.path)/origin.git", clone)
    try sbd.git(clone, "branch", branch, "origin/\(branch)")
    _ = try sbd.worktreeSession(clone, branch: "haacked/elsewhere")
    try FileManager.default.removeItem(atPath: repo)

    let error = try refusal(sbd, s, repo: clone)

    #expect(error.contains(repo), "\(error)")
    #expect(!exists(repo))
  }

  @Test(arguments: [false, true])
  func aBranchCheckedOutInAnotherWorktreeIsRefused(pruned: Bool) throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, _) = try goneSession(sbd, repo)
    if pruned { try sbd.git(repo, "worktree", "prune") }
    let other = "\(sbd.home.path)/other-tree"
    try sbd.git(repo, "worktree", "add", "-q", "-f", other, branch)

    let error = try refusal(sbd, s, repo: repo)

    #expect(error.contains(other), "\(error)")
  }

  /// git lists a worktree that rebases or bisects a branch as detached. It keeps the state of a rebase in the
  /// repository, so a worktree whose folder can't be read, as on a volume that isn't mounted, still holds its branch.
  @Test(arguments: ["rebase", "bisect", "rebase in a folder that can't be read"])
  func aBranchThatAnotherWorktreeRebasesOrBisectsIsRefused(_ operation: String) throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo)
    let other = "\(sbd.home.path)/other"
    try sbd.git(repo, "worktree", "add", "-q", "-f", other, branch)
    if operation.hasPrefix("rebase") {
      _ = try? Repos.git(other, Repos.identity + ["rebase", "-q", "--exec", "false", "HEAD~1"])
    } else {
      try sbd.git(other, "bisect", "start")
      try sbd.git(other, "checkout", "-q", "--detach")
    }
    try #require(try sbd.git(other, "rev-parse", "--abbrev-ref", "HEAD") == "HEAD")
    if operation.hasSuffix("can't be read") {
      try sbd.git(repo, "worktree", "lock", other)
      try FileManager.default.moveItem(atPath: other, toPath: other + ".unmounted")
    }

    let error = try refusal(sbd, s, repo: repo)

    #expect(error.contains(other), "\(error)")
    #expect(try sbd.git(repo, "rev-parse", branch) == tip)
  }

  /// A state file that exists and that sbd can't read doesn't show that the branch is free.
  @Test(arguments: ["rebase-merge/head-name", "BISECT_START"])
  func aRebaseOrBisectStateThatSbdCannotReadIsRefused(_ file: String) throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo)
    let other = "\(sbd.home.path)/other"
    try sbd.git(repo, "worktree", "add", "-q", "-f", other, branch)
    if file == "BISECT_START" {
      try sbd.git(other, "bisect", "start")
      try sbd.git(other, "checkout", "-q", "--detach")
    } else {
      _ = try? Repos.git(other, Repos.identity + ["rebase", "-q", "--exec", "false", "HEAD~1"])
    }
    try #require(try sbd.git(other, "rev-parse", "--abbrev-ref", "HEAD") == "HEAD")
    let state = "\(repo)/.git/worktrees/other/\(file)"
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: state)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: state) }

    let error = try refusal(sbd, s, repo: repo)

    #expect(error.contains("worktrees/other/\(file)"), "\(error)")
    #expect(try sbd.git(repo, "rev-parse", branch) == tip)
  }

  /// `rebase --update-refs` of a stacked branch moves the branches below it too. Without a prune, git leaves the
  /// branch of the gone folder out of that list.
  @Test func aBranchThatAnotherWorktreesUpdateRefsRebaseMovesIsRefused() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo)
    try sbd.git(repo, "worktree", "prune")
    let other = "\(sbd.home.path)/other"
    try sbd.git(repo, "worktree", "add", "-q", "-b", "haacked/top", other, branch)
    try sbd.commit(other, "b.txt")
    _ = try? Repos.git(other, Repos.identity + ["rebase", "-q", "--update-refs", "--exec", "false", "main"])
    try #require(try sbd.git(other, "rev-parse", "--abbrev-ref", "HEAD") == "HEAD")

    let error = try refusal(sbd, s, repo: repo)

    #expect(error.contains(other), "\(error)")
    #expect(try sbd.git(repo, "rev-parse", branch) == tip)
  }

  @Test func aDetachedHeadIsRefusedAndGitKeepsItsRecord() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo) { s in
      try sbd.git(s.cwd, "checkout", "-q", "--detach")
      try sbd.commit(s.cwd, "b.txt")
    }

    let error = try refusal(sbd, s, repo: repo)

    #expect(error.contains(tip.prefix(7)), "\(error)")
    #expect(try sbd.git(repo, "worktree", "list", "--porcelain").contains("HEAD \(tip)"))
  }

  @Test func aLockedWorktreeIsRefused() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, _) = try goneSession(sbd, repo) { try sbd.git(repo, "worktree", "lock", $0.cwd) }

    let error = try refusal(sbd, s, repo: repo)

    #expect(error.contains("locked"), "\(error)")
  }

  @Test func aWorktreeThatSbdDidNotMakeIsRefused() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let folder = try sbd.addWorktree(repo, branch)
    let s = try sbd.client.call("new", ["path": .string(folder), "prompt": "hello"], as: SessionSummary.self)
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }
    try sbd.stop(s.id)
    try FileManager.default.removeItem(atPath: folder)

    let error = try refusal(sbd, s, repo: repo)

    #expect(error.contains("can't start there"), "\(error)")
    #expect(!error.contains("recreate"), "\(error)")
  }

  /// git reads the repository of a parent folder when the checkout's own `.git` is gone.
  @Test func aCheckoutThatLostItsGitFolderIsRefusedInsideAnotherRepo() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, _) = try goneSession(sbd, repo)
    try FileManager.default.removeItem(atPath: "\(repo)/.git")
    _ = try Repos.create("\(sbd.home.path)")
    try sbd.git(sbd.home.path, "branch", branch)

    let error = try refusal(sbd, s, repo: sbd.home.path)

    #expect(error.contains(repo), "\(error)")
  }

  /// The failed checkout drops git's record of the folder, so the next resume needs the branch that sbd kept.
  @Test func aCheckoutThatFailsLeavesNoFolderAndTheNextResumeUsesTheSameBranch() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo) { s in
      try sbd.git(s.cwd, "checkout", "-q", "-b", "haacked/other")
      try "only here\n".write(toFile: "\(s.cwd)/b.txt", atomically: true, encoding: .utf8)
      try sbd.git(s.cwd, "add", "b.txt")
      try Repos.commit(s.cwd, "b")
    }
    let restore = try hideBlob(sbd, repo, "\(tip):b.txt")
    let refs = try sbd.git(repo, "for-each-ref")

    let error = try refusal(sbd, s)

    #expect(error.contains("git worktree add"), "\(error)")
    #expect(try sbd.git(repo, "for-each-ref") == refs)
    try restore()
    let mark = try sbd.lastEventId(s.id)
    try resume(sbd, s)
    try expectResumed(sbd, s, after: mark, on: "haacked/other", at: tip)
  }

  @Test func aClaudeThatStillRunsInTheGoneFolderIsRefusedUntilYouStopIt() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let s = try sbd.worktreeSession(repo, branch: branch)
    try sbd.commit(s.cwd, "a.txt")
    let tip = try sbd.git(s.cwd, "rev-parse", "HEAD")
    try sbd.waitFor(s.id, "claude's pid") { $0.claudePid != nil }
    try FileManager.default.removeItem(atPath: s.cwd)

    let error = try refusal(sbd, s, repo: repo)

    #expect(error.contains("sb stop \(s.id)"), "\(error)")
    try sbd.stop(s.id)
    let mark = try sbd.lastEventId(s.id)
    try resume(sbd, s)
    try expectResumed(sbd, s, after: mark, at: tip)
  }

  @Test func aProjectResumeRecreatesNothingAndNamesTheResumeCommand() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, _) = try goneSession(sbd, repo, paused: true)
    _ = try sbd.addGroup("Flags", [s.id])

    let r = try sbd.run("resume", "--project", "Flags")

    #expect((r.stdout + r.stderr).contains("sb resume \(s.id)"), "\(r)")
    #expect(!exists(s.cwd))
  }

  @Test func aSendIsRefusedAndNamesTheResumeCommand() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, _) = try goneSession(sbd, repo)
    let mark = try sbd.lastEventId(s.id)
    let before = try repoState(sbd, repo)

    let r = try sbd.run("send", s.id, "go on")

    #expect(r.status != 0)
    #expect(r.stderr.contains("sb resume \(s.id)"), "\(r.stderr)")
    #expect(!exists(s.cwd))
    #expect(try repoState(sbd, repo) == before)
    #expect(try sbd.launchEvents(s.id, after: mark).isEmpty)
  }

  // MARK: The last commit, when git has no record of the worktree

  /// Gives sbd a chance to read the folders. A plain poll is the one that sbd's timer runs. It skips a folder in which
  /// it sees no change.
  private func letSbdRead(_ sbd: Instance) throws {
    try sbd.poll()
    try sbd.tickThrice()
  }

  /// A gone session whose branch is on the remote without the folder's last commit. sbd read the folder before and
  /// after that commit. `alsoPushTo` is a second remote branch, which gets the last commit.
  private func goneSessionWithAnUnpushedCommit(
    _ sbd: Instance, _ repo: String, alsoPushTo other: String? = nil
  ) throws -> (s: SessionSummary, tip: String) {
    try goneSession(sbd, repo) { s in
      try sbd.git(s.cwd, "push", "-q", "origin", branch)
      try letSbdRead(sbd)
      try sbd.commit(s.cwd, "b.txt")
      if let other { try sbd.git(s.cwd, "push", "-q", "origin", "HEAD:refs/heads/\(other)") }
      try letSbdRead(sbd)
    }
  }

  /// Deletes the checkout and clones its origin to the same path. The clone's local branch has the remote's commit.
  private func cloneAgain(_ sbd: Instance, _ repo: String, _ options: String...) throws {
    try FileManager.default.removeItem(atPath: repo)
    try Repos.git(
      sbd.home.path, ["clone", "-q", "-b", "main"] + options + ["file://\(sbd.home.path)/origin.git", repo])
    try sbd.git(repo, "branch", "-q", branch, "origin/\(branch)")
  }

  /// Removes the stored commits, as in a session from an sbd that stored none.
  private func forgetCommits(_ sbd: Instance, _ s: SessionSummary) throws {
    sbd.stopSbd()
    let r = try sbd.sqlite("DELETE FROM events WHERE session = '\(s.id)' AND kind = 'worktree-head'; SELECT changes()")
    try #require(r.status == 0 && Int(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 > 0, "\(r)")
    try sbd.startSbd()
  }

  /// In the shallow clone, the branch is ahead of the last commit, but the clone doesn't have the history that shows
  /// it. git prefers a tag to a branch of the same name.
  @Test(arguments: [
    "the clone lacks the commit", "another branch has the commit", "a tag with the branch's name has the commit",
    "the clone is shallow",
  ])
  func aNewCloneWhoseBranchDoesNotShowTheLastCommitIsRefused(_ row: String) throws {
    let sbd = try Instance.withGitHub(try FakeGitHub())
    let repo = try sbd.repoWithOrigin()
    let elsewhere = row.contains("has the commit") ? "haacked/elsewhere" : nil
    let (s, tip) = try goneSessionWithAnUnpushedCommit(sbd, repo, alsoPushTo: elsewhere)
    if row.contains("shallow") {
      try sbd.git(repo, "push", "-q", "origin", "\(try childCommit(repo, of: tip)):refs/heads/\(branch)")
      try cloneAgain(sbd, repo, "--depth", "1", "--no-single-branch")
    } else {
      try cloneAgain(sbd, repo)
    }
    if row.contains("tag") { try sbd.git(repo, "tag", branch, tip) }

    let error = try refusal(sbd, s, repo: repo)

    #expect(error.contains(tip.prefix(7)), "\(error)")
    #expect(error.contains(branch), "\(error)")
    #expect(error.contains("worktree add"), "\(error)")
  }

  /// Neither a poll of the gone folder, a restart, nor a refused resume makes sbd forget the commit.
  @Test func aNewCloneIsRefusedUntilItsBranchHasTheLastCommit() throws {
    let sbd = try Instance.withGitHub(try FakeGitHub())
    let repo = try sbd.repoWithOrigin()
    let (s, tip) = try goneSessionWithAnUnpushedCommit(sbd, repo, alsoPushTo: "haacked/elsewhere")
    try cloneAgain(sbd, repo)
    try sbd.poll(all: true)
    sbd.stopSbd()
    try sbd.startSbd()
    try sbd.poll(all: true)

    for _ in 1...2 {
      let error = try refusal(sbd, s, repo: repo)
      #expect(error.contains(tip.prefix(7)), "\(error)")
    }

    try sbd.git(repo, "update-ref", "refs/heads/\(branch)", tip)
    let mark = try sbd.lastEventId(s.id)
    try resume(sbd, s)
    try expectResumed(sbd, s, after: mark, at: tip)
  }

  @Test(arguments: [false, true])
  func aNewCloneWhoseBranchHasTheLastCommitComesBack(ahead: Bool) throws {
    let sbd = try Instance.withGitHub(try FakeGitHub())
    let repo = try sbd.repoWithOrigin()
    let (s, tip) = try goneSessionWithAnUnpushedCommit(sbd, repo)
    let pushed = ahead ? try childCommit(repo, of: tip) : tip
    try sbd.git(repo, "push", "-q", "origin", "\(pushed):refs/heads/\(branch)")
    try cloneAgain(sbd, repo)
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    try expectResumed(sbd, s, after: mark, at: pushed)
  }

  /// No poll runs after the commit. The clone's branch has the commit that sbd read before it.
  /// In the first row, claude stops only after the folder is gone, so only the read at the end of the turn finds it.
  @Test(arguments: ["a turn ends", "claude stops", "the session is paused"])
  func aCommitThatTheSessionMadeAfterTheLastPollIsTheLastCommit(_ row: String) throws {
    let sbd = try Instance.withGitHub(try FakeGitHub())
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.worktreeSession(repo, branch: branch)
    try sbd.git(s.cwd, "push", "-q", "origin", branch)
    try letSbdRead(sbd)
    try sbd.waitFor(s.id, "claude's pid") { $0.claudePid != nil }
    try sbd.commit(s.cwd, "a.txt")
    let tip = try sbd.git(s.cwd, "rev-parse", "HEAD")
    switch row {
    case "a turn ends":
      try sbd.sb("send", s.id, "go on")
    case "claude stops":
      try sbd.stop(s.id)
    default:
      try sbd.pauseJSON(s.id)
      try sbd.waitForPausedExit(s.id)
    }
    try sbd.waitFor("the read of the last commit") {
      try sbd.events(s.id).contains { $0.kind == WorktreeHead.event && $0.data["commit"]?.string == tip }
    }
    try FileManager.default.removeItem(atPath: s.cwd)
    if row == "a turn ends" { try sbd.stop(s.id) }
    try cloneAgain(sbd, repo)

    let error = try refusal(sbd, s, repo: repo)

    #expect(error.contains(tip.prefix(7)), "\(error)")
  }

  /// Each row moves the branch off a commit that sbd already read, without a change to the folder's HEAD file.
  @Test(arguments: ["amend", "amend, then pack the refs", "rebase", "reset"])
  func aPrunedFolderWhoseBranchWasRewrittenBeforeItWentComesBack(_ rewrite: String) throws {
    let sbd = try Instance.withGitHub(try FakeGitHub())
    let repo = try sbd.makeRepo()
    var old = ""
    let (s, tip) = try goneSession(sbd, repo) { s in
      try letSbdRead(sbd)
      old = try sbd.git(s.cwd, "rev-parse", "HEAD")
      switch rewrite {
      case "rebase":
        try Repos.commit(repo, "second")
        try Repos.git(s.cwd, Repos.identity + ["rebase", "-q", "main"])
      case "reset":
        try sbd.git(s.cwd, "reset", "-q", "--hard", "HEAD~1")
      default:
        try Repos.git(s.cwd, Repos.identity + ["commit", "-q", "--amend", "-m", "amended"])
        if rewrite.contains("pack") { try sbd.git(repo, "pack-refs", "--all") }
      }
      try letSbdRead(sbd)
    }
    try #require(tip != old)
    try sbd.git(repo, "worktree", "prune")
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    try expectResumed(sbd, s, after: mark, at: tip)
  }

  /// The repository still has the last commit in each row, but the branch doesn't contain it.
  @Test(arguments: ["behind", "a sibling"])
  func aPrunedFolderWhoseBranchLostTheLastCommitIsRefused(_ row: String) throws {
    let sbd = try Instance.withGitHub(try FakeGitHub())
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo) { _ in try letSbdRead(sbd) }
    try sbd.git(repo, "worktree", "prune")
    let parent = try sbd.git(repo, "rev-parse", "\(tip)~1")
    let moved = row == "behind" ? parent : try childCommit(repo, of: parent)
    try sbd.git(repo, "update-ref", "refs/heads/\(branch)", moved)

    let error = try refusal(sbd, s, repo: repo)

    #expect(error.contains(tip.prefix(7)), "\(error)")
    #expect(error.contains(branch), "\(error)")
  }

  /// sbd can't tell an amend that it didn't see from lost work, so the error has a command that accepts the branch.
  @Test func theCommandInTheErrorAcceptsAnAmendThatSbdDidNotSee() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo) { s in
      try Repos.git(s.cwd, Repos.identity + ["commit", "-q", "--amend", "-m", "amended"])
    }
    try sbd.git(repo, "worktree", "prune")

    let r = try sbd.run("resume", s.id)

    #expect(r.status != 0)
    let command = try #require(r.stderr.split(separator: "`").first { $0.hasPrefix("git -C ") }, "\(r.stderr)")
    let added = try runCommand("/bin/sh", ["-c", String(command)])
    try #require(added.status == 0, "\(added.stderr)")
    let mark = try sbd.lastEventId(s.id)
    try resume(sbd, s)
    try expectResumed(sbd, s, after: mark, at: tip)
  }

  /// sbd still knows the branch that the folder had before. In one row that branch contains the detached commit.
  @Test(arguments: [false, true])
  func aPrunedFolderWhoseLastCommitWasOnADetachedHeadIsRefused(onTheBranch: Bool) throws {
    let sbd = try Instance.withGitHub(try FakeGitHub())
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo) { s in
      try letSbdRead(sbd)
      try sbd.git(s.cwd, "checkout", "-q", "--detach")
      if !onTheBranch { try sbd.commit(s.cwd, "b.txt") }
      try letSbdRead(sbd)
    }
    try sbd.git(repo, "worktree", "prune")

    let error = try refusal(sbd, s, repo: repo)

    #expect(error.contains(tip.prefix(7)), "\(error)")
    #expect(error.contains("--detach"), "\(error)")
  }

  /// A session from an sbd that stored no commit.
  @Test func aPrunedFolderWithoutAStoredCommitIsRefused() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, _) = try goneSession(sbd, repo)
    try sbd.git(repo, "worktree", "prune")
    try forgetCommits(sbd, s)

    let error = try refusal(sbd, s, repo: repo)

    #expect(error.contains("commit"), "\(error)")
    #expect(error.contains(branch), "\(error)")
    #expect(error.contains("worktree add"), "\(error)")
  }

  /// No poll runs in either row, as with a `github.pollSeconds` of 0.
  @Test(arguments: ["sbd stored no commit", "the branch was amended while sbd was down"])
  func aPrunedFolderThatWasThereWhenSbdStartedComesBack(_ row: String) throws {
    let sbd = try Instance.withGitHub(try FakeGitHub())
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo) { s in
      if row.contains("amended") {
        try #require(try sbd.events(s.id).contains { $0.kind == WorktreeHead.event })
        sbd.stopSbd()
        try Repos.git(s.cwd, Repos.identity + ["commit", "-q", "--amend", "-m", "amended"])
        try sbd.startSbd()
      } else {
        try forgetCommits(sbd, s)
      }
      let head = try sbd.git(s.cwd, "rev-parse", "HEAD")
      try sbd.waitFor("the read at startup") {
        try sbd.events(s.id).contains { $0.kind == WorktreeHead.event && $0.data["commit"]?.string == head }
      }
    }
    try sbd.git(repo, "worktree", "prune")
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    try expectResumed(sbd, s, after: mark, at: tip)
  }

  @Test func aFolderInGitsRecordComesBackWithoutAStoredCommit() throws {
    let sbd = try Instance()
    let (s, tip) = try goneSession(sbd, try sbd.makeRepo())
    try forgetCommits(sbd, s)
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    try expectResumed(sbd, s, after: mark, at: tip)
  }

  /// git's record names the branch, so the branch may lack the commit that sbd read. A checkout that fails drops the
  /// record, and the next resume has to accept the same branch.
  @Test(arguments: [false, true])
  func aBranchInGitsRecordThatWasRewrittenWhileTheFolderWasGoneComesBack(firstCheckoutFails: Bool) throws {
    let sbd = try Instance.withGitHub(try FakeGitHub())
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo) { _ in try letSbdRead(sbd) }
    // The main checkout makes the new commit, so that git's record of the gone folder stays.
    try sbd.git(repo, "checkout", "-q", "--detach", "\(tip)~1")
    try "only here\n".write(toFile: "\(repo)/c.txt", atomically: true, encoding: .utf8)
    try sbd.git(repo, "add", "c.txt")
    let moved = try Repos.commit(repo, "rewritten")
    try sbd.git(repo, "checkout", "-q", "main")
    try sbd.git(repo, "update-ref", "refs/heads/\(branch)", moved)
    if firstCheckoutFails {
      let restore = try hideBlob(sbd, repo, "\(moved):c.txt")
      let error = try refusal(sbd, s)
      #expect(error.contains("git worktree add"), "\(error)")
      try restore()
    }
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    try expectResumed(sbd, s, after: mark, at: moved)
  }

  // MARK: Paused sessions

  @Test func resumingAPausedSessionRecreatesTheFolderAndEndsThePause() throws {
    let sbd = try Instance()
    let (s, tip) = try goneSession(sbd, try sbd.makeRepo(), paused: true)
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    try expectResumed(sbd, s, after: mark, at: tip)
    #expect(try sbd.pauseField(s.id) == nil)
    #expect(try sbd.unpausedEvents(s.id, after: mark).count == 1)
  }

  @Test func aRefusedResumeOfAPausedSessionStillEndsThePause() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, _) = try goneSession(sbd, repo, paused: true)
    try deleteLocalBranch(sbd, repo)
    let mark = try sbd.lastEventId(s.id)

    let error = try refusal(sbd, s, repo: repo)

    #expect(error.contains(branch), "\(error)")
    #expect(try sbd.pauseField(s.id) == nil)
    #expect(try sbd.unpausedEvents(s.id, after: mark).count == 1)
  }

  // MARK: While git runs

  /// Resumes the session, runs `body` while git's `post-checkout` hook holds the checkout, and then lets the resume
  /// finish.
  private func resume(
    _ sbd: Instance, _ s: SessionSummary, ref: String? = nil, in repo: String, whileHeld body: () throws -> Void
  ) throws {
    let repos = try Repos()
    let hold = try repos.holdCheckouts(in: repo)
    let mark = try sbd.lastEventId(s.id)
    let first = Outcome.detached { try sbd.run("resume", ref ?? s.id, "--message", "go on") }
    try sbd.waitFor("git to reach the post-checkout hook", timeout: 60) {
      if let result = first.result { throw TestError(description: "the resume ended early: \(text(try result.get()))") }
      return exists(hold + ".held")
    }

    try body()

    #expect(first.result == nil)
    #expect(try sbd.intact(s))
    #expect(try sbd.launchEvents(s.id, after: mark).isEmpty)
    try FileManager.default.removeItem(atPath: hold)
    #expect(first.done.wait(timeout: .now() + 30 * Instance.timeoutScale) == .success)
    let r = try #require(try first.result?.get())
    #expect(r.status == 0, "\(r)")
    withExtendedLifetime(repos) {}
  }

  /// Checks that sbd refuses the command at once, instead of after the checkout.
  private func expectRefusedAtOnce(_ sbd: Instance, _ command: [String]) throws {
    let asked = Date()
    let r = try sbd.run(command)
    #expect(r.status != 0, "\(command)")
    #expect(Date().timeIntervalSince(asked) < 5 * Instance.timeoutScale, "\(command)")
  }

  /// The branch is pushed, so no other check of `rm --worktree` refuses.
  @Test func nothingElseStartsInOrRemovesTheFolderWhileGitChecksItOut() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let (s, tip) = try goneSession(sbd, repo) { try sbd.git($0.cwd, "push", "-q", "origin", branch) }
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s, in: repo) {
      for command in [["open", s.id], ["resume", s.id], ["rm", s.id, "--worktree"]] {
        try expectRefusedAtOnce(sbd, command)
      }
    }

    try expectResumed(sbd, s, after: mark, at: tip)
  }

  /// A second session can share the folder, and `new` adopts the folder of a branch that has one.
  @Test func noOtherSessionStartsInTheFolderWhileGitChecksItOut() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    var second: SessionSummary?
    let (s, tip) = try goneSession(sbd, repo) { s in
      let other = try sbd.worktreeSession(repo, branch: branch)
      try #require(other.cwd == s.cwd)
      try sbd.stop(other.id)
      second = other
    }
    let other = try #require(second)
    let mark = try sbd.lastEventId(s.id)
    let otherMark = try sbd.lastEventId(other.id)
    let sessions = try sbd.listedIds()

    try resume(sbd, s, in: repo) {
      for command in [["open", other.id], ["resume", other.id]] { try expectRefusedAtOnce(sbd, command) }
      let new = failure(sbd, "new", ["path": .string(repo), "branch": .string(branch), "prompt": "hello"])
      #expect(new.contains("is recreating the worktree"), "\(new)")
      #expect(try sbd.listedIds() == sessions)
      #expect(try sbd.launchEvents(other.id, after: otherMark).isEmpty)
    }

    try expectResumed(sbd, s, after: mark, at: tip)
  }

  /// The second session takes the first one's name while git checks the first one's folder out.
  @Test func aResumeByNameStaysWithItsSessionWhenAnotherSessionTakesTheName() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo)
    let other = try sbd.worktreeSession(repo, branch: "haacked/other")
    try sbd.stop(other.id)
    let mark = try sbd.lastEventId(s.id)
    let otherMark = try sbd.lastEventId(other.id)

    try resume(sbd, s, ref: s.name, in: repo) {
      try sbd.sb("rename", s.id, "old-task")
      try sbd.sb("rename", other.id, s.name)
    }

    try expectResumed(sbd, s, after: mark, at: tip)
    #expect(try sbd.launchEvents(other.id, after: otherMark).isEmpty)
  }

  /// `new` checks the folder, then waits for a starting MCP server, and the resume begins during that wait. sbd waits
  /// for the server for 10 s, so the resume has to reach the hook in that time.
  @Test func aNewThatWaitedForAnMCPServerSavesNoSessionInTheFolderThatGitChecksOut() throws {
    let gate = try MCPGate(open: true)
    let sbd = try Instance(config: ["mcpServers": ["slow": Instance.stubServer("slow", gate: gate)]])
    let slow = try sbd.waitForRunning("slow")
    let repo = try sbd.makeRepo()
    let s = try sbd.worktreeSession(repo, branch: branch)
    try sbd.stop(s.id)
    let tip = try sbd.git(s.cwd, "rev-parse", "HEAD")
    let repos = try Repos()
    let hold = try repos.holdCheckouts(in: repo)
    let sessions = try sbd.listedIds()
    let mark = try sbd.lastEventId(s.id)
    try sbd.restartServer(slow, behind: gate)
    let new = Outcome.detached {
      do {
        _ = try Client(home: sbd.home).call(
          "new", ["path": .string(repo), "branch": .string(branch), "prompt": "hello"])
        return "no error"
      } catch {
        return "\(error)"
      }
    }
    try gate.waitForRequest(sbd, new)
    try FileManager.default.removeItem(atPath: s.cwd)
    let resumed = Outcome.detached { try sbd.run("resume", s.id, "--message", "go on") }
    try sbd.waitFor("git to reach the post-checkout hook", timeout: 60) {
      if let early = new.result { throw TestError(description: "new ended before the checkout began: \(early)") }
      return exists(hold + ".held")
    }

    let error = try gate.open(sbd, after: new)

    #expect(error.contains("is recreating the worktree"), "\(error)")
    #expect(try sbd.listedIds() == sessions)
    try FileManager.default.removeItem(atPath: hold)
    #expect(resumed.done.wait(timeout: .now() + 30 * Instance.timeoutScale) == .success)
    #expect(try resumed.result?.get().status == 0)
    try expectResumed(sbd, s, after: mark, at: tip)
    withExtendedLifetime(repos) {}
  }

  /// The request waits for a starting MCP server before it resumes a session whose folder is there.
  @Test func aResumeByNameStaysWithItsSessionWhenAnotherSessionTakesTheNameDuringTheWaitForAnMCPServer() throws {
    let gate = try MCPGate(open: true)
    let sbd = try Instance(config: ["mcpServers": ["slow": Instance.stubServer("slow", gate: gate)]])
    let slow = try sbd.waitForRunning("slow")
    let repo = try sbd.makeRepo()
    let s = try sbd.worktreeSession(repo, branch: branch)
    try sbd.stop(s.id)
    let other = try sbd.worktreeSession(repo, branch: "haacked/other")
    try sbd.stop(other.id)
    let mark = try sbd.lastEventId(s.id)
    let otherMark = try sbd.lastEventId(other.id)
    try sbd.restartServer(slow, behind: gate)
    let resumed = Outcome.detached { try sbd.run("resume", s.name, "--message", "go on") }
    try gate.waitForRequest(sbd, resumed)
    try sbd.sb("rename", s.id, "old-task")
    try sbd.sb("rename", other.id, s.name)

    let r = try gate.open(sbd, after: resumed)

    #expect(r.status == 0, "\(r)")
    try expectResumed(sbd, s, after: mark, at: try sbd.git(s.cwd, "rev-parse", "HEAD"))
    #expect(try sbd.launchEvents(other.id, after: otherMark).isEmpty)
  }

  /// Whose schedule runs in `aScriptRunInFlightRefusesTheResumeUntilItEnds`, and how that session's path names the folder.
  static let runOwners: [String] = {
    let rows = [
      "the session's own schedule", "another session at the physical path",
      "another session at a symlink to the folder",
      "another session at the physical path, with the folder's parent gone too",
      "another session at the path in other letter case", "another session in another folder that is gone",
      "another session that is removed while its run ends", "another session in a folder that sbd can't read",
    ]
    #if os(Linux)
      // Foundation there resolves a path's symlinks where macOS keeps them, and the disk tells letter case apart.
      return rows.filter { !$0.contains("symlink") && !$0.contains("letter case") }
    #else
      return rows
    #endif
  }()

  /// sbd can't keep a run that it already dispatched from starting its command in the folder. Each row is whose
  /// schedule runs and how that session's path names the folder. The worktree root is a symlink's path. sbd can't
  /// place the run of a removed session or of one whose own folder is gone, so it refuses for those too.
  @Test(arguments: runOwners)
  func aScriptRunInFlightRefusesTheResumeUntilItEnds(_ row: String) throws {
    let sbd = try Instance(startingSbd: false)
    let home = sbd.home.path
    try FileManager.default.createDirectory(atPath: "\(home)/root", withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: "\(home)/link", withDestinationPath: "\(home)/root")
    try sbd.set("worktreeRoot", to: .string("\(home)/link/worktrees"))
    try sbd.startSbd()
    let repo = try sbd.makeRepo()
    let started = "\(home)/run-started"
    let hold = "\(home)/run-hold"
    FileManager.default.createFile(atPath: hold, contents: nil)
    defer { try? FileManager.default.removeItem(atPath: hold) }
    var owner = ""
    let (s, tip) = try goneSession(sbd, repo) { s in
      try #require(s.cwd.hasPrefix("\(home)/link/"), Comment(rawValue: s.cwd))
      owner = s.id
      if row.hasPrefix("another session") {
        var path = "\(home)/root/\(s.cwd.dropFirst("\(home)/link/".count))"
        if row.contains("symlink") {
          path = "\(home)/alias"
          try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: s.cwd)
        } else if row.contains("letter case") {
          let name = (path as NSString).lastPathComponent
          path = "\((path as NSString).deletingLastPathComponent)/\(name.uppercased())"
          try #require(path.hasSuffix("/\(name)") == false && exists(path))
        } else if row.contains("another folder") || row.contains("can't read") {
          path = "\(home)/elsewhere"
          try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let created = try sbd.client.call("new", ["path": .string(path), "prompt": "hello"], as: SessionSummary.self)
        let other = try sbd.waitFor(created.id, "the first reply") { $0.lastReply == "Done: hello" }
        try #require(other.cwd == path)
        try sbd.stop(other.id)
        owner = other.id
      }
      try sbd.sb(
        "schedule", owner, "--every", "1h", "--script",
        "trap '' TERM; : > '\(started)'; while [ -e '\(hold)' ]; do sleep 0.1; done")
      try sbd.advanceClock(2 * WaitFolderGoneTests.hourMs)
      try sbd.tickThrice()
      try sbd.waitFor("the script's run to start", timeout: 30) { exists(started) }
    }
    if row.contains("parent gone") { try FileManager.default.removeItem(atPath: "\(home)/root/worktrees") }
    if row.contains("another folder") { try FileManager.default.removeItem(atPath: "\(home)/elsewhere") }
    if row.contains("can't read") {
      try FileManager.default.removeItem(atPath: "\(home)/elsewhere")
      // `stat` of a symlink to a folder below a file fails with ENOTDIR.
      try "x".write(toFile: "\(home)/file", atomically: true, encoding: .utf8)
      try FileManager.default.createSymbolicLink(
        atPath: "\(home)/elsewhere", withDestinationPath: "\(home)/file/folder")
    }
    // The run ignores SIGTERM, so it lives until sbd's SIGKILL 5 seconds later. The removal comes last before the
    // resume, so that the resume arrives in that time.
    let error = try refusal(sbd, s, repo: repo) { if row.contains("removed") { try sbd.sb("rm", owner) } }

    #expect(error.contains("runs a command"), "\(error)")
    try FileManager.default.removeItem(atPath: hold)
    let mark = try sbd.lastEventId(s.id)
    try sbd.waitFor("the resume after the run ended", timeout: 30) {
      try sbd.run("resume", s.id, "--message", "go on").status == 0
    }
    try expectResumed(sbd, s, after: mark, at: tip)
  }

  /// A script run starts in the session's folder without a launch of claude.
  @Test func aScriptScheduleThatComesDueWhileGitChecksTheFolderOutRunsAfterTheResume() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let ran = "\(sbd.home.path)/script-ran"
    let (s, tip) = try goneSession(sbd, repo) {
      try sbd.sb("schedule", $0.id, "--every", "1h", "--script", "pwd > '\(ran)'")
    }
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s, in: repo) {
      try sbd.advanceClock(2 * WaitFolderGoneTests.hourMs)
      try sbd.tickThrice()
      #expect(!exists(ran))
    }

    try expectResumed(sbd, s, after: mark, at: tip)
    try sbd.waitFor("the script's run", timeout: 30) { exists(ran) }
  }

  /// A wait closes when its session's folder is gone, so a folder that git still checks out must not count as gone.
  @Test func aWaitThatComesDueWhileGitChecksTheFolderOutStaysOpenUntilItCanResume() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, _) = try goneSession(sbd, repo) { try sbd.sb("wait", $0.id, "--kind", "date", "--until", "1h") }
    let wait = try #require(try sbd.get(s.id).waits.first)
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s, in: repo) {
      try sbd.advanceClock(2 * WaitFolderGoneTests.hourMs)
      try sbd.tickThrice()
      #expect(try sbd.get(s.id).waits.map(\.id) == [wait.id])
      #expect(try sbd.events(s.id, after: mark).filter { $0.kind == "wait-resolved" }.isEmpty)
    }

    try sbd.waitFor(s.id, "the wait to resolve", timeout: 30) { $0.waits.isEmpty }
    let resolved = try sbd.events(s.id, after: mark).filter { $0.kind == "wait-resolved" }
    #expect(resolved.count == 1)
    #expect(resolved.first?.data["error"] == nil, "\(resolved)")
    let launches = try sbd.launchEvents(s.id, after: mark)
    #expect(launches.map(\.kind) == ["resumed"])
    #expect(launches.first?.data["prompt"]?.string == "go on", "\(launches)")
    let sent = try sbd.events(s.id, after: mark).filter { $0.kind == "sent" }
    #expect(sent.count == 1, "\(sent)")
  }
}
