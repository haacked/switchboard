import Foundation
import SwitchboardCore
import os

/// MCP's streamable HTTP transport. It sends each message as one POST to the server's URL. No answer or error it
/// returns holds the secret.
final class MCPHTTPTransport: MCPTransport {
  /// The real network. It cancels a request at the request's timeout, at an answer over
  /// `MCPConnection.maxAnswerBytes`, and at a redirect to another origin.
  static let live: OperationHTTP.Transport = { try BoundedRequest.send($0, maxBytes: MCPConnection.maxAnswerBytes) }

  private let url: URL
  private let headers: [String: String]
  private let secret: String
  private let http: OperationHTTP
  /// The `Mcp-Session-Id` that the server gave in its answer to `initialize`.
  private var session: String?
  private let sendsVersion: Bool
  /// The protocol version that the server gave in its answer to `initialize`.
  private var version: String?

  /// `headers` go with every request, and `secret` is the token among them, or empty for none. With `sendsVersion`,
  /// every request after `initialize` has the `MCP-Protocol-Version` header, which MCP has required since 2025-06-18.
  init(
    url: URL, headers: [String: String] = [:], secret: String = "",
    sendsVersion: Bool = false, transport: @escaping OperationHTTP.Transport = MCPHTTPTransport.live,
    deadline: TimeInterval = 30
  ) {
    self.sendsVersion = sendsVersion
    self.url = url
    self.headers = headers
    self.secret = secret
    http = OperationHTTP(transport: transport, deadline: deadline)
  }

  func send(_ message: JSON, id: Int?) throws -> JSON {
    let method = message["method"]?.string ?? ""
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if let session { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
    if let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
    request.httpBody = Data(message.text.utf8)
    let (status, answered, body) = try exchange(request)
    guard (200..<300).contains(status) else { throw MCPError.http(status: status, body: body) }
    if method == "initialize" { session = answered["mcp-session-id"] }
    guard let id else { return .null }
    do {
      let result = redacting(
        try MCPClient.reply(body: body, contentType: answered["content-type"], id: id, method: method))
      if sendsVersion, method == "initialize" {
        // The value goes into a header, so only the date form that MCP uses passes.
        version = result["protocolVersion"]?.string.flatMap {
          $0.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}/#) == nil ? nil : $0
        }
      }
      return result
    } catch MCPError.rpc(let method, let error) {
      throw MCPError.rpc(method: method, error: error.redacting(secret))
    }
  }

  func redacting(_ value: JSON) -> JSON { value.redacting(secret) }

  private func exchange(_ request: URLRequest) throws -> (Int, [String: String], String) {
    do {
      let (status, headers, data) = try http.send(request)
      return (status, headers, String(decoding: data, as: UTF8.self).redacting(secret))
    } catch OperationHTTP.Failure.timedOut(let seconds) {
      throw MCPError.timedOut(seconds)
    } catch OperationHTTP.Failure.failed(MCPError.redirected(let origin)) {
      throw MCPError.redirected(to: origin.redacting(secret))
    } catch OperationHTTP.Failure.failed(let error as MCPError) {
      throw error
    } catch OperationHTTP.Failure.failed(let error) {
      throw MCPError.transport(error.localizedDescription.redacting(secret))
    }
  }
}

/// One HTTP request whose answer has a size limit and whose redirects stay on the request's origin. A data task with a
/// completion handler buffers the whole answer first, so this one counts the bytes as they arrive.
private final class BoundedRequest: NSObject, URLSessionDataDelegate, Sendable {
  typealias Answer = (Int, [String: String], Data)

  private let origin: String
  private let maxBytes: Int
  private let done = DispatchSemaphore(value: 0)
  private let state = OSAllocatedUnfairLock(initialState: (body: Data(), result: Result<Answer, Error>?.none))

  private init(origin: String, maxBytes: Int) {
    self.origin = origin
    self.maxBytes = maxBytes
  }

  /// Sends the request and waits for the answer until the request's timeout.
  static func send(_ request: URLRequest, maxBytes: Int) throws -> Answer {
    let exchange = BoundedRequest(origin: origin(request.url), maxBytes: maxBytes)
    #if os(Linux)
      // Foundation on Linux calls only the session's delegate, never the task's own.
      let session = URLSession(configuration: .default, delegate: exchange, delegateQueue: nil)
      defer { session.finishTasksAndInvalidate() }
      // It also cuts a timeout to whole seconds, so the last second would get none. The wait below keeps the exact one.
      var whole = request
      whole.timeoutInterval = request.timeoutInterval.rounded(.up)
      let task = session.dataTask(with: whole)
    #else
      let task = URLSession.shared.dataTask(with: request)
      task.delegate = exchange
    #endif
    task.resume()
    if exchange.done.wait(timeout: .now() + request.timeoutInterval) == .timedOut {
      task.cancel()
      throw URLError(.timedOut)
    }
    return try exchange.state.withLock { $0.result ?? .failure(URLError(.unknown)) }.get()
  }

  /// The URL's scheme, host, and port, with the scheme's own port for a URL that names none.
  private static func origin(_ url: URL?) -> String {
    let scheme = url?.scheme?.lowercased() ?? ""
    let port = url?.port ?? (scheme == "https" ? 443 : 80)
    return "\(scheme)://\(url?.host?.lowercased() ?? ""):\(port)"
  }

  /// Keeps the first result, so the cancel that follows a refusal doesn't replace it.
  private func finish(_ result: Result<Answer, Error>) {
    let first = state.withLock { state -> Bool in
      guard state.result == nil else { return false }
      state.result = result
      return true
    }
    if first { done.signal() }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) {
    let target = Self.origin(request.url)
    guard target == origin else {
      finish(.failure(MCPError.redirected(to: target)))
      completionHandler(nil)
      task.cancel()
      return
    }
    completionHandler(request)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let size = state.withLock { state -> Int in
      state.body.append(data)
      return state.body.count
    }
    if size > maxBytes {
      finish(.failure(MCPError.tooLarge(limit: maxBytes)))
      dataTask.cancel()
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    if let error { return finish(.failure(error)) }
    guard let http = task.response as? HTTPURLResponse else { return finish(.failure(URLError(.badServerResponse))) }
    finish(.success((http.statusCode, http.lowercasedHeaders, state.withLock { $0.body })))
  }
}
