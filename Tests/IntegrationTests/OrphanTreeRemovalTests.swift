import Foundation
import SwitchboardCore
import Testing

/// A session id that no session of the test's sbd has, as a test harness sets one.
private let unknownSession = "s1"

/// Starts a job with no `SB_SESSION_ID`, as a person does by hand in the worktree.
private let nohupJob =
  "unset SB_SESSION_ID; /usr/bin/nohup \"$2\" 100 </dev/null >/dev/null 2>&1 & echo $! > \"$1\""

/// A tmux server that a test starts on its own socket, with one pane that runs sleep. launchd is the server's parent.
private struct OwnTmux {
  let tmux: String
  let socket: String
  let server: pid_t
  let pane: pid_t

  /// The server's working folder is `serverFolder`, and the pane's is `paneFolder`. Each is the worktree unless given.
  init(_ s: SessionSummary, _ strays: Strays, serverFolder: String? = nil, paneFolder: String? = nil) throws {
    let sbd = strays.sbd
    let tmux = try sbd.client.terminals(s.id).tmux
    let socket = "\(sbd.home.path)/own-tmux.sock"
    server = try startOrphan(
      s, strays, sessionId: unknownSession,
      arguments: [tmux, socket, serverFolder ?? s.cwd, paneFolder ?? s.cwd], until: { _ in true },
      "cd \"$5\" && \"$3\" -f /dev/null -S \"$4\" new-session -d -s own -c \"$6\" 'exec /bin/sleep 100' && \"$3\" -S \"$4\" display-message -p '#{pid}' > \"$1\""
    )
    strays.others.append(server)
    let panes = try runCommand(tmux, ["-S", socket, "list-panes", "-a", "-F", "#{pane_pid}"])
    let pane = try #require(OwnTmux.pids(panes).first, Comment(rawValue: panes.stderr))
    strays.others.append(pane)
    try sbd.waitFor("the pane to run sleep") { runsSleep(pane) }
    self.tmux = tmux
    self.socket = socket
    self.pane = pane
  }

  func run(_ args: String...) throws -> CommandResult { try runCommand(tmux, ["-S", socket] + args) }

  func clients() throws -> [pid_t] { OwnTmux.pids(try run("list-clients", "-F", "#{client_pid}")) }

  private static func pids(_ r: CommandResult) -> [pid_t] { r.stdout.split(separator: "\n").compactMap { pid_t($0) } }
}

/// Which detached process trees sbd stops when it deletes a worktree, whoever started them, and which refuse the delete.
@Suite(.blocking(timeLimit: .seconds(120))) struct OrphanTreeRemovalTests {
  private func session() throws -> (Instance, SessionSummary, Strays) {
    let sbd = try Instance(config: Instance.shortStopWait)
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    return (sbd, s, Strays(sbd))
  }

  private func expectDeleted(_ sbd: Instance, _ s: SessionSummary) throws {
    let r = try sbd.deleteSession(s.id)

    try #require(r.status == 0, Comment(rawValue: r.stderr))
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
    #expect(try !sbd.client.sessions().map(\.id).contains(s.id))
  }

  /// Expects the delete to refuse because of `pid`, to keep the session and its worktree, and to signal none of
  /// `running`. The result is the refusal.
  @discardableResult
  private func expectRefused(_ sbd: Instance, _ s: SessionSummary, naming pid: pid_t, running: [pid_t]) throws
    -> String
  {
    let r = try sbd.deleteSession(s.id)

    try #require(r.status != 0, "sbd deleted the worktree")
    #expect(r.stderr.contains("still run"), Comment(rawValue: r.stderr))
    #expect(names(r.stderr, pid), Comment(rawValue: "\(pid) is not in: \(r.stderr)"))
    #expect(try sbd.intact(s))
    try expectNoSignal(sbd, running)
    return r.stderr
  }

  private func expectNoSignal(_ sbd: Instance, _ pids: [pid_t]) throws {
    let log = try String(contentsOfFile: sbd.home.log, encoding: .utf8)
    for pid in pids {
      #expect(Processes.exists(Int(pid)), "sbd ended \(pid)")
      #expect(!log.contains(" to leftover \(pid) "), Comment(rawValue: log))
    }
  }

  // MARK: Trees that sbd stops

  @Test(.stopsOrphans) func stopsATmuxServerOfAnUnknownSessionAndItsPane() throws {
    let (sbd, s, strays) = try session()
    defer { strays.killAll() }
    let own = try OwnTmux(s, strays)

    try expectDeleted(sbd, s)

    try expectStopped(sbd, [own.server, own.pane])
  }

  @Test(.stopsOrphans) func stopsAnOrphanWithoutASessionId() throws {
    let (sbd, s, strays) = try session()
    defer { strays.killAll() }
    let job = try startOrphan(s, strays, nohupJob)

    try expectDeleted(sbd, s)

    try expectStopped(sbd, [job])
  }

  @Test(.stopsOrphans) func sparesSbdsTmuxServerAndTheOtherSessionsPanes() throws {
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

  // MARK: Trees that refuse the delete

  /// `script` opens the client's terminal and reads its output, as a terminal app does. It runs in /, so only the
  /// terminal links the client to the server's tree.
  @Test(.stopsOrphans) func refusesATmuxServerUntilItsClientDetaches() throws {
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

  /// The first session leaves the worktree behind, and the second one starts in it after the orphan does.
  @Test func refusesAnOrphanThatStartedBeforeTheSession() throws {
    let (sbd, first, strays) = try session()
    defer { strays.killAll() }
    try sbd.sb("rm", first.id)
    let orphan = try startOrphan(first, strays, sessionId: unknownSession)
    let s = try sbd.worktreeSession("\(sbd.home.path)/repo")
    try #require(s.cwd == first.cwd)

    let refusal = try expectRefused(sbd, s, naming: orphan, running: [orphan])

    #expect(refusal.contains("started before the session"), Comment(rawValue: refusal))
  }

  /// a.txt is on main before the session starts, so the worktree has no work that could refuse the delete.
  @Test func refusesAnOrphanThatOnlyHasAFileOpenInTheWorktree() throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let repo = try sbd.repoWithOrigin()
    try sbd.commit(repo, "a.txt")
    try sbd.git(repo, "push", "-q", "origin", "main")
    let s = try sbd.worktreeSession(repo)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let orphan = try startOrphan(s, strays, arguments: ["\(s.cwd)/a.txt"], "cd / && exec 3<\"$3\" && { \(nohupJob); }")

    let refusal = try expectRefused(sbd, s, naming: orphan, running: [orphan])

    #expect(refusal.contains("open file"), Comment(rawValue: refusal))
  }

  /// The refusal names the pane, because the server doesn't use the worktree itself.
  @Test func refusesAPaneInTheWorktreeWhoseTmuxServerWorksElsewhere() throws {
    let (sbd, s, strays) = try session()
    defer { strays.killAll() }
    let own = try OwnTmux(s, strays, serverFolder: "/")

    try expectRefused(sbd, s, naming: own.pane, running: [own.server, own.pane])
  }

  /// The orphan may belong to the session in the subfolder, so sbd stops nothing that the first session didn't start.
  @Test func refusesAnOrphanWhileAnotherSessionRunsInASubfolder() throws {
    let (sbd, s, strays) = try session()
    defer { strays.killAll() }
    let inside = "\(s.cwd)/inside"
    try FileManager.default.createDirectory(atPath: inside, withIntermediateDirectories: false)
    let other = try sbd.client.call("new", ["path": .string(inside), "prompt": "hello"], as: SessionSummary.self)
    try sbd.waitFor(other.id, "the first reply") { $0.lastReply == "Done: hello" }
    let job = try startOrphan(s, strays, nohupJob)

    let r = try sbd.deleteSession(s.id)

    try #require(r.status != 0, "sbd deleted the worktree")
    #expect(r.stderr.contains("\(other.id) also runs in"), Comment(rawValue: r.stderr))
    #expect(try sbd.intact(s))
    try expectNoSignal(sbd, [job])
    #expect(try sbd.client.sessions().map(\.id).contains(other.id))
  }

  @Test func refusesAWorktreeThatAnotherSessionSharesAndSparesItsOrphan() throws {
    let (sbd, s, strays) = try session()
    defer { strays.killAll() }
    let other = try sbd.worktreeSession("\(sbd.home.path)/repo")
    try #require(other.cwd == s.cwd)
    let job = try startOrphan(s, strays, nohupJob)

    let r = try sbd.deleteSession(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("also runs in"), Comment(rawValue: r.stderr))
    #expect(try sbd.intact(s))
    try expectNoSignal(sbd, [job])
  }

  @Test func refusesAMainCheckoutAndSparesItsOrphan() throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.client.call("new", ["path": .string(repo), "prompt": "hello"], as: SessionSummary.self)
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let job = try startOrphan(s, strays, nohupJob)

    let r = try sbd.deleteSession(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("didn't make a worktree"), Comment(rawValue: r.stderr))
    #expect(try sbd.intact(s))
    try expectNoSignal(sbd, [job])
  }

  // MARK: Requests that keep the worktree

  @Test(arguments: KeptFolder.allCases)
  func aRequestThatKeepsTheWorktreeSparesTheTrees(_ how: KeptFolder) throws {
    let (sbd, s, strays) = try session()
    defer { strays.killAll() }
    let own = try OwnTmux(s, strays)
    // This orphan overwrites the pid file of the server, whose pid `strays.others` also holds.
    let job = try startOrphan(s, strays, nohupJob)

    try LeftoverSweepTests().request(how, sbd, s)

    for pid in [own.server, own.pane, job] { #expect(Processes.exists(Int(pid)), "sbd ended \(pid)") }
    #expect(FileManager.default.fileExists(atPath: "\(s.cwd)/.git"))
  }
}
