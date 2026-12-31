import Foundation
import SwitchboardCore

/// Carries the messages of one MCP session to a server and back. Every error it throws is an `MCPError`.
protocol MCPTransport: AnyObject {
  /// Sends the message once and returns the `result` of the answer whose id is `id`. A notification has no `id`, and
  /// its result is null.
  func send(_ message: JSON, id: Int?) throws -> JSON
  /// The value without the transport's secret in any string or key.
  func redacting(_ value: JSON) -> JSON
}

/// One session with an MCP server: the handshake, then any number of requests. The transport's deadline covers all of
/// them. It retries nothing, so it never sends a call twice.
final class MCPConnection {
  /// The most bytes that one answer may hold.
  static let maxAnswerBytes = 2_000_000

  private let transport: MCPTransport
  private var nextId = 1

  /// Sends `initialize` with `params`, then `notifications/initialized`.
  init(over transport: MCPTransport, params: JSON = MCPClient.initializeParams) throws {
    self.transport = transport
    _ = try request("initialize", params)
    _ = try transport.send(MCPClient.initialized, id: nil)
  }

  /// The server's tools, from every page of its list.
  func listTools() throws -> [JSON] {
    var tools: [JSON] = []
    var params: JSON = [:]
    while true {
      let page = try request("tools/list", params)
      tools += page["tools"]?.array ?? []
      guard let cursor = page["nextCursor"]?.string else { return tools }
      params = ["cursor": .string(cursor)]
    }
  }

  /// Calls the tool and returns its raw result. A result with `isError` throws, and the error names `inner` when the
  /// tool only runs that one.
  func callTool(_ name: String, _ arguments: JSON, running inner: String? = nil) throws -> JSON {
    let result = try request("tools/call", MCPClient.toolCall(name: name, arguments: arguments))
    return try MCPClient.checked(result, tool: inner ?? name)
  }

  /// Calls the tool and returns its answer, which `MCPClient.answer(of:tool:)` reads from the result.
  func answer(_ name: String, _ arguments: JSON) throws -> JSON {
    transport.redacting(try MCPClient.answer(of: try callTool(name, arguments), tool: name))
  }

  /// The text blocks of a result of `callTool`, parsed as JSON. The transport redacts the result before this parses
  /// its text, and an escape in that text can still spell the secret, so the parsed answer is redacted too.
  func textAnswer(of result: JSON, tool: String) throws -> JSON {
    transport.redacting(try MCPClient.textAnswer(of: result, tool: tool))
  }

  private func request(_ method: String, _ params: JSON) throws -> JSON {
    let id = nextId
    nextId += 1
    return try transport.send(MCPClient.request(id: id, method: method, params: params), id: id)
  }
}
