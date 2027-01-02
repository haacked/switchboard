import Foundation
import SwitchboardCore

/// A listener that the test owns. It answers each connection's first line with the error or the answer for its op,
/// then closes the connection, and it records every line it read.
final class CannedListener: @unchecked Sendable {
  let path: String
  private let fd: Int32
  private let answers: [String: JSON]
  private let errors: [String: String]
  private let lock = NSLock()
  private var received: [JSON] = []
  private var stopped = false
  private let done = DispatchSemaphore(value: 0)

  init(_ path: String, answers: [String: JSON], errors: [String: String] = [:]) throws {
    self.path = path
    self.answers = answers
    self.errors = errors
    fd = try UnixSocket.listen(path: path)
    Thread.detachNewThread { [self] in serve() }
  }

  private func serve() {
    defer { done.signal() }
    while !lock.withLock({ stopped }) {
      var waiting = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      guard poll(&waiting, 1, 100) == 1 else { continue }
      let client = accept(fd, nil, nil)
      guard client >= 0 else { continue }
      UnixSocket.configure(client, timeout: 5)
      var reader = UnixSocket.LineReader(fd: client)
      if let line = try? reader.next(), let request = JSON.parse(String(decoding: line, as: UTF8.self)) {
        lock.withLock { received.append(request) }
        let op = request["op"]?.string ?? ""
        let answer: JSON =
          errors[op].map { JSON.object(["ok": false, "error": .string($0)]) } ?? [
            "ok": true, "result": answers[op] ?? .null,
          ]
        try? UnixSocket.write(client, Data((answer.text + "\n").utf8))
      }
      close(client)
    }
  }

  /// Every request line that reached the listener, oldest first.
  var requests: [JSON] { lock.withLock { received } }

  func stop() {
    lock.withLock { stopped = true }
    _ = done.wait(timeout: .now() + 2)
    close(fd)
  }
}
