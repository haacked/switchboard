import Foundation
import SwitchboardCore

/// An authorization server on a port of its own, so on another origin than the `FakeMCP` that names it. It serves its
/// metadata, registration, authorize, and token endpoints. The authorize page answers 302 to the redirect URI, as for a
/// user who is already signed in. The token endpoint takes a code once, and only with the verifier, the client, and the
/// redirect URI that the authorize page saw. It takes a refresh token once and answers a new one. Every code and token
/// starts with `sbtest-`, and `secrets` lists them, so a test can search every output for them.
final class FakeOAuth: @unchecked Sendable {
  /// How the token endpoint answers in place of the usual answer.
  enum TokenAnswer {
    case http(status: Int, headers: [String: String] = [:], body: String = "")
    /// `invalid_grant`, whose `error_description` repeats the values of the request's form.
    case echo(status: Int)
  }

  private struct Code {
    var client: String
    var redirect: String
    var challenge: String
  }

  private let listener: LoopbackListener
  private let lock = NSLock()
  private var log: [HTTPMessage] = []
  /// The redirect URI of each client, or nil for a client that takes any port of 127.0.0.1.
  private var clients: [String: String?] = [:]
  private var codes: [String: Code] = [:]
  private var liveAccess: Set<String> = []
  /// The client of each refresh token that still works.
  private var liveRefresh: [String: String] = [:]
  private var issued: (codes: [String], access: [String], refresh: [String]) = ([], [], [])
  private var answer: TokenAnswer?
  private var lifetime = 3600
  private var answered = 0
  private var promises = true
  private var sends = true
  /// The port of the authorize page, or nil for the issuer's own.
  private var page: LoopbackListener?
  /// The page's port after the next metadata answer.
  private var nextPage: LoopbackListener?
  /// Every port that a page ever had. They stay open, so a later page never gets the port of an earlier one.
  private var pages: [LoopbackListener] = []
  /// It guards `isHolding`, and wakes the held token requests.
  private let gate = NSCondition()
  private var isHolding = false

  init() throws {
    listener = try LoopbackListener()
    listener.serve { [weak self] in self?.handle($0) }
  }

  /// Also the issuer.
  var origin: String { "http://127.0.0.1:\(listener.port)" }

  /// Knows the client without a registration, as one whose id a manifest holds.
  func allow(client: String) { lock.withLock { clients[client] = .some(nil) } }

  func takes(_ accessToken: String) -> Bool { lock.withLock { liveAccess.contains(accessToken) } }

  /// Ends every access token before its expiry. The refresh tokens still work.
  func revokeAccess() { lock.withLock { liveAccess = [] } }

  func revokeEverything() {
    lock.withLock {
      liveAccess = []
      liveRefresh = [:]
    }
  }

  /// Answers every later token request this way, or as usual for nil.
  var tokenAnswer: TokenAnswer? {
    get { lock.withLock { answer } }
    set { lock.withLock { answer = newValue } }
  }

  /// The `expires_in` of every later token.
  var expiresIn: Int {
    get { lock.withLock { lifetime } }
    set { lock.withLock { lifetime = newValue } }
  }

  /// Makes the token endpoint keep each request without an answer until `releaseTokens`, or for 30 seconds.
  func holdTokens() { gate.withLock { isHolding = true } }

  func releaseTokens() {
    gate.withLock {
      isHolding = false
      gate.broadcast()
    }
  }

  /// Whether the metadata promises that each callback names the issuer in `iss`.
  var promisesIssuer: Bool {
    get { lock.withLock { promises } }
    set { lock.withLock { promises = newValue } }
  }

  /// Whether the callback names the issuer in `iss`.
  var sendsIssuer: Bool {
    get { lock.withLock { sends } }
    set { lock.withLock { sends = newValue } }
  }

  /// Names the authorize page on a new port in every later metadata answer, or on the issuer's port again. Every port
  /// serves the same endpoints with the same codes and tokens.
  func servePage(onItsOwnPort: Bool) throws {
    let listener = onItsOwnPort ? try openPage() : nil
    lock.withLock { page = listener }
  }

  /// Moves the authorize page to a new port right after the next metadata answer, which still names the old one.
  func movePageAfterNextMetadata() throws {
    let listener = try openPage()
    lock.withLock { nextPage = listener }
  }

  private func openPage() throws -> LoopbackListener {
    let listener = try LoopbackListener()
    listener.serve { [weak self] in self?.handle($0) }
    lock.withLock { pages.append(listener) }
    return listener
  }

  /// The origin of the authorize page that the next metadata answer names.
  var pageOrigin: String { "http://127.0.0.1:\(lock.withLock { page?.port } ?? listener.port)" }

  /// The hosts that sbd asks about, or would ask about if they were not the same.
  var hosts: SignInHosts { SignInHosts(issuer: origin, page: pageOrigin, token: origin, registration: origin) }

  // MARK: What it saw

  var requests: [HTTPMessage] { lock.withLock { log } }
  var registrations: [JSON] { requests.filter { $0.route == "/register" }.compactMap(\.body) }
  private func grants(_ type: String) -> [[String: String]] {
    requests.filter { $0.route == "/token" }.map(\.form).filter { $0["grant_type"] == type }
  }
  var codeGrants: [[String: String]] { grants("authorization_code") }
  /// The refresh token of each refresh, oldest first.
  var refreshes: [String] { grants("refresh_token").map { $0["refresh_token"] ?? "" } }
  /// How many token requests got their whole answer.
  var tokenAnswers: Int { lock.withLock { answered } }

  /// The tokens that it gave, oldest first.
  var accessTokens: [String] { lock.withLock { issued.access } }
  var refreshTokens: [String] { lock.withLock { issued.refresh } }

  /// Every code, token, and verifier so far.
  var secrets: [String] {
    let verifiers = codeGrants.compactMap { $0["code_verifier"] }
    return lock.withLock { issued.codes + issued.access + issued.refresh } + verifiers
  }

  // MARK: Routes

  private typealias Reply = (status: Int, headers: [String: String], body: String)

  private func json(_ status: Int, _ body: JSON) -> Reply { (status, ["Content-Type": "application/json"], body.text) }

  private func refused(_ error: String, _ why: String) -> Reply {
    json(400, ["error": .string(error), "error_description": .string(why)])
  }

  private func route(_ request: HTTPMessage) -> Reply {
    switch (request.method, request.route) {
    case ("GET", "/.well-known/oauth-authorization-server"):
      let pageOrigin = pageOrigin
      lock.withLock {
        page = nextPage ?? page
        nextPage = nil
      }
      return json(
        200,
        [
          "issuer": .string(origin), "authorization_endpoint": .string("\(pageOrigin)/authorize"),
          "token_endpoint": .string("\(origin)/token"), "registration_endpoint": .string("\(origin)/register"),
          "code_challenge_methods_supported": ["S256"], "token_endpoint_auth_methods_supported": ["none"],
          "scopes_supported": ["tickets:read", "offline_access"],
          "authorization_response_iss_parameter_supported": .bool(promisesIssuer),
        ])
    case ("POST", "/register"):
      guard let redirect = request.body?["redirect_uris"]?.array?.first?.string else {
        return refused("invalid_redirect_uri", "no redirect_uris")
      }
      let id = "sbtest-client-\(UUID().uuidString)"
      lock.withLock { clients[id] = redirect }
      return json(
        201,
        [
          "client_id": .string(id), "redirect_uris": [.string(redirect)], "token_endpoint_auth_method": "none",
        ])
    case ("GET", "/authorize"): return authorize(request.query)
    case ("POST", "/token"): return token(request)
    default: return json(404, ["error": "not_found"])
    }
  }

  private func authorize(_ query: [String: String]) -> Reply {
    guard query["response_type"] == "code", query["code_challenge_method"] == "S256", query["resource"] != nil,
      let client = query["client_id"], let state = query["state"], let challenge = query["code_challenge"],
      let redirect = query["redirect_uri"], redirect.hasPrefix("http://127.0.0.1:"),
      var location = URLComponents(string: redirect),
      let registered = lock.withLock({ clients[client] }), registered == nil || registered == redirect
    else { return refused("invalid_request", "the authorize page can't take that") }
    let code = "sbtest-code-\(UUID().uuidString)"
    lock.withLock {
      codes[code] = Code(client: client, redirect: redirect, challenge: challenge)
      issued.codes.append(code)
    }
    location.queryItems = [
      URLQueryItem(name: "code", value: code), URLQueryItem(name: "state", value: state),
    ]
    if sendsIssuer { location.queryItems?.append(URLQueryItem(name: "iss", value: origin)) }
    return (302, ["Location": location.url?.absoluteString ?? redirect], "")
  }

  private func token(_ request: HTTPMessage) -> Reply {
    let form = request.form
    switch tokenAnswer {
    case .http(let status, let headers, let body): return (status, headers, body)
    case .echo(let status):
      let echo = form.values.sorted().joined(separator: " ")
      return json(status, ["error": "invalid_grant", "error_description": .string(echo)])
    case nil: break
    }
    guard form["resource"] != nil else { return refused("invalid_target", "no resource") }
    let client = form["client_id"] ?? ""
    switch form["grant_type"] {
    case "authorization_code":
      // The code goes also when the rest of the request is wrong.
      guard let code = lock.withLock({ codes.removeValue(forKey: form["code"] ?? "") }), code.client == client,
        code.redirect == form["redirect_uri"],
        FakeArgoCD.challenge(form["code_verifier"] ?? "") == code.challenge
      else { return refused("invalid_grant", "bad code") }
    case "refresh_token":
      guard lock.withLock({ liveRefresh.removeValue(forKey: form["refresh_token"] ?? "") }) == client else {
        return refused("invalid_grant", "the refresh token was used before or revoked")
      }
    default: return refused("unsupported_grant_type", "no such grant")
    }
    return json(200, issue(to: client))
  }

  private func issue(to client: String) -> JSON {
    let access = "sbtest-access-\(UUID().uuidString)"
    let refresh = "sbtest-refresh-\(UUID().uuidString)"
    return lock.withLock {
      liveAccess.insert(access)
      liveRefresh[refresh] = client
      issued.access.append(access)
      issued.refresh.append(refresh)
      return [
        "access_token": .string(access), "token_type": "Bearer", "refresh_token": .string(refresh),
        "expires_in": .number(Double(lifetime)),
      ]
    }
  }

  private func handle(_ client: Int32) {
    guard let request = HTTPMessage(from: client) else { return }
    lock.withLock { log.append(request) }
    let isToken = request.route == "/token"
    if isToken {
      let deadline = Date().addingTimeInterval(30)
      gate.withLock { while isHolding, gate.wait(until: deadline) {} }
    }
    let (status, headers, body) = route(request)
    HTTPMessage.respond(to: client, status, headers, body)
    if isToken { lock.withLock { answered += 1 } }
  }
}
