import Foundation
import SwitchboardCore
import Testing

/// Which detached process trees sbd stops when it deletes a worktree, whoever started them. sbd stops a detached process
/// only when proc_pidfdinfo can name the other end of its sockets, which Linux has no call for.
@Suite(.blocking(timeLimit: .seconds(120))) struct OrphanTreeStopTests: DeletesOrphanTrees {
  private func expectDeleted(_ sbd: Instance, _ s: SessionSummary) throws {
    let r = try sbd.deleteSession(s.id)

    try #require(r.status == 0, Comment(rawValue: r.stderr))
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
    #expect(try !sbd.client.sessions().map(\.id).contains(s.id))
  }

  @Test func stopsATmuxServerOfAnUnknownSessionAndItsPane() throws {
    let (sbd, s, strays) = try session()
    defer { strays.killAll() }
    let own = try OwnTmux(s, strays)

    try expectDeleted(sbd, s)

    try expectStopped(sbd, [own.server, own.pane])
  }

  @Test func stopsAnOrphanWithoutASessionId() throws {
    let (sbd, s, strays) = try session()
    defer { strays.killAll() }
    let job = try startOrphan(s, strays, nohupJob)

    try expectDeleted(sbd, s)

    try expectStopped(sbd, [job])
  }

  @Test func sparesSbdsTmuxServerAndTheOtherSessionsPanes() throws {
    let (sbd, s, strays) = try session()
    defer { strays.killAll() }
    let other = try sbd.worktreeSession("\(sbd.home.path)/repo", branch: "haacked/other")
    let t = try sbd.client.terminals(other.id)
    /// The pid of sbd's tmux server, and of the process in each of the other session's panes.
    let pids = {
      try [t.claude, t.shell].map { pane in
        let r = try sbd.tmux("display-message", "-p", "-t", "=\(pane):", "#{pid} #{pane_pid}")
        try #require(r.status == 0, Comment(rawValue: r.stderr))
        return r.stdout
      }
    }
    let before = try pids()
    let own = try OwnTmux(s, strays)

    try expectDeleted(sbd, s)

    try expectStopped(sbd, [own.server, own.pane])
    #expect(try pids() == before)
  }

  /// `script` opens the client's terminal and reads its output, as a terminal app does. It runs in /, so only the
  /// terminal links the client to the server's tree.
  @Test func refusesATmuxServerUntilItsClientDetaches() throws {
    let (sbd, s, strays) = try session()
    defer { strays.killAll() }
    let own = try OwnTmux(s, strays)
    try strays.spawn(
      "/usr/bin/script", scriptArguments([own.tmux, "-S", own.socket, "attach-session", "-t", "=own"]), cwd: "/",
      environment: ["TERM": "xterm-256color", "TMUX": ""])
    let client = try #require(try sbd.waitFor("the client to attach", fetch: own.clients) { !$0.isEmpty }.first)
    strays.others.append(client)

    let refusal = try expectRefused(sbd, s, naming: own.server, running: [own.server, own.pane, client])

    #expect(refusal.contains("uses a terminal"), Comment(rawValue: refusal))
    #expect(try own.clients() == [client])

    let detach = try own.run("detach-client", "-s", "=own")
    try #require(detach.status == 0, Comment(rawValue: detach.stderr))
    try sbd.waitFor("the client to exit") { !Processes.exists(Int(client)) }

    try expectDeleted(sbd, s)

    try expectStopped(sbd, [own.server, own.pane])
  }
}

/// The processes that outlive claude and that `sb cleanup` and `sb rm --worktree` stop. It needs proc_pidfdinfo too.
@Suite(.blocking(timeLimit: .seconds(120))) struct RemovalStopTests: RemovesWorktrees {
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
}
