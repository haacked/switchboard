import CryptoKit
import Foundation
import Testing

@testable import SwitchboardCore

private func config(_ text: String) throws -> Config { try JSONCoding.decode(Config.self, from: text) }

/// A fixed clock in whole seconds, so an expiry from a JWT's `exp` compares exactly.
private let nowMs: Int64 = 1_800_000_000_000

private func base64URL(_ data: Data) -> String {
  data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    .replacingOccurrences(of: "=", with: "")
}

/// A three-part JWT whose payload holds the claims. The signature is not real, because sbd never checks it.
private func jwt(_ claims: [String: JSON]) -> String {
  let header = base64URL(Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8))
  let payload = base64URL(Data(JSON.object(claims).text.utf8))
  return "\(header).\(payload).sbtest-signature"
}

/// An id_token that expires at the second, or has no `exp` when nil.
private func idToken(exp: Int64? = nil, email: String? = "sbtest-user@example.com") -> String {
  var claims: [String: JSON] = ["sub": "sbtest-sub"]
  if let exp { claims["exp"] = .number(Double(exp)) }
  if let email { claims["email"] = .string(email) }
  return jwt(claims)
}

private func response(_ fields: [String: JSON]) -> ArgoCDTokenResponse { ArgoCDTokenResponse(json: .object(fields)) }

private let issuer = "https://cognito-idp.us-east-1.amazonaws.com/us-east-1_sbtest"

private func argoSettings(_ oidc: [String: JSON]) -> JSON {
  ["url": "http://argocd.example", "oidcConfig": .object(oidc)]
}

private let fullOIDC: [String: JSON] = [
  "name": "Cognito", "issuer": .string(issuer), "clientID": "sbtest-web-client",
  "cliClientID": "sbtest-cli-client", "scopes": ["openid", "profile", "email", "groups"],
]

private let discovery: [String: JSON] = [
  "issuer": .string(issuer),
  "authorization_endpoint": "https://sbtest.auth.us-east-1.amazoncognito.com/oauth2/authorize",
  "token_endpoint": "https://sbtest.auth.us-east-1.amazoncognito.com/oauth2/token",
]

private func oidc(_ settings: [String: JSON] = fullOIDC, discovery d: [String: JSON] = discovery) throws -> ArgoCDOIDC {
  try ArgoCDOIDC(settings: argoSettings(settings), discovery: .object(d))
}

/// RFC 7636 appendix B: the 32 octets of the example code_verifier.
private let rfcOctets: [UInt8] = [
  116, 24, 223, 180, 151, 153, 224, 37, 79, 250, 96, 125, 216, 173, 187, 186, 22, 212, 37, 77, 105, 214, 191, 240, 91,
  88, 5, 88, 83, 132, 141, 121,
]

private let base64URLAlphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")

// MARK: - Settings

/// The pure parts of sbd's ArgoCD login: settings, PKCE, OIDC discovery, the callback, tokens, and the stored login.
@Suite struct ArgoCDCoreTests {}

extension ArgoCDCoreTests {
  @Suite struct ArgoCDSettingsTests {
    @Test func settingsDefaults() throws {
      let s = try config("{}").argocd

      #expect(s.url == "http://argocd-internal.hedgehog-kitefin.ts.net")
      #expect(s.callbackPort == 8085)
      #expect(s.loginTimeoutSeconds == 180)
      #expect(s.security == "/usr/bin/security")
      #expect(s.open == "/usr/bin/open")
    }

    @Test func settingsOverrides() throws {
      let text = #"""
        {"argocd": {
          "url": "http://127.0.0.1:9", "callbackPort": 18085, "loginTimeoutSeconds": 2,
          "security": "/tmp/security-stub", "open": "/tmp/open-stub"
        }}
        """#

      let s = try config(text).argocd

      #expect(s.url == "http://127.0.0.1:9")
      #expect(s.callbackPort == 18085)
      #expect(s.loginTimeoutSeconds == 2)
      #expect(s.security == "/tmp/security-stub")
      #expect(s.open == "/tmp/open-stub")
    }

    @Test(arguments: ["{}", #"{"argocd": null}"#, #"{"argocd": {}}"#])
    func configWithoutArgoCD(_ text: String) throws {
      #expect(try config(text).argocd == ArgoCDSettings())
    }

    @Test func aPartialSectionKeepsTheOtherDefaults() throws {
      let s = try config(#"{"argocd": {"callbackPort": 18085}}"#).argocd

      #expect(s.callbackPort == 18085)
      #expect(s.url == ArgoCDSettings.defaultURL)
      #expect(s.loginTimeoutSeconds == 180)
    }

    @Test func theSectionRoundTripsThroughConfig() throws {
      var c = Config()
      c.argocd.url = "http://127.0.0.1:9"
      c.argocd.callbackPort = 18085
      c.argocd.loginTimeoutSeconds = 2
      c.argocd.security = "/tmp/security-stub"
      c.argocd.open = "/tmp/open-stub"

      let decoded = try JSONCoding.decode(Config.self, from: try JSON(encoding: c).text)

      #expect(decoded.argocd == c.argocd)
    }

    /// The redirect names the address that the listener binds, never `localhost`, which can resolve to ::1 first.
    @Test(arguments: [8085, 18085])
    func theRedirectURINamesTheLoopbackAddressAndTheCallbackPort(_ port: Int) {
      var s = ArgoCDSettings()
      s.callbackPort = port

      #expect(s.redirectURI == "http://127.0.0.1:\(port)/callback")
    }

    /// The account is the URL's host, with its port when it has one, so a test URL never names the real item.
    @Test(
      arguments: [
        Named(
          "theDefaultURLGivesItsHost",
          ("http://argocd-internal.hedgehog-kitefin.ts.net", "argocd-internal.hedgehog-kitefin.ts.net")),
        Named("aPortStaysInTheAccount", ("http://127.0.0.1:18080", "127.0.0.1:18080")),
        Named("aPathAndASlashLeaveTheAccount", ("https://argocd.example.com/argo/", "argocd.example.com")),
      ] as [Named<(String, String)>])
    func theKeychainAccountIsTheURLsHost(_ c: Named<(String, String)>) {
      var s = ArgoCDSettings()
      s.url = c.value.0

      #expect(s.keychainAccount == c.value.1)
    }

    @Test func aTestURLAndTheRealURLUseDifferentAccounts() {
      var test = ArgoCDSettings()
      test.url = "http://127.0.0.1:18080"

      #expect(test.keychainAccount != ArgoCDSettings().keychainAccount)
    }
  }
}

// MARK: - PKCE

extension ArgoCDCoreTests {
  @Suite struct ArgoCDPKCETests {
    /// RFC 7636 appendix B. The verifier is the 32 octets in base64url, and the challenge is base64url(SHA256(verifier)).
    @Test func pkceRFC7636Vector() {
      let pkce = ArgoCDPKCE.make { count in
        count == 32 ? Data(rfcOctets) : Data(repeating: 7, count: count)
      }

      #expect(pkce.verifier == "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
      #expect(pkce.challenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func theChallengeOfTheRFCVerifierMatchesTheRFC() {
      #expect(
        ArgoCDPKCE.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
          == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func pkceLengths() {
      var generator = SystemRandomNumberGenerator()
      let pkce = ArgoCDPKCE.make { count in Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
      }

      #expect(pkce.verifier.count == 43)
      #expect(pkce.challenge.count == 43)
      #expect(pkce.state.count == 22)
    }

    @Test func pkceAsksFor32BytesOfVerifierAnd16OfState() {
      var asked: [Int] = []

      _ = ArgoCDPKCE.make { count in
        asked.append(count)
        return Data(repeating: 1, count: count)
      }

      #expect(asked.sorted() == [16, 32])
    }

    /// Every byte value maps to base64url without padding, so no value needs escaping in the authorize URL.
    @Test func everyPartIsUnpaddedBase64URL() {
      let pkce = ArgoCDPKCE.make { count in Data((0..<count).map { UInt8(truncatingIfNeeded: 250 + $0) }) }

      for part in [pkce.verifier, pkce.challenge, pkce.state] {
        #expect(part.allSatisfy(base64URLAlphabet.contains), "\(part)")
      }
    }

    @Test func theStateDoesNotRepeatTheVerifier() {
      var generator = SystemRandomNumberGenerator()
      let pkce = ArgoCDPKCE.make { count in Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
      }

      #expect(!pkce.verifier.contains(pkce.state))
    }
  }
}

// MARK: - OIDC

extension ArgoCDCoreTests {
  @Suite struct ArgoCDOIDCTests {
    @Test func oidcPrefersCliClientID() throws {
      #expect(try oidc().clientID == "sbtest-cli-client")
    }

    /// ArgoCD omits an empty field, but a null or an empty string must not stop the login when `clientID` is there.
    @Test(arguments: [
      Named<JSON?>("absent", nil), Named<JSON?>("null", .null), Named<JSON?>("empty", .string("")),
    ])
    func oidcFallsBackToClientID(_ cli: Named<JSON?>) throws {
      var settings = fullOIDC
      settings["cliClientID"] = cli.value

      #expect(try oidc(settings).clientID == "sbtest-web-client")
    }

    @Test func oidcKeepsTheIssuerAndTheEndpoints() throws {
      let o = try oidc()

      #expect(o.issuer == issuer)
      #expect(
        o.authorizationEndpoint.absoluteString == "https://sbtest.auth.us-east-1.amazoncognito.com/oauth2/authorize")
      #expect(o.tokenEndpoint.absoluteString == "https://sbtest.auth.us-east-1.amazoncognito.com/oauth2/token")
    }

    @Test func oidcKeepsTheScopesThatArgoCDNames() throws {
      #expect(try oidc().scopes == ["openid", "profile", "email", "groups"])
    }

    @Test(arguments: [Named<JSON?>("absent", nil), Named<JSON?>("null", .null), Named<JSON?>("empty", .array([]))])
    func oidcDefaultsTheScopes(_ scopes: Named<JSON?>) throws {
      var settings = fullOIDC
      settings["scopes"] = scopes.value

      #expect(try oidc(settings).scopes == ["openid", "profile", "email"])
    }

    @Test(
      arguments: [
        Named("noClientID", ["issuer": JSON.string(issuer)]),
        Named("emptyClientIDs", ["issuer": JSON.string(issuer), "clientID": "", "cliClientID": ""]),
        Named("noIssuer", ["clientID": JSON.string("sbtest-web-client")]),
        Named("emptyIssuer", ["clientID": JSON.string("sbtest-web-client"), "issuer": ""]),
        Named("issuerNotAString", ["clientID": JSON.string("sbtest-web-client"), "issuer": 7]),
      ] as [Named<[String: JSON]>])
    func oidcRefusesSettingsWithoutAClientOrAnIssuer(_ c: Named<[String: JSON]>) {
      #expect(throws: (any Error).self) { try oidc(c.value) }
    }

    @Test func oidcRefusesSettingsWithoutAnOIDCSection() {
      #expect(throws: (any Error).self) {
        try ArgoCDOIDC(settings: ["url": "http://argocd.example"], discovery: .object(discovery))
      }
    }

    /// The discovery document must name the issuer that ArgoCD named, so a redirected or poisoned lookup can't swap the
    /// token endpoint.
    @Test(arguments: [
      Named<JSON?>("anotherPool", .string("https://cognito-idp.us-east-1.amazonaws.com/us-east-1_other")),
      Named<JSON?>("aLongerPool", .string(issuer + "x")),
      Named<JSON?>("anotherHost", .string("https://evil.example/us-east-1_sbtest")),
      Named<JSON?>("httpInsteadOfHttps", .string(issuer.replacingOccurrences(of: "https:", with: "http:"))),
      Named<JSON?>("absent", nil),
      Named<JSON?>("null", .null),
      Named<JSON?>("empty", .string("")),
    ])
    func oidcRefusesIssuerMismatch(_ named: Named<JSON?>) {
      var d = discovery
      d["issuer"] = named.value

      #expect(throws: (any Error).self) { try oidc(discovery: d) }
    }

    @Test(
      arguments: ["authorization_endpoint", "token_endpoint"],
      [JSON?.none, .null, .string(""), .string("/oauth2/x"), 7])
    func oidcRefusesAMissingEndpoint(key: String, value: JSON?) {
      var d = discovery
      d[key] = value

      #expect(throws: (any Error).self) { try oidc(discovery: d) }
    }

    /// Plain http passes only on 127.0.0.1, which the tests use.
    @Test(
      arguments: ["authorization_endpoint", "token_endpoint"],
      [
        "http://sbtest.auth.us-east-1.amazoncognito.com/oauth2/x", "http://localhost/oauth2/x",
        "http://127.0.0.2/oauth2/x", "http://127.0.0.1.example.com/oauth2/x", "http://[::1]/oauth2/x",
        "ftp://sbtest.auth.us-east-1.amazoncognito.com/oauth2/x",
      ])
    func oidcRefusesPlainHTTPEndpoint(key: String, endpoint: String) {
      var d = discovery
      d[key] = .string(endpoint)

      #expect(throws: (any Error).self) { try oidc(discovery: d) }
    }

    @Test func oidcAllowsLoopbackHTTP() throws {
      let local = "http://127.0.0.1:18080/idp"
      var settings = fullOIDC
      settings["issuer"] = .string(local)
      let d: [String: JSON] = [
        "issuer": .string(local), "authorization_endpoint": .string(local + "/authorize"),
        "token_endpoint": .string(local + "/token"),
      ]

      let o = try oidc(settings, discovery: d)

      #expect(o.tokenEndpoint.absoluteString == local + "/token")
    }

    @Test(arguments: [issuer, issuer + "/"])
    func theDiscoveryURLIsUnderTheIssuer(_ named: String) {
      #expect(
        ArgoCDOIDC.discoveryURL(issuer: named)?.absoluteString == issuer + "/.well-known/openid-configuration")
    }

    // MARK: The authorize URL

    private static let pkce = ArgoCDPKCE(
      verifier: "sbtest-verifier-never-in-the-url", challenge: "sbtest-challenge", state: "sbtest-state")

    private func items(_ url: URL) -> [String: [String]] {
      let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
      return Dictionary(grouping: items, by: \.name).mapValues { $0.map { $0.value ?? "" } }
    }

    @Test func authorizeURLItems() throws {
      let url = try oidc().authorizeURL(redirectURI: "http://127.0.0.1:8085/callback", pkce: Self.pkce)

      #expect(
        items(url) == [
          "response_type": ["code"], "client_id": ["sbtest-cli-client"],
          "redirect_uri": ["http://127.0.0.1:8085/callback"], "scope": ["openid profile email groups"],
          "state": ["sbtest-state"], "code_challenge": ["sbtest-challenge"], "code_challenge_method": ["S256"],
        ])
    }

    @Test func authorizeURLGoesToTheAuthorizationEndpoint() throws {
      let url = try oidc().authorizeURL(redirectURI: "http://127.0.0.1:8085/callback", pkce: Self.pkce)

      #expect(url.absoluteString.hasPrefix("https://sbtest.auth.us-east-1.amazoncognito.com/oauth2/authorize?"))
    }

    @Test func authorizeURLHoldsNoRawSpaceAndNoVerifier() throws {
      let url = try oidc().authorizeURL(redirectURI: "http://127.0.0.1:8085/callback", pkce: Self.pkce)

      #expect(!url.absoluteString.contains(" "))
      #expect(!url.absoluteString.contains("sbtest-verifier-never-in-the-url"))
    }

    @Test func authorizeURLKeepsEndpointQuery() throws {
      var d = discovery
      d["authorization_endpoint"] =
        "https://sbtest.auth.us-east-1.amazoncognito.com/oauth2/authorize?identity_provider=Google"

      let url = try oidc(discovery: d).authorizeURL(redirectURI: "http://127.0.0.1:8085/callback", pkce: Self.pkce)

      #expect(items(url)["identity_provider"] == ["Google"])
      #expect(items(url)["state"] == ["sbtest-state"])
    }
  }
}

// MARK: - The callback

/// What `ArgoCDCallback.parse` must answer. `idpError` carries text, so a case names only its kind.
enum ArgoCDCallbackKind: String, Sendable {
  case code, idpError, stateMismatch, notCallback

  init(_ c: ArgoCDCallback) {
    switch c {
    case .code: self = .code
    case .idpError: self = .idpError
    case .stateMismatch: self = .stateMismatch
    case .notCallback: self = .notCallback
    }
  }
}

private let goodState = "Zm9vYmFyLWJhei1xdXV4LQ"

/// Every byte of the state as %XX, which decodes to the state.
private let encodedState = goodState.utf8.map { String(format: "%%%02X", $0) }.joined()

extension ArgoCDCoreTests {
  @Suite struct ArgoCDCallbackTests {
    /// Sbd exchanges a code only from a callback whose one state equals the login's state.
    @Test(
      arguments: [
        Named("matchingState", ("/callback?code=c1&state=\(goodState)", ArgoCDCallbackKind.code)),
        Named("matchingStateFirst", ("/callback?state=\(goodState)&code=c1", ArgoCDCallbackKind.code)),
        Named("percentEncodedState", ("/callback?code=c1&state=\(encodedState)", ArgoCDCallbackKind.code)),
        Named("wrongState", ("/callback?code=c1&state=sbtest-wrong-state", ArgoCDCallbackKind.stateMismatch)),
        Named(
          "stateWithOtherCase", ("/callback?code=c1&state=\(goodState.lowercased())", ArgoCDCallbackKind.stateMismatch)),
        Named("statePrefix", ("/callback?code=c1&state=\(goodState.dropLast())", ArgoCDCallbackKind.stateMismatch)),
        Named("stateWithMore", ("/callback?code=c1&state=\(goodState)x", ArgoCDCallbackKind.stateMismatch)),
        Named("noState", ("/callback?code=c1", ArgoCDCallbackKind.stateMismatch)),
        Named("emptyState", ("/callback?code=c1&state=", ArgoCDCallbackKind.stateMismatch)),
        Named("stateWithoutValue", ("/callback?code=c1&state", ArgoCDCallbackKind.stateMismatch)),
        Named(
          "twoMatchingStates",
          ("/callback?code=c1&state=\(goodState)&state=\(goodState)", ArgoCDCallbackKind.stateMismatch)
        ),
        Named(
          "aWrongStateThenTheRightOne",
          ("/callback?code=c1&state=bad&state=\(goodState)", ArgoCDCallbackKind.stateMismatch)
        ),
        Named(
          "anEmptyStateThenTheRightOne",
          ("/callback?code=c1&state=&state=\(goodState)", ArgoCDCallbackKind.stateMismatch)
        ),
        Named(
          "aValuelessStateThenTheRightOne",
          ("/callback?state&state=\(goodState)&code=c1", ArgoCDCallbackKind.stateMismatch)
        ),
        Named(
          "theRightStateThenAValuelessOne",
          ("/callback?state=\(goodState)&state&code=c1", ArgoCDCallbackKind.stateMismatch)
        ),
        Named(
          "errorWithTheRightState", ("/callback?error=access_denied&state=\(goodState)", ArgoCDCallbackKind.idpError)),
        Named("errorWithAWrongState", ("/callback?error=access_denied&state=bad", ArgoCDCallbackKind.stateMismatch)),
        Named("errorWithNoState", ("/callback?error=access_denied", ArgoCDCallbackKind.stateMismatch)),
        Named(
          "errorAndCodeWithTheRightState",
          ("/callback?error=access_denied&code=c1&state=\(goodState)", ArgoCDCallbackKind.idpError)),
        Named("codeMissing", ("/callback?state=\(goodState)", ArgoCDCallbackKind.idpError)),
        Named("codeEmpty", ("/callback?code=&state=\(goodState)", ArgoCDCallbackKind.idpError)),
        Named("anotherPath", ("/other?code=c1&state=\(goodState)", ArgoCDCallbackKind.notCallback)),
        Named("aLongerPath", ("/callback/more?code=c1&state=\(goodState)", ArgoCDCallbackKind.notCallback)),
        Named("aPathThatStartsTheSame", ("/callbacks?code=c1&state=\(goodState)", ArgoCDCallbackKind.notCallback)),
        Named("theRoot", ("/", ArgoCDCallbackKind.notCallback)),
        Named("aFavicon", ("/favicon.ico", ArgoCDCallbackKind.notCallback)),
      ] as [Named<(String, ArgoCDCallbackKind)>])
    func callbackStates(_ c: Named<(String, ArgoCDCallbackKind)>) {
      let (target, kind) = c.value

      #expect(ArgoCDCallbackKind(ArgoCDCallback.parse(target: target, expectedState: goodState)) == kind)
    }

    @Test func theCodeComesBackPercentDecoded() {
      #expect(
        ArgoCDCallback.parse(target: "/callback?code=a%2Fb%3Dc&state=\(goodState)", expectedState: goodState)
          == .code("a/b=c"))
    }

    /// A login whose state is empty matches nothing, not even an empty state in the callback.
    @Test(arguments: ["/callback?code=c1&state=", "/callback?code=c1"])
    func anEmptyExpectedStateMatchesNothing(_ target: String) {
      #expect(ArgoCDCallback.parse(target: target, expectedState: "") == .stateMismatch)
    }

    @Test func idpErrorNamesTheErrorAndItsDescription() {
      let c = ArgoCDCallback.parse(
        target: "/callback?error=access_denied&error_description=User%20cancelled&state=\(goodState)",
        expectedState: goodState)

      guard case .idpError(let text) = c else {
        Issue.record("\(c)")
        return
      }
      #expect(text.contains("access_denied"))
      #expect(text.contains("User cancelled"))
    }

    /// The IdP's text reaches sb's output and sbd's log, so it goes on one line without terminal codes, and each value
    /// stops at 200 characters, an ellipsis included.
    @Test func idpErrorIsCleaned() {
      let long = String(repeating: "x", count: 300)
      let c = ArgoCDCallback.parse(
        target: "/callback?error=bad%0Aline%1B%5B31m&error_description=\(long)&state=\(goodState)",
        expectedState: goodState)

      guard case .idpError(let text) = c else {
        Issue.record("\(c)")
        return
      }
      #expect(!text.contains("\n"))
      #expect(!text.contains("\u{1B}"))
      #expect(text.contains("bad line"))
      #expect(!text.contains("[31m"))
      #expect(text.contains(String(repeating: "x", count: 199) + "…"))
      #expect(!text.contains(String(repeating: "x", count: 200)))
    }

    /// A callback with the right state but an IdP error carries no code into the message.
    @Test func idpErrorHoldsNoCode() {
      let c = ArgoCDCallback.parse(
        target: "/callback?error=server_error&code=sbtest-code-leak&state=\(goodState)", expectedState: goodState)

      #expect(!"\(c)".contains("sbtest-code-leak"))
    }
  }
}

// MARK: - Tokens

extension ArgoCDCoreTests {
  @Suite struct ArgoCDTokenTests {
    @Test func expiryFromExpClaim() throws {
      let exp = nowMs / 1000 + 28_800
      let r = response(["id_token": .string(idToken(exp: exp)), "refresh_token": "r", "expires_in": 3600])

      let (session, _) = try r.session(previousRefreshToken: nil, nowMs: nowMs)

      #expect(session.expiresAtMs == exp * 1000)
    }

    @Test(arguments: [Named<JSON>("number", 1800), Named<JSON>("string", "1800")])
    func expiryFromExpiresIn(_ expiresIn: Named<JSON>) throws {
      let r = response(["id_token": .string(idToken()), "refresh_token": "r", "expires_in": expiresIn.value])

      let (session, _) = try r.session(previousRefreshToken: nil, nowMs: nowMs)

      #expect(session.expiresAtMs == nowMs + 1_800_000)
    }

    /// With no `exp` and no usable `expires_in`, the session lasts an hour.
    @Test(arguments: [
      Named<JSON?>("zero", 0), Named<JSON?>("null", .null), Named<JSON?>("missing", nil), Named<JSON?>("negative", -5),
      Named<JSON?>("text", "soon"),
    ])
    func expiryDefault(_ expiresIn: Named<JSON?>) throws {
      var fields: [String: JSON] = ["id_token": .string(idToken()), "refresh_token": "r"]
      fields["expires_in"] = expiresIn.value

      let (session, _) = try response(fields).session(previousRefreshToken: nil, nowMs: nowMs)

      #expect(session.expiresAtMs == nowMs + 3_600_000)
    }

    /// An id_token that is not a JWT, or whose `exp` is not a number, falls back to `expires_in`.
    @Test(
      arguments: [
        Named("notAJWT", "sbtest-opaque-id-token"),
        Named("expAsText", jwt(["exp": .string(String(nowMs / 1000 + 28_800))])),
        Named("badPayload", "eyJhbGciOiJub25lIn0.!!!.sig"),
      ] as [Named<String>])
    func anUnreadableExpFallsBackToExpiresIn(_ token: Named<String>) throws {
      let r = response(["id_token": .string(token.value), "refresh_token": "r", "expires_in": 1800])

      let (session, _) = try r.session(previousRefreshToken: nil, nowMs: nowMs)

      #expect(session.expiresAtMs == nowMs + 1_800_000)
    }

    /// `token()` hands out the id_token only while it has more than 60 s left.
    @Test(
      arguments: [
        Named("61sLeft", (61_000 as Int64, false)), Named("60sLeft", (60_000 as Int64, true)),
        Named("59sLeft", (59_000 as Int64, true)), Named("expired", (-1_000 as Int64, true)),
      ] as [Named<(Int64, Bool)>])
    func needsRefreshAt60Seconds(_ c: Named<(Int64, Bool)>) throws {
      let r = response(["id_token": .string(idToken()), "refresh_token": "r", "expires_in": 3600])
      let (session, _) = try r.session(previousRefreshToken: nil, nowMs: nowMs)

      #expect(session.needsRefresh(nowMs: session.expiresAtMs - c.value.0) == c.value.1)
    }

    @Test(arguments: [Named<JSON?>("absent", nil), Named<JSON?>("null", .null), Named<JSON?>("empty", .string(""))])
    func refreshKeepsPreviousTokenWhenAbsent(_ refresh: Named<JSON?>) throws {
      var fields: [String: JSON] = ["id_token": .string(idToken())]
      fields["refresh_token"] = refresh.value

      let (_, kept) = try response(fields).session(previousRefreshToken: "sbtest-refresh-old", nowMs: nowMs)

      #expect(kept == "sbtest-refresh-old")
    }

    @Test func refreshTakesRotatedToken() throws {
      let r = response(["id_token": .string(idToken()), "refresh_token": "sbtest-refresh-new"])

      let (_, kept) = try r.session(previousRefreshToken: "sbtest-refresh-old", nowMs: nowMs)

      #expect(kept == "sbtest-refresh-new")
    }

    @Test(arguments: [Named<JSON?>("absent", nil), Named<JSON?>("null", .null), Named<JSON?>("empty", .string(""))])
    func loginWithoutRefreshTokenFails(_ refresh: Named<JSON?>) {
      var fields: [String: JSON] = ["id_token": .string(idToken())]
      fields["refresh_token"] = refresh.value

      #expect {
        try response(fields).session(previousRefreshToken: nil, nowMs: nowMs)
      } throws: { error in
        "\(error)".contains("the IdP sent no refresh token, so the login can't outlast the id_token")
      }
    }

    @Test(arguments: [Named<JSON?>("absent", nil), Named<JSON?>("null", .null), Named<JSON?>("empty", .string(""))])
    func aResponseWithoutAnIDTokenFails(_ id: Named<JSON?>) {
      var fields: [String: JSON] = ["refresh_token": "r"]
      fields["id_token"] = id.value

      #expect(throws: (any Error).self) { try response(fields).session(previousRefreshToken: "old", nowMs: nowMs) }
    }

    @Test func theSessionUserIsTheEmailClaim() throws {
      let r = response(["id_token": .string(idToken(email: "sbtest-user@example.com")), "refresh_token": "r"])

      let (session, _) = try r.session(previousRefreshToken: nil, nowMs: nowMs)

      #expect(session.user == "sbtest-user@example.com")
    }

    @Test func theSessionKeepsTheIDToken() throws {
      let token = idToken(exp: nowMs / 1000 + 3600)
      let r = response(["id_token": .string(token), "refresh_token": "r"])

      let (session, _) = try r.session(previousRefreshToken: nil, nowMs: nowMs)

      #expect(session.idToken == token)
    }

    // MARK: Parity

    /// One token response shape, which both the login and the refresh must read the same way.
    struct Shape: Sendable, CustomTestStringConvertible {
      var testDescription: String
      var exp: Int64?
      var expiresIn: JSON?
      var refreshToken: JSON?

      var fields: [String: JSON] {
        var f: [String: JSON] = ["id_token": .string(idToken(exp: exp)), "token_type": "Bearer"]
        f["expires_in"] = expiresIn
        f["refresh_token"] = refreshToken
        return f
      }
    }

    static let shapes: [Shape] = {
      let exps: [(String, Int64?)] = [("exp", nowMs / 1000 + 28_800), ("noExp", nil)]
      let expiresIns: [(String, JSON?)] = [
        ("expiresIn1800", 1800), ("expiresIn0", 0), ("expiresInNull", .null), ("expiresInMissing", nil),
        ("expiresInText", "1800"),
      ]
      let refreshes: [(String, JSON?)] = [
        ("rotated", "sbtest-refresh-new"), ("noRefresh", nil), ("nullRefresh", .null),
      ]
      return exps.flatMap { exp in
        expiresIns.flatMap { expiresIn in
          refreshes.map { refresh in
            Shape(
              testDescription: "\(exp.0) \(expiresIn.0) \(refresh.0)", exp: exp.1, expiresIn: expiresIn.1,
              refreshToken: refresh.1)
          }
        }
      }
    }()

    /// Both grants read the expiry by one rule, and each keeps the newest refresh token the IdP sent. A login
    /// with no refresh token fails, where a refresh keeps the one it sent.
    @Test(arguments: ArgoCDTokenTests.shapes)
    func loginAndRefreshParity(_ shape: Shape) throws {
      let r = response(shape.fields)
      let sent = shape.refreshToken?.string

      let refreshed = try r.session(previousRefreshToken: "sbtest-refresh-old", nowMs: nowMs)
      let login = Result { try r.session(previousRefreshToken: nil, nowMs: nowMs) }

      #expect(refreshed.refreshToken == (sent ?? "sbtest-refresh-old"))
      if let sent {
        let loggedIn = try login.get()
        #expect(loggedIn.session == refreshed.session)
        #expect(loggedIn.refreshToken == sent)
      } else {
        #expect(throws: (any Error).self) { try login.get() }
      }
    }

    // MARK: Token endpoint failures

    @Test(
      arguments: [
        Named(
          "jsonWithEchoedSecrets",
          #"{"error":"invalid_grant","error_description":"Refresh Token has been revoked","refresh_token":"sbtest-refresh-leak","id_token":"sbtest-idtoken-leak","debug":"code=sbtest-code-leak verifier=sbtest-verifier-leak"}"#
        ),
        Named(
          "notJSON",
          "upstream said: refresh_token=sbtest-refresh-leak id_token=sbtest-idtoken-leak sbtest-code-leak sbtest-verifier-leak"
        ),
      ] as [Named<String>])
    func tokenEndpointErrorOmitsBody(_ body: Named<String>) {
      let text = ArgoCDTokenResponse.failure(status: 400, body: Data(body.value.utf8))

      #expect(text.contains("400"))
      for secret in ["sbtest-refresh-leak", "sbtest-idtoken-leak", "sbtest-code-leak", "sbtest-verifier-leak"] {
        #expect(!text.contains(secret), "\(text)")
      }
    }

    @Test func tokenEndpointErrorNamesTheOAuthFields() {
      let body = #"{"error":"invalid_grant","error_description":"Refresh Token has been revoked"}"#

      let text = ArgoCDTokenResponse.failure(status: 400, body: Data(body.utf8))

      #expect(text.contains("invalid_grant"))
      #expect(text.contains("Refresh Token has been revoked"))
    }

    @Test func tokenEndpointErrorCleansTheOAuthFields() {
      let long = String(repeating: "y", count: 300)
      let body = #"{"error":"bad\nline","error_description":"\#(long)"}"#

      let text = ArgoCDTokenResponse.failure(status: 400, body: Data(body.utf8))

      #expect(!text.contains("\n"))
      #expect(!text.contains(String(repeating: "y", count: 201)))
    }
  }
}

// MARK: - JWT claims

extension ArgoCDCoreTests {
  @Suite struct ArgoCDJWTTests {
    @Test func claimsReadThePayloadWithoutPadding() {
      let token = jwt(["exp": 1_800_000_000, "email": "sbtest-user@example.com"])

      let claims = ArgoCD.claims(ofJWT: token)

      #expect(claims?["exp"]?.double == 1_800_000_000)
      #expect(claims?["email"]?.string == "sbtest-user@example.com")
    }

    @Test(arguments: [
      "", "one", "one.two", "a.b.c.d", "eyJhbGciOiJub25lIn0.!!!.sig", "eyJhbGciOiJub25lIn0.bm90IGpzb24.sig",
    ])
    func aTokenThatIsNotAJWTHasNoClaims(_ token: String) {
      #expect(ArgoCD.claims(ofJWT: token) == nil)
    }
  }
}

// MARK: - Stored login

extension ArgoCDCoreTests {
  @Suite struct ArgoCDStoredLoginTests {
    @Test func storedLoginRoundTrip() throws {
      let login = ArgoCDStoredLogin(
        refreshToken: "sbtest-refresh-" + String(repeating: "r", count: 1800), user: "sbtest-user@example.com",
        loggedInAtMs: nowMs)

      #expect(ArgoCDStoredLogin.decode(try login.encoded()) == login)
    }

    @Test func storedLoginWithoutAUserRoundTrips() throws {
      let login = ArgoCDStoredLogin(refreshToken: "sbtest-refresh-x", user: nil, loggedInAtMs: nowMs)

      #expect(ArgoCDStoredLogin.decode(try login.encoded()) == login)
    }

    /// `security find-generic-password -w` prints the value with a newline.
    @Test func storedLoginReadsTheTextThatSecurityPrints() throws {
      let login = ArgoCDStoredLogin(refreshToken: "sbtest-refresh-x", user: "u", loggedInAtMs: nowMs)

      #expect(ArgoCDStoredLogin.decode(try login.encoded() + "\n") == login)
    }

    /// The Keychain line takes only base64 characters, so the encoded login must hold nothing else.
    @Test func theEncodedLoginIsBase64Only() throws {
      let login = ArgoCDStoredLogin(
        refreshToken: "sbtest-refresh-\"quoted\" \\ and\nnewline", user: "a b@example.com", loggedInAtMs: nowMs)
      let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=")

      #expect(try login.encoded().allSatisfy(alphabet.contains))
    }

    @Test(
      arguments: [
        Named("empty", ""),
        Named("notBase64", "not base64 at all!"),
        Named("base64OfText", Data("hello".utf8).base64EncodedString()),
        Named("base64OfNull", Data("null".utf8).base64EncodedString()),
        Named("base64OfAnEmptyObject", Data("{}".utf8).base64EncodedString()),
        Named("base64OfAWrongType", Data(#"{"refreshToken":7,"loggedInAtMs":1}"#.utf8).base64EncodedString()),
        Named("base64OfAnArray", Data("[1,2]".utf8).base64EncodedString()),
        Named("rawJSON", #"{"refreshToken":"r","loggedInAtMs":1}"#),
      ] as [Named<String>])
    func storedLoginGarbage(_ text: Named<String>) {
      #expect(ArgoCDStoredLogin.decode(text.value) == nil)
    }
  }
}

// MARK: - Status

extension ArgoCDCoreTests {
  @Suite struct ArgoCDStatusTests {
    private let url = "http://argocd-internal.hedgehog-kitefin.ts.net"

    @Test func theLoggedInLineNamesTheURLAndTheUser() {
      #expect(
        ArgoCDStatus(state: .loggedIn, url: url, user: "sbtest-user").line
          == "Logged in to ArgoCD at \(url) as sbtest-user.")
    }

    @Test func theLoggedOutLineSaysToLogIn() {
      #expect(ArgoCDStatus(state: .loggedOut, url: url).line == "Not logged in to ArgoCD. Run sb argocd login.")
    }

    @Test func theExpiredLineSaysToLogIn() {
      #expect(ArgoCDStatus(state: .expired, url: url).line == "The ArgoCD login expired. Run sb argocd login.")
    }

    @Test func theUnreachableLineNamesTheErrorAndTailscale() {
      let line = ArgoCDStatus(state: .unreachable, url: url, message: "connection refused").line

      #expect(
        line == "Can't reach ArgoCD at \(url): connection refused. It is on the PostHog tailnet, so check Tailscale.")
    }

    @Test func theJSONUsesTheWireNames() throws {
      let status = ArgoCDStatus(state: .loggedIn, url: url, user: "u", message: "m", expiresAtMs: 5)

      let json = try JSON(encoding: status)

      #expect(json["state"] == "loggedIn")
      #expect(json["url"] == .string(url))
      #expect(json["user"] == "u")
      #expect(json["message"] == "m")
      #expect(json["expiresAtMs"] == 5)
    }

    @Test(arguments: [ArgoCDStatus.State.loggedIn, .loggedOut, .expired, .unreachable])
    func everyStateRoundTrips(_ state: ArgoCDStatus.State) throws {
      let status = ArgoCDStatus(state: state, url: url)

      #expect(try JSONCoding.decode(ArgoCDStatus.self, from: try JSON(encoding: status).text) == status)
    }

    @Test func theLoginStartRoundTrips() throws {
      let start = ArgoCDLoginStart(
        id: "i", url: "https://idp/authorize?state=s", timeoutSeconds: 180, opened: false, openError: "e")

      #expect(try JSONCoding.decode(ArgoCDLoginStart.self, from: try JSON(encoding: start).text) == start)
    }
  }
}
