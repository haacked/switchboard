import Foundation
import SwitchboardCore

/// TCP ports on 127.0.0.1.
enum LocalPort {
  /// Whether a connection to the port succeeds within 0.2 s.
  static func accepts(_ port: Int) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    var addr = loopback(port)
    let rc = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    if rc == 0 { return true }
    guard errno == EINPROGRESS else { return false }
    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    guard poll(&pfd, 1, 200) == 1 else { return false }
    var error: Int32 = 0
    var length = socklen_t(MemoryLayout<Int32>.size)
    getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length)
    return error == 0
  }

  /// Whether a server could listen on the port now. It sets SO_REUSEADDR, as
  /// servers do, so a port that only closed connections hold counts as free.
  static func canBind(_ port: Int) -> Bool { withBoundSocket(port, reuseAddress: true) { _ in true } ?? false }

  /// `listen` throws it when another socket holds the port.
  struct InUse: Error, CustomStringConvertible {
    let port: Int
    var description: String { "127.0.0.1:\(port) is in use" }
  }

  /// Binds a new socket to 127.0.0.1 at the port with SO_REUSEADDR and listens on it. The caller closes the socket.
  static func listen(_ port: Int) throws -> Int32 {
    let fd = try boundSocket(port, reuseAddress: true)
    guard Foundation.listen(fd, 4) == 0 else {
      let reason = String(cString: strerror(errno))
      close(fd)
      throw APIError("can't listen on 127.0.0.1:\(port): \(reason)")
    }
    return fd
  }

  /// A port that the OS picks among those that no socket holds now.
  static func free() -> Int? { withBoundSocket(0, reuseAddress: false, port(of:)) }

  /// The port that the socket is bound to.
  static func port(of fd: Int32) -> Int? {
    var addr = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let named = withUnsafeMutablePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) == 0 }
    }
    return named ? Int(UInt16(bigEndian: addr.sin_port)) : nil
  }

  /// Binds a new socket to 127.0.0.1 at the port and passes it to `body`, or
  /// returns nil when the bind fails. It closes the socket afterward.
  private static func withBoundSocket<T>(_ port: Int, reuseAddress: Bool, _ body: (Int32) -> T?) -> T? {
    guard let fd = try? boundSocket(port, reuseAddress: reuseAddress) else { return nil }
    defer { close(fd) }
    return body(fd)
  }

  /// A new socket bound to 127.0.0.1 at the port. The caller closes it.
  private static func boundSocket(_ port: Int, reuseAddress: Bool) throws -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw APIError("can't open a socket: \(String(cString: strerror(errno)))") }
    if reuseAddress {
      var on: Int32 = 1
      setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
    }
    var addr = loopback(port)
    let bound = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
      }
    }
    guard bound else {
      let code = errno
      close(fd)
      if code == EADDRINUSE { throw InUse(port: port) }
      throw APIError("can't bind 127.0.0.1:\(port): \(String(cString: strerror(code)))")
    }
    return fd
  }

  private static func loopback(_ port: Int) -> sockaddr_in {
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(UInt16(exactly: port) ?? 0).bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    return addr
  }
}
