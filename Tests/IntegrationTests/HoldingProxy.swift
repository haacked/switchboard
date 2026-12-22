import Foundation
import SwitchboardCore

/// A socket that passes requests on to sbd and sbd's answers back. It holds the first answer that contains a text
/// until the test releases it, so a test can act while an sb waits for that answer.
final class HoldingProxy: @unchecked Sendable {
  private let text: Data
  private let upstream: String
  private let listener: Int32
  /// The SB_HOME that makes an sb connect to the proxy.
  let home: Home
  /// Guards `holding`.
  private let lock = NSLock()
  private var holding = false
  private let released = DispatchSemaphore(value: 0)

  init(_ sbd: Instance, holding text: String) throws {
    self.text = Data(text.utf8)
    // sbd then sees the requests come from the app, as it does the test's own.
    upstream = sbd.client.home.socket
    home = Home(path: "\(sbd.home.path)/hold")
    try FileManager.default.createDirectory(atPath: home.path, withIntermediateDirectories: true)
    let listener = try UnixSocket.listen(path: home.socket)
    self.listener = listener
    // The threads hold the proxy weakly, so deinit closes the socket, which ends the accept.
    Thread.detachNewThread { [weak self] in
      while true {
        let fd = accept(listener, nil, nil)
        if fd < 0 {
          if errno == EINTR { continue }
          return
        }
        // sb can send another request while the proxy holds an answer.
        Thread.detachNewThread { [weak self] in
          try? self?.serve(fd)
          close(fd)
        }
      }
    }
  }

  deinit { close(listener) }

  var isHolding: Bool { lock.withLock { holding } }

  func release() { released.signal() }

  private func serve(_ fd: Int32) throws {
    UnixSocket.configure(fd, timeout: 60)
    let up = try UnixSocket.connect(path: upstream, timeout: 60)
    defer { close(up) }
    var requests = UnixSocket.LineReader(fd: fd)
    var answers = UnixSocket.LineReader(fd: up)
    guard let request = try requests.next() else { return }
    try UnixSocket.write(up, request + Data("\n".utf8))
    guard let answer = try answers.next() else { return }
    let holds = lock.withLock {
      guard !holding, answer.range(of: text) != nil else { return false }
      holding = true
      return true
    }
    // A test that fails before `release` leaves no thread behind for long.
    if holds { _ = released.wait(timeout: .now() + 60) }
    try UnixSocket.write(fd, answer + Data("\n".utf8))
  }
}
