import Foundation
import SwitchboardCore
import Testing

/// Copies /bin/sleep to the path, and creates the path's folder first. macOS kills a copy of a system program that
/// keeps Apple's signature, so the copy gets an ad hoc signature.
func copySleep(to path: String) throws {
  try FileManager.default.createDirectory(
    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
  try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: path)
  try signAdHoc(path)
}

/// The processes that a test starts. Fixtures/reap finds a process only by a home path in its arguments, and
/// `sleep 100` has none, so a test calls `killAll` in a `defer`.
final class Strays {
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

/// Waits up to 3 s for each pid to exit, and expects sbd's log to show a SIGTERM to each.
func expectStopped(_ sbd: Instance, _ pids: [pid_t]) throws {
  try sbd.waitFor("sbd to end \(pids)", timeout: 3) { pids.allSatisfy { !Processes.exists(Int($0)) } }
  let log = try String(contentsOfFile: sbd.home.log, encoding: .utf8)
  for pid in pids {
    #expect(log.contains("sending signal \(SIGTERM) to leftover \(pid) "), Comment(rawValue: log))
  }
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
func startOrphan(
  _ s: SessionSummary, _ strays: Strays, sessionId: String? = nil, arguments: [String] = [],
  until ready: (pid_t) -> Bool = runsSleep,
  _ script: String = "\"$2\" 100 </dev/null >/dev/null 2>&1 & echo $! > \"$1\""
) throws -> pid_t {
  let file = "orphan-\(s.id).pid"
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

/// Whether the process has exec'd sleep. Each process that a test starts opens its files and changes its folder
/// before that exec.
func runsSleep(_ pid: pid_t) -> Bool {
  guard let r = try? runCommand("/bin/ps", ["-o", "comm=", "-p", String(pid)]) else { return false }
  return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("sleep")
}
