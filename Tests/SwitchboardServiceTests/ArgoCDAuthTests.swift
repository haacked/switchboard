import Foundation
import Testing
import os

@testable import SwitchboardCore
@testable import SwitchboardService

/// No request leaves the process, because the transport is a fake. The port is still one that nothing listens on.
private let argoURL = "http://127.0.0.1:9"
private let issuer = argoURL + "/idp"
private let email = "sbtest-user@example.com"

private func base64URL(_ data: Data) -> String {
  data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    .replacingOccurrences(of: "=", with: "")
}

/// A three-part JWT. The signature part holds the distinctive text, so a search for the whole token finds only a leak.
private func jwt(_ claims: [String: JSON], signature: String) -> String {
  "\(base64URL(Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8))).\(base64URL(Data(JSON.object(claims).text.utf8))).\(signature)"
}

/// ArgoCD's settings and userinfo and its IdP's discovery and token endpoints, as ArgoCDAuth's transport sees them,
/// and the browser that the opener drives. It records every request. Codes are single-use and bound to the challenge
/// and redirect URI of the authorize URL that issued them, so a login that sends the wrong verifier fails here as it
/// would at Cognito.
final class FakeArgoIdP: @unchecked Sendable {
  enum Refresh: String, Sendable {
    /// A new id_token and no refresh_token, as Cognito answers.
    case ok
    /// A new id_token and a new refresh_token.
    case rotate
    /// 400 invalid_grant, with the refresh token echoed in a field that sbd must not show.
    case reject
    /// 503, with the refresh token echoed.
    case serverError
    /// The request throws, as URLSession does when nothing listens.
    case unreachable
  }

  struct Sent {
    var method: String
    var url: String
    var authorization: String?
    var form: [String: String]
  }

  private let lock = NSLock()
  private var clockMs: Int64 = 1_800_000_000_000
  private var log: [Sent] = []
  private var codes: [String: (challenge: String, redirect: String)] = [:]
  private var used: Set<String> = []
  private var liveRefresh: Set<String> = []
  private var codeList: [String] = []
  private var idTokenList: [String] = []
  private var refreshList: [String] = []
  private var verifierList: [String] = []
  private var refreshMode = Refresh.ok
  private var fixed: [String: JSON]?
  private var userName: String? = "sbtest-argocd-user"
  private var refreshDelay: TimeInterval = 0
  /// The life of every id_token that the fake issues.
  private let expSeconds: Int64 = 3600

  private func locked<T>(_ body: () throws -> T) rethrows -> T { try lock.withLock(body) }

  var nowMs: Int64 { locked { clockMs } }
  func advance(seconds: Int64) { locked { clockMs += seconds * 1000 } }

  var refresh: Refresh {
    get { locked { refreshMode } }
    set { locked { refreshMode = newValue } }
  }

  /// The userinfo's `username`, or nil to leave it out.
  var username: String? {
    get { locked { userName } }
    set { locked { userName = newValue } }
  }

  private var userinfoAnswer: (status: Int, body: [String: JSON])?

  /// Every userinfo request gets this answer, whatever its token.
  var userinfoOverride: (status: Int, body: [String: JSON])? {
    get { locked { userinfoAnswer } }
    set { locked { userinfoAnswer = newValue } }
  }

  /// How long a refresh grant takes to answer.
  var delay: TimeInterval {
    get { locked { refreshDelay } }
    set { locked { refreshDelay = newValue } }
  }

  /// Every later grant answers with these fields, and the IdP accepts the tokens they hold.
  var tokenFields: [String: JSON]? {
    get { locked { fixed } }
    set { locked { fixed = newValue } }
  }

  var requests: [Sent] { locked { log } }
  var codeGrants: [Sent] { requests.filter { $0.form["grant_type"] == "authorization_code" } }
  /// The refresh token of each refresh grant, in order.
  var refreshGrants: [String] {
    requests.filter { $0.form["grant_type"] == "refresh_token" }.map { $0.form["refresh_token"] ?? "" }
  }
  var discoveryGets: Int { requests.filter { $0.url.hasSuffix("/.well-known/openid-configuration") }.count }
  var settingsGets: Int { requests.filter { $0.url.hasSuffix("/api/v1/settings") }.count }

  var issuedCodes: [String] { locked { codeList } }
  var issuedIDTokens: [String] { locked { idTokenList } }
  var issuedRefreshTokens: [String] { locked { refreshList } }
  var receivedVerifiers: [String] { locked { verifierList } }

  /// Takes the refresh token in a grant, as a token that an earlier sbd stored.
  func accept(refreshToken: String) { locked { _ = liveRefresh.insert(refreshToken) } }

  // MARK: The browser

  /// Plays the IdP's authorize page: it records the challenge and the redirect, issues a code, and answers the
  /// callback URL that the browser would go to.
  func authorize(_ url: String) throws -> URL {
    let items = URLComponents(string: url)?.queryItems ?? []
    func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
    guard let state = value("state"), let redirect = value("redirect_uri"), let challenge = value("code_challenge"),
      var callback = URLComponents(string: redirect)
    else { throw APIError("the authorize URL lacks state, redirect_uri, or code_challenge") }
    let code = "sbtest-code-\(UUID().uuidString)"
    locked {
      codes[code] = (challenge, redirect)
      codeList.append(code)
    }
    callback.queryItems = [URLQueryItem(name: "code", value: code), URLQueryItem(name: "state", value: state)]
    guard let url = callback.url else { throw APIError("the redirect_uri is not a URL") }
    return url
  }

  /// The opener of a browser that logs in at once: it fetches the callback before it returns.
  func browse(_ url: String) throws {
    _ = try httpRequest(URLRequest(url: try authorize(url), timeoutInterval: 5), limit: 5)
  }

  // MARK: The transport

  func send(_ request: URLRequest) throws -> (Int, [String: String], Data) {
    let sent = Sent(
      method: request.httpMethod ?? "GET", url: request.url?.absoluteString ?? "",
      authorization: request.value(forHTTPHeaderField: "Authorization"), form: Self.form(request.httpBody))
    locked { log.append(sent) }
    guard request.url?.host == "127.0.0.1", request.url?.port == 9 else { return answer(404, ["error": "not here"]) }
    switch request.url?.path ?? "" {
    case "/api/v1/settings":
      return answer(
        200,
        [
          "url": .string(argoURL),
          "oidcConfig": [
            "name": "Fake", "issuer": .string(issuer), "clientID": "fake-web", "cliClientID": "fake-cli",
          ],
        ])
    case "/idp/.well-known/openid-configuration":
      return answer(
        200,
        [
          "issuer": .string(issuer), "authorization_endpoint": .string(issuer + "/authorize"),
          "token_endpoint": .string(issuer + "/token"),
        ])
    case "/idp/token":
      return try token(sent.form)
    case "/api/v1/session/userinfo":
      return userinfo(sent.authorization)
    default:
      return answer(404, ["error": "not found"])
    }
  }

  private func token(_ form: [String: String]) throws -> (Int, [String: String], Data) {
    switch form["grant_type"] {
    case "authorization_code":
      let verifier = form["code_verifier"] ?? ""
      let valid = locked { () -> Bool in
        verifierList.append(verifier)
        guard let code = form["code"], let issued = codes[code], !used.contains(code), form["client_id"] == "fake-cli",
          form["redirect_uri"] == issued.redirect, OAuthPKCE.challenge(for: verifier) == issued.challenge
        else { return false }
        used.insert(code)
        return true
      }
      guard valid else { return answer(400, ["error": "invalid_grant", "error_description": "bad code"]) }
      return answer(200, issue(rotate: true))
    case "refresh_token":
      let sent = form["refresh_token"] ?? ""
      let (mode, wait) = locked { (refreshMode, refreshDelay) }
      if wait > 0 { Thread.sleep(forTimeInterval: wait) }
      switch mode {
      case .unreachable:
        throw URLError(.cannotConnectToHost)
      case .serverError:
        return answer(503, ["error": "temporarily_unavailable", "echo": .string(sent)])
      case .reject:
        return answer(
          400, ["error": "invalid_grant", "error_description": "Refresh Token has been revoked", "echo": .string(sent)])
      case .ok, .rotate:
        guard locked({ liveRefresh.contains(sent) }) else {
          return answer(400, ["error": "invalid_grant", "error_description": "unknown refresh token"])
        }
        return answer(200, issue(rotate: mode == .rotate))
      }
    default:
      return answer(400, ["error": "unsupported_grant_type"])
    }
  }

  private func issue(rotate: Bool) -> [String: JSON] {
    locked {
      if let fixed {
        if let id = fixed["id_token"]?.string { idTokenList.append(id) }
        if let refresh = fixed["refresh_token"]?.string {
          liveRefresh.insert(refresh)
          refreshList.append(refresh)
        }
        return fixed
      }
      let n = UUID().uuidString
      let id = jwt(
        ["exp": .number(Double(clockMs / 1000 + expSeconds)), "email": .string(email), "sub": "sbtest-sub"],
        signature: "sbtest-idtoken-\(n)")
      idTokenList.append(id)
      var body: [String: JSON] = [
        "id_token": .string(id), "access_token": .string("sbtest-access-\(n)"), "token_type": "Bearer",
        "expires_in": 3600,
      ]
      if rotate {
        let refresh = "sbtest-refresh-\(n)"
        liveRefresh.insert(refresh)
        refreshList.append(refresh)
        body["refresh_token"] = .string(refresh)
      }
      return body
    }
  }

  private func userinfo(_ authorization: String?) -> (Int, [String: String], Data) {
    let (tokens, name, override) = locked { (idTokenList, userName, userinfoAnswer) }
    if let override { return answer(override.status, override.body) }
    guard let authorization, authorization.hasPrefix("Bearer "), tokens.contains(String(authorization.dropFirst(7)))
    else { return answer(401, ["loggedIn": false]) }
    var body: [String: JSON] = ["loggedIn": true, "iss": "argocd"]
    body["username"] = name.map(JSON.string)
    return answer(200, body)
  }

  private func answer(_ status: Int, _ body: [String: JSON]) -> (Int, [String: String], Data) {
    (status, ["content-type": "application/json"], Data(JSON.object(body).text.utf8))
  }

  static func form(_ body: Data?) -> [String: String] {
    guard let body else { return [:] }
    var fields: [String: String] = [:]
    for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
      let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
      let value = parts.count > 1 ? parts[1] : ""
      fields[parts[0].removingPercentEncoding ?? parts[0]] =
        value.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? value
    }
    return fields
  }
}

/// The Keychain in memory, by account.
final class MemoryKeychain: ArgoCDKeychain, @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String: String] = [:]
  private var writeLog: [String] = []
  private var failing = false

  func read(account: String) throws -> String? { lock.withLock { items[account] } }

  func write(account: String, value: String) throws {
    try lock.withLock {
      if failing { throw APIError("security exited with status 45") }
      items[account] = value
      writeLog.append(value)
    }
  }

  func failWrites() { lock.withLock { failing = true } }
  func item(_ account: String) -> String? { lock.withLock { items[account] } }
  func stored(_ account: String) -> ArgoCDStoredLogin? { item(account).flatMap(ArgoCDStoredLogin.decode) }
  func seed(_ account: String, _ login: ArgoCDStoredLogin) throws {
    try lock.withLock { items[account] = try login.encoded() }
  }
  /// Every value written, oldest first.
  var writes: [String] { lock.withLock { writeLog } }
}

final class LogLines: @unchecked Sendable {
  private let lock = NSLock()
  private var all: [String] = []
  func append(_ line: String) { lock.withLock { all.append(line) } }
  var lines: [String] { lock.withLock { all } }
}

/// One fake ArgoCD and Keychain, and the ArgoCDAuths that share them, as an sbd and the sbd after a restart would.
private struct Bench {
  let idp = FakeArgoIdP()
  let keychain = MemoryKeychain()
  let logs = LogLines()
  let settings: ArgoCDSettings

  init(timeoutSeconds: Int = 10) throws {
    var s = ArgoCDSettings()
    s.url = argoURL
    s.callbackPort = try #require(LocalPort.free())
    s.loginTimeoutSeconds = timeoutSeconds
    // Neither runs: the keychain and the opener are fakes.
    s.security = "/usr/bin/false"
    s.open = "/usr/bin/false"
    settings = s
  }

  var account: String { settings.keychainAccount }

  /// An ArgoCDAuth with the fakes. The opener logs in at once unless the test gives another.
  func auth(open: ((String) throws -> Void)? = nil) -> ArgoCDAuth {
    let idp = idp
    return ArgoCDAuth(
      settings: settings, transport: idp.send, keychain: keychain, open: open ?? idp.browse, nowMs: { idp.nowMs },
      log: logs.append)
  }

  /// A Keychain item that an earlier sbd stored, whose refresh token the IdP takes.
  func seed(_ refreshToken: String = "sbtest-refresh-seeded", user: String? = nil) throws {
    idp.accept(refreshToken: refreshToken)
    try keychain.seed(account, ArgoCDStoredLogin(refreshToken: refreshToken, user: user, loggedInAtMs: idp.nowMs))
  }
}

@discardableResult
private func login(_ auth: ArgoCDAuth) throws -> ArgoCDStatus {
  try auth.waitForLogin(id: try auth.startLogin().id)
}

private enum Failure: String {
  case loggedOut, expired, unreachable, other
}

private func failure(_ error: any Error) -> Failure {
  switch error as? ArgoCDError {
  case .loggedOut?: return .loggedOut
  case .expired?: return .expired
  case .unreachable?: return .unreachable
  case nil: return .other
  }
}

private func failure(_ body: () throws -> Any) -> Failure? {
  do {
    _ = try body()
    return nil
  } catch {
    return failure(error)
  }
}

/// A `waitForLogin` on a global queue, for a login that another start replaces.
private final class BackgroundWait: @unchecked Sendable {
  private let lock = NSLock()
  private var outcome: Result<ArgoCDStatus, Error>?
  private let done = DispatchSemaphore(value: 0)

  init(_ auth: ArgoCDAuth, _ id: String) {
    DispatchQueue.global().async { [self] in
      let result = Result { try auth.waitForLogin(id: id) }
      lock.withLock { outcome = result }
      done.signal()
    }
  }

  func result(within seconds: Double) -> Result<ArgoCDStatus, Error>? {
    guard done.wait(timeout: .now() + seconds) == .success else { return nil }
    return lock.withLock { outcome }
  }
}

// MARK: - Login

/// sbd's ArgoCD login, refresh, and status against a fake ArgoCD and IdP, with the Keychain in memory.
@Suite struct ArgoCDAuthTests {}

extension ArgoCDAuthTests {
  @Suite struct ArgoCDAuthLoginTests {
    @Test func aLoginEndsLoggedIn() throws {
      let b = try Bench()

      let status = try login(b.auth())

      #expect(status.state == .loggedIn)
      #expect(status.url == argoURL)
    }

    /// A login whose token exchange ends after a newer login saved fails and leaves the newer login in place.
    @Test func aReplacedLoginThatFinishesLateKeepsTheNewerLogin() throws {
      let b = try Bench()
      let idp = b.idp
      let entered = DispatchSemaphore(value: 0)
      let release = DispatchSemaphore(value: 0)
      let codeGrants = OSAllocatedUnfairLock(initialState: 0)
      let auth = ArgoCDAuth(
        settings: b.settings,
        transport: { request in
          if FakeArgoIdP.form(request.httpBody)["grant_type"] == "authorization_code",
            codeGrants.withLock({ n in
              n += 1
              return n == 1
            })
          {
            entered.signal()
            release.wait()
          }
          return try idp.send(request)
        }, keychain: b.keychain, open: idp.browse, nowMs: { idp.nowMs }, log: b.logs.append)
      let first = BackgroundWait(auth, try auth.startLogin().id)
      try #require(entered.wait(timeout: .now() + 5) == .success)

      try login(auth)
      release.signal()

      let outcome = try #require(first.result(within: 5))
      #expect { try outcome.get() } throws: { "\($0)".contains("replaced") }
      #expect(b.keychain.stored(b.account)?.refreshToken == b.idp.issuedRefreshTokens.first)
    }

    /// A refused refresh drops the cached OIDC settings, so the next login reads ArgoCD's client again.
    @Test func aLoginAfterARefusedRefreshReadsTheSettingsAgain() throws {
      let b = try Bench()
      try b.seed()
      b.idp.refresh = .reject
      let auth = b.auth()
      #expect(auth.status().state == .expired)

      try login(auth)

      #expect(b.idp.settingsGets == 2)
    }

    @Test func aLoginStoresTheIssuedRefreshTokenUnderTheURLsHost() throws {
      let b = try Bench()

      try login(b.auth())

      #expect(b.keychain.stored("127.0.0.1:9")?.refreshToken == b.idp.issuedRefreshTokens.last)
    }

    @Test func aLoginSendsTheVerifierOfItsChallengeAndItsRedirect() throws {
      let b = try Bench()

      try login(b.auth())

      let grant = try #require(b.idp.codeGrants.first)
      #expect(grant.form["redirect_uri"] == "http://127.0.0.1:\(b.settings.callbackPort)/callback")
      #expect(grant.form["client_id"] == "fake-cli")
      #expect(b.idp.issuedIDTokens.count == 1)
    }

    @Test func theStartAnswerNamesTheAuthorizeURLAndTheTimeout() throws {
      let b = try Bench(timeoutSeconds: 7)

      let start = try b.auth(open: { _ in }).startLogin()

      #expect(start.url.hasPrefix(issuer + "/authorize?"))
      #expect(start.timeoutSeconds == 7)
      #expect(start.opened)
      #expect(start.openError == nil)
    }

    /// The listener binds before the opener runs, so a browser that comes back at once finds it.
    @Test func theOpenerRunsAfterTheListenerBinds() throws {
      let b = try Bench()
      let port = b.settings.callbackPort
      let bound = LockedFlag()

      _ = try b.auth(open: { _ in bound.set(LocalPort.accepts(port)) }).startLogin()

      #expect(bound.value)
    }

    @Test func keychainWriteFailureFailsLogin() throws {
      let b = try Bench()
      b.keychain.failWrites()

      #expect { try login(b.auth()) } throws: { "\($0)".contains("security exited with status 45") }
    }

    /// No in-memory fallback when the Keychain write fails.
    @Test func aFailedKeychainWriteLeavesNoSession() throws {
      let b = try Bench()
      b.keychain.failWrites()
      let auth = b.auth()
      _ = try? login(auth)

      #expect(failure { try auth.token() } == .loggedOut)
    }

    @Test func aLoginWithoutARefreshTokenFails() throws {
      let b = try Bench()
      b.idp.tokenFields = ["id_token": .string(jwt(["email": .string(email)], signature: "sbtest-idtoken-norefresh"))]

      #expect {
        try login(b.auth())
      } throws: {
        "\($0)".contains("the IdP sent no refresh token, so the login can't outlast the id_token")
      }
    }

    @Test func openFailureKeepsLoginWaiting() throws {
      let b = try Bench()
      let auth = b.auth(open: { _ in throw APIError("sbtest no browser here") })

      let start = try auth.startLogin()
      try b.idp.browse(start.url)
      let status = try auth.waitForLogin(id: start.id)

      #expect(!start.opened)
      #expect(start.openError?.contains("sbtest no browser here") == true)
      #expect(status.state == .loggedIn)
    }

    /// A start while a login waits releases the port and binds it again at once.
    @Test func aSecondStartRightAfterTheFirstBindsThePort() throws {
      let b = try Bench()
      let auth = b.auth(open: { _ in })
      _ = try auth.startLogin()

      let second = try auth.startLogin()

      #expect(second.opened)
    }

    @Test func newStartReplacesPendingLogin() throws {
      let b = try Bench()
      let auth = b.auth(open: { _ in })
      let first = try auth.startLogin()
      let wait = BackgroundWait(auth, first.id)
      // The first wait gets time to start, as sb sends it right after the start answer.
      Thread.sleep(forTimeInterval: 0.5)

      _ = try auth.startLogin()

      let outcome = try #require(wait.result(within: 10))
      #expect(throws: (any Error).self) { try outcome.get() }
      if case .failure(let error) = outcome {
        #expect("\(error)".contains("a newer sb argocd login replaced this one"))
      }
    }

    @Test func theNewLoginFinishesAfterAReplace() throws {
      let b = try Bench()
      let auth = b.auth(open: { _ in })
      _ = try auth.startLogin()
      let second = try auth.startLogin()

      try b.idp.browse(second.url)
      let status = try auth.waitForLogin(id: second.id)

      #expect(status.state == .loggedIn)
    }

    /// The state of a replaced login matches no login that sbd still waits on, so its code never reaches the
    /// token endpoint.
    @Test func replacedLoginStateIsRefused() throws {
      let b = try Bench()
      let auth = b.auth(open: { _ in })
      let first = try auth.startLogin()
      let second = try auth.startLogin()

      _ = try? httpRequest(URLRequest(url: try b.idp.authorize(first.url), timeoutInterval: 5), limit: 5)

      #expect(throws: (any Error).self) { try auth.waitForLogin(id: second.id) }
      #expect(b.idp.codeGrants.isEmpty)
      #expect(b.keychain.item(b.account) == nil)
    }
  }
}

// MARK: - Tokens

extension ArgoCDAuthTests {
  @Suite struct ArgoCDAuthTokenTests {
    @Test func tokenReturnsCachedSession() throws {
      let b = try Bench()
      let auth = b.auth()
      try login(auth)

      let first = try auth.token()
      let second = try auth.token()

      #expect(first == b.idp.issuedIDTokens.last)
      #expect(second == first)
      #expect(b.idp.refreshGrants.isEmpty)
    }

    @Test func tokenKeepsTheSessionWithMoreThan60SecondsLeft() throws {
      let b = try Bench()
      let auth = b.auth()
      try login(auth)
      b.idp.advance(seconds: 3600 - 61)

      _ = try auth.token()

      #expect(b.idp.refreshGrants.isEmpty)
    }

    @Test func tokenRefreshesNearExpiry() throws {
      let b = try Bench()
      let auth = b.auth()
      try login(auth)
      let loginRefresh = try #require(b.idp.issuedRefreshTokens.last)
      let loginToken = b.idp.issuedIDTokens.last
      b.idp.advance(seconds: 3600 - 59)

      let token = try auth.token()

      #expect(b.idp.refreshGrants == [loginRefresh])
      #expect(token != loginToken)
      #expect(token == b.idp.issuedIDTokens.last)
    }

    /// The id_token lives only in memory, so an sbd restart costs one refresh.
    @Test func tokenAfterRestartRefreshesFromKeychain() throws {
      let b = try Bench()
      try login(b.auth())
      let loginRefresh = try #require(b.idp.issuedRefreshTokens.last)

      let token = try b.auth().token()

      #expect(b.idp.refreshGrants == [loginRefresh])
      #expect(token == b.idp.issuedIDTokens.last)
    }

    @Test func refreshKeepsTheStoredTokenWhenTheIdPSendsNone() throws {
      let b = try Bench()
      try b.seed()

      _ = try b.auth().token()

      #expect(b.keychain.stored(b.account)?.refreshToken == "sbtest-refresh-seeded")
    }

    @Test func refreshStoresARotatedToken() throws {
      let b = try Bench()
      try b.seed()
      b.idp.refresh = .rotate

      _ = try b.auth().token()

      #expect(b.keychain.stored(b.account)?.refreshToken == b.idp.issuedRefreshTokens.last)
      #expect(b.idp.issuedRefreshTokens.last != nil)
    }

    /// A rotated token goes to the next refresh, not the one that the IdP replaced.
    @Test func theRefreshAfterARotationSendsTheRotatedToken() throws {
      let b = try Bench()
      try b.seed()
      b.idp.refresh = .rotate
      let auth = b.auth()
      _ = try auth.token()
      let rotated = try #require(b.idp.issuedRefreshTokens.last)
      b.idp.advance(seconds: 3600)

      _ = try auth.token()

      #expect(b.idp.refreshGrants == ["sbtest-refresh-seeded", rotated])
    }

    @Test func refreshRejectedIsLoginNeeded() throws {
      let b = try Bench()
      try b.seed()
      b.idp.refresh = .reject

      #expect(failure { try b.auth().token() } == .expired)
    }

    /// The next login overwrites the item with `-U`, so a rejected refresh leaves it.
    @Test func aRejectedRefreshKeepsTheKeychainItem() throws {
      let b = try Bench()
      try b.seed()
      let before = b.keychain.item(b.account)
      b.idp.refresh = .reject

      _ = try? b.auth().token()

      #expect(b.keychain.item(b.account) == before)
    }

    @Test(arguments: [FakeArgoIdP.Refresh.serverError, .unreachable])
    func refreshServerErrorIsTransient(_ mode: FakeArgoIdP.Refresh) throws {
      let b = try Bench()
      try b.seed()
      b.idp.refresh = mode

      #expect(failure { try b.auth().token() } == .unreachable)
    }

    @Test func noStoredLoginIsLoginNeeded() throws {
      let b = try Bench()

      #expect(failure { try b.auth().token() } == .loggedOut)
    }

    /// An item that isn't a stored login needs a new login, not a crash or a retry.
    @Test func anUnreadableItemNeedsALogin() throws {
      let b = try Bench()
      try b.keychain.write(account: b.account, value: "bm90IGEgbG9naW4=")

      #expect(failure { try b.auth().token() } == .expired)
    }

    /// Two callers near expiry share one refresh, and the second sees the first one's session.
    @Test func concurrentTokenCallsRefreshOnce() throws {
      let b = try Bench()
      try b.seed()
      b.idp.delay = 0.3
      let auth = b.auth()
      let tokens = LockedList()

      DispatchQueue.concurrentPerform(iterations: 2) { _ in
        tokens.append((try? auth.token()) ?? "failed")
      }

      #expect(b.idp.refreshGrants.count == 1)
      #expect(tokens.values.count == 2)
      #expect(Set(tokens.values) == [b.idp.issuedIDTokens.last ?? "none"])
    }

    @Test func discoveryIsCachedAcrossRefreshes() throws {
      let b = try Bench()
      let auth = b.auth()
      try login(auth)
      b.idp.advance(seconds: 3600)

      _ = try auth.token()

      #expect(b.idp.discoveryGets == 1)
      #expect(b.idp.settingsGets == 1)
    }

    @Test(arguments: [FakeArgoIdP.Refresh.serverError, .unreachable])
    func discoveryRefetchedAfterTokenEndpointFailure(_ mode: FakeArgoIdP.Refresh) throws {
      let b = try Bench()
      let auth = b.auth()
      try login(auth)
      b.idp.advance(seconds: 3600)
      b.idp.refresh = mode
      _ = try? auth.token()
      b.idp.refresh = .ok

      _ = try auth.token()

      #expect(b.idp.discoveryGets == 2)
    }
  }
}

// MARK: - Status

extension ArgoCDAuthTests {
  @Suite struct ArgoCDAuthStatusTests {
    @Test func statusNamesTheUserinfoUsername() throws {
      let b = try Bench()
      let auth = b.auth()
      try login(auth)

      let status = auth.status()

      #expect(status.state == .loggedIn)
      #expect(status.user == "sbtest-argocd-user")
    }

    @Test func statusFallsBackToTheIDTokensEmail() throws {
      let b = try Bench()
      b.idp.username = nil
      let auth = b.auth()
      try login(auth)

      #expect(auth.status().user == email)
    }

    @Test func statusWithoutALoginIsLoggedOut() throws {
      let b = try Bench()

      #expect(b.auth().status().state == .loggedOut)
    }

    @Test(arguments: [401, 200])
    func statusWhenArgoCDRefusesTheIDTokenIsExpired(_ code: Int) throws {
      let b = try Bench()
      let auth = b.auth()
      try login(auth)
      b.idp.userinfoOverride = (code, ["loggedIn": .bool(false)])

      let status = auth.status()

      #expect(status.state == .expired)
      #expect(status.message == "ArgoCD refused the id_token")
    }

    @Test func statusWhenArgoCDAnswers503IsUnreachable() throws {
      let b = try Bench()
      let auth = b.auth()
      try login(auth)
      b.idp.userinfoOverride = (503, [:])

      let status = auth.status()

      #expect(status.state == .unreachable)
      #expect(status.message == "ArgoCD answered 503")
    }

    /// A 2xx userinfo answer counts as a login only when it says loggedIn true.
    @Test func statusWhenUserinfoDoesNotSayLoggedInIsUnreachable() throws {
      let b = try Bench()
      let auth = b.auth()
      try login(auth)

      for body: [String: JSON] in [[:], ["username": "sbtest-user"], ["loggedIn": "yes"]] {
        b.idp.userinfoOverride = (200, body)
        let status = auth.status()

        #expect(status.state == .unreachable)
        #expect(status.message == "ArgoCD's userinfo answer doesn't say whether it takes the id_token")
      }
    }

    @Test func statusAfterARejectedRefreshIsExpired() throws {
      let b = try Bench()
      try b.seed()
      b.idp.refresh = .reject

      #expect(b.auth().status().state == .expired)
    }

    @Test func statusWhenTheIdPCantBeReachedIsUnreachable() throws {
      let b = try Bench()
      try b.seed()
      b.idp.refresh = .unreachable

      #expect(b.auth().status().state == .unreachable)
    }

    /// The id_token goes only to the configured ArgoCD URL's userinfo, never to the IdP.
    @Test func theIDTokenGoesOnlyToArgoCD() throws {
      let b = try Bench()
      let auth = b.auth()
      try login(auth)
      b.idp.advance(seconds: 3600)
      _ = auth.status()

      let ids = b.idp.issuedIDTokens
      let carriers = b.idp.requests.filter { sent in
        ids.contains { sent.authorization?.contains($0) == true || sent.form.values.contains($0) }
      }

      #expect(!carriers.isEmpty)
      #expect(carriers.allSatisfy { $0.url == argoURL + "/api/v1/session/userinfo" })
    }
  }
}

// MARK: - Parity

/// One token response shape, which a login and a refresh both get.
struct ArgoCDTokenShape: Sendable, CustomTestStringConvertible {
  var testDescription: String
  var exp: Bool
  var expiresIn: JSON?
  var refreshToken: String?

  func fields(nowMs: Int64) -> [String: JSON] {
    var claims: [String: JSON] = ["email": .string(email)]
    if exp { claims["exp"] = .number(Double(nowMs / 1000 + 28_800)) }
    var f: [String: JSON] = [
      "id_token": .string(jwt(claims, signature: "sbtest-idtoken-shape")), "token_type": "Bearer",
    ]
    f["expires_in"] = expiresIn
    f["refresh_token"] = refreshToken.map(JSON.string)
    return f
  }

  static func all(refreshToken: String?) -> [ArgoCDTokenShape] {
    let expiresIns: [(String, JSON?)] = [("1800", 1800), ("0", 0), ("null", .null), ("missing", nil), ("text", "1800")]
    let refresh = refreshToken == nil ? "noRefresh" : "rotated"
    var shapes: [ArgoCDTokenShape] = []
    for exp in [true, false] {
      for (name, expiresIn) in expiresIns {
        shapes.append(
          ArgoCDTokenShape(
            testDescription: "\(exp ? "exp" : "noExp") expiresIn=\(name) \(refresh)", exp: exp, expiresIn: expiresIn,
            refreshToken: refreshToken))
      }
    }
    return shapes
  }
}

extension ArgoCDAuthTests {
  @Suite struct ArgoCDAuthParityTests {
    /// The login path and the refresh path, run for real, leave the same refresh token in the Keychain and
    /// the same expiry in memory.
    @Test(arguments: ArgoCDTokenShape.all(refreshToken: "sbtest-refresh-shape"))
    func loginAndRefreshStoreTheSameLogin(_ shape: ArgoCDTokenShape) throws {
      let viaLogin = try Bench()
      viaLogin.idp.tokenFields = shape.fields(nowMs: viaLogin.idp.nowMs)
      let viaRefresh = try Bench()
      viaRefresh.idp.tokenFields = shape.fields(nowMs: viaRefresh.idp.nowMs)
      try viaRefresh.seed()

      let loggedIn = try login(viaLogin.auth())
      let refreshed = viaRefresh.auth().status()

      #expect(refreshed.state == .loggedIn)
      #expect(loggedIn.expiresAtMs != nil)
      #expect(refreshed.expiresAtMs == loggedIn.expiresAtMs)
      #expect(viaLogin.keychain.stored(viaLogin.account)?.refreshToken == "sbtest-refresh-shape")
      #expect(viaRefresh.keychain.stored(viaRefresh.account)?.refreshToken == "sbtest-refresh-shape")
      #expect(viaRefresh.keychain.stored(viaRefresh.account)?.user == viaLogin.keychain.stored(viaLogin.account)?.user)
    }

    /// A login with no refresh token fails, and a refresh with none keeps the token it sent.
    @Test(arguments: ArgoCDTokenShape.all(refreshToken: nil))
    func aShapeWithoutARefreshTokenFailsTheLoginAndKeepsTheStoredToken(_ shape: ArgoCDTokenShape) throws {
      let viaLogin = try Bench()
      viaLogin.idp.tokenFields = shape.fields(nowMs: viaLogin.idp.nowMs)
      let viaRefresh = try Bench()
      viaRefresh.idp.tokenFields = shape.fields(nowMs: viaRefresh.idp.nowMs)
      try viaRefresh.seed()

      let loginFailed = (try? login(viaLogin.auth())) == nil
      let refreshed = viaRefresh.auth().status()

      #expect(loginFailed)
      #expect(viaLogin.keychain.item(viaLogin.account) == nil)
      #expect(refreshed.state == .loggedIn)
      #expect(viaRefresh.keychain.stored(viaRefresh.account)?.refreshToken == "sbtest-refresh-seeded")
    }
  }
}

// MARK: - Secrets

extension ArgoCDAuthTests {
  @Suite struct ArgoCDAuthSecretTests {
    /// No log line, error, or status holds a code, a verifier, an id_token, a refresh token, or a value written
    /// to the Keychain. The fake echoes the refresh token in its error bodies.
    @Test func noSecretInLogLinesErrorsOrStatuses() throws {
      let b = try Bench()
      var seen: [String] = []
      func record(_ body: () throws -> Any) {
        do { seen.append("\(try body())") } catch { seen.append("error: \(error)") }
      }
      let auth = b.auth()

      record { try login(auth) }
      b.idp.advance(seconds: 3600)
      record {
        _ = try auth.token()
        return "a token"
      }
      record { try JSON(encoding: auth.status()).text }
      b.idp.advance(seconds: 3600)
      b.idp.refresh = .serverError
      record {
        _ = try auth.token()
        return "a token"
      }
      b.idp.refresh = .reject
      record { try JSON(encoding: auth.status()).text }
      let wrong = b.auth(open: { _ in })
      let start = try wrong.startLogin()
      var callback = try #require(URLComponents(url: try b.idp.authorize(start.url), resolvingAgainstBaseURL: false))
      callback.queryItems = callback.queryItems?.map {
        $0.name == "state" ? URLQueryItem(name: "state", value: "x") : $0
      }
      _ = try? httpRequest(URLRequest(url: try #require(callback.url), timeoutInterval: 5), limit: 5)
      record { try wrong.waitForLogin(id: start.id) }
      seen += b.logs.lines

      let secrets =
        b.idp.issuedCodes + b.idp.receivedVerifiers + b.idp.issuedIDTokens + b.idp.issuedRefreshTokens
        + b.keychain.writes
      #expect(b.idp.issuedCodes.count == 2)
      #expect(b.idp.receivedVerifiers.count == 1)
      #expect(b.idp.issuedIDTokens.count >= 2)
      #expect(!b.idp.issuedRefreshTokens.isEmpty)
      #expect(!b.keychain.writes.isEmpty)
      #expect(secrets.allSatisfy { !$0.isEmpty })
      for text in seen {
        for secret in secrets {
          #expect(!text.contains(secret), "\(text)")
        }
      }
    }
  }
}

final class LockedFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var flag = false
  func set(_ value: Bool) { lock.withLock { flag = value } }
  var value: Bool { lock.withLock { flag } }
}

final class LockedList: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String] = []
  func append(_ item: String) { lock.withLock { items.append(item) } }
  var values: [String] { lock.withLock { items } }
}
