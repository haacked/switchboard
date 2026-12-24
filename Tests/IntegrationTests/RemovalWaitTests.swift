import Foundation
import SwitchboardCore
import Testing

/// Whether the refusal's entry for the pid holds the word, such as a parent's pid or a session's id. The entry starts
/// at the pid and its parenthesis, and the reason follows the command and the use.
private func namesInReason(_ text: String, _ pid: pid_t, _ word: String) -> Bool {
  text.contains(try! Regex("\\b\(pid) \\(.*\\b\(word)\\b"))
}

@Suite(.blocking(timeLimit: .seconds(120))) struct RemovalWaitTests: RemovesWorktrees {
  private func expectKept(_ sbd: Instance, _ repo: String, _ s: SessionSummary) throws {
    #expect(try sbd.client.sessions().map(\.id).contains(s.id))
    #expect(FileManager.default.fileExists(atPath: s.cwd))
    #expect(try sbd.localBranchExists(repo, Instance.mergedBranch))
    #expect(try sbd.cleanupCount(s.id) == 0)
  }

  /// Runs `start`, which starts processes as children of the test runner and registers them with the strays, and
  /// waits until each runs sleep. The removal must refuse, name each pid with its live parent as the reason, leave
  /// the session, the folder, and the branch, and send no signal to the processes. Once the test kills them, a
  /// retry must remove the worktree. A live parent comes before every environment read in the reason order, so the
  /// reason is the same on this Mac and on CI.
  private func expectRefusalUntilTheyExit(
    _ how: WorktreeRemoval, naming use: String? = nil,
    _ start: (Instance, SessionSummary, Terminals, Strays) throws -> Void
  ) throws {
    let github = try FakeGitHub()
    let (sbd, repo, s) = try finishedSession(github, config: Instance.shortStopWait)
    let terminals = try sbd.client.terminals(s.id)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    try start(sbd, s, terminals, strays)
    let pids = try sbd.waitFor("the started processes to run sleep", fetch: strays.pids) {
      !$0.isEmpty && $0.allSatisfy(runsSleep)
    }

    let r = try sbd.removeWorktree(how, s.id)

    try #require(r.status != 0, Comment(rawValue: r.stderr))
    for pid in pids {
      #expect(names(r.stderr, pid), Comment(rawValue: "\(pid) is not in: \(r.stderr)"))
      #expect(!r.stderr.contains("\(pid) (?, "), Comment(rawValue: "no command for \(pid): \(r.stderr)"))
      #expect(namesInReason(r.stderr, pid, String(getpid())), Comment(rawValue: "no parent for \(pid): \(r.stderr)"))
      #expect(Processes.exists(Int(pid)), "sbd ended \(pid)")
    }
    if let use, let folder = realPath(s.cwd) {
      #expect(r.stderr.contains(", \(use) \(folder)"), Comment(rawValue: r.stderr))
    }
    try expectKept(sbd, repo, s)

    strays.killAll()
    try sbd.waitFor("the started processes to exit") { pids.allSatisfy { !Processes.exists(Int($0)) } }

    let retry = try sbd.removeWorktree(how, s.id)

    #expect(retry.status == 0, Comment(rawValue: retry.stderr))
    try expectRemoved(how, sbd, s)
  }

  /// Runs `start`, which starts processes, registers them with the strays, and returns the check that tells when
  /// each has reached the state the test needs. The removal must succeed and leave each process running.
  private func expectRemovalWhileTheyRun(
    _ how: WorktreeRemoval, _ start: (SessionSummary, Strays) throws -> (pid_t) -> Bool
  ) throws {
    let github = try FakeGitHub()
    let (sbd, _, s) = try finishedSession(github)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let ready = try start(s, strays)
    let pids = try sbd.waitFor("the started processes to start", fetch: strays.pids) {
      !$0.isEmpty && $0.allSatisfy(ready)
    }

    let r = try sbd.removeWorktree(how, s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    try expectRemoved(how, sbd, s)
    for pid in pids { #expect(Processes.exists(Int(pid)), "sbd ended \(pid)") }
  }

  // MARK: claude that has not exited

  /// The stub outlives the first 4 s wait and exits within the retry's wait. The refusal leaves the Claude pane
  /// open, which is how the retry finds that claude.
  @Test func rmRefusesAClaudeThatHasNotExitedAfterTheWait() throws {
    let sbd = try Instance(config: Instance.lingerStopWait)
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.worktreeSession(repo)
    try sbd.sb("send", s.id, "linger 6")
    try sbd.waitFor(s.id, "the reply") { $0.lastReply == "I'll linger 6 s when I stop." }
    let pid = try #require(try sbd.waitFor(s.id, "claude's pid") { $0.claudePid != nil }.claudePid)
    let terminals = try sbd.client.terminals(s.id)

    let r = try sbd.deleteSession(s.id)

    try #require(r.status != 0, Comment(rawValue: r.stderr))
    #expect(r.stderr.contains("has not exited"), Comment(rawValue: r.stderr))
    #expect(try sbd.intact(s))
    #expect(try sbd.localBranchExists(repo, "haacked/feature"))
    #expect(Processes.exists(pid))
    #expect(try paneExists(terminals, terminals.claude))
    #expect(try !paneExists(terminals, terminals.shell))

    let retry = try sbd.deleteSession(s.id)

    #expect(retry.status == 0, Comment(rawValue: retry.stderr))
    #expect(!Processes.exists(pid))
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
    #expect(try !sbd.client.sessions().map(\.id).contains(s.id))
    #expect(try !paneExists(terminals, terminals.claude))
  }

  /// The stub writes notes.txt when SIGTERM arrives, which is after the first check passed. Only the check after
  /// claude exits can find it.
  @Test func rmRefusesAnUntrackedFileThatClaudeWritesAsItStops() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.worktreeSession(repo)
    try sbd.sb("send", s.id, "onterm notes.txt")
    try sbd.waitFor(s.id, "the reply") { $0.lastReply == "I'll write notes.txt when I stop." }
    let file = "\(s.cwd)/notes.txt"
    #expect(!FileManager.default.fileExists(atPath: file))

    let r = try sbd.deleteSession(s.id)

    try #require(r.status != 0, Comment(rawValue: r.stderr))
    #expect(r.stderr.contains("uncommitted"), Comment(rawValue: r.stderr))
    #expect(FileManager.default.fileExists(atPath: file))
    #expect(try sbd.intact(s))
    #expect(try sbd.localBranchExists(repo, "haacked/feature"))
  }

  // MARK: Processes of the session that outlive claude

  /// The process runs in / and opens nothing in the worktree, so only its descent from the shell pane, recorded
  /// when the stop begins, finds it. The subshell runs in the background and execs sleep, so it stays the shell's
  /// child with the pid that `$!` names.
  @Test(arguments: WorktreeRemoval.allCases)
  func stopsAShellPaneProcessOutsideTheFolder(_ how: WorktreeRemoval) throws {
    try expectStopAndRemoval(how) { sbd, _, terminals, strays in
      strays.pidFiles = ["root.pid"]
      try sbd.typeInShell(
        terminals,
        "(cd / && exec /usr/bin/nohup /bin/sleep 100 >/dev/null 2>&1) & echo $! > \"$SB_HOME/root.pid\"")
    }
  }

  /// The process descends from no pane, so only its working folder in the worktree finds it.
  @Test(arguments: WorktreeRemoval.allCases)
  func refusesUntilAProcessWorkingInTheFolderExits(_ how: WorktreeRemoval) throws {
    try expectRefusalUntilTheyExit(how, naming: "cwd") { _, s, _, strays in
      try strays.spawn("/bin/sleep", ["100"], cwd: s.cwd)
    }
  }

  /// The process descends from no pane and runs in /, so only its open a.txt finds it. a.txt is committed, so the
  /// uncommitted-file check passes.
  @Test(arguments: WorktreeRemoval.allCases)
  func refusesUntilAProcessWithAFileOpenInTheFolderExits(_ how: WorktreeRemoval) throws {
    try expectRefusalUntilTheyExit(how, naming: "open file") { _, s, _, strays in
      try strays.spawn("/bin/sh", ["-c", "exec 3<\"$1\"; exec /bin/sleep 100", "sh", "\(s.cwd)/a.txt"], cwd: "/")
    }
  }

  /// The process descends from no pane and runs, in /, a copy of sleep in the worktree's .build, so only its
  /// program finds it. Git ignores .build through info/exclude, and cleanup counts it as a build's output, so the
  /// file checks pass.
  @Test(arguments: WorktreeRemoval.allCases)
  func refusesUntilAProcessWhoseProgramIsInTheFolderExits(_ how: WorktreeRemoval) throws {
    try expectRefusalUntilTheyExit(how, naming: "program") { sbd, s, _, strays in
      let exclude = try sbd.git(s.cwd, "rev-parse", "--path-format=absolute", "--git-path", "info/exclude")
      try FileManager.default.createDirectory(
        atPath: (exclude as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
      try ".build/\n".write(toFile: exclude, atomically: true, encoding: .utf8)
      try copySleep(to: "\(s.cwd)/.build/sleep")
      try strays.spawn("\(s.cwd)/.build/sleep", ["100"], cwd: "/")
    }
  }

  // MARK: Processes that use the folder without blocking

  /// A file watcher such as Supacode holds the worktree open as a directory for as long as it runs. The process
  /// runs in / and holds only that directory handle, so the removal goes ahead and sends it no signal.
  @Test(arguments: WorktreeRemoval.allCases)
  func removesWhileAProcessHoldsOnlyTheFolderOpenAsADirectory(_ how: WorktreeRemoval) throws {
    try expectRemovalWhileTheyRun(how) { s, strays in
      try strays.spawn("/bin/sh", ["-c", "exec 3<\"$1\"; exec /bin/sleep 100", "sh", s.cwd], cwd: "/")
      return runsSleep
    }
  }

  /// `git push` over ssh with ControlPersist leaves a master process that keeps the worktree as its working
  /// folder and renames itself `ssh: <socket> [mux]`. The fake is a copy of sleep named ssh, outside the worktree,
  /// that bash execs under that name.
  @Test(arguments: WorktreeRemoval.allCases)
  func removesWhileAnSSHMultiplexerWorksInTheFolder(_ how: WorktreeRemoval) throws {
    try expectRemovalWhileTheyRun(how) { s, strays in
      let bin = "\(strays.sbd.home.path)/fake-ssh"
      try copySleep(to: "\(bin)/ssh")
      try strays.spawn(
        "/bin/bash", ["-c", "exec -a \"ssh: $0/sock [mux]\" \"$0/ssh\" 100", bin], cwd: s.cwd)
      return { pid in
        guard let r = try? runCommand("/bin/ps", ["-ww", "-o", "args=", "-p", String(pid)]) else { return false }
        return r.stdout.hasPrefix("ssh: ")
      }
    }
  }

  /// `held` keeps the stub from starting the turn that reports the job, which would refuse as a running turn.
  @Test(arguments: WorktreeRemoval.allCases)
  func removesWhenTheJobExitsDuringTheWait(_ how: WorktreeRemoval) throws {
    let github = try FakeGitHub()
    let (sbd, _, s) = try finishedSession(github)
    let strays = Strays(sbd)
    strays.pidFiles = ["job.pid"]
    defer { strays.killAll() }
    try sbd.sb("send", s.id, "background 2 held")
    try sbd.waitFor(s.id, "the turn that starts the job") { $0.lastReply == "Started a job of 2 s." }
    let job = try #require(strays.pids()?.first)
    try #require(Processes.exists(Int(job)), "the job ended before the removal began")

    let r = try sbd.removeWorktree(how, s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(!Processes.exists(Int(job)))
    try expectRemoved(how, sbd, s)
  }

  /// The process descends from no pane, so only the folder scan's retry can see it exit.
  @Test(arguments: WorktreeRemoval.allCases)
  func removesWhenAProcessInTheFolderExitsDuringTheWait(_ how: WorktreeRemoval) throws {
    let github = try FakeGitHub()
    let (sbd, _, s) = try finishedSession(github)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    try strays.spawn("/bin/sleep", ["3"], cwd: s.cwd)

    let r = try sbd.removeWorktree(how, s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    try expectRemoved(how, sbd, s)
  }

  // MARK: Leftovers that launchd adopted

  /// The check for uncommitted files runs before the pane stop, so a dirty worktree refuses before sbd signals any
  /// process, even one that is the session's own.
  @Test(arguments: WorktreeRemoval.allCases)
  func refusesADirtyWorktreeBeforeItStopsAnOwnOrphan(_ how: WorktreeRemoval) throws {
    let github = try FakeGitHub()
    let (sbd, repo, s) = try finishedSession(github, config: Instance.shortStopWait)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let orphan = try startOrphan(s, strays)
    try "draft".write(toFile: "\(s.cwd)/notes.txt", atomically: true, encoding: .utf8)

    let r = try sbd.removeWorktree(how, s.id)

    try #require(r.status != 0, Comment(rawValue: r.stderr))
    #expect(r.stderr.contains("uncommitted"), Comment(rawValue: r.stderr))
    #expect(runsSleep(orphan), "sbd ended \(orphan)")
    try expectKept(sbd, repo, s)
  }

  /// The child of the test runner has a live parent, so it is not a leftover. sbd stops leftovers only when every
  /// process in the folder is one, so it refuses and sends the orphan no signal either.
  @Test(arguments: WorktreeRemoval.allCases)
  func refusesAndSparesTheOrphanWhileAProcessWithALiveParentWorksInTheFolder(_ how: WorktreeRemoval) throws {
    let github = try FakeGitHub()
    let (sbd, repo, s) = try finishedSession(github, config: Instance.shortStopWait)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let orphan = try startOrphan(s, strays)
    try strays.spawn("/bin/sleep", ["100"], cwd: s.cwd)
    let child = try #require(strays.spawned.last).processIdentifier
    try sbd.waitFor("\(child) to run sleep") { runsSleep(child) }

    let r = try sbd.removeWorktree(how, s.id)

    try #require(r.status != 0, Comment(rawValue: r.stderr))
    #expect(names(r.stderr, child), Comment(rawValue: "\(child) is not in: \(r.stderr)"))
    #expect(namesInReason(r.stderr, child, String(getpid())), Comment(rawValue: "no parent for \(child): \(r.stderr)"))
    #expect(runsSleep(orphan), "sbd ended \(orphan)")
    #expect(runsSleep(child), "sbd ended \(child)")
    try expectKept(sbd, repo, s)
  }

  /// The orphan's environment holds the id of another session of this sbd, whose own worktree is elsewhere. launchd is
  /// its parent and it started after the session, but sbd refuses and sends it no signal.
  @Test(arguments: WorktreeRemoval.allCases)
  func refusesAndSparesAnOrphanThatAnotherSessionStarted(_ how: WorktreeRemoval) throws {
    let github = try FakeGitHub()
    let (sbd, repo, s) = try finishedSession(github, config: Instance.shortStopWait)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let other = try sbd.worktreeSession(repo, branch: "haacked/other")
    try #require(other.cwd != s.cwd)
    let orphan = try startOrphan(s, strays, sessionId: other.id)

    let r = try sbd.removeWorktree(how, s.id)

    try #require(r.status != 0, Comment(rawValue: r.stderr))
    #expect(names(r.stderr, orphan), Comment(rawValue: "\(orphan) is not in: \(r.stderr)"))
    #expect(
      namesInReason(r.stderr, orphan, other.id),
      Comment(rawValue: "no other session for \(orphan): \(r.stderr)"))
    #expect(runsSleep(orphan), "sbd ended \(orphan)")
    try expectKept(sbd, repo, s)
  }

  // MARK: To-dos

  /// Starts `sleep 100` in the session's folder and waits until it runs sleep. The folder scan then holds the pane
  /// stop until the test kills it, or for 5 s.
  private func holdFolder(_ sbd: Instance, _ s: SessionSummary) throws -> Strays {
    let strays = Strays(sbd)
    try strays.spawn("/bin/sleep", ["100"], cwd: s.cwd)
    _ = try sbd.waitFor("the stray to run sleep", fetch: strays.pids) { !$0.isEmpty && $0.allSatisfy(runsSleep) }
    return strays
  }

  /// The to-do arrives after rm's first check, while the stop waits for the folder. The worktree goes, and the
  /// record and the to-do stay. A second rm that resolves the to-do finishes the delete.
  @Test func rmKeepsTheRecordWhenAToDoArrivesDuringThePaneStop() throws {
    let sbd = try Instance()
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let terminals = try sbd.client.terminals(s.id)
    let strays = try holdFolder(sbd, s)
    defer { strays.killAll() }

    let removal = Outcome<CommandResult>.detached { try sbd.deleteSession(s.id) }
    // finishPaneStop closes the Claude pane just before it waits for the folder.
    try sbd.waitFor("the stop to close the Claude pane") { try !paneExists(terminals, terminals.claude) }
    let todo = try sbd.addTodo(s.id, "tell Alex in #flags that the fix shipped")
    strays.killAll()
    try #require(removal.done.wait(timeout: .now() + 60) == .success, "rm did not return")
    let r = try #require(try removal.result?.get())

    #expect(r.status != 0)
    #expect(
      r.stderr.contains(
        "Removed the worktree of \(s.name) (\(s.id)) and kept the session, because it has an open to-do"),
      Comment(rawValue: r.stderr))
    #expect(r.stderr.contains(todo.id), Comment(rawValue: r.stderr))
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
    #expect(try sbd.client.sessions().map(\.id).contains(s.id))
    #expect(try sbd.isOpenTodo(s.id, todo.id))
    #expect(try sbd.resolvedTodos().isEmpty)

    let retry = try sbd.run(["rm", s.id, "--resolve", todo.id])

    #expect(retry.status == 0, Comment(rawValue: retry.stderr))
    #expect(try !sbd.client.sessions().map(\.id).contains(s.id))
    #expect(try sbd.resolvedTodoIds() == [todo.id])
  }

  /// `rm --delete-branch` deletes the branch before its last to-do check. A late refusal names the branch too.
  @Test func aLateToDoRefusalNamesTheBranchThatRmDeleted() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s) = try finishedSession(github)
    let terminals = try sbd.client.terminals(s.id)
    let strays = try holdFolder(sbd, s)
    defer { strays.killAll() }

    let removal = Outcome<CommandResult>.detached { try sbd.deleteSessionAndBranch(s.id) }
    try sbd.waitFor("the stop to close the Claude pane") { try !paneExists(terminals, terminals.claude) }
    let todo = try sbd.addTodo(s.id, "tell Alex in #flags that the fix shipped")
    strays.killAll()
    try #require(removal.done.wait(timeout: .now() + 60) == .success, "rm did not return")
    let r = try #require(try removal.result?.get())

    #expect(r.status != 0)
    #expect(
      r.stderr.contains(
        "Removed the worktree and the local branch of \(s.name) (\(s.id)) and kept the session, because it has an open to-do"
      ),
      Comment(rawValue: r.stderr))
    #expect(try !sbd.localBranchExists(repo, Instance.mergedBranch))
    #expect(try sbd.client.sessions().map(\.id).contains(s.id))
    #expect(try sbd.isOpenTodo(s.id, todo.id))
  }

  /// The folder scan refuses after the pane stop began, which is after the first check accepted the to-do's id.
  @Test func aRefusalAfterThePaneStopBeganLeavesTheToDoOpen() throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let todo = try sbd.addTodo(s.id, "tell Alex in #flags that the fix shipped")
    let strays = try holdFolder(sbd, s)
    defer { strays.killAll() }

    let r = try sbd.run(["rm", s.id, "--worktree", "--resolve", todo.id])

    #expect(r.status != 0)
    #expect(r.stderr.contains("still run"), Comment(rawValue: r.stderr))
    #expect(FileManager.default.fileExists(atPath: s.cwd))
    #expect(try sbd.client.sessions().map(\.id).contains(s.id))
    #expect(try sbd.isOpenTodo(s.id, todo.id))
    #expect(try sbd.resolvedTodos().isEmpty)
  }

  // MARK: removal from inside the session

  /// A stop would close the shell pane and send SIGTERM to claude, then wait for the sb that sent the request,
  /// which waits for sbd. The refusal must come before anything stops. The shell pane runs `sb cleanup` with no turn
  /// running, which leaves the guard as the only refusal. `SelfRemovalTests` covers `sb rm --worktree`.
  @Test func refusesAStopFromInsideTheSession() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s) = try finishedSession(github)
    let terminals = try sbd.client.terminals(s.id)
    let claude = try #require(try sbd.waitFor(s.id, "claude's pid") { $0.claudePid != nil }.claudePid)
    try sbd.writeSbScript("self-stop", ["cleanup", s.id, "--json"])

    try sbd.typeInShell(terminals, "sh \"$SB_HOME/self-stop.sh\"")
    let r = try sbd.scriptResult("self-stop")

    #expect(r.status != 0, Comment(rawValue: r.stdout))
    #expect(r.stderr.contains(insideRefusal("sb cleanup", s)), Comment(rawValue: r.stderr))
    #expect(try paneExists(terminals, terminals.claude))
    #expect(try paneExists(terminals, terminals.shell))
    #expect(Processes.exists(claude), "sbd ended claude")
    #expect(try sbd.get(s.id).claudePid == claude)
    try expectKept(sbd, repo, s)
  }

  /// `rm` without `--worktree` stops no pane before it forgets the session, so the guard does not apply. nohup
  /// keeps sb running when forgetting the session closes the shell pane.
  @Test func rmWithoutWorktreeWorksFromTheShellPane() throws {
    let github = try FakeGitHub()
    let (sbd, repo, s) = try finishedSession(github)
    let terminals = try sbd.client.terminals(s.id)
    try sbd.writeSbScript("self-rm", ["rm", s.id, "--json"])

    try sbd.typeInShell(terminals, "nohup sh \"$SB_HOME/self-rm.sh\" >/dev/null 2>&1 &")

    let r = try sbd.scriptResult("self-rm")
    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try !sbd.client.sessions().map(\.id).contains(s.id))
    #expect(FileManager.default.fileExists(atPath: s.cwd))
    #expect(try sbd.localBranchExists(repo, Instance.mergedBranch))
  }
}
