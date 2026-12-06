import Foundation
import SwitchboardCore
import Testing

/// The head branch of the recorded PR 122953 in PostHog/posthog.
private let mergedBranch = "haacked/cdp-dlq-breaker-counts-lookups"

/// The two commands that remove a worktree after they wait for the session's processes.
enum WorktreeRemoval: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case cleanup
  case rm

  var testDescription: String { self == .cleanup ? "sb cleanup" : "sb rm --worktree" }
}

extension Instance {
  fileprivate func removeWorktree(_ how: WorktreeRemoval, _ id: String) throws -> CommandResult {
    switch how {
    case .cleanup: try run(["cleanup", id, "--json"])
    case .rm: try deleteSession(id)
    }
  }

  fileprivate func localBranchExists(_ repo: String, _ name: String) throws -> Bool {
    try runCommand("/usr/bin/git", ["-C", repo, "show-ref", "--verify", "--quiet", "refs/heads/\(name)"]).status == 0
  }

  fileprivate func cleanupCount(_ id: String) throws -> Int { try events(id).filter { $0.kind == "cleanup" }.count }
}

/// Whether the text names the pid as a whole number.
private func names(_ text: String, _ pid: pid_t) -> Bool {
  text.contains(try! Regex("\\b\(pid)\\b"))
}

/// Whether the refusal's entry for the pid holds the word, such as a parent's pid or a session's id. The entry starts
/// at the pid and its parenthesis, and the reason follows the command and the use.
private func namesInReason(_ text: String, _ pid: pid_t, _ word: String) -> Bool {
  text.contains(try! Regex("\\b\(pid) \\(.*\\b\(word)\\b"))
}

/// Copies /bin/sleep to the path, and creates the path's folder first. macOS kills a copy of a system program that
/// keeps Apple's signature, so the copy gets an ad hoc signature.
private func copySleep(to path: String) throws {
  try FileManager.default.createDirectory(
    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
  try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: path)
  try signAdHoc(path)
}

/// The processes that a test starts. Fixtures/reap finds a process only by a home path in its arguments, and
/// `sleep 100` has none, so a test calls `killAll` in a `defer`.
private final class Strays {
  let sbd: Instance
  /// Files in SB_HOME that each hold the pid of a process that the stub or the shell pane started.
  var pidFiles: [String] = []
  var spawned: [Process] = []
  /// Processes that a started process started in turn.
  var others: [pid_t] = []

  init(_ sbd: Instance) { self.sbd = sbd }

  /// Every pid, or nil while a pid file is missing.
  func pids() -> [pid_t]? {
    let fromFiles = pidFiles.map(sbd.stubPid)
    guard !fromFiles.contains(nil) else { return nil }
    return fromFiles.compactMap { $0 } + spawned.map(\.processIdentifier)
  }

  /// Starts the program in the folder, outside every pane, with the test's environment and `environment` over it.
  func spawn(_ path: String, _ args: [String], cwd: String, environment: [String: String] = [:]) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.currentDirectoryURL = URL(fileURLWithPath: cwd)
    p.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try p.run()
    spawned.append(p)
  }

  func killAll() {
    for pid in pidFiles.compactMap(sbd.stubPid) + others where Processes.exists(Int(pid)) { kill(pid, SIGKILL) }
    for p in spawned where p.isRunning {
      kill(p.processIdentifier, SIGKILL)
      p.waitUntilExit()
    }
  }
}

@Suite(.blocking(timeLimit: .seconds(120))) struct RemovalWaitTests {
  /// A session in a worktree that sbd made on PR 122953's branch, after a commit of a.txt. GitHub reports the PR
  /// as merged at the branch tip, so both `sb cleanup` and `sb rm --worktree` accept it.
  private func finishedSession(_ github: FakeGitHub, config: [String: JSON] = [:]) throws
    -> (Instance, String, SessionSummary)
  {
    let sbd = try Instance.withGitHub(github, config: config)
    let repo = try Repos.create("\(sbd.home.path)/posthog", origin: "https://github.com/PostHog/posthog.git")
    let s = try sbd.worktreeSession(repo, branch: mergedBranch)
    try sbd.commit(s.cwd, "a.txt")
    try setPRAtTip(github, sbd, s.cwd)
    try sbd.poll(all: true)
    return (sbd, repo, s)
  }

  private func expectKept(_ sbd: Instance, _ repo: String, _ s: SessionSummary) throws {
    #expect(try sbd.client.sessions().map(\.id).contains(s.id))
    #expect(FileManager.default.fileExists(atPath: s.cwd))
    #expect(try sbd.localBranchExists(repo, mergedBranch))
    #expect(try sbd.cleanupCount(s.id) == 0)
  }

  private func expectRemoved(_ how: WorktreeRemoval, _ sbd: Instance, _ s: SessionSummary) throws {
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
    switch how {
    case .cleanup: #expect(try sbd.cleanupCount(s.id) == 1)
    case .rm: #expect(try !sbd.client.sessions().map(\.id).contains(s.id))
    }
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

  /// Runs `start`, which starts processes of the session and registers them with the strays, and waits until each
  /// runs sleep. The removal must succeed, send SIGTERM to each process, and remove the worktree. launchd reaps each
  /// process after the removal, so the test waits a short time for them to go.
  private func expectStopAndRemoval(
    _ how: WorktreeRemoval, _ start: (Instance, SessionSummary, Terminals, Strays) throws -> Void
  ) throws {
    let github = try FakeGitHub()
    let (sbd, _, s) = try finishedSession(github, config: Instance.shortStopWait)
    let terminals = try sbd.client.terminals(s.id)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    try start(sbd, s, terminals, strays)
    let pids = try sbd.waitFor("the started processes to run sleep", fetch: strays.pids) {
      !$0.isEmpty && $0.allSatisfy(runsSleep)
    }

    let r = try sbd.removeWorktree(how, s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    try expectRemoved(how, sbd, s)
    try expectStopped(sbd, pids)
  }

  /// Waits up to 3 s for each pid to exit, and expects sbd's log to show a SIGTERM to each.
  private func expectStopped(_ sbd: Instance, _ pids: [pid_t]) throws {
    try sbd.waitFor("sbd to end \(pids)", timeout: 3) { pids.allSatisfy { !Processes.exists(Int($0)) } }
    let log = try String(contentsOfFile: sbd.home.log, encoding: .utf8)
    for pid in pids {
      #expect(log.contains("sending signal \(SIGTERM) to leftover \(pid) "), Comment(rawValue: log))
    }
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

  /// Runs the script under sh in the session's folder, with the pid file's path as `$1`, a copy of sleep outside
  /// the worktree as `$2`, and `arguments` after them, and waits for sh to exit. The script starts a background
  /// process and writes its pid to `$1`. sh's environment holds `SB_SESSION_ID` set to `sessionId`, which is the
  /// session's id unless given. The result is that process, once `ready` holds for it. macOS can hide the
  /// environment of /bin/sleep, so the copy stands in for a dev watcher such as python.
  ///
  /// sh runs in a new POSIX session, as each command of Claude's Bash tool does. A child of the test runner would
  /// otherwise keep the runner's controlling terminal when a person runs the tests in a terminal, and sbd never
  /// stops a process that has a terminal. perl forks before setsid, because setsid fails in a process group leader.
  private func startOrphan(
    _ s: SessionSummary, _ strays: Strays, sessionId: String? = nil, arguments: [String] = [],
    until ready: (pid_t) -> Bool = runsSleep,
    _ script: String = "\"$2\" 100 </dev/null >/dev/null 2>&1 & echo $! > \"$1\""
  ) throws -> pid_t {
    let file = "orphan.pid"
    strays.pidFiles.append(file)
    let path = "\(strays.sbd.home.path)/\(file)"
    let sleep = "\(strays.sbd.home.path)/orphan-bin/sleep"
    if !FileManager.default.fileExists(atPath: sleep) { try copySleep(to: sleep) }
    let newSession = "if (my $p = fork) { waitpid($p, 0); exit($? >> 8) } POSIX::setsid(); exec @ARGV"
    try strays.spawn(
      "/usr/bin/perl", ["-MPOSIX", "-e", newSession, "/bin/sh", "-c", script, "sh", path, sleep] + arguments,
      cwd: s.cwd, environment: ["SB_SESSION_ID": sessionId ?? s.id])
    strays.spawned.last?.waitUntilExit()
    let pid = try #require(strays.sbd.stubPid(file), "sh wrote no pid to \(path)")
    let ppid = ProcessTable.readLocal().row(Int(pid))?.ppid
    try #require(ppid == 1, "the parent of \(pid) is \(String(describing: ppid)), not launchd")
    try strays.sbd.waitFor("\(pid) to be ready") { ready(pid) }
    return pid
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

  /// The job descends from claude when the stop begins, and its folder is the worktree.
  @Test(arguments: WorktreeRemoval.allCases)
  func stopsClaudesBackgroundJob(_ how: WorktreeRemoval) throws {
    try expectStopAndRemoval(how) { sbd, s, _, strays in
      strays.pidFiles = ["job.pid"]
      try sbd.sb("send", s.id, "background 100 held")
      try sbd.waitFor(s.id, "the turn that starts the job") { $0.lastReply == "Started a job of 100 s." }
    }
  }

  @Test(arguments: WorktreeRemoval.allCases)
  func stopsEachBackgroundJobThatOutlivesClaude(_ how: WorktreeRemoval) throws {
    try expectStopAndRemoval(how) { sbd, s, _, strays in
      strays.pidFiles = ["job.pid", "job2.pid"]
      try sbd.sb("send", s.id, "background 100 held two")
      try sbd.waitFor(s.id, "the turn that starts the jobs") { $0.lastReply == "Started a job of 100 s." }
    }
  }

  /// A plain `&` job dies from the SIGHUP that closing the pane sends, so the shell starts it with nohup. The job
  /// had the pane's terminal until the pane closed.
  @Test(arguments: WorktreeRemoval.allCases)
  func stopsAProcessFromTheShellPane(_ how: WorktreeRemoval) throws {
    try expectStopAndRemoval(how) { sbd, _, terminals, strays in
      strays.pidFiles = ["shell.pid"]
      let sleep = "\(sbd.home.path)/job-bin/sleep"
      try copySleep(to: sleep)
      try sbd.typeInShell(terminals, "nohup \"\(sleep)\" 100 >/dev/null 2>&1 & echo $! > \"$SB_HOME/shell.pid\"")
    }
  }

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

  /// The process works in the worktree, launchd is its parent, it started after the session, and its environment
  /// holds the session's id, so the removal stops it and goes ahead. launchd reaps it after the removal, so the test
  /// waits a short time for it to go.
  @Test(arguments: WorktreeRemoval.allCases)
  func removesAfterItStopsAnOrphanThatWorksInTheFolder(_ how: WorktreeRemoval) throws {
    let github = try FakeGitHub()
    let (sbd, _, s) = try finishedSession(github, config: Instance.shortStopWait)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let orphan = try startOrphan(s, strays)

    let r = try sbd.removeWorktree(how, s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    try expectRemoved(how, sbd, s)
    try expectStopped(sbd, [orphan])
  }

  /// nc listens on a socket outside the worktree, which is not a file that the folder scan sees, so only its working
  /// folder in the worktree finds it. nc ships with macOS, so this Mac hides its environment and a CI runner shows
  /// it. sh gives it the session's id either way, and the test doesn't depend on which rule makes it the session's
  /// own. A Unix socket path must fit in 104 bytes, and the home is under /tmp so that it does.
  @Test(arguments: WorktreeRemoval.allCases)
  func removesAfterItStopsAStrayListenerInTheWorktree(_ how: WorktreeRemoval) throws {
    let github = try FakeGitHub()
    let (sbd, _, s) = try finishedSession(github, config: Instance.shortStopWait)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let socket = "\(sbd.home.path)/probe.sock"
    try #require(socket.utf8.count < 104, "\(socket) is too long for a Unix socket")
    let nc = try startOrphan(
      s, strays, arguments: [socket],
      until: { FileManager.default.fileExists(atPath: socket) && Processes.exists(Int($0)) },
      "/usr/bin/nc -lkU \"$3\" </dev/null >/dev/null 2>&1 & echo $! > \"$1\"")

    let r = try sbd.removeWorktree(how, s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    try expectRemoved(how, sbd, s)
    try expectStopped(sbd, [nc])
  }

  /// The orphan is a subshell that waits on its child, a copy of sleep. The subshell's parent is launchd, and the
  /// child's parent is the subshell. Both work in the worktree and both have the session's id.
  @Test(arguments: WorktreeRemoval.allCases)
  func removesAfterItStopsAnOrphanAndItsChild(_ how: WorktreeRemoval) throws {
    let github = try FakeGitHub()
    let (sbd, _, s) = try finishedSession(github, config: Instance.shortStopWait)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let sleepingChild = { (pid: pid_t) in
      ProcessTable.readLocal().children(of: Int(pid)).map { pid_t($0.pid) }.first(where: runsSleep)
    }
    let orphan = try startOrphan(
      s, strays, until: { sleepingChild($0) != nil },
      "( \"$2\" 100 & wait ) </dev/null >/dev/null 2>&1 & echo $! > \"$1\"")
    let child = try #require(sleepingChild(orphan), "\(orphan) has no child that runs sleep")
    strays.others.append(child)

    let r = try sbd.removeWorktree(how, s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    try expectRemoved(how, sbd, s)
    try expectStopped(sbd, [orphan, child])
  }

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

  /// The subshell ignores SIGTERM before it execs sleep, and sleep keeps that disposition. Only the SIGKILL after
  /// the stop wait can end it. The test sends its own SIGTERM first to show that the fixture ignores it.
  @Test func rmStopsAnOrphanThatIgnoresSIGTERM() throws {
    let github = try FakeGitHub()
    let (sbd, _, s) = try finishedSession(github, config: Instance.shortStopWait)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let orphan = try startOrphan(
      s, strays, "(trap '' TERM; exec \"$2\" 100) </dev/null >/dev/null 2>&1 & echo $! > \"$1\"")
    kill(orphan, SIGTERM)
    Thread.sleep(forTimeInterval: 0.3)
    try #require(runsSleep(orphan), "\(orphan) ended on SIGTERM")

    let r = try sbd.removeWorktree(.rm, s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    try expectRemoved(.rm, sbd, s)
    try sbd.waitFor("sbd to end \(orphan)", timeout: 3) { !Processes.exists(Int(orphan)) }
    let log = try String(contentsOfFile: sbd.home.log, encoding: .utf8)
    let sentTerm = try #require(
      log.range(of: "sending signal \(SIGTERM) to leftover \(orphan) "), Comment(rawValue: log))
    let sentKill = try #require(
      log.range(of: "sending signal \(SIGKILL) to leftover \(orphan) "), Comment(rawValue: log))
    #expect(sentTerm.lowerBound < sentKill.lowerBound, Comment(rawValue: log))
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

  /// The orphan's environment holds another session's id, as a process that another session started in this
  /// worktree would. launchd is its parent and it started after the session, but sbd refuses and sends it no signal.
  @Test(arguments: WorktreeRemoval.allCases)
  func refusesAndSparesAnOrphanThatAnotherSessionStarted(_ how: WorktreeRemoval) throws {
    let github = try FakeGitHub()
    let (sbd, repo, s) = try finishedSession(github, config: Instance.shortStopWait)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let orphan = try startOrphan(s, strays, sessionId: "swb_other")

    let r = try sbd.removeWorktree(how, s.id)

    try #require(r.status != 0, Comment(rawValue: r.stderr))
    #expect(names(r.stderr, orphan), Comment(rawValue: "\(orphan) is not in: \(r.stderr)"))
    #expect(
      namesInReason(r.stderr, orphan, "swb_other"),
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
    #expect(try !sbd.localBranchExists(repo, mergedBranch))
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

  /// Runs the script that `writeScript` wrote from the pane. In the Claude pane, sb is a grandchild of the stub
  /// through the tool call's `sh`. In the shell pane, sb is a grandchild of the pane's shell through `sh`.
  private func runFrom(_ pane: Pane, _ sbd: Instance, _ id: String, _ t: Terminals, _ name: String) throws
    -> CommandResult
  {
    switch pane {
    case .claude: try sbd.sb("send", id, "run \(name)")
    case .shell: try sbd.typeInShell(t, "sh \"$SB_HOME/\(name).sh\"")
    }
    return try sbd.scriptResult(name)
  }

  /// A stop would close the shell pane and send SIGTERM to claude, then wait for the sb that sent the request,
  /// which waits for sbd. The refusal must come before anything stops. claude can run `sb cleanup` as a background
  /// command after its turn ends, so the turn check does not cover it. The shell pane runs it with no turn
  /// running, which leaves the guard as the only refusal.
  @Test(arguments: [
    (Pane.claude, "sb rm --worktree"), (.shell, "sb rm --worktree"), (.shell, "sb cleanup"),
  ])
  func refusesAStopFromInsideTheSession(_ pane: Pane, _ command: String) throws {
    let github = try FakeGitHub()
    let (sbd, repo, s) = try finishedSession(github)
    let terminals = try sbd.client.terminals(s.id)
    let claude = try #require(try sbd.waitFor(s.id, "claude's pid") { $0.claudePid != nil }.claudePid)
    let args = command == "sb cleanup" ? ["cleanup", s.id, "--json"] : ["rm", s.id, "--worktree", "--json"]
    try sbd.writeSbScript("self-stop", args)

    let r = try runFrom(pane, sbd, s.id, terminals, "self-stop")

    #expect(r.status != 0, Comment(rawValue: r.stdout))
    #expect(r.stderr.contains(insideRefusal(command, s)), Comment(rawValue: r.stderr))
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
    #expect(try sbd.localBranchExists(repo, mergedBranch))
  }
}
