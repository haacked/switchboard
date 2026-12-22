import Foundation
import SwitchboardCore

/// Sends the REST requests of one PostHog operation under one deadline. No body or error it returns holds the key.
struct PostHogHTTP {
  typealias Transport = OperationHTTP.Transport

  /// The real network. It cancels a request at the request's timeout.
  static let live: Transport = { try httpRequest($0, limit: $0.timeoutInterval) }

  let key: String
  let http: OperationHTTP

  init(key: String, transport: @escaping Transport, deadline: TimeInterval) {
    self.key = key
    http = OperationHTTP(transport: transport, deadline: deadline)
  }

  /// Sends the request. It redacts the body before the caller reads it.
  func send(_ request: URLRequest) throws -> (status: Int, headers: [String: String], body: String) {
    do {
      let (status, headers, data) = try http.send(request)
      return (status, headers, String(decoding: data, as: UTF8.self).redacting(key))
    } catch OperationHTTP.Failure.timedOut(let seconds) {
      throw SelfDrivingError(code: .other, message: "PostHog did not answer within \(Int(seconds)) s")
    } catch OperationHTTP.Failure.failed(let error) {
      throw SelfDrivingError(
        code: .other, message: "the request to PostHog failed: \(error.localizedDescription.redacting(key))")
    }
  }
}
