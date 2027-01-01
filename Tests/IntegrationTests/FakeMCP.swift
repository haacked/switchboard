import Foundation
import SwitchboardCore

/// An MCP server over streamable HTTP, on 127.0.0.1 for one test. It serves the tools of Fixtures/mcp-tools.json, one
/// tool per page of `tools/list`, and records every request. With `requireSignIn` it takes only the access tokens of a
/// `FakeOAuth`, and serves the metadata that names it.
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
  private var nextAnswers: [String: [Answer]] = [:]
  private var signIn: FakeOAuth?
  private var refusing = false
  private var cookie: String?
  private var toolAnswers: [String: Answer] = [:]
  private var nextToolAnswers: [String: [Answer?]] = [:]
  private var commands = false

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

  // MARK: Connections and commands

  /// The requests of each MCP session, in the order that the sessions began. The first one is its `initialize`.
  var connections: [[HTTPMessage]] {
    let requests = requests
    return requests.filter { $0.body?["method"] == "initialize" }.enumerated().map { index, initialize in
      // `handle` numbers the sessions in the order of the log.
      [initialize] + requests.filter { $0.headers["mcp-session-id"] == "fake-session-\(index + 1)" }
    }
  }

  /// The sessions that called the tool, oldest first.
  func connections(calling tool: String) -> [[HTTPMessage]] {
    connections.filter { $0.contains { toolCall($0)?.name == tool } }
  }

  /// Whether the server has one tool, `exec`, which runs the tool that the `command` argument names as
  /// `call --json <tool> <arguments>`.
  var takesCommands: Bool {
    get { lock.withLock { commands } }
    set { lock.withLock { commands = newValue } }
  }

  /// The tool and the arguments of each call that the server could read, oldest first. With `takesCommands`, they are
  /// those of the inner tool.
  var toolCalls: [(name: String, arguments: JSON)] { requests.compactMap(toolCall) }

  private func toolCall(_ request: HTTPMessage) -> (name: String, arguments: JSON)? {
    Self.toolCall(request, commands: takesCommands)
  }

  private static func toolCall(_ request: HTTPMessage, commands: Bool) -> (name: String, arguments: JSON)? {
    guard request.body?["method"] == "tools/call", let params = request.body?["params"],
      let name = params["name"]?.string
    else { return nil }
    let arguments = params["arguments"] ?? [:]
    guard commands else { return (name, arguments) }
    let prefix = "call --json "
    guard name == "exec", arguments.object?.count == 1, let command = arguments["command"]?.string,
      command.hasPrefix(prefix), !command.contains(where: \.isNewline)
    else { return nil }
    let parts = command.dropFirst(prefix.count).split(separator: " ", maxSplits: 1)
    guard parts.count == 2, let inner = JSON.parse(String(parts[1])), inner.object != nil else { return nil }
    return (String(parts[0]), inner)
  }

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

  /// The result of a call whose tool failed with this text.
  static func toolError(_ text: String) -> JSON {
    ["isError": true, "content": [["type": "text", "text": .string(text)]]]
  }

  /// Adds a tool, or replaces the one with its name, whose structuredContent is what `respond` gives. What it throws is
  /// a tool error with that text.
  func addRefusing(_ name: String, respond: @escaping @Sendable (JSON) throws -> JSON) {
    add(
      Tool(
        tool: ["name": .string(name)], result: .null,
        respond: {
          do {
            return ["structuredContent": try respond($0)]
          } catch {
            return Self.toolError("\(error)")
          }
        }))
  }

  /// Answers every later request of the JSON-RPC method this way, or as usual for nil.
  func answer(_ method: String, _ answer: Answer?) { lock.withLock { answers[method] = answer } }

  /// Answers only the next request of the JSON-RPC method this way. Two calls set the next two answers.
  func answerNext(_ method: String, _ answer: Answer) {
    lock.withLock { nextAnswers[method, default: []].append(answer) }
  }

  // MARK: The sign-in

  /// The answer to a token that the server doesn't take.
  static let badToken = Answer.http(
    status: 401, headers: ["WWW-Authenticate": #"Bearer error="invalid_token""#], body: "expired")

  private static let metadataRoute = "/.well-known/oauth-protected-resource/mcp"

  /// Refuses every later request without an access token of `oauth`, or takes every request for nil.
  func requireSignIn(at oauth: FakeOAuth?) { lock.withLock { signIn = oauth } }

  /// Sends this `Set-Cookie` with every later answer.
  func setCookie(_ value: String) { lock.withLock { cookie = value } }

  /// Refuses every token, also a new one.
  var refusesEveryToken: Bool {
    get { lock.withLock { refusing } }
    set { lock.withLock { refusing = newValue } }
  }

  /// The answer that the sign-in gives in place of the usual one, or nil when the request has a good token. The caller
  /// holds the lock.
  private func refusal(_ request: HTTPMessage) -> Answer? {
    guard let signIn else { return nil }
    if request.method == "GET" {
      guard request.route == Self.metadataRoute else { return .http(status: 404) }
      let metadata: JSON = [
        "resource": .string(url.absoluteString), "authorization_servers": [.string(signIn.origin)],
        "scopes_supported": ["tickets:read"],
      ]
      return .http(status: 200, headers: ["Content-Type": "application/json"], body: metadata.text)
    }
    let header = request.headers["authorization"] ?? ""
    if !refusing, header.hasPrefix("Bearer "), signIn.takes(String(header.dropFirst(7))) { return nil }
    let challenge = #"Bearer resource_metadata="\#(origin)\#(Self.metadataRoute)", scope="tickets:read""#
    return .http(status: 401, headers: ["WWW-Authenticate": challenge], body: "no token")
  }

  /// Answers every later call of the tool this way, before any answer for `tools/call`. nil puts the usual answer back.
  /// The tool still runs, so its `respond` can change what the server holds.
  func answer(tool: String, _ answer: Answer?) { lock.withLock { toolAnswers[tool] = answer } }

  /// Answers the next calls of the tool this way, one for each. nil is the usual answer.
  func answerNext(tool: String, _ answers: [Answer?]) { lock.withLock { nextToolAnswers[tool] = answers } }

  private func handle(_ client: Int32) {
    guard let request = HTTPMessage(from: client) else { return }
    let method = request.body?["method"]?.string ?? ""
    let (answer, usual, session) = lock.withLock { () -> (Answer?, String?, String?) in
      log.append(request)
      // A request without a good token runs no tool.
      if let refusal = refusal(request) { return (refusal, nil, nil) }
      if let next = nextAnswers[method], !next.isEmpty {
        nextAnswers[method] = Array(next.dropFirst())
        return (next[0], reply(request), nil)
      }
      if method == "initialize" { sessions += 1 }
      let tool = Self.toolCall(request, commands: commands)?.name
      if let tool, let next = nextToolAnswers[tool], !next.isEmpty {
        nextToolAnswers[tool] = Array(next.dropFirst())
        return (next[0], reply(request), nil)
      }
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
      let call = Self.toolCall(request, commands: commands)
      guard let call, let tool = tools.first(where: { $0.tool["name"] == .string(call.name) }) else {
        let name = call?.name ?? params?["name"]?.string ?? ""
        return message("error", ["code": -32602, "message": .string("unknown tool \(name)")])
      }
      let result = tool.respond?(call.arguments) ?? tool.result
      // Like PostHog's `exec`, the command tool puts the inner tool's output in the text.
      guard commands, let output = result["structuredContent"] else { return message("result", result) }
      return message("result", ["content": [["type": "text", "text": .string(output.text)]]])
    default:
      return message("error", ["code": -32601, "message": "method not found"])
    }
  }

  private func write(
    _ client: Int32, _ status: Int, _ headers: [String: String], _ body: String, length: Bool = true
  ) {
    var headers = headers
    if let cookie = lock.withLock({ cookie }) { headers["Set-Cookie"] = cookie }
    HTTPMessage.respond(to: client, status, headers, body, length: length)
  }
}
