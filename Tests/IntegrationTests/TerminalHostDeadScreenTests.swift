import Foundation
import SwitchboardCore
import TestHomes
import Testing

@testable import SwitchboardService

/// A private tmux server under a short temporary home, reached through this Mac's `SessionSite`. A Unix socket path
/// can't pass 104 bytes, so the home lives in /tmp.
private final class DeadPaneBench {
  let dir: String
  /// The reads go through the protocol, as sbd's code reaches every site.
  let site: any SessionSite
  let terminals: TerminalHost
  let pane = "s1-claude"

  init() throws {
    dir = try TestHome.make()
    let mac = try MacSite(home: Home(path: dir), config: Config())
    site = mac
    terminals = mac.terminals()
  }

  deinit {
    _ = try? TestHome.reap(dir)
  }

  /// Writes `body` as a script in the home and returns the pane command that runs it with plain `sh`, so no shell
  /// profile prints into the pane. `exec` makes the script the pane's process, so its exit is the pane's exit.
  func script(_ name: String, _ body: String) throws -> String {
    let path = "\(dir)/\(name).sh"
    try body.write(toFile: path, atomically: true, encoding: .utf8)
    return "exec /bin/sh \(shellQuote(path))"
  }

  func waitUntil(_ what: String, _ ok: () throws -> Bool) throws {
    for _ in 0..<100 {
      if (try? ok()) == true { return }
      usleep(100_000)
    }
    throw TestError(description: "timed out waiting for \(what)")
  }

  /// Starts the pane as `startClaude` does and waits for its program to exit. The program prints 60 numbered lines,
  /// more than the 50-row pane holds, and exits 0. It stands for the conversation that ran before the failed resume.
  func runEarlierProgram() throws {
    let command = try script(
      "earlier", "i=1\nwhile [ $i -le 60 ]; do echo old-line-$i; i=$((i+1)); done\nexit 0\n")
    try terminals.create(pane, cwd: dir, env: [:], command: command, deadMessage: Service.stoppedPaneMessage)
    try waitUntil("the earlier program to exit") { try site.exitText(pane) == "status 0" }
  }

  /// Clears the dead pane's scrollback and respawns it, as sbd launches claude, with a program that prints `body`'s
  /// output and exits with `status`, as a failed resume does. It waits until the pane is dead again and `marker` is
  /// somewhere in the pane, on the screen or in the scrollback.
  func respawnFailing(_ body: String, status: Int32, marker: String) throws {
    let command = try script("failing", "\(body)\nexit \(status)\n")
    try site.clearHistory(pane)
    try terminals.respawn(pane, cwd: dir, env: [:], command: command)
    try waitUntil("the failing program to exit") {
      try site.exitText(pane) == "status \(status)" && terminals.screen(pane, history: 200).contains(marker)
    }
  }
}

private let errorLine = "No conversation found with session ID: 0b9f3c1e-5d2a-4f8e-9c7b-1a2b3c4d5e6f"

/// The lines that are left once the lines that tmux and sbd add to a dead pane are dropped.
private func programLines(_ screen: String) -> [String] {
  screen.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    .filter { !$0.isEmpty && $0 != Service.stoppedPaneMessage && !$0.hasPrefix("Pane is dead (") }
}

/// Risk 3 of the resume-failure plan: after `clear-history` and `respawn-pane`, the dead pane's scrollback and
/// screen hold every line of the new program's output and none of the earlier program's, so the conversation that
/// ran before never reaches the diagnosis or the event log. tmux leaves the cursor on the bottom row after a respawn,
/// so the new program's output scrolls into the scrollback.
@Suite(.blocking(timeLimit: .seconds(60))) struct TerminalHostDeadScreenTests {
  @Test func theDeadScreenAfterARespawnHoldsOnlyTheNewProgramsOutput() throws {
    let bench = try DeadPaneBench()
    try bench.runEarlierProgram()
    try #require(try bench.site.deadScreen(bench.pane).contains("old-line-1"))
    try bench.respawnFailing("echo \(shellQuote(errorLine))", status: 1, marker: errorLine)

    let screen = try bench.site.deadScreen(bench.pane)

    #expect(programLines(screen) == [errorLine], "\(screen)")
  }

  @Test func theDeadScreenHasNoColors() throws {
    let bench = try DeadPaneBench()
    try bench.runEarlierProgram()
    try bench.respawnFailing(#"printf '\033[31m%s\033[0m\n' 'colored error'"#, status: 1, marker: "colored error")

    let screen = try bench.site.deadScreen(bench.pane)
    try #require(screen.contains("colored error"), "\(screen)")

    #expect(!screen.contains("\u{1B}"), "\(screen.debugDescription)")
  }

  /// The real Code Mode failure prints three lines, one of them indented.
  @Test func theDeadScreenKeepsEveryLineOfAMultiLineError() throws {
    let lines = [
      "This session was started in Code Mode (experimental), which is off, so it can't be resumed.",
      "To resume it, run:",
      "  CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1 claude --resume 0b9f3c1e-5d2a-4f8e-9c7b-1a2b3c4d5e6f",
    ]
    let bench = try DeadPaneBench()
    try bench.runEarlierProgram()
    try bench.respawnFailing(
      lines.map { "echo \(shellQuote($0))" }.joined(separator: "\n"), status: 1, marker: "To resume it")

    let screen = try bench.site.deadScreen(bench.pane)

    #expect(programLines(screen) == lines.map { $0.trimmingCharacters(in: .whitespaces) }, "\(screen)")
    #expect(!screen.contains("old-line-"), "\(screen)")
  }

  @Test(arguments: [Int32(1), 3, 127])
  func theExitTextNamesTheNewProgramsStatus(status: Int32) throws {
    let bench = try DeadPaneBench()
    try bench.runEarlierProgram()
    try bench.respawnFailing("echo failed", status: status, marker: "failed")

    #expect(try bench.site.exitText(bench.pane) == "status \(status)")
  }

  /// The exit text of a signal death names the signal, so it differs from a status.
  @Test func theExitTextOfAProgramThatASignalKilledNamesTheSignal() throws {
    let bench = try DeadPaneBench()
    try bench.runEarlierProgram()
    let command = try bench.script("killed", "echo killed\nkill -9 $$\n")
    try bench.site.clearHistory(bench.pane)
    try bench.terminals.respawn(bench.pane, cwd: bench.dir, env: [:], command: command)
    try bench.waitUntil("the killed program to die") {
      try bench.site.exitText(bench.pane)?.hasPrefix("signal ") == true
    }

    let text = try bench.site.exitText(bench.pane)

    #expect(text?.hasPrefix("signal ") == true, "\(String(describing: text))")
  }

  @Test func theExitTextOfAMissingPaneIsNil() throws {
    let bench = try DeadPaneBench()
    try bench.runEarlierProgram()

    #expect(try bench.site.exitText("no-such-pane") == nil)
  }
}
