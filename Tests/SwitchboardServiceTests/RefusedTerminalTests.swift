import Foundation
import SwitchboardCore
import TestHomes
import Testing

@testable import SwitchboardService

/// An error that `forkpty` gives inside tmux, and the text that tmux prints for it.
private struct ForkError: Sendable, CustomTestStringConvertible {
  let number: Int32
  let text: String
  var testDescription: String { text }

  static let refused = [
    ForkError(number: ENXIO, text: "fork failed: Device not configured"),
    ForkError(number: -6, text: "fork failed: Unknown error: -6"),
  ]
  static let other = ForkError(number: EAGAIN, text: "fork failed: Resource temporarily unavailable")
}

/// A library that makes `forkpty` fail while the file `$SB_FORK_FAILURES` holds a count above 0. Each failure lowers
/// the count by 1.
private enum FailingFork {
  static let source = """
    #include <errno.h>
    #include <stdio.h>
    #include <stdlib.h>
    #include <util.h>
    static pid_t failing(int *fd, char *name, struct termios *t, struct winsize *w) {
      const char *path = getenv("SB_FORK_FAILURES"), *number = getenv("SB_FORK_ERRNO");
      int left = 0;
      FILE *f = path ? fopen(path, "r") : NULL;
      if (f) { if (fscanf(f, "%d", &left) != 1) left = 0; fclose(f); }
      if (left <= 0 || !number) return forkpty(fd, name, t, w);
      if ((f = fopen(path, "w"))) { fprintf(f, "%d", left - 1); fclose(f); }
      errno = atoi(number);
      return -1;
    }
    // Without SIP, as on CI, a pane's shell also gets the variable. The shell is arm64e, so it can't load this library.
    __attribute__((constructor)) static void hide(void) { unsetenv("DYLD_INSERT_LIBRARIES"); }
    __attribute__((used, section("__DATA,__interpose")))
    static struct { void *to, *from; } pair = { (void *)failing, (void *)forkpty };
    """

  /// Every test shares the library, so it stays until the test process exits.
  static let library: Result<String, any Error> = Result {
    let folder = try makeShortTempFolder()
    try source.write(toFile: "\(folder)/fork.c", atomically: true, encoding: .utf8)
    let built = try runCommand(
      "/usr/bin/xcrun", ["clang", "-dynamiclib", "-o", "\(folder)/fork.dylib", "\(folder)/fork.c"])
    guard built.status == 0 else { throw APIError("clang: \(built.stderr)") }
    atexit { if let path = try? FailingFork.library.get() { removeFolder(of: path) } }
    return "\(folder)/fork.dylib"
  }
}

private func removeFolder(of path: String) {
  try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
}

/// This Mac, with two hooks on its tmux commands. `answer` sees a command first, and tmux doesn't run when it returns
/// a result or throws. `after` runs once tmux has run a command. Neither hook sees a command that a hook runs.
private final class HookedMachine: InertMachine, @unchecked Sendable {
  var answer: ([String]) throws -> CommandResult? = { _ in nil }
  var after: ([String]) -> Void = { _ in }
  var seen: [[String]] = []
  private var inHook = false

  func run(
    _ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?
  ) throws -> CommandResult {
    let run = { try runCommand(executable, args, env: env, input: input, timeout: timeout) }
    if inHook { return try run() }
    // `TerminalHost.run` puts the socket and the config file first.
    let command = Array(args.dropFirst(4))
    seen.append(command)
    inHook = true
    let answered = try {
      defer { inHook = false }
      return try answer(command)
    }()
    if let answered { return answered }
    let result = try run()
    inHook = true
    after(command)
    inHook = false
    return result
  }

  func exists(_ path: String) -> Bool { LocalMachine().exists(path) }
}

/// A private tmux server whose `forkpty` fails as often as `refuse` says. The session `keeper` runs beside the
/// session `a` that the tests start, and its pid shows whether the server survived.
private struct Bench {
  let dir: String
  let host: TerminalHost
  let machine = HookedMachine()
  let keeperPid: Int

  init(_ error: ForkError, keeper: Bool = true) throws {
    let real = try #require(findExecutable("tmux"))
    let library = try FailingFork.library.get()
    dir = try TestHome.make()
    // SIP drops DYLD_ variables when /bin/sh starts, so the script sets them itself.
    let script = """
      #!/bin/sh
      export DYLD_INSERT_LIBRARIES='\(library)' SB_FORK_FAILURES='\(dir)/failures' SB_FORK_ERRNO='\(error.number)'
      export PATH='\(dir)/hold':"$PATH"
      exec '\(real)' "$@"

      """
    try script.write(toFile: "\(dir)/tmux", atomically: true, encoding: .utf8)
    chmod("\(dir)/tmux", 0o755)
    var config = Config()
    config.tmux = "\(dir)/tmux"
    host = try TerminalHost(home: Home(path: dir), config: config, machine: machine)
    if keeper {
      try host.create("keeper", cwd: "/tmp", env: [:], command: "sleep 60")
      keeperPid = try #require(try host.checkedPanes()["keeper"]).pid
    } else {
      keeperPid = 0
    }
  }

  /// `reap` scans every process several times, which is slow for a suite with this many servers. So it runs only when
  /// tmux doesn't stop the server.
  func stop() {
    if (try? host.run(["kill-server"])) != nil {
      try? FileManager.default.removeItem(atPath: dir)
    } else {
      _ = try? TestHome.reap(dir)
    }
  }

  func refuse(_ count: Int) throws {
    try String(count).write(toFile: "\(dir)/failures", atomically: true, encoding: .utf8)
  }

  func refusalsLeft() throws -> Int? { Int(try String(contentsOfFile: "\(dir)/failures", encoding: .utf8)) }

  func pane() throws -> PaneRow? { try host.checkedPanes()["a"] }

  func expectServerSurvived(sourceLocation: SourceLocation = #_sourceLocation) throws {
    #expect(try host.checkedPanes()["keeper"]?.pid == keeperPid, sourceLocation: sourceLocation)
  }

  func expectRunning(sourceLocation: SourceLocation = #_sourceLocation) throws {
    let pane = try #require(try pane(), sourceLocation: sourceLocation)
    #expect(!pane.dead, sourceLocation: sourceLocation)
    #expect(pane.pid > 0, sourceLocation: sourceLocation)
  }

  /// The option marks a broken pane, so a working pane that keeps it can read as dead.
  func expectStartingOptionCleared(sourceLocation: SourceLocation = #_sourceLocation) throws {
    #expect(
      try host.run(["show-options", "-pqv", "-t", "=a:", "@sb-starting"]).isEmpty, sourceLocation: sourceLocation)
  }

  /// Whether the pane would read as broken if tmux printed no pid for it and reported it as running. tmux 3.8 does
  /// both for a broken pane, while a program exits, and for a program that closed its terminal.
  func readsAsBrokenWithoutAPid() throws -> Bool {
    let format = TerminalHost.brokenFormat.replacingOccurrences(of: "#{pane_pid}", with: "")
      .replacingOccurrences(of: "#{pane_dead}", with: "0")
    return try host.run(["display-message", "-p", "-t", "=a:", format]) == "1\n"
  }

  /// tmux 3.8 prints no pid for a pane without a terminal, and an exited pane has none.
  func printsNoPidWithoutATerminal() throws -> Bool {
    try host.create("exited", cwd: "/tmp", env: [:], command: "true")
    try #require(waitUntil(seconds: 10) { host.isDead("exited") == true })
    return host.panePid("exited") == nil
  }

  /// Starts a program that keeps running when it loses its terminal, and returns the terminal's path.
  func createPaneThatOutlivesItsTerminal() throws -> String {
    try host.create("a", cwd: "/tmp", env: [:], command: "trap '' HUP; exec sleep 60")
    let read = { try host.run(["display-message", "-p", "-t", "=a:", $0]).trimmingCharacters(in: .newlines) }
    try #require(waitUntil(seconds: 10) { (try? read("#{pane_current_command}")) == "sleep" })
    return try read("#{pane_tty}")
  }

  /// Runs `create`, whose pane must run `/usr/bin/env true`, and keeps that `true` running until `stop`.
  func createHeldPane(_ create: (TerminalHost) throws -> Void) throws {
    let script = """
      #!/bin/sh
      : >'\(dir)/waiting'
      while [ -e '\(dir)/hold/true' ]; do /bin/sleep 0.05; done

      """
    try write(script, to: "\(dir)/hold/true")
    chmod("\(dir)/hold/true", 0o755)
    try create(host)
    try #require(waitUntil(seconds: 10) { FileManager.default.fileExists(atPath: "\(dir)/waiting") })
    try expectTmuxReportsRunning()
  }

  func createHeldPlaceholder() throws {
    try createHeldPane { host in try #expect(host.createIdle("a", cwd: "/tmp", env: [:], message: "waiting")) }
  }

  func expectTmuxReportsRunning(sourceLocation: SourceLocation = #_sourceLocation) throws {
    try #require(
      try host.run(["display-message", "-p", "-t", "=a:", "#{pane_dead}"]) == "0\n", sourceLocation: sourceLocation)
  }

  func createExitedPane(env: [String: String] = [:], deadMessage: String? = "stopped") throws {
    try host.create("a", cwd: "/tmp", env: env, command: "true", deadMessage: deadMessage)
    try #require(waitUntil(seconds: 10) { host.isDead("a") == true })
  }

  /// Leaves the pane that a `respawn` leaves when sbd stops right after tmux got no terminal: it has no program, and
  /// tmux doesn't mark it dead.
  func createBrokenPane() throws {
    try createExitedPane()
    try refuse(1)
    let error = #expect(throws: APIError.self) { try host.run(TerminalHost.respawnArgs("=a:", ["sleep 60"])) }
    try #require(error?.description.contains("fork failed") == true)
    try #require(try refusalsLeft() == 0)
  }

  /// Ends the tmux server and starts one on the same socket with `session`, whose pane gets the id %0 again.
  func restartServer(with session: String) {
    _ = try? host.run(["kill-server"])
    _ = waitUntil(seconds: 10) { (try? host.create(session, cwd: "/tmp", env: [:], command: "sleep 60")) != nil }
  }

  func paneId(_ session: String = "a") throws -> String {
    try host.run(["display-message", "-p", "-t", "=\(session):", "#{pane_id}"])
      .trimmingCharacters(in: .newlines)
  }
}

/// macOS now and then refuses a new terminal while other processes open terminals.
@Suite(.enabled(if: findExecutable("tmux") != nil), .timeLimit(.minutes(1)))
struct RefusedTerminalTests {
  typealias Start = @Sendable (TerminalHost) throws -> Void

  @Test(arguments: ForkError.refused, [1, 4])
  private func createRecoversOnANewServer(_ error: ForkError, refusals: Int) throws {
    let bench = try Bench(error, keeper: false)
    defer { bench.stop() }
    try bench.refuse(refusals)

    try bench.host.create("a", cwd: "/tmp", env: [:], command: "sleep 60")

    #expect(try bench.refusalsLeft() == 0)
    try bench.expectRunning()
  }

  @Test(arguments: ForkError.refused)
  private func createReportsARefusalThatPersists(_ refusal: ForkError) throws {
    let bench = try Bench(refusal)
    defer { bench.stop() }
    try bench.refuse(100)

    let error = #expect(throws: APIError.self) {
      try bench.host.create("a", cwd: "/tmp", env: [:], command: "sleep 60")
    }

    #expect(error?.description.contains(refusal.text) == true, "\(String(describing: error))")
    #expect(try bench.refusalsLeft() == 95)
    #expect(try bench.pane() == nil)
    try bench.refuse(0)
    try bench.host.create("a", cwd: "/tmp", env: [:], command: "sleep 60")
    try bench.expectRunning()
    try bench.expectServerSurvived()
  }

  @Test func createReportsAnotherForkErrorAtOnce() throws {
    let bench = try Bench(.other)
    defer { bench.stop() }
    try bench.refuse(100)

    let error = #expect(throws: APIError.self) {
      try bench.host.create("a", cwd: "/tmp", env: [:], command: "sleep 60")
    }

    #expect(error?.description.contains(ForkError.other.text) == true, "\(String(describing: error))")
    #expect(try bench.refusalsLeft() == 99)
    #expect(try bench.pane() == nil)
  }

  /// 0 refusals is the plain respawn. A recovered respawn must leave the same session.
  @Test(arguments: [(ForkError.refused[0], 0)] + ForkError.refused.flatMap { [($0, 1), ($0, 4)] })
  private func respawnKeepsTheSession(_ error: ForkError, refusals: Int) throws {
    let bench = try Bench(error)
    defer { bench.stop() }
    let host = bench.host
    let message = #"It's "done"; $HOME #{pane_dead_status}"#
    try bench.createExitedPane(env: ["SB_OLD": "old", "SB_BOTH": "old"], deadMessage: message)
    // tmux copies WINDOWID from an attached terminal, so `respawn` keeps it. It drops SB_OLD, which its `env` lacks.
    try host.run(["set-environment", "-t", "=a", "WINDOWID", "copied"])
    let readMessage = ["display-message", "-p", "-t", "=a:", "#{remain-on-exit-format}"]
    let before = try host.run(readMessage)
    // `create` escapes the format, so a copy that escapes it again differs.
    try #require(before.contains(#"It's "done"; $HOME ##{pane_dead_status}"#), "\(before)")
    let readSession = ["display-message", "-p", "-t", "=a:", "#{session_id}"]
    let session = try host.run(readSession)
    let folder = "\(bench.dir)/work"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    try "echo \"[$SB_OLD] [$SB_BOTH] [$WINDOWID]\" > part\nmv part env\nexec sleep 60\n"
      .write(toFile: "\(bench.dir)/probe.sh", atomically: true, encoding: .utf8)
    try bench.refuse(refusals)

    try host.respawn("a", cwd: folder, env: ["SB_BOTH": "new"], command: "exec /bin/sh \(bench.dir)/probe.sh")

    #expect(try bench.refusalsLeft() == 0)
    try bench.expectRunning()
    let env = { try? String(contentsOfFile: "\(folder)/env", encoding: .utf8) }
    #expect(waitUntil(seconds: 10) { env() != nil })
    #expect(env() == "[] [new] [copied]\n")
    try bench.expectStartingOptionCleared()
    // `type-held` types only into a pane that names its tmux session and its program, and a replaced pane is a new
    // one.
    let pid = try #require(host.panePid("a"))
    #expect(try host.run(["show-options", "-pqv", "-t", "=a:", TerminalHost.ownerOption]) == "a \(pid)\n")
    #expect(try host.run(readMessage) == before)
    #expect(try host.run(readSession) == session)
    #expect(try host.run(["list-panes", "-s", "-t", "=a", "-F", "x"]).split(separator: "\n").count == 1)
    try bench.expectServerSurvived()
  }

  @Test func respawnOfAShellRecovers() throws {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    try bench.createExitedPane()
    try bench.refuse(1)

    try bench.host.respawn("a", cwd: "/tmp", env: [:], command: nil)

    #expect(try bench.refusalsLeft() == 0)
    try bench.expectRunning()
    try bench.expectServerSurvived()
  }

  /// tmux opens a terminal 5 times for a refusal and once for any other error.
  @Test(
    arguments: ForkError.refused.map { ($0, 5) } + [(ForkError.other, 1)])
  private func respawnThatGivesUpClosesThePane(_ failure: ForkError, attempts: Int) throws {
    let bench = try Bench(failure)
    defer { bench.stop() }
    try bench.createExitedPane()
    try bench.refuse(100)

    let error = #expect(throws: APIError.self) {
      try bench.host.respawn("a", cwd: "/tmp", env: [:], command: "sleep 60")
    }

    #expect(error?.description.contains(failure.text) == true, "\(String(describing: error))")
    #expect(try bench.refusalsLeft() == 100 - attempts)
    #expect(try bench.pane() == nil)
    try bench.refuse(0)
    try bench.host.create("a", cwd: "/tmp", env: [:], command: "sleep 60")
    try bench.expectRunning()
    try bench.expectServerSurvived()
  }

  @Test func respawnLeavesARunningProgramRunning() throws {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    try bench.host.create("a", cwd: "/tmp", env: [:], command: "sleep 60")
    let pid = try #require(try bench.pane()).pid

    var broken: Bool?
    bench.machine.after = { ran in if ran.contains("respawn-pane") { broken = try? bench.readsAsBrokenWithoutAPid() } }

    #expect(throws: APIError.self) { try bench.host.respawn("a", cwd: "/tmp", env: [:], command: "sleep 60") }

    #expect(broken == false)
    // A command that sbd sends after the refusal can get lost, so the pane's state can't depend on one.
    #expect(bench.machine.seen.last?.contains("respawn-pane") == true, "\(bench.machine.seen)")
    #expect(try bench.pane()?.pid == pid)
    #expect(try bench.pane()?.livePids == [pid])
    try bench.expectServerSurvived()
  }

  @Test func aBrokenPaneReadsAsDead() throws {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    try bench.createBrokenPane()

    #expect(bench.host.isDead("a") == true)
    #expect(try bench.pane()?.dead == true)
  }

  static let create = Named<Start>("create", { try $0.create("a", cwd: "/tmp", env: [:], command: "sleep 60") })
  static let respawn = Named<Start>("respawn", { try $0.respawn("a", cwd: "/tmp", env: [:], command: "sleep 60") })

  @Test(arguments: [respawn, create])
  func aBrokenPaneStartsAgain(_ start: Named<Start>) throws {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    try bench.createBrokenPane()

    try start.value(bench.host)

    try bench.expectRunning()
    try bench.expectServerSurvived()
  }

  /// The last read of the host still shows the pane after a start that was not sent, so the pane has to stay.
  @Test(arguments: [["show-options", "-pqv"], ["new-window"]])
  func aBrokenPaneStaysWhenItsReplacementWasNotSent(refused: [String]) throws {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    try bench.createBrokenPane()
    bench.machine.answer = { if $0.starts(with: refused) { throw RemoteShell.notSent } else { nil } }

    #expect(throws: HostCommandNotSent.self) {
      try bench.host.respawn("a", cwd: "/tmp", env: [:], command: "sleep 60")
    }

    #expect(try bench.pane()?.dead == true)
    bench.machine.answer = { _ in nil }
    try bench.host.respawn("a", cwd: "/tmp", env: [:], command: "sleep 60")
    try bench.expectRunning()
  }

  @Test func aPlaceholderThatStillRunsReadsAsDead() throws {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    try bench.createHeldPlaceholder()

    #expect(bench.host.isDead("a") == true)
    #expect(bench.host.isDead("a", paneId: try bench.paneId()) == true)
    #expect(try bench.pane()?.dead == true)
    try bench.expectTmuxReportsRunning()
  }

  @Test(arguments: [respawn, create], [(ForkError.refused[0], 0)] + ForkError.refused.map { ($0, 1) })
  private func aStartReplacesAPlaceholderThatStillRuns(_ start: Named<Start>, refusal: (error: ForkError, count: Int))
    throws
  {
    let bench = try Bench(refusal.error)
    defer { bench.stop() }
    try bench.createHeldPlaceholder()
    let placeholder = try #require(try bench.pane()).pid
    try bench.refuse(refusal.count)
    var broken: Bool?
    bench.machine.after = { ran in if ran.contains("respawn-pane") { broken = try? bench.readsAsBrokenWithoutAPid() } }

    try start.value(bench.host)

    #expect(broken == (refusal.count > 0))
    #expect(try bench.refusalsLeft() == 0)
    try bench.expectRunning()
    #expect(try bench.pane()?.pid != placeholder)
    let command = try bench.host.run(["display-message", "-p", "-t", "=a:", "#{pane_start_command}"])
    #expect(command.contains("sleep 60"), "\(command)")
    try bench.expectStartingOptionCleared()
    try bench.expectServerSurvived()
  }

  /// Each row is a placeholder that sbd read, what another tmux client did to the pane before sbd's respawn, and the
  /// command of the start. `runs` is a program that still runs, `exited` is one that exited, and `broken` is a respawn
  /// that got no terminal. tmux starts a pane's last command again when a respawn gives none, so the rows without a
  /// command and without a running program are absent: that respawn ends no program.
  @Test(
    arguments: [
      (live: true, raced: "nothing", command: "sleep 60", starts: true),
      (live: false, raced: "nothing", command: "sleep 60", starts: true),
      (live: true, raced: "runs", command: "sleep 60", starts: false),
      (live: false, raced: "runs", command: "sleep 60", starts: false),
      (live: true, raced: "exited", command: "sleep 60", starts: true),
      (live: false, raced: "exited", command: "sleep 60", starts: true),
      (live: true, raced: "broken", command: "sleep 60", starts: false),
      (live: false, raced: "broken", command: "sleep 60", starts: false),
      (live: true, raced: "nothing", command: nil, starts: false),
      (live: true, raced: "runs", command: nil, starts: false),
      (live: false, raced: "runs", command: nil, starts: false),
    ] as [(live: Bool, raced: String, command: String?, starts: Bool)])
  func respawnEndsOnlyAPlaceholderAndOnlyForACommand(
    _ row: (live: Bool, raced: String, command: String?, starts: Bool)
  ) throws {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    let host = bench.host
    try bench.createHeldPlaceholder()
    if !row.live {
      try FileManager.default.removeItem(atPath: "\(bench.dir)/hold/true")
      try #require(waitUntil(seconds: 10) { host.hasExited("a") })
    }
    try host.run(["set-option", "-p", "-t", "=a:", "remain-on-exit", "on"])
    var read = false
    var pid: Int?
    bench.machine.after = { ran in
      guard ran.first == "display-message", !read else { return }
      read = true
      let respawn = ["respawn-pane", "-k", "-t", "=a:"]
      switch row.raced {
      case "runs": _ = try? host.run(respawn + ["/bin/sleep", "25"])
      case "exited":
        _ = try? host.run(respawn + ["/bin/sh", "-c", "exit 0"])
        _ = waitUntil(seconds: 10) { host.hasExited("a") }
      case "broken":
        try? bench.refuse(1)
        // tmux 3.8 shows that the pane is broken only when this option is set.
        _ = try? host.run(["set-option", "-p", "-t", "=a:", TerminalHost.startingOption, "1", ";"] + respawn)
      default: break
      }
      pid = host.panePid("a")
    }
    let start = { try host.respawn("a", cwd: "/tmp", env: [:], command: row.command) }

    if row.starts { try start() } else { #expect(throws: APIError.self) { try start() } }

    #expect(read)
    try bench.expectServerSurvived()
    #expect((host.panePid("a") != pid) == row.starts)
    let command = try host.run(["display-message", "-p", "-t", "=a:", "#{pane_start_command}"])
    #expect(command.contains("sleep 60") == row.starts, "\(command)")
    if row.raced == "broken" {
      #expect(try bench.refusalsLeft() == 0)
      #expect(try host.run(["display-message", "-p", "-t", "=a:", TerminalHost.brokenFormat]) == "1\n")
    } else {
      // tmux 3.5 reports a broken pane as dead, and later versions report it as running.
      try bench.expectTmuxReportsRunning()
      #expect(try bench.readsAsBrokenWithoutAPid() == false)
    }
    #expect(try host.run(["show-options", "-p", "-t", "=a:"]).contains("remain-on-exit on"))
  }

  /// tmux runs a command of one word in a shell, so this pane isn't a placeholder.
  @Test func aShellCommandThatReadsLikeThePlaceholderKeepsRunning() throws {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    try bench.createHeldPane { try $0.create("a", cwd: "/tmp", env: [:], command: "/usr/bin/env true") }
    let pid = try #require(try bench.pane()).pid

    #expect(throws: APIError.self) { try Self.respawn.value(bench.host) }
    try Self.create.value(bench.host)

    try bench.expectRunning()
    #expect(try bench.pane()?.pid == pid)
    try bench.expectServerSurvived()
  }

  @Test func createIdleLeavesARunningProgramRunning() throws {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    try bench.host.create("a", cwd: "/tmp", env: [:], command: "sleep 60")
    let pid = try #require(try bench.pane()).pid

    #expect(try bench.host.createIdle("a", cwd: "/tmp", env: [:], message: "waiting") == false)

    try bench.expectRunning()
    #expect(try bench.pane()?.pid == pid)
  }

  static let paneCommands = [
    respawn,
    Named<Start>("clearScreen", { try $0.clearScreen("a") }),
  ]

  /// A remote command that times out can exit 0 and print nothing.
  @Test(
    arguments: [false, true].flatMap { broken in (paneCommands + [create]).map { (broken, $0) } },
    [
      Named("tmux fails", CommandResult(status: 1, stdout: "", stderr: "lost connection")),
      Named("tmux prints nothing", CommandResult(status: 0, stdout: "", stderr: "")),
      Named("tmux prints no value", CommandResult(status: 0, stdout: "%0:\n", stderr: "")),
    ])
  func aPaneThatSbdCannotReadGetsNoCommand(_ pane: (broken: Bool, command: Named<Start>), read: Named<CommandResult>)
    throws
  {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    try pane.broken ? bench.createBrokenPane() : bench.createExitedPane()
    bench.machine.seen = []
    bench.machine.answer = { $0.first == "display-message" ? read.value : nil }

    #expect(throws: APIError.self) { try pane.command.value(bench.host) }

    bench.machine.answer = { _ in nil }
    let unsafe: Set = ["send-keys", "respawn-pane", "new-window", "kill-pane"]
    #expect(bench.machine.seen.filter { !unsafe.isDisjoint(with: $0) } == [])
    try bench.expectServerSurvived()
  }

  /// The session has an exited pane and a broken pane, and its selection moves to the broken one after sbd read the
  /// exited one.
  @Test(arguments: paneCommands)
  func aCommandReachesOnlyThePaneThatSbdRead(_ command: Named<Start>) throws {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    let host = bench.host
    try bench.createBrokenPane()
    let broken = try bench.paneId()
    try host.run(["new-window", "-t", "=a:", "true"])
    try #require(waitUntil(seconds: 10) { (try? bench.paneId()) != broken && host.isDead("a") == true })
    let exited = try bench.paneId()
    let state = ["display-message", "-p", "-t", "=a:.\(exited)", "#{pane_dead} #{history_size}"]
    try #require(waitUntil(seconds: 10) { (try? host.run(state)) == "1 1\n" })
    var moved = false
    bench.machine.after = { ran in
      guard ran.first == "display-message", !moved else { return }
      moved = true
      _ = try? host.run(["select-window", "-l", "-t", "=a:"])
    }

    try command.value(host)

    #expect(moved)
    try bench.expectServerSurvived()
    // A respawn starts the pane, and a clear empties its history.
    #expect(try host.run(state) != "1 1\n")
    #expect(try bench.paneId() == broken)
    #expect(host.isDead("a") == true)
    #expect(host.panePid("a") ?? -1 == -1)
  }

  @Test func respawnLeavesAnotherSessionsPaneOnANewServer() throws {
    let bench = try Bench(ForkError.refused[0], keeper: false)
    defer { bench.stop() }
    try bench.createBrokenPane()
    let broken = try bench.paneId()
    var restarted = false
    bench.machine.after = { ran in
      guard ran.first == "display-message", !restarted else { return }
      restarted = true
      bench.restartServer(with: "b")
    }

    #expect(throws: APIError.self) {
      try bench.host.respawn("a", cwd: "/tmp", env: [:], command: "sleep 60")
    }

    #expect(try bench.paneId("b") == broken)
    #expect(try bench.host.checkedPanes()["b"]?.dead == false)
  }

  /// The pane that has the broken pane's session and id runs a program by the time `respawn` gives up.
  @Test func respawnThatGivesUpLeavesARunningPane() throws {
    let bench = try Bench(.other, keeper: false)
    defer { bench.stop() }
    try bench.createBrokenPane()
    let broken = try bench.paneId()
    try bench.refuse(100)
    var restarted = false
    bench.machine.after = { ran in
      guard ran.contains("new-window"), !restarted else { return }
      restarted = true
      try? bench.refuse(0)
      bench.restartServer(with: "a")
    }

    let error = #expect(throws: APIError.self) {
      try bench.host.respawn("a", cwd: "/tmp", env: [:], command: "sleep 60")
    }

    #expect(error?.description.contains(ForkError.other.text) == true, "\(String(describing: error))")
    #expect(try bench.paneId() == broken)
    try bench.expectRunning()
  }

  /// The pane that has the broken pane's session and id runs a program by the time `respawn` replaces it.
  @Test func respawnThatReplacesLeavesARunningPane() throws {
    let bench = try Bench(ForkError.refused[0], keeper: false)
    defer { bench.stop() }
    try bench.createBrokenPane()
    let broken = try bench.paneId().trimmingCharacters(in: .newlines)
    var restarted = false
    bench.machine.after = { ran in
      guard ran.contains("remain-on-exit-format"), !restarted else { return }
      restarted = true
      bench.restartServer(with: "a")
    }

    try bench.host.respawn("a", cwd: "/tmp", env: [:], command: "sleep 60")

    #expect(restarted)
    let panes = try bench.host.run(["list-panes", "-s", "-t", "=a", "-F", "#{pane_id} #{pane_dead}"])
    #expect(panes.split(separator: "\n").contains("\(broken) 0"), "\(panes)")
  }

  /// tmux 3.8 prints no pid for a pane whose program lost its terminal and still runs, as it does for a broken one.
  /// The test revokes the terminal, because on macOS 26 tmux doesn't see a program close its own.
  @Test func respawnLeavesARunningProgramThatLosesItsTerminal() throws {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    let host = bench.host
    let terminal = try bench.createPaneThatOutlivesItsTerminal()
    let pid = try #require(try bench.pane()).pid
    let id = try bench.paneId()
    let hidesPid = try bench.printsNoPidWithoutATerminal()
    var revoked = false
    var hidden = false
    var dead: Bool?
    bench.machine.after = { ran in
      guard ran.contains("respawn-pane") else { return }
      revoked = revoke(terminal) == 0
      if hidesPid { hidden = waitUntil(seconds: 10) { host.panePid("a") == nil } }
      dead = host.isDead("a")
    }

    let error = #expect(throws: APIError.self) { try host.respawn("a", cwd: "/tmp", env: [:], command: "sleep 60") }

    #expect(error?.description.hasSuffix("still active") == true, "\(String(describing: error))")
    #expect(revoked)
    #expect(hidden == hidesPid)
    #expect(dead == false)
    #expect(bench.machine.seen.last?.contains("respawn-pane") == true, "\(bench.machine.seen)")
    #expect(try bench.paneId() == id)
    #expect(kill(pid_t(pid), 0) == 0)
    #expect(host.isDead("a") == false)
    try bench.expectServerSurvived()
  }

  /// tmux runs `respawn-pane` on a pane whose program lost its terminal, though it reports the pane as running.
  @Test(arguments: [(ForkError.refused[0], 1), (ForkError.other, 0)])
  private func respawnOfAPaneWithoutATerminalLeavesNoBrokenPane(_ failure: ForkError, panes: Int) throws {
    let bench = try Bench(failure)
    defer { bench.stop() }
    let host = bench.host
    let terminal = try bench.createPaneThatOutlivesItsTerminal()
    let id = try bench.paneId()
    try bench.refuse(1)
    try #require(revoke(terminal) == 0)

    // tmux refuses with "still active", and opens no terminal, until it sees that the pane lost its own.
    #expect(
      waitUntil(seconds: 10) {
        do { try host.respawn("a", cwd: "/tmp", env: [:], command: "sleep 60") } catch {
          return !"\(error)".hasSuffix("still active")
        }
        return true
      })

    #expect(try bench.refusalsLeft() == 0)
    let left = (try? host.run(["list-panes", "-s", "-t", "=a", "-F", "#{pane_id}"])) ?? ""
    #expect(left.split(separator: "\n").count == panes, "\(left)")
    #expect(!left.split(separator: "\n").contains(Substring(id)))
    if panes > 0 { try bench.expectRunning() }
    try bench.expectServerSurvived()
  }

  /// An error such as a lost connection doesn't say whether tmux ran the command.
  @Test func respawnSendsNothingAfterAnErrorThatTmuxDidNotWrite() throws {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    try bench.createExitedPane()
    bench.machine.seen = []
    bench.machine.answer = {
      $0.contains("respawn-pane") ? CommandResult(status: 1, stdout: "", stderr: "lost connection") : nil
    }

    #expect(throws: APIError.self) { try bench.host.respawn("a", cwd: "/tmp", env: [:], command: "sleep 60") }

    #expect(bench.machine.seen.last?.contains("respawn-pane") == true, "\(bench.machine.seen)")
  }

  @Test(arguments: [nil, "", "50% #{pane_dead_status}", "done;", #"done\;"#, "done\r", "done\n"] as [String?])
  func aReplacedPaneKeepsItsExitMessage(_ message: String?) throws {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    try bench.createExitedPane(deadMessage: message)
    let readMessage = ["show-options", "-pqv", "-t", "=a:", "remain-on-exit-format"]
    let before = try bench.host.run(readMessage)
    try #require(before == message.map { $0.replacingOccurrences(of: "#", with: "##") + "\n" } ?? "")
    try bench.refuse(1)

    try bench.host.respawn("a", cwd: "/tmp", env: [:], command: "sleep 60")

    #expect(try bench.refusalsLeft() == 0)
    #expect(try bench.host.run(readMessage) == before)
  }

  /// What each tmux version prints for `#{pane_dead}` and `#{pane_pid}` of a pane, and whether the pane is broken.
  @Test(arguments: [
    (version: "3.4 and 3.5", dead: "1", pid: "-1", marked: "1", broken: "1"),
    ("3.7", "0", "-1", "1", "1"),
    ("3.7, unmarked", "0", "-1", "", "1"),
    ("3.8", "0", "", "1", "1"),
    ("3.8, exiting", "0", "", "", "0"),
    ("3.8, exiting after tmux refused a respawn", "0", "", "0", "0"),
    ("3.8, exited", "1", "", "1", "0"),
    ("3.7, exited", "1", "653", "1", "0"),
    ("any, running", "0", "653", "", "0"),
    ("any, running and marked", "0", "653", "1", "0"),
  ])
  func aPaneIsBrokenInTheFormEachTmuxReportsIt(
    _ pane: (version: String, dead: String, pid: String, marked: String, broken: String)
  ) throws {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    let format = TerminalHost.brokenFormat.replacingOccurrences(of: "#{pane_dead}", with: pane.dead)
      .replacingOccurrences(of: "#{pane_pid}", with: pane.pid)
      .replacingOccurrences(of: "#{\(TerminalHost.startingOption)}", with: pane.marked)

    #expect(try bench.host.run(["display-message", "-p", "-t", "=keeper:", format]) == pane.broken + "\n")
  }

  @Test func clearingABrokenPaneLeavesTheServerRunning() throws {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    try bench.createBrokenPane()

    try bench.host.clearScreen("a")

    try bench.expectServerSurvived()
  }
}
