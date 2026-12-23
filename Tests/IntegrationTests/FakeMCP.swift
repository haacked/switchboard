import Foundation
import SwitchboardCore

/// An MCP server over streamable HTTP, on 127.0.0.1 for one test. It serves the tools of Fixtures/mcp-tools.json, one
/// tool per page of `tools/list`, and records every request.
final class FakeMCP: @unchecked Sendable {
  struct Tool {
    /// The tool as `tools/list` describes it.
    var tool: JSON
    /// The result of every call of it, unless `respond` gives one.
    var result: JSON
    /// The result of a call with these arguments.
    var respond: (@Sendable (JSON) -> JSON)?
  }

  /// How the fake answers a request in place of the usual answer.
  enum Answer {
    /// Sends the head with these headers, then the body.
    case http(status: Int, headers: [String: String] = [:], body: String = "")
    /// Sends the usual answer without a Content-Length.
    case withoutLength
    /// Sends a head, then one byte every 50 ms until the client goes away.
    case drip
    /// Answers nothing until the client goes away.
    case stall
    /// Closes the connection.
    case drop
    /// Sends the usual answer as a text/event-stream.
    case sse
  }

  static let fixture = Instance.root.appendingPathComponent("Tests/IntegrationTests/Fixtures/mcp-tools.json").path

  static func tools() throws -> [Tool] {
    guard let rows = JSON.parse(try String(contentsOfFile: fixture, encoding: .utf8))?.array else {
      throw TestError(description: "mcp-tools.json is not a JSON array")
    }
    return rows.map { Tool(tool: $0["tool"] ?? .null, result: $0["result"] ?? .null) }
  }

  private let listener: LoopbackListener
  private let lock = NSLock()
  private var log: [HTTPMessage] = []
  private var tools: [Tool]
  private var sessions = 0
  private var answers: [String: Answer] = [:]
  private var toolAnswers: [String: Answer] = [:]

  init() throws {
    tools = try FakeMCP.tools()
    listener = try LoopbackListener()
    listener.serve { [weak self] in self?.handle($0) }
  }

  var origin: String { "http://127.0.0.1:\(listener.port)" }
  var url: URL { URL(string: "\(origin)/mcp")! }

  var requests: [HTTPMessage] { lock.withLock { log } }
  var methods: [String] { requests.map { $0.body?["method"]?.string ?? $0.method } }

  /// The params of each `tools/call`, oldest first.
  var calls: [JSON] { requests.filter { $0.body?["method"] == "tools/call" }.compactMap { $0.body?["params"] } }

  /// Adds a tool that answers with this result, or replaces the one with its name.
  func add(_ name: String, result: JSON) { add(Tool(tool: ["name": .string(name)], result: result)) }

  private func add(_ tool: Tool) {
    lock.withLock {
      tools.removeAll { $0.tool["name"] == tool.tool["name"] }
      tools.append(tool)
    }
  }

  /// Adds a tool, or replaces the one with its name, whose structuredContent is what `respond` gives for a call's
  /// arguments.
  func add(_ name: String, respond: @escaping @Sendable (JSON) -> JSON) {
    add(Tool(tool: ["name": .string(name)], result: .null, respond: { ["structuredContent": respond($0)] }))
  }

  /// Answers every later request of the JSON-RPC method this way.
  func answer(_ method: String, _ answer: Answer) { lock.withLock { answers[method] = answer } }

  /// Answers every later call of the tool this way, before any answer for `tools/call`. nil puts the usual answer back.
  /// The tool still runs, so its `respond` can change what the server holds.
  func answer(tool: String, _ answer: Answer?) { lock.withLock { toolAnswers[tool] = answer } }

  private func handle(_ client: Int32) {
    guard let request = HTTPMessage(from: client) else { return }
    let method = request.body?["method"]?.string ?? ""
    let (answer, usual, session) = lock.withLock { () -> (Answer?, String?, String?) in
      log.append(request)
      if method == "initialize" { sessions += 1 }
      let tool = method == "tools/call" ? request.body?["params"]?["name"]?.string : nil
      return (
        tool.flatMap { toolAnswers[$0] } ?? answers[method], reply(request),
        method == "initialize" ? "fake-session-\(sessions)" : nil
      )
    }
    var headers = ["Content-Type": "application/json"]
    headers["Mcp-Session-Id"] = session
    let body = usual ?? ""
    let status = usual == nil ? 202 : 200
    switch answer {
    case nil:
      write(client, status, headers, body)
    case .http(let status, let extra, let body):
      write(client, status, extra, body)
    case .withoutLength:
      write(client, status, headers, body, length: false)
    case .sse:
      headers["Content-Type"] = "text/event-stream"
      write(client, status, headers, "event: message\ndata: \(body)\n\n")
    case .drop:
      return
    case .stall:
      var byte: UInt8 = 0
      while recv(client, &byte, 1, 0) > 0 {}
    case .drip:
      write(client, status, headers, "", length: false)
      while (try? UnixSocket.write(client, Data(" ".utf8))) != nil { usleep(50_000) }
    }
  }

  /// The JSON-RPC answer, or nil for a notification. The caller holds the lock.
  private func reply(_ request: HTTPMessage) -> String? {
    guard let id = request.body?["id"] else { return nil }
    func message(_ key: String, _ value: JSON) -> String { JSON.object(["jsonrpc": "2.0", "id": id, key: value]).text }
    let params = request.body?["params"]
    switch request.body?["method"]?.string {
    case "initialize":
      return message(
        "result",
        [
          "protocolVersion": "2025-06-18", "capabilities": ["tools": [:]],
          "serverInfo": ["name": "fake", "version": "1"],
        ])
    case "tools/list":
      let index = Int(params?["cursor"]?.string ?? "") ?? 0
      var page: [String: JSON] = ["tools": .array(tools[index..<min(index + 1, tools.count)].map(\.tool))]
      if index + 1 < tools.count { page["nextCursor"] = .string("\(index + 1)") }
      return message("result", .object(page))
    case "tools/call":
      let name = params?["name"]
      guard let tool = tools.first(where: { $0.tool["name"] == name }) else {
        return message("error", ["code": -32602, "message": .string("unknown tool \(name?.string ?? "")")])
      }
      return message("result", tool.respond?(params?["arguments"] ?? [:]) ?? tool.result)
    default:
      return message("error", ["code": -32601, "message": "method not found"])
    }
  }

  private func write(
    _ client: Int32, _ status: Int, _ headers: [String: String], _ body: String, length: Bool = true
  ) {
    var head = "HTTP/1.1 \(status) Fake\r\nConnection: close\r\n"
    for (name, value) in headers { head += "\(name): \(value)\r\n" }
    if length { head += "Content-Length: \(body.utf8.count)\r\n" }
    try? UnixSocket.write(client, Data((head + "\r\n" + body).utf8))
  }
}
