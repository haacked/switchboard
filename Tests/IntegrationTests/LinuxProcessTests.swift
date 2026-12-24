#if os(Linux)
  import Foundation
  import SwitchboardCore
  import TestHomes
  import Testing

  @testable import SwitchboardService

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
