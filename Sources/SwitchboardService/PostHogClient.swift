import Foundation
import SwitchboardCore

/// A client for PostHog's MCP endpoint. Each operation opens a fresh MCP session (initialize, then
/// `notifications/initialized`) and makes exactly one `tools/call` of `exec`. The client retries nothing, so it never
/// sends a failed run twice. Every request of one operation shares one `PostHogHTTP` deadline.
struct PostHogClient {
  typealias Transport = PostHogHTTP.Transport

  let url: URL
  let projectId: Int
  let key: String
  let transport: Transport
  let deadline: TimeInterval

  init(
    url: URL, projectId: Int, key: String,
    transport: @escaping Transport = PostHogHTTP.live, deadline: TimeInterval = 30
  ) {
    self.url = url
    self.projectId = projectId
    self.key = key
    self.transport = transport
    self.deadline = deadline
  }

  /// The `inbox-reports-list` answer for the teams' actionable, unclaimed reports.
  func list(reviewers: [String]) throws -> JSON {
    try operation(
      tool: PostHogMCP.listTool,
      args: [
        "suggested_reviewers": .string(reviewers.joined(separator: ",")), "view": "actionable", "unclaimed": true,
        "sort": "priority", "include_source_metadata": false, "limit": 200,
      ])
  }

  /// The `inbox-reports-retrieve` answer for the report.
  func report(id: String) throws -> JSON {
    try operation(tool: PostHogMCP.retrieveTool, args: ["id": .string(id)])
  }

  /// Starts PostHog's cloud agent on the report, as the inbox's Implement button does.
  func run(id: String) throws -> SelfDrivingRun {
    try SelfDrivingRun.parse(try operation(tool: PostHogMCP.runTool, args: ["id": .string(id), "action": "implement"]))
  }

  /// Claims the report for the key's owner under the client name `PostHogMCP.clientName`, and returns the report.
  /// PostHog refuses a report that another person holds.
  func claim(id: String) throws -> JSON {
    try operation(tool: PostHogMCP.claimTool, args: ["id": .string(id)])
  }

  /// Takes the report over from the claim `claimId`, and returns the report. PostHog refuses when the report's
  /// active claim is another one, and tells the claim's holder.
  func takeOver(id: String, claimId: String) throws -> JSON {
    try operation(
      tool: PostHogMCP.claimTool, args: ["id": .string(id), "takeover": true, "takeover_claim_id": .string(claimId)])
  }

  /// Links the PRs to the report under the claim, and returns the report.
  func attach(id: String, claimId: String, prs: [String]) throws -> JSON {
    try operation(
      tool: PostHogMCP.claimTool,
      args: ["id": .string(id), "claim_id": .string(claimId), "pull_requests": .array(prs.map(JSON.string))])
  }

  /// Releases the claim and keeps the report's PR links, and returns the report.
  func release(id: String, claimId: String) throws -> JSON {
    try operation(
      tool: PostHogMCP.claimTool, args: ["id": .string(id), "claim_id": .string(claimId), "release": true])
  }

  /// Calls `tool` through `exec` in a session of its own and returns the tool's output as JSON. Every error it throws
  /// is a `SelfDrivingError` whose message holds no copy of the key.
  func operation(tool: String, args: JSON) throws -> JSON {
    do {
      var mcp = MCPOperation(client: self, tool: tool)
      return try mcp.call(args)
    } catch {
      let error = SelfDrivingError(wrapping: error)
      throw SelfDrivingError(
        code: error.code, message: PostHogMCP.redact(error.message, key: key),
        scopes: error.scopes.map { PostHogMCP.redact($0, key: key) })
    }
  }
}

/// One operation's three requests under one deadline.
private struct MCPOperation {
  let client: PostHogClient
  let tool: String
  let http: PostHogHTTP
  var session: String?

  init(client: PostHogClient, tool: String) {
    self.client = client
    self.tool = tool
    http = PostHogHTTP(key: client.key, transport: client.transport, deadline: client.deadline)
  }

  mutating func call(_ args: JSON) throws -> JSON {
    let (_, headers) = try send(
      MCPClient.request(id: 1, method: "initialize", params: PostHogMCP.initializeParams), id: 1)
    session = headers["mcp-session-id"]
    _ = try send(MCPClient.initialized, id: nil)
    let command = PostHogMCP.execCommand(tool: tool, args: args)
    let call = MCPClient.request(
      id: 2, method: "tools/call", params: MCPClient.toolCall(name: "exec", arguments: ["command": .string(command)]))
    let (result, _) = try send(call, id: 2)
    let text = MCPClient.text(of: result)
    guard let output = JSON.parse(text) else {
      throw SelfDrivingError(
        code: .other, message: "PostHog's \(tool) answered text that isn't JSON: \(oneLine(text, max: 300))")
    }
    return output
  }

  /// Sends one request and returns the JSON-RPC result, or null for a notification.
  private func send(_ message: JSON, id: Int?) throws -> (JSON, [String: String]) {
    var request = URLRequest(url: client.url)
    request.httpMethod = "POST"
    for (name, value) in PostHogMCP.headers(key: client.key, projectId: client.projectId, tool: tool, session: session)
    {
      request.setValue(value, forHTTPHeaderField: name)
    }
    request.httpBody = Data(message.text.utf8)
    let (status, headers, body) = try http.send(request)
    guard (200..<300).contains(status) else { throw PostHogMCP.classify(status: status, text: body) }
    guard let id else { return (.null, headers) }
    return (try PostHogMCP.reply(body: Data(body.utf8), contentType: headers["content-type"], id: id), headers)
  }
}

/// The PostHog key in the login Keychain.
enum PostHogKey {
  /// Serializes saves, because a second save between the first one's write and read-back would fail the first.
  private static let saving = NSLock()

  /// Saves the key as the `switchboard-posthog` item through `<security>`, then reads it back. An existing item
  /// keeps its account, so `-U` updates it instead of adding a second item. No error holds the key.
  static func save(_ key: String, security: String) throws {
    try saving.withLock {
      let service = SelfDriving.keychainService
      func failure(_ text: String) -> SelfDrivingError {
        SelfDrivingError(code: .other, message: oneLine(PostHogMCP.redact(text, key: key), max: 300))
      }
      let account: String
      do {
        account = try Keychain.account(service: service, security: security) ?? NSUserName()
      } catch {
        throw failure("sbd couldn't read the login Keychain's \(service) item: \(error)")
      }
      guard SelfDriving.isSafeAccount(account) else {
        throw failure(
          "The Keychain's \(service) item belongs to the account '\(account)', which sbd can't pass to security safely. Delete it with security delete-generic-password -s \(service), then save the key again."
        )
      }
      var written: Error?
      do {
        try Keychain.setGenericPassword(
          service: service, account: account, value: key, valueCharacters: SelfDriving.keyCharacters, security: security
        )
      } catch {
        written = error
      }
      guard (try? read(security: security)) == key else {
        throw failure("sbd couldn't save the key to the login Keychain\(written.map { ": \($0)" } ?? "")")
      }
    }
  }

  /// Runs `<security> find-generic-password -s switchboard-posthog -w` and returns the trimmed key. No error holds
  /// what the program printed to stdout.
  static func read(security: String) throws -> String {
    let noKey = SelfDrivingError(
      code: .noKey, message: "The login Keychain has no PostHog key (item \(SelfDriving.keychainService))")
    let (read, timedOut) = Keychain.genericPassword(service: SelfDriving.keychainService, security: security)
    if timedOut { throw SelfDrivingError(code: .other, message: "\(security) did not answer within 10 s") }
    switch read {
    case .cannotRun(let error):
      throw SelfDrivingError(code: .other, message: "can't run \(security): \(error.localizedDescription)")
    case .found(let stdout):
      let key = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !key.isEmpty else { throw noKey }
      return key
    case .notFound:
      throw noKey
    case .failed(let reason, let stdout):
      let key = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      throw SelfDrivingError(code: .other, message: oneLine(PostHogMCP.redact(reason, key: key), max: 300))
    }
  }
}
