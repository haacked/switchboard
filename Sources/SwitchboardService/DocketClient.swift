import Foundation
import SwitchboardCore

/// A Model Context Protocol client for `docket mcp`, docket's only interface
/// for programs. Each `run` starts docket, makes its calls, and closes stdin,
/// which ends the server.
final class DocketClient {
  private let rpc: StdioRPC

  private init(rpc: StdioRPC) {
    self.rpc = rpc
  }

  /// Runs `<docket> mcp` with `env`, initializes the session, and passes the
  /// client to `body`. docket gets SIGTERM after `timeout` seconds, which
  /// fails the call that waits.
  static func run<T>(
    docket: String, env: [String: String], timeout: Double, _ body: (DocketClient) throws -> T
  ) throws -> T {
    try StdioRPC.run(executable: docket, args: ["mcp"], env: env, timeout: timeout, name: "docket") { rpc in
      _ = try rpc.request("initialize", MCPClient.initializeParams)
      try rpc.send(MCPClient.initialized)
      return try body(DocketClient(rpc: rpc))
    }
  }

  /// Calls a docket tool and returns its structured result. A tool error
  /// throws with docket's text.
  func call(_ tool: String, _ arguments: JSON = [:]) throws -> JSON {
    let result = try rpc.request("tools/call", MCPClient.toolCall(name: tool, arguments: arguments))
    let text = MCPClient.text(of: result)
    if result["isError"]?.bool == true {
      throw StdioRPC.Failure(description: text.isEmpty ? "docket's \(tool) failed" : text)
    }
    if let structured = result["structuredContent"] { return structured }
    guard let parsed = JSON.parse(text) else {
      throw StdioRPC.Failure(description: "docket's \(tool) returned no JSON")
    }
    return parsed
  }

  /// The open reviews, which `list_reviews` reads from claude and GitHub first.
  func listReviews() throws -> [DocketReview] {
    try (call("list_reviews")["reviews"]?.array ?? []).map(DocketClient.review)
  }

  /// Starts a review of `pullRequest`, or restarts the review docket could
  /// not start. `existing` is append or overwrite.
  func startReview(_ pullRequest: String, existing: String?) throws -> DocketReview {
    var arguments: [String: JSON] = ["pull_request": .string(pullRequest)]
    if let existing { arguments["existing"] = .string(existing) }
    guard let started = try call("start_review", .object(arguments))["review"] else {
      throw StdioRPC.Failure(description: "docket's start_review returned no review")
    }
    return try DocketClient.review(started)
  }

  private static let snakeCase: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return decoder
  }()

  /// A review from a tool result's `review`, or from an element of `reviews`.
  static func review(_ value: JSON) throws -> DocketReview {
    try snakeCase.decode(DocketReview.self, from: Data(value.text.utf8))
  }
}
