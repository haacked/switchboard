import Foundation

/// The pure parts of sbd's MCP client: the JSON-RPC messages that it sends, and the parsing of an HTTP answer and of a
/// tool result. `MCPConnection` sends them.
public enum MCPClient {
  /// The params of `initialize`: the protocol version that `MCPToolServer` speaks, and sbd as the client.
  public static let initializeParams = initializeParams(clientName: "sbd")

  public static func initializeParams(clientName: String) -> JSON {
    [
      "protocolVersion": .string(MCPToolServer.protocolVersion), "capabilities": [:],
      "clientInfo": ["name": .string(clientName), "version": "1"],
    ]
  }

  /// The notification that a client sends after the answer to `initialize`.
  public static let initialized: JSON = ["jsonrpc": "2.0", "method": "notifications/initialized"]

  public static func request(id: Int, method: String, params: JSON) -> JSON {
    ["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": params]
  }

  /// The params of a `tools/call` of `name`.
  public static func toolCall(name: String, arguments: JSON) -> JSON {
    ["name": .string(name), "arguments": arguments]
  }

  /// The text blocks of a tool result, joined by newlines.
  public static func text(of result: JSON) -> String {
    (result["content"]?.array ?? []).compactMap { $0["text"]?.string }.joined(separator: "\n")
  }

  /// The `result` of the JSON-RPC answer whose id is `id`, from an HTTP body. A `text/event-stream` body is read as
  /// server-sent events, and any other body as JSON. `method` is the request's method, which an error names. A JSON
  /// body that holds an error answers the request whatever its id, because a server that can't read the id sends null.
  public static func reply(body: String, contentType: String?, id: Int, method: String) throws -> JSON {
    let message: JSON?
    if contentType?.lowercased().hasPrefix("text/event-stream") == true {
      var parser = SSEParser()
      // The second feed ends a last event that has no blank line after it.
      let events = parser.feed(Data(body.utf8)) + parser.feed(Data("\n\n".utf8))
      message = events.lazy.compactMap { JSON.parse($0.data) }.first { $0["id"]?.int == id }
    } else {
      message = JSON.parse(body).flatMap { $0["id"]?.int == id || $0["error"] != nil ? $0 : nil }
    }
    guard let message else { throw MCPError.notJSONRPC(body) }
    if let error = message["error"] { throw MCPError.rpc(method: method, error: error) }
    guard let result = message["result"] else { throw MCPError.noResult }
    return result
  }

  /// The `tools/call` result itself, unless the tool failed.
  public static func checked(_ result: JSON, tool: String) throws -> JSON {
    if result["isError"]?.bool == true { throw MCPError.tool(name: tool, text: text(of: result)) }
    return result
  }

  /// The answer in a tool result: its `structuredContent` when it has one, else its text blocks parsed as JSON.
  public static func answer(of result: JSON, tool: String) throws -> JSON {
    if let structured = result["structuredContent"], structured != .null { return structured }
    return try textAnswer(of: result, tool: tool)
  }

  /// The text blocks of a tool result, parsed as JSON.
  public static func textAnswer(of result: JSON, tool: String) throws -> JSON {
    let text = text(of: result)
    guard let parsed = JSON.parse(text) else { throw MCPError.notJSON(tool: tool, text: text) }
    return parsed
  }
}

/// Why an MCP operation failed. Over HTTP, no case holds the token, because `MCPHTTPTransport`
/// redacts what the server sent.
public enum MCPError: Error, Equatable, CustomStringConvertible {
  /// The program of a stdio server didn't start.
  case launch(String)
  /// The stdio server exited, or closed its output, before it answered.
  case exited
  /// The operation's deadline of this many seconds passed.
  case timedOut(TimeInterval)
  /// The HTTP request got no answer.
  case transport(String)
  /// An HTTP status outside 200 to 299.
  case http(status: Int, body: String)
  /// The server redirected the request to this other origin. sbd sent nothing there.
  case redirected(to: String)
  /// The answer holds more than this many bytes.
  case tooLarge(limit: Int)
  case notJSONRPC(String)
  /// A JSON-RPC error that answers a request of `method`.
  case rpc(method: String, error: JSON)
  case noResult
  /// A tool result with `isError`.
  case tool(name: String, text: String)
  /// A tool result without `structuredContent` whose text isn't JSON.
  case notJSON(tool: String, text: String)

  public var description: String { message(server: "the MCP server") }

  /// The error as text that calls the server `server`.
  public func message(server: String) -> String {
    switch self {
    case .launch(let text): text
    case .exited: "\(server) exited"
    case .timedOut(let seconds): "\(server) did not answer within \(String(format: "%g", seconds)) s"
    case .transport(let text): "the request to \(server) failed: \(text)"
    case .http(let status, let body): "\(server) answered HTTP \(status): \(oneLine(body, max: 300))"
    case .redirected(let origin): "\(server) redirected the request to another server, \(origin)"
    case .tooLarge(let limit):
      "\(server)'s answer is over \(limit < 1_000_000 ? "\(limit / 1024) KB" : "\(limit / 1_000_000) MB")"
    case .notJSONRPC(let body): "\(server)'s answer is not JSON-RPC: \(oneLine(body, max: 300))"
    case .rpc(let method, let error):
      error["message"]?.string ?? "\(server) answered \(method) with an error"
    case .noResult: "\(server)'s answer has no result"
    case .tool(let name, let text): text.isEmpty ? "the tool \(name) failed" : text
    case .notJSON(let tool, let text): "the tool \(tool) answered text that isn't JSON: \(oneLine(text, max: 300))"
    }
  }
}
