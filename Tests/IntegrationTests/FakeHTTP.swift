import Foundation
import SwitchboardCore

/// A listening socket on 127.0.0.1 for a fake HTTP server. Each connection gets its own thread, so a held answer does
/// not hold the other requests. Its deinit ends the listener's thread.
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
      Foundation.close(listener)
      throw TestError(description: "can't listen on 127.0.0.1")
    }
    fd = listener
    port = Int(UInt16(bigEndian: addr.sin_port))
    _ = ignoreSIGPIPE
  }

  deinit { Foundation.close(fd) }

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
          defer { Foundation.close(client) }
          handle(client)
        }
      }
    }
  }
}

/// One HTTP request that a fake server read.
struct HTTPMessage {
  var method: String
  var path: String
  /// The headers, by lowercased name.
  var headers: [String: String]
  /// The raw body, such as a form.
  var data: Data
  /// The body as JSON, or nil when it isn't JSON.
  var body: JSON?

  /// The path without its query.
  var route: String { String(path.prefix { $0 != "?" }) }
  var query: [String: String] { Self.fields(String(path.drop { $0 != "?" }.dropFirst())) }
  var form: [String: String] { Self.fields(String(decoding: data, as: UTF8.self)) }

  /// The first value of each field, where a raw + is a space.
  private static func fields(_ text: String) -> [String: String] {
    let items = URLComponents(string: "?" + text.replacingOccurrences(of: "+", with: "%20"))?.queryItems ?? []
    return Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
  }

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
    self.data = headerEnd.map { Data(data[$0.upperBound...]) } ?? Data()
    body = JSON.parse(self.data)
  }

  /// Sends the answer to a request that `client` made, with a Content-Length unless `length` is false.
  static func respond(
    to client: Int32, _ status: Int, _ headers: [String: String], _ body: String, length: Bool = true
  ) {
    var head = "HTTP/1.1 \(status) Fake\r\nConnection: close\r\n"
    for (name, value) in headers { head += "\(name): \(value)\r\n" }
    if length { head += "Content-Length: \(body.utf8.count)\r\n" }
    try? UnixSocket.write(client, Data((head + "\r\n" + body).utf8))
  }
}
