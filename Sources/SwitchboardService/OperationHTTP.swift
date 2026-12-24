import Foundation
import SwitchboardCore

/// Sends the HTTP requests of one operation under one deadline. Each request's timeout is the time left. It sends no
/// request once no time is left.
struct OperationHTTP {
  /// Sends a request and answers its status, its headers, and its body. The header names are lowercase, as
  /// `httpRequest` gives them. URLSession's timeout counts only idle time, so a transport must also end a request that
  /// runs past its timeout.
  typealias Transport = (URLRequest) throws -> (Int, [String: String], Data)

  enum Failure: Error {
    /// The deadline of this many seconds passed before the request was sent.
    case timedOut(TimeInterval)
    /// The transport threw this error.
    case failed(Error)

    /// The failure of a request to an MCP server or to its sign-in server.
    var mcpError: MCPError {
      switch self {
      case .timedOut(let seconds): .timedOut(seconds)
      case .failed(let error): error as? MCPError ?? .transport(error.localizedDescription)
      }
    }
  }

  let transport: Transport
  /// The seconds that all of the operation's requests share.
  let deadline: TimeInterval
  let end: Date

  init(transport: @escaping Transport, deadline: TimeInterval) {
    self.transport = transport
    self.deadline = deadline
    end = Date().addingTimeInterval(deadline)
  }

  /// Sends the request with the time left as its timeout. Every error it throws is a `Failure`.
  func send(_ request: URLRequest) throws -> (Int, [String: String], Data) {
    let left = end.timeIntervalSinceNow
    guard left > 0 else { throw Failure.timedOut(deadline) }
    var request = request
    request.timeoutInterval = left
    do {
      return try transport(request)
    } catch {
      throw Failure.failed(error)
    }
  }
}
