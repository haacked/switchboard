import Foundation

/// How sbd logs in to ArgoCD. sbd reads it at start, so a change needs a restart.
public struct ArgoCDSettings: Codable, Equatable, Sendable {
  /// PostHog's internal ArgoCD, which only the PostHog tailnet reaches.
  public static let defaultURL = "http://argocd-internal.hedgehog-kitefin.ts.net"

  public var url = defaultURL
  /// The port of the login's callback on 127.0.0.1. Cognito's `argocd-cli` client accepts only 8085, so only the
  /// tests change it.
  public var callbackPort = 8085
  /// How long a login waits for the browser to come back.
  public var loginTimeoutSeconds = 180
  public var security = "/usr/bin/security"
  /// The program that opens the login page, with the page's URL as its one argument.
  public var open = "/usr/bin/open"

  public init() {}

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = ArgoCDSettings()
    url = try c.decodeIfPresent(String.self, forKey: .url) ?? d.url
    callbackPort = try c.decodeIfPresent(Int.self, forKey: .callbackPort) ?? d.callbackPort
    loginTimeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .loginTimeoutSeconds) ?? d.loginTimeoutSeconds
    security = try c.decodeIfPresent(String.self, forKey: .security) ?? d.security
    open = try c.decodeIfPresent(String.self, forKey: .open) ?? d.open
  }

  /// The listener binds 127.0.0.1, so the redirect names that address. `localhost` can resolve to ::1 first.
  public var redirectURI: String { "http://127.0.0.1:\(callbackPort)\(OAuthCallback.path)" }

  /// The Keychain account of the login: the URL's host, with its port when it has one.
  public var keychainAccount: String {
    guard let components = URLComponents(string: url), let host = components.host, !host.isEmpty else { return url }
    return components.port.map { "\(host):\($0)" } ?? host
  }
}

public enum ArgoCD {
  public static let keychainService = "switchboard-argocd"
  /// sbd refreshes the id_token when less than this much of its life is left.
  public static let refreshMarginMs: Int64 = 60_000

  /// The claims of a JWT, read without checking its signature. ArgoCD checks the signature.
  public static func claims(ofJWT token: String) -> [String: JSON]? {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }
    var text = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    text += String(repeating: "=", count: (4 - text.count % 4) % 4)
    guard let data = Data(base64Encoded: text) else { return nil }
    return JSON.parse(data)?.object
  }
}

/// The OIDC client and endpoints that ArgoCD's settings and its issuer's discovery document name.
public struct ArgoCDOIDC: Equatable, Sendable {
  public let clientID: String
  public let issuer: String
  public let scopes: [String]
  public let authorizationEndpoint: URL
  public let tokenEndpoint: URL

  /// The client, the issuer, and the scopes from ArgoCD's `/api/v1/settings`. It prefers the CLI's public client.
  public static func client(settings: JSON) throws -> (clientID: String, issuer: String, scopes: [String]) {
    let oidc = settings["oidcConfig"]
    let nonEmpty = { (key: String) in oidc?[key]?.string.flatMap { $0.isEmpty ? nil : $0 } }
    guard let id = nonEmpty("cliClientID") ?? nonEmpty("clientID") else {
      throw APIError("ArgoCD's settings name no OIDC client")
    }
    guard let issuer = oidc?["issuer"]?.string, !issuer.isEmpty else {
      throw APIError("ArgoCD's settings name no OIDC issuer")
    }
    let scopes = oidc?["scopes"]?.strings ?? []
    return (id, issuer, scopes.isEmpty ? ["openid", "profile", "email"] : scopes)
  }

  /// The URL of the issuer's discovery document.
  public static func discoveryURL(issuer: String) -> URL? {
    URL(string: trimmed(issuer) + "/.well-known/openid-configuration")
  }

  /// Throws when the discovery document names another issuer, lacks an endpoint, or names an endpoint that isn't
  /// https. Plain http passes only on 127.0.0.1, which the tests use.
  public init(settings: JSON, discovery: JSON) throws {
    let client = try Self.client(settings: settings)
    guard let named = discovery["issuer"]?.string, Self.trimmed(named) == Self.trimmed(client.issuer) else {
      throw APIError("the OIDC discovery document names another issuer than ArgoCD's \(client.issuer)")
    }
    clientID = client.clientID
    issuer = client.issuer
    scopes = client.scopes
    authorizationEndpoint = try Self.endpoint(discovery, "authorization_endpoint")
    tokenEndpoint = try Self.endpoint(discovery, "token_endpoint")
  }

  private static func trimmed(_ s: String) -> String {
    var s = s
    while s.hasSuffix("/") { s.removeLast() }
    return s
  }

  private static func endpoint(_ discovery: JSON, _ key: String) throws -> URL {
    guard let text = discovery[key]?.string, let url = URL(string: text), let scheme = url.scheme?.lowercased(),
      url.host != nil
    else { throw APIError("the OIDC discovery document has no \(key)") }
    guard scheme == "https" || (scheme == "http" && url.host == "127.0.0.1") else {
      throw APIError("the OIDC discovery document's \(key) isn't https")
    }
    return url
  }

  /// The page that starts the login. It keeps the query that the authorization endpoint already has.
  public func authorizeURL(redirectURI: String, pkce: OAuthPKCE) -> URL {
    var components = URLComponents(url: authorizationEndpoint, resolvingAgainstBaseURL: false)!
    components.queryItems =
      (components.queryItems ?? []) + [
        URLQueryItem(name: "response_type", value: "code"),
        URLQueryItem(name: "client_id", value: clientID),
        URLQueryItem(name: "redirect_uri", value: redirectURI),
        URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
        URLQueryItem(name: "state", value: pkce.state),
        URLQueryItem(name: "code_challenge", value: pkce.challenge),
        URLQueryItem(name: "code_challenge_method", value: "S256"),
      ]
    // URLComponents leaves + and / unescaped in a query value. Form decoding reads + as a space.
    components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    return components.url!
  }
}

/// The id_token that sbd holds in memory, and when it expires.
public struct ArgoCDSession: Equatable, Sendable {
  public let idToken: String
  public let expiresAtMs: Int64
  /// The id_token's `email` claim.
  public let user: String?

  public init(idToken: String, expiresAtMs: Int64, user: String?) {
    self.idToken = idToken
    self.expiresAtMs = expiresAtMs
    self.user = user
  }

  public func needsRefresh(nowMs: Int64) -> Bool { nowMs >= expiresAtMs - ArgoCD.refreshMarginMs }
}

/// The token endpoint's answer to a code or a refresh grant.
public struct ArgoCDTokenResponse: Equatable, Sendable {
  public let idToken: String?
  public let refreshToken: String?
  public let expiresIn: Double?

  public init(idToken: String?, refreshToken: String?, expiresIn: Double?) {
    self.idToken = idToken
    self.refreshToken = refreshToken
    self.expiresIn = expiresIn
  }

  public init(json: JSON) {
    idToken = json["id_token"]?.string
    refreshToken = json["refresh_token"]?.string
    expiresIn = json["expires_in"]?.double ?? json["expires_in"]?.string.flatMap(Double.init)
  }

  /// The session and the refresh token to keep. Both grants go through here. A refresh grant passes the refresh
  /// token it sent, which stays when the IdP sends no new one. A code grant passes nil, and the answer must carry a
  /// refresh token. The expiry is the id_token's `exp`, else `expires_in`, else an hour, because Cognito's
  /// `expires_in` describes the access token.
  public func session(previousRefreshToken: String?, nowMs: Int64) throws -> (
    session: ArgoCDSession, refreshToken: String
  ) {
    guard let idToken, !idToken.isEmpty else { throw APIError("the IdP's answer has no id_token") }
    guard let refresh = refreshToken.flatMap({ $0.isEmpty ? nil : $0 }) ?? previousRefreshToken else {
      throw APIError("the IdP sent no refresh token, so the login can't outlast the id_token")
    }
    let claims = ArgoCD.claims(ofJWT: idToken)
    let expiresAtMs: Int64
    if let exp = Self.milliseconds(claims?["exp"]?.double) {
      expiresAtMs = exp
    } else if let ms = Self.milliseconds(expiresIn), case (let sum, false) = nowMs.addingReportingOverflow(ms) {
      expiresAtMs = sum
    } else {
      expiresAtMs = nowMs + 3_600_000
    }
    return (ArgoCDSession(idToken: idToken, expiresAtMs: expiresAtMs, user: claims?["email"]?.string), refresh)
  }

  /// A positive count of seconds in milliseconds, or nil when it is missing, not positive, or past Int64's range.
  private static func milliseconds(_ seconds: Double?) -> Int64? {
    guard let seconds, seconds > 0 else { return nil }
    return Int64(exactly: (seconds * 1000).rounded(.down))
  }

  /// Why a token request failed: the status and the OAuth `error` and `error_description`, never the rest of the
  /// body.
  public static func failure(status: Int, body: Data) -> String {
    let json = JSON.parse(body)
    var text = "the IdP's token endpoint answered \(status)"
    if let error = json?["error"]?.string { text += ": \(OAuthCallback.clean(error))" }
    if let detail = json?["error_description"]?.string { text += " (\(OAuthCallback.clean(detail)))" }
    return text
  }
}

/// What the Keychain item holds. The id_token stays in sbd's memory, because `security -i` runs a line of at most
/// 4095 bytes as one command.
public struct ArgoCDStoredLogin: Codable, Equatable, Sendable {
  public var refreshToken: String
  public var user: String?
  public var loggedInAtMs: Int64

  public init(refreshToken: String, user: String?, loggedInAtMs: Int64) {
    self.refreshToken = refreshToken
    self.user = user
    self.loggedInAtMs = loggedInAtMs
  }

  /// Base64 of the JSON, so the Keychain line holds only base64 characters.
  public func encoded() throws -> String { Data(try JSONCoding.encode(self).utf8).base64EncodedString() }

  /// The login from the item's text, or nil when the text isn't one.
  public static func decode(_ text: String) -> ArgoCDStoredLogin? {
    guard let data = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
    return try? JSONDecoder().decode(ArgoCDStoredLogin.self, from: data)
  }
}

/// Whether sbd can call ArgoCD, as `sb argocd status` prints it.
public struct ArgoCDStatus: Codable, Equatable, Sendable {
  public enum State: String, Codable, Sendable {
    case loggedIn, loggedOut, expired, unreachable
  }

  public var state: State
  public var url: String
  public var user: String?
  public var message: String?
  public var expiresAtMs: Int64?

  public init(state: State, url: String, user: String? = nil, message: String? = nil, expiresAtMs: Int64? = nil) {
    self.state = state
    self.url = url
    self.user = user
    self.message = message
    self.expiresAtMs = expiresAtMs
  }

  public var line: String {
    switch state {
    case .loggedIn:
      return "Logged in to ArgoCD at \(url)\(user.map { " as \($0)" } ?? "")."
    case .loggedOut:
      return "Not logged in to ArgoCD. Run sb argocd login."
    case .expired:
      return "The ArgoCD login expired\(message.map { " (\($0))" } ?? ""). Run sb argocd login."
    case .unreachable:
      let reason = message.map { ": " + ($0.hasSuffix(".") ? String($0.dropLast()) : $0) } ?? ""
      return "Can't reach ArgoCD at \(url)\(reason). It is on the PostHog tailnet, so check Tailscale."
    }
  }
}

/// sbd's answer to the start of a login.
public struct ArgoCDLoginStart: Codable, Equatable, Sendable {
  public var id: String
  /// The page that the user logs in on.
  public var url: String
  public var timeoutSeconds: Int
  /// Whether the open command ran without an error.
  public var opened: Bool
  public var openError: String?

  public init(id: String, url: String, timeoutSeconds: Int, opened: Bool, openError: String? = nil) {
    self.id = id
    self.url = url
    self.timeoutSeconds = timeoutSeconds
    self.opened = opened
    self.openError = openError
  }
}
