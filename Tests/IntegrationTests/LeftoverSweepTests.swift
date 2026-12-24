import Foundation
import SwitchboardCore
import Testing

/// The gate file that holds the sweep of a session that was marked done.
private let holdSweep = "hold-sweep"

/// The two requests that stop a session's own processes and keep its folder.
enum KeptFolder: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case done
  case rm

  var testDescription: String { self == .done ? "sb done" : "sb rm" }
}

/// Which processes sbd stops when a session is marked done, when a removal keeps the worktree, and when the worktree
/// was deleted before the removal. Each orphan stands for a server that detached itself, as `dmypy run` starts one.
@Suite(.blocking(timeLimit: .seconds(120))) struct LeftoverSweepTests {
  /// Starts an orphan whose pid file has its own name, so one test can start several.
  private func orphan(_ sbd: Instance, _ s: SessionSummary, sessionId: String? = nil) throws -> (Strays, pid_t) {
    let strays = Strays(sbd)
    return (strays, try startOrphan(s, strays, sessionId: sessionId))
  }

  /// Marks a new session done and waits until sbd stopped its orphan. Sweeps run one at a time, so every sweep that
  /// was queued before this one has ended.
  private func finishSweeps(_ sbd: Instance) throws {
    let repo = try Repos.create("\(sbd.home.path)/barrier", origin: "https://github.com/x/barrier.git")
    let s = try sbd.worktreeSession(repo, branch: "haacked/barrier")
    let (strays, pid) = try orphan(sbd, s)
    defer { strays.killAll() }
    try sbd.sb("done", s.id)
    try expectStopped(sbd, [pid])
  }

  /// Sends the request, and waits until the sweep that `done` queues has ended.
  func request(_ how: KeptFolder, _ sbd: Instance, _ s: SessionSummary) throws {
    try sbd.sb(how.rawValue, s.id)
    if how == .done { try finishSweeps(sbd) }
  }

  @Test(arguments: KeptFolder.allCases)
  func stopsAnOrphanAndKeepsTheFolder(_ how: KeptFolder) throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let (strays, pid) = try orphan(sbd, s)
    defer { strays.killAll() }

    try sbd.sb(how.rawValue, s.id)

    try expectStopped(sbd, [pid])
    #expect(FileManager.default.fileExists(atPath: "\(s.cwd)/.git"))
  }

  /// The orphan works in the worktree, so only its `SB_SESSION_ID` tells that another session started it.
  @Test(arguments: KeptFolder.allCases)
  func sparesAnOrphanThatAnotherSessionStarted(_ how: KeptFolder) throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let (strays, pid) = try orphan(sbd, s, sessionId: "swb_other")
    defer { strays.killAll() }

    try request(how, sbd, s)

    #expect(Processes.exists(Int(pid)), "sbd ended \(pid)")
  }

  /// `hogli watch` serves the whole Mac from the main checkout, with the `SB_SESSION_ID` of the session that
  /// happened to start it.
  @Test(arguments: KeptFolder.allCases)
  func sparesAMarkedOrphanInAMainCheckout(_ how: KeptFolder) throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.client.call("new", ["path": .string(repo), "prompt": "hello"], as: SessionSummary.self)
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }
    let (strays, pid) = try orphan(sbd, s)
    defer { strays.killAll() }

    try request(how, sbd, s)

    #expect(Processes.exists(Int(pid)), "sbd ended \(pid)")
  }

  @Test(arguments: KeptFolder.allCases)
  func sparesAMarkedOrphanThatWorksOutsideTheWorktree(_ how: KeptFolder) throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let pid = try startOrphan(s, strays, "cd / && { \"$2\" 100 </dev/null >/dev/null 2>&1 & echo $! > \"$1\"; }")

    try request(how, sbd, s)

    #expect(Processes.exists(Int(pid)), "sbd ended \(pid)")
  }

  /// The parent stands for an editor that the session's shell opened: it runs on outside the worktree, and its child
  /// works in the worktree with the session's `SB_SESSION_ID`.
  @Test(arguments: KeptFolder.allCases)
  func sparesAMarkedProcessWhoseParentStillRuns(_ how: KeptFolder) throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let strays = Strays(sbd)
    strays.pidFiles = ["child.pid"]
    defer { strays.killAll() }
    let parent = try startOrphan(
      s, strays, arguments: [s.cwd, "\(sbd.home.path)/child.pid"],
      until: { _ in sbd.stubPid("child.pid").map(runsSleep) ?? false },
      "cd / && { /bin/sh -c '(cd \"$2\" && exec \"$1\" 100) & echo $! > \"$3\"; wait' sh \"$2\" \"$3\" \"$4\" </dev/null >/dev/null 2>&1 & echo $! > \"$1\"; }"
    )
    let child = try #require(sbd.stubPid("child.pid"))
    try #require(ProcessTable.readLocal().row(Int(child))?.ppid == Int(parent))

    try request(how, sbd, s)

    #expect(Processes.exists(Int(child)), "sbd ended \(child)")
  }

  @Test(arguments: KeptFolder.allCases)
  func sparesAnOrphanInAWorktreeThatAnotherSessionRunsIn(_ how: KeptFolder) throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.worktreeSession(repo)
    let other = try sbd.worktreeSession(repo)
    try #require(other.cwd == s.cwd)
    let (strays, pid) = try orphan(sbd, s)
    defer { strays.killAll() }

    try request(how, sbd, s)

    #expect(Processes.exists(Int(pid)), "sbd ended \(pid)")
  }

  // MARK: rm

  /// The job runs below claude when the removal begins, so its record finds it without a folder use.
  @Test func rmStopsClaudesBackgroundJob() throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let strays = Strays(sbd)
    strays.pidFiles = ["job.pid"]
    defer { strays.killAll() }
    try sbd.sb("send", s.id, "background 100 held")
    try sbd.waitFor(s.id, "the turn that starts the job") { $0.lastReply == "Started a job of 100 s." }
    let pids = try sbd.waitFor("the job to run sleep", fetch: strays.pids) { $0.allSatisfy(runsSleep) }

    try sbd.sb("rm", s.id)

    try sbd.waitFor("the job to exit") { pids.allSatisfy { !Processes.exists(Int($0)) } }
    #expect(FileManager.default.fileExists(atPath: s.cwd))
  }

  /// A detached script of the session removes the session. The script and its sb meet every rule for the session's
  /// own processes, and only their part in the request spares them. `rm --done` hands the removal to sbd's removal job. With `--worktree`, the job refuses while the script works in
  /// the worktree, so only the script's own result shows that sbd spared it.
  @Test(arguments: [[], ["--done", "--yes"], ["--done", "--worktree", "--yes"]])
  func rmSparesTheDetachedScriptThatSentIt(flags: [String]) throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    if !flags.isEmpty { try sbd.sb("done", s.id) }
    try sbd.writeSbScript("self-rm", ["rm"] + (flags.isEmpty ? [s.id] : flags) + ["--json"])
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let home = shellQuote(sbd.home.path)

    _ = try startOrphan(
      s, strays, until: { _ in true },
      "(sleep 1; SB_HOME=\(home) sh \(home)/self-rm.sh) </dev/null >/dev/null 2>&1 & echo $! > \"$1\"")

    let r = try sbd.scriptResult("self-rm")
    guard !flags.contains("--worktree") else { return }
    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try !sbd.client.sessions().map(\.id).contains(s.id))
  }

  /// The worktree is deleted by hand first, so the folder's path no longer resolves when `rm --worktree` looks for
  /// its users. Another session's process there has no file left to lose, so it doesn't refuse the removal.
  @Test func rmOfAWorktreeThatIsGoneStopsTheOrphanInIt() throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let own = try startOrphan(s, strays)
    try strays.spawn(
      "\(sbd.home.path)/orphan-bin/sleep", ["100"], cwd: s.cwd, environment: ["SB_SESSION_ID": "swb_other"])
    let others = try #require(strays.spawned.last)
    try sbd.waitFor("the other process to run sleep") { runsSleep(others.processIdentifier) }
    try FileManager.default.removeItem(atPath: s.cwd)

    let r = try sbd.deleteSession(s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    try expectStopped(sbd, [own])
    #expect(others.isRunning)
  }

  /// The job has the shell pane's terminal until the pane's shell exits, which is after the removal closed the pane.
  @Test func rmStopsAJobOfTheShellPane() throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let terminals = try sbd.client.terminals(s.id)
    let strays = Strays(sbd)
    strays.pidFiles = ["shell.pid"]
    defer { strays.killAll() }
    try sbd.typeInShell(
      terminals, "(cd / && exec /usr/bin/nohup /bin/sleep 100 >/dev/null 2>&1) & echo $! > \"$SB_HOME/shell.pid\"")
    let pids = try sbd.waitFor("the job to run sleep", fetch: strays.pids) { $0.allSatisfy(runsSleep) }

    try sbd.sb("rm", s.id)

    try expectStopped(sbd, pids)
  }

  /// The tmux server works in the deleted worktree, and its pane's process has a terminal and works elsewhere. sbd
  /// spares both, and neither may refuse a removal that has no files left to delete.
  @Test func rmOfAGoneWorktreeIgnoresATmuxServerThatTheSessionStarted() throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let tmux = try sbd.client.terminals(s.id).tmux
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let server = try startOrphan(
      s, strays, arguments: [tmux, "\(sbd.home.path)/own-tmux.sock"], until: { _ in true },
      "\"$3\" -f /dev/null -S \"$4\" new-session -d -c / 'exec /bin/sleep 100' && \"$3\" -S \"$4\" display-message -p '#{pid}' > \"$1\""
    )
    let lsof = try #require(["/usr/sbin/lsof", "/usr/bin/lsof"].first(where: FileManager.default.isExecutableFile))
    let folder = try runCommand(lsof, ["-a", "-p", String(server), "-d", "cwd", "-Fn"]).stdout
    try #require(folder.contains(try #require(realPath(s.cwd))), Comment(rawValue: folder))
    try FileManager.default.removeItem(atPath: s.cwd)

    let r = try sbd.deleteSession(s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(Processes.exists(Int(server)), "sbd ended the tmux server")
  }

  /// A folder that is gone gives no proof of who started a process once two sessions ran in it.
  @Test func rmOfAGoneWorktreeThatAnotherSessionRunsInSparesTheOrphan() throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.worktreeSession(repo)
    let other = try sbd.worktreeSession(repo)
    try #require(other.cwd == s.cwd)
    let (strays, pid) = try orphan(sbd, s)
    defer { strays.killAll() }
    try FileManager.default.removeItem(atPath: s.cwd)

    _ = try sbd.deleteSession(s.id)

    #expect(Processes.exists(Int(pid)), "sbd ended \(pid)")
  }

  // MARK: done

  /// A reopened session goes on with the claude, the job, and the shell command that ran when it was marked done.
  @Test func doneSparesClaudeAndWhatRunsBelowThePanes() throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let terminals = try sbd.client.terminals(s.id)
    let claude = try #require(try sbd.waitFor(s.id, "claude's pid") { $0.claudePid != nil }.claudePid)
    let strays = Strays(sbd)
    strays.pidFiles = ["job.pid", "shell.pid"]
    defer { strays.killAll() }
    try sbd.sb("send", s.id, "background 100 held")
    try sbd.typeInShell(terminals, "/bin/sleep 100 & echo $! > \"$SB_HOME/shell.pid\"")
    let pids = try sbd.waitFor("the jobs to run sleep", fetch: strays.pids) { $0.allSatisfy(runsSleep) }

    try request(.done, sbd, s)

    for pid in pids { #expect(Processes.exists(Int(pid)), "sbd ended \(pid)") }
    #expect(try sbd.get(s.id).claudePid == claude)
    #expect(try paneExists(terminals, terminals.shell))
  }

  /// A run works in the session's folder with the session's id, and sbd is its parent.
  @Test func doneSparesAScheduledRunInFlight() throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let schedules = ScheduleScriptTests()
    let made = try schedules.addScript(sbd, s.id, try schedules.sleeper(sbd, pidFile: "run.pid"))
    let strays = Strays(sbd)
    strays.pidFiles = ["run.pid"]
    defer { strays.killAll() }
    try schedules.runNow(sbd, made.id)
    let pid = try schedules.runPid(sbd, "run.pid")
    try sbd.waitFor("the run to exec sleep") { runsSleep(pid) }

    try request(.done, sbd, s)

    #expect(Processes.exists(Int(pid)), "sbd ended \(pid)")
  }

  @Test func aSessionReopenedBeforeTheSweepKeepsItsProcesses() throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let (strays, pid) = try orphan(sbd, s)
    defer { strays.killAll() }
    sbd.hold(holdSweep)
    try sbd.sb("done", s.id)
    try sbd.sb("undone", s.id)
    try sbd.release(holdSweep)

    try finishSweeps(sbd)

    #expect(Processes.exists(Int(pid)), "sbd ended \(pid)")
  }

  @Test func doneSparesAProcessThatStartedAfterTheMark() throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    sbd.hold(holdSweep)
    try sbd.sb("done", s.id)
    let (strays, pid) = try orphan(sbd, s)
    defer { strays.killAll() }
    try sbd.release(holdSweep)

    try finishSweeps(sbd)

    #expect(Processes.exists(Int(pid)), "sbd ended \(pid)")
  }
}
