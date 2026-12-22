import Foundation
import SwitchboardCore

/// A Model Context Protocol client for `docket mcp`, docket's only interface
/// for programs. Each `run` starts docket, makes its calls, and closes stdin,
/// which ends the server.
final class DocketClient {
  private let connection: MCPConnection

  private init(_ connection: MCPConnection) { self.connection = connection }

  struct Failure: Error, CustomStringConvertible {
    let description: String

    init(description: String) { self.description = description }

    init(_ error: MCPError) {
      switch error {
      // sbd ends docket at the deadline.
      case .exited, .timedOut: description = "docket exited"
      case .rpc(let method, let error):
        description = error["message"]?.string ?? "docket answered \(method) with an error"
      case .tool(let name, let text): description = text.isEmpty ? "docket's \(name) failed" : text
      case .notJSON(let tool, _): description = "docket's \(tool) returned no JSON"
      case .tooLarge(let limit): description = "docket's answer is over \(limit / 1_000_000) MB"
      case .launch, .transport, .http, .redirected, .notJSONRPC, .noResult: description = "\(error)"
      }
    }
  }

  /// Runs `<docket> mcp` with `env`, initializes the session, and passes the
  /// client to `body`. docket gets SIGTERM after `timeout` seconds, which
  /// fails the call that waits.
  static func run<T>(
    docket: String, env: [String: String], timeout: Double, _ body: (DocketClient) throws -> T
  ) throws -> T {
    let server: MCPStdioTransport
    do {
      server = try MCPStdioTransport(program: docket, arguments: ["mcp"], environment: env, timeout: timeout)
    } catch let error as MCPError {
      throw Failure(error)
    }
    defer { server.close() }
    func ended(_ failure: Failure) -> Failure {
      let err = server.terminate()
      return err.isEmpty ? failure : Failure(description: "\(failure.description): \(oneLine(err, max: 300))")
    }
    do {
      return try body(DocketClient(try MCPConnection(over: server)))
    } catch let error as MCPError {
      throw ended(Failure(error))
    } catch let failure as Failure {
      throw ended(failure)
    }
  }

  /// Calls a docket tool and returns its structured result. A tool error
  /// throws with docket's text.
  func call(_ tool: String, _ arguments: JSON = [:]) throws -> JSON {
    try MCPClient.answer(of: try connection.callTool(tool, arguments), tool: tool)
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
      throw Failure(description: "docket's start_review returned no review")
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
