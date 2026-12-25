import Foundation
import SwitchboardCore
import Testing

extension Instance {
  /// Sets a session's stored repo to a folder that no longer exists, as older sbd versions stored a removed linked worktree.
  func storeGoneRepo(_ id: String) throws {
    try editStoredSession(id) { $0.repo = "\(home.path)/gone-worktree" }
  }

  func deleteSessionAndBranch(_ id: String) throws -> CommandResult {
    try run(["rm", id, "--worktree", "--delete-branch"])
  }

  /// What the Done column's delete icon asks for.
  func deleteDoneSession(_ id: String) throws -> CommandResult {
    try run(["rm", id, "--worktree", "--delete-branch", "--delete-remote-branch"])
  }

  /// Restarts sbd with a `git` in front of the real one that runs `afterRemove` (a shell
  /// snippet, with `$REPO` the repo) once `git worktree remove` succeeds.
  func runAfterWorktreeRemoval(_ repo: String, _ afterRemove: String) throws {
    try wrapGit(
      """
      /usr/bin/git "$@" || exit $?
      case " $* " in *" worktree remove "*) REPO='\(repo)'; \(afterRemove);; esac
      """)
  }

  /// Restarts sbd with a `git` in front of the real one that appends the arguments of each call to the returned file,
  /// one call per line.
  func logGitCalls() throws -> String {
    let log = "\(home.path)/git-calls.log"
    try wrapGit(
      """
      echo "$*" >> '\(log)'
      exec /usr/bin/git "$@"
      """)
    return log
  }

  private func wrapGit(_ body: String) throws {
    let dir = "\(home.path)/git-wrapper"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try "#!/bin/sh\n\(body)\n".write(toFile: "\(dir)/git", atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(dir)/git")
    stopSbd()
    sbdEnvironment["PATH"] = "\(dir):" + (ProcessInfo.processInfo.environment["PATH"] ?? "")
    try startSbd()
  }

  /// Makes every `statement`, such as `DELETE` or `INSERT`, on `table` abort, as a constraint on the store would.
  func block(_ statement: String, on table: String) throws {
    let trigger = "block_\(statement.lowercased())_\(table)"
    let r = try sqlite(
      "CREATE TRIGGER \(trigger) BEFORE \(statement) ON \(table) BEGIN SELECT RAISE(ABORT, 'store is read-only'); END;")
    try #require(r.status == 0, Comment(rawValue: r.stderr))
  }
}

@Suite(.blocking(timeLimit: .seconds(120))) struct DeleteSessionTests {
  @Test func deletesTheWorktreeAndTheSessionAndKeepsTheTranscript() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.worktreeSession(repo)
    let transcript = try #require(Transcript.find(s.claudeSessionId, account: sbd.claudeConfig, cwd: s.cwd))
    let terminals = try sbd.client.terminals(s.id)
    #expect(try sbd.deleteSession(s.id).status == 0)
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
    #expect(try sbd.git(repo, "worktree", "list", "--porcelain").contains("/worktrees/repo/haacked/feature") == false)
    #expect(try sbd.client.sessions().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: sbd.home.sessionFolder(s.id)))
    #expect(
      try runCommand(terminals.tmux, ["-S", terminals.socket, "has-session", "-t", "=\(terminals.claude)"]).status != 0)
    #expect(FileManager.default.fileExists(atPath: transcript))
    #expect(try sbd.git(repo, "branch", "--list", "haacked/feature") != "")
  }

  @Test func refusesAWorktreeWithUncommittedChanges() throws {
    let sbd = try Instance()
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let file = "\(s.cwd)/notes.txt"
    try "x".write(toFile: file, atomically: true, encoding: .utf8)
    let r = try sbd.deleteSession(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("uncommitted"))
    #expect(try sbd.intact(s))
    #expect(try sbd.get(s.id).live)
    try FileManager.default.removeItem(atPath: file)
    #expect(try sbd.deleteSession(s.id).status == 0)
  }

  @Test func refusesCommitsThatNoPushedBranchHas() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.worktreeSession(repo)
    try sbd.commit(s.cwd, "a.txt")
    let r = try sbd.deleteSession(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("not on a pushed branch"))
    #expect(try sbd.intact(s))
    try sbd.git(s.cwd, "push", "-q", "origin", "haacked/feature")
    #expect(try sbd.deleteSession(s.id).status == 0)
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
  }

  @Test func refusesWhenTheRepoHasNoRemote() throws {
    let sbd = try Instance()
    let s = try sbd.worktreeSession(try sbd.makeRepo())
    let r = try sbd.deleteSession(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("not on a pushed branch"))
    #expect(try sbd.intact(s))
  }

  @Test func allowsUnpushedCommitsOfAMergedPR() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github)
    let repo = try Repos.create("\(sbd.home.path)/posthog", origin: "https://github.com/PostHog/posthog.git")
    let branch = "haacked/cdp-dlq-breaker-counts-lookups"
    let s = try sbd.worktreeSession(repo, branch: branch)
    try sbd.commit(s.cwd, "a.txt")
    try sbd.poll()
    #expect(try sbd.deleteSession(s.id).stderr.contains("not on a pushed branch"))
    github.change(122953) { $0["state"] = "CLOSED" }
    try sbd.poll(all: true)
    #expect(try sbd.deleteSession(s.id).stderr.contains("not on a pushed branch"))
    github.change(122953) { $0["state"] = "MERGED" }
    try sbd.poll(all: true)
    #expect(try sbd.deleteSession(s.id).status == 0)
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
  }

  @Test func refusesAFolderThatSbdDidNotCreate() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    // Started in the main checkout, as an imported session or one in the
    // user's own folder would be.
    let s = try sbd.client.call(
      "new", ["path": .string(repo), "prompt": "hello", "name": "zsh-startup-for-switchboard"],
      as: SessionSummary.self)
    let r = try sbd.deleteSession(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("didn't make a worktree"))
    #expect(r.stderr.contains("zsh-startup-for-switchboard (\(s.id)) runs in"), Comment(rawValue: r.stderr))
    #expect(try sbd.intact(s))
    #expect(FileManager.default.fileExists(atPath: "\(repo)/.git"))
  }

  @Test func refusesAFolderThatIsNoLongerAWorktreeOfTheRepo() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.worktreeSession(repo)
    try sbd.git(repo, "worktree", "remove", "--force", s.cwd)
    try FileManager.default.createDirectory(atPath: s.cwd, withIntermediateDirectories: true)
    let keep = "\(s.cwd)/mine.txt"
    try "x".write(toFile: keep, atomically: true, encoding: .utf8)
    let r = try sbd.deleteSession(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("is not a worktree of"))
    #expect(FileManager.default.fileExists(atPath: keep))
    #expect(try sbd.client.sessions().map(\.id) == [s.id])
  }

  @Test func refusesACommitOnADetachedHeadEvenWithAMergedPR() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github)
    let repo = try Repos.create("\(sbd.home.path)/posthog", origin: "https://github.com/PostHog/posthog.git")
    let s = try sbd.worktreeSession(repo, branch: "haacked/cdp-dlq-breaker-counts-lookups")
    try sbd.git(s.cwd, "checkout", "-q", "--detach")
    try sbd.commit(s.cwd, "a.txt")
    github.change(122953) { $0["state"] = "MERGED" }
    try sbd.poll(all: true)
    let r = try sbd.deleteSession(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("not on a pushed branch"))
    #expect(try sbd.intact(s))
  }

  @Test func refusesAWorktreeThatAnotherSessionRunsIn() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let first = try sbd.worktreeSession(repo)
    let second = try sbd.worktreeSession(repo)
    #expect(second.cwd == first.cwd)
    let r = try sbd.deleteSession(first.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("also runs in"))
    #expect(try sbd.intact(first))
    try sbd.sb("rm", second.id)
    #expect(try sbd.deleteSession(first.id).status == 0)
  }

  /// A session on the recorded branch of PR 122953, whose PR is merged and whose
  /// head is the branch tip after a commit.
  private func mergedBranchSession(
    _ github: FakeGitHub, config: [String: JSON] = [:]
  ) throws -> (Instance, String, SessionSummary) {
    let sbd = try Instance.withGitHub(github, config: config)
    let repo = try Repos.create("\(sbd.home.path)/posthog", origin: "https://github.com/PostHog/posthog.git")
    let s = try sbd.worktreeSession(repo, branch: "haacked/cdp-dlq-breaker-counts-lookups")
    try sbd.commit(s.cwd, "a.txt")
    try setPRAtTip(github, sbd, s.cwd)
    try sbd.poll(all: true)
    return (sbd, repo, s)
  }

  @Test func deletesTheBranchOfAMergedPR() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s) = try mergedBranchSession(github)
    try sbd.git(repo, "config", "branch.haacked/cdp-dlq-breaker-counts-lookups.remote", "origin")
    let r = try sbd.deleteSessionAndBranch(s.id)
    #expect(r.status == 0)
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
    #expect(try sbd.git(repo, "branch", "--list", "haacked/cdp-dlq-breaker-counts-lookups") == "")
    #expect(!(try sbd.git(repo, "config", "--list")).contains("branch.haacked/cdp-dlq-breaker-counts-lookups"))
    #expect(try sbd.client.sessions().isEmpty)
  }

  @Test func refusesToDeleteTheBranchOfASessionWithNoMergedPRBeforeStoppingAnything() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    // Nothing is uncommitted or unpushed, so only the branch check refuses.
    let s = try sbd.worktreeSession(repo)
    let r = try sbd.deleteSessionAndBranch(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("no merged PR"))
    #expect(try sbd.intact(s))
    #expect(try sbd.get(s.id).live)
    #expect(try sbd.git(repo, "branch", "--list", "haacked/feature") != "")
  }

  @Test func refusesTheBranchOfASessionWhoseFolderIsGoneAndWhosePRIsNotMerged() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.worktreeSession(repo)
    try FileManager.default.removeItem(atPath: s.cwd)
    let r = try sbd.deleteSessionAndBranch(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("no merged PR"))
    #expect(try sbd.client.sessions().map(\.id) == [s.id])
    #expect(try sbd.git(repo, "branch", "--list", "haacked/feature") != "")
  }

  @Test func refusesToDeleteTheBranchWithoutTheWorktree() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s) = try mergedBranchSession(github)
    let r = try sbd.run(["rm", s.id, "--delete-branch"])
    #expect(r.status != 0)
    #expect(r.stderr.contains("Remove the worktree too"))
    #expect(try sbd.intact(s))
    #expect(try sbd.git(repo, "branch", "--list", "haacked/cdp-dlq-breaker-counts-lookups") != "")
  }

  @Test func refusesToDeleteTheBranchOfACommitAfterTheMerge() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s) = try mergedBranchSession(github)
    try sbd.commit(s.cwd, "b.txt")
    let r = try sbd.deleteSessionAndBranch(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("not in its merged PR"))
    #expect(try sbd.intact(s))
    #expect(try sbd.get(s.id).live)
    #expect(try sbd.git(repo, "branch", "--list", "haacked/cdp-dlq-breaker-counts-lookups") != "")
  }

  @Test func refusesToDeleteTheBranchOfADetachedWorktree() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s) = try mergedBranchSession(github)
    try sbd.commit(s.cwd, "b.txt")
    try sbd.git(s.cwd, "checkout", "-q", "--detach", "HEAD~1")
    let r = try sbd.deleteSessionAndBranch(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("checked out"))
    #expect(try sbd.intact(s))
    #expect(try sbd.get(s.id).live)
    #expect(try sbd.git(repo, "branch", "--list", "haacked/cdp-dlq-breaker-counts-lookups") != "")
  }

  private static let mergedBranch = "haacked/cdp-dlq-breaker-counts-lookups"
  /// The head branch of the recorded PR 122896 in PostHog/posthog.
  private static let switchedBranch = "haacked/mcp-experiment-condition-ids"

  /// After the worktree is gone, the branch fails a safety check. The worktree and the session
  /// go, because the session's folder is missing, and the branch stays.
  private func refusesTheBranchAfterTheWorktreeIsRemoved(
    _ afterRemove: String, error: String
  ) throws {
    let github = try FakeGitHub()
    let (sbd, repo, s) = try mergedBranchSession(github)
    try sbd.runAfterWorktreeRemoval(repo, afterRemove)
    // The restart drops the polled PR, so poll it again.
    try sbd.poll(all: true)
    let r = try sbd.deleteSessionAndBranch(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains(error))
    #expect(r.stderr.contains("Removed \(s.name) (\(s.id)) and its worktree, and kept"), Comment(rawValue: r.stderr))
    #expect(!r.stderr.contains(".."))
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
    #expect(try sbd.client.sessions().isEmpty)
  }

  @Test func keepsTheBranchWhenACommitLandsAfterTheWorktreeIsRemoved() throws {
    try refusesTheBranchAfterTheWorktreeIsRemoved(
      "git -C \"$REPO\" branch -f \(Self.mergedBranch) main", error: "not in its merged PR")
  }

  @Test func keepsTheBranchWhenAnotherWorktreeChecksItOutAfterTheWorktreeIsRemoved() throws {
    try refusesTheBranchAfterTheWorktreeIsRemoved(
      "git -C \"$REPO\" checkout -q \(Self.mergedBranch)", error: "checked out")
  }

  @Test func reportsABranchThatIsGoneAfterTheWorktreeIsRemoved() throws {
    try refusesTheBranchAfterTheWorktreeIsRemoved(
      "git -C \"$REPO\" branch -D \(Self.mergedBranch) >/dev/null", error: "no longer exists")
  }

  /// The store refuses the delete, so sbd refuses before it stops claude or removes the worktree.
  private func refusesWhenTheStoreCannotDelete(
    _ table: String, branch: Bool, statement: String = "DELETE",
    setup: (Instance, SessionSummary) throws -> Void = { _, _ in }
  ) throws {
    let github = try FakeGitHub()
    let (sbd, repo, s) = try mergedBranchSession(github)
    try setup(sbd, s)
    try sbd.block(statement, on: table)
    let r = try (branch ? sbd.deleteSessionAndBranch(s.id) : sbd.deleteSession(s.id))
    #expect(r.status != 0)
    #expect(r.stderr.contains("store is read-only"))
    #expect(try sbd.intact(s))
    #expect(try sbd.get(s.id).live)
    #expect(try sbd.git(repo, "branch", "--list", Self.mergedBranch) != "")
    // A write lock that sbd's connection never releases outlasts the busy timeout, so this fails.
    let lock = try sbd.sqlite("BEGIN IMMEDIATE; ROLLBACK;")
    #expect(lock.status == 0, Comment(rawValue: lock.stderr))
  }

  @Test func refusesBeforeRemovingTheWorktreeWhenTheStoreCannotDeleteTheSession() throws {
    try refusesWhenTheStoreCannotDelete("sessions", branch: false)
  }

  @Test func refusesBeforeRemovingTheWorktreeWhenTheStoreCannotDeleteTheEvents() throws {
    try refusesWhenTheStoreCannotDelete("events", branch: true)
  }

  /// The dry run in `checkDeletable` writes the removal's name too, so a store that can't record it refuses
  /// before the worktree goes.
  @Test func refusesBeforeRemovingTheWorktreeWhenTheStoreCannotRecordTheRemoval() throws {
    try refusesWhenTheStoreCannotDelete("removed_sessions", branch: true, statement: "INSERT")
  }

  /// The dry run saves the session's artifact group too, so a store that can't save it refuses before the
  /// worktree goes.
  @Test func refusesBeforeRemovingTheWorktreeWhenTheStoreCannotKeepTheArtifactsOnTheGroup() throws {
    try refusesWhenTheStoreCannotDelete("projects", branch: true, statement: "INSERT") { sbd, s in
      _ = try sbd.addArtifactGroup("Flags", s.id)
      try sbd.postArtifactHook(s.id)
    }
  }

  @Test func aRemovalWithTheWorktreeRecordsTheSessionsName() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.worktreeSession(repo)

    #expect(try sbd.deleteSession(s.id).status == 0)

    #expect(try sbd.removedSessions().map(\.id) == [s.id])
    #expect(try sbd.removedSessions().map(\.name) == [s.name])
  }

  // MARK: The Done column's delete icon

  /// A session like `mergedBranchSession`, whose origin is a bare repo that holds the branch at the
  /// merged PR's head.
  private func doneSessionWithRemote(
    _ github: FakeGitHub, config: [String: JSON] = [:]
  ) throws -> (Instance, String, SessionSummary, String) {
    let (sbd, repo, s) = try mergedBranchSession(github, config: config)
    let origin = "\(sbd.home.path)/origin.git"
    try sbd.git(sbd.home.path, "init", "-q", "--bare", origin)
    try sbd.git(repo, "config", "url.\(origin).insteadOf", "https://github.com/PostHog/posthog.git")
    try sbd.git(s.cwd, "push", "-q", "origin", Self.mergedBranch)
    return (sbd, repo, s, origin)
  }

  private func removeFolderAndLocalBranch(_ sbd: Instance, _ repo: String, _ s: SessionSummary) throws {
    try FileManager.default.removeItem(atPath: s.cwd)
    try sbd.git(repo, "worktree", "prune")
    try sbd.git(repo, "branch", "-D", Self.mergedBranch)
  }

  private func remoteBranch(_ origin: String) throws -> String {
    try runCommand("/usr/bin/git", ["-C", origin, "branch", "--list", Self.mergedBranch]).stdout
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  @Test func keepsTheRemoteBranchWhenItsTipIsNotTheMergedPRsHead() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    // Someone pushed another commit to the remote branch after the merge.
    let other = "\(sbd.home.path)/other"
    try sbd.git(sbd.home.path, "clone", "-q", origin, other)
    try sbd.git(other, "checkout", "-q", Self.mergedBranch)
    try sbd.commit(other, "later.txt")
    try sbd.git(other, "push", "-q", "origin", Self.mergedBranch)
    let r = try sbd.deleteDoneSession(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("kept the remote branch: origin/\(Self.mergedBranch) is at"))
    #expect(r.stderr.contains("not the merged PR's head"))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
    #expect(try sbd.git(repo, "branch", "--list", Self.mergedBranch) == "")
    #expect(try remoteBranch(origin) != "")
  }

  @Test func deletesTheRestWhenTheRemoteBranchIsAlreadyGone() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try sbd.git(origin, "branch", "-D", Self.mergedBranch)
    let r = try sbd.deleteDoneSession(s.id)
    #expect(r.status == 0)
    #expect(try sbd.client.sessions().isEmpty)
    #expect(try sbd.git(repo, "branch", "--list", Self.mergedBranch) == "")
  }

  @Test func refusesTheRemoteBranchWithoutTheLocalBranch() throws {
    let github = try FakeGitHub()
    let (sbd, _, s, origin) = try doneSessionWithRemote(github)
    let r = try sbd.run(["rm", s.id, "--worktree", "--delete-remote-branch"])
    #expect(r.status != 0)
    #expect(r.stderr.contains("Delete the local branch too"))
    #expect(try sbd.intact(s))
    #expect(try remoteBranch(origin) != "")
  }

  @Test func theIconRefusesABranchThatIsOnNoRemoteAndHasNoMergedPR() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.worktreeSession(repo)
    try sbd.commit(s.cwd, "a.txt")
    let r = try sbd.deleteDoneSession(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("not on a pushed branch"))
    #expect(try sbd.intact(s))
    #expect(try sbd.git(repo, "branch", "--list", "haacked/feature") != "")
  }

  @Test func theIconKeepsTheBranchAnotherWorktreeChecksOut() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try sbd.runAfterWorktreeRemoval(repo, "git -C \"$REPO\" checkout -q \(Self.mergedBranch)")
    try sbd.poll(all: true)
    let r = try sbd.deleteDoneSession(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("kept \(Self.mergedBranch)"))
    #expect(r.stderr.contains("checked out"))
    #expect(r.stderr.contains("also kept the remote branch"))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(try remoteBranch(origin) != "")
  }

  @Test func refusesASessionWhoseFolderIsGoneAndWhoseDetachedHeadHasUnpushedCommits() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.worktreeSession(repo)
    try sbd.git(s.cwd, "checkout", "-q", "--detach")
    try sbd.commit(s.cwd, "lonely.txt")
    try FileManager.default.removeItem(atPath: s.cwd)
    let r = try sbd.deleteSession(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("Push them first"), Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().map(\.id) == [s.id])
    #expect(try sbd.git(repo, "worktree", "list", "--porcelain").contains(s.cwd))
  }

  @Test func deletesADoneSessionWhoseFolderIsGone() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try FileManager.default.removeItem(atPath: s.cwd)
    let r = try sbd.deleteDoneSession(s.id)
    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(try sbd.git(repo, "branch", "--list", Self.mergedBranch) == "")
    #expect(try sbd.git(repo, "worktree", "list", "--porcelain").contains(s.cwd) == false)
    #expect(try remoteBranch(origin) == "")
  }

  @Test func deletesASessionStartedFromAWorktreeThatIsGone() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let first = try sbd.worktreeSession(repo, branch: "haacked/first")
    let second = try sbd.client.call(
      "new", ["path": .string(first.cwd), "branch": "haacked/second"], as: SessionSummary.self)
    #expect(try sbd.deleteSession(first.id).status == 0)
    try FileManager.default.removeItem(atPath: second.cwd)
    let r = try sbd.deleteSession(second.id)
    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(try sbd.git(repo, "worktree", "list", "--porcelain").contains(second.cwd) == false)
  }

  @Test func deletesASessionWhoseStoredRepoIsGoneThroughTheCheckoutThatListsItsWorktree() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let first = try sbd.worktreeSession(repo, branch: "haacked/first")
    let second = try sbd.worktreeSession(repo, branch: "haacked/second")
    try sbd.storeGoneRepo(second.id)
    try FileManager.default.removeItem(atPath: second.cwd)
    let r = try sbd.deleteSession(second.id)
    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try sbd.git(repo, "worktree", "list", "--porcelain").contains(second.cwd) == false)
    #expect(try sbd.client.sessions().map(\.id) == [first.id])
  }

  @Test func deletesASessionWhoseStoredRepoIsGoneWhileItsOwnWorktreeStillExists() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let only = try sbd.worktreeSession(repo, branch: "haacked/only")
    try sbd.storeGoneRepo(only.id)
    let r = try sbd.deleteSession(only.id)
    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(FileManager.default.fileExists(atPath: only.cwd) == false)
    #expect(try sbd.client.sessions().isEmpty)
  }

  @Test func refusesASessionWhoseStoredRepoIsGoneAndNoKnownCheckoutListsItsWorktree() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let only = try sbd.worktreeSession(repo, branch: "haacked/only")
    try sbd.storeGoneRepo(only.id)
    try FileManager.default.removeItem(atPath: only.cwd)
    let r = try sbd.deleteSession(only.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("no known checkout"))
    #expect(try sbd.client.sessions().map(\.id) == [only.id])
  }

  @Test func deletesADoneSessionWhoseFolderAndItsParentAreGone() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try FileManager.default.removeItem(atPath: (s.cwd as NSString).deletingLastPathComponent)
    let r = try sbd.deleteDoneSession(s.id)
    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(try sbd.git(repo, "branch", "--list", Self.mergedBranch) == "")
    #expect(try sbd.git(repo, "worktree", "list", "--porcelain").contains(s.cwd) == false)
    #expect(try remoteBranch(origin) == "")
  }

  @Test func keepsTheBranchOfADoneSessionWhoseFolderIsGoneAndWhoseBranchMovedOffThePRsHead() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try sbd.commit(s.cwd, "b.txt")
    try FileManager.default.removeItem(atPath: s.cwd)
    let r = try sbd.deleteDoneSession(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("not in its merged PR"))
    #expect(try sbd.client.sessions().map(\.id) == [s.id])
    #expect(try sbd.git(repo, "branch", "--list", Self.mergedBranch) != "")
    #expect(try remoteBranch(origin) != "")
  }

  @Test func keepsTheRecordsOfOtherWorktreesWhoseFoldersAreGone() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, _) = try doneSessionWithRemote(github)
    let other = "\(sbd.home.path)/other-worktree"
    try sbd.git(repo, "worktree", "add", "-q", "-b", "other-branch", other)
    try FileManager.default.removeItem(atPath: other)
    try FileManager.default.removeItem(atPath: s.cwd)
    let r = try sbd.deleteDoneSession(s.id)
    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try sbd.git(repo, "worktree", "list", "--porcelain").contains("other-worktree"))
  }

  @Test func deletesTheRemoteBranchOfTheRemoteTheBranchTracks() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    // The remote is the PR's repo under another name and URL form, so the delete may reach it.
    let mirror = try addRemote(sbd, repo, "mirror", url: "git@github.com:PostHog/posthog.git")
    try sbd.git(s.cwd, "push", "-q", "-u", "mirror", Self.mergedBranch)
    let r = try sbd.deleteDoneSession(s.id)
    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try remoteBranch(mirror) == "")
    #expect(try remoteBranch(origin) != "")
  }

  @Test func refusesAGoneWorktreeWhoseBranchRefWasDeletedWhileItsCommitsAreOnNoRemote() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.worktreeSession(repo)
    try sbd.commit(s.cwd, "only-in-the-reflog.txt")
    try FileManager.default.removeItem(atPath: s.cwd)
    try sbd.git(repo, "update-ref", "-d", "refs/heads/haacked/feature")
    let r = try sbd.deleteSession(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("can't be checked"), Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().map(\.id) == [s.id])
    #expect(try sbd.git(repo, "worktree", "list", "--porcelain").contains(s.cwd))
  }

  @Test func deletesADoneSessionWhoseFolderAndBranchAreBothGone() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try removeFolderAndLocalBranch(sbd, repo, s)
    let r = try sbd.deleteDoneSession(s.id)
    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(try remoteBranch(origin) == "")
  }

  @Test func keepsTheRemoteBranchOfAnOpenPRWhenTheFolderAndBranchAreGone() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    github.change(122953) { $0["state"] = "OPEN" }
    try sbd.poll(all: true)
    try removeFolderAndLocalBranch(sbd, repo, s)
    let r = try sbd.deleteDoneSession(s.id)
    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try remoteBranch(origin) != "")
  }

  @Test func refusesABranchWhoseTipIsBehindTheMergedPRsHead() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s) = try mergedBranchSession(github)
    try sbd.commit(s.cwd, "b.txt")
    let head = try sbd.git(s.cwd, "rev-parse", "HEAD")
    try sbd.git(s.cwd, "reset", "-q", "--hard", "HEAD~1")
    github.change(122953) { $0["headRefOid"] = .string(head) }
    try sbd.poll(all: true)
    let r = try sbd.deleteSessionAndBranch(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("not in its merged PR"))
    #expect(try sbd.intact(s))
    #expect(try sbd.git(repo, "branch", "--list", Self.mergedBranch) != "")
  }

  @Test func refusesALockedWorktreeWhoseFolderIsGoneBeforeStoppingAnything() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, _) = try doneSessionWithRemote(github)
    try sbd.git(repo, "worktree", "lock", s.cwd)
    try FileManager.default.removeItem(atPath: s.cwd)
    let r = try sbd.deleteDoneSession(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("is a locked worktree"))
    #expect(try sbd.client.sessions().map(\.id) == [s.id])
    #expect(try sbd.git(repo, "branch", "--list", Self.mergedBranch) != "")
  }

  @Test func refusesABranchCheckedOutElsewhereWhoseFolderIsGoneBeforeStoppingAnything() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, _) = try doneSessionWithRemote(github)
    try FileManager.default.removeItem(atPath: s.cwd)
    try sbd.git(repo, "worktree", "add", "-q", "-f", "\(sbd.home.path)/elsewhere", Self.mergedBranch)
    let r = try sbd.deleteDoneSession(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains("checked out"))
    #expect(try sbd.client.sessions().map(\.id) == [s.id])
    #expect(try sbd.git(repo, "branch", "--list", Self.mergedBranch) != "")
  }

  // MARK: Every refusal of the Done delete leaves everything in place

  /// What the delete would remove: the record, the running claude, the worktree and its files, and both branches.
  private struct Placed: Equatable {
    var sessions: [String]
    var live: Bool?
    var worktreeFiles: [String]
    var localBranch: String
    var remoteBranch: String
  }

  private func placed(_ sbd: Instance, _ repo: String, _ s: SessionSummary, _ origin: String) throws -> Placed {
    Placed(
      sessions: try sbd.client.sessions().map(\.id),
      live: try? sbd.get(s.id).live,
      worktreeFiles: ((try? FileManager.default.contentsOfDirectory(atPath: s.cwd)) ?? []).sorted(),
      localBranch: try sbd.git(repo, "branch", "--list", "-v", Self.mergedBranch),
      remoteBranch: try remoteBranch(origin))
  }

  /// Deletes a Done session after `breakIt` makes one safety check fail, and expects the refusal to
  /// name `error` and to change nothing.
  private func refusesAndChangesNothing(
    _ error: String, _ breakIt: (Instance, String, SessionSummary, String) throws -> Void
  )
    throws
  {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try breakIt(sbd, repo, s, origin)
    let before = try placed(sbd, repo, s, origin)
    #expect(before.sessions.contains(s.id))
    #expect(before.live == true)
    #expect(before.localBranch != "")
    #expect(before.remoteBranch != "")
    let r = try sbd.deleteDoneSession(s.id)
    #expect(r.status != 0)
    #expect(r.stderr.contains(error), Comment(rawValue: r.stderr))
    #expect(try placed(sbd, repo, s, origin) == before)
  }

  /// Checks out `switchedBranch` in the session's folder, as `gh pr checkout` does, and pushes it to `remote`.
  /// GitHub then reports #122896, whose head it is, as merged at its tip with its head in `headOwner`'s repo.
  private func switchToMergedHead(
    _ github: FakeGitHub, _ sbd: Instance, _ s: SessionSummary, remote: String = "origin", headOwner: String? = nil
  ) throws {
    try sbd.git(s.cwd, "checkout", "-q", "-b", Self.switchedBranch)
    try sbd.git(s.cwd, "push", "-q", "-u", remote, Self.switchedBranch)
    try setPRAtTip(github, sbd, s.cwd, number: 122896)
    if let headOwner {
      github.change(122896) {
        $0["headRepositoryOwner"] = ["login": .string(headOwner)]
        $0["isCrossRepository"] = true
      }
    }
    try sbd.poll(all: true)
    #expect(try sbd.get(s.id).branch == Self.switchedBranch)
    #expect(try sbd.get(s.id).pr?.number == 122896)
  }

  private static let forkURL = "https://github.com/contributor/posthog.git"

  /// Adds the remote `name`, whose `url` git rewrites to a bare repo on disk. Returns that repo's path.
  private func addRemote(_ sbd: Instance, _ repo: String, _ name: String, url: String) throws -> String {
    let bare = "\(sbd.home.path)/\(name).git"
    try sbd.git(sbd.home.path, "init", "-q", "--bare", bare)
    try sbd.git(repo, "remote", "add", name, url)
    try sbd.git(repo, "config", "url.\(bare).insteadOf", url)
    return bare
  }

  /// The folder switched to the head of #122896, which merged at its tip, as `gh pr checkout` does. The delete
  /// removes that branch, locally and on origin. The branch that sbd made the worktree on stays.
  @Test func deletesTheMergedBranchThatTheFolderSwitchedTo() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try switchToMergedHead(github, sbd, s)

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
    #expect(try sbd.git(repo, "branch", "--list", Self.switchedBranch) == "")
    #expect(try sbd.git(origin, "branch", "--list", Self.switchedBranch) == "")
    #expect(try sbd.git(repo, "branch", "--list", Self.mergedBranch) != "")
  }

  /// A session whose worktree switched to the head of #122896, which tracks `remote`, and which sbd removed when the
  /// session was marked Done.
  private func removedOnSwitchedBranch(
    remote: String = "origin", before: (Instance, String) throws -> Void = { _, _ in }
  ) throws -> (sbd: Instance, repo: String, s: SessionSummary, origin: String, tip: String) {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github, config: doneWorktreesOn)
    var tracked = origin
    if remote != "origin" {
      tracked = try addRemote(sbd, repo, remote, url: "git@github.com:PostHog/posthog.git")
    }
    try switchToMergedHead(github, sbd, s, remote: remote)
    try before(sbd, repo)
    let tip = try sbd.git(s.cwd, "rev-parse", "HEAD")
    let switched = try sbd.get(s.id)
    try sbd.sb("done", s.id)
    try sbd.expectDoneRemoved(repo, switched, at: tip)
    return (sbd, repo, switched, tracked, tip)
  }

  @Test func aResumeAfterTheDoneRemovalReturnsToTheSwitchedBranch() throws {
    let b = try removedOnSwitchedBranch()

    try b.sbd.expectResumeWorks(b.s, at: b.tip)
  }

  /// With `extensions.worktreeConfig`, the repo's config doesn't show what the removed worktree tracked, so only the
  /// remote that sbd recorded names it.
  @Test(arguments: [false, true])
  func deletesTheSwitchedBranchAfterTheDoneRemoval(worktreeConfig: Bool) throws {
    let b = try removedOnSwitchedBranch(remote: "mirror")
    if worktreeConfig { try b.sbd.git(b.repo, "config", "extensions.worktreeConfig", "true") }

    let r = try b.sbd.deleteDoneSession(b.s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try b.sbd.client.sessions().isEmpty)
    #expect(try !b.sbd.localBranch(b.repo, Self.switchedBranch))
    #expect(try b.sbd.git(b.origin, "branch", "--list", Self.switchedBranch) == "")
    #expect(try b.sbd.localBranch(b.repo, Self.mergedBranch))
  }

  @Test func theDoneRemovalStoresNoURLOfARemote() throws {
    let b = try removedOnSwitchedBranch { sbd, repo in _ = try trackURL(sbd, repo, Self.tokenURL) }

    let event = try #require(try b.sbd.events(b.s.id, kind: "done-worktree-removed").last?.data)
    #expect(event["branch"]?.string == Self.switchedBranch)
    #expect(event["remote"] == nil)
    #expect(try b.sbd.doneWorktree(b.s.id)?.text.contains("s3cr3t") == false)
  }

  /// The folder switched to the head of #122896 and then went away. The repo's worktree record still lists that
  /// branch, so the delete removes it, and the branch that sbd made the worktree on stays.
  @Test func deletesTheMergedBranchThatTheGoneFolderHadCheckedOut() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try switchToMergedHead(github, sbd, s)
    try FileManager.default.removeItem(atPath: s.cwd)

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(try sbd.git(repo, "branch", "--list", Self.switchedBranch) == "")
    #expect(try sbd.git(origin, "branch", "--list", Self.switchedBranch) == "")
    #expect(try sbd.git(repo, "branch", "--list", Self.mergedBranch) != "")
  }

  /// A branch on a contributor's fork is not the delete's to remove, even when it is the merged PR's head.
  @Test func keepsTheRemoteBranchOfASwitchedBranchThatTracksAFork() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, _) = try doneSessionWithRemote(github)
    let fork = try addRemote(sbd, repo, "contributor", url: Self.forkURL)
    try switchToMergedHead(github, sbd, s, remote: "contributor", headOwner: "contributor")

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status != 0)
    #expect(
      r.stderr.contains("kept the remote branch: contributor is contributor/posthog"), Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
    #expect(try sbd.git(repo, "branch", "--list", Self.switchedBranch) == "")
    #expect(try sbd.git(fork, "branch", "--list", Self.switchedBranch) != "")
  }

  /// The PR's head is in a fork, and origin has a branch of the same name at the same commit. That branch is not the
  /// PR's head.
  @Test func keepsAnOriginBranchWithTheNameOfAForksHead() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    _ = try addRemote(sbd, repo, "contributor", url: Self.forkURL)
    try switchToMergedHead(github, sbd, s, remote: "contributor", headOwner: "contributor")
    try sbd.git(s.cwd, "push", "-q", "-u", "origin", Self.switchedBranch)

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("isn't known to be in PostHog/posthog"), Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(try sbd.git(repo, "branch", "--list", Self.switchedBranch) == "")
    #expect(try sbd.git(origin, "branch", "--list", Self.switchedBranch) != "")
  }

  /// `sb cleanup` removes git's record of the worktree and the switched branch. The delete then has only the remote
  /// branch left to remove, and the branch that sbd made the worktree on stays.
  @Test func deletesTheSessionAfterACleanupOfTheSwitchedBranch() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try switchToMergedHead(github, sbd, s)
    try sbd.sb("cleanup", s.id)
    #expect(try sbd.git(repo, "branch", "--list", Self.switchedBranch) == "")
    #expect(try sbd.git(origin, "branch", "--list", Self.switchedBranch) != "")

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(try sbd.git(origin, "branch", "--list", Self.switchedBranch) == "")
    #expect(try sbd.git(repo, "branch", "--list", Self.mergedBranch) != "")
  }

  /// The cleaned-up branch tracked a remote other than origin. `sb cleanup` deleted the branch's git config with the
  /// branch, so the delete takes the remote from the cleanup's record.
  @Test func deletesTheCleanedUpBranchFromTheRemoteThatItTracked() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    let mirror = try addRemote(sbd, repo, "mirror", url: "git@github.com:PostHog/posthog.git")
    try switchToMergedHead(github, sbd, s, remote: "mirror")
    try sbd.sb("cleanup", s.id)
    #expect(try sbd.git(repo, "branch", "--list", Self.switchedBranch) == "")
    #expect(try sbd.git(origin, "branch", "--list", Self.switchedBranch) == "")

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(try sbd.git(mirror, "branch", "--list", Self.switchedBranch) == "")
  }

  /// git no longer lists the worktree, and no cleanup recorded its branch. The branch that the poller last read is no
  /// evidence of what the worktree had checked out, with or without a later checkout, so the delete checks the
  /// session's own branch, which has no merged PR.
  @Test(arguments: [false, true])
  func refusesTheSwitchedBranchOfAWorktreeThatGitNoLongerLists(switchesAgain: Bool) throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try switchToMergedHead(github, sbd, s)
    if switchesAgain { try sbd.git(s.cwd, "checkout", "-q", "-b", "haacked/other") }
    try FileManager.default.removeItem(atPath: s.cwd)
    try sbd.git(repo, "worktree", "prune")

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("\(Self.mergedBranch) has no merged PR"), Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().map(\.id) == [s.id])
    #expect(try sbd.git(repo, "branch", "--list", Self.switchedBranch) != "")
    #expect(try sbd.git(origin, "branch", "--list", Self.switchedBranch) != "")
    #expect(try sbd.git(repo, "branch", "--list", Self.mergedBranch) != "")
  }

  /// A to-do that arrived while the worktree went keeps the session, after the delete recorded the switched branch and
  /// its remote. The second delete finds neither the folder nor git's record of it, and finishes on that branch.
  @Test func finishesADeleteOfTheSwitchedBranchThatALateToDoStopped() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    let mirror = try addRemote(sbd, repo, "mirror", url: "git@github.com:PostHog/posthog.git")
    try switchToMergedHead(github, sbd, s, remote: "mirror")
    sbd.hold("hold-removal-forget")
    let first = Outcome.detached { try sbd.deleteDoneSession(s.id) }
    try sbd.waitFor("the first delete to remove the worktree", timeout: 60) {
      !FileManager.default.fileExists(atPath: s.cwd)
    }
    let late = try sbd.addTodo(s.id, "close the incident")
    try sbd.release("hold-removal-forget")
    try #require(first.done.wait(timeout: .now() + 60) == .success)
    let stopped = try #require(first.result).get()
    #expect(stopped.status != 0)
    #expect(try sbd.client.sessions().map(\.id) == [s.id])

    let r = try sbd.run([
      "rm", s.id, "--worktree", "--delete-branch", "--delete-remote-branch", "--resolve", late.id,
    ])

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(try sbd.git(repo, "branch", "--list", Self.switchedBranch) == "")
    #expect(try sbd.git(mirror, "branch", "--list", Self.switchedBranch) == "")
    #expect(try sbd.git(origin, "branch", "--list", Self.mergedBranch) != "")
    #expect(try sbd.git(repo, "branch", "--list", Self.mergedBranch) != "")
  }

  /// sbd dies after the removal job dropped git's record of the worktree and before it deleted the switched branch.
  @Test func aRestartFinishesTheRemovalOfTheSwitchedBranch() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try switchToMergedHead(github, sbd, s)
    sbd.hold("hold-removal-released")
    #expect(queued(try sbd.queueRemoval([s.id], scope: "work", remoteBranch: true)) == [s.id])
    _ = try sbd.waitFor("the removal to record released", timeout: 60, fetch: { try sbd.removal(s.id) }) {
      $0["released"]?.bool == true
    }
    #expect(try sbd.localBranch(repo, Self.switchedBranch))

    sbd.killSbd()
    try sbd.release("hold-removal-released")
    try sbd.startSbd()

    try sbd.waitUntilGone(s.id)
    #expect(try !sbd.localBranch(repo, Self.switchedBranch))
    #expect(try sbd.git(origin, "branch", "--list", Self.switchedBranch) == "")
    #expect(try sbd.localBranch(repo, Self.mergedBranch))
  }

  /// Makes the switched branch track `url` in place of a remote's name, as `gh pr checkout` of a fork does. git
  /// rewrites `url` to a bare repo on disk. Returns that repo's path.
  private func trackURL(_ sbd: Instance, _ repo: String, _ url: String) throws -> String {
    let bare = try addRemote(sbd, repo, "mirror", url: url)
    try sbd.git(repo, "remote", "remove", "mirror")
    try sbd.git(repo, "config", "branch.\(Self.switchedBranch).remote", url)
    return bare
  }

  private static let tokenURL = "https://oauth2:s3cr3t@github.com/PostHog/posthog.git"

  /// A first delete removes the worktree, and a to-do that arrived meanwhile keeps the session. Whichever options
  /// that delete passed, it recorded the branch that the folder had checked out and the remote that the branch
  /// tracked. The second delete finds neither the folder nor git's record of it. It keeps the remote branch, with an
  /// error, when the first delete could record no branch or no remote, and never reads origin in its place.
  @Test(
    arguments: [
      ([], "mirror", .string("mirror"), true),
      (["--delete-branch"], "mirror", .string("mirror"), true),
      (["--delete-branch", "--delete-remote-branch"], "mirror", .string("mirror"), true),
      (["--delete-branch"], "url", .null, false),
      (["--delete-branch", "--delete-remote-branch"], "url", .null, false),
      ([], "detached", .null, false),
    ] as [([String], String, JSON, Bool)])
  func aSecondDeleteUsesTheBranchAndRemoteThatTheFirstRecorded(
    first: [String], tracks: String, recordedRemote: JSON, deletesRemote: Bool
  ) throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    var branch = Self.switchedBranch
    var remote = origin
    switch tracks {
    case "mirror":
      remote = try addRemote(sbd, repo, "mirror", url: "git@github.com:PostHog/posthog.git")
      try switchToMergedHead(github, sbd, s, remote: "mirror")
    case "url":
      try switchToMergedHead(github, sbd, s)
      _ = try trackURL(sbd, repo, Self.tokenURL)
    default:
      branch = Self.mergedBranch
      try sbd.git(s.cwd, "checkout", "-q", "--detach")
    }
    sbd.hold("hold-removal-forget")
    let firstDelete = Outcome.detached { try sbd.run(["rm", s.id, "--worktree"] + first) }
    try sbd.waitFor("the first delete to remove the worktree", timeout: 60) {
      !FileManager.default.fileExists(atPath: s.cwd)
    }
    let late = try sbd.addTodo(s.id, "close the incident")
    try sbd.release("hold-removal-forget")
    try #require(firstDelete.done.wait(timeout: .now() + 60) == .success)
    #expect(try #require(firstDelete.result).get().status != 0)
    #expect(try sbd.client.sessions().map(\.id) == [s.id])
    #expect(
      try sbd.events(s.id, kind: "worktree-removed").map(\.data) == [
        [
          "worktree": .string(s.cwd), "branch": tracks == "detached" ? .null : .string(branch),
          "remote": recordedRemote,
        ]
      ])

    let r = try sbd.run([
      "rm", s.id, "--worktree", "--delete-branch", "--delete-remote-branch", "--resolve", late.id,
    ])

    #expect(try sbd.client.sessions().isEmpty, Comment(rawValue: r.stderr))
    #expect(try !sbd.localBranch(repo, branch))
    #expect((try sbd.git(remote, "branch", "--list", branch) == "") == deletesRemote)
    if deletesRemote {
      #expect(r.status == 0, Comment(rawValue: r.stderr))
    } else {
      #expect(r.status != 0)
      #expect(r.stderr.contains("can't tell which remote \(branch) tracked"), Comment(rawValue: r.stderr))
      #expect(!r.stderr.contains("s3cr3t"), Comment(rawValue: r.stderr))
    }
  }

  /// A delete that kept the session recorded the switched branch. A resume then recreated the folder, which switched
  /// to another branch before it went again. The record no longer says what the folder had checked out, so the next
  /// delete checks the session's own branch, which has no merged PR.
  @Test func aRecreatedFolderCancelsTheBranchThatAnEarlierDeleteRecorded() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, _) = try doneSessionWithRemote(github)
    try switchToMergedHead(github, sbd, s)
    sbd.hold("hold-removal-forget")
    let firstDelete = Outcome.detached { try sbd.run(["rm", s.id, "--worktree"]) }
    try sbd.waitFor("the first delete to remove the worktree", timeout: 60) {
      !FileManager.default.fileExists(atPath: s.cwd)
    }
    let late = try sbd.addTodo(s.id, "close the incident")
    try sbd.release("hold-removal-forget")
    try #require(firstDelete.done.wait(timeout: .now() + 60) == .success)
    #expect(try sbd.events(s.id, kind: "worktree-removed").last?.data["branch"]?.string == Self.switchedBranch)
    try sbd.sb("resume", s.id, "--message", "go on")
    #expect(try sbd.git(s.cwd, "branch", "--show-current") == Self.switchedBranch)
    try sbd.stop(s.id)
    try sbd.git(s.cwd, "checkout", "-q", "-b", "haacked/other")
    try FileManager.default.removeItem(atPath: s.cwd)
    try sbd.git(repo, "worktree", "prune")

    let r = try sbd.run(["rm", s.id, "--worktree", "--delete-branch", "--resolve", late.id])

    #expect(r.status != 0)
    #expect(r.stderr.contains("\(Self.mergedBranch) has no merged PR"), Comment(rawValue: r.stderr))
    #expect(try sbd.localBranch(repo, Self.switchedBranch))
  }

  /// The folder went before the first delete: the user removed the worktree, or `sb cleanup` removed one that Supacode
  /// locked and kept its squash-merged branch. A to-do that arrived meanwhile keeps the session after the first delete
  /// removed the branch, and git's config of the branch with it. The second delete still finds the branch's remote.
  @Test(arguments: [false, true])
  func aSecondDeleteFindsTheRemoteOfABranchWhoseFolderWentBefore(cleanedUp: Bool) throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    let mirror = try addRemote(sbd, repo, "mirror", url: "git@github.com:PostHog/posthog.git")
    try sbd.git(s.cwd, "push", "-q", "-u", "mirror", Self.mergedBranch)
    try sbd.git(origin, "branch", "-D", Self.mergedBranch)
    if cleanedUp {
      _ = try sbd.useSupacodeStub()
      try sbd.lockForSupacode(repo, s.cwd)
      let cleanup = try sbd.run(["cleanup", s.id])
      #expect(cleanup.status == 0, Comment(rawValue: cleanup.stderr))
    } else {
      try sbd.git(repo, "worktree", "remove", "--force", s.cwd)
    }
    #expect(try sbd.localBranch(repo, Self.mergedBranch))
    sbd.hold("hold-removal-forget")
    let firstDelete = Outcome.detached { try sbd.run(["rm", s.id, "--worktree", "--delete-branch"]) }
    try sbd.waitFor("the first delete to remove the branch", timeout: 60) {
      try !sbd.localBranch(repo, Self.mergedBranch)
    }
    let late = try sbd.addTodo(s.id, "close the incident")
    try sbd.release("hold-removal-forget")
    try #require(firstDelete.done.wait(timeout: .now() + 60) == .success)
    #expect(try #require(firstDelete.result).get().status != 0)

    let r = try sbd.run([
      "rm", s.id, "--worktree", "--delete-branch", "--delete-remote-branch", "--resolve", late.id,
    ])

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(try sbd.git(mirror, "branch", "--list", Self.mergedBranch) == "")
  }

  /// The branch tracks a URL in place of a remote's name. git reads that URL after `insteadOf` and pushes to it after
  /// `pushInsteadOf`, so the repo that it reads has no such branch while the repo that it pushes to can have one.
  @Test(arguments: [true, false])
  func reportsTheBranchThatStaysWhereGitPushesATrackedURL(pushTargetHasBranch: Bool) throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, _) = try doneSessionWithRemote(github)
    try switchToMergedHead(github, sbd, s)
    _ = try trackURL(sbd, repo, Self.tokenURL)
    let fork = "\(sbd.home.path)/fork.git"
    try sbd.git(sbd.home.path, "init", "-q", "--bare", fork)
    if pushTargetHasBranch { try sbd.git(s.cwd, "push", "-q", fork, Self.switchedBranch) }
    try sbd.git(repo, "config", "url.\(fork).pushInsteadOf", Self.tokenURL)

    let r = try sbd.deleteDoneSession(s.id)

    #expect(try sbd.client.sessions().isEmpty, Comment(rawValue: r.stderr))
    #expect(try !sbd.localBranch(repo, Self.switchedBranch))
    #expect(!r.stderr.contains("s3cr3t"), Comment(rawValue: r.stderr))
    if pushTargetHasBranch {
      #expect(r.status != 0)
      #expect(r.stderr.contains("kept the remote branch"), Comment(rawValue: r.stderr))
      #expect(try sbd.git(fork, "branch", "--list", Self.switchedBranch) != "")
    } else {
      #expect(r.status == 0, Comment(rawValue: r.stderr))
    }
  }

  /// sbd quotes the arguments of a git that doesn't answer in time, in the error, the log, and the stall list. The
  /// value that a branch tracks can be a URL with a token, and the config can also name a remote by such a URL. Only
  /// `ls-remote`, which runs without a time limit, takes that value as an argument.
  @Test(arguments: [false, true])
  func passesATrackedURLToNoGitThatCanTimeOut(configNamesTheURL: Bool) throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try switchToMergedHead(github, sbd, s)
    _ = try trackURL(sbd, repo, Self.tokenURL)
    if configNamesTheURL {
      try sbd.git(repo, "config", "remote.\(Self.tokenURL).url", "https://github.com/PostHog/posthog.git")
    }
    let log = try sbd.logGitCalls()

    let plan = try sbd.client.call(
      "rm-plan", ["scope": "done", "targets": [.string(s.id)], "worktree": true, "remote_branch": true])
    let r = try sbd.deleteDoneSession(s.id)

    let item = try #require(plan["remove"]?.array?.first { $0["id"]?.string == s.id }, Comment(rawValue: plan.text))
    #expect(item["remoteBranch"] == .bool(false))
    let withToken = try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n").filter {
      $0.contains("s3cr3t")
    }
    #expect(!withToken.isEmpty)
    #expect(withToken.allSatisfy { $0.contains(" ls-remote ") }, Comment(rawValue: withToken.joined(separator: "\n")))
    #expect(!r.stderr.contains("s3cr3t"), Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty, Comment(rawValue: r.stderr))
    if configNamesTheURL {
      #expect(r.status != 0)
      #expect(r.stderr.contains("git can't read the URL of the remote"), Comment(rawValue: r.stderr))
      #expect(try sbd.git(origin, "branch", "--list", Self.switchedBranch) != "")
    } else {
      #expect(r.status == 0, Comment(rawValue: r.stderr))
    }
  }

  /// With Supacode's lock and no PR, `origin/HEAD` says which branch is the default. The branch stays when it is that
  /// branch, or when nothing says which one is.
  @Test(arguments: [("main", false), ("haacked/feature", true), (nil, true)] as [(String?, Bool)])
  func aSupacodeLockedDeleteKeepsABranchThatMayBeTheDefault(defaultBranch: String?, stays: Bool) throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.worktreeSession(repo, branch: "haacked/feature")
    _ = try sbd.useSupacodeStub()
    try sbd.lockForSupacode(repo, s.cwd, defaultBranch: defaultBranch)

    let r = try sbd.run(["rm", s.id, "--worktree", "--delete-branch"])

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
    #expect(try sbd.localBranch(repo, "haacked/feature") == stays)
  }

  /// The branch tracks a URL instead of a named remote, and that repo no longer has the branch.
  @Test func deletesASwitchedBranchThatTracksAURLWithoutTheBranch() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, _) = try doneSessionWithRemote(github)
    let bare = try addRemote(sbd, repo, "mirror", url: "https://oauth2:s3cr3t@github.com/PostHog/posthog.git")
    try switchToMergedHead(github, sbd, s)
    try sbd.git(
      repo, "config", "branch.\(Self.switchedBranch).remote", "https://oauth2:s3cr3t@github.com/PostHog/posthog.git")
    try sbd.git(repo, "remote", "remove", "mirror")
    #expect(try sbd.git(bare, "branch", "--list", Self.switchedBranch) == "")

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(!r.stderr.contains("s3cr3t"), Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(try sbd.git(repo, "branch", "--list", Self.switchedBranch) == "")
  }

  /// The contributor deleted the fork's branch after the merge, so no remote branch is left to keep.
  @Test func reportsNoKeptRemoteBranchWhenTheForksBranchIsAlreadyGone() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, _) = try doneSessionWithRemote(github)
    let fork = try addRemote(sbd, repo, "contributor", url: Self.forkURL)
    try switchToMergedHead(github, sbd, s, remote: "contributor", headOwner: "contributor")
    try sbd.git(fork, "branch", "-D", Self.switchedBranch)

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty)
  }

  /// `git push --delete` goes to the push URL, and `ls-remote` reads the fetch URL.
  @Test func keepsTheRemoteBranchWhenThePushURLNamesAFork() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    let fork = try addRemote(sbd, repo, "contributor", url: Self.forkURL)
    try switchToMergedHead(github, sbd, s)
    try sbd.git(s.cwd, "push", "-q", fork, Self.switchedBranch)
    try sbd.git(repo, "remote", "set-url", "--push", "origin", Self.forkURL)

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("origin is contributor/posthog"), Comment(rawValue: r.stderr))
    #expect(try sbd.git(fork, "branch", "--list", Self.switchedBranch) != "")
    #expect(try sbd.git(origin, "branch", "--list", Self.switchedBranch) != "")
  }

  /// `url.<base>.pushInsteadOf` sends the push to another repo than the one that the remote's URL names and that
  /// `ls-remote` reads.
  @Test func keepsTheRemoteBranchWhenAPushRewriteSendsThePushElsewhere() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try switchToMergedHead(github, sbd, s)
    let fork = "\(sbd.home.path)/fork.git"
    try sbd.git(sbd.home.path, "init", "-q", "--bare", fork)
    try sbd.git(s.cwd, "push", "-q", fork, Self.switchedBranch)
    try sbd.git(repo, "config", "url.\(fork).pushInsteadOf", "https://github.com/PostHog/posthog.git")

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status != 0)
    #expect(
      r.stderr.contains("kept the remote branch: origin is a URL that names no GitHub or GitLab repo"),
      Comment(rawValue: r.stderr))
    #expect(try sbd.git(fork, "branch", "--list", Self.switchedBranch) != "")
    #expect(try sbd.git(origin, "branch", "--list", Self.switchedBranch) != "")
  }

  /// `ls-remote` reads the fetch URL, which no longer has the branch. The fork that the push URL names still has it.
  @Test func reportsTheBranchThatStaysAtThePushURLWhenTheFetchURLHasNone() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    let fork = try addRemote(sbd, repo, "contributor", url: Self.forkURL)
    try switchToMergedHead(github, sbd, s)
    try sbd.git(s.cwd, "push", "-q", fork, Self.switchedBranch)
    try sbd.git(repo, "remote", "set-url", "--push", "origin", Self.forkURL)
    try sbd.git(origin, "branch", "-D", Self.switchedBranch)

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("kept the remote branch: origin is contributor/posthog"), Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(try sbd.git(fork, "branch", "--list", Self.switchedBranch) != "")
  }

  /// The worktree's own git config says that the branch tracks a fork. The main checkout's config names origin.
  @Test func keepsTheRemoteBranchWhenTheWorktreesOwnConfigTracksAFork() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    let fork = try addRemote(sbd, repo, "contributor", url: Self.forkURL)
    try switchToMergedHead(github, sbd, s)
    try sbd.git(s.cwd, "push", "-q", fork, Self.switchedBranch)
    try sbd.git(repo, "config", "extensions.worktreeConfig", "true")
    try sbd.git(s.cwd, "config", "--worktree", "branch.\(Self.switchedBranch).remote", "contributor")
    #expect(try sbd.git(repo, "config", "branch.\(Self.switchedBranch).remote") == "origin")

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status != 0)
    #expect(
      r.stderr.contains("kept the remote branch: contributor is contributor/posthog"), Comment(rawValue: r.stderr))
    #expect(try sbd.git(origin, "branch", "--list", Self.switchedBranch) != "")
    #expect(try sbd.git(fork, "branch", "--list", Self.switchedBranch) != "")
  }

  /// The folder is gone, so the worktree's own git config can no longer be read. The repo keeps config per worktree,
  /// so the main checkout's config does not show which remote the branch tracked there.
  @Test func keepsTheRemoteBranchOfAGoneWorktreeWhenTheRepoKeepsConfigPerWorktree() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try switchToMergedHead(github, sbd, s)
    try sbd.git(repo, "config", "extensions.worktreeConfig", "true")
    try FileManager.default.removeItem(atPath: s.cwd)

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("can't tell which remote"), Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(try sbd.git(repo, "branch", "--list", Self.switchedBranch) == "")
    #expect(try sbd.git(origin, "branch", "--list", Self.switchedBranch) != "")
  }

  /// git allows a branch name that ends in a no-break space. The folder has that branch checked out, at the tip of
  /// the merged PR's head, whose name differs only by that character.
  @Test func refusesABranchWhoseNameIsTheMergedHeadsPlusANoBreakSpace() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try switchToMergedHead(github, sbd, s)
    try sbd.git(s.cwd, "checkout", "-q", "-b", "\(Self.switchedBranch)\u{00A0}")

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("no merged PR has"), Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().map(\.id) == [s.id])
    #expect(FileManager.default.fileExists(atPath: s.cwd))
    #expect(try sbd.git(repo, "rev-parse", "--verify", "--quiet", "refs/heads/\(Self.switchedBranch)") != "")
    #expect(try sbd.git(origin, "branch", "--list", Self.switchedBranch) != "")
  }

  /// The poll read no default branch, so the switched branch is not known to be another branch than it.
  @Test func refusesASwitchedBranchWhenTheDefaultBranchIsUnread() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try switchToMergedHead(github, sbd, s)
    github.change(122896) {
      var repository = $0["repository"]?.object ?? [:]
      repository["defaultBranchRef"] = .null
      $0["repository"] = .object(repository)
    }
    try sbd.poll(all: true)
    let before = try placed(sbd, repo, s, origin)

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("has not read the base and default branches"), Comment(rawValue: r.stderr))
    #expect(try placed(sbd, repo, s, origin) == before)
    #expect(try sbd.git(repo, "branch", "--list", Self.switchedBranch) != "")
    #expect(try sbd.git(origin, "branch", "--list", Self.switchedBranch) != "")
  }

  /// The confirmation lists the remote branch only when the delete would remove it. A PR whose head is in a fork
  /// keeps its remote branch.
  @Test(arguments: [false, true])
  func thePreviewListsTheRemoteBranchOnlyWhenTheDeleteWouldRemoveIt(isCrossRepository: Bool) throws {
    let github = try FakeGitHub()
    let (sbd, _, s, _) = try doneSessionWithRemote(github)
    github.change(122896) { $0["isCrossRepository"] = .bool(isCrossRepository) }
    try switchToMergedHead(github, sbd, s)

    let plan = try sbd.client.call(
      "rm-plan", ["scope": "done", "targets": [.string(s.id)], "worktree": true, "remote_branch": true])

    let item = try #require(plan["remove"]?.array?.first { $0["id"]?.string == s.id }, Comment(rawValue: plan.text))
    #expect(item["branch"]?.string == Self.switchedBranch)
    #expect(item["remoteBranch"] == .bool(!isCrossRepository))
  }

  /// A remote URL on a host that sbd doesn't know can hold a token. The error reaches the transcript of a session
  /// that runs `sb rm`.
  @Test func keepsTheTokenOfAnUnknownRemoteURLOutOfTheError() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, _) = try doneSessionWithRemote(github)
    let url = "https://oauth2:s3cr3t@git.example.com/acme/widgets.git"
    let mirror = try addRemote(sbd, repo, "mirror", url: url)
    try switchToMergedHead(github, sbd, s)
    // The poller finds no PR for a branch that tracks this host, so the branch tracks it only after the poll.
    try sbd.git(s.cwd, "push", "-q", "-u", "mirror", Self.switchedBranch)

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("mirror is a URL that names no GitHub or GitLab repo"), Comment(rawValue: r.stderr))
    #expect(!r.stderr.contains("s3cr3t"), Comment(rawValue: r.stderr))
    #expect(try sbd.git(mirror, "branch", "--list", Self.switchedBranch) != "")
  }

  /// The PR's head is in another repo of the same owner, or the poll did not read which repo it is in. origin's branch
  /// of that name is then not known to be the PR's head.
  @Test(arguments: [JSON.bool(true), .null])
  func keepsTheRemoteBranchUnlessTheHeadIsInThePRsRepo(isCrossRepository: JSON) throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    github.change(122896) { $0["isCrossRepository"] = isCrossRepository }
    try switchToMergedHead(github, sbd, s)

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("isn't known to be in PostHog/posthog"), Comment(rawValue: r.stderr))
    #expect(try sbd.git(repo, "branch", "--list", Self.switchedBranch) == "")
    #expect(try sbd.git(origin, "branch", "--list", Self.switchedBranch) != "")
  }

  /// A PR from a fork's `main` has the name of the base branch as its head. A PR from the default branch into a
  /// release branch has the default branch as its head.
  @Test(arguments: [true, false])
  func refusesASwitchedBranchThatIsABaseBranch(isPRsBase: Bool) throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try switchToMergedHead(github, sbd, s)
    github.change(122896) {
      if isPRsBase {
        $0["baseRefName"] = .string(Self.switchedBranch)
      } else {
        var repository = $0["repository"]?.object ?? [:]
        repository["defaultBranchRef"] = ["name": .string(Self.switchedBranch)]
        $0["repository"] = .object(repository)
      }
    }
    try sbd.poll(all: true)
    #expect((try sbd.get(s.id).pr?.base == Self.switchedBranch) == isPRsBase)
    let before = try placed(sbd, repo, s, origin)

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("is a base branch of PostHog/posthog"), Comment(rawValue: r.stderr))
    #expect(try placed(sbd, repo, s, origin) == before)
    #expect(try sbd.git(repo, "branch", "--list", Self.switchedBranch) != "")
    #expect(try sbd.git(origin, "branch", "--list", Self.switchedBranch) != "")
  }

  /// The folder switched to a branch that no merged PR has as its head, so it may hold the only copy of the work.
  @Test func refusesASwitchedBranchWithNoMergedPR() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try sbd.git(s.cwd, "checkout", "-q", "-b", "haacked/other")
    try sbd.poll(all: true)
    #expect(try sbd.get(s.id).branch == "haacked/other")
    let before = try placed(sbd, repo, s, origin)

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("has haacked/other checked out"), Comment(rawValue: r.stderr))
    #expect(try placed(sbd, repo, s, origin) == before)
    #expect(try sbd.git(repo, "branch", "--list", "haacked/other") != "")
  }

  /// The folder switched to the head of #122896 and committed after the merge, so the commit is in no PR.
  @Test func refusesASwitchedBranchWithACommitAfterTheMerge() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    try switchToMergedHead(github, sbd, s)
    try sbd.commit(s.cwd, "later.txt")
    try sbd.git(s.cwd, "push", "-q", "origin", Self.switchedBranch)
    try sbd.poll(all: true)
    let before = try placed(sbd, repo, s, origin)
    let tip = try sbd.git(repo, "rev-parse", Self.switchedBranch)

    let r = try sbd.deleteDoneSession(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("not in its merged PR"), Comment(rawValue: r.stderr))
    #expect(try placed(sbd, repo, s, origin) == before)
    #expect(try sbd.git(repo, "rev-parse", Self.switchedBranch) == tip)
    #expect(try sbd.git(origin, "branch", "--list", Self.switchedBranch) != "")
  }

  @Test func deletesADoneSessionWhoseWorktreeAndBranchesExist() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s, origin) = try doneSessionWithRemote(github)
    let before = try placed(sbd, repo, s, origin)
    #expect(before.sessions == [s.id])
    #expect(!before.worktreeFiles.isEmpty)
    #expect(before.localBranch != "")
    #expect(before.remoteBranch != "")
    #expect(try sbd.deleteDoneSession(s.id).status == 0)
    let after = try placed(sbd, repo, s, origin)
    #expect(after.sessions.isEmpty)
    #expect(after.worktreeFiles.isEmpty)
    #expect(after.localBranch == "")
    #expect(after.remoteBranch == "")
  }

  @Test func leavesEverythingWhenTheWorktreeHasUncommittedFiles() throws {
    try refusesAndChangesNothing("uncommitted files") { _, _, s, _ in
      try "x".write(toFile: "\(s.cwd)/dirty.txt", atomically: true, encoding: .utf8)
    }
  }

  @Test func leavesEverythingWhenTheBranchHasACommitAfterTheMerge() throws {
    try refusesAndChangesNothing("not in its merged PR") { sbd, _, s, _ in
      try sbd.commit(s.cwd, "later.txt")
      try sbd.git(s.cwd, "push", "-q", "origin", Self.mergedBranch)
    }
  }

  @Test func leavesEverythingWhenTheWorktreeHasACommitOnNoBranch() throws {
    try refusesAndChangesNothing("not on a pushed branch") { sbd, _, s, _ in
      try sbd.git(s.cwd, "checkout", "-q", "--detach")
      try sbd.commit(s.cwd, "detached.txt")
    }
  }

  @Test func leavesEverythingWhenTheGoneWorktreeHasACommitOnNoBranch() throws {
    try refusesAndChangesNothing("Push them first") { sbd, _, s, _ in
      try sbd.git(s.cwd, "checkout", "-q", "--detach")
      try sbd.commit(s.cwd, "detached.txt")
      try FileManager.default.removeItem(atPath: s.cwd)
    }
  }

  @Test func leavesEverythingWhenTheWorktreeIsLocked() throws {
    try refusesAndChangesNothing("is a locked worktree") { sbd, repo, s, _ in
      try sbd.git(repo, "worktree", "lock", "--reason", "Supacode", s.cwd)
    }
  }

  @Test func leavesEverythingWhenAnotherSessionRunsInTheWorktree() throws {
    try refusesAndChangesNothing("also runs in") { sbd, repo, s, _ in
      _ = try sbd.worktreeSession(repo, branch: Self.mergedBranch)
    }
  }

  @Test func leavesEverythingWhenTheWorktreeIsDetachedFromTheBranch() throws {
    try refusesAndChangesNothing("checked out") { sbd, _, s, _ in
      try sbd.git(s.cwd, "checkout", "-q", "--detach", "HEAD~1")
    }
  }

  @Test func leavesEverythingWhenTheSessionHasAnOpenToDo() throws {
    try refusesAndChangesNothing("open to-do") { sbd, _, s, _ in
      _ = try sbd.addTodo(s.id, "tell Alex in #flags that the fix shipped")
    }
  }

  // MARK: To-dos

  private func paneRuns(_ t: Terminals, _ pane: String) throws -> Bool {
    try runCommand(t.tmux, ["-S", t.socket, "has-session", "-t", "=\(pane)"]).status == 0
  }

  /// Without --worktree, rm sends SIGTERM to claude once its checks pass. Only a claude that still runs after the
  /// refusal shows that the check came first.
  @Test(arguments: [false, true])
  func rmRefusesAnOpenToDoNamesItAndChangesNothing(worktree: Bool) throws {
    let sbd = try Instance()
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let first = try sbd.addTodo(s.id, "tell Alex in #flags that the fix shipped")
    let second = try sbd.addTodo(s.id, "close the incident")
    let pid = try #require(try sbd.waitFor(s.id, "claude's pid") { $0.claudePid != nil }.claudePid)
    let terminals = try sbd.client.terminals(s.id)
    try #require(try paneRuns(terminals, terminals.claude))
    try #require(try paneRuns(terminals, terminals.shell))

    let r = try sbd.run(["rm", s.id] + (worktree ? ["--worktree"] : []))

    #expect(r.status != 0)
    #expect(r.stderr.contains("\(s.name) (\(s.id)) has an open to-do"), Comment(rawValue: r.stderr))
    for todo in [first, second] {
      #expect(r.stderr.contains(todo.id), Comment(rawValue: r.stderr))
      #expect(r.stderr.contains("\"\(todo.text)\""), Comment(rawValue: r.stderr))
    }
    #expect(r.stderr.contains("sb note \(s.id) --resolve"), Comment(rawValue: r.stderr))
    #expect(
      r.stderr.contains("sb rm \(s.id)\(worktree ? " --worktree" : "") --resolve"), Comment(rawValue: r.stderr))
    sleep(1)
    #expect(Processes.exists(pid))
    #expect(try paneRuns(terminals, terminals.claude))
    #expect(try paneRuns(terminals, terminals.shell))
    #expect(try sbd.intact(s))
    #expect(try sbd.get(s.id).live)
    #expect(try sbd.isOpenTodo(s.id, first.id))
    #expect(try sbd.isOpenTodo(s.id, second.id))
    #expect(try sbd.resolvedTodos().isEmpty)
  }

  /// Claude can write a to-do whose text holds terminal escapes. The refusal prints them escaped.
  @Test func rmRefusalEscapesTheToDoText() throws {
    let sbd = try Instance()
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    _ = try sbd.addTodo(s.id, "done\u{1b}[2Kremoved", by: .claude)

    let r = try sbd.run(["rm", s.id])

    #expect(r.status != 0)
    #expect(r.stderr.contains("done\\u{1b}[2Kremoved"), Comment(rawValue: r.stderr))
    #expect(!r.stderr.contains("\u{1b}"), Comment(rawValue: r.stderr))
  }

  /// Two to-dos need two --resolve flags, and each one counts.
  @Test func rmResolveWithEveryOpenIdRemovesTheSessionAndKeepsTheRecord() throws {
    let sbd = try Instance()
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let first = try sbd.addTodo(s.id, "tell Alex in #flags that the fix shipped")
    let second = try sbd.addTodo(s.id, "close the incident", by: .claude)
    try sbd.addPlainNote(s.id, "stacked on #1190")

    let r = try sbd.run(["rm", s.id, "--worktree", "--resolve", first.id, "--resolve", second.id])

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
    let rows = try sbd.resolvedTodos()
    #expect(Set(rows.compactMap { $0["note"]?.string }) == [first.id, second.id])
    #expect(rows.count == 2)
    for row in rows {
      #expect(row["session"]?.string == s.id, Comment(rawValue: row.text))
      #expect(row["name"]?.string == s.name, Comment(rawValue: row.text))
      #expect(row["branch"]?.string == "haacked/feature", Comment(rawValue: row.text))
      #expect(row["how"]?.string == "resolved and deleted the session", Comment(rawValue: row.text))
    }
    #expect(rows.first { $0["note"]?.string == first.id }?["text"]?.string == first.text)
    #expect(rows.first { $0["note"]?.string == second.id }?["text"]?.string == second.text)
  }

  /// `resolve` must name exactly the session's open to-dos. Each other list refuses before anything stops.
  /// It resolves nothing.
  @Test func rmRefusesAResolveListThatIsNotTheOpenToDosAndResolvesNothing() throws {
    let sbd = try Instance()
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let first = try sbd.addTodo(s.id, "tell Alex in #flags that the fix shipped")
    let second = try sbd.addTodo(s.id, "close the incident")
    let plain = try sbd.addPlainNote(s.id, "stacked on #1190")
    let resolved = try sbd.addTodo(s.id, "update the runbook")
    try sbd.resolveTodo(s.id, resolved.id)
    let other = try sbd.new(name: "other")
    let elsewhere = try sbd.addTodo(other.id, "ping Ana")
    let rowsBefore = try sbd.resolvedTodoIds()
    let open: [JSON] = [.string(first.id), .string(second.id)]
    // shortId never uses 0. Therefore n00000 names no note.
    let lists: [(String, JSON)] = [
      ("a subset of the open ids", [.string(first.id)]),
      ("an unknown id", .array(open + ["n00000"])),
      ("a plain note's id", .array(open + [.string(plain.id)])),
      ("a resolved to-do's id", .array(open + [.string(resolved.id)])),
      ("another session's to-do", .array(open + [.string(elsewhere.id)])),
      ("another session's to-do in place of one", [.string(first.id), .string(elsewhere.id)]),
      ("a boolean", true),
    ]

    for (what, resolve) in lists {
      let message = failure(sbd, "rm", ["session": .string(s.id), "worktree": true, "resolve": resolve])

      #expect(message != "no error", "\(what)")
      #expect(try sbd.intact(s), "\(what)")
      #expect(try sbd.get(s.id).live, "\(what)")
      #expect(try sbd.isOpenTodo(s.id, first.id), "\(what)")
      #expect(try sbd.isOpenTodo(s.id, second.id), "\(what)")
      #expect(try sbd.storedNote(s.id, plain.id) == plain, "\(what)")
      #expect(try sbd.isOpenTodo(other.id, elsewhere.id), "\(what)")
      #expect(try sbd.resolvedTodoIds() == rowsBefore, "\(what)")
    }
  }

  /// The dialog sends the ids it showed. A to-do that arrived after that is not among them.
  @Test func aToDoAddedAfterTheIdsWereReadBlocksTheDelete() throws {
    let sbd = try Instance()
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let first = try sbd.addTodo(s.id, "tell Alex in #flags that the fix shipped")
    let shown = try sbd.get(s.id).openTodos.map(\.id)
    #expect(shown == [first.id])
    let late = try sbd.addTodo(s.id, "close the incident")

    let r = try sbd.run(["rm", s.id, "--worktree"] + shown.flatMap { ["--resolve", $0] })

    #expect(r.status != 0)
    #expect(r.stderr.contains(late.id), Comment(rawValue: r.stderr))
    #expect(r.stderr.contains("\"close the incident\""), Comment(rawValue: r.stderr))
    #expect(try sbd.intact(s))
    #expect(try sbd.isOpenTodo(s.id, first.id))
    #expect(try sbd.isOpenTodo(s.id, late.id))
    #expect(try sbd.resolvedTodos().isEmpty)
  }

  /// The stub writes notes.txt when SIGTERM arrives. Only the check after claude exits refuses.
  @Test(arguments: [false, true])
  func aRefusalForAnotherReasonLeavesTheToDoOpen(writtenAsClaudeStops: Bool) throws {
    let sbd = try Instance()
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let todo = try sbd.addTodo(s.id, "tell Alex in #flags that the fix shipped")
    if writtenAsClaudeStops {
      try sbd.sb("send", s.id, "onterm notes.txt")
      try sbd.waitFor(s.id, "the reply") { $0.lastReply == "I'll write notes.txt when I stop." }
    } else {
      try "x".write(toFile: "\(s.cwd)/notes.txt", atomically: true, encoding: .utf8)
    }

    let r = try sbd.run(["rm", s.id, "--worktree", "--resolve", todo.id])

    #expect(r.status != 0)
    #expect(r.stderr.contains("uncommitted"), Comment(rawValue: r.stderr))
    #expect(try sbd.intact(s))
    #expect(try sbd.isOpenTodo(s.id, todo.id))
    #expect(try sbd.resolvedTodos().isEmpty)
  }

  @Test func aStoreThatCannotDeleteTheSessionLeavesTheToDoOpenAndWritesNoRecord() throws {
    let sbd = try Instance()
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let todo = try sbd.addTodo(s.id, "tell Alex in #flags that the fix shipped")
    try sbd.block("DELETE", on: "sessions")

    let r = try sbd.run(["rm", s.id, "--worktree", "--resolve", todo.id])

    #expect(r.status != 0)
    #expect(r.stderr.contains("store is read-only"), Comment(rawValue: r.stderr))
    #expect(try sbd.intact(s))
    #expect(try sbd.isOpenTodo(s.id, todo.id))
    #expect(try sbd.resolvedTodos().isEmpty)
  }

  /// A resolve list must hold only note ids. Dropping the other elements would leave exactly the open ids.
  @Test func rmRefusesAResolveThatIsNotAListOfIds() throws {
    let sbd = try Instance()
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let first = try sbd.addTodo(s.id, "tell Alex in #flags that the fix shipped")
    let second = try sbd.addTodo(s.id, "close the incident")
    let lists: [(String, JSON)] = [
      ("the open ids and a number", [.string(first.id), .string(second.id), 1]),
      ("the open ids and null", [.string(first.id), .string(second.id), .null]),
      ("one id as a string", .string(first.id)),
    ]

    for (what, resolve) in lists {
      let message = failure(sbd, "rm", ["session": .string(s.id), "worktree": true, "resolve": resolve])

      #expect(message.contains("resolve is a list of note ids"), "\(what): \(message)")
      #expect(try sbd.intact(s), "\(what)")
      #expect(try sbd.isOpenTodo(s.id, first.id), "\(what)")
      #expect(try sbd.isOpenTodo(s.id, second.id), "\(what)")
      #expect(try sbd.resolvedTodos().isEmpty, "\(what)")
    }
  }

  /// The check before the stop runs the inserts too. A store that refuses the record therefore refuses the delete first.
  @Test func aStoreThatCannotRecordTheResolutionRefusesBeforeAnythingStops() throws {
    let sbd = try Instance()
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let todo = try sbd.addTodo(s.id, "tell Alex in #flags that the fix shipped")
    try sbd.block("INSERT", on: "resolved_todos")

    let r = try sbd.run(["rm", s.id, "--worktree", "--resolve", todo.id])

    #expect(r.status != 0)
    #expect(r.stderr.contains("store is read-only"), Comment(rawValue: r.stderr))
    #expect(try sbd.intact(s))
    #expect(try sbd.get(s.id).live)
    #expect(try sbd.isOpenTodo(s.id, todo.id))
  }

  @Test func rmResolveInsideClaudeCodeExitsWithAnErrorAndChangesNothing() throws {
    let sbd = try Instance()
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let todo = try sbd.addTodo(s.id, "tell Alex in #flags that the fix shipped")

    let r = try sbd.run(["rm", s.id, "--worktree", "--resolve", todo.id], env: ["CLAUDECODE": "1"])

    #expect(r.status != 0)
    #expect(try sbd.intact(s))
    #expect(try sbd.get(s.id).live)
    #expect(try sbd.isOpenTodo(s.id, todo.id))
    #expect(try sbd.resolvedTodos().isEmpty)
  }

  @Test func rmRequestWithResolveByClaudeRefusesAndChangesNothing() throws {
    let sbd = try Instance()
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let todo = try sbd.addTodo(s.id, "tell Alex in #flags that the fix shipped")

    let message = failure(
      sbd, "rm",
      ["session": .string(s.id), "worktree": true, "resolve": [.string(todo.id)], "by": "claude"])

    #expect(message.contains("Only you can resolve a to-do."), Comment(rawValue: message))
    #expect(try sbd.intact(s))
    #expect(try sbd.get(s.id).live)
    #expect(try sbd.isOpenTodo(s.id, todo.id))
    #expect(try sbd.resolvedTodos().isEmpty)
  }

  @Test func rmRemovesASessionWhoseNotesArePlainOrResolvedToDos() throws {
    let sbd = try Instance()
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    try sbd.addPlainNote(s.id, "stacked on #1190")
    let todo = try sbd.addTodo(s.id, "tell Alex in #flags that the fix shipped")
    try sbd.resolveTodo(s.id, todo.id)

    let r = try sbd.deleteSession(s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try sbd.client.sessions().isEmpty)
    #expect(try sbd.resolvedTodos().map { $0["how"]?.string } == ["resolved"])
  }
}
