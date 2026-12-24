import Foundation
import Testing

@testable import SwitchboardService

/// Each test binds its first listener at port 0, so no other test's port-0 bind can take the port between the time a
/// test picks it and the time it listens.
@Suite struct LocalPortTests {
  @Test func listenBindsLoopbackOnly() throws {
    let fd = try LocalPort.listen(0)
    defer { close(fd) }

    let addr = try #require(boundAddress(fd))

    #expect(addr.sin_addr.s_addr == inet_addr("127.0.0.1"))
  }

  @Test func portOfASocketIsTheOneThatTheOSChose() throws {
    let fd = try LocalPort.listen(0)
    defer { close(fd) }

    let port = try #require(LocalPort.port(of: fd))

    #expect(port != 0)
    #expect(port == boundPort(fd))
  }

  @Test func portOfNoSocketIsNil() { #expect(LocalPort.port(of: -1) == nil) }

  @Test func listenAcceptsConnections() throws {
    let fd = try LocalPort.listen(0)
    defer { close(fd) }
    let port = try #require(boundPort(fd))

    #expect(LocalPort.accepts(port))
  }

  @Test func listenThrowsWhenPortHeld() throws {
    let holder = try LocalPort.listen(0)
    defer { close(holder) }
    let port = try #require(boundPort(holder))

    #expect {
      let second = try LocalPort.listen(port)
      close(second)
    } throws: { error in
      "\(error)".contains("127.0.0.1:\(port)") && "\(error)".contains("in use")
    }
  }

  /// SO_REUSEADDR lets a new listener take the port while a closed connection on it is in TIME_WAIT. The server side
  /// closes first, so the TIME_WAIT is on the listener's port. That connection holds the port until the rebind. No port-0
  /// bind can take the port in that time.
  @Test func aClosedListenersPortBindsAgainAtOnce() throws {
    let first = try LocalPort.listen(0)
    let port = try #require(boundPort(first))
    let client = try idleConnection(port)
    let clientPort = boundPort(client)
    // accept takes the oldest queued connection. Another process can connect to the port before the client does.
    var server = accept(first, nil, nil)
    while server >= 0 && peerPort(server) != clientPort {
      close(server)
      server = accept(first, nil, nil)
    }
    try #require(server >= 0)
    close(server)
    close(client)
    close(first)

    let second = try LocalPort.listen(port)
    defer { close(second) }

    #expect(boundPort(second) == port)
  }
}
