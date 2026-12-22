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

  /// Resumes the session and checks that sbd refused, launched nothing, made no folder, and left the repo's refs and
  /// worktree records as they were. It returns the error without the session's folder and mention, because both can
  /// hold the branch's name.
  private func refusal(
    _ sbd: Instance, _ s: SessionSummary, repo: String? = nil, sourceLocation: SourceLocation = #_sourceLocation
  ) throws -> String {
    let mark = try sbd.lastEventId(s.id)
    let before = try repo.map { try repoState(sbd, $0) }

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

  @Test func aFailingPostCheckoutHookDoesNotStopTheResume() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo)
    let ran = "\(sbd.home.path)/hook-ran"
    let hook = "\(repo)/.git/hooks/post-checkout"
    try writeScript(hook, ": > '\(ran)'\nexit 1")
    let mark = try sbd.lastEventId(s.id)

    try resume(sbd, s)

    #expect(exists(ran))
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

  // MARK: Refusing

  /// The hook moves the branch after git checks it out, as a commit in another worktree could.
  @Test func aBranchThatMovesDuringTheCheckoutIsRefusedAndLeavesNoFolder() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo)
    let moved = try childCommit(repo, of: tip)
    try writeScript("\(repo)/.git/hooks/post-checkout", "git update-ref 'refs/heads/\(branch)' \(moved)")

    let error = try refusal(sbd, s)

    #expect(error.contains("changed while git checked it out"), "\(error)")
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

  /// git lists a worktree that rebases or bisects a branch as detached.
  @Test(arguments: ["rebase", "bisect"])
  func aBranchThatAnotherWorktreeRebasesOrBisectsIsRefused(_ operation: String) throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let (s, tip) = try goneSession(sbd, repo)
    let other = "\(sbd.home.path)/other"
    try sbd.git(repo, "worktree", "add", "-q", "-f", other, branch)
    if operation == "rebase" {
      _ = try? Repos.git(other, Repos.identity + ["rebase", "-q", "--exec", "false", "HEAD~1"])
    } else {
      try sbd.git(other, "bisect", "start")
      try sbd.git(other, "checkout", "-q", "--detach")
    }
    try #require(try sbd.git(other, "rev-parse", "--abbrev-ref", "HEAD") == "HEAD")

    let error = try refusal(sbd, s, repo: repo)

    #expect(error.contains(other), "\(error)")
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
    let blob = try sbd.git(repo, "rev-parse", "\(tip):b.txt")
    let object = "\(repo)/.git/objects/\(blob.prefix(2))/\(blob.dropFirst(2))"
    try FileManager.default.moveItem(atPath: object, toPath: object + ".away")

    let error = try refusal(sbd, s)

    #expect(error.contains("git worktree add"), "\(error)")
    try FileManager.default.moveItem(atPath: object + ".away", toPath: object)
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
  private func resume(_ sbd: Instance, _ s: SessionSummary, in repo: String, whileHeld body: () throws -> Void) throws {
    let repos = try Repos()
    let hold = try repos.holdCheckouts(in: repo)
    let mark = try sbd.lastEventId(s.id)
    let first = Outcome.detached { try sbd.run("resume", s.id, "--message", "go on") }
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
