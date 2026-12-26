import Foundation

/// The messages of a browser sign-in for an MCP server, by the MCP authorization spec 2025-11-25. Nothing here sends a
/// request.
public enum MCPOAuth {
  /// A URL that sbd fetches, posts to, or opens: `https`, or `http` on 127.0.0.1 when `allowLoopback` is set.
  public static func url(_ text: String, allowLoopback: Bool, at place: String) throws -> URL {
    guard text.utf8.count <= OAuth.Limit.url else { throw APIError("\(place) is over \(OAuth.Limit.url) bytes") }
    let parts = text.utf8.allSatisfy { (0x21...0x7E).contains($0) } ? URLComponents(string: text) : nil
    guard let parts, let url = parts.url, let host = parts.percentEncodedHost,
      host.wholeMatch(of: #/[a-z0-9.-]+/#) != nil,
      parts.user == nil, parts.password == nil, parts.fragment == nil
    else {
      throw APIError(
        "\(place) \(OAuth.clean(text)) isn't a plain URL with a lowercase host name, without a user, a password, or a fragment"
      )
    }
    guard parts.scheme == "https" || (parts.scheme == "http" && host == "127.0.0.1" && allowLoopback) else {
      throw APIError("\(place) \(OAuth.clean(text)) isn't an https URL")
    }
    return url
  }

  // MARK: The challenge

  /// The parameters of a `Bearer` challenge that a sign-in uses.
  public struct Challenge: Equatable, Sendable {
    let resourceMetadata: String?
    /// The scope tokens with one space between them, or nil when one of them breaks RFC 6749 section 3.3.
    public let scope: String?

    /// Throws when the challenge names a URL that breaks the URL rule.
    public func resourceMetadataURL(allowLoopback: Bool) throws -> URL? {
      try resourceMetadata.map { try MCPOAuth.url($0, allowLoopback: allowLoopback, at: "resource_metadata") }
    }
  }

  /// The first `Bearer` challenge of a `WWW-Authenticate` header, or nil when it has none or breaks the syntax of RFC
  /// 9110 section 11.6.1. A parameter that the challenge gives twice counts as absent.
  public static func challenge(_ header: String) -> Challenge? {
    // A comma ends an element only outside quotes, so each match takes a whole quoted value.
    let separator = #/[ \t,]*/#.matchingSemantics(.unicodeScalar)
    let parameter =
      #/(?<name>[!#$%&'*+.^_`|~0-9A-Za-z\-]+)[ \t]*=[ \t]*(?:"(?<quoted>(?:[^"\\]|\\.)*)"|(?<plain>[!#$%&'*+.^_`|~0-9A-Za-z\-]+))[ \t]*(?=,|$)/#
      .matchingSemantics(.unicodeScalar)
    let scheme =
      #/(?<name>[!#$%&'*+.^_`|~0-9A-Za-z\-]+)(?:[ \t]+[A-Za-z0-9._~+\/\-]+=*[ \t]*(?=,|$)|[ \t]+|(?=,|$))/#
      .matchingSemantics(.unicodeScalar)

    var rest = header[...]
    var parameters: [String: [String]] = [:]
    var isBearer = false
    var foundBearer = false
    while true {
      if let match = rest.prefixMatch(of: separator) { rest = rest[match.range.upperBound...] }
      if rest.isEmpty { break }
      if let match = rest.prefixMatch(of: parameter) {
        rest = rest[match.range.upperBound...]
        guard isBearer else { continue }
        let value =
          match.quoted.map { $0.replacing(#/\\(.)/#.matchingSemantics(.unicodeScalar)) { $0.1 } } ?? match.plain ?? ""
        parameters[match.name.lowercased(), default: []].append(String(value))
      } else if let match = rest.prefixMatch(of: scheme) {
        rest = rest[match.range.upperBound...]
        isBearer = !foundBearer && match.name.lowercased() == "bearer"
        foundBearer = foundBearer || isBearer
      } else {
        return nil
      }
    }
    guard foundBearer else { return nil }
    func only(_ name: String) -> String? { parameters[name].flatMap { $0.count == 1 ? $0[0] : nil } }
    return Challenge(resourceMetadata: only("resource_metadata"), scope: only("scope").flatMap(scopeTokens))
  }

  private static func scopeTokens(_ scope: String) -> String? {
    let tokens = scope.split(separator: " ").map(String.init)
    return tokens.isEmpty || !tokens.allSatisfy(isScopeToken) ? nil : tokens.joined(separator: " ")
  }

  /// RFC 6749 section 3.3.
  private static func isScopeToken(_ text: String) -> Bool {
    !text.isEmpty
      && text.utf8.allSatisfy { (0x21...0x7E).contains($0) && $0 != UInt8(ascii: "\"") && $0 != UInt8(ascii: "\\") }
  }

  // MARK: Protected resource metadata

  /// What an MCP server says about its sign-in (RFC 9728).
  public struct ResourceMetadata: Equatable, Sendable {
    /// Where sbd found the document, which decides the `resource` that it can name.
    public enum Source: Sendable {
      case challenge, wellKnownPath, wellKnownRoot
    }

    /// The document's own text, for the `resource` parameter of each request.
    public let resource: String
    /// The document's own text for the first authorization server.
    public let issuer: String
    /// `issuer` as a URL that passed the URL rule.
    public let issuerURL: URL
    public let scopesSupported: [String]
  }

  /// The well-known URLs to try in order, when the challenge names none. RFC 9728 section 3.1 puts the server's path
  /// and query after the well-known path, and drops only a slash that follows the host.
  public static func resourceMetadataURLs(server: URL) -> [(source: ResourceMetadata.Source, url: URL)] {
    let parts = components(server)
    let path = parts.percentEncodedPath == "/" ? "" : parts.percentEncodedPath
    let wellKnown = "/.well-known/oauth-protected-resource"
    let root = (ResourceMetadata.Source.wellKnownRoot, replacingPath(of: server, with: wellKnown))
    if path.isEmpty, parts.percentEncodedQuery == nil { return [root] }
    return [
      (.wellKnownPath, replacingPath(of: server, with: wellKnown + path, query: parts.percentEncodedQuery)), root,
    ]
  }

  /// Throws when the document describes another server, or when its first authorization server isn't usable. `resource`
  /// is the server's exact URL. From the root it can also be the origin. Only an empty path and `/` count as equal.
  public static func resourceMetadata(
    _ json: JSON, server: URL, from source: ResourceMetadata.Source, allowLoopback: Bool
  ) throws -> ResourceMetadata {
    guard let resource = json["resource"]?.string else {
      throw APIError("the server's sign-in metadata names no resource")
    }
    var allowed = [server.absoluteString]
    if source == .wellKnownRoot { allowed.append(origin(server)) }
    guard allowed.contains(where: { isSame(withPath($0, of: server), withPath(resource, of: server)) }) else {
      throw APIError(
        "the server's sign-in metadata is for the resource \(OAuth.clean(resource)), not \(OAuth.clean(server.absoluteString))"
      )
    }
    let place = "authorization_servers"
    guard let issuer = json[place]?.array?.first?.string else {
      throw APIError("the server's sign-in metadata names no server in \(place)")
    }
    let issuerURL = try url(issuer, allowLoopback: allowLoopback, at: place)
    guard issuerURL.query == nil else {
      throw APIError("\(place) \(OAuth.clean(issuer)) has a query, which an issuer can't have")
    }
    return ResourceMetadata(resource: resource, issuer: issuer, issuerURL: issuerURL, scopesSupported: scopes(json))
  }

  private static func scopes(_ json: JSON) -> [String] {
    (json["scopes_supported"]?.array ?? []).compactMap(\.string).filter(isScopeToken)
  }

  private static func origin(_ url: URL) -> String { replacingPath(of: url, with: "").absoluteString }

  /// The text with a `/` for the empty path when it is a URL on the server's origin.
  private static func withPath(_ text: String, of server: URL) -> String {
    let origin = origin(server)
    guard text.utf8.starts(with: origin.utf8) else { return text }
    let rest = String(decoding: text.utf8.dropFirst(origin.utf8.count), as: UTF8.self)
    return rest.isEmpty || rest.utf8.first == UInt8(ascii: "?") ? "\(origin)/\(rest)" : text
  }

  /// Compares bytes, because `==` counts a text and its Unicode normalization as equal.
  private static func isSame(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

  private static func components(_ url: URL) -> URLComponents {
    URLComponents(url: url, resolvingAgainstBaseURL: false)!
  }

  private static func replacingPath(of url: URL, with path: String, query: String? = nil) -> URL {
    var parts = components(url)
    parts.percentEncodedPath = path
    parts.percentEncodedQuery = query
    return parts.url!
  }

  // MARK: Authorization server metadata

  /// What the authorization server says about itself (RFC 8414).
  public struct ServerMetadata: Equatable, Sendable {
    public let issuer: String
    /// `issuer` as a URL that passed the URL rule.
    public let issuerURL: URL
    public let authorizationEndpoint: URL
    public let tokenEndpoint: URL
    /// nil for a server that registers no client by itself.
    public let registrationEndpoint: URL?
    public let scopesSupported: [String]
    /// Whether each callback names the issuer in `iss` (RFC 9207).
    public let promisesIssuer: Bool
    /// The method to register a client with, or nil when the server lists only methods that sbd doesn't support.
    let clientAuth: ClientAuth?
  }

  /// The URLs to try, in the order of the MCP authorization spec. Both RFC 8414 section 3.1 and OpenID Connect
  /// Discovery section 4 drop the slash at the end of the issuer's path.
  public static func serverMetadataURLs(issuer: URL) -> [URL] {
    var path = components(issuer).percentEncodedPath
    if path.hasSuffix("/") { path.removeLast() }
    var paths = ["/.well-known/oauth-authorization-server\(path)", "/.well-known/openid-configuration\(path)"]
    if !path.isEmpty { paths.append("\(path)/.well-known/openid-configuration") }
    return paths.map { replacingPath(of: issuer, with: $0) }
  }

  /// Throws when the document is another issuer's, doesn't promise PKCE with S256, or lacks a usable endpoint.
  public static func serverMetadata(_ json: JSON, issuer: String, allowLoopback: Bool) throws -> ServerMetadata {
    guard let named = json["issuer"]?.string else { throw APIError("the sign-in server's metadata names no issuer") }
    guard isSame(named, issuer) else {
      throw APIError(
        "the sign-in server's metadata is for the issuer \(OAuth.clean(named)), not \(OAuth.clean(issuer))"
      )
    }
    let challenges = json["code_challenge_methods_supported"]?.array ?? []
    guard challenges.contains("S256") else {
      throw APIError("the sign-in server's metadata doesn't list S256 in code_challenge_methods_supported")
    }
    func endpoint(_ key: String) throws -> URL {
      guard let text = json[key]?.string else { throw APIError("the sign-in server's metadata names no \(key)") }
      return try url(text, allowLoopback: allowLoopback, at: key)
    }
    let registration = "registration_endpoint"
    let methods = json["token_endpoint_auth_methods_supported"]?.array ?? []
    return ServerMetadata(
      issuer: issuer, issuerURL: try url(issuer, allowLoopback: allowLoopback, at: "issuer"),
      authorizationEndpoint: try endpoint("authorization_endpoint"),
      tokenEndpoint: try endpoint("token_endpoint"),
      registrationEndpoint: json[registration] ?? .null == .null ? nil : try endpoint(registration),
      scopesSupported: scopes(json),
      promisesIssuer: json["authorization_response_iss_parameter_supported"]?.bool ?? false,
      clientAuth: methods.isEmpty
        ? ClientAuth.none : ClientAuth.allCases.first { methods.contains(.string($0.rawValue)) })
  }

  /// The scope to ask for, or nil to send none. `offline_access` goes with another scope when the authorization server
  /// has it, because some servers give no refresh token without it. A scope over the limit counts as none, so the
  /// server then uses its default.
  public static func scope(challenge: String?, resource: ResourceMetadata, server: ServerMetadata) -> String? {
    let tokens = challenge?.split(separator: " ").map(String.init) ?? resource.scopesSupported
    if tokens.isEmpty { return nil }
    let offline = "offline_access"
    let adds = server.scopesSupported.contains(offline) && !tokens.contains(offline)
    let scope = (tokens + (adds ? [offline] : [])).joined(separator: " ")
    return scope.utf8.count <= OAuth.Limit.scope ? scope : nil
  }

  // MARK: The client

  /// How a client proves itself to the token endpoint. The cases are in the order that sbd prefers.
  public enum ClientAuth: String, CaseIterable, Codable, Sendable {
    case none
    case post = "client_secret_post"
    case basic = "client_secret_basic"
  }

  public struct Client: Equatable, Sendable {
    public let id: String
    public let secret: String?
    public let auth: ClientAuth

    public init(id: String, secret: String?, auth: ClientAuth) {
      self.id = id
      self.secret = secret
      self.auth = auth
    }
  }

  /// The body of a registration request (RFC 7591). It throws when sbd supports none of the server's methods.
  public static func registration(redirectURI: String, server: ServerMetadata) throws -> JSON {
    guard let auth = server.clientAuth else {
      throw APIError(
        "the sign-in server lists no way to prove a client that Switchboard supports, which are \(ClientAuth.allCases.map(\.rawValue).joined(separator: ", "))"
      )
    }
    return [
      "client_name": "Switchboard", "redirect_uris": [.string(redirectURI)], "response_types": ["code"],
      "grant_types": ["authorization_code", "refresh_token"], "token_endpoint_auth_method": .string(auth.rawValue),
    ]
  }

  /// The client that a registration's answer gives.
  public static func client(registered json: JSON) throws -> Client {
    func text(_ key: String) throws -> String? {
      guard let value = json[key], value != .null else { return nil }
      guard let text = value.string else { throw APIError("the registration's answer has a \(key) that isn't text") }
      guard text.utf8.count <= OAuth.Limit.credential else {
        throw APIError("the registration's answer has a \(key) over \(OAuth.Limit.credential) bytes")
      }
      return text.isEmpty ? nil : text
    }
    guard let id = try text("client_id") else { throw APIError("the registration's answer has no client_id") }
    let secret = try text("client_secret")
    let method = try text("token_endpoint_auth_method")
    guard let auth = method.map(ClientAuth.init(rawValue:)) ?? (secret == nil ? ClientAuth.none : .basic) else {
      throw APIError(
        "the registration's answer asks for \(OAuth.clean(method ?? "")), which sbd doesn't support")
    }
    if auth != .none, secret == nil {
      throw APIError("the registration's answer asks for \(auth.rawValue) and has no client_secret")
    }
    return Client(id: id, secret: auth == .none ? nil : secret, auth: auth)
  }

  // MARK: The authorize URL

  /// The page that starts the sign-in. It keeps the query that the endpoint already has.
  public static func authorizeURL(
    _ server: ServerMetadata, clientId: String, redirectURI: String, pkce: OAuthPKCE, resource: String, scope: String?
  ) -> URL {
    var parts = components(server.authorizationEndpoint)
    let fields = [
      ("response_type", "code"), ("client_id", clientId), ("redirect_uri", redirectURI), ("state", pkce.state),
      ("code_challenge", pkce.challenge), ("code_challenge_method", "S256"), ("resource", resource),
    ]
    let query = OAuth.formText(fields + (scope.map { [("scope", $0)] } ?? []))
    parts.percentEncodedQuery = [parts.percentEncodedQuery ?? "", query].filter { !$0.isEmpty }.joined(separator: "&")
    return parts.url!
  }

  // MARK: The token endpoint

  /// What a token request spends.
  public enum Grant: Sendable {
    case code(String, verifier: String, redirectURI: String)
    case refresh(String)
  }

  public struct TokenRequest: Equatable, Sendable {
    /// A form, for the content type `application/x-www-form-urlencoded`.
    public let body: Data
    /// The `Authorization` header, for a client that uses `client_secret_basic`.
    public let authorization: String?
  }

  public static func tokenRequest(_ grant: Grant, resource: String, client: Client) -> TokenRequest {
    var fields =
      switch grant {
      case .code(let code, let verifier, let redirectURI):
        [
          ("grant_type", "authorization_code"), ("code", code), ("code_verifier", verifier),
          ("redirect_uri", redirectURI),
        ]
      case .refresh(let token): [("grant_type", "refresh_token"), ("refresh_token", token)]
      }
    fields.append(("resource", resource))
    let secret = client.secret ?? ""
    switch client.auth {
    case .none: fields.append(("client_id", client.id))
    case .post: fields += [("client_id", client.id), ("client_secret", secret)]
    case .basic:
      // RFC 6749 section 2.3.1 form-encodes each half, so a colon in the id can't move the split.
      let pair = "\(OAuth.formValue(client.id)):\(OAuth.formValue(secret))"
      return TokenRequest(body: OAuth.form(fields), authorization: "Basic \(Data(pair.utf8).base64EncodedString())")
    }
    return TokenRequest(body: OAuth.form(fields), authorization: nil)
  }

  public struct Tokens: Equatable, Sendable {
    public let accessToken: String
    public let refreshToken: String?
    /// nil when the answer names no usable lifetime. The token then lasts until a 401.
    public let expiresAtMs: Int64?
    /// 60 seconds before the expiry, or half the lifetime when that is shorter.
    public let renewAtMs: Int64?
  }

  /// The tokens of the token endpoint's answer. No error repeats a value of it.
  public static func tokens(_ json: JSON, nowMs: Int64) throws -> Tokens {
    guard let token = json["access_token"]?.string, (8...OAuth.Limit.credential).contains(token.utf8.count),
      token.utf8.allSatisfy({ (0x21...0x7E).contains($0) })
    else { throw APIError("the sign-in server's answer has no usable access_token") }
    guard json["token_type"]?.string?.lowercased() == "bearer" else {
      throw APIError("the sign-in server's answer has a token_type that isn't Bearer")
    }
    let refresh = json["refresh_token"]?.string.flatMap { $0.isEmpty ? nil : $0 }
    guard (refresh?.utf8.count ?? 0) <= OAuth.Limit.credential else {
      throw APIError("the sign-in server's answer has a refresh_token over \(OAuth.Limit.credential) bytes")
    }
    guard let lifetime = OAuth.milliseconds(json["expires_in"]?.double), lifetime > 0,
      case (let expiresAtMs, false) = nowMs.addingReportingOverflow(lifetime)
    else { return Tokens(accessToken: token, refreshToken: refresh, expiresAtMs: nil, renewAtMs: nil) }
    return Tokens(
      accessToken: token, refreshToken: refresh, expiresAtMs: expiresAtMs,
      renewAtMs: expiresAtMs - min(60_000, lifetime / 2))
  }

  /// Why the sign-in server refused a request: the status and the OAuth `error` and `error_description`, never the rest
  /// of the body. It holds none of the secrets.
  public static func failure(status: Int, body: Data, secrets: [String] = []) -> String {
    OAuth.failure(of: "the sign-in server", status: status, body: body, secrets: secrets)
  }

  // MARK: The stored record

  /// What the Keychain holds for one signed-in extension.
  public struct Record: Codable, Equatable, Sendable {
    /// The full URL that the user signed in for.
    public var server: String
    /// The manifest's `clientId` at the sign-in. nil when sbd registered the client.
    public var manifestClientId: String?
    public var resource: String
    public var issuer: String
    public var clientId: String
    public var clientSecret: String?
    public var clientAuth: ClientAuth
    public var tokenEndpoint: String
    public var refreshToken: String?
    public var accessToken: String?
    public var expiresAtMs: Int64?
    public var renewAtMs: Int64?
    /// true when the sign-in used different hosts and sbd allowed them. nil for a sign-in on one host.
    public var hostsPassed: Bool?

    public init(
      server: String, manifestClientId: String?, resource: String, issuer: String, clientId: String,
      clientSecret: String?, clientAuth: ClientAuth, tokenEndpoint: String, refreshToken: String? = nil,
      accessToken: String? = nil, expiresAtMs: Int64? = nil, renewAtMs: Int64? = nil, hostsPassed: Bool? = nil
    ) {
      self.server = server
      self.manifestClientId = manifestClientId
      self.resource = resource
      self.issuer = issuer
      self.clientId = clientId
      self.clientSecret = clientSecret
      self.clientAuth = clientAuth
      self.tokenEndpoint = tokenEndpoint
      self.refreshToken = refreshToken
      self.accessToken = accessToken
      self.expiresAtMs = expiresAtMs
      self.renewAtMs = renewAtMs
      self.hostsPassed = hostsPassed
    }

    public var client: Client { Client(id: clientId, secret: clientSecret, auth: clientAuth) }

    /// Replaces the tokens. An answer without a refresh token keeps the earlier one.
    public mutating func take(_ tokens: Tokens) {
      refreshToken = tokens.refreshToken ?? refreshToken
      accessToken = tokens.accessToken
      expiresAtMs = tokens.expiresAtMs
      renewAtMs = tokens.renewAtMs
    }

    /// The record as base64 JSON.
    public func encoded() throws -> String { try JSONCoding.encoder.encode(self).base64EncodedString() }

    /// The record that `encoded` wrote, or nil for any other text. A line break at the end is fine.
    public static func decode(_ text: String) -> Record? {
      Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines))
        .flatMap { try? JSONCoding.decoder.decode(Record.self, from: $0) }
    }

    /// Whether the tokens belong to this exact server and client, and the token endpoint still passes the URL rule. A
    /// token endpoint on another host than the issuer's also needs `hostsPassed`, so a renewal never goes to a host that
    /// sbd didn't check.
    public func usable(for current: ExtensionManifest.Server, allowLoopback: Bool) -> Bool {
      guard let signIn = current.oauth else { return false }
      func host(_ text: String) -> String? {
        try? SignInHosts.text(of: MCPOAuth.url(text, allowLoopback: allowLoopback, at: "the sign-in"))
      }
      guard isSame(server, current.url.absoluteString), manifestClientId == signIn.clientId,
        let token = host(tokenEndpoint), let issuer = host(issuer)
      else { return false }
      return token == issuer || hostsPassed == true
    }
  }
}
