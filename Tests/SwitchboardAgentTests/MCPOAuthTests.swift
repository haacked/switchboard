import Foundation
import Testing

@testable import SwitchboardCore

private let serverText = "https://tickets.example.com/mcp"
private let issuerText = "https://auth.example.com/tenant1"
private let redirectURI = "http://127.0.0.1:49152/callback"
private let nowMs: Int64 = 1_800_000_000_000

private let resourceJSON: [String: JSON] = [
  "resource": .string(serverText), "authorization_servers": [.string(issuerText)],
  "scopes_supported": ["read", "write"],
]

private let serverJSON: [String: JSON] = [
  "issuer": .string(issuerText), "authorization_endpoint": "https://auth.example.com/tenant1/authorize",
  "token_endpoint": "https://auth.example.com/tenant1/token",
  "registration_endpoint": "https://auth.example.com/tenant1/register", "code_challenge_methods_supported": ["S256"],
]

extension [String: JSON] {
  /// The object with the key set, or left out for nil.
  fileprivate func with(_ key: String, _ value: JSON?) -> JSON {
    var copy = self
    copy[key] = value
    return .object(copy)
  }
}

private func resource(
  _ json: JSON = .object(resourceJSON), server: String = serverText, from source: MCPOAuth.ResourceMetadata.Source,
  allowLoopback: Bool = false
) throws -> MCPOAuth.ResourceMetadata {
  try MCPOAuth.resourceMetadata(
    json, server: try #require(URL(string: server)), from: source, allowLoopback: allowLoopback)
}

private func metadata(_ json: JSON = .object(serverJSON), issuer: String = issuerText, allowLoopback: Bool = false)
  throws -> MCPOAuth.ServerMetadata
{ try MCPOAuth.serverMetadata(json, issuer: issuer, allowLoopback: allowLoopback) }

private func manifest(_ url: String, oauth: JSON? = nil, allowLoopback: Bool = false) throws -> ExtensionManifest {
  var server: [String: JSON] = ["transport": "http", "url": .string(url), "auth": "oauth"]
  server["oauth"] = oauth
  let json: JSON = [
    "schema": 1, "id": "acme.tickets", "name": "Tickets", "version": "1.0.0", "server": .object(server),
    "list": ["tool": "list_tickets", "rows": "$.tickets", "views": [["id": "open", "title": "Open"]]],
    "item": ["id": "$.key", "title": "$.summary"],
  ]
  return try ExtensionManifest(text: json.text, allowLoopback: allowLoopback)
}

/// Checks that the body throws an error whose text holds each of the texts.
private func expectRefused(
  naming texts: [String], sourceLocation: SourceLocation = #_sourceLocation, _ body: () throws -> Void
) {
  let error = #expect(throws: APIError.self, sourceLocation: sourceLocation, performing: body)
  guard let message = error?.description else { return }
  for text in texts { #expect(message.contains(text), "\(message)", sourceLocation: sourceLocation) }
}

/// The fields of a form body, where a raw + is a space.
private func fields(_ body: Data) throws -> [String: [String]] {
  var components = URLComponents()
  components.percentEncodedQuery = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "+", with: "%20")
  return Dictionary(grouping: components.queryItems ?? [], by: \.name).mapValues { $0.map { $0.value ?? "" } }
}

private func fields(_ url: URL) throws -> [String: [String]] {
  try fields(Data((URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery ?? "").utf8))
}

@Suite struct MCPOAuthTests {}

// MARK: - The challenge

extension MCPOAuthTests {
  @Suite struct ChallengeTests {
    private static let url = "https://tickets.example.com/.well-known/oauth-protected-resource/mcp"

    @Test(
      arguments: [
        Named("quoted", #"Bearer resource_metadata="\#(url)", scope="read write""#),
        Named("lowercase scheme", #"bearer resource_metadata="\#(url)", scope="read write""#),
        Named("uppercase scheme", #"BEARER resource_metadata="\#(url)", scope="read write""#),
        Named("a parameter name in capitals", #"Bearer Resource_Metadata="\#(url)", SCOPE="read write""#),
        Named("no space after the comma", #"Bearer scope="read write",resource_metadata="\#(url)""#),
        Named("space around the equals sign", #"Bearer resource_metadata = "\#(url)" , scope = "read write""#),
        Named(
          "a comma and an escaped quote in another value",
          #"Bearer realm="Acme, \"the\" tickets", resource_metadata="\#(url)", scope="read write""#),
        Named(
          "after another challenge", #"Basic realm="acme", Bearer resource_metadata="\#(url)", scope="read write""#),
        Named(
          "before another challenge", #"Bearer resource_metadata="\#(url)", scope="read write", Basic realm="acme""#),
        Named(
          "after a challenge with a token", #"Negotiate YWJj==, Bearer resource_metadata="\#(url)", scope="read write""#
        ),
        Named(
          "another URL inside a quoted value",
          #"Bearer realm="x, resource_metadata=https://other.example.com/", resource_metadata="\#(url)", scope="read write""#
        ),
        Named(
          "another URL after an escaped quote",
          #"Bearer realm="x\", resource_metadata=\"https://other.example.com/", resource_metadata="\#(url)", scope="read write""#
        ),
        Named(
          "another scheme's parameters",
          #"DPoP resource_metadata="https://other.example.com/", scope="admin", Bearer resource_metadata="\#(url)", scope="read write""#
        ),
      ] as [Named<String>])
    func theBearerChallengeGivesItsURLAndScope(_ header: Named<String>) throws {
      let challenge = try #require(MCPOAuth.challenge(header.value))

      #expect(try challenge.resourceMetadataURL(allowLoopback: false)?.absoluteString == Self.url)
      #expect(challenge.scope == "read write")
    }

    @Test func aValueWithoutQuotesIsRead() {
      #expect(MCPOAuth.challenge("Bearer scope=read, error=invalid_token")?.scope == "read")
    }

    @Test(arguments: [
      Named("no parameters", "Bearer"), Named("empty", ""), Named("only a space", " "), Named("a comma", ","),
      Named(
        "only another scheme", #"Basic realm="acme", resource_metadata="https://other.example.com/", scope="read""#),
      Named(
        "a scheme that starts with Bearer", #"BearerX resource_metadata="https://other.example.com/", scope="read""#),
      Named("a quoted Bearer", #"Basic realm="Bearer resource_metadata=https://other.example.com/, scope=read""#),
      Named("a quote that never ends", #"Bearer resource_metadata="https://other.example.com/, scope=read"#),
    ])
    func aHeaderWithoutAUsableBearerParameterGivesNothing(_ header: Named<String>) throws {
      let challenge = MCPOAuth.challenge(header.value)

      #expect(try challenge?.resourceMetadataURL(allowLoopback: false) == nil)
      #expect(challenge?.scope == nil)
    }

    @Test(arguments: ["scope", "SCOPE"])
    func aScopeGivenTwiceCountsAsAbsentAndTheURLStays(_ second: String) throws {
      let header = #"Bearer scope="read", resource_metadata="\#(Self.url)", \#(second)="read""#
      let challenge = try #require(MCPOAuth.challenge(header))

      #expect(challenge.scope == nil)
      #expect(try challenge.resourceMetadataURL(allowLoopback: false)?.absoluteString == Self.url)
    }

    @Test(arguments: ["resource_metadata", "Resource_Metadata"])
    func aURLGivenTwiceCountsAsAbsentAndTheScopeStays(_ second: String) throws {
      let header = #"Bearer resource_metadata="\#(Self.url)", scope="read", \#(second)="https://other.example.com/""#
      let challenge = try #require(MCPOAuth.challenge(header))

      #expect(try challenge.resourceMetadataURL(allowLoopback: false) == nil)
      #expect(challenge.scope == "read")
    }

    @Test func theFirstOfTwoBearerChallengesIsUsed() throws {
      let header =
        #"Bearer resource_metadata="\#(Self.url)", Bearer resource_metadata="https://other.example.com/", scope="admin""#
      let challenge = try #require(MCPOAuth.challenge(header))

      #expect(try challenge.resourceMetadataURL(allowLoopback: false)?.absoluteString == Self.url)
      #expect(challenge.scope == nil)
    }

    @Test(arguments: [
      Named("a quote", #"read \"admin"#), Named("a backslash", #"read \\admin"#),
      Named("a letter with an accent", "r\u{E9}ad"), Named("a tab", "read\tadmin"), Named("a DEL", "read\u{7F}"),
    ])
    func aScopeWithAForbiddenCharacterIsDroppedAndTheURLStays(_ scope: Named<String>) throws {
      let challenge = try #require(
        MCPOAuth.challenge(#"Bearer scope="\#(scope.value)", resource_metadata="\#(Self.url)""#))

      #expect(challenge.scope == nil)
      #expect(try challenge.resourceMetadataURL(allowLoopback: false)?.absoluteString == Self.url)
    }
  }
}

// MARK: - The well-known URLs

extension MCPOAuthTests {
  @Suite struct WellKnownTests {
    @Test(
      arguments: [
        (
          "https://example.com/public/mcp",
          [
            "https://example.com/.well-known/oauth-protected-resource/public/mcp",
            "https://example.com/.well-known/oauth-protected-resource",
          ]
        ),
        (
          "https://example.com:8443/mcp",
          [
            "https://example.com:8443/.well-known/oauth-protected-resource/mcp",
            "https://example.com:8443/.well-known/oauth-protected-resource",
          ]
        ), ("https://example.com", ["https://example.com/.well-known/oauth-protected-resource"]),
        ("https://example.com/", ["https://example.com/.well-known/oauth-protected-resource"]),
        (
          "https://example.com/mcp/",
          [
            "https://example.com/.well-known/oauth-protected-resource/mcp/",
            "https://example.com/.well-known/oauth-protected-resource",
          ]
        ),
        (
          "https://example.com/mcp?x=a%26b",
          [
            "https://example.com/.well-known/oauth-protected-resource/mcp?x=a%26b",
            "https://example.com/.well-known/oauth-protected-resource",
          ]
        ),
        (
          "https://example.com/?x=1",
          [
            "https://example.com/.well-known/oauth-protected-resource?x=1",
            "https://example.com/.well-known/oauth-protected-resource",
          ]
        ),
        (
          "https://example.com/a%2Fb/mcp",
          [
            "https://example.com/.well-known/oauth-protected-resource/a%2Fb/mcp",
            "https://example.com/.well-known/oauth-protected-resource",
          ]
        ),
      ] as [(String, [String])])
    /// RFC 9728 section 3.1 drops only a slash that follows the host, and keeps the query after the path.
    func resourceMetadataURLsGoFromThePathToTheRoot(_ server: String, _ urls: [String])
      throws
    {
      let server = try #require(URL(string: server))

      let tries = MCPOAuth.resourceMetadataURLs(server: server)

      #expect(tries.map(\.url.absoluteString) == urls)
      #expect(tries.map(\.source) == [.wellKnownPath, .wellKnownRoot].suffix(urls.count))
    }

    /// The first two are the examples of the MCP authorization spec 2025-11-25. RFC 8414 section 3.1 removes a
    /// trailing slash before it adds the well-known path.
    @Test(
      arguments: [
        (
          "https://auth.example.com/tenant1",
          [
            "https://auth.example.com/.well-known/oauth-authorization-server/tenant1",
            "https://auth.example.com/.well-known/openid-configuration/tenant1",
            "https://auth.example.com/tenant1/.well-known/openid-configuration",
          ]
        ),
        (
          "https://auth.example.com",
          [
            "https://auth.example.com/.well-known/oauth-authorization-server",
            "https://auth.example.com/.well-known/openid-configuration",
          ]
        ),
        (
          "https://auth.example.com/",
          [
            "https://auth.example.com/.well-known/oauth-authorization-server",
            "https://auth.example.com/.well-known/openid-configuration",
          ]
        ),
        (
          "https://auth.example.com/tenant1/",
          [
            "https://auth.example.com/.well-known/oauth-authorization-server/tenant1",
            "https://auth.example.com/.well-known/openid-configuration/tenant1",
            "https://auth.example.com/tenant1/.well-known/openid-configuration",
          ]
        ),
        (
          "https://auth.example.com:8443/a/b",
          [
            "https://auth.example.com:8443/.well-known/oauth-authorization-server/a/b",
            "https://auth.example.com:8443/.well-known/openid-configuration/a/b",
            "https://auth.example.com:8443/a/b/.well-known/openid-configuration",
          ]
        ),
      ] as [(String, [String])])
    func serverMetadataURLsFollowTheOrderOfTheSpec(_ issuer: String, _ urls: [String])
      throws
    {
      let issuer = try #require(URL(string: issuer))

      #expect(MCPOAuth.serverMetadataURLs(issuer: issuer).map(\.absoluteString) == urls)
    }
  }
}

// MARK: - Protected resource metadata

extension MCPOAuthTests {
  @Suite struct ResourceMetadataTests {
    typealias Source = MCPOAuth.ResourceMetadata.Source
    static let sources: [Source] = [.challenge, .wellKnownPath, .wellKnownRoot]

    @Test(arguments: sources)
    func theServersOwnURLIsAcceptedFromEverySource(_ source: Source) throws {
      let metadata = try resource(from: source)

      #expect(metadata.resource == serverText)
      #expect(metadata.issuer == issuerText)
      #expect(metadata.scopesSupported == ["read", "write"])
    }

    @Test(arguments: ["https://tickets.example.com", "https://tickets.example.com/"])
    func theRootDocumentCanNameTheOrigin(_ named: String) throws {
      let metadata = try resource(resourceJSON.with("resource", .string(named)), from: .wellKnownRoot)

      #expect(metadata.resource == named)
    }

    @Test(
      arguments: [Source.challenge, .wellKnownPath], ["https://tickets.example.com", "https://tickets.example.com/"])
    func theOriginIsRefusedWhereTheFullURLWasAsked(_ source: Source, _ named: String) {
      expectRefused(naming: [named, serverText]) {
        _ = try resource(resourceJSON.with("resource", .string(named)), from: source)
      }
    }

    static let wrong: [Named<JSON?>] = [
      Named("another host", "https://other.example.com/mcp"),
      Named("a host that ends in the server's", "https://evil-tickets.example.com/mcp"),
      Named("a host that starts with the server's", "https://tickets.example.com.other.example.com/mcp"),
      Named("another path", "https://tickets.example.com/admin"),
      Named("a parent of another path", "https://tickets.example.com/mc"),
      Named("a longer path", "https://tickets.example.com/mcp/admin"),
      Named("a path in capitals", "https://tickets.example.com/MCP"),
      Named("a trailing slash", "https://tickets.example.com/mcp/"),
      Named("an uppercase host", "https://TICKETS.example.com/mcp"),
      Named("the default port", "https://tickets.example.com:443/mcp"),
      Named("another port", "https://tickets.example.com:8443/mcp"),
      Named("another scheme", "http://tickets.example.com/mcp"),
      Named("a query", "https://tickets.example.com/mcp?a=1"),
      Named("a fragment", "https://tickets.example.com/mcp#top"),
      Named("an escaped letter", "https://tickets.example.com/mc%70"),
      Named("dots in the path", "https://tickets.example.com/x/../mcp"),
      Named("a space at the end", "https://tickets.example.com/mcp "), Named("empty", ""), Named("missing", nil),
      Named("null", .null), Named("a number", 7), Named("a list with the right value", [.string(serverText)]),
    ]

    @Test(arguments: sources, wrong)
    func anyOtherResourceIsRefused(_ source: Source, _ named: Named<JSON?>) {
      expectRefused(naming: ["resource"]) { _ = try resource(resourceJSON.with("resource", named.value), from: source) }
    }

    @Test(
      arguments: sources,
      [
        ("https://tickets.example.com", "https://tickets.example.com/"),
        ("https://tickets.example.com/", "https://tickets.example.com"),
      ] as [(server: String, named: String)])
    func anEmptyPathAndASlashAreOneResource(
      _ source: Source, _ pair: (server: String, named: String)
    ) throws {
      let metadata = try resource(resourceJSON.with("resource", .string(pair.named)), server: pair.server, from: source)

      #expect(metadata.resource == pair.named)
    }

    @Test(arguments: sources)
    func anEmptyPathAndASlashAreOneResourceBeforeAQueryToo(_ source: Source) throws {
      let named = "https://tickets.example.com?a=1"

      let metadata = try resource(
        resourceJSON.with("resource", .string(named)), server: "https://tickets.example.com/?a=1", from: source)

      #expect(metadata.resource == named)
    }

    /// Swift's `==` counts the Kelvin sign and the letter K as equal.
    @Test(arguments: sources)
    func aResourceThatOnlyUnicodeCountsAsEqualIsRefused(_ source: Source) {
      expectRefused(naming: ["resource"]) {
        _ = try resource(
          resourceJSON.with("resource", "https://tickets.example.com/\u{212A}"),
          server: "https://tickets.example.com/K", from: source)
      }
    }

    @Test func aScopeThatBreaksTheSyntaxIsLeftOut() throws {
      let json = resourceJSON.with("scopes_supported", ["read", "write admin", "", 7, "\"x"])

      #expect(try resource(json, from: .challenge).scopesSupported == ["read"])
    }

    static let noServers: [Named<JSON?>] = [
      Named("missing", nil), Named("null", .null), Named("empty", []), Named("text", .string(issuerText)),
      Named("a number first", [7, .string(issuerText)]), Named("an empty text first", ["", .string(issuerText)]),
      Named("a bad URL first", ["http://auth.example.com", .string(issuerText)]),
      Named("an issuer with a query first", ["https://auth.example.com/tenant1?a=1", .string(issuerText)]),
    ]

    @Test(arguments: noServers)
    func metadataWithoutAUsableFirstAuthorizationServerIsRefused(_ servers: Named<JSON?>) {
      expectRefused(naming: ["authorization_servers"]) {
        _ = try resource(resourceJSON.with("authorization_servers", servers.value), from: .challenge)
      }
    }

    @Test func theFirstAuthorizationServerIsUsed() throws {
      let json = resourceJSON.with("authorization_servers", [.string(issuerText), "https://second.example.com"])

      #expect(try resource(json, from: .challenge).issuer == issuerText)
    }

    @Test(arguments: [.null, [], "text", 7] as [JSON])
    func aDocumentThatIsNotAnObjectIsRefused(_ json: JSON) {
      #expect(throws: APIError.self) { try resource(json, from: .challenge) }
    }
  }
}

// MARK: - Authorization server metadata

extension MCPOAuthTests {
  @Suite struct ServerMetadataTests {
    @Test func theDocumentGivesItsEndpoints() throws {
      let metadata = try metadata()

      #expect(metadata.issuer == issuerText)
      #expect(metadata.authorizationEndpoint.absoluteString == "https://auth.example.com/tenant1/authorize")
      #expect(metadata.tokenEndpoint.absoluteString == "https://auth.example.com/tenant1/token")
      #expect(metadata.registrationEndpoint?.absoluteString == "https://auth.example.com/tenant1/register")
    }

    @Test(arguments: [nil, .null] as [JSON?])
    func aServerWithoutARegistrationEndpointIsAccepted(_ value: JSON?) throws {
      #expect(try metadata(serverJSON.with("registration_endpoint", value)).registrationEndpoint == nil)
    }

    static let wrongIssuers: [Named<JSON?>] = [
      Named("another host", "https://other.example.com/tenant1"),
      Named("another path", "https://auth.example.com/tenant2"), Named("the origin", "https://auth.example.com"),
      Named("a trailing slash", "https://auth.example.com/tenant1/"),
      Named("an uppercase host", "https://AUTH.example.com/tenant1"),
      Named("the default port", "https://auth.example.com:443/tenant1"),
      Named("another scheme", "http://auth.example.com/tenant1"),
      Named("a space at the end", "https://auth.example.com/tenant1 "), Named("empty", ""), Named("missing", nil),
      Named("null", .null), Named("a number", 7), Named("a list with the right value", [.string(issuerText)]),
    ]

    @Test(arguments: wrongIssuers)
    func anyOtherIssuerIsRefused(_ named: Named<JSON?>) {
      expectRefused(naming: ["issuer"]) { _ = try metadata(serverJSON.with("issuer", named.value)) }
    }

    @Test func aLongExpectedIssuerIsCutInTheError() {
      let issuer = "https://auth.example.com/" + String(repeating: "a", count: 2_000)
      let error = #expect(throws: APIError.self) { try metadata(.object(serverJSON), issuer: issuer) }

      #expect((error?.description.count ?? 0) < 600)
    }

    /// Only `resource` treats an empty path and a slash as equal.
    @Test(arguments: [
      ("https://auth.example.com", "https://auth.example.com/"),
      ("https://auth.example.com/", "https://auth.example.com"),
    ])
    func anIssuerIsComparedExactlyAtTheRootToo(_ asked: String, _ named: String) {
      expectRefused(naming: ["issuer"]) { _ = try metadata(serverJSON.with("issuer", .string(named)), issuer: asked) }
    }

    @Test func anIssuerThatOnlyUnicodeCountsAsEqualIsRefused() {
      expectRefused(naming: ["issuer"]) {
        _ = try metadata(
          serverJSON.with("issuer", "https://auth.example.com/\u{212A}"), issuer: "https://auth.example.com/K")
      }
    }

    static let noS256: [Named<JSON?>] = [
      Named("missing", nil), Named("null", .null), Named("empty", []), Named("plain alone", ["plain"]),
      Named("lowercase", ["s256"]), Named("text and no list", "S256"), Named("another method", ["S2567"]),
    ]

    @Test(arguments: noS256)
    func aServerThatDoesNotListS256IsRefused(_ methods: Named<JSON?>) {
      expectRefused(naming: ["S256"]) {
        _ = try metadata(serverJSON.with("code_challenge_methods_supported", methods.value))
      }
    }

    @Test func aServerThatListsPlainBesideS256IsAccepted() throws {
      let json = serverJSON.with("code_challenge_methods_supported", ["plain", "S256"])

      #expect(try metadata(json).issuer == issuerText)
    }

    @Test(arguments: ["authorization_endpoint", "token_endpoint"], [nil, .null, 7, ""] as [JSON?])
    func aServerWithoutAnEndpointIsRefused(_ key: String, _ value: JSON?) {
      expectRefused(naming: [key]) { _ = try metadata(serverJSON.with(key, value)) }
    }

    @Test(arguments: [(nil, false), (false, false), (true, true)] as [(JSON?, Bool)])
    func theServerSaysWhetherItsCallbackNamesTheIssuer(_ value: JSON?, _ promised: Bool) throws {
      let json = serverJSON.with("authorization_response_iss_parameter_supported", value)

      #expect(try metadata(json).promisesIssuer == promised)
    }
  }
}

// MARK: - The URL rule

/// A URL that sbd fetches, posts to, or opens, and where it reads it.
enum OAuthURLKind: String, CaseIterable, Sendable {
  case resourceMetadata, issuer, authorize, token, registration, server

  /// What the error of a refused URL names.
  var place: String {
    switch self {
    case .resourceMetadata: "resource_metadata"
    case .issuer: "authorization_servers"
    case .authorize: "authorization_endpoint"
    case .token: "token_endpoint"
    case .registration: "registration_endpoint"
    case .server: "server.url"
    }
  }

  /// Reads the URL the way sbd reads this kind, and answers it.
  func read(_ url: String, allowLoopback: Bool) throws -> String? {
    switch self {
    case .resourceMetadata:
      try MCPOAuth.challenge(#"Bearer resource_metadata="\#(url)""#)?.resourceMetadataURL(allowLoopback: allowLoopback)?
        .absoluteString
    case .issuer:
      try resource(
        resourceJSON.with("authorization_servers", [.string(url)]), from: .challenge, allowLoopback: allowLoopback
      ).issuer
    case .authorize:
      try metadata(serverJSON.with(place, .string(url)), allowLoopback: allowLoopback).authorizationEndpoint
        .absoluteString
    case .token:
      try metadata(serverJSON.with(place, .string(url)), allowLoopback: allowLoopback).tokenEndpoint.absoluteString
    case .registration:
      try metadata(serverJSON.with(place, .string(url)), allowLoopback: allowLoopback).registrationEndpoint?
        .absoluteString
    case .server: try manifest(url, allowLoopback: allowLoopback).server.url.absoluteString
    }
  }
}

extension MCPOAuthTests {
  @Suite struct URLRuleTests {
    static let refused = [
      "http://auth.example.com/x", "file:///tmp/x", "file://auth.example.com/x", "javascript:alert(1)",
      "javascript://auth.example.com/%0Aalert(1)", "acme://auth.example.com/x", "ftp://auth.example.com/x",
      "https://ana@auth.example.com/x", "https://ana:pw@auth.example.com/x", "https://:pw@auth.example.com/x",
      "https://auth.example.com/x#top", "http://localhost/x", "http://localhost:8080/x", "http://[::1]:8080/x",
      "http://127.0.0.2:8080/x", "http://0.0.0.0:8080/x", "http://127.0.0.1.example.com/x",
      "http://127.0.0.1@auth.example.com/x", "http://127.0.0.1:80@auth.example.com/x",
      "http://auth.example.com/127.0.0.1", "https://", "https:///x", "//auth.example.com/x", "auth.example.com/x", "/x",
      "https://AUTH.example.com/x",
      // `URL.host` answers the decoded host, so each of these reads as a plain name there.
      "http://%31%32%37.0.0.1/", "http://127.0.0.%31/", "http://%31%32%37.0.0.1:8080/x",
      "https://%61uth.example.com/", "https://auth%2Eexample.com/",
    ]

    @Test(arguments: OAuthURLKind.allCases, refused)
    func aURLThatIsNotPlainHTTPSIsRefusedWithAndWithoutTheSwitch(
      _ kind: OAuthURLKind, _ url: String
    ) {
      for allowLoopback in [false, true] {
        expectRefused(naming: [kind.place]) { _ = try kind.read(url, allowLoopback: allowLoopback) }
      }
    }

    @Test(arguments: OAuthURLKind.allCases, ["http://127.0.0.1/x", "http://127.0.0.1:8080/x"])
    func theLoopbackAddressNeedsTheSwitch(_ kind: OAuthURLKind, _ url: String) throws {
      expectRefused(naming: [kind.place]) { _ = try kind.read(url, allowLoopback: false) }
      #expect(try kind.read(url, allowLoopback: true) == url)
    }

    @Test(arguments: OAuthURLKind.allCases, ["https://auth.example.com/x", "https://auth.example.com:8443/x"])
    func anHTTPSURLIsAccepted(_ kind: OAuthURLKind, _ url: String) throws {
      #expect(try kind.read(url, allowLoopback: false) == url)
    }

    @Test(arguments: OAuthURLKind.allCases) func aURLOverTheLimitIsRefusedWithAShortError(_ kind: OAuthURLKind) throws {
      let start = "https://auth.example.com/"
      let longest = start + String(repeating: "x", count: (kind == .server ? 2_000 : 2_048) - start.count)
      #expect(try kind.read(longest, allowLoopback: false) == longest)

      let error = #expect(throws: APIError.self) { _ = try kind.read(longest + "x", allowLoopback: false) }

      #expect(error?.description.contains(kind.place) == true || kind == .server)
      #expect((error?.description.count ?? 0) < 500)
    }
  }
}

// MARK: - Scope

extension MCPOAuthTests {
  @Suite struct ScopeTests {
    private func scope(challenge: String?, resource scopes: JSON?, server: JSON?) throws -> String? {
      MCPOAuth.scope(
        challenge: challenge, resource: try resource(resourceJSON.with("scopes_supported", scopes), from: .challenge),
        server: try metadata(serverJSON.with("scopes_supported", server)))
    }

    @Test func theChallengesScopeWins() throws {
      #expect(try scope(challenge: "tickets", resource: ["read", "write"], server: nil) == "tickets")
    }

    @Test func theMetadatasScopesAreNext() throws {
      #expect(try scope(challenge: nil, resource: ["read", "write"], server: nil) == "read write")
    }

    @Test(arguments: [nil, []] as [JSON?])
    func withoutAScopeThereIsNoneEvenWhenTheServerHasOfflineAccess(
      _ scopes: JSON?
    ) throws { #expect(try scope(challenge: nil, resource: scopes, server: ["offline_access"]) == nil) }

    @Test(arguments: ["read", nil])
    func offlineAccessIsAddedWhenTheAuthorizationServerHasIt(_ challenge: String?)
      throws
    {
      #expect(try scope(challenge: challenge, resource: ["read"], server: ["offline_access"]) == "read offline_access")
    }

    @Test func offlineAccessIsNotAddedTwice() throws {
      #expect(
        try scope(challenge: "offline_access read", resource: nil, server: ["offline_access"]) == "offline_access read")
    }

    /// The authorization server's other scopes can grant more than the MCP server asks for.
    @Test func noOtherScopeOfTheAuthorizationServerIsAdded() throws {
      #expect(try scope(challenge: "read", resource: ["write"], server: ["admin"]) == "read")
    }

    @Test func aScopeOverTheLimitIsLeftOut() throws {
      let longest = String(repeating: "s", count: 4_096)
      #expect(try scope(challenge: longest, resource: nil, server: nil) == longest)

      #expect(try scope(challenge: longest + "s", resource: ["read"], server: nil) == nil)
      let many = (0..<2_000).map { JSON.string("scope-\($0)") }
      #expect(try scope(challenge: nil, resource: .array(many), server: nil) == nil)
    }
  }
}

// MARK: - Registration

extension MCPOAuthTests {
  @Suite struct RegistrationTests {
    private func request(methods: JSON?) throws -> JSON {
      try MCPOAuth.registration(
        redirectURI: redirectURI, server: metadata(serverJSON.with("token_endpoint_auth_methods_supported", methods)))
    }

    @Test func theRequestNamesTheExactRedirectURIAndTheGrants() throws {
      let request = try request(methods: nil)

      #expect(request["redirect_uris"] == [.string(redirectURI)])
      #expect(request["response_types"] == ["code"])
      #expect(Set(request["grant_types"]?.strings ?? []) == ["authorization_code", "refresh_token"])
      #expect(request["client_name"]?.string?.isEmpty == false)
    }

    @Test(
      arguments: [
        (nil, "none"), ([], "none"), (["client_secret_basic", "client_secret_post", "none"], "none"),
        (["client_secret_basic", "client_secret_post"], "client_secret_post"),
        (["private_key_jwt", "client_secret_basic"], "client_secret_basic"),
      ] as [(JSON?, String)])
    func theRequestAsksForTheFirstMethodThatTheServerLists(_ methods: JSON?, _ method: String)
      throws
    { #expect(try request(methods: methods)["token_endpoint_auth_method"]?.string == method) }

    @Test(arguments: [["private_key_jwt"], ["tls_client_auth", "client_secret_jwt"], [7]] as [JSON])
    func aServerThatListsNoSupportedMethodIsRefusedBeforeTheRequest(_ methods: JSON) {
      expectRefused(naming: ["client_secret_post", "client_secret_basic", "none"]) {
        _ = try request(methods: methods)
      }
    }

    @Test func aSecretBesideTheMethodNoneIsDropped() throws {
      let answer: JSON = ["client_id": "c-1", "client_secret": "s-1", "token_endpoint_auth_method": "none"]

      #expect(try MCPOAuth.client(registered: answer) == .init(id: "c-1", secret: nil, auth: .none))
    }

    @Test(
      arguments: [
        (["client_id": "c-1", "token_endpoint_auth_method": "none"], .init(id: "c-1", secret: nil, auth: .none)),
        (["client_id": "c-1"], .init(id: "c-1", secret: nil, auth: .none)),
        (["client_id": "c-1", "client_secret": "s-1"], .init(id: "c-1", secret: "s-1", auth: .basic)),
        (
          ["client_id": "c-1", "client_secret": "s-1", "token_endpoint_auth_method": "client_secret_basic"],
          .init(id: "c-1", secret: "s-1", auth: .basic)
        ),
        (
          ["client_id": "c-1", "client_secret": "s-1", "token_endpoint_auth_method": "client_secret_post"],
          .init(id: "c-1", secret: "s-1", auth: .post)
        ),
      ] as [(JSON, MCPOAuth.Client)])
    func theAnswerGivesTheClientAndItsMethod(
      _ answer: JSON, _ client: MCPOAuth.Client
    ) throws { #expect(try MCPOAuth.client(registered: answer) == client) }

    @Test(
      arguments: [
        Named("no client id", ["client_secret": "s-1"]), Named("an empty client id", ["client_id": ""]),
        Named("a client id that isn't text", ["client_id": 7]),
        Named("a secret that isn't text", ["client_id": "c-1", "client_secret": 7]), Named("no object", []),
        Named("a method that sbd doesn't know", ["client_id": "c-1", "token_endpoint_auth_method": "private_key_jwt"]),
        Named("a method that isn't text", ["client_id": "c-1", "token_endpoint_auth_method": 7]),
        Named(
          "a method that needs the missing secret",
          ["client_id": "c-1", "token_endpoint_auth_method": "client_secret_post"]),
      ] as [Named<JSON>])
    func anAnswerThatGivesNoUsableClientIsRefused(_ answer: Named<JSON>) {
      #expect(throws: APIError.self) { try MCPOAuth.client(registered: answer.value) }
    }

    @Test(arguments: ["client_id", "client_secret"])
    func aClientOverTheLimitIsRefusedWithoutItsText(_ key: String) throws {
      let answer: [String: JSON] = ["client_id": "c-1", "client_secret": "s-1"]
      _ = try MCPOAuth.client(registered: answer.with(key, .string(String(repeating: "c", count: 16_384))))

      let error = #expect(throws: APIError.self) {
        try MCPOAuth.client(registered: answer.with(key, .string(String(repeating: "c", count: 16_385))))
      }

      let text = error?.description ?? ""
      #expect(text.contains(key) && !text.contains("cccc"), "\(text.prefix(200))")
    }
  }
}

// MARK: - The authorize URL

extension MCPOAuthTests {
  @Suite struct AuthorizeURLTests {
    private static let pkce = OAuthPKCE(
      verifier: "sbtest-verifier-never-in-the-url", challenge: "sbtest-challenge", state: "sbtest-state")

    private func url(
      endpoint: String = "https://auth.example.com/authorize", clientId: String = "c-1", resource: String = serverText,
      scope: String? = "read write"
    ) throws -> URL {
      MCPOAuth.authorizeURL(
        try metadata(serverJSON.with("authorization_endpoint", .string(endpoint))), clientId: clientId,
        redirectURI: redirectURI, pkce: Self.pkce, resource: resource, scope: scope)
    }

    @Test func itHoldsEachParameterOnce() throws {
      #expect(
        try fields(url()) == [
          "response_type": ["code"], "client_id": ["c-1"], "redirect_uri": [redirectURI], "state": ["sbtest-state"],
          "code_challenge": ["sbtest-challenge"], "code_challenge_method": ["S256"], "resource": [serverText],
          "scope": ["read write"],
        ])
    }

    @Test func itHasNoScopeParameterWithoutAScope() throws { #expect(try fields(url(scope: nil))["scope"] == nil) }

    @Test func itNeverHoldsTheVerifier() throws { #expect(try !url().absoluteString.contains(Self.pkce.verifier)) }

    @Test func itKeepsTheEndpointsQuery() throws {
      let url = try url(endpoint: "https://auth.example.com/authorize?audience=acme")

      #expect(url.absoluteString.hasPrefix("https://auth.example.com/authorize?"))
      #expect(try fields(url)["audience"] == ["acme"])
      #expect(try fields(url)["state"] == ["sbtest-state"])
    }

    @Test func itKeepsTheEndpointsQueryAsWritten() throws {
      let url = try url(endpoint: "https://auth.example.com/authorize?a=x+y%2Bz", scope: nil)

      #expect(url.absoluteString.hasPrefix("https://auth.example.com/authorize?a=x+y%2Bz&response_type=code&"))
    }

    @Test func anEmptyQueryAddsNoEmptyParameter() throws {
      let url = try url(endpoint: "https://auth.example.com/authorize?")

      #expect(url.absoluteString.hasPrefix("https://auth.example.com/authorize?response_type=code&"))
    }

    /// A raw `&` starts another parameter, and a form decoder reads a raw `+` as a space.
    @Test func aValueCanNotAddAParameter() throws {
      let clientId = "a+b&state=evil#x"
      let resource = "https://tickets.example.com/mcp?a=1&redirect_uri=https://other.example.com"

      let url = try url(clientId: clientId, resource: resource)

      #expect(url.fragment == nil)
      #expect(url.query(percentEncoded: true)?.contains("+") == false)
      #expect(try fields(url)["client_id"] == [clientId])
      #expect(try fields(url)["resource"] == [resource])
      #expect(try fields(url)["state"] == ["sbtest-state"])
      #expect(try fields(url)["redirect_uri"] == [redirectURI])
    }
  }
}

// MARK: - The token requests

extension MCPOAuthTests {
  @Suite struct TokenRequestTests {
    static let grants: [Named<MCPOAuth.Grant>] = [
      Named("code", .code("c0de+&=", verifier: "sbtest-verifier", redirectURI: redirectURI)),
      Named("refresh", .refresh("r3fresh+&=")),
    ]

    private func request(_ grant: MCPOAuth.Grant, _ client: MCPOAuth.Client) -> MCPOAuth.TokenRequest {
      MCPOAuth.tokenRequest(grant, resource: serverText, client: client)
    }

    @Test func aCodeGrantHoldsTheVerifierAndTheRedirectURI() throws {
      let request = request(Self.grants[0].value, .init(id: "c-1", secret: nil, auth: .none))

      #expect(
        try fields(request.body) == [
          "grant_type": ["authorization_code"], "code": ["c0de+&="], "code_verifier": ["sbtest-verifier"],
          "redirect_uri": [redirectURI], "client_id": ["c-1"], "resource": [serverText],
        ])
      #expect(request.authorization == nil)
    }

    @Test func aRefreshGrantHoldsTheRefreshTokenAndTheResource() throws {
      let request = request(Self.grants[1].value, .init(id: "c-1", secret: nil, auth: .none))

      #expect(
        try fields(request.body) == [
          "grant_type": ["refresh_token"], "refresh_token": ["r3fresh+&="], "client_id": ["c-1"],
          "resource": [serverText],
        ])
      #expect(request.authorization == nil)
    }

    @Test(arguments: grants)
    func clientSecretPostPutsTheSecretInTheBody(_ grant: Named<MCPOAuth.Grant>) throws {
      let request = request(grant.value, .init(id: "c-1", secret: "s&1", auth: .post))

      #expect(try fields(request.body)["client_secret"] == ["s&1"])
      #expect(try fields(request.body)["client_id"] == ["c-1"])
      #expect(request.authorization == nil)
    }

    /// RFC 6749 section 2.3.1 form-encodes the id and the secret before it joins them, so a colon in the id can't
    /// move the split.
    @Test(arguments: grants)
    func clientSecretBasicPutsTheSecretOnlyInTheHeader(_ grant: Named<MCPOAuth.Grant>) throws {
      let request = request(grant.value, .init(id: "c:1", secret: "s:&1", auth: .basic))

      #expect(request.authorization == "Basic " + Data("c%3A1:s%3A%261".utf8).base64EncodedString())
      #expect(try fields(request.body)["client_secret"] == nil)
    }
  }
}

// MARK: - The token answer

extension MCPOAuthTests {
  @Suite struct TokenAnswerTests {
    private static let good: [String: JSON] = [
      "access_token": "sbtest-access", "token_type": "Bearer", "refresh_token": "sbtest-refresh", "expires_in": 3_600,
    ]

    private func tokens(_ json: JSON) throws -> MCPOAuth.Tokens { try MCPOAuth.tokens(json, nowMs: nowMs) }

    @Test func anAnswerGivesItsTokensAndTimes() throws {
      let tokens = try tokens(.object(Self.good))

      #expect(tokens.accessToken == "sbtest-access")
      #expect(tokens.refreshToken == "sbtest-refresh")
      #expect(tokens.expiresAtMs == nowMs + 3_600_000)
      #expect(tokens.renewAtMs == nowMs + 3_540_000)
    }

    @Test(arguments: [(120, 60_000), (100, 50_000), (30, 15_000), (1, 500)] as [(JSON, Int64)])
    func aShortTokenIsRenewedAtHalfItsLifetime(_ seconds: JSON, _ renewAfterMs: Int64) throws {
      #expect(try tokens(Self.good.with("expires_in", seconds)).renewAtMs == nowMs + renewAfterMs)
    }

    @Test(
      arguments: [nil, .null, 0, -1, 0.0001, 9_223_372_036_800_000, 1e300, "3600", "soon", "", true, []] as [JSON?])
    func anExpiryThatNamesNoTimeCountsAsMissing(_ seconds: JSON?) throws {
      let tokens = try tokens(Self.good.with("expires_in", seconds))

      #expect(tokens.expiresAtMs == nil)
      #expect(tokens.renewAtMs == nil)
      #expect(tokens.accessToken == "sbtest-access")
    }

    @Test(arguments: ["Bearer", "bearer", "BEARER"])
    func theTokenTypeIsBearerInAnyCase(_ type: String) throws {
      #expect(try tokens(Self.good.with("token_type", .string(type))).accessToken == "sbtest-access")
    }

    @Test(arguments: [nil, .null, "", "DPoP", "mac", "Bearer ", 7] as [JSON?])
    func anyOtherTokenTypeIsRefused(
      _ type: JSON?
    ) { expectRefused(naming: ["token_type"]) { _ = try tokens(Self.good.with("token_type", type)) } }

    @Test(arguments: [8, 16_384])
    func aTokenAtTheLimitsIsAccepted(_ count: Int) throws {
      let token = String(repeating: "t", count: count)

      #expect(try tokens(Self.good.with("access_token", .string(token))).accessToken == token)
    }

    static let badTokens: [Named<JSON?>] = [
      Named("missing", nil), Named("null", .null), Named("empty", ""), Named("a number", 12_345_678),
      Named("7 characters", "ttttttt"), Named("16,385 characters", .string(String(repeating: "t", count: 16_385))),
      Named("a space", "sbtest access"), Named("a newline at the end", "sbtest-access\n"),
      Named("a header break", "sbtest-access\r\nX-Evil: 1"), Named("a NUL", "sbtest\u{0}access"),
      Named("a DEL", "sbtest-access\u{7F}"), Named("a letter with an accent", "sbtest-acc\u{E9}ss"),
    ]

    @Test(arguments: badTokens)
    func aTokenThatNoHeaderCanCarryIsRefusedWithoutItsText(_ token: Named<JSON?>) {
      let error = #expect(throws: APIError.self) { try tokens(Self.good.with("access_token", token.value)) }

      if let text = token.value?.string, !text.isEmpty { #expect(error?.description.contains(text) == false) }
    }

    @Test(arguments: [nil, .null, ""] as [JSON?])
    func anAnswerWithoutARefreshTokenHasNone(_ refresh: JSON?) throws {
      #expect(try tokens(Self.good.with("refresh_token", refresh)).refreshToken == nil)
    }

    @Test func aRefreshTokenOverTheLimitIsRefusedWithoutItsText() throws {
      let longest = String(repeating: "r", count: 16_384)
      #expect(try tokens(Self.good.with("refresh_token", .string(longest))).refreshToken == longest)

      let error = #expect(throws: APIError.self) {
        try tokens(Self.good.with("refresh_token", .string(longest + "r")))
      }

      let text = error?.description ?? ""
      #expect(text.contains("refresh_token") && !text.contains("rrrr"), "\(text.prefix(200))")
    }

    @Test(arguments: [.null, [], "sbtest-access", [:]] as [JSON])
    func anAnswerThatIsNoTokenAnswerIsRefused(
      _ json: JSON
    ) { #expect(throws: APIError.self) { try tokens(json) } }
  }
}

// MARK: - The failure text

extension MCPOAuthTests {
  @Suite struct FailureTests {
    @Test func itNamesTheStatusTheErrorAndItsDescription() {
      let body = Data(#"{"error":"invalid_grant","error_description":"The code expired."}"#.utf8)

      let text = MCPOAuth.failure(status: 400, body: body)

      #expect(text.contains("400") && text.contains("invalid_grant") && text.contains("The code expired."), "\(text)")
    }

    @Test(arguments: [
      #"{"error":"invalid_grant","refresh_token":"sbtest-secret"}"#, "<html>sbtest-secret</html>", "sbtest-secret",
      #"{"error":["sbtest-secret"]}"#,
    ])
    func itRepeatsNothingElseOfTheBody(_ body: String) {
      let text = MCPOAuth.failure(status: 502, body: Data(body.utf8))

      #expect(text.contains("502"))
      #expect(!text.contains("sbtest-secret"), "\(text)")
    }

    @Test func itIsOneShortLineWithoutTerminalCodes() {
      let long = String(repeating: "x", count: 5_000)
      let json: JSON = ["error": "bad\u{1B}[31m\nnews", "error_description": .string(long)]

      let text = MCPOAuth.failure(status: 400, body: Data(json.text.utf8))

      #expect(!text.contains("\u{1B}") && !text.contains("\n"))
      #expect(text.count < 1_000)
    }

    private static let secret = #"Ab+c/d=e~f"g\h é"#
    static let echoes = [
      Named("as it is", secret),
      Named("percent-encoded", "Ab%2Bc%2Fd%3De~f%22g%5Ch%20%C3%A9"),
      Named("in lowercase hex", "Ab%2bc%2fd%3de%7ef%22g%5ch%20%c3%a9"),
      Named("partly percent-encoded", "Ab+c/d%3De~f%22g%5Ch+%C3%A9"),
      Named("percent-encoded twice", "Ab%252Bc%252Fd%253De~f%2522g%255Ch%2520%25C3%25A9"),
      Named("as JSON", #"Ab+c\/d=e~f\"g\\h é"#),
      Named("as JSON in ASCII", #"Ab\u002bc\/d\u003De~f\u0022g\\h \u00e9"#),
      Named("split by a terminal code", "Ab+c\u{1B}[0m" + #"/d=e~f"g\h é"#),
    ]

    /// The padding puts the cut at 200 characters inside the echo.
    @Test(arguments: echoes, [0, 192]) func itHoldsNoFormOfASecret(_ echo: Named<String>, _ padding: Int) {
      let detail = String(repeating: "z", count: padding) + echo.value + "."
      let json: JSON = ["error": .string(echo.value), "error_description": .string(detail)]

      let text = MCPOAuth.failure(status: 400, body: Data(json.text.utf8), secrets: ["", Self.secret])

      #expect(text.hasPrefix("the sign-in server answered 400: [key] ("), "\(text)")
      #expect(!text.contains("Ab"), "\(text)")
    }

    @Test func aSecretInsideAnotherLeavesNoRestOfIt() {
      #expect(OAuth.redacting("sbtest-secret-long sbtest", ["sbtest", "sbtest-secret-long"]) == "[key] [key]")
    }

    @Test func aLongTokenIsRedactedInEveryForm() {
      let token = String(repeating: "aB3+", count: 150)
      let percent = token.utf8.map { String(format: "%%%02x", $0) }.joined()
      let escaped = token.utf8.map { String(format: #"\u%04x"#, $0) }.joined()
      for form in [token, percent, escaped] { #expect(OAuth.redacting("no \(form).", [token]) == "no [key].") }
    }

    /// A search that tries every split of these texts takes minutes.
    static let slow: [Named<[String]>] = [
      Named("a token over the limit", [String(repeating: "a", count: 16_384), String(repeating: "a", count: 16_384)]),
      Named("backslashes", [String(repeating: #"\"#, count: 131_000), "sbtest-secret"]),
      Named("backslashes at the limit", [String(repeating: #"\"#, count: 4_096), "sbtest-secret"]),
      Named(
        "backslashes in the secret", [String(repeating: #"\"#, count: 64), String(repeating: #"\"#, count: 30) + "x"]),
      Named("nearly the secret", [String(repeating: "a", count: 4_096), String(repeating: "a", count: 2_000) + "b"]),
      Named(
        "percent signs",
        ["%" + String(repeating: "25", count: 2_000), "%" + String(repeating: "25", count: 1_000) + "x"]),
      Named("a secret far over the text", ["no", String(repeating: "a", count: 250_000)]),
      Named("a backslash and a letter", [String(repeating: #"\"#, count: 4_096), #"\a"#]),
      Named("spread backslashes", [String(repeating: #"\"#, count: 4_096), String(repeating: #"\a"#, count: 20)]),
      Named("backslashes and another letter", [String(repeating: #"\"#, count: 4_095) + "b", #"\a\a"#]),
      Named("as long as the text", [String(repeating: "a", count: 4_096), String(repeating: "a", count: 4_095) + "b"]),
    ]

    @Test(.timeLimit(.minutes(1)), arguments: slow) func aHostileTextEndsSoon(_ input: Named<[String]>) {
      let (text, secret) = (input.value[0], input.value[1])
      let start = ContinuousClock.now

      #expect(!OAuth.redacting(text, [secret]).contains(secret))

      #expect(ContinuousClock.now - start < .seconds(20))
    }

    /// The Kelvin sign has three bytes and matches a k.
    @Test(arguments: [("sbtest-secret", "sbtest-secret"), ("sbtest-token", "sbtest-to\u{212A}en")])
    func aSecretAsLongAsTheTextIsRedacted(_ text: String, _ secret: String) {
      #expect(OAuth.redacting(text, [secret]) == "[key]")
    }

    /// One character can hold any number of combining marks.
    @Test func combiningMarksMakeNoLongError() {
      let long = "e" + String(repeating: "\u{301}", count: 100_000)
      let json: JSON = ["error": .string(long), "error_description": .string(long)]

      let text = MCPOAuth.failure(status: 400, body: Data(json.text.utf8))

      #expect(text.unicodeScalars.count < 3_000)
    }

    @Test func aCallbacksErrorNamesTheSignInServerAndHoldsNoSecret() {
      let result = OAuthCallback.parse(
        target: "/callback?state=s1&code=sbtest-code&error=sbtest-code&error_description=no%20sbtest-secret",
        expectedState: "s1", server: "the sign-in server", secrets: ["sbtest-secret"])

      #expect(result == .idpError("the sign-in server refused the login: [key]: no [key]"))
      #expect(
        OAuthCallback.parse(target: "/callback?state=s1", expectedState: "s1", server: "the sign-in server")
          == .idpError("the sign-in server's answer has no code"))
    }
  }
}

// MARK: - The stored record

extension MCPOAuthTests {
  @Suite struct RecordTests {
    private func record(
      server: String = serverText, manifestClientId: String? = nil, issuer: String = issuerText,
      tokenEndpoint: String = "https://auth.example.com/tenant1/token", hostsPassed: Bool? = nil
    ) -> MCPOAuth.Record {
      MCPOAuth.Record(
        server: server, manifestClientId: manifestClientId, resource: server, issuer: issuer,
        clientId: manifestClientId ?? "c-1", clientSecret: "sbtest-client-secret", clientAuth: .post,
        tokenEndpoint: tokenEndpoint, refreshToken: "sbtest-refresh", accessToken: "sbtest-access",
        expiresAtMs: nowMs + 3_600_000, renewAtMs: nowMs + 3_540_000, hostsPassed: hostsPassed)
    }

    private func isUsable(
      _ record: MCPOAuth.Record, for url: String = serverText, clientId: String? = nil, allowLoopback: Bool = false
    ) throws -> Bool {
      let oauth = clientId.map { JSON.object(["clientId": .string($0)]) }
      let manifest = try manifest(url, oauth: oauth, allowLoopback: allowLoopback)
      return record.usable(for: manifest.server, allowLoopback: allowLoopback)
    }

    @Test func aRecordIsUsableForItsOwnServer() throws {
      #expect(try isUsable(record()))
      #expect(try isUsable(record(manifestClientId: "acme-app"), clientId: "acme-app"))
    }

    @Test(arguments: [
      "https://other.example.com/mcp", "https://tickets.example.com/admin", "https://tickets.example.com/mcp/",
      "https://tickets.example.com/mcp?a=1", "https://tickets.example.com:8443/mcp", "https://tickets.example.com",
    ])
    func aRecordIsUnusableForAnotherURL(_ url: String) throws { #expect(try !isUsable(record(), for: url)) }

    @Test(
      arguments: [("acme-app", "other-app"), ("acme-app", nil), (nil, "acme-app"), ("acme-app", "ACME-APP")]
        as [(String?, String?)])
    func aRecordIsUnusableForAnotherManifestClient(_ stored: String?, _ current: String?) throws {
      #expect(try !isUsable(record(manifestClientId: stored), clientId: current))
    }

    /// A registered client's id in the manifest is a client that the user approved after this sign-in.
    @Test func aRegisteredClientDoesNotCountAsTheManifestsClient() throws {
      #expect(try !isUsable(record(), clientId: "c-1"))
    }

    @Test(arguments: [
      "http://auth.example.com/token", "file:///tmp/token", "https://ana:pw@auth.example.com/token",
      "https://auth.example.com/token#x", "http://localhost:8080/token", "",
    ])
    func aRecordWithATokenEndpointThatBreaksTheURLRuleIsUnusable(_ endpoint: String) throws {
      let record = record(tokenEndpoint: endpoint, hostsPassed: true)
      #expect(try !isUsable(record))
      #expect(try !isUsable(record, allowLoopback: true))
    }

    @Test(arguments: ["none", "apiKey"])
    func aRecordIsUnusableForAServerWithoutABrowserSignIn(_ auth: String) throws {
      let server = ExtensionManifest.Server(
        url: try #require(URL(string: serverText)),
        apiKey: auth == "apiKey" ? .init(header: "X-Acme-Key", prefix: "", setting: "token") : nil, oauth: nil)

      #expect(!record().usable(for: server, allowLoopback: false))
    }

    @Test func aLoopbackTokenEndpointNeedsTheSwitch() throws {
      let record = record(issuer: "http://127.0.0.1:8080", tokenEndpoint: "http://127.0.0.1:8080/token")

      #expect(try !isUsable(record))
      #expect(try isUsable(record, allowLoopback: true))
    }

    @Test(arguments: ["https://other.example.com/token", "https://auth.example.com:8443/token"])
    func aTokenEndpointOnAnotherHostNeedsTheMark(_ endpoint: String) throws {
      #expect(try !isUsable(record(tokenEndpoint: endpoint)))
      #expect(try !isUsable(record(tokenEndpoint: endpoint, hostsPassed: false)))
      #expect(try isUsable(record(tokenEndpoint: endpoint, hostsPassed: true)))
    }

    @Test func aRecordWithAnIssuerThatIsNoURLIsUnusable() throws {
      #expect(try !isUsable(record(issuer: "auth", hostsPassed: true)))
    }

    @Test func onlyARecordOfDifferentHostsHoldsTheMark() throws {
      #expect(try JSON(encoding: record())["hostsPassed"] == nil)
      let marked = record(hostsPassed: true)
      #expect(MCPOAuth.Record.decode(try marked.encoded()) == marked)
    }

    @Test func aRecordRoundTrips() throws {
      let full = record(manifestClientId: "acme-app")
      var bare = record()
      bare.clientSecret = nil
      bare.refreshToken = nil
      bare.accessToken = nil
      bare.expiresAtMs = nil
      bare.renewAtMs = nil

      #expect(MCPOAuth.Record.decode(try full.encoded()) == full)
      #expect(MCPOAuth.Record.decode(try bare.encoded()) == bare)
    }

    /// `security find-generic-password -w` prints the value with a newline.
    @Test func aRecordReadsTheTextThatSecurityPrints() throws {
      #expect(MCPOAuth.Record.decode(try record().encoded() + "\n") == record())
    }

    @Test func anEncodedRecordIsBase64Only() throws {
      let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=")

      #expect(try record().encoded().allSatisfy(alphabet.contains))
    }

    @Test(arguments: [
      Named("empty", ""), Named("not base64", "not base64 at all!"),
      Named("an API key", Data("sbtest-api-key".utf8).base64EncodedString()),
      Named("null", Data("null".utf8).base64EncodedString()),
      Named("an empty object", Data("{}".utf8).base64EncodedString()),
      Named("a list", Data("[1,2]".utf8).base64EncodedString()),
      Named(
        "a record without its token endpoint",
        Data(#"{"server":"https://tickets.example.com/mcp","refreshToken":"r"}"#.utf8).base64EncodedString()),
      Named("JSON without base64", #"{"server":"https://tickets.example.com/mcp"}"#),
    ])
    func textThatIsNotARecordDecodesToNil(_ text: Named<String>) {
      #expect(MCPOAuth.Record.decode(text.value) == nil)
    }

    static let missingFields = ["server", "resource", "issuer", "clientId", "clientAuth", "tokenEndpoint"]

    @Test(arguments: missingFields)
    func aRecordWithoutARequiredFieldDecodesToNil(_ field: String) throws {
      let data = try #require(Data(base64Encoded: record().encoded()))
      let fields = try #require(JSON.parse(data)?.object)
      try #require(fields[field] != nil)
      let text = Data(fields.with(field, nil).text.utf8).base64EncodedString()

      #expect(MCPOAuth.Record.decode(text) == nil)
    }
  }
}
