#if os(Linux)
  import Foundation
  import SwitchboardCore
  import TestHomes
  import Testing

  @testable import SwitchboardService

  /// The Linux code behind sbd's caller check and `DetachedRun`. The unit tests of both run only on macOS.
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
      let fd = accept(listener, nil, nil)
      try #require(fd >= 0)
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
