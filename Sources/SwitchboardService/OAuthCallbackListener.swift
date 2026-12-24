import Foundation
import SwitchboardCore
import os

/// One login's callback: an HTTP listener on 127.0.0.1 that waits for the browser to come back with the code. It
/// accepts on a thread of its own, so the browser can come back before anyone waits on `result`.
final class OAuthCallbackListener: @unchecked Sendable {
  /// How one kind of login reads its callback, and the texts that name it.
  struct Rules: Sendable {
    /// Whether a callback with a wrong state ends the login. Otherwise the listener refuses it and goes on waiting.
    var endsOnWrongState: Bool
    var issuer: OAuthCallback.IssuerRule?
    /// What an error calls the sign-in server.
    var server = "the IdP"
    /// What no error may repeat. The listener asks for it at each callback.
    var secrets: @Sendable () -> [String] = { [] }
    /// The page after a login that got its code.
    var donePage: String
    /// The page after a login that failed.
    var failedPage: String
    /// The error when the deadline passes.
    var timedOut: String
    /// The error when another program holds the port.
    var portInUse: @Sendable (Int) -> String
  }

  /// The port on 127.0.0.1 that takes the callback.
  let port: Int
  private let fd: Int32
  private let expectedState: String
  private let rules: Rules
  private let deadline: Date
  private let outcome = OSAllocatedUnfairLock<Result<String, Error>?>(initialState: nil)
  private let done = DispatchSemaphore(value: 0)
  private let closed = DispatchSemaphore(value: 0)
  /// The connection that `serve` reads now. The accept loop closes it under this lock, so `cancel` never shuts down
  /// a descriptor that the process has reused.
  private let reading = OSAllocatedUnfairLock<Int32?>(initialState: nil)

  /// Binds the port at once, so a port in use throws here. The OS picks the port when it is 0.
  convenience init(port: Int, expectedState: String, rules: Rules, deadline: Date) throws {
    let socket: Int32
    do {
      socket = try LocalPort.listen(port)
    } catch is LocalPort.InUse {
      throw APIError(rules.portInUse(port))
    }
    try self.init(socket: socket, expectedState: expectedState, rules: rules, deadline: deadline)
  }

  /// Takes over a socket from `LocalPort.listen`, and closes it also when this throws.
  init(socket: Int32, expectedState: String, rules: Rules, deadline: Date) throws {
    guard let port = LocalPort.port(of: socket) else {
      close(socket)
      throw APIError("sbd can't read the port of the login's callback")
    }
    self.port = port
    fd = socket
    self.rules = rules
    self.expectedState = expectedState
    self.deadline = deadline
    let thread = Thread { [self] in acceptLoop() }
    thread.name = "oauth-callback"
    thread.start()
  }

  /// Waits for the code, the login's failure, or the deadline.
  func result() throws -> String {
    done.wait()
    done.signal()
    return try outcome.withLock { $0 }!.get()
  }

  /// Ends the login with the error, unless it already ended, ends a read in progress, and waits up to a second for the
  /// port to close, so a new login can bind it at once.
  func cancel(_ error: Error) {
    finish(.failure(error))
    reading.withLock { client in if let client { shutdown(client, SHUT_RDWR) } }
    if closed.wait(timeout: .now() + 1) == .success { closed.signal() }
  }

  private func finish(_ result: Result<String, Error>) {
    let first = outcome.withLock { o in
      guard o == nil else { return false }
      o = result
      return true
    }
    if first { done.signal() }
  }

  private var finished: Bool { outcome.withLock { $0 != nil } }

  private func acceptLoop() {
    defer {
      close(fd)
      closed.signal()
    }
    while !finished {
      if Date() >= deadline {
        finish(.failure(APIError(rules.timedOut)))
        return
      }
      var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      guard poll(&pfd, 1, 250) == 1 else { continue }
      let client = accept(fd, nil, nil)
      guard client >= 0 else { continue }
      reading.withLock { $0 = client }
      serve(client)
      reading.withLock { current in
        current = nil
        close(client)
      }
    }
  }

  private func serve(_ client: Int32) {
    UnixSocket.configure(client, timeout: 5)
    guard let head = Self.readHead(client) else { return }
    let parts = head.prefix { $0 != "\r" && $0 != "\n" }.split(separator: " ")
    guard parts.count >= 2 else { return reply(client, 400, "Switchboard couldn't read that request.") }
    guard parts[0] == "GET" else { return reply(client, 405, "Switchboard's login takes only GET.") }
    switch OAuthCallback.parse(
      target: String(parts[1]), expectedState: expectedState, issuer: rules.issuer, server: rules.server,
      secrets: rules.secrets())
    {
    case .notCallback:
      reply(client, 404, "Not found.")
    case .stateMismatch:
      reply(client, 400, "This login page doesn't belong to the login that Switchboard started.")
      if rules.endsOnWrongState {
        finish(.failure(APIError("the login's callback had the wrong state, so sbd stopped the login")))
      }
    case .idpError(let message):
      reply(client, 400, rules.failedPage)
      finish(.failure(APIError(message)))
    case .code(let code):
      reply(client, 200, rules.donePage)
      finish(.success(code))
    }
  }

  /// The request line and headers, at most 8 KB.
  private static func readHead(_ client: Int32) -> String? {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 1024)
    while data.count < 8192 {
      let n = read(client, &buffer, buffer.count)
      guard n > 0 else { break }
      data.append(contentsOf: buffer[0..<n])
      if data.range(of: Data("\r\n\r\n".utf8)) != nil { break }
    }
    return data.isEmpty ? nil : String(decoding: data, as: UTF8.self)
  }

  private func reply(_ client: Int32, _ status: Int, _ text: String) {
    let reason = [200: "OK", 400: "Bad Request", 404: "Not Found", 405: "Method Not Allowed"][status] ?? "Error"
    let body = "<!doctype html><html><body><p>\(text)</p></body></html>"
    let response =
      "HTTP/1.1 \(status) \(reason)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
    try? UnixSocket.write(client, Data(response.utf8))
  }
}

extension OAuth {
  static func secureRandom(_ count: Int) -> Data {
    #if os(Linux)
      return Data((0..<count).map { _ in UInt8.random(in: .min ... .max) })
    #else
      var bytes = [UInt8](repeating: 0, count: count)
      guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
        fatalError("SecRandomCopyBytes failed")
      }
      return Data(bytes)
    #endif
  }
}
