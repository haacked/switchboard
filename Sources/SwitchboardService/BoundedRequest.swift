import Foundation
import SwitchboardCore
import os

/// One HTTP request whose answer has a size limit and whose redirects never leave the request's origin. A data task
/// with a completion handler buffers the whole answer first, so this one counts the bytes as they arrive.
final class BoundedRequest: NSObject, URLSessionDataDelegate, Sendable {
  typealias Answer = (Int, [String: String], Data)

  /// Which redirects a request follows, and what it shares with other requests.
  enum Policy {
    /// Follows a redirect on the request's origin, and uses the cookies and the cache that every such request shares.
    case shared
    /// Follows no redirect. The request also shares no cookie, cached answer, or stored credential with any other
    /// one, because the next sign-in can be another person's.
    case isolated
  }

  private static let unshared = URLSession(configuration: unsharedConfiguration())

  private static func unsharedConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.urlCredentialStorage = nil
    return configuration
  }

  private let origin: String
  private let maxBytes: Int
  private let policy: Policy
  private let done = DispatchSemaphore(value: 0)
  private let state = OSAllocatedUnfairLock(initialState: (body: Data(), result: Result<Answer, Error>?.none))

  private init(origin: String, maxBytes: Int, policy: Policy) {
    self.origin = origin
    self.maxBytes = maxBytes
    self.policy = policy
  }

  /// Sends the request and waits for the answer until the request's timeout.
  static func send(_ request: URLRequest, maxBytes: Int, policy: Policy) throws -> Answer {
    let exchange = BoundedRequest(origin: origin(request.url), maxBytes: maxBytes, policy: policy)
    #if os(Linux)
      // Foundation on Linux calls only the session's delegate, never the task's own.
      let session = URLSession(
        configuration: policy == .isolated ? unsharedConfiguration() : .default, delegate: exchange,
        delegateQueue: nil)
      defer { session.finishTasksAndInvalidate() }
      // Foundation on Linux also cuts a timeout to whole seconds, which would end a request up to a second early. The
      // wait below keeps the exact timeout.
      var whole = request
      whole.timeoutInterval = request.timeoutInterval.rounded(.up)
      let task = session.dataTask(with: whole)
    #else
      let session = policy == .isolated ? unshared : URLSession.shared
      let task = session.dataTask(with: request)
      task.delegate = exchange
    #endif
    task.resume()
    if exchange.done.wait(timeout: .now() + request.timeoutInterval) == .timedOut {
      task.cancel()
      throw URLError(.timedOut)
    }
    return try exchange.state.withLock { $0.result ?? .failure(URLError(.unknown)) }.get()
  }

  /// The URL's scheme, host, and port, with the scheme's own port for a URL that names none.
  private static func origin(_ url: URL?) -> String {
    let scheme = url?.scheme?.lowercased() ?? ""
    let port = url?.port ?? (scheme == "https" ? 443 : 80)
    return "\(scheme)://\(url?.host?.lowercased() ?? ""):\(port)"
  }

  /// Keeps the first result, so the cancel that follows a refusal doesn't replace it.
  private func finish(_ result: Result<Answer, Error>) {
    let first = state.withLock { state -> Bool in
      guard state.result == nil else { return false }
      state.result = result
      return true
    }
    if first { done.signal() }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) {
    let target = Self.origin(request.url)
    guard target == origin, policy == .shared else {
      finish(
        .failure(
          target == origin
            ? MCPError.transport("the server redirected it, and sbd follows no redirect here")
            : MCPError.redirected(to: target)))
      completionHandler(nil)
      task.cancel()
      return
    }
    completionHandler(request)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let size = state.withLock { state -> Int in
      state.body.append(data)
      return state.body.count
    }
    if size > maxBytes {
      finish(.failure(MCPError.tooLarge(limit: maxBytes)))
      dataTask.cancel()
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    if let error { return finish(.failure(error)) }
    guard let http = task.response as? HTTPURLResponse else { return finish(.failure(URLError(.badServerResponse))) }
    finish(.success((http.statusCode, http.lowercasedHeaders, state.withLock { $0.body })))
  }
}
