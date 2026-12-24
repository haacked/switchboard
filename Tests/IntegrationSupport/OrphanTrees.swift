import Foundation
import SwitchboardCore
import Testing

/// A session id that no session of the test's sbd has, as a test harness sets one.
let unknownSession = "s1"

/// Starts a job with no `SB_SESSION_ID`, as a person does by hand in the worktree.
let nohupJob =
  "unset SB_SESSION_ID; /usr/bin/nohup \"$2\" 100 </dev/null >/dev/null 2>&1 & echo $! > \"$1\""

/// A tmux server that a test starts on its own socket, with one pane that runs sleep. launchd is the server's parent.
struct OwnTmux {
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

extension Instance {
  func tmux(_ args: String...) throws -> CommandResult {
    try runCommand(try #require(findExecutable("tmux")), ["-S", home.tmuxSocket] + args)
  }
}

/// A suite that deletes a worktree while detached processes use it.
protocol DeletesOrphanTrees {}

extension DeletesOrphanTrees {
  func session() throws -> (Instance, SessionSummary, Strays) {
    let sbd = try Instance(config: Instance.shortStopWait)
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    return (sbd, s, Strays(sbd))
  }

  func expectDeleted(_ sbd: Instance, _ s: SessionSummary) throws {
    let r = try sbd.deleteSession(s.id)

    try #require(r.status == 0, Comment(rawValue: r.stderr))
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
    #expect(try !sbd.client.sessions().map(\.id).contains(s.id))
  }

  /// Expects the delete to refuse because of `pid`, to keep the session and its worktree, and to signal none of
  /// `running`. The result is the refusal.
  @discardableResult
  func expectRefused(_ sbd: Instance, _ s: SessionSummary, naming pid: pid_t, running: [pid_t]) throws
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

  func expectNoSignal(_ sbd: Instance, _ pids: [pid_t]) throws {
    let log = try String(contentsOfFile: sbd.home.log, encoding: .utf8)
    for pid in pids {
      #expect(Processes.exists(Int(pid)), "sbd ended \(pid)")
      #expect(!log.contains(" to leftover \(pid) "), Comment(rawValue: log))
    }
  }
}
