import Foundation
import SwitchboardCore
import os

/// Where sbd keeps the ArgoCD login between runs.
protocol ArgoCDKeychain: Sendable {
  /// The item's text, or nil when the Keychain has no item for the account.
  func read(account: String) throws -> String?
  func write(account: String, value: String) throws
}

/// The login Keychain, through `security`.
struct SecurityKeychain: ArgoCDKeychain {
  let security: String

  func read(account: String) throws -> String? {
    let (read, timedOut) = Keychain.genericPassword(
      service: ArgoCD.keychainService, account: account, security: security)
    // A run that timed out can cut the item's text short.
    if timedOut { throw APIError("security didn't answer within 10 s, so sbd can't read the ArgoCD login") }
    switch read {
    case .found(let text): return text
    case .notFound: return nil
    case .failed(let message, _): throw APIError("can't read the ArgoCD login from the Keychain: \(message)")
    case .cannotRun(let error): throw APIError("can't run security: \(error)")
    }
  }

  func write(account: String, value: String) throws {
    do {
      try Keychain.setGenericPassword(
        service: ArgoCD.keychainService, account: account, value: value, security: security)
    } catch {
      throw APIError("can't save the ArgoCD login in the Keychain: \(error)")
    }
  }
}

/// Why sbd has no id_token for ArgoCD.
enum ArgoCDError: Error, CustomStringConvertible {
  /// The Keychain holds no login.
  case loggedOut
  /// The IdP refused the stored refresh token.
  case expired(String)
  /// sbd couldn't reach ArgoCD or the IdP.
  case unreachable(String)

  var description: String {
    switch self {
    case .loggedOut: "sbd isn't logged in to ArgoCD. Run sb argocd login"
    case .expired(let reason): "the ArgoCD login expired (\(reason)). Run sb argocd login"
    case .unreachable(let reason): reason
    }
  }
}

/// sbd's login to ArgoCD: an authorization code login with PKCE through ArgoCD's CLI client, as PostHog's `secrets`
/// CLI does. The Keychain holds the refresh token, and memory holds the id_token, which ArgoCD takes as a bearer
/// token. No error or log line holds a token, the code, or the verifier.
final class ArgoCDAuth: @unchecked Sendable {
  typealias Transport = (URLRequest) throws -> (Int, [String: String], Data)

  private struct Pending {
    let id: String
    let oidc: ArgoCDOIDC
    let pkce: OAuthPKCE
    let listener: OAuthCallbackListener
  }

  let settings: ArgoCDSettings
  private let transport: Transport
  private let keychain: ArgoCDKeychain
  private let open: (String) throws -> Void
  private let random: (Int) -> Data
  private let nowMs: () -> Int64
  private let log: (String) -> Void

  private let state = OSAllocatedUnfairLock(initialState: (oidc: ArgoCDOIDC?.none, pending: Pending?.none))
  /// Serializes the reads and writes of the session and the Keychain, so two callers near expiry refresh once.
  private let tokenLock = NSLock()
  private var session: ArgoCDSession?

  init(
    settings: ArgoCDSettings,
    transport: @escaping Transport = { try httpRequest($0, limit: $0.timeoutInterval) },
    keychain: ArgoCDKeychain? = nil,
    open: ((String) throws -> Void)? = nil,
    random: @escaping (Int) -> Data = ArgoCDAuth.secureRandom,
    nowMs: @escaping () -> Int64 = { SwitchboardCore.nowMs() },
    log: @escaping (String) -> Void = { logLine($0) }
  ) {
    self.settings = settings
    self.transport = transport
    self.keychain = keychain ?? SecurityKeychain(security: settings.security)
    let command = settings.open
    self.open = open ?? { try Browser.open($0, with: command) }
    self.random = random
    self.nowMs = nowMs
    self.log = log
  }

  static func secureRandom(_ count: Int) -> Data {
    #if os(Linux)
      return Data((0..<count).map { _ in UInt8.random(in: .min ... .max) })
    #else
      var bytes = [UInt8](repeating: 0, count: count)
      guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
        fatalError("SecRandomCopyBytes failed")
      }
      return Data(bytes)
    #endif
  }

  // MARK: Login

  static let callbackRules = OAuthCallbackListener.Rules(
    endsOnWrongState: true,
    donePage: "Switchboard is logged in to ArgoCD. You can close this tab.",
    failedPage: "The login failed. See sb argocd login for the reason.",
    timedOut: "the login didn't finish within the time limit. Run sb argocd login again",
    portInUse: {
      "127.0.0.1:\($0) is in use, so sbd can't receive the login. Close what holds it (lsof -i :\($0)) and run sb argocd login again"
    })

  /// Starts a login: it binds the callback, then opens the login page. A login that still waits ends.
  func startLogin() throws -> ArgoCDLoginStart {
    replacePending(with: nil)
    let oidc = try discover()
    let pkce = OAuthPKCE.make(random: random)
    let listener = try OAuthCallbackListener(
      port: settings.callbackPort, expectedState: pkce.state, rules: Self.callbackRules,
      deadline: Date().addingTimeInterval(TimeInterval(settings.loginTimeoutSeconds)))
    let id = OAuth.base64URL(random(9))
    replacePending(with: Pending(id: id, oidc: oidc, pkce: pkce, listener: listener))
    let url = oidc.authorizeURL(redirectURI: settings.redirectURI, pkce: pkce).absoluteString
    log("ArgoCD login started")
    var openError: String?
    do { try open(url) } catch { openError = "\(error)" }
    return ArgoCDLoginStart(
      id: id, url: url, timeoutSeconds: settings.loginTimeoutSeconds, opened: openError == nil, openError: openError)
  }

  private func replacePending(with next: Pending?) {
    let old = state.withLock { s in
      let old = s.pending
      s.pending = next
      return old
    }
    old?.listener.cancel(APIError(Self.replaced))
  }

  private static let replaced = "a newer sb argocd login replaced this one"

  /// Waits for the login that `startLogin` answered `id` for, then exchanges the code and saves the login.
  func waitForLogin(id: String) throws -> ArgoCDStatus {
    guard let pending = state.withLock({ $0.pending }), pending.id == id else {
      throw APIError("no ArgoCD login \(id) is waiting. Run sb argocd login again")
    }
    do {
      let code = try pending.listener.result()
      let response = try tokenRequest(
        pending.oidc,
        [
          ("grant_type", "authorization_code"), ("client_id", pending.oidc.clientID), ("code", code),
          ("redirect_uri", settings.redirectURI), ("code_verifier", pending.pkce.verifier),
        ], refused: APIError.init)
      let (session, refreshToken) = try response.session(previousRefreshToken: nil, nowMs: nowMs())
      try tokenLock.withLock {
        // A login that started after this one's callback is the one to keep.
        guard state.withLock({ $0.pending?.id == id }) else { throw APIError(Self.replaced) }
        try save(refreshToken: refreshToken, user: session.user)
        self.session = session
      }
      clearPending(id)
      log("ArgoCD login finished\(session.user.map { " for \($0)" } ?? "")")
      // ArgoCD's userinfo shows that it takes the new id_token, and names the user as ArgoCD sees them.
      return userInfo(session)
    } catch {
      clearPending(id)
      log("ArgoCD login failed: \(error)")
      throw error
    }
  }

  private func clearPending(_ id: String) {
    state.withLock { s in if s.pending?.id == id { s.pending = nil } }
  }

  // MARK: Tokens

  /// An id_token with more than a minute left. It refreshes through the stored refresh token when the one in memory
  /// is about to expire or sbd has none.
  func token() throws -> String { try freshSession().idToken }

  private func freshSession() throws -> ArgoCDSession {
    try tokenLock.withLock {
      if let session, !session.needsRefresh(nowMs: nowMs()) { return session }
      guard let text = try keychain.read(account: settings.keychainAccount) else { throw ArgoCDError.loggedOut }
      guard let stored = ArgoCDStoredLogin.decode(text) else {
        throw ArgoCDError.expired("the Keychain item is unreadable")
      }
      do {
        let oidc = try discover()
        let response = try tokenRequest(
          oidc,
          [("grant_type", "refresh_token"), ("client_id", oidc.clientID), ("refresh_token", stored.refreshToken)],
          refused: ArgoCDError.expired)
        let (session, refreshToken) = try response.session(
          previousRefreshToken: stored.refreshToken, nowMs: nowMs())
        if refreshToken != stored.refreshToken {
          try save(refreshToken: refreshToken, user: session.user ?? stored.user)
        }
        self.session = session
        return session
      } catch {
        log("ArgoCD refresh failed: \(error)")
        throw error
      }
    }
  }

  /// Whether sbd can call ArgoCD now, checked against ArgoCD's userinfo.
  func status() -> ArgoCDStatus {
    let url = settings.url
    do {
      return userInfo(try freshSession())
    } catch ArgoCDError.loggedOut {
      return ArgoCDStatus(state: .loggedOut, url: url)
    } catch ArgoCDError.expired(let reason) {
      return ArgoCDStatus(state: .expired, url: url, message: reason)
    } catch {
      return ArgoCDStatus(state: .unreachable, url: url, message: "\(error)")
    }
  }

  /// The status that ArgoCD's userinfo gives for the session's id_token.
  private func userInfo(_ session: ArgoCDSession) -> ArgoCDStatus {
    let url = settings.url
    guard let endpoint = URL(string: url + "/api/v1/session/userinfo") else {
      return ArgoCDStatus(state: .unreachable, url: url, message: "the ArgoCD URL isn't valid")
    }
    var request = URLRequest(url: endpoint, timeoutInterval: 30)
    request.setValue("Bearer \(session.idToken)", forHTTPHeaderField: "Authorization")
    let status: Int
    let body: Data
    do {
      (status, _, body) = try send(request, to: "ArgoCD")
    } catch {
      return ArgoCDStatus(state: .unreachable, url: url, message: "\(error)")
    }
    let info = JSON.parse(body)
    let loggedIn = info?["loggedIn"]?.bool
    if status == 401 || loggedIn == false {
      return ArgoCDStatus(state: .expired, url: url, message: "ArgoCD refused the id_token")
    }
    guard (200..<300).contains(status) else {
      return ArgoCDStatus(state: .unreachable, url: url, message: "ArgoCD answered \(status)")
    }
    guard loggedIn == true else {
      return ArgoCDStatus(
        state: .unreachable, url: url, message: "ArgoCD's userinfo answer doesn't say whether it takes the id_token")
    }
    return ArgoCDStatus(
      state: .loggedIn, url: url, user: info?["username"]?.string ?? session.user, expiresAtMs: session.expiresAtMs)
  }

  private func save(refreshToken: String, user: String?) throws {
    let stored = ArgoCDStoredLogin(refreshToken: refreshToken, user: user, loggedInAtMs: nowMs())
    try keychain.write(account: settings.keychainAccount, value: try stored.encoded())
  }

  // MARK: HTTP

  /// The OIDC client and endpoints, read once per sbd run. A failed token request reads them again.
  private func discover() throws -> ArgoCDOIDC {
    if let oidc = state.withLock({ $0.oidc }) { return oidc }
    guard let settingsURL = URL(string: settings.url + "/api/v1/settings") else {
      throw APIError("the ArgoCD URL \(settings.url) isn't valid")
    }
    let settingsJSON = try getJSON(settingsURL, from: "ArgoCD")
    let client = try ArgoCDOIDC.client(settings: settingsJSON)
    guard let discoveryURL = ArgoCDOIDC.discoveryURL(issuer: client.issuer) else {
      throw APIError("ArgoCD's OIDC issuer \(client.issuer) isn't a URL")
    }
    let oidc = try ArgoCDOIDC(settings: settingsJSON, discovery: try getJSON(discoveryURL, from: "the IdP"))
    state.withLock { $0.oidc = oidc }
    return oidc
  }

  private func getJSON(_ url: URL, from name: String) throws -> JSON {
    let (status, _, body) = try send(URLRequest(url: url, timeoutInterval: 30), to: name)
    guard (200..<300).contains(status) else { throw ArgoCDError.unreachable("\(name) answered \(status) for \(url)") }
    guard let json = JSON.parse(body) else { throw APIError("\(name)'s answer for \(url) isn't JSON") }
    return json
  }

  /// Posts a grant. A 400 or 401 means the IdP refused it. It then throws `refused` with the reason. Any failure drops
  /// the cached discovery, because ArgoCD may have changed its client, so the next request reads the settings again.
  private func tokenRequest(
    _ oidc: ArgoCDOIDC, _ fields: [(String, String)], refused: (String) -> Error
  ) throws -> ArgoCDTokenResponse {
    var request = URLRequest(url: oidc.tokenEndpoint, timeoutInterval: 30)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.httpBody = OAuth.form(fields)
    do {
      let (status, _, body) = try send(request, to: "the IdP")
      guard (200..<300).contains(status) else {
        let failure = ArgoCDTokenResponse.failure(status: status, body: body)
        throw status == 400 || status == 401 ? refused(failure) : ArgoCDError.unreachable(failure)
      }
      guard let json = JSON.parse(body) else { throw APIError("the IdP's token answer isn't JSON") }
      return ArgoCDTokenResponse(json: json)
    } catch {
      state.withLock { $0.oidc = nil }
      throw error
    }
  }

  /// Sends the request. A failure to connect names only the host, never the request.
  private func send(_ request: URLRequest, to name: String) throws -> (Int, [String: String], Data) {
    do {
      return try transport(request)
    } catch {
      let host = request.url?.host ?? "?"
      throw ArgoCDError.unreachable("can't reach \(name) at \(host): \((error as NSError).localizedDescription)")
    }
  }
}
