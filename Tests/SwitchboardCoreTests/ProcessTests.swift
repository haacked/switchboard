import Foundation
import Testing
import os

@testable import SwitchboardCore

@Suite struct ProcessTests {
  /// Swift Testing runs tests on the cooperative pool, which has one thread
  /// per CPU, and integration tests call runCommand from there in parallel.
  @Test(
    .timeLimit(.minutes(1))) func runsMoreCommandsAtOnceThanThereAreCPUs() async
  {
    let count = 2 * ProcessInfo.processInfo.activeProcessorCount
    let statuses = await withTaskGroup(of: Int32.self) { group in
      for _ in 0..<count {
        group.addTask { (try? runCommand("/bin/sleep", ["0.2"]))?.status ?? -1 }
      }
      return await group.reduce(into: [Int32]()) { $0.append($1) }
    }
    #expect(statuses == Array(repeating: 0, count: count))
  }

  @Test(.timeLimit(.minutes(1))) func endsACommandThatOutlastsItsTimeout() throws {
    let start = Date()
    let r = try runCommand("/bin/sleep", ["30"], timeout: 0.3)
    #expect(r.status != 0)
    #expect(Date().timeIntervalSince(start) < 10)
  }

  /// Process raises an exception that Swift can't catch for a NUL, which would end the program.
  @Test func refusesANulInAnArgumentOrTheEnvironment() {
    #expect(throws: APIError.self) { try runCommand("/bin/echo", ["a\u{0}b"]) }
    #expect(throws: APIError.self) { try runCommand("/bin/echo", ["hi"], env: ["X": "a\u{0}b"]) }
  }

  @Test func leavesACommandThatFinishesInTimeAlone() throws {
    #expect(try runCommand("/bin/echo", ["hi"], timeout: 30).stdout == "hi\n")
  }

  // MARK: ancestors(of:)

  /// The input is larger than a pipe holds. The write therefore still waits when the program exits.
  @Test(.timeLimit(.minutes(1))) func aProgramThatExitsWithoutReadingItsInputReturnsItsStatus() throws {
    let r = try runCommand("/bin/sh", ["-c", "exit 3"], input: Data(count: 1 << 20), timeout: 30)
    #expect(r.status == 3)
  }

  @Test func ancestorsOfThisProcessHoldItselfItsParentAndLaunchd() throws {
    let ancestry = try #require(Processes.ancestors(of: Int(getpid())))

    #expect(ancestry.isSuperset(of: [Int(getpid()), Int(getppid()), 1]), "\(ancestry)")
  }

  /// `Int32.max` passes `Processes.isValidPid` and names no process. `Int32.max + 1` fails it.
  @Test(arguments: [0, -1, Int(Int32.max), Int(Int32.max) + 1])
  func ancestorsOfAPidThatNamesNoProcessIsNil(pid: Int) {
    #expect(Processes.ancestors(of: pid) == nil)
  }

  /// A script that runs sb makes sb a grandchild of the pane's process.
  @Test(.timeLimit(.minutes(1))) func ancestorsOfAGrandchildHoldItsParentAndThisProcess() throws {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sh")
    child.arguments = ["-c", "/bin/sleep 30 >/dev/null & echo $!; wait"]
    let output = Pipe()
    child.standardOutput = output
    try child.run()
    let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
    let grandchild = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)), "\(line)")
    defer {
      kill(pid_t(grandchild), SIGKILL)
      kill(child.processIdentifier, SIGKILL)
      child.waitUntilExit()
    }

    let ancestry = try #require(Processes.ancestors(of: grandchild))

    #expect(ancestry.isSuperset(of: [grandchild, Int(child.processIdentifier), Int(getpid()), 1]), "\(ancestry)")
  }

  /// The kernel moves the children of a process that exits to launchd.
  @Test(.timeLimit(.minutes(1))) func ancestorsOfAnOrphanAreItAndLaunchd() throws {
    let r = try runCommand("/bin/sh", ["-c", "/bin/sleep 30 </dev/null >/dev/null 2>&1 & echo $!"], timeout: 30)
    let orphan = try #require(Int(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)), "\(r.stdout)")
    defer { kill(pid_t(orphan), SIGKILL) }

    #expect(Processes.ancestors(of: orphan) == [orphan, 1])
  }
}

/// `CommandResult.timedOut` tells a timeout apart from the status that a program gives when SIGTERM ends it.
@Suite struct ProcessesTimeoutTests {
  /// The shell waits on `sleep` in the background, so the trap runs as soon as SIGTERM arrives.
  @Test(.timeLimit(.minutes(1))) func aProgramThatExitsOneOnSIGTERMIsReportedAsTimedOut() throws {
    let r = try runCommand("/bin/bash", ["-c", "trap 'exit 1' TERM; sleep 30 & wait"], timeout: 0.3)

    #expect(r.status == 1)
    #expect(r.timedOut)
  }

  /// The background `sleep` ignores SIGTERM, so it keeps the pipes open after SIGTERM ends the shell.
  @Test(.timeLimit(.minutes(1))) func aChildThatHoldsThePipesAfterTheTimeoutDoesNotHoldTheCaller() throws {
    let start = Date()
    let r = try runCommand(
      "/bin/bash", ["-c", "trap 'exit 1' TERM; (trap '' TERM; exec sleep 20) & echo $!; wait"], timeout: 0.3)
    let elapsed = Date().timeIntervalSince(start)
    if let pid = pid_t(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) { kill(pid, SIGKILL) }

    #expect(elapsed < 5)
    #expect(r.timedOut)
    #expect(r.status == 1)
    #expect(pid_t(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) != nil, "\(r.stdout)")
  }

  /// The program exits at once, and its background child keeps the pipes open past the timeout.
  @Test(.timeLimit(.minutes(1))) func aChildThatHoldsThePipesOfAProgramThatExitedInTimeDoesNotHoldTheCaller() throws {
    let start = Date()
    let r = try runCommand("/bin/sh", ["-c", "sleep 20 & echo $!"], timeout: 0.5)
    let elapsed = Date().timeIntervalSince(start)
    if let pid = pid_t(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) { kill(pid, SIGKILL) }

    #expect(elapsed < 5)
    #expect(r.timedOut)
    #expect(r.status == 0)
  }

  /// The background `yes` writes without end. Once `runCommand` gives up on the pipe, the reader closes it, and
  /// `yes` dies of SIGPIPE instead of filling memory.
  @Test(.timeLimit(.minutes(1))) func aChildThatKeepsWritingAfterTheCallReturnsDiesOfSIGPIPE() throws {
    let r = try runCommand("/bin/sh", ["-c", "yes > /dev/stderr & echo $! >&1; exit 0"], timeout: 0.1)
    let pid = try #require(pid_t(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)), "\(r.stdout)")
    defer { kill(pid, SIGKILL) }

    let deadline = Date().addingTimeInterval(10)
    while kill(pid, 0) == 0, Date() < deadline { usleep(50_000) }

    #expect(r.timedOut)
    #expect(kill(pid, 0) != 0, "yes still runs")
  }

  /// `exec` keeps the ignored SIGTERM, so only SIGKILL ends `sleep`.
  @Test(.timeLimit(.minutes(1))) func aProgramThatIgnoresSIGTERMEndsBySIGKILL() throws {
    let start = Date()
    let r = try runCommand("/bin/sh", ["-c", "trap '' TERM; exec /bin/sleep 30"], timeout: 0.3)

    #expect(Date().timeIntervalSince(start) < 0.3 + 3 * killGrace + 2)
    #expect(r.timedOut)
    #expect(r.status == SIGKILL)
  }

  /// No signal reaches `sleep` here, as none ends a program in uninterruptible sleep before its system call returns.
  /// `runCommand` returns without reading the status of a program that still runs, which would end this process.
  @Test(.timeLimit(.minutes(1))) func aProgramThatNoSignalEndsDoesNotHoldTheCaller() throws {
    let signalled = OSAllocatedUnfairLock<[Int32]>(initialState: [])
    let pid = OSAllocatedUnfairLock<pid_t?>(initialState: nil)
    let start = Date()
    let r = try runCommand("/bin/sleep", ["30"], env: nil, input: nil, timeout: 0.3, cwd: nil) { p, s in
      pid.withLock { $0 = p }
      signalled.withLock { $0.append(s) }
    }
    let elapsed = Date().timeIntervalSince(start)
    if let p = pid.withLock({ $0 }) { kill(p, SIGKILL) }

    #expect(elapsed < 0.3 + 3 * killGrace + 2)
    #expect(signalled.withLock { $0 } == [SIGTERM, SIGKILL])
    #expect(r.timedOut)
    #expect(r.status == CommandResult.unfinished)
  }

  @Test func aProgramThatFinishesInTimeIsNotTimedOut() throws {
    let r = try runCommand("/bin/sh", ["-c", "exit 1"], timeout: 30)

    #expect(r.status == 1)
    #expect(!r.timedOut)
  }
}

@Suite struct ShellQuoteTests {
  @Test(arguments: [
    ("", "''"), ("a b", "'a b'"), ("'", #"''\'''"#), ("it's", #"'it'\''s'"#), ("''", #"''\'''\'''"#),
    ("$HOME `id` \"x\"", "'$HOME `id` \"x\"'"), ("line\nbreak", "'line\nbreak'"), ("héllo ✓ 日本", "'héllo ✓ 日本'"),
    ("e\u{301}", "'e\u{301}'"), ("a\\b", "'a\\b'"),
  ])
  func putsTheTextInSingleQuotes(text: String, quoted: String) {
    #expect(Array(shellQuote(text).utf8) == Array(quoted.utf8))
  }

  /// A `'` and the combining character after it are one character.
  @Test(arguments: ["'\u{301}; touch /tmp/sb-injected; '\u{301}", "'\u{FE0F}x", "a'\u{200D}b", "e\u{301}'"])
  func escapesAQuoteBeforeACombiningCharacter(text: String) {
    let quoted = shellQuote(text)

    #expect(
      !quoted.dropFirst().dropLast().replacingOccurrences(of: "'\\''", with: "", options: .literal).unicodeScalars
        .contains("'"))
  }

  /// The shell reads the command from stdin, because `Process` decomposes the characters of an
  /// argument.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      "'\u{301}; echo INJECTED; '\u{301}", "'\u{FE0F}x", "a'\u{200D}b", "e\u{301}'", "'", "it's", "'\\''", "",
      "$(echo INJECTED)", "`echo INJECTED`", "a; echo INJECTED", "line\nbreak", "héllo ✓ 日本", "\\", "%s", "-n",
    ])
  func aShellReadsTheQuotedTextAsTheSameBytes(text: String) throws {
    let r = try runCommand("/bin/sh", [], input: Data("printf %s \(shellQuote(text))\n".utf8), timeout: 30)

    #expect(r.status == 0)
    #expect(Array(r.stdout.utf8) == Array(text.utf8))
    #expect(r.stderr.isEmpty)
  }
}
