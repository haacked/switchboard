import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// An error that `forkpty` gives inside tmux, and the text that tmux prints for it.
private struct ForkError: Sendable, CustomTestStringConvertible {
  let number: Int32
  let text: String
  var testDescription: String { text }

  /// macOS 26 and macOS 27 report a refused terminal with different numbers.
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

/// A private tmux server whose `forkpty` fails as often as `refuse` says. The session `keeper` runs beside the
/// session `a` that the tests start, and its pid shows whether the server survived.
private struct Bench {
  let dir: String
  let host: TerminalHost
  let keeperPid: Int

  init(_ error: ForkError, keeper: Bool = true) throws {
    let real = try #require(findExecutable("tmux"))
    let library = try FailingFork.library.get()
    dir = try makeShortTempFolder()
    // SIP drops DYLD_ variables when /bin/sh starts, so the script sets them itself.
    let script = """
      #!/bin/sh
      export DYLD_INSERT_LIBRARIES='\(library)' SB_FORK_FAILURES='\(dir)/failures' SB_FORK_ERRNO='\(error.number)'
      exec '\(real)' "$@"

      """
    try script.write(toFile: "\(dir)/tmux", atomically: true, encoding: .utf8)
    chmod("\(dir)/tmux", 0o755)
    var config = Config()
    config.tmux = "\(dir)/tmux"
    host = try TerminalHost(home: Home(path: dir), config: config)
    if keeper {
      try host.create("keeper", cwd: "/tmp", env: [:], command: "sleep 60")
      keeperPid = try #require(try host.checkedPanes()["keeper"]).pid
    } else {
      keeperPid = 0
    }
  }

  func stop() {
    _ = try? host.run(["kill-server"])
    try? FileManager.default.removeItem(atPath: dir)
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

  func createExitedPane(env: [String: String] = [:], deadMessage: String = "stopped") throws {
    try host.create("a", cwd: "/tmp", env: env, command: "true", deadMessage: deadMessage)
    try #require(waitUntil(seconds: 10) { host.isDead("a") == true })
  }

  /// Leaves the pane that a `respawn` leaves when sbd stops right after tmux got no terminal: it has no program, and
  /// tmux doesn't mark it dead.
  func createBrokenPane() throws {
    try createExitedPane()
    try refuse(1)
    let error = #expect(throws: APIError.self) { try host.run(TerminalHost.respawnArgs("a", ["sleep 60"])) }
    try #require(error?.description.contains("fork failed") == true)
    try #require(try refusalsLeft() == 0)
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

    #expect(throws: APIError.self) { try bench.host.respawn("a", cwd: "/tmp", env: [:], command: "sleep 60") }

    #expect(try bench.pane()?.pid == pid)
    #expect(try bench.pane()?.livePids == [pid])
    try bench.expectStartingOptionCleared()
    try bench.expectServerSurvived()
  }

  @Test func aBrokenPaneReadsAsDead() throws {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    try bench.createBrokenPane()

    #expect(bench.host.isDead("a") == true)
    #expect(try bench.pane()?.dead == true)
  }

  @Test(
    arguments: [
      Named<Start>(
        "respawn", { try $0.respawn("a", cwd: "/tmp", env: [:], command: "sleep 60") }),
      Named<Start>("create", { try $0.create("a", cwd: "/tmp", env: [:], command: "sleep 60") }),
    ])
  func aBrokenPaneStartsAgain(_ start: Named<Start>) throws {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    try bench.createBrokenPane()

    try start.value(bench.host)

    try bench.expectRunning()
    try bench.expectServerSurvived()
  }

  @Test func clearingABrokenPaneLeavesTheServerRunning() throws {
    let bench = try Bench(ForkError.refused[0])
    defer { bench.stop() }
    try bench.createBrokenPane()

    try bench.host.clearScreen("a")

    try bench.expectServerSurvived()
  }
}
