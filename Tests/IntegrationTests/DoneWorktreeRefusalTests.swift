import Foundation
import SwitchboardCore
import Testing

/// A git operation that stops halfway in the worktree and leaves `git status --porcelain` empty, so only the state in
/// the worktree's git folder shows it.
struct HalfDoneOperation: Sendable, CustomTestStringConvertible {
  let testDescription: String
  /// What the reason names: the operation's files in git's folder, or the operation.
  let words: [String]
  let abort: [String]
  let start: @Sendable (Instance, String, SessionSummary) throws -> Void

  static let all: [HalfDoneOperation] = [
    HalfDoneOperation(
      testDescription: "merge", words: ["MERGE_HEAD", "MERGE_MODE", "MERGE_MSG", "merge in progress"],
      abort: ["merge", "--abort"]
    ) { sbd, repo, s in
      try git(s, ["merge", "-q", "-s", "ours", "--no-ff", "--no-commit", try emptyCommit(repo)])
    },
    HalfDoneOperation(
      testDescription: "cherry-pick", words: ["CHERRY_PICK_HEAD", "MERGE_MSG", "cherry-pick"],
      abort: ["cherry-pick", "--abort"]
    ) { sbd, repo, s in
      _ = try? git(s, ["cherry-pick", try emptyCommit(repo)])
    },
    HalfDoneOperation(
      testDescription: "revert", words: ["REVERT_HEAD", "MERGE_MSG", "revert"], abort: ["revert", "--abort"]
    ) { sbd, _, s in
      try Repos.commit(s.cwd, "empty")
      try sbd.push(s)
      try git(s, ["revert", "--no-commit", "HEAD"])
    },
    HalfDoneOperation(testDescription: "am", words: ["rebase-apply", "git am"], abort: ["am", "--abort"]) {
      sbd, _, s in
      let patch = "\(sbd.home.path)/unappliable.patch"
      try """
      From: t <t@t>
      Subject: [PATCH] x

      ---
      diff --git a/none.txt b/none.txt
      --- a/none.txt
      +++ b/none.txt
      @@ -1 +1 @@
      -a
      +b

      """.write(toFile: patch, atomically: true, encoding: .utf8)
      _ = try? git(s, ["am", patch])
    },
    HalfDoneOperation(testDescription: "bisect", words: ["BISECT_", "bisect"], abort: ["bisect", "reset"]) {
      _, _, s in
      try git(s, ["bisect", "start"])
    },
    HalfDoneOperation(testDescription: "rebase", words: ["rebase"], abort: ["rebase", "--abort"]) { _, _, s in
      _ = try? git(s, ["rebase", "-q", "--exec", "false", "HEAD~1"])
    },
  ]

  /// The files that each operation leaves in the worktree's git folder, of which one must be there.
  static let stateFiles = [
    "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-apply", "BISECT_START", "rebase-merge",
  ]

  @discardableResult
  static func git(_ s: SessionSummary, _ args: [String]) throws -> String {
    try Repos.git(s.cwd, Repos.identity + args)
  }

  /// A commit on top of main that changes no file and that no branch holds.
  private static func emptyCommit(_ repo: String) throws -> String {
    try Repos.git(repo, Repos.identity + ["commit-tree", "main^{tree}", "-p", "main", "-m", "side"])
  }
}

/// What sbd refuses to remove when a session is marked Done. Each test breaks one condition on a worktree that sbd
/// would otherwise remove. It expects every file, git's record, and claude to stay, and the reason in
/// `sb get --json`.
@Suite(.blocking(timeLimit: .seconds(180))) struct DoneWorktreeRefusalTests {
  /// A pushed session in a new sbd that removes worktrees at once.
  private func removable(config: [String: JSON] = [:]) throws -> (Instance, String, SessionSummary) {
    let sbd = try Instance.removingDoneWorktrees(config: config)
    let repo = try sbd.repoWithOrigin()
    return (sbd, repo, try sbd.pushedSession(repo))
  }

  // MARK: Files that git tracks or sees

  @Test(arguments: ["staged", "unstaged", "untracked"])
  func aChangedFileKeepsTheWorktree(_ kind: String) throws {
    let (sbd, repo, s) = try removable()
    try write("mine", to: "\(s.cwd)/\(kind == "unstaged" ? workFile : "new.txt")")
    if kind == "staged" { try sbd.git(s.cwd, "add", "new.txt") }

    try sbd.expectDoneKeeps(repo, s, because: ["uncommitted"]) {
      try sbd.git(s.cwd, "reset", "-q", "--hard")
      try sbd.git(s.cwd, "clean", "-fdq")
    }
  }

  /// git reports no change in a file with such a flag, so the flag alone keeps the worktree.
  @Test(arguments: ["assume-unchanged", "skip-worktree"])
  func aFileThatGitStatusSkipsKeepsTheWorktree(_ flag: String) throws {
    let (sbd, repo, s) = try removable()
    try sbd.git(s.cwd, "update-index", "--\(flag)", workFile)

    try sbd.expectDoneKeeps(repo, s, because: ["git status skips"]) {
      try sbd.git(s.cwd, "update-index", "--no-\(flag)", workFile)
    }
  }

  /// The filter drops the secret before git compares the file, so git status is clean and no commit has the line.
  @Test func aFileThatAGitFilterRewritesKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    try sbd.git(repo, "config", "filter.strip.clean", "sed '/secret/d'")
    try write("*.nb filter=strip\n", to: "\(s.cwd)/.gitattributes")
    try write("kept\nsecret\n", to: "\(s.cwd)/a.nb")
    try sbd.git(s.cwd, "add", ".")
    try Repos.git(s.cwd, Repos.identity + ["commit", "-q", "-m", "filtered"])
    try sbd.push(s)
    try #require(try sbd.git(s.cwd, "show", "HEAD:a.nb") == "kept")
    try #require(try sbd.git(s.cwd, "status", "--porcelain") == "")

    try sbd.expectDoneKeeps(repo, s, because: ["a.nb"])
  }

  /// git ignores the text between `$Id:` and `$`.
  @Test func anEditThatTheIdentAttributeHidesKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    try write("*.id ident\n", to: "\(s.cwd)/.gitattributes")
    try write("$Id$\n", to: "\(s.cwd)/a.id")
    try sbd.git(s.cwd, "add", ".")
    try Repos.git(s.cwd, Repos.identity + ["commit", "-q", "-m", "ident"])
    try sbd.push(s)
    try write("$Id: mine $\n", to: "\(s.cwd)/a.id")
    try sbd.git(s.cwd, "add", "a.id")
    try #require(try sbd.git(s.cwd, "status", "--porcelain") == "")

    try sbd.expectDoneKeeps(repo, s, because: ["a.id"])
  }

  /// A resume would give the entry the mode of a new checkout, and more users could read it then.
  @Test(arguments: [
    ("tool/run.sh", 0o700), ("tool/run.sh", 0o744), ("tool/run.sh", 0o640), ("tool", 0o711), ("tool", 0o750),
  ])
  func aTrackedEntryThatIsMorePrivateThanGitMakesItKeepsTheWorktree(_ path: String, _ mode: Int) throws {
    let (sbd, repo, s) = try removable()
    let setMode = { (mode: Int, path: String) in
      try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: "\(s.cwd)/\(path)")
    }
    let isExecutable = mode != 0o640
    try write("#!/bin/sh\n", to: "\(s.cwd)/tool/run.sh")
    try setMode(isExecutable ? 0o755 : 0o644, "tool/run.sh")
    try sbd.git(s.cwd, "add", ".")
    try Repos.git(s.cwd, Repos.identity + ["commit", "-q", "-m", "tool"])
    try sbd.push(s)
    // The group and others can do all that git's own mode lets them do, so this file does not keep the worktree.
    try setMode(0o664, workFile)
    try setMode(mode, path)
    try #require(try sbd.git(s.cwd, "status", "--porcelain") == "")

    try sbd.expectDoneKeeps(repo, s, because: ["\(path) "]) {
      try setMode(path == "tool" || isExecutable ? 0o755 : 0o644, path)
    }
  }

  /// Each setting makes git status miss a change that the file has.
  @Test(arguments: ["core.fileMode", "core.trustctime"])
  func aGitSettingThatHidesAChangeKeepsTheWorktree(_ setting: String) throws {
    let (sbd, repo, s) = try removable()
    let file = "\(s.cwd)/\(workFile)"
    try sbd.git(repo, "config", setting, "false")
    if setting == "core.fileMode" {
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file)
    } else {
      try sbd.git(repo, "config", "core.checkStat", "minimal")
      // git trusts no time as new as its index, so the file and the index get older times first.
      let old = Date(timeIntervalSinceNow: -3600)
      try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file)
      try sbd.git(s.cwd, "update-index", "--refresh")
      // git compares the time of a file's last change in whole seconds.
      sleep(2)
      let text = try String(contentsOfFile: file, encoding: .utf8)
      let handle = try #require(FileHandle(forWritingAtPath: file))
      try handle.write(contentsOf: Data(String(repeating: "X", count: text.utf8.count).utf8))
      try handle.close()
      try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file)
    }
    try #require(try sbd.git(s.cwd, "status", "--porcelain") == "")

    try sbd.expectDoneKeeps(repo, s, because: ["uncommitted"])
  }

  /// git status starts git's own file watcher when the setting is on. The watcher would then use the folder.
  @Test func gitsFileWatcherDoesNotStartInTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    try sbd.git(repo, "config", "core.fsmonitor", "true")
    defer { _ = try? runCommand("/usr/bin/git", ["-C", s.cwd, "fsmonitor--daemon", "stop"]) }

    try sbd.sb("done", s.id)

    try sbd.expectDoneRemoved(repo, s, at: try sbd.git(repo, "rev-parse", "refs/heads/haacked/feature"))
  }

  /// git keeps the watcher's folder after the watcher stops.
  @Test func whatAStoppedFileWatcherLeftDoesNotKeepTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    let tip = try sbd.tip(s)
    try FileManager.default.createDirectory(
      atPath: "\(try sbd.gitFolder(s))/fsmonitor--daemon/cookies", withIntermediateDirectories: true)

    try sbd.sb("done", s.id)

    try sbd.expectDoneRemoved(repo, s, at: tip)
  }

  /// The rule must see the files in the folder that git's watcher makes for itself.
  @Test func aFileWithTextInTheFileWatchersFolderKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    let file = "\(try sbd.gitFolder(s))/fsmonitor--daemon/cookies/notes.txt"
    try write("mine", to: file)

    try sbd.expectDoneKeeps(repo, s, because: ["fsmonitor--daemon"]) {
      try FileManager.default.removeItem(atPath: file)
    }
  }

  // Not every git for Linux has the file watcher.
  #if os(macOS)
    /// Turns git's file watcher on and has git status start it. It returns the watcher's socket.
    private func startFileWatcher(_ sbd: Instance, _ repo: String, _ s: SessionSummary) throws -> String {
      let socket = "\(try sbd.gitFolder(s))/fsmonitor--daemon.ipc"
      try sbd.git(repo, "config", "core.fsmonitor", "true")
      try sbd.git(s.cwd, "status")
      try sbd.waitFor("git's file watcher") { itemExists(at: socket) }
      return socket
    }

    private func stopFileWatcher(_ s: SessionSummary) {
      _ = try? runCommand("/usr/bin/git", ["-C", s.cwd, "fsmonitor--daemon", "stop"])
    }

    @Test func aRunningFileWatcherDoesNotKeepTheWorktree() throws {
      let (sbd, repo, s) = try removable()
      let tip = try sbd.tip(s)
      defer { stopFileWatcher(s) }
      _ = try startFileWatcher(sbd, repo, s)

      try sbd.sb("done", s.id)

      try sbd.expectDoneRemoved(repo, s, at: tip)
      try sbd.expectResumeWorks(s, at: tip)
    }

    /// Any git status starts the watcher, such as the one of sbd's own poll.
    @Test func aFileWatcherThatStartsWhileClaudeExitsDoesNotKeepTheWorktree() throws {
      let (sbd, repo, s) = try removable()
      let tip = try sbd.tip(s)
      let stopping = "\(sbd.home.path)/claude-stops"
      for prompt in ["linger 3", "onterm \(stopping)"] {
        let reply = prompt.hasPrefix("linger") ? "I'll linger 3 s when I stop." : "I'll write \(stopping) when I stop."
        try sbd.sb("send", s.id, prompt)
        try sbd.waitFor(s.id, "the reply to \(prompt)") { $0.lastReply == reply }
      }
      defer { stopFileWatcher(s) }

      try sbd.sb("done", s.id)
      try sbd.waitFor("claude to stop", timeout: 30) { itemExists(at: stopping) }
      _ = try startFileWatcher(sbd, repo, s)

      try sbd.expectDoneRemoved(repo, s, at: tip)
    }

    /// sbd stops the watcher only when nothing else is in the way, because the worktree and claude stay here.
    @Test func aFileWatcherKeepsRunningWhenAnotherProcessKeepsTheWorktree() throws {
      let (sbd, repo, s) = try removable()
      let strays = Strays(sbd)
      defer { strays.killAll() }
      defer { stopFileWatcher(s) }
      let socket = try startFileWatcher(sbd, repo, s)
      let watcher = try #require(try FileManager.default.attributesOfItem(atPath: socket)[.systemFileNumber] as? Int)
      let pid = try holdFolder(strays, s.cwd)

      try sbd.sb("done", s.id)

      try sbd.waitForDoneWorktreeReason(s.id, "\(pid)")
      try sbd.waitForDoneWorktree(s.id, "kept")
      let after = try FileManager.default.attributesOfItem(atPath: socket)[.systemFileNumber] as? Int
      #expect(after == watcher, "sbd stopped git's file watcher")
    }
  #endif

  // MARK: What git status leaves out

  #if os(Linux)
    static let gitEntries = ["a repository", "a file", "an empty folder"]
  #else
    static let gitEntries = ["a repository", "a file", "a repository named .GIT", "an empty folder"]
  #endif

  /// git status names no `.git` entry, so it is clean for each of these. It leaves out `.GIT` only where
  /// `core.ignorecase` is on, as `git init` sets it on a Mac.
  @Test(arguments: gitEntries)
  func aGitEntryInAFolderWithTrackedFilesKeepsTheWorktree(_ kind: String) throws {
    let (sbd, repo, s) = try removable()
    let folder = "\(s.cwd)/library"
    try write("x", to: "\(folder)/tracked.txt")
    try sbd.git(s.cwd, "add", ".")
    try Repos.git(s.cwd, Repos.identity + ["commit", "-q", "-m", "library"])
    try sbd.push(s)
    let name = kind == "a repository named .GIT" ? ".GIT" : ".git"
    switch kind {
    case "a file": try write("mine", to: "\(folder)/.git")
    case "an empty folder":
      try FileManager.default.createDirectory(atPath: "\(folder)/.git", withIntermediateDirectories: false)
    default:
      try sbd.git(folder, "init", "-q")
      try Repos.commit(folder, "only here")
      if name == ".GIT" {
        try FileManager.default.moveItem(atPath: "\(folder)/.git", toPath: "\(folder)/moved")
        try FileManager.default.moveItem(atPath: "\(folder)/moved", toPath: "\(folder)/.GIT")
      }
    }
    try #require(try sbd.git(s.cwd, "status", "--porcelain") == "")

    try sbd.expectDoneKeeps(repo, s, because: ["library/\(name)"]) {
      try FileManager.default.removeItem(atPath: "\(folder)/\(name)")
    }
  }

  /// git status exits 0 for a folder that it can't open, and for one that it doesn't open.
  @Test(arguments: ["secret", "node_modules/secret", "node_modules/secret.txt"])
  func anEntryThatCannotBeReadKeepsTheWorktree(_ path: String) throws {
    let (sbd, repo, s) = try removable()
    try sbd.ignore("node_modules", in: repo)
    let entry = "\(s.cwd)/\(path)"
    try write("mine", to: path.hasSuffix(".txt") ? entry : "\(entry)/mine.txt")
    let claude = try sbd.waitForClaudePid(s.id)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: entry)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entry) }
    try #require(try sbd.git(s.cwd, "status", "--porcelain") == "")

    try sbd.sb("done", s.id)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains(path), Comment(rawValue: reason))
    #expect(itemExists(at: entry))
    #expect(Processes.exists(claude), "sbd ended claude")
  }

  // MARK: Commits

  @Test func aCommitOnNoRemoteKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    try sbd.commit(s.cwd, "local.txt")

    try sbd.expectDoneKeeps(repo, s, because: ["remote", "pushed"]) { try sbd.push(s) }
  }

  /// The local branch holds the commit, so a check that counts local branches would pass it.
  @Test func aCommitMadeAfterTheMergedPRsHeadKeepsTheWorktree() throws {
    let m = try MergedPRRepo(config: doneWorktreesOn)
    let s = try m.merged(.breaker)
    try m.pollUntilDone(s)
    try m.sbd.commit(s.cwd, "after-the-merge.txt")

    try m.sbd.expectDoneKeeps(m.repo, s, because: ["remote", "pushed", "merged PR"]) {
      try m.sbd.git(s.cwd, "reset", "-q", "--hard", "HEAD~1")
    }
  }

  @Test func aPRThatClosedWithoutAMergeKeepsItsCommits() throws {
    let m = try MergedPRRepo(config: doneWorktreesOn)
    let s = try m.finished(.breaker, state: "CLOSED")
    try m.sbd.poll(all: true)
    try m.sbd.waitFor(s.id, "the closed PR") { $0.pr?.state == .closed }

    try m.sbd.expectDoneKeeps(m.repo, s, because: ["remote", "pushed", "without merging"]) { try m.sbd.push(s) }
  }

  /// No branch, remote, or tag has the commit. git deletes the log that names it when it removes the worktree.
  @Test func aCommitThatOnlyTheHeadLogNamesKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    try sbd.git(s.cwd, "checkout", "-q", "--detach")
    let lost = try Repos.commit(s.cwd, "made without a branch")
    try sbd.git(s.cwd, "checkout", "-q", "haacked/feature")

    try sbd.expectDoneKeeps(repo, s, because: [String(lost.prefix(7))]) { try sbd.git(repo, "branch", "saved", lost) }
  }

  /// The first rebase made a commit on top of `first`, and only the branch's log and HEAD's still name `first`.
  @Test func aCommitBelowOneOfAnEarlierRebaseDoesNotKeepTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    for (file, message) in [("a", "first"), ("b", "second"), ("c", "third"), ("d", "fixup! second")] {
      try write(message, to: "\(s.cwd)/\(file)")
      try sbd.git(s.cwd, "add", file)
      try Repos.git(s.cwd, Repos.identity + ["commit", "-q", "-m", message])
    }
    let rebase = { (args: [String]) in
      try Repos.git(s.cwd, Repos.identity + ["-c", "sequence.editor=true", "-c", "core.editor=true", "rebase"] + args)
    }
    _ = try rebase(["-q", "-i", "--autosquash", "HEAD~4"])
    _ = try rebase(["-q", "--onto", "main", "HEAD~3"])
    try sbd.push(s)
    let tip = try sbd.tip(s)

    try sbd.sb("done", s.id)

    try sbd.expectDoneRemoved(repo, s, at: tip)
  }

  /// The user rebased a temporary branch, left it, and deleted it, so no ref and no other log has the result.
  @Test func theResultOfARebaseWhoseBranchIsGoneKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    try sbd.git(s.cwd, "switch", "-q", "-c", "temporary", "main")
    try sbd.commit(s.cwd, "more.txt")
    try sbd.git(repo, "branch", "original", "temporary")
    try Repos.git(s.cwd, Repos.identity + ["rebase", "-q", "haacked/feature"])
    let lost = try sbd.tip(s)
    try sbd.git(s.cwd, "switch", "-q", "haacked/feature")
    try sbd.git(s.cwd, "branch", "-q", "-D", "temporary")

    try sbd.expectDoneKeeps(repo, s, because: [String(lost.prefix(7))]) { try sbd.git(repo, "branch", "saved", lost) }
  }

  /// Without the log, nothing shows whether the worktree held a commit that no branch has.
  @Test func aMissingHeadLogKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    try FileManager.default.removeItem(atPath: "\(try sbd.gitFolder(s))/logs/HEAD")

    try sbd.expectDoneKeeps(repo, s, because: ["log"])
  }

  // MARK: The branch

  @Test func aDetachedHeadKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    try sbd.git(s.cwd, "checkout", "-q", "--detach")

    try sbd.expectDoneKeeps(repo, s, because: ["detached", "no branch"]) {
      try sbd.git(s.cwd, "checkout", "-q", "haacked/feature")
    }
  }

  /// A resume can't check out a branch that another worktree uses. git lists a worktree that rebases or bisects the
  /// branch as detached.
  @Test(arguments: ["checks it out", "rebases it", "bisects it"])
  func aBranchThatAnotherWorktreeUsesKeepsTheWorktree(_ use: String) throws {
    let (sbd, repo, s) = try removable()
    let other = "\(sbd.home.path)/other-tree"
    try sbd.git(repo, "worktree", "add", "-q", "-f", other, "haacked/feature")
    if use == "rebases it" {
      _ = try? Repos.git(other, Repos.identity + ["rebase", "-q", "--exec", "false", "HEAD~1"])
    } else if use == "bisects it" {
      try sbd.git(other, "bisect", "start")
      try sbd.git(other, "checkout", "-q", "--detach")
    }
    let detached = try sbd.git(other, "rev-parse", "--abbrev-ref", "HEAD") == "HEAD"
    try #require(detached == (use != "checks it out"))

    try sbd.expectDoneKeeps(repo, s, because: ["/other-tree"]) {
      try sbd.git(repo, "worktree", "remove", "--force", other)
    }
  }

  // MARK: The worktree's git folder

  @Test(arguments: HalfDoneOperation.all)
  func anOperationInProgressKeepsTheWorktree(_ operation: HalfDoneOperation) throws {
    let (sbd, repo, s) = try removable()
    try operation.start(sbd, repo, s)
    try #require(try sbd.git(s.cwd, "status", "--porcelain") == "")
    let admin = try sbd.gitFolder(s)
    try #require(HalfDoneOperation.stateFiles.contains { itemExists(at: "\(admin)/\($0)") })

    try sbd.expectDoneKeeps(repo, s, because: operation.words) {
      try HalfDoneOperation.git(s, operation.abort)
    }
  }

  /// A lock file shows that a git command runs in the worktree, or that one died there.
  @Test(arguments: ["index.lock", "HEAD.lock"])
  func aLockFileInTheGitFolderKeepsTheWorktree(_ name: String) throws {
    let (sbd, repo, s) = try removable()
    let lock = "\(try sbd.gitFolder(s))/\(name)"
    try write("", to: lock)

    try sbd.expectDoneKeeps(repo, s, because: [name]) { try FileManager.default.removeItem(atPath: lock) }
  }

  @Test(arguments: ["config.worktree", "tool-state/notes.txt"])
  func anEntryThatSbdDoesNotKnowInTheGitFolderKeepsTheWorktree(_ path: String) throws {
    let (sbd, repo, s) = try removable()
    let entry = try #require(path.split(separator: "/").first.map(String.init))
    let admin = try sbd.gitFolder(s)
    try write("[a]\n\tb = c\n", to: "\(admin)/\(path)")

    try sbd.expectDoneKeeps(repo, s, because: [entry]) {
      try FileManager.default.removeItem(atPath: "\(admin)/\(entry)")
    }
  }

  /// git keeps these refs in the worktree's own folder, so they go with it.
  @Test(arguments: ["worktree", "bisect", "rewritten"])
  func aRefOfTheWorktreesOwnKeepsTheWorktree(_ space: String) throws {
    let (sbd, repo, s) = try removable()
    try sbd.git(s.cwd, "update-ref", "refs/\(space)/mine", "HEAD")
    let refs = "\(try sbd.gitFolder(s))/refs"
    try #require(itemExists(at: "\(refs)/\(space)/mine"))

    try sbd.expectDoneKeeps(repo, s, because: ["refs/\(space)", "refs"]) {
      try FileManager.default.removeItem(atPath: "\(refs)/\(space)")
    }
  }

  /// `recreateTarget` ignores the lock when it assumes that git has no record of the worktree.
  @Test(arguments: [nil, supacodeLock] as [String?])
  func aLockedWorktreeStays(_ reason: String?) throws {
    let (sbd, repo, s) = try removable()
    try Repos.git(repo, ["worktree", "lock"] + (reason.map { ["--reason", $0] } ?? []) + [s.cwd])

    try sbd.expectDoneKeeps(repo, s, because: ["lock"]) { try sbd.git(repo, "worktree", "unlock", s.cwd) }
  }

  // MARK: Other checkouts inside the folder

  /// The submodule's folder is empty, as before `git submodule update`, so git status is clean.
  @Test func aGitlinkInTheIndexKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    let commit = try sbd.git(repo, "rev-parse", "main")
    try sbd.git(s.cwd, "update-index", "--add", "--cacheinfo", "160000,\(commit),sub")
    try Repos.git(s.cwd, Repos.identity + ["commit", "-q", "-m", "submodule"])
    try sbd.push(s)
    try FileManager.default.createDirectory(atPath: "\(s.cwd)/sub", withIntermediateDirectories: false)
    try #require(try sbd.git(s.cwd, "status", "--porcelain") == "")

    try sbd.expectDoneKeeps(repo, s, because: ["submodule"])
  }

  /// `git status` starts another git in a submodule, which runs the command that the submodule's config names.
  @Test func aCommandThatASubmodulesConfigNamesNeverRuns() throws {
    let (sbd, repo, s) = try removable()
    let (sub, marker) = ("\(s.cwd)/sub", "\(sbd.home.path)/filter-ran")
    try sbd.git(sbd.home.path, "clone", "-q", "-b", "haacked/feature", "\(sbd.home.path)/origin.git", sub)
    try sbd.git(s.cwd, "add", "sub")
    try Repos.git(s.cwd, Repos.identity + ["commit", "-q", "-m", "submodule"])
    try sbd.push(s)
    let attributes = try sbd.git(sub, "rev-parse", "--git-path", "info/attributes")
    try write("* filter=dep\n", to: "\(sub)/\(attributes)")
    try sbd.git(sub, "config", "filter.dep.clean", "touch '\(marker)'; cat")
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: "\(sub)/\(workFile)")

    try sbd.expectDoneKeeps(repo, s, because: ["submodule"])

    #expect(!itemExists(at: marker))
    try sbd.git(s.cwd, "status")
    #expect(itemExists(at: marker), "git no longer starts another git in a submodule")
  }

  @Test func aSubmodulesRepositoryInTheGitFolderKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    let modules = "\(try sbd.gitFolder(s))/modules"
    try sbd.git(sbd.home.path, "init", "-q", "--bare", "\(modules)/sub")

    try sbd.expectDoneKeeps(repo, s, because: ["submodule", "modules"]) {
      try FileManager.default.removeItem(atPath: modules)
    }
  }

  /// The other worktree is clean and pushed. git ignores its folder.
  @Test func anotherWorktreeInsideTheFolderKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    try sbd.ignore("node_modules", in: repo)
    let inner = "\(s.cwd)/node_modules/inner"
    try sbd.git(repo, "worktree", "add", "-q", "-b", "haacked/inner", inner, "main")
    try #require(try sbd.git(s.cwd, "status", "--porcelain") == "")

    try sbd.expectDoneKeeps(repo, s, because: ["node_modules/inner"]) {
      try sbd.git(repo, "worktree", "remove", inner)
    }
  }

  @Test(arguments: ["a bare repository", "a folder git can't read"])
  func aRepositoryThatSbdCannotCheckInARebuildableFolderKeepsTheWorktree(_ kind: String) throws {
    let (sbd, repo, s) = try removable()
    try sbd.ignore("node_modules", in: repo)
    let dependency = "\(s.cwd)/node_modules/dep"
    if kind == "a bare repository" {
      try sbd.git(sbd.home.path, "init", "-q", "--bare", dependency)
    } else {
      try write("gitdir: /nowhere", to: "\(dependency)/.git")
    }

    try sbd.expectDoneKeeps(repo, s, because: ["node_modules/dep"]) {
      try FileManager.default.removeItem(atPath: dependency)
    }
  }

  /// Such a path names nothing once the folder is set aside, so git could not check it there.
  @Test func aRelativePathToTheGitFolderKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    let file = "\(s.cwd)/.git"
    let full = try String(contentsOfFile: file, encoding: .utf8)
    let ups = String(repeating: "../", count: real(s.cwd).split(separator: "/").count)
    try write("gitdir: \(ups)\(real(try sbd.gitFolder(s)).dropFirst())\n", to: file)
    try #require(try sbd.git(s.cwd, "status", "--porcelain") == "")

    try sbd.expectDoneKeeps(repo, s, because: [".git file"]) { try write(full, to: file) }
  }

  // MARK: Ignored files

  /// The keep rule may be the part of the section that sbd can't read.
  @Test func aReclaimSectionThatCannotBeReadKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable(config: ["reclaim": ["keep": "node_modules"]])
    try sbd.ignore("node_modules", in: repo)
    try write("mine", to: "\(s.cwd)/node_modules/patched/index.js")

    try sbd.expectDoneKeeps(repo, s, because: [sbd.home.config])
  }

  /// git lists an ignored path where sbd finds nothing. sbd can't tell which file git means, so it keeps the worktree.
  @Test func anIgnoredPathThatIsNotThereKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    sbd.stopSbd()
    try sbd.putBeforeGit(
      """
      case "$*" in *--ignored=matching*)
        [ -e '\(sbd.gate("list-extra"))' ] && { /usr/bin/git "$@" && printf '!! gone.local\\0'; exit; };;
      esac
      """)
    try sbd.startSbd()
    sbd.hold("list-extra")

    try sbd.expectDoneKeeps(repo, s, because: ["gone.local"]) { try sbd.release("list-extra") }
  }

  // MARK: Other sessions

  /// The other panes are closed, so the check for processes in the folder finds nothing.
  @Test func anotherSessionInTheFolderKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    let other = try sbd.worktreeSession(repo)
    try #require(other.cwd == s.cwd)
    try sbd.closePanes(other.id)

    try sbd.expectDoneKeeps(repo, s, because: [other.id]) { try sbd.sb("rm", other.id) }
  }

  @Test func aSessionBelowTheFolderKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    let below = "\(s.cwd)/below"
    try FileManager.default.createDirectory(atPath: below, withIntermediateDirectories: false)
    let other = try new(sbd, below, "below")
    try #require(other.cwd.hasSuffix("/below"))
    try sbd.closePanes(other.id)

    try sbd.expectDoneKeeps(repo, s, because: [other.id]) { try sbd.sb("rm", other.id) }
  }

  /// A resume of the other session adds its worktree back from its `repo`, which would be gone.
  @Test func aSessionWhoseRepoIsTheFolderKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    let other = try sbd.worktreeSession(repo, branch: "haacked/other")
    try sbd.editStoredSession(other.id) { $0.repo = s.cwd }

    try sbd.expectDoneKeeps(repo, s, because: [other.id]) { try sbd.sb("rm", other.id) }
  }

  // MARK: The session's own record

  @Test func aSessionWhoseRepoIsGoneKeepsItsWorktree() throws {
    let (sbd, repo, s) = try removable()
    try sbd.storeGoneRepo(s.id)

    try sbd.expectDoneKeeps(repo, s, because: ["gone-worktree"]) {
      try sbd.editStoredSession(s.id) { $0.repo = repo }
    }
  }

  /// git lists the session's worktree from any worktree of the repository, so only a check for the main checkout
  /// finds this.
  @Test func aSessionWhoseRepoIsNotTheMainCheckoutKeepsItsWorktree() throws {
    let (sbd, repo, s) = try removable()
    let linked = try sbd.addWorktree(repo, "haacked/linked")
    try sbd.editStoredSession(s.id) { $0.repo = linked }

    try sbd.expectDoneKeeps(repo, s, because: ["haacked/linked"]) {
      try sbd.editStoredSession(s.id) { $0.repo = repo }
    }
  }

  @Test(arguments: [Reclaim.State.reclaimed, .failed])
  func aReclaimKeepsTheWorktree(_ state: Reclaim.State) throws {
    let (sbd, repo, s) = try removable()
    try sbd.editStoredSession(s.id) {
      $0.reclaim = Box(Reclaim(state: state, at: 1, repository: "acme/widgets", paths: []))
    }

    try sbd.expectDoneKeeps(repo, s, because: ["reclaim", "freed the disk space"])
  }

  @Test func aScheduleKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    let made = try JSONCoding.decode(
      ScheduleRow.self, from: sbd.sb("schedule", s.id, "--every", "30m", "check the build", "--json")
    ).schedule

    try sbd.expectDoneKeeps(repo, s, because: [made.id, "schedule"]) { try sbd.sb("schedule", "rm", made.id) }
  }

  @Test func aRestoreInFlightHoldsTheRemoval() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let held = sbd.gate("restore-hold")
    let command = "while [ -e '\(held)' ]; do sleep 0.1; done"
    sbd.hold("restore-hold")
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    try sbd.stop(s.id)
    try sbd.set("reclaim", to: ["repos": ["acme/widgets": ["restore": .string(command)]]])
    try sbd.editStoredSession(s.id) {
      $0.reclaim = Box(Reclaim(state: .reclaimed, at: 1, repository: "acme/widgets", paths: []))
    }
    try sbd.sb("restore", s.id)

    try sbd.sb("done", s.id)

    let record = try sbd.waitForDoneWorktreeReason(s.id, "restore")
    #expect(record["state"]?.string == "waiting")
    #expect(itemExists(at: "\(s.cwd)/\(workFile)"))
    try sbd.release("restore-hold")
    // The end of a restore starts claude, so the user has the session back.
    try sbd.waitFor("the start of claude to clear the record") { try sbd.doneWorktree(s.id) == nil }
    #expect(itemExists(at: "\(s.cwd)/\(workFile)"))
  }

  /// The run started before the mark. Once it ends, the schedule itself keeps the worktree.
  @Test func aSchedulesRunHoldsTheRemovalAndTheScheduleThenKeepsTheWorktree() throws {
    let (sbd, _, s) = try removable()
    _ = try turn(sbd, s.id, "first")
    let scripts = ScheduleScriptTests()
    let made = try scripts.addScript(sbd, s.id, scripts.gated(sbd, marks: "marks", gate: "go"))
    try scripts.runNow(sbd, made.id)
    try sbd.waitFor("the run to start") { scripts.lines(scripts.path(sbd, "marks")) == ["start"] }

    try sbd.sb("done", s.id)

    let held = try sbd.waitForDoneWorktreeReason(s.id, "a schedule's run")
    #expect(held["state"]?.string == "waiting")
    sbd.hold("go")
    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("has the schedule \(made.id)"), Comment(rawValue: reason))
    #expect(scripts.lines(scripts.path(sbd, "marks")) == ["start", "end"])
    #expect(itemExists(at: "\(s.cwd)/\(workFile)"))
  }

  // MARK: Processes

  /// open(2) gives no write access to a folder, but openat(2) makes files in one.
  @Test func aProcessThatOnlyHoldsAFolderOpenKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let pid = try holdFolder(strays, s.cwd)

    try sbd.expectDoneKeeps(repo, s, because: ["\(pid)"]) { strays.killAll() }
  }

  @Test func aCommandInTheShellPaneKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    let terminals = try sbd.client.terminals(s.id)
    try sbd.typeInShell(terminals, "sh -c 'echo $$ > \"$SB_HOME/shell.pid\"; exec sleep 600'")
    let pid = try sbd.waitFor("the command", fetch: { sbd.stubPid("shell.pid") }) { runsSleep($0) }

    try sbd.expectDoneKeeps(repo, s, because: ["\(pid)", "shell"]) {
      kill(pid, SIGKILL)
      try sbd.waitFor("the command to end") { !Processes.exists(Int(pid)) }
    }
  }

  /// The pane's process has no child, so only its command line shows that it is not an idle shell.
  @Test func aCommandThatReplacedTheShellKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    let terminals = try sbd.client.terminals(s.id)
    try sbd.typeInShell(terminals, "exec sleep 600")
    try sbd.waitFor("sleep to replace the shell") {
      try sbd.tmux("display-message", "-p", "-t", "=\(terminals.shell):", "#{pane_current_command}").stdout
        .hasPrefix("sleep")
    }

    try sbd.expectDoneKeeps(repo, s, because: ["sleep", "shell"])
  }

  @Test func aProcessOfSomeoneElseInTheFolderKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    let strays = Strays(sbd)
    defer { strays.killAll() }
    try strays.spawn("/bin/sleep", ["600"], cwd: s.cwd, environment: ["SB_SESSION_ID": "swb_other"])
    let pid = try #require(strays.spawned.first?.processIdentifier)
    try sbd.waitFor("the process to run sleep") { runsSleep(pid) }

    try sbd.expectDoneKeeps(repo, s, because: ["\(pid)"]) { strays.killAll() }
  }

  /// `sb rm --worktree` stops this tree, because the user typed that command. Nothing shows that the session started
  /// the tree.
  @Test func aDetachedProcessTreeKeepsTheWorktreeAndGetsNoSignal() throws {
    let (sbd, repo, s) = try removable()
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let orphan = try startOrphan(s, strays, sessionId: "swb_unknown")

    try sbd.expectDoneKeeps(repo, s, because: ["\(orphan)"])

    #expect(Processes.exists(Int(orphan)), "sbd ended \(orphan)")
  }

  /// macOS hides the environment of /bin/sleep, so nothing shows which session started the process. A machine that
  /// shows the environment finds no session in it.
  @Test func aProcessThatNothingAttributesKeepsTheWorktreeAndGetsNoSignal() throws {
    let (sbd, repo, s) = try removable()
    let strays = Strays(sbd)
    defer { strays.killAll() }
    sbd.hold(DoneGate.check)
    try sbd.sb("done", s.id)
    let orphan = try startOrphan(
      s, strays, sessionId: "swb_unknown", "/bin/sleep 600 </dev/null >/dev/null 2>&1 & echo $! > \"$1\"")
    try sbd.release(DoneGate.check)

    let record = try sbd.waitForDoneWorktree(s.id, "kept")

    #expect(record["reason"]?.string?.contains("\(orphan)") == true, Comment(rawValue: record.text))
    #expect(Processes.exists(Int(orphan)), "sbd ended \(orphan)")
    #expect(itemExists(at: "\(s.cwd)/\(workFile)"))
    #expect(try sbd.listsWorktree(repo, s))
  }

  // MARK: The folder

  @Test func aFolderThatIsASymlinkKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    let moved = "\(sbd.home.path)/moved-worktree"
    try FileManager.default.moveItem(atPath: s.cwd, toPath: moved)
    try FileManager.default.createSymbolicLink(atPath: s.cwd, withDestinationPath: moved)

    try sbd.expectDoneKeeps(repo, s, because: ["symlink", "symbolic link", "not a folder"]) {
      try FileManager.default.removeItem(atPath: s.cwd)
      try FileManager.default.moveItem(atPath: moved, toPath: s.cwd)
    }
  }

  @Test func aFolderOnAnotherVolumeKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable(config: ["testTrashOtherVolume": true])

    try sbd.expectDoneKeeps(repo, s, because: ["volume"])
  }

  // MARK: Sessions without a record

  /// sbd deletes no folder of a chat or of a session on a host, whatever the setting says.
  @Test func aChatThatIsMarkedDoneGetsNoRecord() throws {
    let sbd = try Instance.removingDoneWorktrees()
    _ = try addGroup(sbd, "Flags")
    let c = try chat(sbd, "Flags")
    try sbd.waitFor(c.id, "the stub") { $0.live }

    try sbd.sb("done", c.id)
    try tick(sbd)

    #expect(try sbd.get(c.id).state == .done)
    #expect(try sbd.doneWorktree(c.id) == nil)
    #expect(itemExists(at: c.cwd))
  }

  @Test func aSessionOnAHostGetsNoRecord() throws {
    let sbd = try Instance.remoteForRemoval(
      host: Instance.listsPostHog, config: doneWorktreesOn.merging(["removalDelaySeconds": 0]) { $1 })
    _ = try sbd.makeBoxRepoWithOrigin()
    let s = try sbd.startBoxWorktree(branch: "haacked/feature")

    try sbd.sb("done", s.id)
    try tick(sbd)

    #expect(try sbd.get(s.id).state == .done)
    #expect(try sbd.doneWorktree(s.id) == nil)
    #expect(itemExists(at: s.cwd))
  }

  // MARK: After the stop

  /// Only the check after the stop can find the file, so the reason says that sbd stopped claude. That stays true after a
  /// resume.
  @Test func aFileThatClaudeWritesAsItStopsKeepsTheWorktree() throws {
    let (sbd, _, s) = try removable()
    try sbd.sb("send", s.id, "onterm late.txt")
    try sbd.waitFor(s.id, "the reply") { $0.lastReply == "I'll write late.txt when I stop." }

    try sbd.sb("done", s.id)

    let record = try sbd.waitForDoneWorktree(s.id, "kept")
    let reason = try #require(record["reason"]?.string, Comment(rawValue: record.text))
    #expect(reason.contains("uncommitted"), Comment(rawValue: reason))
    #expect(reason.contains("stopped"), Comment(rawValue: reason))
    #expect(itemExists(at: "\(s.cwd)/late.txt"))
    #expect(try sbd.git(s.cwd, "log", "-1", "--format=%s") == workFile)
    #expect(!itemExists(at: sbd.asideFolder(s.id)))
    #expect(try !sbd.get(s.id).live)
    try sbd.sb("resume", s.id)
    _ = try sbd.waitForClaudePid(s.id)
    let text = try sbd.sb("get", s.id)
    #expect(text.contains("uncommitted"), Comment(rawValue: text))
    #expect(!text.contains("stays stopped"), Comment(rawValue: text))
  }

  /// claude overwrites the transcript as it exits, so only the read after the stop finds it.
  @Test func aTranscriptThatChangesAsClaudeStopsKeepsTheWorktree() throws {
    let (sbd, _, s) = try removable()
    _ = try turn(sbd, s.id, "first")
    let transcript = try #require(sbd.transcriptPaths(s).first)
    try sbd.sb("send", s.id, "onterm \(transcript)")
    try sbd.waitFor(s.id, "the reply") { $0.lastReply == "I'll write \(transcript) when I stop." }

    try sbd.sb("done", s.id)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("can't read a line of the transcript"), Comment(rawValue: reason))
    #expect(reason.contains("stopped"), Comment(rawValue: reason))
    #expect(itemExists(at: "\(s.cwd)/\(workFile)"))
  }

  /// The commit is clean and pushed, so only the comparison with the stored commit finds it.
  @Test func aCommitMadeAfterTheStoredOneKeepsTheWorktree() throws {
    let held = try HeldDoneWorktree(at: DoneGate.rename)
    let (sbd, s) = (held.sbd, held.s)
    try sbd.commit(s.cwd, "after-the-check.txt")
    try sbd.push(s)
    let tip = try sbd.tip(s)
    try #require(try sbd.storedHead(s.id) != tip)

    try sbd.release(DoneGate.rename)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("another commit"), Comment(rawValue: reason))
    #expect(!reason.contains("stopped"), Comment(rawValue: reason))
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    #expect(try sbd.tip(s) == tip)
    #expect(!itemExists(at: sbd.asideFolder(s.id)))
  }

  /// The store refuses only `worktree-head` events, so the stored commit stays behind the folder's. A resume would
  /// then have no proof that the branch still has the last commit.
  @Test func aCommitThatTheStoreRefusesKeepsTheWorktree() throws {
    let (sbd, repo, s) = try removable()
    try HeldDoneWorktree.commitUnseen(sbd, s)
    let stored = try sbd.storedHead(s.id)
    let trigger = try sbd.sqlite(
      "CREATE TRIGGER block_worktree_head BEFORE INSERT ON events WHEN NEW.kind = '\(WorktreeHead.event)' BEGIN SELECT RAISE(ABORT, 'store is read-only'); END;"
    )
    try #require(trigger.status == 0, Comment(rawValue: trigger.stderr))
    let before = try sbd.worktreeState(repo, s)

    try sbd.sb("done", s.id)

    let record = try sbd.waitForDoneWorktree(s.id, "kept")
    let reason = try #require(record["reason"]?.string, Comment(rawValue: record.text))
    #expect(["last commit", "store", WorktreeHead.event].contains(where: reason.contains), Comment(rawValue: reason))
    #expect(try sbd.storedHead(s.id) == stored)
    #expect(try sbd.worktreeState(repo, s) == before)
    #expect(!itemExists(at: sbd.asideFolder(s.id)))
  }
}
