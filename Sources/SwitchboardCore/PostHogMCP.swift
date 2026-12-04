import Foundation

/// The pure parts of sbd's client for PostHog's MCP endpoint: the headers, the `exec` command, reply parsing, and
/// the error classifier.
public enum PostHogMCP {
  public static let listTool = "inbox-reports-list"
  public static let retrieveTool = "inbox-reports-retrieve"
  public static let runTool = "inbox-report-actions-run"
  /// Claims, takes over, attaches PRs to, and releases a report's claim.
  public static let claimTool = "inbox-reports-claim"

  /// The tools that change PostHog data. An operation of any other tool sends `x-posthog-read-only: true`.
  public static let writeTools: Set<String> = [runTool, claimTool]

  /// The MCP client name of every operation. PostHog shows an agent claim as "<first name>'s <client name>" and
  /// matches a claim's owner by the name, so it never changes.
  public static let clientName = "Switchboard"

  /// `MCPClient.initializeParams` with `clientName`. The other MCP clients keep their own name.
  public static let initializeParams: JSON = {
    var params = MCPClient.initializeParams.object ?? [:]
    params["clientInfo"] = ["name": .string(clientName), "version": "1"]
    return .object(params)
  }()

  /// Whether an operation of the tool sends the read-only header. Only an exact member of `writeTools` doesn't.
  public static func readOnly(tool: String) -> Bool { !writeTools.contains(tool) }

  /// The command of the `exec` tool that calls `tool`. The arguments are compact JSON. The command is one line,
  /// as `exec` requires.
  public static func execCommand(tool: String, args: JSON) -> String { "call --json \(tool) \(args.text)" }

  /// The headers of every request of an operation of `tool`. `session` is the `Mcp-Session-Id` that initialize
  /// answered, or nil for initialize itself.
  public static func headers(key: String, projectId: Int, tool: String, session: String?) -> [String: String] {
    var headers = [
      "Authorization": "Bearer \(key)",
      "x-posthog-project-id": "\(projectId)",
      "Accept": "application/json, text/event-stream",
      "Content-Type": "application/json",
      // The server otherwise picks a mode from the client's name, and only the cli mode has `exec`.
      "x-posthog-mcp-mode": "cli",
    ]
    if readOnly(tool: tool) { headers["x-posthog-read-only"] = "true" }
    if let session { headers["Mcp-Session-Id"] = session }
    return headers
  }

  /// The `result` of the JSON-RPC answer whose id is `id`. A `text/event-stream` body is read as server-sent
  /// events, and any other body as JSON. A JSON-RPC error or an `isError` tool result throws a classified error.
  public static func reply(body: Data, contentType: String?, id: Int) throws -> JSON {
    let message: JSON?
    if contentType?.lowercased().hasPrefix("text/event-stream") == true {
      var parser = SSEParser()
      // The second feed ends a last event that has no blank line after it.
      let events = parser.feed(body) + parser.feed(Data("\n\n".utf8))
      message = events.lazy.compactMap { JSON.parse($0.data) }.first { $0["id"]?.int == id }
    } else {
      message = JSON.parse(body).flatMap { $0["id"]?.int == id || $0["error"] != nil ? $0 : nil }
    }
    guard let message, message.object != nil else {
      throw SelfDrivingError(
        code: .other,
        message: "PostHog's answer is not JSON-RPC: \(oneLine(String(decoding: body, as: UTF8.self), max: 300))")
    }
    if let error = message["error"] {
      throw classify(status: 200, text: error["message"]?.string ?? error.text)
    }
    guard let result = message["result"] else {
      throw SelfDrivingError(code: .other, message: "PostHog's answer has no result")
    }
    if result["isError"]?.bool == true { throw classify(status: 200, text: MCPClient.text(of: result)) }
    return result
  }

  /// The error for an answer with this HTTP status and text. Text that names a missing scope is a `scope` error at
  /// any status. Outside 401 and 403, PostHog's claim texts are `claimConflict` and `claimGone` errors.
  public static func classify(status: Int, text: String) -> SelfDrivingError {
    let excerpt = oneLine(text, max: 300)
    if text.contains("missing the required scope") { return .missingScopes(scopes(in: text)) }
    switch status {
    case 401, 403:
      return SelfDrivingError(code: .refused, message: "PostHog refused the key (HTTP \(status)): \(excerpt)")
    case 200..<300: return SelfDrivingError(code: claimCode(text), message: "PostHog: \(excerpt)")
    default: return SelfDrivingError(code: claimCode(text), message: "PostHog answered HTTP \(status): \(excerpt)")
    }
  }

  /// The code of PostHog's text about a claim, or `other`.
  private static func claimCode(_ text: String) -> SelfDrivingError.Code {
    if text.contains("already has an active claim") || text.contains("is working on this report")
      || text.contains("The report's claim changed")
    {
      return .claimConflict
    }
    if text.contains("This claim is no longer active") { return .claimGone }
    return .other
  }

  /// The scope names in PostHog's text: the comma-separated list after "scope(s): " up to the next period.
  public static func scopes(in text: String) -> [String] {
    guard let start = text.range(of: "scope(s): ")?.upperBound else { return [] }
    let rest = text[start...]
    let list = rest[..<(rest.firstIndex(of: ".") ?? rest.endIndex)]
    return list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  }

  /// The text with every copy of the key replaced by `[key]`.
  public static func redact(_ text: String, key: String) -> String {
    key.isEmpty ? text : text.replacingOccurrences(of: key, with: "[key]")
  }
}
