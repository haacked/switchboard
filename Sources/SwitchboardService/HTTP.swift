import Foundation
import SwitchboardCore
import os

/// Sends the request and waits for the answer: the status, the headers with lowercased names, and the body.
/// URLSession's timeout counts only idle time. With `limit`, the request is cancelled and throws once it has run that
/// many seconds in all.
func httpRequest(_ request: URLRequest, limit: TimeInterval? = nil) throws -> (Int, [String: String], Data) {
  let done = DispatchSemaphore(value: 0)
  let result = OSAllocatedUnfairLock<Result<(Int, [String: String], Data), Error>>(
    initialState: .failure(APIError("no answer")))
  let task = URLSession.shared.dataTask(with: request) { data, response, error in
    if let error {
      result.withLock { $0 = .failure(error) }
    } else if let http = response as? HTTPURLResponse {
      let answer = (http.statusCode, http.lowercasedHeaders, data ?? Data())
      result.withLock { $0 = .success(answer) }
    }
    done.signal()
  }
  task.resume()
  if let limit {
    if done.wait(timeout: .now() + limit) == .timedOut {
      task.cancel()
      throw URLError(.timedOut)
    }
  } else {
    done.wait()
  }
  return try result.withLock { $0 }.get()
}

extension HTTPURLResponse {
  /// The headers, by lowercased name.
  var lowercasedHeaders: [String: String] {
    var headers: [String: String] = [:]
    for (k, v) in allHeaderFields { headers["\(k)".lowercased()] = "\(v)" }
    return headers
  }
}

/// Sends one POST of `body` as JSON and waits for the answer.
func postJSON(_ url: URL, headers: [String: String], body: JSON) throws -> (Int, [String: String], Data) {
  var req = URLRequest(url: url, timeoutInterval: 30)
  req.httpMethod = "POST"
  req.setValue("application/json", forHTTPHeaderField: "Content-Type")
  for (name, value) in headers { req.setValue(value, forHTTPHeaderField: name) }
  req.httpBody = Data(body.text.utf8)
  return try httpRequest(req)
}
