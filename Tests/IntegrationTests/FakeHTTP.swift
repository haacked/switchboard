import Foundation
import SwitchboardCore

/// A listening socket on 127.0.0.1 for a fake HTTP server. Each connection gets its own thread, so a held answer does
/// not hold the other requests. `close` or deinit ends the listener's thread.
final class LoopbackListener: @unchecked Sendable {
  private let fd: Int32
  let port: Int

  init() throws {
    let listener = socket(AF_INET, SOCK_STREAM, 0)
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_port = 0
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p in
        bind(listener, p, len) == 0 && listen(listener, 16) == 0 && getsockname(listener, p, &len) == 0
      }
    }
    guard bound else {
      Darwin.close(listener)
      throw TestError(description: "can't listen on 127.0.0.1")
    }
    fd = listener
    port = Int(UInt16(bigEndian: addr.sin_port))
    _ = LoopbackListener.ignoreSIGPIPE
  }

  deinit { Darwin.close(fd) }

  /// Passes each connection to `handle` on a thread of its own, and closes the connection after it returns. The
  /// threads don't keep the listener alive, so its deinit closes the socket, which ends the accept.
  func serve(_ handle: @escaping (Int32) -> Void) {
    let fd = fd
    Thread.detachNewThread {
      while true {
        let client = accept(fd, nil, nil)
        if client < 0 {
          if errno == EINTR { continue }
          return
        }
        Thread.detachNewThread {
          defer { Darwin.close(client) }
          handle(client)
        }
      }
    }
  }

  /// A held answer to an sbd that a test killed fails with EPIPE instead of ending the test process.
  static let ignoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()
}

/// One HTTP request that a fake server read.
struct HTTPMessage {
  var method: String
  var path: String
  /// The headers, by lowercased name.
  var headers: [String: String]
  var body: JSON?

  /// Reads one request, or returns nil when the connection ends first.
  init?(from client: Int32) {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65536)
    let separator = Data("\r\n\r\n".utf8)
    var headerEnd: Range<Data.Index>?
    var headers: [String: String] = [:]
    var requestLine = ""
    var length = 0
    while true {
      let n = recv(client, &buffer, buffer.count, 0)
      if n <= 0 { return nil }
      data.append(buffer, count: n)
      if headerEnd == nil, let range = data.range(of: separator) {
        headerEnd = range
        let lines = String(decoding: data[..<range.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        requestLine = lines.first ?? ""
        for line in lines.dropFirst() {
          guard let colon = line.firstIndex(of: ":") else { continue }
          headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        length = Int(headers["content-length"] ?? "0") ?? 0
      }
      if let end = headerEnd, data.count - end.upperBound >= length { break }
    }
    let parts = requestLine.split(separator: " ").map(String.init)
    method = parts.first ?? ""
    path = parts.count > 1 ? parts[1] : ""
    self.headers = headers
    body = headerEnd.flatMap { JSON.parse(Data(data[$0.upperBound...])) }
  }
}
