#if os(Linux)
  import CLinux
  import Foundation
  import SwitchboardCore
  import TestHomes
  import Testing
  import os

  @testable import SwitchboardService

  /// Checks `condition` every 20 ms for up to 20 seconds. Returns whether it came true.
  private func comesTrue(_ condition: () -> Bool) -> Bool {
    for _ in 0..<1000 {
      if condition() { return true }
      usleep(20_000)
    }
    return condition()
  }

  /// The Linux code behind sbd's caller check, `DetachedRun`, and the read of tmux's panes. The unit tests of all three
  /// run only on macOS.
  @Suite(.blocking(timeLimit: .seconds(60))) struct LinuxProcessTests {
    /// Accepts the connection of a new `nc` and returns the token that names it.
    private func client(_ body: (Process, audit_token_t) throws -> Void) throws {
      let folder = try TestHome.make()
      defer { _ = try? TestHome.reap(folder) }
      let listener = try UnixSocket.listen(path: "\(folder)/s.sock")
      defer { close(listener) }
      let nc = Process()
      nc.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
      nc.arguments = ["-U", "\(folder)/s.sock"]
      nc.standardInput = Pipe()
      try nc.run()
      defer { nc.terminate() }
      let fd = try acceptOne(listener)
      defer { close(fd) }
      try body(nc, try #require(UnixSocket.peerToken(fd)))
    }

    @Test func aConnectedProcessResolvesToItsProgram() throws {
      try client { nc, token in
        #expect(token.pid == nc.processIdentifier)
        #expect(SecAppCodeLookup().isLive(token))
        #expect(SecAppCodeLookup().codePath(of: token) == realPath("/usr/bin/nc"))
      }
    }

    @Test func aProcessThatExitedResolvesToNothing() throws {
      try client { nc, token in
        nc.terminate()
        nc.waitUntilExit()

        #expect(!SecAppCodeLookup().isLive(token))
        #expect(SecAppCodeLookup().codePath(of: token) == nil)
      }
    }

    @Test func aLaterProcessWithThePidResolvesToNothing() throws {
      try client { _, token in
        let earlier = audit_token_t(pid: token.pid, startTime: token.startTime - 1)

        #expect(!SecAppCodeLookup().isLive(earlier))
        #expect(SecAppCodeLookup().codePath(of: earlier) == nil)
      }
    }

    @Test func aLinkThatTheKernelRefusesToReadIsHidden() {
      #expect(Processes.isHidden("/proc/1/cwd"))
      #expect(!Processes.isHidden("/proc/self/cwd"))
      #expect(!Processes.isHidden("/proc/self/fd/99999"), "a file that the process closed")
      #expect(!Processes.isHidden("/proc/999999999/cwd"), "a process that exited")
    }

    /// A hidden process of this user would keep the worktree of every removal test that runs beside this one, so the
    /// test hides links of its own process, whose open files the kernel lists.
    @Test(arguments: ["/cwd", "/fd/", nil]) func aProcessWithAHiddenLinkCountsAsUnlisted(_ hidden: String?) {
      func isHidden(_ link: String) -> Bool { hidden.map { link.contains($0) } ?? false }
      var unlisted = false
      _ = Processes.firstUse(
        of: getpid(), countingFolders: true, unlisted: { unlisted = true },
        read: { isHidden($0) ? nil : Processes.procLink($0) }, hides: isHidden
      ) { _ in false }

      #expect(unlisted == (hidden != nil))
    }

    /// Starts `/bin/sleep` stopped, from a thread that ends after `body` returns. The kernel sends a child's death
    /// signal when the thread that started it ends, as it does when all of sbd dies.
    private func startFromAThreadThatEnds(_ seconds: String, _ body: @escaping @Sendable (pid_t) -> Void) throws
      -> pid_t
    {
      let started = OSAllocatedUnfairLock(initialState: pid_t(-1))
      let done = DispatchSemaphore(value: 0)
      let thread = Thread {
        let argv = ["/bin/sleep", seconds].map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        let pid = linux_spawn_stopped("/bin/sleep", argv, [nil], "/", 2)
        started.withLock { $0 = pid }
        if pid > 0 { body(pid) }
        done.signal()
      }
      thread.start()
      done.wait()
      let pid = started.withLock { $0 }
      try #require(pid > 0)
      return pid
    }

    @Test func aStoppedChildDiesWithTheThreadThatStartedIt() throws {
      let pid = try startFromAThreadThatEnds("30") { _ in }
      var status: Int32 = 0

      let ended = comesTrue { waitpid(pid, &status, WNOHANG) == pid }
      if !ended { kill(pid, SIGKILL) }

      #expect(ended)
      #expect(status & 0x7f == SIGKILL)
    }

    @Test func aContinuedProgramOutlivesTheThreadThatStartedIt() throws {
      let pid = try startFromAThreadThatEnds("1") { pid in
        kill(pid, SIGCONT)
        _ = comesTrue { ProcessTable.argv(of: pid).first == "/bin/sleep" }
      }
      var status: Int32 = -1

      let ended = comesTrue { waitpid(pid, &status, WNOHANG) == pid }
      if !ended { kill(pid, SIGKILL) }

      #expect(ended)
      #expect(status == 0)
    }

    @Test func aProcessThatNobodyReapedIsNotLive() throws {
      let pid = try startFromAThreadThatEnds("30") { pid in
        kill(pid, SIGCONT)
        _ = comesTrue { ProcessTable.argv(of: pid).first == "/bin/sleep" }
      }
      defer { waitpid(pid, nil, 0) }
      let token = audit_token_t(pid: pid, startTime: try #require(Processes.startTime(of: Int(pid))))
      #expect(SecAppCodeLookup().isLive(token))

      kill(pid, SIGKILL)
      #expect(comesTrue { Processes.row(of: pid)?.isZombie == true })

      #expect(!SecAppCodeLookup().isLive(token))
      #expect(SecAppCodeLookup().codePath(of: token) == nil)
    }

    @Test func aDetachedProgramStartsOnlyAfterOnStartReturns() throws {
      let folder = try TestHome.make()
      defer { _ = try? TestHome.reap(folder) }
      let made = "\(folder)/made"
      var pid: pid_t = 0
      var early = true

      let result = try DetachedRun.run(
        executable: "/bin/sh", arguments: ["-c", "echo $$ >made; ps -o sid= -p $$"], env: ["PATH": "/usr/bin:/bin"],
        folder: folder, log: "\(folder)/log", timeout: 20,
        onStart: {
          pid = $0
          usleep(300_000)
          early = FileManager.default.fileExists(atPath: made)
        })

      #expect(!early)
      #expect(result.exit == 0)
      #expect(try String(contentsOfFile: made, encoding: .utf8) == "\(pid)\n")
      #expect(result.tail == "\(pid)", "the child leads its own session")
    }

    @Test func aDetachedProgramStartsWithNoSignalBlockedOrIgnored() throws {
      let folder = try TestHome.make()
      defer { _ = try? TestHome.reap(folder) }
      let log = "\(folder)/log"
      // An ignored signal stays ignored across exec, and sbd ignores this one.
      _ = ignoreSIGPIPE

      _ = try DetachedRun.run(
        executable: "/usr/bin/grep", arguments: ["-E", "^Sig(Blk|Ign):", "/proc/self/status"], env: [:],
        folder: folder, log: log, timeout: 20)

      let none = String(repeating: "0", count: 16)
      #expect(try String(contentsOfFile: log, encoding: .utf8) == "SigBlk:\t\(none)\nSigIgn:\t\(none)\n")
    }

    /// The fake tmux fails its first `list-panes` as a server that is exiting does. Its later answers list a pane, or
    /// say that no server runs.
    @Test(arguments: ["server exited unexpectedly", "no current target"], [true, false])
    func thePanesAreReadAgainWhenTmuxFailsOnce(_ error: String, _ isRunning: Bool) throws {
      let folder = try TestHome.make()
      defer { _ = try? TestHome.reap(folder) }
      let (tmux, flag) = ("\(folder)/tmux", "\(folder)/fail")
      let answer = isRunning ? #"printf 'a\t12\t0\t0\t11\ttitle\n'"# : "echo 'no server running on s' >&2; exit 1"
      try """
      #!/bin/sh
      case " $* " in *" list-panes "*)
        if /bin/rm '\(flag)' 2>/dev/null; then echo '\(error)' >&2; exit 1; fi
        \(answer) ;;
      esac

      """.write(toFile: tmux, atomically: true, encoding: .utf8)
      chmod(tmux, 0o755)
      FileManager.default.createFile(atPath: flag, contents: nil)
      var config = Config()
      config.tmux = tmux
      let host = try TerminalHost(home: Home(path: folder), config: config, machine: LocalMachine())

      let panes = try host.checkedPanes()

      #expect(!FileManager.default.fileExists(atPath: flag), "tmux failed once")
      #expect(panes.mapValues(\.pid) == (isRunning ? ["a": 12] : [:]))
    }

    @Test func aDetachedProgramGetsOnlyItsEnvironmentAndFiles() throws {
      let folder = try TestHome.make()
      defer { _ = try? TestHome.reap(folder) }
      let log = "\(folder)/log"

      _ = try DetachedRun.run(
        executable: "/usr/bin/env", arguments: [], env: ["ONLY": "this"], folder: folder, log: log, timeout: 20)
      let env = try String(contentsOfFile: log, encoding: .utf8)
      _ = try DetachedRun.run(
        executable: "/usr/bin/ls", arguments: ["/proc/self/fd"], env: [:], folder: folder, log: log, timeout: 20)
      let files = try String(contentsOfFile: log, encoding: .utf8)

      #expect(env == "ONLY=this\n")
      // ls opens the folder itself as 3.
      #expect(files == "0\n1\n2\n3\n")
    }

    @Test(arguments: [("/bin/no-such-program", "/"), ("/etc/passwd", "/"), ("/bin/sh", "/no-such-folder")])
    func aProgramOrFolderThatCannotBeUsedThrowsBeforeOnStart(_ program: String, _ workingFolder: String) throws {
      let folder = try TestHome.make()
      defer { _ = try? TestHome.reap(folder) }
      var started = false

      #expect(throws: APIError.self) {
        try DetachedRun.run(
          executable: program, arguments: [], env: [:], folder: workingFolder, log: "\(folder)/log", timeout: 20,
          onStart: { _ in started = true })
      }

      #expect(!started)
    }
  }
#endif
