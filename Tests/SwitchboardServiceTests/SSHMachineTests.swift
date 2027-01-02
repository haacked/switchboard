import Foundation
import SwitchboardCore
import Testing
import os

@testable import SwitchboardService

private func write(_ text: String, to path: String) throws {
  try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// A host whose /bin/sh is `program`, which runs the file scripts. Any other command runs as it is.
final class ScriptShell: HostShell {
  private let base: any HostShell
  private let program: String

  init(_ base: any HostShell, program: String) {
    self.base = base
    self.program = program
  }

  var pid: Int32 { base.pid }
  var isRunning: Bool { base.isRunning }
  var isOpen: Bool { base.isOpen }
  var ready: RemoteShellProtocol.Ready? { base.ready }

  func run(
    _ argv: [String], env: [String: String]?, input: Data?, timeout: Double?, deadline: Double?, sendBy: Date?
  ) throws -> RemoteResult {
    let argv = argv.first == "/bin/sh" ? [program] + argv.dropFirst() : argv
    return try base.run(argv, env: env, input: input, timeout: timeout, deadline: deadline, sendBy: sendBy)
  }

  func close() { base.close() }
}

/// The commands of a request with a `HostReadLimit.request`.
@Suite struct LimitedCommandTests {
  /// The answer of a command comes at most `SSHMachine`'s slack after the end of its timeout.
  @Test(arguments: [0.5, 5, 30, 600, nil] as [Double?], [0.1, 3, 5, 12, 20] as [Double])
  func aCommandEndsAtMostFiveSecondsAfterTheLimit(timeout: Double?, left: Double) {
    let bound = SSHMachine.bounded(timeout, by: HostReadLimit(seconds: left))

    #expect(bound.wait <= left)
    #expect(bound.wait + bound.timeout <= left + 5.001)
    #expect(bound.wait > left - 0.1 || bound.wait > 4.9, "a command may wait \(bound.wait) s")
    #expect(bound.timeout >= min(timeout ?? .infinity, max(left, 5)) - 0.1)
    #expect(bound.timeout <= timeout ?? .infinity)
  }

  /// The MCP `send` tool waits 30 s.
  @Test func theLastAnswerOfARequestComesBeforeItsClientGivesUp() {
    #expect(Config().hostReadSeconds + RemoteSite.commandSeconds + RemoteSite.deadlineSlack < 30)
  }

  @Test(.timeLimit(.minutes(1)))
  func aCommandAfterTheLimitIsNotSent() throws {
    let t = try TestShell.start("/bin/sh")
    defer { t.shell.close() }
    let check = AnswerCheck()
    let machine = SSHMachine(shell: { t.shell }, check: check)

    let error = HostReadLimit.$request.withValue(HostReadLimit(seconds: -1)) {
      #expect(throws: HostCommandNotSent.self) { try machine.run("/bin/echo", ["late"]) }
    }

    #expect(error.map { "\($0)" }?.contains("sbd sent the host nothing more") == true)
    #expect(check.failure != nil, "a read that was not sent is no answer")
    #expect(try machine.run("/bin/echo", ["ok"]).stdout == "ok\n")
    #expect(t.events.closes.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  func aCommandOnAClosedShellIsNotSent() throws {
    let t = try TestShell.start("/bin/sh")
    t.shell.close()
    let check = AnswerCheck()
    let machine = SSHMachine(shell: { t.shell }, check: check)

    #expect(throws: HostCommandNotSent.self) { try machine.run("/bin/echo", ["late"]) }

    #expect(check.failure is HostCommandNotSent)
  }

  /// Another command holds the shell past the limit.
  @Test(.timeLimit(.minutes(1)))
  func aCommandWaitsForTheShellOnlyUntilTheLimit() throws {
    try withRemoteShellTempFolder { folder in
      let t = try TestShell.start("/bin/sh")
      defer { t.shell.close() }
      let machine = SSHMachine(shell: { t.shell })
      let (busy, done) = ("\(folder)/busy", DispatchSemaphore(value: 0))
      Thread.detachNewThread {
        _ = try? machine.run("/bin/sh", ["-c", ": >'\(busy)'; sleep 3"], env: nil, input: nil, timeout: 30)
        done.signal()
      }
      #expect(waitUntil(seconds: 10) { FileManager.default.fileExists(atPath: busy) })

      let started = Date()
      HostReadLimit.$request.withValue(HostReadLimit(seconds: 1)) {
        #expect(throws: HostCommandNotSent.self) {
          try machine.run("/usr/bin/touch", ["\(folder)/late"], env: nil, input: nil, timeout: 5)
        }
      }

      #expect(Date().timeIntervalSince(started) < 2.5)
      done.wait()
      #expect(try machine.run("/bin/echo", ["ok"]).stdout == "ok\n")
      #expect(!FileManager.default.fileExists(atPath: "\(folder)/late"))
    }
  }

  /// The limit shortens the timeout below the one that gives a command its own session.
  @Test func aLongCommandKeepsItsChannel() {
    let used = OSAllocatedUnfairLock<[HostChannelUse]>(initialState: [])
    let machine = SSHMachine(
      shell: { throw APIError("the shared shell") },
      channel: { use, _, _ in
        used.withLock { $0.append(use) }
        throw APIError("no session")
      })

    HostReadLimit.$request.withValue(HostReadLimit(seconds: 20)) {
      _ = #expect(throws: APIError.self) {
        try machine.run("/bin/sh", ["-c", "install"], env: nil, input: nil, timeout: 600)
      }
    }

    #expect(used.withLock { $0 } == [.long])
  }
}

@Suite struct SSHMachineTests {
  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms)
  func runReturnsStatusStdoutAndStderr(program: String) throws {
    let t = try TestShell.start(program)
    defer { t.shell.close() }
    let machine = SSHMachine(shell: { t.shell })

    let r = try machine.run("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"])

    #expect(r.status == 3)
    #expect(r.stdout == "out\n")
    #expect(r.stderr == "err\n")
  }

  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms)
  func runPassesEnvInputAndTimeout(program: String) throws {
    let t = try TestShell.start(program, environment: ["PATH": "/usr/bin:/bin"])
    defer { t.shell.close() }
    let machine = SSHMachine(shell: { t.shell })

    let env = try machine.run("/usr/bin/env", [], env: ["SB_MACHINE_TEST": "bar"], input: nil, timeout: nil)
    let cat = try machine.run("/bin/cat", [], env: nil, input: Data("line one\nline two\n".utf8), timeout: nil)
    let slow = try machine.run("/bin/sleep", ["30"], env: nil, input: nil, timeout: 0.5)

    let lines = env.stdout.split(separator: "\n").map(String.init)
    #expect(lines.contains("SB_MACHINE_TEST=bar"))
    #expect(!lines.contains { $0.hasPrefix("PATH=") })
    #expect(cat.stdout == "line one\nline two\n")
    #expect(slow.status == 143)
  }

  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms)
  func runRefusesAnEmptyExecutableAndANul(program: String) throws {
    let t = try TestShell.start(program)
    defer { t.shell.close() }
    let machine = SSHMachine(shell: { t.shell })

    #expect(throws: (any Error).self) { try machine.run("", ["x"]) }
    #expect(throws: (any Error).self) { try machine.run("/bin/echo", ["a\0b"]) }
    #expect(throws: (any Error).self) {
      try machine.run("/bin/echo", [], env: ["A B": "v"], input: nil, timeout: nil)
    }
    #expect(throws: (any Error).self) { try machine.run("/bin/echo", [], env: nil, input: nil, timeout: 0) }
    #expect(try machine.run("/bin/echo", ["ok"]).stdout == "ok\n", "a refused command leaves the shell open")
    #expect(t.events.closes.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms)
  func readReturnsTheBytesFromOffsetUpToCount(program: String) throws {
    try withRemoteShellTempFolder { folder in
      let path = folder + "/digits.txt"
      try write("0123456789", to: path)
      let t = try TestShell.start(program)
      defer { t.shell.close() }
      let machine = SSHMachine(shell: { ScriptShell(t.shell, program: program) })
      let cases: [(UInt64, Int?, String)] = [
        (0, nil, "0123456789"), (4, nil, "456789"), (2, 3, "234"), (0, 0, ""), (8, 100, "89"), (10, nil, ""),
        (10, 5, ""), (500, nil, ""), (500, 5, ""), (9, 1, "9"), (0, 10, "0123456789"),
      ]

      #expect(machine.read(path, from: 0, count: -1) == nil)
      #expect(machine.read(path, from: 0, count: Int.min) == nil)
      for (offset, count, expected) in cases {
        let data = machine.read(path, from: offset, count: count)

        #expect(data == Data(expected.utf8), "offset \(offset), count \(String(describing: count))")
      }
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms)
  func readClampsAnOffsetAboveInt64Max(program: String) throws {
    try withRemoteShellTempFolder { folder in
      let path = folder + "/digits.txt"
      try write("0123456789", to: path)
      let t = try TestShell.start(program)
      defer { t.shell.close() }
      let machine = SSHMachine(shell: { ScriptShell(t.shell, program: program) })

      #expect(machine.read(path, from: UInt64.max, count: nil) == Data())
      #expect(machine.read(path, from: UInt64(Int64.max), count: 4) == Data())
      #expect(machine.text(path) == "0123456789", "the shell still answers")
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms)
  func readReturnsBinaryBytesUnchanged(program: String) throws {
    try withRemoteShellTempFolder { folder in
      let path = folder + "/binary"
      let bytes = Data((0...255).map { UInt8($0) })
      try bytes.write(to: URL(fileURLWithPath: path))
      let t = try TestShell.start(program)
      defer { t.shell.close() }
      let machine = SSHMachine(shell: { ScriptShell(t.shell, program: program) })

      #expect(machine.read(path, from: 0, count: nil) == bytes)
      #expect(machine.read(path, from: 250, count: 3) == Data([250, 251, 252]))
      #expect(machine.size(path) == 256)
    }
  }

  /// A shell whose `tool` runs the script instead. The shell's own `head -c <count> <file>` still works.
  private func withTool(
    _ tool: String, _ script: String, program: String, _ body: (ScriptShell, String) throws -> Void
  ) throws {
    try withRemoteShellTempFolder { folder in
      let bin = folder + "/bin"
      try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
      try SiteBench.write(
        "#!/bin/sh\n[ $# -le 2 ] || exec /usr/bin/\(tool) \"$@\"\n\(script)\n", to: "\(bin)/\(tool)")
      let t = try TestShell.start(program, environment: ["PATH": "\(bin):/usr/bin:/bin"])
      defer { t.shell.close() }
      try body(ScriptShell(t.shell, program: program), folder + "/file")
      #expect(t.events.closes.isEmpty)
    }
  }

  @Test(
    .timeLimit(.minutes(1)), arguments: remoteShellPrograms,
    [
      ["tail", "exit 1"], ["tail", "printf 012; exit 1"], ["tail", "printf 012; kill -KILL $$"],
      ["tail", "printf 012; exit 3"], ["head", "exit 1"], ["head", "printf 012; exit 1"], ["head", "exit 3"],
    ])
  func aReadWhoseToolFailsIsNoAnswer(program: String, tool: [String]) throws {
    try withTool(tool[0], tool[1], program: program) { shell, path in
      try write("0123456789", to: path)
      let check = AnswerCheck()

      let script = RemoteShellProtocol.read(path, from: 0, count: 10)
      #expect(try shell.run(script, env: nil, input: nil, timeout: nil, deadline: 60).status == 1)
      #expect(SSHMachine(shell: { shell }, check: check).read(path, from: 0, count: 10) == nil)

      #expect(check.failure != nil)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms)
  func aWholeFileReadWhoseTailFailsIsNoAnswer(program: String) throws {
    try withTool("tail", "printf 012; exit 1", program: program) { shell, path in
      try write("0123456789", to: path)
      let check = AnswerCheck()

      #expect(SSHMachine(shell: { shell }, check: check).read(path, from: 0, count: nil) == nil)

      #expect(check.failure != nil)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms)
  func aTimeoutEndsTheTailOfAWholeFileRead(program: String) throws {
    try withTool("tail", "echo $$ >\"$0.pid\"; exec /bin/sleep 50", program: program) { shell, path in
      try write("0123456789", to: path)

      let script = RemoteShellProtocol.read(path, from: 0, count: nil)
      let status = try shell.run(script, env: nil, input: nil, timeout: 5, deadline: 30).status

      #expect(status == 143)
      let saved = try String(
        contentsOfFile: "\((path as NSString).deletingLastPathComponent)/bin/tail.pid", encoding: .utf8)
      let pid = try #require(pid_t(saved.trimmingCharacters(in: .whitespacesAndNewlines)))
      #expect(waitUntil(seconds: 5) { kill(pid, 0) != 0 })
    }
  }

  /// `head` closes the pipe while `tail` still writes. SIGPIPE then ends `tail`, or `tail` fails with status 1 on a host
  /// whose shell ignores SIGPIPE.
  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms, ["", "trap '' PIPE; "])
  func aShortReadOfALongFileIsAnAnswer(program: String, trap: String) throws {
    try withTool("tail", "\(trap)exec /usr/bin/tail \"$@\"", program: program) { shell, path in
      let bytes = mixedBytes(4_000_000)
      try bytes.write(to: URL(fileURLWithPath: path))
      let check = AnswerCheck()

      #expect(SSHMachine(shell: { shell }, check: check).read(path, from: 5, count: 1000) == bytes[5..<1005])

      #expect(check.failure == nil, "\(String(describing: check.failure))")
    }
  }

  /// A host whose `tool` runs the script, and whose folder holds `spool` in `spool.jsonl`, or no such file for nil.
  private func withSpool(
    _ spool: Data?, _ tool: String, _ script: String, program: String, _ body: (SSHMachine, BoxFacts) throws -> Void
  ) throws {
    try withTool(tool, script, program: program) { shell, path in
      let facts = stubBoxFacts(home: (path as NSString).deletingLastPathComponent)
      try FileManager.default.createDirectory(atPath: facts.folder, withIntermediateDirectories: true)
      try spool?.write(to: URL(fileURLWithPath: "\(facts.folder)/spool.jsonl"))
      try body(SSHMachine(shell: { shell }), facts)
    }
  }

  /// The shell's handshake needs a `base64 -d` that works.
  @Test(
    .timeLimit(.minutes(1)), arguments: remoteShellPrograms,
    [
      ["head", "exit 1"], ["head", "/usr/bin/head -n 1; exit 1"], ["head", "/usr/bin/head -c 12; kill -KILL $$"],
      ["base64", "[ $# -eq 0 ] || exec /usr/bin/base64 \"$@\"; exit 1"],
    ])
  func aSpoolReadWhoseToolFailsThrows(program: String, tool: [String]) throws {
    let lines = (1...2).map { n in
      #"{"v":1,"id":"0170000000000000000\#(n)-4242-abcd","session":"s1","payload":{"hook_event_name":"Stop"}}"# + "\n"
    }
    let spool = Data(lines.joined().utf8)
    try #require(Spool.parse(spool).lines.count == 2)
    try withSpool(spool, tool[0], tool[1], program: program) { machine, facts in
      let error = #expect(throws: APIError.self) { try Service.readSpool(machine, facts: facts, host: "mini") }

      if let error { #expect("\(error)".contains("can't read \(facts.folder)/spool.jsonl on mini"), "\(error)") }
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms, [mixedBytes(200_000), Data(), nil])
  func aSpoolReadGivesTheBytesOfTheFile(program: String, spool: Data?) throws {
    try withSpool(spool, "head", "exec /usr/bin/head \"$@\"", program: program) { machine, facts in
      let read = try Service.readSpool(machine, facts: facts, host: "mini")

      let same = read == spool ?? Data()
      #expect(same, "the read holds \(read.count) bytes, and the file \(spool?.count ?? 0)")
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms, [0, 5])
  func aReadOfAMissingFileIsAnAnswer(program: String, count: Int) throws {
    try withRemoteShellTempFolder { folder in
      let t = try TestShell.start(program)
      defer { t.shell.close() }
      let check = AnswerCheck()

      let shell = ScriptShell(t.shell, program: program)
      #expect(SSHMachine(shell: { shell }, check: check).read(folder + "/none", from: 0, count: count) == nil)

      #expect(check.failure == nil)
    }
  }

  /// `read` and `size` must refuse a FIFO before they open it. Opening one blocks the host's shell.
  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms)
  func readAndSizeRefuseAFIFOWithoutBlocking(program: String) throws {
    try withRemoteShellTempFolder { folder in
      let fifo = folder + "/fifo"
      #expect(mkfifo(fifo, 0o600) == 0)
      let t = try TestShell.start(program)
      defer { t.shell.close() }
      let machine = SSHMachine(shell: { ScriptShell(t.shell, program: program) })
      let started = Date()

      #expect(machine.read(fifo, from: 0, count: nil) == nil)
      #expect(machine.read(fifo, from: 0, count: 4) == nil)
      #expect(machine.size(fifo) == nil)

      #expect(Date().timeIntervalSince(started) < 10)
      #expect(machine.exists(fifo))
      #expect(t.events.closes.isEmpty)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms)
  func readAndSizeReturnNilForAFolder(program: String) throws {
    try withRemoteShellTempFolder { folder in
      try FileManager.default.createSymbolicLink(atPath: folder + "/link", withDestinationPath: folder)
      let t = try TestShell.start(program)
      defer { t.shell.close() }
      let machine = SSHMachine(shell: { t.shell })

      #expect(machine.read(folder, from: 0, count: nil) == nil)
      #expect(machine.read(folder + "/link", from: 0, count: 0) == nil)
      #expect(machine.size(folder) == nil)
      #expect(machine.size(folder + "/link") == nil)
    }
  }

  /// The shell's working folder is the temporary folder, so each path is a bare name that starts with `-`.
  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms)
  func aRelativePathWithALeadingDashIsAPathAndNotAnOption(program: String) throws {
    try withRemoteShellTempFolder { folder in
      for name in ["-dash", "-n", "--", "-e", "-rf"] { try write("0123456789", to: folder + "/" + name) }
      try FileManager.default.createDirectory(atPath: folder + "/-folder", withIntermediateDirectories: false)
      try write("x", to: folder + "/-folder/-child")
      let t = try TestShell.start("/bin/sh", ["-c", "cd \"$1\" && exec \"$0\"", program, folder])
      defer { t.shell.close() }
      let machine = SSHMachine(shell: { t.shell })

      for name in ["-dash", "-n", "--", "-e", "-rf"] {
        #expect(machine.read(name, from: 2, count: 3) == Data("234".utf8), "\(name)")
        #expect(machine.size(name) == 10, "\(name)")
        #expect(machine.exists(name), "\(name)")
        #expect(!machine.isFolder(name), "\(name)")
        #expect(machine.modified(name) != nil, "\(name)")
      }
      #expect(machine.isFolder("-folder"))
      #expect(machine.list("-folder") == ["-child"])
      #expect(machine.find("-child", inFoldersOf: ".") == "./-folder/-child")
      #expect(machine.find("sh", inFoldersOf: "") == nil, "an empty path is not the root folder")
      try machine.createFolder("-p")
      try machine.createFolder("-new/-sub")
      #expect(isDirectory(folder + "/-p"))
      #expect(isDirectory(folder + "/-new/-sub"))
      #expect(FileManager.default.fileExists(atPath: folder + "/-rf"), "no name ran as an option")
    }
  }

  /// With CDPATH, `cd` to a relative path prints the folder that it chose.
  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms)
  func aSearchBelowARelativePathPrintsOnlyThePathWhenTheHostSetsCDPATH(program: String) throws {
    try withRemoteShellTempFolder { folder in
      try FileManager.default.createDirectory(atPath: folder + "/parent/child", withIntermediateDirectories: true)
      try write("x", to: folder + "/parent/child/x")
      let t = try TestShell.start(
        "/bin/sh", ["-c", "cd \"$1\" && exec \"$0\"", program, folder],
        environment: ["PATH": "/usr/bin:/bin", "CDPATH": "."])
      defer { t.shell.close() }
      let machine = SSHMachine(shell: { ScriptShell(t.shell, program: program) })

      #expect(machine.find("x", inFoldersOf: "parent") == "parent/child/x")
    }
  }

  /// A Linux host can hold a folder whose name is not UTF-8. The host's `/bin/sh` prints `printed` for each script.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      (#"/p/a\377/n"#, nil), (#"/p/b/n"#, "/p/b/n"), (#"/p/b\303\251/n"#, "/p/bé/n"),
    ] as [(String, String?)])
  func aSearchReturnsNoPathThatIsNotUTF8(printed: String, found: String?) throws {
    try withRemoteShellTempFolder { folder in
      try SiteBench.write("#!/bin/sh\nprintf '\(printed)'\n", to: folder + "/sh")
      let t = try TestShell.start("/bin/sh")
      defer { t.shell.close() }
      let check = AnswerCheck()
      let machine = SSHMachine(shell: { ScriptShell(t.shell, program: folder + "/sh") }, check: check)

      #expect(machine.find("n", inFoldersOf: "/p") == found)
      #expect(check.failure == nil, "the host answered")
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms)
  func aPathIsNeverReadAsShellText(program: String) throws {
    try withRemoteShellTempFolder { folder in
      let marker = folder + "/injected"
      let hostile = [
        "$(touch \(marker))", "`touch \(marker)`", "'; touch \(marker); '", "\"; touch \(marker); \"",
        "a\ntouch \(marker)\n", "; touch \(marker)", "| touch \(marker)", "$HOME",
        "'\u{301}; touch \(marker); '\u{301}",
      ]
      try FileManager.default.createDirectory(atPath: folder + "/child", withIntermediateDirectories: false)
      try write("x", to: folder + "/child/x")
      let t = try TestShell.start(program)
      defer { t.shell.close() }
      let machine = SSHMachine(shell: { t.shell })

      for name in hostile {
        let path = folder + "/" + name
        _ = machine.read(path, from: 0, count: nil)
        _ = machine.size(path)
        _ = machine.exists(path)
        _ = machine.isFolder(path)
        _ = machine.modified(path)
        _ = machine.list(path)
        _ = machine.find("x", inFoldersOf: path)
        _ = machine.find(name, inFoldersOf: folder)
      }

      #expect(!FileManager.default.fileExists(atPath: marker))
      #expect(try machine.run("/bin/echo", ["ok"]).stdout == "ok\n")
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms)
  func createFolderThrowsTheHostsStderrText(program: String) throws {
    try withRemoteShellTempFolder { folder in
      try write("x", to: folder + "/file")
      let t = try TestShell.start(program)
      defer { t.shell.close() }
      let machine = SSHMachine(shell: { t.shell })

      do {
        try machine.createFolder(folder + "/file/sub")
        Issue.record("createFolder under a file did not throw")
      } catch {
        #expect("\(error)".contains("mkdir"))
        #expect("\(error)".contains("Not a directory"))
      }
    }
  }

  // A link that is down.

  @Test(.timeLimit(.minutes(1))) func aHostThatIsNotConnectedThrowsOrReturnsNothing() {
    let machine = SSHMachine(shell: { throw APIError("devbox is not connected") })

    #expect(throws: (any Error).self) { try machine.run("/bin/echo", ["hi"]) }
    #expect(throws: (any Error).self) { try machine.createFolder("/tmp/sb-never-created-\(UUID().uuidString)") }
    #expect(machine.read("/etc/hosts", from: 0, count: nil) == nil)
    #expect(machine.text("/etc/hosts") == nil)
    #expect(machine.size("/etc/hosts") == nil)
    #expect(!machine.exists("/etc/hosts"))
    #expect(!machine.isFolder("/etc"))
    #expect(machine.modified("/etc/hosts") == nil)
    #expect(machine.list("/etc") == [])
    #expect(machine.find("hosts", inFoldersOf: "/") == nil)
  }

  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms)
  func aClosedShellThrowsOrReturnsNothingAndNeverReadsThisMac(program: String) throws {
    let t = try TestShell.start(program)
    let machine = SSHMachine(shell: { t.shell })
    #expect(machine.exists("/etc/hosts"))

    t.shell.close()

    #expect(throws: (any Error).self) { try machine.run("/bin/echo", ["hi"]) }
    #expect(throws: (any Error).self) { try machine.createFolder("/tmp/sb-never-created-\(UUID().uuidString)") }
    #expect(machine.read("/etc/hosts", from: 0, count: nil) == nil)
    #expect(machine.size("/etc/hosts") == nil)
    #expect(!machine.exists("/etc/hosts"))
    #expect(!machine.isFolder("/etc"))
    #expect(machine.modified("/etc/hosts") == nil)
    #expect(machine.list("/etc") == [])
    #expect(machine.find("hosts", inFoldersOf: "/") == nil)
  }

  @Test(.timeLimit(.minutes(1))) func aSignalToAHostThatIsNotConnectedSendsNothing() throws {
    try withSleepingChild { child in
      let machine = SSHMachine(shell: { throw APIError("devbox is not connected") })

      machine.signal(Int(child.processIdentifier), SIGTERM)
      Thread.sleep(forTimeInterval: 0.2)

      #expect(child.isRunning)
    }
  }

  @Test(.timeLimit(.minutes(1))) func theMachineAsksForTheShellOnEveryCall() throws {
    let first = try TestShell.start("/bin/sh")
    let second = try TestShell.start("/bin/sh")
    defer { second.shell.close() }
    let current = OSAllocatedUnfairLock(initialState: first.shell)
    let machine = SSHMachine(shell: { current.withLock { $0 } })
    #expect(try machine.run("/bin/echo", ["one"]).stdout == "one\n")

    first.shell.close()
    let next = second.shell
    current.withLock { $0 = next }

    #expect(try machine.run("/bin/echo", ["two"]).stdout == "two\n")
  }
}

@Suite struct SSHMachineSignalTests {
  @Test(.timeLimit(.minutes(1)), arguments: remoteShellPrograms, [SIGTERM, SIGKILL, SIGUSR1, SIGHUP, SIGINT])
  func signalEndsASleepingChildWithThatSignal(program: String, signal: Int32) throws {
    try withSleepingChild { child in
      let t = try TestShell.start(program)
      defer { t.shell.close() }
      let machine = SSHMachine(shell: { t.shell })

      machine.signal(Int(child.processIdentifier), signal)
      child.waitUntilExit()

      #expect(child.terminationReason == .uncaughtSignal)
      #expect(child.terminationStatus == signal)
    }
  }

  /// A fake host that writes each request to the file in `$1` and answers status 0 without running
  /// anything. A test of a guard reads the file, so a guard that fails sends no real signal. `kill`
  /// reads pid 0 and -1 as this process group and every process.
  private func withRecordingHost(_ body: (SSHMachine, () -> String) throws -> Void) throws {
    try withRemoteShellTempFolder { folder in
      let log = folder + "/requests"
      let then = """
        while IFS= read -r l; do
          printf '%s\\n' "$l" >>"$1"
          case $l in *sb_run*) n=${l#*sb_run }; n=${n%% *}; printf 'SB1 %s 0 0 0\\n' "$n";; esac
        done
        """
      let t = try FakeShell.open(then: then, arguments: [log])
      defer { t.shell.close() }
      try #require(t.events.readies == 1)
      try body(SSHMachine(shell: { t.shell })) {
        Thread.sleep(forTimeInterval: 0.2)
        return (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
      }
    }
  }

  @Test(.timeLimit(.minutes(1))) func theRecordingHostSeesAValidSignal() throws {
    try withRecordingHost { machine, requests in
      machine.signal(4242, SIGTERM)

      let line = try #require(requests().components(separatedBy: "\n").first { $0.contains("sb_run") })
      #expect(line.contains(#"'kill -s "$1" "$2"'"#))
      #expect(line.hasSuffix("'TERM' '4242'"))
    }
  }

  /// SIGUSR2 is 31 on macOS. The plan's name table holds it, so it is sent as `USR2`.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      (SIGHUP, "HUP"), (SIGINT, "INT"), (SIGQUIT, "QUIT"), (SIGKILL, "KILL"), (SIGTERM, "TERM"), (SIGSTOP, "STOP"),
      (SIGCONT, "CONT"), (SIGUSR1, "USR1"), (31, "USR2"),
    ])
  func aSignalIsSentByNameAndNeverByNumber(signal: Int32, name: String) throws {
    try withRecordingHost { machine, requests in
      machine.signal(4242, signal)

      let line = try #require(requests().components(separatedBy: "\n").first { $0.contains("sb_run") })
      #expect(line.hasSuffix("'\(name)' '4242'"))
      #expect(!line.contains("'\(signal)'"))
    }
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [0, -1, -4242, Int(Int32.min), Int(Int32.max) + 1, Int(UInt32.max) + 1 + 4242, Int.max, Int.min])
  func aPidThatIsNotOneProcessSendsNothing(pid: Int) throws {
    try withRecordingHost { machine, requests in
      machine.signal(pid, SIGTERM)

      #expect(!requests().contains("sb_run"))
    }
  }

  /// 28 is SIGWINCH on macOS, a real signal that the table does not name.
  @Test(.timeLimit(.minutes(1)), arguments: [Int32(0), -1, 28, 32, 64, 100, Int32.max, Int32.min])
  func aSignalWithNoNameInTheTableSendsNothing(signal: Int32) throws {
    try withRecordingHost { machine, requests in
      machine.signal(4242, signal)

      #expect(!requests().contains("sb_run"))
    }
  }

  @Test(.timeLimit(.minutes(1))) func aSignalWithNoNameLeavesASleepingChildRunning() throws {
    try withSleepingChild { child in
      let t = try TestShell.start("/bin/sh")
      defer { t.shell.close() }
      let machine = SSHMachine(shell: { t.shell })

      machine.signal(Int(child.processIdentifier), 28)
      machine.signal(Int(child.processIdentifier), 0)
      Thread.sleep(forTimeInterval: 0.3)

      #expect(child.isRunning)
    }
  }
}
