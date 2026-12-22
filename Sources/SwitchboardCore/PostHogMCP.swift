import Foundation

/// The pure parts of sbd's client for PostHog's MCP endpoint: the headers, the `exec` command, and the error
/// classifier.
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

  /// The headers that every request of an operation of `tool` adds to MCP's own.
  public static func headers(key: String, projectId: Int, tool: String) -> [String: String] {
    var headers = [
      "Authorization": "Bearer \(key)",
      "x-posthog-project-id": "\(projectId)",
      // The server otherwise picks a mode from the client's name, and only the cli mode has `exec`.
      "x-posthog-mcp-mode": "cli",
    ]
    if readOnly(tool: tool) { headers["x-posthog-read-only"] = "true" }
    return headers
  }

  /// The error for a failed operation of the inner tool `tool`. `error` names the tool `exec`, so its message can't.
  public static func error(_ error: MCPError, tool: String) -> SelfDrivingError {
    func other(_ message: String) -> SelfDrivingError { SelfDrivingError(code: .other, message: message) }
    switch error {
    case .http(let status, let body): return classify(status: status, text: body)
    case .rpc(_, let error): return classify(status: 200, text: error["message"]?.string ?? error.text)
    case .tool(_, let text): return classify(status: 200, text: text)
    case .timedOut(let seconds): return other("PostHog did not answer within \(Int(seconds)) s")
    case .transport(let text): return other("the request to PostHog failed: \(text)")
    case .notJSONRPC(let body): return other("PostHog's answer is not JSON-RPC: \(oneLine(body, max: 300))")
    case .noResult: return other("PostHog's answer has no result")
    case .notJSON(_, let text):
      return other("PostHog's \(tool) answered text that isn't JSON: \(oneLine(text, max: 300))")
    case .redirected(let origin): return other("PostHog redirected the request to another server, \(origin)")
    case .tooLarge(let limit): return other("PostHog's answer is over \(limit / 1_000_000) MB")
    case .launch, .exited: return other("\(error)")
    }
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
  public static func redact(_ text: String, key: String) -> String { text.redacting(key) }
}
