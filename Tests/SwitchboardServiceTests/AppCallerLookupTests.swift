import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// The executable of the live process, as the kernel names it.
private func executablePath(of pid: pid_t) throws -> String {
  try #require(ProcessTable.programPath(of: pid).flatMap(realPath), "no program path for \(pid)")
}

/// A listening socket in a new folder under /tmp, because a Unix socket path can't exceed 103 bytes.
private func withListener(_ body: (_ listener: Int32, _ path: String) throws -> Void) throws {
  let folder = try makeShortTempFolder()
  defer { try? FileManager.default.removeItem(atPath: folder) }
  let path = "\(folder)/sbd.sock"
  let listener = try UnixSocket.listen(path: path)
  defer { close(listener) }
  try body(listener, path)
}

/// Accepts one connection, as `Server` does, or throws when none arrives within the time.
private func acceptOne(_ listener: Int32, within seconds: Int32 = 10) throws -> Int32 {
  var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
  guard poll(&waiting, 1, seconds * 1000) == 1 else { throw APIError("no client connected") }
  let fd = accept(listener, nil, nil)
  guard fd >= 0 else { throw APIError("accept: \(UnixSocket.errnoText())") }
  return fd
}

/// A perl child that connects to the socket and then runs `after`. `$^F` keeps the socket open across an exec.
private func connectingChild(_ path: String, then after: String) throws -> Process {
  let child = Process()
  child.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
  child.arguments = [
    "-MIO::Socket::UNIX", "-e",
    "$^F = 255; my $s = IO::Socket::UNIX->new(Peer => $ARGV[0]) or die \"connect: $!\"; \(after)", path,
  ]
  child.standardInput = FileHandle.nullDevice
  child.standardOutput = FileHandle.nullDevice
  try child.run()
  return child
}

/// Execs /bin/sleep once the server writes to the connection. The kernel builds the peer token when the server asks for
/// it, so a child that execs sooner gives the server a token that names /bin/sleep.
private let execsSleep = "sysread $s, my $go, 1; exec '/bin/sleep', '30'"

private func stop(_ child: Process) {
  if child.isRunning { kill(child.processIdentifier, SIGKILL) }
  child.waitUntilExit()
}

/// The token of the program that `child` runs now, and the server's end of its connection.
private func connected(_ listener: Int32) throws -> (fd: Int32, token: audit_token_t) {
  let fd = try acceptOne(listener)
  guard let token = UnixSocket.peerToken(fd) else {
    close(fd)
    throw APIError("no peer token")
  }
  return (fd, token)
}

/// The lookup that sbd uses: `SecCodeCopyGuestWithAttributes` with the audit token, then `SecCodeCopyPath`. A fake
/// lookup can't show that a token of a process that exited or exec'd names nothing, so these tests run the real one.
@Suite(.timeLimit(.minutes(1))) struct AppCallerLookupTests {
  @Test func aLiveTokenResolvesToItsProcesssExecutable() throws {
    let token = try ownAuditToken()

    let expected = try executablePath(of: getpid())

    let path = SecAppCodeLookup().codePath(of: token)

    #expect(path.flatMap(realPath) == expected)
  }

  @Test func aTokenOfAChildThatExitedResolvesToNothing() throws {
    try withListener { listener, path in
      let child = try connectingChild(path, then: "sleep 30")
      defer { stop(child) }
      let (fd, token) = try connected(listener)
      defer { close(fd) }
      try #require(SecAppCodeLookup().codePath(of: token) != nil, "the live child resolves")

      stop(child)

      #expect(SecAppCodeLookup().codePath(of: token) == nil)
    }
  }

  /// The child keeps its pid and runs /bin/sleep, but a token read before the exec names the perl that connected.
  @Test func aTokenOfAChildThatExecdAfterItConnectedResolvesToNothing() throws {
    try withListener { listener, path in
      let child = try connectingChild(path, then: execsSleep)
      defer { stop(child) }
      let (fd, token) = try connected(listener)
      defer { close(fd) }

      try UnixSocket.write(fd, Data("\n".utf8))
      try waitForArgs(child, prefix: "/bin/sleep")

      #expect(SecAppCodeLookup().codePath(of: token) == nil)
    }
  }

  // MARK: The app path

  /// No environment variable or config key moves the app that sbd trusts: it is the `Switchboard` beside sbd.
  @Test func theDefaultLookupExpectsTheSwitchboardBesideThisProgram() {
    #expect(SecAppCodeLookup().appPath == siblingExecutable("Switchboard"))
  }

  @Test func aServiceExpectsTheSwitchboardBesideSbd() throws {
    try withService { service, _ in
      #expect(service.appCode.appPath == siblingExecutable("Switchboard"))
    }
  }

  // MARK: isApp with the real lookup

  /// With the test runner as the expected app, the test process passes, so the refusals below come from the token
  /// and the path, not from the rest of `isApp`.
  @Test func aLiveClientWhoseCodeIsTheExpectedAppIsTheApp() throws {
    try withService { service, _ in
      service.appCode = SecAppCodeLookup(appPath: try executablePath(of: getpid()))
      let token = try ownAuditToken()

      #expect(service.isApp(origin: .mac, caller: .client(pid: Int(getpid()), auditToken: token)))
    }
  }

  @Test func theTestRunnerIsNotTheSwitchboardBesideIt() throws {
    try withService { service, _ in
      let token = try ownAuditToken()

      #expect(!service.isApp(origin: .mac, caller: .client(pid: Int(getpid()), auditToken: token)))
    }
  }

  /// A connected perl that stays perl passes when perl is the expected app.
  @Test func aChildWhoseCodeIsTheExpectedAppIsTheApp() throws {
    try withListener { listener, path in
      let child = try connectingChild(path, then: "sleep 30")
      defer { stop(child) }
      let (fd, token) = try connected(listener)
      defer { close(fd) }

      try withService { service, _ in
        service.appCode = SecAppCodeLookup(appPath: try executablePath(of: child.processIdentifier))

        #expect(service.isApp(origin: .mac, caller: .client(pid: Int(child.processIdentifier), auditToken: token)))
      }
    }
  }

  /// A client that execs the expected app after the server read its token is refused: its pid now runs that app, but
  /// the token names the program that connected.
  @Test func aChildThatExecsTheExpectedAppAfterItConnectsIsNotTheApp() throws {
    try withListener { listener, path in
      let child = try connectingChild(path, then: execsSleep)
      defer { stop(child) }
      let (fd, token) = try connected(listener)
      defer { close(fd) }
      try UnixSocket.write(fd, Data("\n".utf8))
      try waitForArgs(child, prefix: "/bin/sleep")

      try withService { service, _ in
        service.appCode = SecAppCodeLookup(appPath: try executablePath(of: child.processIdentifier))

        #expect(!service.isApp(origin: .mac, caller: .client(pid: Int(child.processIdentifier), auditToken: token)))
      }
    }
  }
}
