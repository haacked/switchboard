import Foundation
import SwitchboardCore

/// MCP's streamable HTTP transport. It sends each message as one POST to the server's URL. No answer or error it
/// returns holds the secret.
final class MCPHTTPTransport: MCPTransport {
  /// The real network. It cancels a request at the request's timeout, at an answer over
  /// `MCPConnection.maxAnswerBytes`, and at a redirect to another origin.
  static let live: OperationHTTP.Transport = {
    try BoundedRequest.send($0, maxBytes: MCPConnection.maxAnswerBytes, policy: .shared)
  }

  /// The real network for a server with a browser sign-in. A redirect would take the access token to a URL that the
  /// user didn't sign in for. `.isolated` also keeps the cookies of one sign-in out of the next.
  static let isolated: OperationHTTP.Transport = {
    try BoundedRequest.send($0, maxBytes: MCPConnection.maxAnswerBytes, policy: .isolated)
  }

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
    } catch let failure as OperationHTTP.Failure {
      switch failure.mcpError {
      case .redirected(let origin): throw MCPError.redirected(to: origin.redacting(secret))
      case .transport(let text): throw MCPError.transport(text.redacting(secret))
      case let error: throw error
      }
    }
  }
}
