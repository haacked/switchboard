import Foundation

#if os(Linux)
  import CLinux
#endif

/// Blocking Unix domain socket calls for sbd's line protocol.
public enum UnixSocket {
  public static func connect(path: String, timeout: TimeInterval) throws -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw APIError("socket: \(errnoText())") }
    // macOS refuses SO_NOSIGPIPE once the peer has closed, and a server can close as soon as it accepts.
    configure(fd, timeout: timeout)
    do {
      let rc = try withAddress(path) { Foundation.connect(fd, $0, $1) }
      guard rc == 0 else { throw APIError("can't reach sbd at \(path): \(errnoText())") }
      return fd
    } catch {
      close(fd)
      throw error
    }
  }

  /// Binds and listens on `path`, replacing a stale socket file.
  public static func listen(path: String) throws -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw APIError("socket: \(errnoText())") }
    unlink(path)
    do {
      guard try withAddress(path, { bind(fd, $0, $1) }) == 0 else {
        throw APIError("can't bind \(path): \(errnoText())")
      }
      chmod(path, 0o600)
      guard Foundation.listen(fd, 64) == 0 else { throw APIError("can't listen on \(path): \(errnoText())") }
      return fd
    } catch {
      close(fd)
      throw error
    }
  }

  /// The pid of the process that connected the socket, as the kernel recorded it at connect.
  public static func peerPid(_ fd: Int32) -> Int? {
    #if os(Linux)
      let pid = linux_peer_pid(fd)
      return pid > 0 ? Int(pid) : nil
    #else
      var pid: pid_t = 0
      var length = socklen_t(MemoryLayout<pid_t>.size)
      guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 else { return nil }
      return Int(pid)
    #endif
  }

  /// The audit token of the process that connected the socket, as the kernel recorded it at connect. On Linux the
  /// kernel records only the pid, so a process that took over the pid before this call passes for the client.
  public static func peerToken(_ fd: Int32) -> audit_token_t? {
    #if os(Linux)
      guard let pid = peerPid(fd), let startTime = Processes.startTime(of: pid) else { return nil }
      return audit_token_t(pid: Int32(pid), startTime: startTime)
    #else
      var token = audit_token_t()
      var length = socklen_t(MemoryLayout<audit_token_t>.size)
      guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
        length == socklen_t(MemoryLayout<audit_token_t>.size)
      else { return nil }
      return token
    #endif
  }

  /// Sets the read and write timeout, and makes a write to a closed peer
  /// fail with EPIPE instead of raising SIGPIPE.
  public static func configure(_ fd: Int32, timeout: TimeInterval) {
    // Int traps on NaN and on a value outside its range. A timeval of 0 sets no timeout.
    let seconds = timeout > 0 ? min(timeout, Double(Int32.max)) : 0
    var tv = timeval(tv_sec: Int(seconds), tv_usec: suseconds_t((seconds - floor(seconds)) * 1_000_000))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    SIGPIPEGuard.set(onSocket: fd)
  }

  /// Whether the peer closed its end of the connection. It doesn't block.
  public static func peerClosed(_ fd: Int32) -> Bool {
    var byte: UInt8 = 0
    let n = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
    return n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
  }

  public static func write(_ fd: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      var offset = 0
      while offset < raw.count {
        let n = Foundation.write(fd, raw.baseAddress! + offset, raw.count - offset)
        if n < 0 {
          if errno == EINTR { continue }
          throw APIError("write: \(errnoText())")
        }
        offset += n
      }
    }
  }

  /// `LineReader.next(until:)` throws it when no whole line arrived in time.
  public struct LineTimedOut: Error {}

  /// `LineReader.next(until:)` throws it for a line over `maxLineBytes`.
  public struct LineTooLong: Error, CustomStringConvertible {
    let maxLineBytes: Int
    public var description: String { "a line holds more than \(maxLineBytes) bytes" }
  }

  /// Reads newline-terminated lines from a socket.
  public struct LineReader {
    let fd: Int32
    var buffer = Data()
    /// How many bytes at the start of `buffer` hold no newline. A long line,
    /// such as a request with an image, then takes one scan.
    var scanned = 0
    var chunk = [UInt8](repeating: 0, count: 65536)
    /// The most bytes that a line may hold, or nil for no limit.
    let maxLineBytes: Int?

    public init(fd: Int32, maxLineBytes: Int? = nil) {
      self.fd = fd
      self.maxLineBytes = maxLineBytes
    }

    /// The next line, without its newline, or nil at the end of the stream. With `end`, it stops waiting for the
    /// line at that time.
    public mutating func next(until end: DispatchTime? = nil) throws -> Data? {
      while true {
        let newline = buffer[(buffer.startIndex + scanned)...].firstIndex(of: UInt8(ascii: "\n"))
        scanned = (newline ?? buffer.endIndex) - buffer.startIndex
        if let maxLineBytes, scanned > maxLineBytes { throw LineTooLong(maxLineBytes: maxLineBytes) }
        if let newline {
          let line = Data(buffer[buffer.startIndex..<newline])
          buffer = Data(buffer[(newline + 1)...])
          scanned = 0
          return line
        }
        if let end, !UnixSocket.waitReady(fd, POLLIN, until: end) { throw LineTimedOut() }
        let n = read(fd, &chunk, chunk.count)
        if n == 0 {
          guard !buffer.isEmpty else { return nil }
          let rest = buffer
          buffer = Data()
          scanned = 0
          return rest
        }
        if n < 0 {
          if errno == EINTR { continue }
          if errno == EAGAIN || errno == EWOULDBLOCK { throw APIError("sbd did not answer in time") }
          throw APIError("read: \(errnoText())")
        }
        buffer.append(contentsOf: chunk[0..<n])
      }
    }
  }

  /// Waits until `fd` is ready for `events` or its other end closed, and returns false when `end` passes first. The
  /// clock of `end` stops while the Mac sleeps.
  public static func waitReady(_ fd: Int32, _ events: Int32, until end: DispatchTime) -> Bool {
    while true {
      let now = DispatchTime.now()
      guard now < end else { return false }
      let leftMs = Double(end.uptimeNanoseconds - now.uptimeNanoseconds) / 1e6
      var waiting = pollfd(fd: fd, events: Int16(events), revents: 0)
      let n = poll(&waiting, 1, Int32(min(leftMs + 1, 60_000)))
      if n > 0 || (n < 0 && errno != EINTR) { return true }
    }
  }

  /// Calls `body` with the socket address of `path`. It throws for a path that is too long for one.
  public static func withAddress(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32
  {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
      throw APIError("socket path is too long: \(path)")
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
      raw.copyBytes(from: bytes)
      raw[bytes.count] = 0
    }
    return withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
  }

  public static func errnoText(_ code: Int32 = errno) -> String { String(cString: strerror(code)) }
}
