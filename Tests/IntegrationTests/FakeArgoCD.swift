import CryptoKit
import Foundation
import SwitchboardCore

/// ArgoCD and its OIDC IdP on 127.0.0.1 for one test. It serves ArgoCD's `/api/v1/settings` and
/// `/api/v1/session/userinfo`, and the IdP's discovery document, authorize page, and token endpoint under `/idp`, as
/// PostHog's `secrets` CLI sees them at Cognito. The authorize page answers 302 to the redirect URI with a new code
/// and the echoed state. The token endpoint takes a code once, and only with the verifier whose S256 challenge and the
/// redirect URI that the authorize page saw. It records every request and every code, verifier, and token, so a test
/// can search every output for them. Its tokens are distinctive: `sbtest-code-…`, `sbtest-refresh-…`, and id_tokens that are
/// real three-part JWTs with `exp` and `email` and a `sbtest-idtoken-…` signature.
final class FakeArgoCD: @unchecked Sendable {
  struct Request {
    var method: String
    /// The path and the query.
    var target: String
    /// The headers, by lowercased name.
    var headers: [String: String]
    var body: String

    var path: String { URLComponents(string: "http://x" + target)?.path ?? target }
    var query: [String: String] { Self.fields(URLComponents(string: "http://x" + target)?.queryItems ?? []) }
    var form: [String: String] {
      Self.fields(
        URLComponents(string: "http://x/?" + body.replacingOccurrences(of: "+", with: "%20"))?.queryItems ?? [])
    }

    private static func fields(_ items: [URLQueryItem]) -> [String: String] {
      Dictionary(items.map { ($0.name, $0.value ?? "") }) { first, _ in first }
    }
  }

  static let username = "sbtest-argocd-user"
  static let email = "sbtest-user@example.com"
  static let clientID = "fake-cli"

  private let fd: Int32
  let port: Int
  private let lock = NSLock()
  private var log: [Request] = []
  private var codes: [String: (challenge: String, redirect: String)] = [:]
  private var used: Set<String> = []
  private var liveRefresh: Set<String> = []
  private var codeList: [String] = []
  private var idTokenList: [String] = []
  private var refreshList: [String] = []
  private var verifierList: [String] = []
  private var wrong = false
  private var rejecting = false
  private var loginExp = 3600

  init() throws {
    let listener = socket(AF_INET, SOCK_STREAM, 0)
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_port = 0
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p in
        bind(listener, p, len) == 0 && listen(listener, 16) == 0 && getsockname(listener, p, &len) == 0
      }
    }
    guard bound else {
      close(listener)
      throw TestError(description: "can't listen on 127.0.0.1")
    }
    fd = listener
    port = Int(UInt16(bigEndian: addr.sin_port))
    // The thread holds the fake weakly, so deinit closes the socket, which ends the thread's accept.
    Thread.detachNewThread { [weak self] in
      while true {
        let client = accept(listener, nil, nil)
        if client < 0 {
          if errno == EINTR { continue }
          return
        }
        Thread.detachNewThread { [weak self] in
          defer { close(client) }
          self?.handle(client)
        }
      }
    }
  }

  deinit {
    close(fd)
  }

  private func locked<T>(_ body: () throws -> T) rethrows -> T { try lock.withLock(body) }

  /// The URL for config.json's `argocd.url`.
  var url: String { "http://127.0.0.1:\(port)" }
  var issuer: String { url + "/idp" }

  /// The authorize page sends a state that is not the login's.
  var wrongState: Bool {
    get { locked { wrong } }
    set { locked { wrong = newValue } }
  }

  /// Every later refresh grant gets 400 invalid_grant, with the refresh token echoed in a field that is not OAuth's.
  var rejectRefresh: Bool {
    get { locked { rejecting } }
    set { locked { rejecting = newValue } }
  }

  /// The life of the id_token that a code grant answers with. A refresh grant's id_token lives an hour.
  var loginExpSeconds: Int {
    get { locked { loginExp } }
    set { locked { loginExp = newValue } }
  }

  var requests: [Request] { locked { log } }
  var authorizeRequests: [[String: String]] { requests.filter { $0.path == "/idp/authorize" }.map(\.query) }
  var tokenRequests: [[String: String]] { requests.filter { $0.path == "/idp/token" }.map(\.form) }
  var codeGrants: [[String: String]] { tokenRequests.filter { $0["grant_type"] == "authorization_code" } }
  /// The refresh token of each refresh grant, in order.
  var refreshGrants: [String] {
    tokenRequests.filter { $0["grant_type"] == "refresh_token" }.map { $0["refresh_token"] ?? "" }
  }

  var issuedCodes: [String] { locked { codeList } }
  var issuedIDTokens: [String] { locked { idTokenList } }
  var issuedRefreshTokens: [String] { locked { refreshList } }
  var receivedVerifiers: [String] { locked { verifierList } }

  // MARK: Routes

  private func route(_ request: Request) -> (Int, [String: String], String) {
    switch (request.method, request.path) {
    case ("GET", "/api/v1/settings"):
      return json(
        200,
        [
          "url": .string(url),
          "oidcConfig": [
            "name": "Fake", "issuer": .string(issuer), "clientID": "fake-web", "cliClientID": .string(Self.clientID),
            "scopes": ["openid", "profile", "email"],
          ],
        ])
    case ("GET", "/idp/.well-known/openid-configuration"):
      return json(
        200,
        [
          "issuer": .string(issuer), "authorization_endpoint": .string(issuer + "/authorize"),
          "token_endpoint": .string(issuer + "/token"),
        ])
    case ("GET", "/idp/authorize"):
      return authorize(request.query)
    case ("POST", "/idp/token"):
      return token(request.form)
    case ("GET", "/api/v1/session/userinfo"):
      return userinfo(request.headers["authorization"])
    default:
      return json(404, ["error": "not found"])
    }
  }

  private func authorize(_ query: [String: String]) -> (Int, [String: String], String) {
    guard query["response_type"] == "code", query["code_challenge_method"] == "S256",
      query["client_id"] == Self.clientID,
      let challenge = query["code_challenge"], let state = query["state"], let redirect = query["redirect_uri"],
      var location = URLComponents(string: redirect)
    else { return json(400, ["error": "invalid_request"]) }
    let code = "sbtest-code-\(UUID().uuidString)"
    let sentState = locked { () -> String in
      codes[code] = (challenge, redirect)
      codeList.append(code)
      return wrong ? "sbtest-wrong-state" : state
    }
    location.queryItems = [URLQueryItem(name: "code", value: code), URLQueryItem(name: "state", value: sentState)]
    return (302, ["Location": location.url?.absoluteString ?? redirect], "")
  }

  private func token(_ form: [String: String]) -> (Int, [String: String], String) {
    switch form["grant_type"] {
    case "authorization_code":
      let verifier = form["code_verifier"] ?? ""
      let valid = locked { () -> Bool in
        verifierList.append(verifier)
        guard let code = form["code"], let issued = codes[code], !used.contains(code),
          form["client_id"] == Self.clientID, form["redirect_uri"] == issued.redirect,
          Self.challenge(verifier) == issued.challenge
        else { return false }
        used.insert(code)
        return true
      }
      guard valid else { return json(400, ["error": "invalid_grant", "error_description": "bad code"]) }
      return json(200, issue(expSeconds: loginExpSeconds, refresh: true))
    case "refresh_token":
      let sent = form["refresh_token"] ?? ""
      if rejectRefresh {
        return json(
          400, ["error": "invalid_grant", "error_description": "Refresh Token has been revoked", "echo": .string(sent)])
      }
      guard locked({ liveRefresh.contains(sent) }), form["client_id"] == Self.clientID else {
        return json(400, ["error": "invalid_grant", "error_description": "unknown refresh token"])
      }
      // Cognito sends no refresh_token on a refresh grant.
      return json(200, issue(expSeconds: 3600, refresh: false))
    default:
      return json(400, ["error": "unsupported_grant_type"])
    }
  }

  private func issue(expSeconds: Int, refresh: Bool) -> [String: JSON] {
    let n = UUID().uuidString
    let claims: [String: JSON] = [
      "exp": .number(Double(Int(Date().timeIntervalSince1970) + expSeconds)), "email": .string(Self.email),
      "sub": "sbtest-sub", "iss": .string(issuer),
    ]
    let id =
      "\(Self.base64URL(Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8))).\(Self.base64URL(Data(JSON.object(claims).text.utf8))).sbtest-idtoken-\(n)"
    var body: [String: JSON] = [
      "id_token": .string(id), "access_token": .string("sbtest-access-\(n)"), "token_type": "Bearer",
      "expires_in": 3600,
    ]
    let refreshToken = "sbtest-refresh-\(n)"
    locked {
      idTokenList.append(id)
      if refresh {
        liveRefresh.insert(refreshToken)
        refreshList.append(refreshToken)
      }
    }
    if refresh { body["refresh_token"] = .string(refreshToken) }
    return body
  }

  private func userinfo(_ authorization: String?) -> (Int, [String: String], String) {
    let tokens = locked { idTokenList }
    guard let authorization, authorization.hasPrefix("Bearer "), tokens.contains(String(authorization.dropFirst(7)))
    else { return json(401, ["loggedIn": false]) }
    return json(200, ["loggedIn": true, "username": .string(Self.username), "iss": "argocd"])
  }

  private func json(_ status: Int, _ body: [String: JSON]) -> (Int, [String: String], String) {
    (status, ["Content-Type": "application/json"], JSON.object(body).text)
  }

  static func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  /// The S256 challenge of the verifier, computed here rather than by the code under test.
  static func challenge(_ verifier: String) -> String { base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) }

  // MARK: HTTP

  private func handle(_ client: Int32) {
    guard let request = read(client) else { return }
    locked { log.append(request) }
    let (status, headers, body) = route(request)
    var head = "HTTP/1.1 \(status) Fake\r\n"
    for (name, value) in headers { head += "\(name): \(value)\r\n" }
    head += "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
    try? UnixSocket.write(client, Data((head + body).utf8))
  }

  private func read(_ client: Int32) -> Request? {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65536)
    let separator = Data("\r\n\r\n".utf8)
    var headerEnd: Range<Data.Index>?
    var headers: [String: String] = [:]
    var requestLine = ""
    var length = 0
    while true {
      let n = recv(client, &buffer, buffer.count, 0)
      if n <= 0 { return nil }
      data.append(buffer, count: n)
      if headerEnd == nil, let range = data.range(of: separator) {
        headerEnd = range
        let lines = String(decoding: data[..<range.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        requestLine = lines.first ?? ""
        for line in lines.dropFirst() {
          guard let colon = line.firstIndex(of: ":") else { continue }
          headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        length = Int(headers["content-length"] ?? "0") ?? 0
      }
      if let end = headerEnd, data.count - end.upperBound >= length { break }
    }
    let parts = requestLine.split(separator: " ").map(String.init)
    let body = headerEnd.map { String(decoding: data[$0.upperBound...], as: UTF8.self) } ?? ""
    return Request(
      method: parts.first ?? "", target: parts.count > 1 ? parts[1] : "", headers: headers, body: body)
  }
}
