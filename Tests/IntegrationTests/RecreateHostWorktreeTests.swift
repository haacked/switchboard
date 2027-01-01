import Foundation
import SwitchboardCore
import Testing

private let sshError = "ssh: connect to host mini.local port 22: Operation timed out"

/// Resuming a session on a host whose worktree folder is gone. git fills a staged folder beside the session's own, so
/// nothing ever finds a partial checkout at the session's path.
@Suite(.blocking(timeLimit: .seconds(240))) struct RecreateHostWorktreeTests: ResumesInGoneWorktrees {
  /// A stopped session on mini whose worktree folder is deleted. The folder's branch has one commit that main lacks.
  /// `tip` is that commit.
  private func goneSession(
    _ sbd: Instance, paused: Bool = false, _ change: (Instance.BoxSession) throws -> Void = { _ in }
  ) throws -> (s: Instance.BoxSession, tip: String) {
    try sbd.makeBoxRepoWithOrigin()
    let s = try sbd.startBoxWorktree(branch: branch)
    try sbd.commit(s.cwd, "a.txt")
    if paused {
      try sbd.pauseJSON(s.id)
      try sbd.waitForPausedExit(s.id)
    } else {
      try sbd.stopOnHost(s.id)
    }
    try change(s)
    let tip = try sbd.git(s.cwd, "rev-parse", "HEAD")
    try FileManager.default.removeItem(atPath: s.cwd)
    return (s, tip)
  }

  /// The names beside the session's folder that belong to a staged folder of the session.
  private func stagedFolders(_ s: Instance.BoxSession) throws -> [String] {
    let parent = (s.cwd as NSString).deletingLastPathComponent
    return try FileManager.default.contentsOfDirectory(atPath: parent).filter { $0.contains(".sb-\(s.id)-") }
  }

  private func resume(_ sbd: Instance, _ s: Instance.BoxSession) throws -> CommandResult {
    try sbd.run("resume", s.id, "--message", "go on")
  }

  /// Makes a staged folder as an earlier resume leaves it once git ended, and returns its path.
  private func leaveStagedFolder(_ sbd: Instance, _ s: Instance.BoxSession) throws -> String {
    let staged = "\(s.cwd).sb-\(s.id)-\(nowMs())"
    try sbd.git(s.repo, "worktree", "add", "-q", "-f", staged, branch)
    return staged
  }

  /// Starts a resume and returns once its `git worktree add` waits for `releaseBoxGit`.
  private func resumeHeldAtCheckout(_ sbd: Instance, _ s: Instance.BoxSession) throws -> BackgroundSb {
    try sbd.holdBoxGit("worktree add")
    let resume = try BackgroundSb(sbd, ["resume", s.id, "--message", "go on"])
    try sbd.waitFor("the checkout to reach the box's git", timeout: 60) { sbd.boxGitHeld }
    return resume
  }

  /// Checks that the folder is back on the branch at `tip` with every file, that git lists it once, that nothing staged
  /// is left, and that claude resumed the conversation once.
  private func expectResumed(
    _ sbd: Instance, _ s: Instance.BoxSession, after mark: Int64, at tip: String,
    sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    try expectResumed(
      sbd, s.id, in: s.cwd, claudeSessionId: s.claudeSessionId, after: mark, on: branch, at: tip,
      sourceLocation: sourceLocation)
    let listed = try sbd.git(s.repo, "worktree", "list", "--porcelain").split(separator: "\n").filter {
      $0.hasPrefix("worktree ")
    }
    #expect(listed.count == 2 && listed.last == "worktree \(real(s.cwd))", "\(listed)", sourceLocation: sourceLocation)
    #expect(try stagedFolders(s).isEmpty, sourceLocation: sourceLocation)
    #expect(try sbd.macCalls(for: s).isEmpty, sourceLocation: sourceLocation)
  }

  /// Checks that sbd started nothing and that the session's path holds nothing.
  private func expectNothingStarted(
    _ sbd: Instance, _ s: Instance.BoxSession, after mark: Int64, sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    #expect(try sbd.launchEvents(s.id, after: mark).isEmpty, sourceLocation: sourceLocation)
    #expect(!exists(s.cwd), sourceLocation: sourceLocation)
  }

  // MARK: Recreating

  /// What the repository or the checkout has that a move of the worktree must handle.
  enum Shape: String, CaseIterable, Sendable {
    case plain
    case submodule
    case failingHook
    case relativePaths
  }

  @Test(arguments: Shape.allCases)
  func aDeletedFolderComesBackOnItsBranchAndResumesTheConversation(_ shape: Shape) throws {
    let sbd = try Instance.remoteForRemoval()
    let (s, tip) = try goneSession(sbd) { s in
      switch shape {
      case .plain: break
      case .submodule:
        // git refuses to move a worktree whose index has a submodule.
        let commit = try sbd.git(s.cwd, "rev-parse", "HEAD")
        try sbd.git(s.cwd, "update-index", "--add", "--cacheinfo", "160000,\(commit),sub")
        try Repos.git(s.cwd, Repos.identity + ["commit", "-q", "-m", "sub"])
      case .failingHook: try writeScript("\(s.repo)/.git/hooks/post-checkout", "exit 1")
      case .relativePaths: try sbd.git(s.repo, "config", "worktree.useRelativePaths", "true")
      }
    }
    let mark = try sbd.lastEventId(s.id)

    let r = try resume(sbd, s)

    #expect(r.status == 0, "\(r.stderr)")
    try expectResumed(sbd, s, after: mark, at: tip)
  }

  // MARK: Partial checkouts

  enum Break: String, CaseIterable, Sendable {
    case linkDrop
    case sbdCrash
  }

  /// git stops between two files of the checkout, and sbd loses it there. git then goes on without sbd.
  @Test(arguments: Break.allCases)
  func aCheckoutThatSbdLostNeverReachesTheSessionsFolder(_ how: Break) throws {
    let sbd = try Instance.remoteForRemoval(config: Instance.shortHostWait)
    try sbd.connectHost()
    let hold = "\(sbd.home.path)/smudge-hold"
    let waiting = "\(sbd.home.path)/smudge-waiting"
    let (s, tip) = try goneSession(sbd) { s in
      try sbd.git(
        s.repo, "config", "filter.hold.smudge",
        "if [ -e '\(hold)' ]; then : >'\(waiting)'; while [ -e '\(hold)' ]; do sleep 0.05; done; fi; cat")
      try sbd.git(s.repo, "config", "filter.hold.clean", "cat")
      try "a.txt filter=hold\n".write(toFile: "\(s.repo)/.git/info/attributes", atomically: true, encoding: .utf8)
    }
    FileManager.default.createFile(atPath: hold, contents: nil)
    defer { try? FileManager.default.removeItem(atPath: hold) }
    let mark = try sbd.lastEventId(s.id)

    let first = try BackgroundSb(sbd, ["resume", s.id, "--message", "go on"])
    try sbd.waitFor("git to stop in the checkout", timeout: 60) { exists(waiting) }
    let staged = try #require(try stagedFolders(s).first)
    let parent = (s.cwd as NSString).deletingLastPathComponent
    #expect(!exists("\(parent)/\(staged)/a.txt"), "the checkout is not partial")
    switch how {
    case .linkDrop: try sbd.dropLinkAndRefuse(sshError)
    case .sbdCrash: sbd.killSbd()
    }
    #expect(first.result().status != 0)
    switch how {
    case .linkDrop: try sbd.restoreLink()
    case .sbdCrash:
      try sbd.startSbd()
      try sbd.connectHost()
    }

    // git still fills the staged folder.
    let early = try resume(sbd, s)
    #expect(early.status != 0 && early.stderr.contains("still checks out"), "\(early.stderr)")
    _ = try sbd.run("send", s.id, "hello")
    let opened = try sbd.run("open", s.id)
    #expect(opened.status != 0 && opened.stderr.contains("sb resume \(s.id)"), "\(opened.stderr)")
    try sbd.tickThrice()
    try expectNothingStarted(sbd, s, after: mark)

    try FileManager.default.removeItem(atPath: hold)
    try sbd.waitFor("git to end the checkout", timeout: 30) { exists("\(parent)/\(staged)/a.txt") }
    try sbd.waitFor("git to unlock the worktree") {
      try !sbd.git(s.repo, "worktree", "list", "--porcelain").contains("locked")
    }
    try sbd.tickThrice()
    try expectNothingStarted(sbd, s, after: mark)

    let r = try resume(sbd, s)
    #expect(r.status == 0, "\(r.stderr)")
    try expectResumed(sbd, s, after: mark, at: tip)
  }

  /// A git that SIGKILL ended leaves its lock and a partial folder. sbd can't tell it from one that still runs until
  /// the host's timeout would have ended that one.
  @Test func aKilledCheckoutIsRemovedOnceNoGitCanFillIt() throws {
    let sbd = try Instance.remoteForRemoval()
    let (s, tip) = try goneSession(sbd)
    let staged = try leaveStagedFolder(sbd, s)
    try sbd.git(s.repo, "worktree", "lock", "--reason", "initializing", staged)
    try FileManager.default.removeItem(atPath: "\(staged)/a.txt")
    let mark = try sbd.lastEventId(s.id)

    try sbd.advanceClock(15 * 60_000)
    try sbd.connectHost()
    let early = try resume(sbd, s)
    #expect(early.status != 0 && early.stderr.contains("still checks out"), "\(early.stderr)")
    try expectNothingStarted(sbd, s, after: mark)

    try sbd.advanceClock(7 * 60_000)
    try sbd.connectHost()
    let r = try resume(sbd, s)
    #expect(r.status == 0, "\(r.stderr)")
    try expectResumed(sbd, s, after: mark, at: tip)
  }

  /// git unlocks a worktree before it runs the `post-checkout` hook, so only the hook's process shows that it runs.
  @Test func aStagedFolderThatAProcessUsesStaysUntilTheProcessEnds() throws {
    let sbd = try Instance.remoteForRemoval()
    let (s, tip) = try goneSession(sbd)
    let staged = try leaveStagedFolder(sbd, s)
    let hook = try sbd.startProcess(in: staged, seconds: 600)
    defer { hook.terminate() }
    let mark = try sbd.lastEventId(s.id)

    let early = try resume(sbd, s)
    #expect(early.status != 0 && early.stderr.contains("still uses"), "\(early.stderr)")
    try sbd.advanceClock(22 * 60_000)
    try sbd.connectHost()
    let late = try resume(sbd, s)
    #expect(late.status != 0 && late.stderr.contains("still uses"), "\(late.stderr)")
    #expect(exists("\(staged)/a.txt"))
    try expectNothingStarted(sbd, s, after: mark)

    hook.terminate()
    hook.waitUntilExit()
    let r = try resume(sbd, s)
    #expect(r.status == 0, "\(r.stderr)")
    try expectResumed(sbd, s, after: mark, at: tip)
  }

  /// git refuses to remove a worktree without its `.git` file, which a removal that broke off can leave.
  @Test func aHalfRemovedStagedFolderDoesNotBlockTheResume() throws {
    let sbd = try Instance.remoteForRemoval()
    let (s, tip) = try goneSession(sbd)
    let staged = try leaveStagedFolder(sbd, s)
    try FileManager.default.removeItem(atPath: "\(staged)/.git")
    let mark = try sbd.lastEventId(s.id)

    let r = try resume(sbd, s)

    #expect(r.status == 0, "\(r.stderr)")
    try expectResumed(sbd, s, after: mark, at: tip)
  }

  /// `git worktree move` keeps the folder's name, and git then lists the folder under that name in its new place.
  @Test func aStagedFolderThatSomeoneMovedAwayStaysAsItIs() throws {
    let sbd = try Instance.remoteForRemoval()
    let (s, _) = try goneSession(sbd)
    let staged = try leaveStagedFolder(sbd, s)
    let moved = "\(sbd.boxHome)/backup/\((staged as NSString).lastPathComponent)"
    try FileManager.default.createDirectory(atPath: "\(sbd.boxHome)/backup", withIntermediateDirectories: false)
    try sbd.git(s.repo, "worktree", "move", staged, moved)
    try "mine".write(toFile: "\(moved)/mine.txt", atomically: true, encoding: .utf8)
    let mark = try sbd.lastEventId(s.id)

    let r = try resume(sbd, s)

    #expect(r.status != 0 && r.stderr.contains("is in use in"), "\(r.stderr)")
    #expect(exists("\(moved)/mine.txt") && exists("\(moved)/a.txt"))
    try expectNothingStarted(sbd, s, after: mark)
  }

  /// What an earlier resume left beside the session's folder that git doesn't list under a staged folder's name.
  enum Unlisted: String, CaseIterable, Sendable {
    /// The publish ended after it pointed git's record at the session's path and before it renamed the folder.
    case publishBrokeOff
    /// The removal ended after it renamed the folder and before it deleted it.
    case removalBrokeOff
  }

  @Test(arguments: Unlisted.allCases)
  func aStagedFolderThatGitDoesNotListIsRemovedToo(_ left: Unlisted) throws {
    let sbd = try Instance.remoteForRemoval()
    let (s, tip) = try goneSession(sbd)
    let staged = try leaveStagedFolder(sbd, s)
    switch left {
    case .publishBrokeOff:
      let record = "\(s.repo)/.git/worktrees/\((staged as NSString).lastPathComponent)"
      try "\(real((s.cwd as NSString).deletingLastPathComponent))/\((s.cwd as NSString).lastPathComponent)/.git\n"
        .write(toFile: "\(record)/gitdir", atomically: true, encoding: .utf8)
    case .removalBrokeOff:
      try sbd.git(s.repo, "worktree", "remove", "--force", staged)
      try FileManager.default.createDirectory(atPath: "\(staged).rm/sub", withIntermediateDirectories: true)
    }
    let mark = try sbd.lastEventId(s.id)

    let r = try resume(sbd, s)

    #expect(r.status == 0, "\(r.stderr)")
    try expectResumed(sbd, s, after: mark, at: tip)
  }

  /// Two sessions on one branch share the worktree, and the staged folder has the name of the one that made it.
  @Test func aSessionWithTheSameFolderRemovesWhatTheOthersResumeLeft() throws {
    let sbd = try Instance.remoteForRemoval()
    try sbd.makeBoxRepoWithOrigin()
    let first = try sbd.startBoxWorktree(branch: branch)
    let second = try sbd.startBoxWorktree(branch: branch)
    try #require(first.cwd == second.cwd)
    try sbd.commit(first.cwd, "a.txt")
    for s in [first, second] { try sbd.stopOnHost(s.id) }
    let tip = try sbd.git(first.cwd, "rev-parse", "HEAD")
    try FileManager.default.removeItem(atPath: first.cwd)
    _ = try leaveStagedFolder(sbd, first)
    let mark = try sbd.lastEventId(second.id)

    let r = try resume(sbd, second)

    #expect(r.status == 0, "\(r.stderr)")
    try expectResumed(sbd, second, after: mark, at: tip)
    #expect(try stagedFolders(first).isEmpty)
  }

  /// `mkdir -p` of the folder that holds the session's folder would also make the folder of the session above.
  @Test func aResumeDoesNotMakeTheGoneFolderOfASessionAboveIt() throws {
    let sbd = try Instance.remoteForRemoval()
    let (s, tip) = try goneSession(sbd)
    let above = (s.cwd as NSString).deletingLastPathComponent
    let outer = try sbd.id(of: sbd.newOnHost(above, "--prompt", "hello"))
    _ = try sbd.waitFor(outer, "the first reply above", timeout: 30) { $0.lastReply == "Done: hello" }
    try sbd.stopOnHost(outer)
    try FileManager.default.removeItem(atPath: above)
    let before = try repoState(sbd, s.repo)
    let mark = try sbd.lastEventId(s.id)

    let r = try resume(sbd, s)

    #expect(r.status != 0 && r.stderr.contains("is gone too"), "\(r.stderr)")
    #expect(!exists(above))
    #expect(try repoState(sbd, s.repo) == before)
    #expect(try sbd.launchEvents(s.id, after: mark).isEmpty)

    try FileManager.default.createDirectory(atPath: above, withIntermediateDirectories: false)
    let again = try resume(sbd, s)
    #expect(again.status == 0, "\(again.stderr)")
    try expectResumed(sbd, s, after: mark, at: tip)
  }

  /// The count of uncommitted files runs after the worktree is in place. Status 143 is what its timeout gives.
  @Test func aCountOfChangedFilesThatGetsNoAnswerDoesNotFailTheResume() throws {
    let sbd = try Instance.remoteForRemoval()
    let (s, tip) = try goneSession(sbd)
    let mark = try sbd.lastEventId(s.id)
    try sbd.endBoxGit("status --porcelain")

    let r = try resume(sbd, s)

    #expect(sbd.boxGitEnded)
    try sbd.stopEndingBoxGit()
    #expect(r.status == 0, "\(r.stderr)")
    try expectResumed(sbd, s, after: mark, at: tip)
    let recreated = try sbd.events(s.id, after: mark).filter { $0.data["recreated"]?.string == s.cwd }
    #expect(recreated.count == 1)
  }

  /// The branch is pushed, so no other check of `rm --worktree` refuses.
  @Test func nothingElseStartsInOrRemovesTheFolderDuringTheCheckout() throws {
    let sbd = try Instance.remoteForRemoval()
    let (s, tip) = try goneSession(sbd) { try sbd.git($0.cwd, "push", "-q", "origin", branch) }
    let mark = try sbd.lastEventId(s.id)

    let first = try resumeHeldAtCheckout(sbd, s)
    for command in [["open", s.id], ["resume", s.id], ["rm", s.id, "--worktree"]] {
      let r = try sbd.run(command)
      let held = r.stderr.contains("is recreating the worktree") || r.stderr.contains("is starting")
      #expect(r.status != 0 && held, "\(command): \(r.stderr)")
    }
    try sbd.releaseBoxGit()

    let r = first.result()
    #expect(r.status == 0, "\(r.stderr)")
    try expectResumed(sbd, s, after: mark, at: tip)
  }

  @Test func aHostThatDropsDuringTheCheckoutKeepsThePause() throws {
    let sbd = try Instance.remoteForRemoval(config: Instance.shortHostWait)
    try sbd.connectHost()
    let (s, tip) = try goneSession(sbd, paused: true)
    let mark = try sbd.lastEventId(s.id)

    let first = try resumeHeldAtCheckout(sbd, s)
    try sbd.dropLinkAndRefuse(sshError)
    let r = first.result()

    #expect(r.status != 0 && r.stderr.contains("mini is not connected"), "\(r.stderr)")
    #expect(try sbd.get(s.id).pause != nil)
    try expectNothingStarted(sbd, s, after: mark)
    try sbd.releaseBoxGit()
    try sbd.waitFor("the lost git to end", timeout: 30) {
      let listed = try sbd.git(s.repo, "worktree", "list", "--porcelain")
      return listed.contains(".sb-\(s.id)-") && !listed.contains("locked")
    }
    try sbd.restoreLink()
    let again = try resume(sbd, s)
    #expect(again.status == 0, "\(again.stderr)")
    try expectResumed(sbd, s, after: mark, at: tip)
  }

  /// The blob of one file is missing, so git fails in the middle of the checkout.
  @Test func aCheckoutThatFailsLeavesNothingAndTheNextResumeMakesTheFolder() throws {
    let sbd = try Instance.remoteForRemoval()
    let (s, tip) = try goneSession(sbd)
    let blob = try sbd.git(s.repo, "rev-parse", "\(tip):a.txt")
    let object = "\(s.repo)/.git/objects/\(blob.prefix(2))/\(blob.dropFirst(2))"
    try FileManager.default.moveItem(atPath: object, toPath: object + ".away")
    let mark = try sbd.lastEventId(s.id)
    let before = try sbd.git(s.repo, "worktree", "list", "--porcelain")

    let r = try resume(sbd, s)

    #expect(r.status != 0 && r.stderr.contains("can't recreate it: git worktree add"), "\(r.stderr)")
    try expectNothingStarted(sbd, s, after: mark)
    #expect(try stagedFolders(s).isEmpty)
    #expect(try sbd.git(s.repo, "worktree", "list", "--porcelain") == before)
    try FileManager.default.moveItem(atPath: object + ".away", toPath: object)
    let again = try resume(sbd, s)
    #expect(again.status == 0, "\(again.stderr)")
    try expectResumed(sbd, s, after: mark, at: tip)
  }

  /// A `post-checkout` hook makes the session's folder just before sbd would move the new worktree there.
  @Test func aFolderThatAppearsDuringTheCheckoutStaysAsItIs() throws {
    let sbd = try Instance.remoteForRemoval()
    let (s, _) = try goneSession(sbd) { s in
      try writeScript(
        "\(s.repo)/.git/hooks/post-checkout", "/bin/mkdir -p '\(s.cwd)' && echo mine >'\(s.cwd)/mine.txt'")
    }
    let mark = try sbd.lastEventId(s.id)

    let r = try resume(sbd, s)

    #expect(r.status != 0 && r.stderr.contains("exists now"), "\(r.stderr)")
    #expect(try sbd.launchEvents(s.id, after: mark).isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: s.cwd) == ["mine.txt"])
    #expect(try stagedFolders(s).isEmpty)
  }

  // MARK: Refusals

  /// A state of the repository in which sbd can't use the folder's branch.
  enum Fault: String, CaseIterable, Sendable {
    case branchElsewhere, rebasedElsewhere, bisectedElsewhere, unreadableRebase, pruned, locked, detached, branchGone

    var text: String {
      switch self {
      case .branchElsewhere, .rebasedElsewhere, .bisectedElsewhere: "is in use in"
      case .unreadableRebase: "can't read"
      case .pruned: "git has no record of it"
      case .locked: "locked"
      case .detached: "no branch"
      case .branchGone: "is no longer in"
      }
    }
  }

  /// Root reads every file, so the unreadable one needs another user.
  @Test(arguments: Fault.allCases.filter { $0 != .unreadableRebase || getuid() != 0 })
  func aBranchThatSbdCannotUseChangesNothingAndNamesTheReason(_ fault: Fault) throws {
    let sbd = try Instance.remoteForRemoval()
    let (s, _) = try goneSession(sbd) { s in
      if fault == .detached { try sbd.git(s.cwd, "checkout", "-q", "--detach") }
    }
    let other = "\(sbd.boxHome)/other"
    switch fault {
    case .branchElsewhere: try sbd.git(s.repo, "worktree", "add", "-q", "-f", other, branch)
    case .rebasedElsewhere, .unreadableRebase:
      try sbd.git(s.repo, "worktree", "add", "-q", "--detach", other)
      let state = "\(s.repo)/.git/worktrees/other/rebase-merge"
      try FileManager.default.createDirectory(atPath: state, withIntermediateDirectories: false)
      try "refs/heads/\(branch)\n".write(toFile: "\(state)/head-name", atomically: true, encoding: .utf8)
      if fault == .unreadableRebase { chmod("\(state)/head-name", 0) }
    case .bisectedElsewhere:
      try sbd.git(s.repo, "worktree", "add", "-q", "-f", other, branch)
      try sbd.git(other, "bisect", "start")
      try sbd.git(other, "checkout", "-q", "--detach")
    case .pruned: try sbd.git(s.repo, "worktree", "prune")
    case .locked: try sbd.git(s.repo, "worktree", "lock", s.cwd)
    case .branchGone: try sbd.git(s.repo, "update-ref", "-d", "refs/heads/\(branch)")
    case .detached: break
    }
    let before = try repoState(sbd, s.repo)
    let mark = try sbd.lastEventId(s.id)

    let r = try resume(sbd, s)

    #expect(r.status != 0 && r.stderr.contains(fault.text), "\(r.stderr)")
    try expectNothingStarted(sbd, s, after: mark)
    #expect(try repoState(sbd, s.repo) == before)
    #expect(try stagedFolders(s).isEmpty)
    #expect(try sbd.macCalls(for: s).isEmpty)
  }

  /// The other worktree takes the branch after sbd's first check. git's own check doesn't run with `-f`.
  @Test func aBranchThatAnotherWorktreeTakesDuringTheCheckoutIsRefused() throws {
    let sbd = try Instance.remoteForRemoval()
    let (s, _) = try goneSession(sbd)
    let other = "\(sbd.boxHome)/other"
    let mark = try sbd.lastEventId(s.id)

    let first = try resumeHeldAtCheckout(sbd, s)
    try sbd.git(s.repo, "worktree", "add", "-q", "-f", other, branch)
    try sbd.releaseBoxGit()
    let r = first.result()

    #expect(r.status != 0 && r.stderr.contains("is in use in"), "\(r.stderr)")
    try expectNothingStarted(sbd, s, after: mark)
    #expect(try stagedFolders(s).isEmpty)
    #expect(try sbd.git(other, "symbolic-ref", "--short", "HEAD") == branch)
  }

  /// With a branch's name, git makes the branch from the remote's copy when the branch is gone. The remote's copy lacks
  /// the session's last commit.
  @Test func aBranchThatGoesAwayDuringTheCheckoutIsNotMadeFromTheRemotesCopy() throws {
    let sbd = try Instance.remoteForRemoval()
    let (s, _) = try goneSession(sbd) { s in
      try sbd.git(s.cwd, "push", "-q", "origin", branch)
      try sbd.commit(s.cwd, "b.txt")
    }
    let mark = try sbd.lastEventId(s.id)

    let first = try resumeHeldAtCheckout(sbd, s)
    try sbd.git(s.repo, "update-ref", "-d", "refs/heads/\(branch)")
    let before = try repoState(sbd, s.repo)
    try sbd.releaseBoxGit()
    let r = first.result()

    #expect(r.status != 0 && r.stderr.contains("is no longer in"), "\(r.stderr)")
    #expect(try repoState(sbd, s.repo) == before)
    try expectNothingStarted(sbd, s, after: mark)
    #expect(try stagedFolders(s).isEmpty)
  }

  /// git checks the commit out with no branch, and sbd sets the branch after that. A hook that moved HEAD in between
  /// must not end up on the branch.
  @Test func aHookThatMovesHeadIsRefused() throws {
    let sbd = try Instance.remoteForRemoval()
    let (s, _) = try goneSession(sbd) { s in
      try writeScript(
        "\(s.repo)/.git/hooks/post-checkout",
        "git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m hook")
    }
    let before = try sbd.git(s.repo, "for-each-ref")
    let mark = try sbd.lastEventId(s.id)

    let r = try resume(sbd, s)

    #expect(r.status != 0 && r.stderr.contains("HEAD changed"), "\(r.stderr)")
    #expect(try sbd.git(s.repo, "for-each-ref") == before)
    try expectNothingStarted(sbd, s, after: mark)
    #expect(try stagedFolders(s).isEmpty)
  }

  @Test func aClaudeThatStillRunsInTheDeletedFolderIsRefused() throws {
    let sbd = try Instance.remoteForRemoval()
    try sbd.makeBoxRepoWithOrigin()
    let s = try sbd.startBoxWorktree(branch: branch)
    try FileManager.default.removeItem(atPath: s.cwd)
    let mark = try sbd.lastEventId(s.id)

    let r = try resume(sbd, s)

    #expect(r.status != 0 && r.stderr.contains("sb stop \(s.id)"), "\(r.stderr)")
    try expectNothingStarted(sbd, s, after: mark)
    #expect(try stagedFolders(s).isEmpty)
  }
}
