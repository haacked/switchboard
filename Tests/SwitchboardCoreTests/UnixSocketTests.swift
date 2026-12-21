import Foundation
import Testing

@testable import SwitchboardCore

/// A listening socket in a new folder under /tmp, because a Unix socket path can't exceed 103 bytes.
func withListener(_ body: (_ listener: Int32, _ path: String) throws -> Void) throws {
  var template = Array("/tmp/sbt.XXXXXX".utf8CString)
  guard let dir = mkdtemp(&template) else { throw APIError("mkdtemp failed") }
  let folder = String(cString: dir)
  defer { try? FileManager.default.removeItem(atPath: folder) }
  let path = "\(folder)/sbd.sock"
  let listener = try UnixSocket.listen(path: path)
  defer { close(listener) }
  try body(listener, path)
}

/// Accepts one connection, as `Server` does. It throws when none arrives within the time, so a client that failed
/// to connect fails the test instead of blocking it.
func acceptOne(_ listener: Int32, within seconds: Int32 = 10) throws -> Int32 {
  var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
  guard poll(&waiting, 1, seconds * 1000) == 1 else { throw APIError("no client connected") }
  let fd = accept(listener, nil, nil)
  guard fd >= 0 else { throw APIError("accept: \(UnixSocket.errnoText())") }
  return fd
}

@Suite struct UnixSocketTests {
  /// The app's terminal connection sends a request again only when sbd did not answer it, so `Client.call` tells a
  /// refusal from an answer that never came.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      (nil as String?, "SbdUnanswered"), (#"{"ok":false,"error":"no session x"}"# + "\n", "APIError"),
      ("", "SbdUnreachable"),
    ])
  func aCallTellsARefusalFromNoAnswer(reply: String?, throwsType: String) throws {
    try withListener { listener, path in
      let answered = DispatchSemaphore(value: 0)
      DispatchQueue.global().async {
        defer { answered.signal() }
        guard let reply, let server = try? acceptOne(listener) else { return }
        // A reply that comes before the request makes the client's write fail.
        var reader = UnixSocket.LineReader(fd: server)
        _ = try? reader.next()
        _ = try? UnixSocket.write(server, Data(reply.utf8))
        close(server)
      }
      let client = Client(home: Home(path: (path as NSString).deletingLastPathComponent))

      let thrown = #expect(throws: (any Error).self) { try client.call("ping", timeout: 0.3) }

      #expect(thrown.map { "\(type(of: $0))" } == throwsType)
      answered.wait()
    }
  }

  /// connect returns once the kernel queues the connection, so one thread can connect and then accept.
  @Test(.timeLimit(.minutes(1))) func peerPidOfAConnectionFromThisProcessIsThisProcess() throws {
    try withListener { listener, path in
      let client = try UnixSocket.connect(path: path, timeout: 5)
      defer { close(client) }
      let server = try acceptOne(listener)
      defer { close(server) }

      #expect(UnixSocket.peerPid(server) == Int(getpid()))
    }
  }

  /// The peer is another process, so the pid tells the client's end from the server's. perl keeps the socket in
  /// `$s`, because it closes a socket that no variable holds.
  @Test(.timeLimit(.minutes(1))) func peerPidOfAConnectionFromAChildIsTheChild() throws {
    try withListener { listener, path in
      let child = Process()
      child.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
      child.arguments = [
        "-MIO::Socket::UNIX", "-e", "my $s = IO::Socket::UNIX->new(Peer => $ARGV[0]) or die \"connect: $!\"; sleep 30",
        path,
      ]
      child.standardInput = FileHandle.nullDevice
      child.standardOutput = FileHandle.nullDevice
      try child.run()
      defer {
        kill(child.processIdentifier, SIGKILL)
        child.waitUntilExit()
      }
      let server = try acceptOne(listener)
      defer { close(server) }

      #expect(UnixSocket.peerPid(server) == Int(child.processIdentifier))
    }
  }

  /// The kernel records the same audit token for the connecting process that the process reads for its own task.
  @Test(.timeLimit(.minutes(1))) func peerTokenOfAConnectionFromThisProcessIsThisTasksToken() throws {
    var own = audit_token_t()
    var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
    let rc = withUnsafeMutablePointer(to: &own) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
      }
    }
    try #require(rc == KERN_SUCCESS)
    try withListener { listener, path in
      let client = try UnixSocket.connect(path: path, timeout: 5)
      defer { close(client) }
      let server = try acceptOne(listener)
      defer { close(server) }

      let token = try #require(UnixSocket.peerToken(server))
      #expect(withUnsafeBytes(of: token) { Array($0) } == withUnsafeBytes(of: own) { Array($0) })
    }
  }

  @Test func peerTokenOfAPipeIsNil() throws {
    var fds: [Int32] = [0, 0]
    try #require(pipe(&fds) == 0)
    defer { fds.forEach { close($0) } }

    #expect(UnixSocket.peerToken(fds[0]) == nil)
  }

  @Test func peerTokenOfAClosedDescriptorIsNil() {
    #expect(UnixSocket.peerToken(-1) == nil)
  }

  @Test func peerPidOfAPipeIsNil() throws {
    var fds: [Int32] = [0, 0]
    try #require(pipe(&fds) == 0)
    defer { fds.forEach { close($0) } }

    #expect(UnixSocket.peerPid(fds[0]) == nil)
  }

  @Test func peerPidOfAClosedDescriptorIsNil() {
    #expect(UnixSocket.peerPid(-1) == nil)
  }
}

/// A `LineReader` with a deadline over a pipe whose write end stays open, as when a child of a program holds it.
@Suite struct LineReaderDeadlineTests {
  @Test(.timeLimit(.minutes(1))) func aLineThatArrivesBeforeTheDeadlineIsRead() throws {
    let pipe = Pipe()
    try pipe.fileHandleForWriting.write(contentsOf: Data("one\n".utf8))
    var reader = UnixSocket.LineReader(fd: pipe.fileHandleForReading.fileDescriptor, deadline: .now() + 5)

    #expect(try reader.next() == Data("one".utf8))
    withExtendedLifetime(pipe) {}
  }

  @Test(.timeLimit(.minutes(1))) func aSilentPipeTimesOutAtTheDeadline() throws {
    let pipe = Pipe()
    var reader = UnixSocket.LineReader(fd: pipe.fileHandleForReading.fileDescriptor, deadline: .now() + 0.3)
    let started = Date()

    #expect(throws: UnixSocket.LineReader.TimedOut.self) { try reader.next() }
    #expect(Date().timeIntervalSince(started) < 3)
    withExtendedLifetime(pipe) {}
  }

  /// Bytes wait in the pipe, but the deadline has passed, so the reader does not read them.
  @Test(.timeLimit(.minutes(1))) func aPassedDeadlineTimesOutEvenWithBytesWaiting() throws {
    let pipe = Pipe()
    try pipe.fileHandleForWriting.write(contentsOf: Data("one\n".utf8))
    var reader = UnixSocket.LineReader(fd: pipe.fileHandleForReading.fileDescriptor, deadline: .now())

    #expect(throws: UnixSocket.LineReader.TimedOut.self) { try reader.next() }
    withExtendedLifetime(pipe) {}
  }
}
