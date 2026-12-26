import Foundation
import Testing
import os

@testable import SwitchboardCore
@testable import SwitchboardService

private typealias Fake = FakeSignInServer

/// One extension's sign-in, tokens, and refresh against a fake server, a fake `security`, and the real loopback
/// listener.
@Suite(.serialized, .timeLimit(.minutes(1))) struct MCPAuthTests {}

/// The record of a sign-in that the bench's first registered client made now.
private func record(_ b: SignInBench, _ tokens: Fake.Tokens) -> MCPOAuth.Record {
  MCPOAuth.Record(
    server: Fake.mcp, manifestClientId: nil, resource: Fake.mcp, issuer: Fake.issuer, clientId: "client-0001",
    clientSecret: nil, clientAuth: .none, tokenEndpoint: Fake.token, refreshToken: tokens.refresh,
    accessToken: tokens.access, expiresAtMs: b.clock.nowMs + 3_600_000, renewAtMs: b.clock.nowMs + 3_540_000)
}

// MARK: - A fresh sign-in

extension MCPAuthTests {
  @Suite struct FreshSignInTests {
    @Test func eachRequestHoldsExactlyItsFields() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.auth()

      let start = try b.begin(auth)
      let code = try b.approve(start)
      try b.outcome(auth, start)

      let sent = b.server.requests
      try #require(sent.map(\.endpoint) == [.initialize, .resourceMetadata, .serverMetadata, .registration, .code])
      let redirect = "http://127.0.0.1:\(start.port)/callback"
      #expect(sent[0].json?["method"] == "initialize")
      #expect(
        sent[3].json == [
          "client_name": "Switchboard", "redirect_uris": [.string(redirect)], "response_types": ["code"],
          "grant_types": ["authorization_code", "refresh_token"], "token_endpoint_auth_method": "none",
        ])
      let verifier = try #require(sent[4].field("code_verifier"))
      #expect(verifier.utf8.count >= 43)
      #expect(start.state.utf8.count >= 22)
      #expect(start.url.hasPrefix(Fake.authorize + "?"))
      #expect(
        queryFields(start.url) == [
          "response_type": ["code"], "client_id": ["client-0001"], "redirect_uri": [redirect],
          "state": [start.state], "code_challenge": [s256(verifier)], "code_challenge_method": ["S256"],
          "resource": [Fake.mcp], "scope": ["read write offline_access"],
        ])
      #expect(
        sent[4].form == [
          "grant_type": ["authorization_code"], "code": [code], "code_verifier": [verifier],
          "redirect_uri": [redirect], "client_id": ["client-0001"], "resource": [Fake.mcp],
        ])
      #expect(sent.allSatisfy { $0.header("Authorization") == nil })
      #expect(sent.map { $0.request.httpMethod ?? "GET" } == ["POST", "GET", "GET", "POST", "POST"])
    }

    @Test func aRefreshHoldsExactlyItsFields() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.auth()
      let tokens = try b.signIn(auth)
      b.clock.advance(seconds: 7200)

      _ = try b.token(auth)

      let sent = try #require(b.server.requests(.refresh).first)
      #expect(
        sent.form == [
          "grant_type": ["refresh_token"], "refresh_token": [try #require(tokens.refresh)],
          "client_id": ["client-0001"], "resource": [Fake.mcp],
        ])
      #expect(sent.header("Authorization") == nil)
    }

    @Test func noRequestUsesCookiesOrTheCacheOrRunsPastThirtySeconds() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.auth()
      try b.signIn(auth)
      b.clock.advance(seconds: 7200)
      _ = try b.token(auth)

      #expect(b.server.requests.count == 6)
      for sent in b.server.requests {
        #expect(!sent.request.httpShouldHandleCookies, "\(sent.endpoint)")
        #expect(
          [.reloadIgnoringLocalCacheData, .reloadIgnoringLocalAndRemoteCacheData].contains(sent.request.cachePolicy),
          "\(sent.endpoint)")
        #expect(sent.request.timeoutInterval > 0 && sent.request.timeoutInterval <= 30, "\(sent.endpoint)")
      }
    }

    @Test func discoveryAndRegistrationShareOneTimeLimit() throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.answer(.initialize) { _ in
        Thread.sleep(forTimeInterval: 0.3)
        return (401, [:], Data())
      }

      _ = try b.begin(try b.auth())

      for endpoint in [Fake.Endpoint.resourceMetadata, .serverMetadata, .registration] {
        let sent = try #require(b.server.requests(endpoint).first)
        #expect(sent.request.timeoutInterval <= 29.75, "\(endpoint)")
      }
    }

    @Test func aSignInIsStoredUnderItsOwnAccountAndGivesTheHeader() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.auth()

      let tokens = try b.signIn(auth)

      #expect(b.keychain.items == [SignInKeychain.item()])
      #expect(b.keychain.record() == record(b, tokens))
      let header = try bounded { try auth.header() }
      #expect(header.name == "Authorization")
      #expect(header.value == "Bearer \(tokens.access)")
      #expect(header.secret == tokens.access)
    }

    @Test func aSignInOutlivesSbd() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let tokens = try b.signIn(try b.auth())
      let sent = b.server.requests.count

      let restarted = try b.loadedAuth()

      #expect(restarted.blocked == nil)
      #expect(try b.token(restarted) == tokens.access)
      #expect(b.server.requests.count == sent)
    }

    @Test func theStateAndTheProgressFollowTheSignIn() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.loadedAuth()
      #expect(auth.blocked == .needsSignIn)
      #expect(!auth.isSet)

      let start = try b.begin(auth)
      #expect(auth.blocked == .needsSignIn)
      #expect(auth.progress.waiting && !auth.progress.signedIn)
      #expect(start.opened && start.openError == nil && start.timeoutSeconds == 30)
      #expect(b.browser.opened == [start.url])

      try b.approve(start)
      try b.outcome(auth, start)
      #expect(auth.blocked == nil)
      #expect(auth.isSet)
      #expect(auth.progress.signedIn && !auth.progress.waiting && auth.progress.error == nil)
    }
  }
}

// MARK: - Discovery

/// Answers of a metadata URL that no later URL makes up for.
enum BrokenMetadata: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case serverError, redirected, dropped

  func answer() throws -> FakeSignInServer.Answer {
    switch self {
    case .serverError: return Fake.json(503, [:])
    case .redirected: throw MCPError.redirected(to: "https://other.example.com:443")
    case .dropped: throw URLError(.networkConnectionLost)
    }
  }
}

extension MCPAuthTests {
  @Suite struct DiscoveryTests {
    /// Why `begin` failed. It also checks that no page opened and nothing was stored.
    private func refusal(_ b: SignInBench, _ auth: MCPAuth) throws -> String {
      let text = try failureText { try b.beginDirectly(auth) }
      #expect(b.browser.opened.isEmpty)
      #expect(b.keychain.writes.isEmpty)
      return try #require(text, "the sign-in started")
    }

    @Test(arguments: [200, 401]) func withoutAMetadataURLTheWellKnownOnesAreTried(_ status: Int) throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.answer(.initialize) { _ in (status, status == 401 ? ["www-authenticate": "Bearer"] : [:], Data()) }
      b.server.answer(.resourceMetadata) { sent in
        sent.url == Fake.rootMetadata
          ? Fake.json(200, ["resource": .string(Fake.mcp), "authorization_servers": [.string(Fake.issuer)]])
          : status == 401 ? Fake.json(404, [:]) : Fake.html(200)
      }

      _ = try b.begin(try b.auth())

      #expect(b.server.requests(.resourceMetadata).map(\.url) == [Fake.resourceMetadata, Fake.rootMetadata])
    }

    @Test func aSignInThatTheCheckRefusesSendsNothingAndOpensNoBrowser() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.auth()

      let error = #expect(throws: APIError.self) {
        try bounded {
          try auth.begin(check: { throw APIError("sbtest off") }, isAllowed: { _ in true }, finish: { _, _ in })
        }
      }

      #expect(error?.description == "sbtest off")
      #expect(b.server.requests.isEmpty && b.browser.opened.isEmpty)
      #expect(!auth.progress.waiting)
    }

    @Test(arguments: [302, 400, 403, 404, 500]) func anotherAnswerToInitializeIsAnError(_ status: Int) throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.answer(.initialize) { _ in Fake.json(status, [:]) }

      _ = try refusal(b, try b.auth())

      #expect(b.server.requests.count == 1)
    }

    @Test(arguments: [404, 200, 503]) func aFailingMetadataURLOfTheChallengeHasNoFallback(_ status: Int) throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.answer(.resourceMetadata) { _ in Fake.html(status) }

      _ = try refusal(b, try b.auth())

      #expect(b.server.requests.count == 2)
    }

    @Test(arguments: BrokenMetadata.allCases) func aBrokenWellKnownURLStopsTheSearch(_ broken: BrokenMetadata) throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.answer(.initialize) { _ in (401, [:], Data()) }
      b.server.answer(.resourceMetadata) { _ in try broken.answer() }

      _ = try refusal(b, try b.auth())

      #expect(b.server.requests(.resourceMetadata).count == 1)
    }

    @Test func theServerMetadataURLsAreTriedInOrder() throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.answer(.serverMetadata) { sent in
        switch sent.url {
        case Fake.serverMetadata: Fake.json(404, [:])
        case Fake.openIDMetadata: Fake.html(200)
        default:
          Fake.json(
            200,
            [
              "issuer": .string(Fake.issuer), "authorization_endpoint": .string(Fake.authorize),
              "token_endpoint": .string(Fake.token), "registration_endpoint": .string(Fake.register),
              "code_challenge_methods_supported": ["S256"],
            ])
        }
      }

      _ = try b.begin(try b.auth())

      #expect(
        b.server.requests(.serverMetadata).map(\.url)
          == [Fake.serverMetadata, Fake.openIDMetadata, Fake.openIDMetadataUnderPath])
    }

    @Test(arguments: BrokenMetadata.allCases) func brokenServerMetadataStopsTheSearch(_ broken: BrokenMetadata) throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.answer(.serverMetadata) { _ in try broken.answer() }

      _ = try refusal(b, try b.auth())

      #expect(b.server.requests(.serverMetadata).count == 1)
    }

    @Test func metadataOfAnotherIssuerStopsTheSearch() throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.setServerMetadata(["issuer": "https://other.example.com"])

      let text = try refusal(b, try b.auth())

      #expect(text.contains("https://other.example.com"))
      #expect(b.server.requests(.serverMetadata).count == 1)
    }

    @Test func aPlainHTTPMetadataURLGetsNoRequest() throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.answer(.initialize) { _ in
        (401, ["www-authenticate": "Bearer resource_metadata=\"http://tickets.example.com/meta\""], Data())
      }

      _ = try refusal(b, try b.auth())

      #expect(b.server.requests.map(\.endpoint) == [.initialize])
    }

    @Test(arguments: ["issuer", "registration_endpoint", "token_endpoint"])
    func aPlainHTTPURLInTheMetadataGetsNoRequest(_ place: String) throws {
      let b = try SignInBench()
      defer { b.remove() }
      if place == "issuer" {
        b.server.setResourceMetadata(["authorization_servers": ["http://auth.example.com/tenant1"]])
      } else {
        b.server.setServerMetadata([place: "http://auth.example.com/x"])
      }

      _ = try refusal(b, try b.auth())

      #expect(b.server.requests.allSatisfy { $0.url.hasPrefix("https://") })
      #expect(b.server.requests(.registration).isEmpty)
    }
  }
}

// MARK: - The client

extension MCPAuthTests {
  @Suite struct ClientTests {
    @Test func aManifestsClientRegistersNothingAndUsesItsPort() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let port = try reservedPort()
      b.server.setServerMetadata(["token_endpoint_auth_methods_supported": ["client_secret_basic"]])
      let auth = try b.auth(clientId: "switchboard-desktop", callbackPort: port)

      let start = try b.begin(auth)
      try b.approve(start)
      try b.outcome(auth, start)

      #expect(b.server.requests(.registration).isEmpty)
      #expect(start.port == port)
      #expect(queryFields(start.url)["client_id"] == ["switchboard-desktop"])
      let grant = try #require(b.server.requests(.code).first)
      #expect(grant.form["client_id"] == ["switchboard-desktop"])
      #expect(grant.form["client_secret"] == nil && grant.header("Authorization") == nil)
      #expect(b.keychain.record()?.manifestClientId == "switchboard-desktop")
      #expect(b.keychain.record()?.clientAuth == MCPOAuth.ClientAuth.none)
    }

    @Test func aServerThatRegistersNoAppsNeedsAClientInTheManifest() throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.setServerMetadata(["registration_endpoint": nil])
      let auth = try b.auth()

      let text = try failureText { try b.beginDirectly(auth) }

      #expect(
        text?.contains(
          "Tickets's sign-in server doesn't register apps by itself, so its manifest needs server.oauth.clientId")
          == true, "\(text ?? "the sign-in started")")
      #expect(b.browser.opened.isEmpty)
    }

    /// The refresh comes from a restarted sbd, so it proves the client with what the Keychain holds.
    @Test(arguments: MCPOAuth.ClientAuth.allCases) func eachMethodProvesTheClient(_ method: MCPOAuth.ClientAuth) throws
    {
      let b = try SignInBench()
      defer { b.remove() }
      let secret = Fake.secret("Secret")
      b.server.setServerMetadata(["token_endpoint_auth_methods_supported": [.string(method.rawValue)]])
      if method != .none { b.server.setRegistration(["client_secret": .string(secret)]) }

      try b.signIn(try b.auth())
      b.clock.advance(seconds: 7200)
      _ = try b.token(try b.loadedAuth())

      let registration = try #require(b.server.requests(.registration).first)
      #expect(registration.json?["token_endpoint_auth_method"] == .string(method.rawValue))
      let basic = "Basic " + Data("client-0001:\(secret)".utf8).base64EncodedString()
      for endpoint in [Fake.Endpoint.code, .refresh] {
        let sent = try #require(b.server.requests(endpoint).first)
        #expect(sent.form["client_id"] == (method == .basic ? nil : ["client-0001"]))
        #expect(sent.form["client_secret"] == (method == .post ? [secret] : nil))
        #expect(sent.header("Authorization") == (method == .basic ? basic : nil))
      }
    }

    @Test func aServerThatTakesOnlyPrivateKeysIsRefused() throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.setServerMetadata(["token_endpoint_auth_methods_supported": ["private_key_jwt"]])
      let auth = try b.auth()

      #expect(try failureText { try b.beginDirectly(auth) } != nil)
      #expect(b.server.requests(.registration).isEmpty)
      #expect(b.browser.opened.isEmpty)
    }

    static let badRegistrations: [Named<[String: JSON]>] = [
      Named(
        "aMethodThatSbdLacks", ["token_endpoint_auth_method": "private_key_jwt", "client_secret": "sbtest-secret"]),
      Named("anotherRedirect", ["redirect_uris": ["http://127.0.0.1:1/callback"]]),
      Named("anotherHost", ["redirect_uris": ["https://other.example.com/callback"]]),
      Named("noRedirect", ["redirect_uris": []]), Named("nullRedirect", ["redirect_uris": .null]),
    ]

    @Test(arguments: badRegistrations)
    func aRegistrationThatSbdCannotUseOpensNoBrowser(_ fields: Named<[String: JSON]>) throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.setRegistration(fields.value)
      let auth = try b.auth()

      #expect(try failureText { try b.beginDirectly(auth) } != nil)
      #expect(b.server.requests(.registration).count == 1)
      #expect(b.browser.opened.isEmpty)
    }

    @Test(arguments: ["refused", "not JSON"])
    func aRegistrationThatFailsOpensNoBrowser(_ answer: String) throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.answer(.registration) { _ in
        answer == "refused" ? Fake.json(400, ["error": "invalid_redirect_uri"]) : Fake.html(200)
      }
      let auth = try b.auth()

      #expect(try failureText { try b.beginDirectly(auth) } != nil)
      #expect(b.server.requests(.registration).count == 1)
      #expect(b.browser.opened.isEmpty)
    }

    @Test func aRegistrationThatNamesNoRedirectsWorks() throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.answer(.registration) { _ in Fake.json(201, ["client_id": "client-bare"]) }

      _ = try b.begin(try b.auth())

      #expect(b.browser.opened.count == 1)
    }

    @Test func aRegistrationThatAddsARedirectWorks() throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.answer(.registration) { sent in
        var answer = sent.json?.object ?? [:]
        answer["client_id"] = "client-more"
        answer["redirect_uris"] = .array(
          [.string("https://more.example.com/")] + (answer["redirect_uris"]?.array ?? []))
        return Fake.json(201, .object(answer))
      }

      _ = try b.begin(try b.auth())

      #expect(b.browser.opened.count == 1)
    }
  }
}

// MARK: - The browser

extension MCPAuthTests {
  @Suite struct BrowserTests {
    @Test(arguments: ["http://auth.example.com", "file:///etc/hosts", "javascript:x"])
    func anUnsafeAuthorizeEndpointNeverReachesTheOpener(_ endpoint: String) throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.setServerMetadata(["authorization_endpoint": .string(endpoint)])
      let auth = try b.auth()

      #expect(try failureText { try b.beginDirectly(auth) } != nil)
      #expect(b.browser.opened.isEmpty)
    }

    @Test func anOpenerThatFailsKeepsTheAttemptWaiting() throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.browser.fail("sbtest no browser")
      let auth = try b.auth()

      let start = try b.begin(auth)

      #expect(!start.opened)
      #expect(start.openError?.contains("sbtest no browser") == true)
      #expect(start.openError?.contains(start.url) == false)
      #expect(auth.progress.waiting)
      let code = try b.approve(start)
      #expect(try b.failure(auth, start) == nil)
      #expect(b.keychain.record()?.accessToken == b.server.tokens(of: code)?.access)
    }

    @Test func aHeldCallbackPortStopsTheSignInBeforeTheBrowser() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let holder = try LocalPort.listen(0)
      defer { close(holder) }
      let port = try #require(boundPort(holder))
      let auth = try b.auth(clientId: "switchboard-desktop", callbackPort: port)

      let text = try failureText { try b.beginDirectly(auth) }

      #expect(text?.contains("\(port)") == true, "\(text ?? "the sign-in started")")
      #expect(b.browser.opened.isEmpty)
    }
  }
}

// MARK: - The callback

extension MCPAuthTests {
  @Suite struct CallbackTests {
    @Test func aWrongStateStoresNothingAndTheRightCallbackSignsIn() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.auth()
      let start = try b.begin(auth)
      let stolen = b.server.consent(start.url)

      for query in ["code=\(stolen)&state=wrong", "code=\(stolen)", "error=access_denied&state=wrong"] {
        #expect(try b.callBack(start, query) == 400)
      }
      #expect(b.server.requests(.code).isEmpty)
      #expect(b.keychain.writes.isEmpty)
      #expect(auth.progress.waiting)

      let code = try b.approve(start)
      try b.outcome(auth, start)
      #expect(b.keychain.record()?.accessToken == b.server.tokens(of: code)?.access)
    }

    @Test func anErrorAnswerEndsTheAttemptWithItsReason() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.auth()
      let start = try b.begin(auth)

      try b.callBack(start, "error=access_denied&error_description=User%20cancelled&state=\(start.state)")

      let text = try #require(try b.failure(auth, start))
      #expect(text.contains("access_denied") && text.contains("User cancelled"))
      #expect(!text.contains("IdP"), "\(text)")
      #expect(auth.progress.error?.contains("access_denied") == true)
      #expect(!auth.progress.waiting)
      #expect(auth.blocked == .needsSignIn)
      #expect(b.server.requests(.code).isEmpty)
      #expect(b.keychain.writes.isEmpty)
    }

    /// The first row lacks an `iss` that the server promised, and the second names another server.
    @Test(arguments: [(true, ""), (false, "&iss=https://other.example.com")])
    func aCallbackOfAnotherIssuerStoresNothing(_ promises: Bool, _ iss: String) throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.setServerMetadata(["authorization_response_iss_parameter_supported": .bool(promises)])
      let auth = try b.auth()
      let start = try b.begin(auth)

      try b.callBack(start, "code=\(b.server.consent(start.url))&state=\(start.state)\(iss)")

      #expect(try b.failure(auth, start) != nil)
      #expect(b.server.requests(.code).isEmpty)
      #expect(b.keychain.writes.isEmpty)
    }

    @Test func aCallbackOfThePromisedIssuerSignsIn() throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.setServerMetadata(["authorization_response_iss_parameter_supported": true])
      let auth = try b.auth()
      let start = try b.begin(auth)

      try b.callBack(start, "code=\(b.server.consent(start.url))&state=\(start.state)&iss=\(Fake.issuer)")

      #expect(try b.failure(auth, start) == nil)
    }

    @Test func theTimeoutEndsTheAttemptAndFreesItsPort() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.auth(seconds: 1)

      let start = try b.begin(auth)

      #expect(start.timeoutSeconds == 1)
      #expect(try b.failure(auth, start) != nil)
      #expect(!auth.progress.waiting && auth.progress.error != nil)
      #expect(auth.blocked == .needsSignIn)
      #expect(portFrees(start.port, within: 2))
    }
  }
}

// MARK: - Late tokens

/// Where a sign-in is when something ends it.
enum SignInPhase: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case discovery, wait, exchange, save
}

enum SignInEnder: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case cancel, signOut, close, newer
}

extension MCPAuthTests {
  @Suite struct LateTokenTests {
    /// Ends the current attempt. A newer attempt signs in, and this answers its tokens.
    private func end(_ b: SignInBench, _ auth: MCPAuth, by ender: SignInEnder) throws -> Fake.Tokens? {
      switch ender {
      case .cancel: try bounded { auth.cancel("sbtest cancelled") }
      case .signOut: try bounded { try auth.signOut() }
      case .close: try bounded { auth.close() }
      case .newer: return try b.signIn(auth)
      }
      return nil
    }

    /// The bench's `finish` checks nothing, so only MCPAuth keeps the late tokens out.
    @Test(arguments: SignInPhase.allCases, SignInEnder.allCases)
    func anAttemptThatEndedStoresNothing(_ phase: SignInPhase, _ ender: SignInEnder) throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.auth()
      let gate: Gate? =
        switch phase {
        case .discovery: b.server.hold(.serverMetadata)
        case .wait: nil
        case .exchange: b.server.hold(.code)
        case .save: b.finishes.hold()
        }
      defer { gate?.open() }
      let begin = Worker { try b.beginDirectly(auth) }
      var waiter: Worker<Void>?
      var first: StartedSignIn?
      if phase != .discovery {
        let start = try begin.get()
        first = start
        if phase != .wait { try b.approve(start) }
        waiter = Worker { try auth.outcome(start.attempt) }
        try waiter?.settle()
      }
      try gate?.waitForEntry()

      let newer = try end(b, auth, by: ender)
      gate?.open()
      if phase == .wait, let first { _ = try? b.approve(first) }

      if let waiter {
        #expect(try failureText { try waiter.get() } != nil)
      } else {
        #expect(try failureText { try begin.get() } != nil)
      }
      // If MCPAuth still calls `finish` for the ended attempt, this waits for that call. The checks below then see the
      // write that this test forbids.
      let ended = b.finishes.reaches(newer == nil ? 1 : 2, within: 0.5)
      #expect(ended || phase != .save)
      #expect(
        b.keychain.writes.compactMap { MCPOAuth.Record.decode($0)?.refreshToken } == [newer?.refresh].compactMap { $0 })
      #expect(b.keychain.items == (newer == nil ? [] : [SignInKeychain.item()]))
      if let newer {
        #expect(b.keychain.record()?.accessToken == newer.access)
        #expect(try b.token(auth) == newer.access)
      } else {
        #expect(try b.hasNoToken(auth))
        #expect(!auth.progress.waiting && !auth.progress.signedIn)
      }
      if phase == .discovery { #expect(b.browser.opened.count == (newer == nil ? 0 : 1)) }
      if phase == .wait { #expect(b.server.requests(.code).count == (newer == nil ? 0 : 1)) }
    }

    @Test func aWaiterGetsTheReasonOfTheCancel() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.auth()
      let start = try b.begin(auth)
      let waiter = Worker { try auth.outcome(start.attempt) }
      try waiter.settle()

      try bounded { auth.cancel("sbtest cancelled") }

      let text = try failureText { try waiter.get() }
      #expect(text?.contains("sbtest cancelled") == true, "\(text ?? "it signed in")")
      #expect(portFrees(start.port, within: 2))
    }

    @Test func aWaiterOfAReplacedAttemptGetsTheReason() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.auth()
      let first = try b.begin(auth)
      let waiter = Worker { try auth.outcome(first.attempt) }
      try waiter.settle()

      let second = try b.begin(auth)

      let text = try failureText { try waiter.get() }
      #expect(text?.contains("replaced") == true, "\(text ?? "it signed in")")
      #expect(first.attempt != second.attempt && first.state != second.state)
      try b.approve(second)
      #expect(try b.failure(auth, second) == nil)
    }

    @Test func aWaitThatArrivesLateGetsTheOutcome() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.auth()
      let good = try b.begin(auth)
      let code = try b.approve(good)
      try #require(b.finishes.reaches(1, within: 10))
      // Nobody waited yet, and the tokens are saved.
      #expect(b.keychain.record()?.accessToken == b.server.tokens(of: code)?.access)
      #expect(try b.failure(auth, good) == nil)
      #expect(try b.failure(auth, good) == nil)

      let bad = try b.begin(auth)
      try b.callBack(bad, "error=access_denied&state=\(bad.state)")
      for _ in 0..<2 { #expect(try b.failure(auth, bad)?.contains("access_denied") == true) }
    }

    /// The write has begun, so the sign-in counts. The cancel returns only once no write can follow it.
    @Test(arguments: [SignInEnder.cancel, .signOut, .close]) func anEndDuringTheWriteWaitsForIt(_ ender: SignInEnder)
      throws
    {
      let b = try SignInBench()
      defer { b.remove() }
      defer { b.keychain.releaseWrites() }
      let auth = try b.auth()
      let start = try b.begin(auth)
      try b.keychain.holdWrites()
      try b.approve(start)
      try #require(b.keychain.holdsWrite(within: 10))

      let ending = Worker {
        _ = try end(b, auth, by: ender)
        return b.keychain.writes.count
      }
      try ending.settle()
      #expect(!ending.isDone)
      b.keychain.releaseWrites()

      #expect(try ending.get() == 1)
      #expect(try b.failure(auth, start) == nil)
      #expect(b.keychain.writes.count == 1)
      #expect(b.keychain.items == (ender == .signOut ? [] : [SignInKeychain.item()]))
      #expect(try b.hasNoToken(auth) == (ender != .cancel))
    }

    /// A newer sign-in that waits for the write replaces the attempt, and the write still runs.
    @Test(arguments: [1, 3], SignInEnder.allCases)
    func anEndWaitsForTheWriteOfAReplacedAttempt(_ replacements: Int, _ ender: SignInEnder) throws {
      let b = try SignInBench()
      defer { b.remove() }
      defer { b.keychain.releaseWrites() }
      let auth = try b.auth()
      let start = try b.begin(auth)
      try b.keychain.holdWrites()
      try b.approve(start)
      try #require(b.keychain.holdsWrite(within: 10))
      var replaced: [Worker<StartedSignIn>] = []
      for _ in 0..<replacements {
        let begin = Worker { try b.beginDirectly(auth) }
        try begin.settle()
        replaced.append(begin)
      }

      let ending = Worker {
        if ender == .newer { _ = try b.beginDirectly(auth) } else { _ = try end(b, auth, by: ender) }
        return b.keychain.writes.count
      }
      try ending.settle()
      #expect(!ending.isDone)
      #expect(b.server.requests(.initialize).count == 1)
      b.keychain.releaseWrites()

      #expect(try ending.get() == 1)
      for begin in replaced { #expect(try failureText { try begin.get() } != nil) }
      #expect(b.browser.opened.count == (ender == .newer ? 2 : 1))
      #expect(b.keychain.writes.count == 1)
      #expect(b.keychain.items == (ender == .signOut ? [] : [SignInKeychain.item()]))
      #expect(auth.progress.waiting == (ender == .newer))
      #expect(try b.hasNoToken(auth) == (ender == .signOut || ender == .close))
    }

    /// The first attempt reaches the bind after the second one holds the port.
    @Test func aReplacedAttemptLeavesTheCallbackPort() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let port = try reservedPort()
      let auth = try b.auth(clientId: "switchboard-desktop", callbackPort: port)
      let gate = b.server.hold(.serverMetadata)
      defer { gate.open() }
      let first = Worker { try b.beginDirectly(auth) }
      try gate.waitForEntry()
      let second = try b.begin(auth)
      gate.open()

      #expect(try failureText { try first.get() }?.contains("replaced") == true)
      #expect(auth.progress.waiting && auth.progress.error == nil)
      try b.approve(second)
      #expect(try b.failure(auth, second) == nil)
      #expect(b.browser.opened == [second.url])
    }

    @Test func aClosedAuthBeginsNoSignIn() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.auth()
      try bounded { auth.close() }

      #expect(try failureText { try b.beginDirectly(auth) } != nil)

      #expect(!auth.progress.waiting)
      #expect(b.server.requests.isEmpty)
    }

    @Test func aCancelledSecondSignInKeepsTheFirst() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.auth()
      let tokens = try b.signIn(auth)
      _ = try b.begin(auth)
      #expect(auth.blocked == nil)

      try bounded { auth.cancel("sbtest cancelled") }

      #expect(auth.blocked == nil && auth.progress.signedIn)
      #expect(try b.token(auth) == tokens.access)
      #expect(b.keychain.record()?.accessToken == tokens.access)
    }
  }
}

// MARK: - Refresh

extension MCPAuthTests {
  @Suite struct RefreshTests {
    /// Starts ten calls, holds the first refresh until each call has returned or waits, and answers their results.
    /// Without the lock, each of the ten sends a refresh of its own before the gate opens.
    private func tenAtOnce<T>(_ b: SignInBench, _ call: @escaping () throws -> T) throws -> [T] {
      let gate = b.server.hold(.refresh)
      defer { gate.open() }
      let workers = (0..<10).map { _ in Worker(call) }
      try gate.waitForEntry()
      for worker in workers { try worker.settle() }
      gate.open()
      return try workers.map { try $0.get() }
    }

    private func expectOneRefresh(
      _ b: SignInBench, _ auth: MCPAuth, _ sourceLocation: SourceLocation = #_sourceLocation
    )
      throws
    {
      #expect(b.server.requests(.refresh).count == 1, sourceLocation: sourceLocation)
      let issued = try #require(b.server.issued.last, sourceLocation: sourceLocation)
      #expect(b.server.issued.count == 1, sourceLocation: sourceLocation)
      #expect(b.keychain.record()?.refreshToken == issued.refresh, sourceLocation: sourceLocation)
      #expect(b.keychain.record()?.accessToken == issued.access, sourceLocation: sourceLocation)
      #expect(try b.token(auth) == issued.access, sourceLocation: sourceLocation)
      #expect(auth.blocked == nil, sourceLocation: sourceLocation)
    }

    @Test func tenThreadsAtTheExpirySendOneRefresh() throws {
      let b = try SignInBench()
      defer { b.remove() }
      try b.seed()
      let auth = try b.loadedAuth()

      let tokens = try tenAtOnce(b) { try auth.header().secret }

      #expect(tokens.allSatisfy { $0 == b.server.issued.last?.access })
      try expectOneRefresh(b, auth)
    }

    @Test func tenReportsOfOneRejectedTokenSendOneRefresh() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let old = try #require(try b.seed(expiresIn: 3600).accessToken)
      let auth = try b.loadedAuth()

      let retries = try tenAtOnce(b) { try auth.rejected(old, afterRetry: false) }

      #expect(retries.allSatisfy { $0 })
      try expectOneRefresh(b, auth)
    }

    @Test func aReportOfAnOlderTokenSendsNothing() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let old = try #require(try b.seed(expiresIn: 3600).accessToken)
      let auth = try b.loadedAuth()
      #expect(try bounded { try auth.rejected(old, afterRetry: false) })

      #expect(try bounded { try auth.rejected(old, afterRetry: false) })

      try expectOneRefresh(b, auth)
    }

    /// The second report is of the token that the refresh gave, so a refresh can't help.
    @Test func aNewTokenThatTheServerRefusesEndsTheSignIn() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let old = try #require(try b.seed(expiresIn: 3600).accessToken)
      let auth = try b.loadedAuth()
      #expect(try bounded { try auth.rejected(old, afterRetry: false) })
      let new = try b.token(auth)

      #expect(try !bounded { try auth.rejected(new, afterRetry: true) })

      #expect(auth.blocked == .needsSignIn)
      #expect(auth.progress.error != nil && !auth.progress.signedIn)
      #expect(b.keychain.items.isEmpty)
      #expect(try b.hasNoToken(auth))
      #expect(b.server.requests(.refresh).count == 1)
    }

    @Test func aLateReportAfterARetryKeepsANewerToken() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let old = try #require(try b.seed(expiresIn: 3600).accessToken)
      let auth = try b.loadedAuth()
      #expect(try bounded { try auth.rejected(old, afterRetry: false) })

      _ = try bounded { try auth.rejected(old, afterRetry: true) }

      try expectOneRefresh(b, auth)
    }

    /// The answer can have been lost after the server spent the token, so the threads that waited don't send it again.
    @Test func tenThreadsShareOneFailedRefresh() throws {
      let b = try SignInBench()
      defer { b.remove() }
      try b.seed()
      b.server.answer(.refresh) { _ in Fake.json(503, [:]) }
      let auth = try b.loadedAuth()

      let failures = try tenAtOnce(b) { () -> Bool in
        do {
          _ = try auth.header()
          return false
        } catch { return true }
      }

      #expect(failures.allSatisfy { $0 })
      #expect(b.server.requests(.refresh).count == 1)
      #expect(try b.hasNoToken(auth))
      #expect(b.server.requests(.refresh).count == 2)
    }

    @Test func aRotatedTokenIsStoredBeforeTheTokenReturns() throws {
      let b = try SignInBench()
      defer { b.remove() }
      try b.seed()
      let auth = try b.loadedAuth()

      let (token, stored) = try bounded { (try auth.header().secret, b.keychain.record()) }

      let issued = try #require(b.server.issued.last)
      #expect(token == issued.access)
      #expect(stored?.refreshToken == issued.refresh)
    }

    @Test func anAnswerWithoutARefreshTokenKeepsTheOldOne() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let seeded = try b.seed()
      b.server.setTokenFields(["refresh_token": nil])
      let auth = try b.loadedAuth()

      let token = try b.token(auth)

      #expect(token == b.server.issued.last?.access)
      #expect(b.keychain.record()?.refreshToken == seeded.refreshToken)
      #expect(b.keychain.record()?.accessToken == token)
    }

    @Test func theNextRefreshSendsTheRotatedToken() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let seeded = try b.seed()
      let auth = try b.loadedAuth()

      _ = try b.token(auth)
      b.clock.advance(seconds: 7200)
      let token = try b.token(auth)

      #expect(
        b.server.requests(.refresh).map { $0.field("refresh_token") }
          == [seeded.refreshToken, b.server.issued.first?.refresh])
      #expect(token == b.server.issued.last?.access)
    }

    /// Metadata that names another endpoint can't send the refresh token there.
    @Test func aRefreshAsksOnlyTheStoredEndpoint() throws {
      let b = try SignInBench()
      defer { b.remove() }
      try b.seed()
      b.server.setServerMetadata(["token_endpoint": "https://other.example.com/token"])

      _ = try b.token(try b.loadedAuth())

      #expect(b.server.requests.map(\.url) == [Fake.token])
    }

    /// Tokens stay with the exact server and client that the user signed in for.
    @Test(
      arguments: [
        (Fake.mcp + "/v2", nil), ("https://tickets.example.com/other", nil), (Fake.mcp, "switchboard-desktop"),
      ] as [(String, String?)])
    func aRecordOfAnotherServerOrClientCountsAsNoSignIn(_ url: String, _ clientId: String?) throws {
      let b = try SignInBench()
      defer { b.remove() }
      try b.seed()
      let auth = try b.auth(url: url, clientId: clientId)

      try bounded { auth.load() }

      #expect(auth.blocked == .needsSignIn)
      #expect(try b.hasNoToken(auth))
      #expect(b.server.requests.isEmpty)
    }
  }
}

// MARK: - Refreshes that fail

/// Answers to a refresh that say nothing about the refresh token.
enum InconclusiveRefresh: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case dropped, redirected, redirectedOnItsOrigin, status302, status404, status429, status500, status503
  case unknownError, htmlWith400, htmlWith200, noAccessToken

  func answer() throws -> FakeSignInServer.Answer {
    let refused: JSON = ["error": "invalid_grant"]
    switch self {
    case .dropped: throw URLError(.networkConnectionLost)
    case .redirected: throw MCPError.redirected(to: "https://other.example.com:443")
    case .redirectedOnItsOrigin: throw MCPError.transport("the server redirected it, and sbd follows no redirect here")
    case .status302: return (302, ["location": "https://other.example.com/token"], Data())
    // MCPAuth takes `invalid_grant` as a refusal only with a 400, a 401, or a 403.
    case .status404: return Fake.json(404, refused)
    case .status429: return Fake.json(429, refused)
    case .status500: return Fake.json(500, refused)
    case .status503: return Fake.json(503, refused)
    case .unknownError: return Fake.json(400, ["error": "sbtest_unknown"])
    case .htmlWith400: return Fake.html(400)
    case .htmlWith200: return Fake.html(200)
    case .noAccessToken: return Fake.json(200, ["token_type": "Bearer", "expires_in": 3600])
    }
  }
}

extension MCPAuthTests {
  @Suite struct RefreshFailureTests {
    static let refusals =
      [
        "invalid_grant", "invalid_client", "unauthorized_client", "unsupported_grant_type", "invalid_request",
        "invalid_scope", "invalid_target",
      ].map { (400, $0) } + [(401, "invalid_client"), (401, "invalid_grant"), (403, "invalid_grant")]

    @Test(arguments: refusals) func aRefusedRefreshEndsTheSignIn(_ status: Int, _ error: String) throws {
      let b = try SignInBench()
      defer { b.remove() }
      try b.seed()
      b.server.answer(.refresh) { _ in Fake.json(status, ["error": .string(error)]) }
      let auth = try b.loadedAuth()

      #expect(try b.hasNoToken(auth))

      #expect(auth.blocked == .needsSignIn)
      #expect(auth.progress.error?.contains(error) == true && !auth.progress.signedIn)
      #expect(b.keychain.items.isEmpty)
      #expect(try b.hasNoToken(auth))
      #expect(b.server.requests(.refresh).count == 1)
    }

    /// The item stays in the Keychain, and sbd must not read it back.
    @Test func aRefusedSignInThatCannotBeDeletedStaysEnded() throws {
      let b = try SignInBench()
      defer { b.remove() }
      try b.seed()
      try b.keychain.fail(.delete)
      b.server.answer(.refresh) { _ in Fake.json(400, ["error": "invalid_grant"]) }
      let auth = try b.loadedAuth()
      #expect(try b.hasNoToken(auth))

      try bounded { auth.load() }

      #expect(try b.hasNoToken(auth))
      #expect(auth.blocked == .needsSignIn)
      #expect(auth.progress.error?.contains("invalid_grant") == true)
      #expect(b.server.requests(.refresh).count == 1)
    }

    @Test func aMissingSignInThrowsAndNamesTheCommand() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.loadedAuth()

      #expect(try failureText { try auth.header() }?.contains("sb ext signin acme.tickets") == true)
    }

    @Test func aServerThatAnswersTooLateIsNamedWithTheTimeLimit() throws {
      let b = try SignInBench()
      defer { b.remove() }
      try b.seed()
      b.server.answer(.refresh) { _ in throw URLError(.timedOut) }
      let auth = try b.loadedAuth()
      b.clock.advance(seconds: 7200)

      #expect(try failureText { try auth.header() }?.contains("the sign-in server did not answer within 30 s") == true)
    }

    @Test(arguments: InconclusiveRefresh.allCases)
    func anInconclusiveAnswerKeepsTheSignIn(_ answer: InconclusiveRefresh) throws {
      let b = try SignInBench()
      defer { b.remove() }
      let seeded = try b.seed()
      b.server.answer(.refresh) { _ in try answer.answer() }
      let auth = try b.loadedAuth()

      let text = try failureText { try auth.header() }

      #expect(text?.contains("sb ext signin acme.tickets") == true, "\(text ?? "no error")")
      #expect(auth.blocked == nil && auth.progress.signedIn)
      #expect(b.keychain.record() == seeded)
      #expect(b.server.requests.map(\.url) == [Fake.token])

      b.server.answer(.refresh, nil)
      #expect(try b.token(auth) == b.server.issued.last?.access)
      #expect(b.server.requests(.refresh).last?.field("refresh_token") == seeded.refreshToken)
    }
  }
}

// MARK: - Expiry

extension MCPAuthTests {
  @Suite struct ExpiryTests {
    @Test(arguments: [(61, 0), (59, 1)] as [(Int64, Int)])
    func anHoursTokenIsRenewedInItsLastMinute(_ left: Int64, _ refreshes: Int) throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.auth()
      try b.signIn(auth)
      b.clock.advance(seconds: 3600 - left)

      let token = try b.token(auth)

      #expect(b.server.requests(.refresh).count == refreshes)
      #expect(token == b.server.issued.last?.access)
    }

    /// A margin of a minute would refresh this token at every use.
    @Test func aThirtySecondTokenServesTenThreads() throws {
      let b = try SignInBench()
      defer { b.remove() }
      try b.seed()
      b.server.setTokenFields(["expires_in": 30])
      let auth = try b.loadedAuth()
      let first = try b.token(auth)

      let tokens = try (0..<10).map { _ in Worker { try auth.header().secret } }.map { try $0.get() }

      #expect(tokens.allSatisfy { $0 == first })
      #expect(b.server.requests(.refresh).count == 1)
      b.clock.advance(seconds: 14)
      #expect(try b.token(auth) == first)
      b.clock.advance(seconds: 2)
      #expect(try b.token(auth) != first)
      #expect(b.server.requests(.refresh).count == 2)
    }

    static let unusable: [Named<JSON?>] = [
      Named("missing", nil), Named("text", "3600"), Named("zero", 0), Named("negative", -60), Named("tooLarge", 1e300),
      Named("null", .null),
    ]

    @Test(arguments: unusable) func aTokenWithoutAUsableLifetimeLastsUntilARefusal(_ lifetime: Named<JSON?>) throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.setTokenFields(["expires_in": lifetime.value])
      let auth = try b.auth()
      let tokens = try b.signIn(auth)
      b.clock.advance(seconds: 10 * 365 * 86_400)

      #expect(try b.token(auth) == tokens.access)
      #expect(b.server.requests(.refresh).isEmpty)

      #expect(try bounded { try auth.rejected(tokens.access, afterRetry: false) })
      #expect(b.server.requests(.refresh).count == 1)
    }

    @Test func anExpiredTokenWithoutARefreshTokenNeedsASignIn() throws {
      let b = try SignInBench()
      defer { b.remove() }
      try b.seed(refresh: nil)
      let auth = try b.loadedAuth()

      #expect(try b.hasNoToken(auth))

      #expect(auth.blocked == .needsSignIn)
      #expect(b.server.requests.isEmpty)
    }

    @Test func aRefusedTokenWithoutARefreshTokenNeedsASignIn() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let old = try #require(try b.seed(expiresIn: 3600, refresh: nil).accessToken)
      let auth = try b.loadedAuth()
      #expect(try b.token(auth) == old)

      #expect(try failureText { try auth.rejected(old, afterRetry: false) } != nil)

      #expect(auth.blocked == .needsSignIn)
      #expect(b.keychain.items.isEmpty)
      #expect(b.server.requests.isEmpty)
    }
  }
}

// MARK: - Deletion

extension MCPAuthTests {
  @Suite struct DeletionTests {
    /// Whether the sign-out ended or ran a deletion within the seconds.
    private func deletes(_ b: SignInBench, _ signOut: Worker<Void>, within seconds: Double) -> Bool {
      waitUntil(seconds: seconds) {
        signOut.isDone || b.keychain.calls.contains { $0.hasPrefix("delete-generic-password") }
      }
    }

    /// Without the lock, the sign-out deletes while the refresh is held, and the refresh can then write the record
    /// again.
    @Test func aSignOutDuringARefreshLeavesNoItem() throws {
      let b = try SignInBench()
      defer { b.remove() }
      try b.seed()
      let auth = try b.loadedAuth()
      let gate = b.server.hold(.refresh)
      defer { gate.open() }
      let refresh = Worker { try auth.header().secret }
      try gate.waitForEntry()

      let signOut = Worker<Void> { try auth.signOut() }
      try signOut.settle()
      #expect(!deletes(b, signOut, within: 1))
      gate.open()
      _ = try refresh.result()
      try signOut.get()

      #expect(b.keychain.items.isEmpty)
      #expect(auth.blocked == .needsSignIn)
      #expect(try b.hasNoToken(auth))
      #expect(b.server.requests(.refresh).count == 1)
    }

    @Test func aCloseDuringARefreshStopsLaterWrites() throws {
      let b = try SignInBench()
      defer { b.remove() }
      try b.seed()
      let auth = try b.loadedAuth()
      let gate = b.server.hold(.refresh)
      defer { gate.open() }
      let refresh = Worker { try auth.header().secret }
      try gate.waitForEntry()

      let closing = Worker {
        auth.close()
        return b.keychain.writes.count
      }
      try closing.settle()
      gate.open()
      let writesAtClose = try closing.get()
      _ = try refresh.result()

      #expect(b.keychain.writes.count == writesAtClose)
      let issued = try #require(b.server.issued.last)
      #expect(b.keychain.record()?.refreshToken == issued.refresh, "a replacement reads the new token")
    }

    /// A closed MCPAuth has a replacement, which reads the same Keychain item.
    @Test func aClosedAuthSpendsNoRefreshToken() throws {
      let b = try SignInBench()
      defer { b.remove() }
      try b.seed()
      let auth = try b.loadedAuth()

      try bounded { auth.close() }

      #expect(try b.hasNoToken(auth))
      #expect(b.server.requests.isEmpty)
      #expect(b.keychain.writes.isEmpty)
    }

    @Test func aFailedDeleteKeepsTheSignInAndReportsIt() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.auth()
      let tokens = try b.signIn(auth)
      try b.keychain.fail(.delete)

      #expect(try failureText { try auth.signOut() } != nil)
      #expect(auth.blocked == nil && auth.progress.signedIn)
      #expect(try b.token(auth) == tokens.access)
      #expect(b.keychain.record()?.refreshToken == tokens.refresh)

      try b.keychain.fail(.delete, false)
      try bounded { try auth.signOut() }
      #expect(b.keychain.items.isEmpty)
      #expect(auth.blocked == .needsSignIn)
    }
  }
}

// MARK: - The Keychain

extension MCPAuthTests {
  @Suite struct KeychainTests {
    /// `security -i` runs a line of this many bytes, line break included, as one command.
    private static let limit = 4095

    private func lineBytes(_ id: String, _ record: MCPOAuth.Record) throws -> Int {
      let account = "oauth:https:tickets.example.com:443"
      return "add-generic-password -U -s switchboard-ext-\(id) -a \(account) -w \(try record.encoded())\n".utf8.count
    }

    /// An id and tokens whose line has exactly the limit's bytes. Base64 grows by four bytes at a time, so the id
    /// makes up the rest.
    private func fullLine(_ b: SignInBench) throws -> (id: String, tokens: Fake.Tokens) {
      let refresh = Fake.secret("Refresh")
      let short = record(b, Fake.Tokens(access: "", refresh: refresh))
      let encoded = try short.encoded()
      let json = try #require(Data(base64Encoded: encoded)).count
      for padding in 0..<4 {
        let id = SignInBench.id + String(repeating: "x", count: padding)
        let room = Self.limit - (try lineBytes(id, short) - encoded.utf8.count)
        guard room % 4 == 0 else { continue }
        return (id, Fake.Tokens(access: String(repeating: "a", count: room / 4 * 3 - json), refresh: refresh))
      }
      throw BenchFailure("no id gives a line of \(Self.limit) bytes")
    }

    private func give(_ b: SignInBench, _ tokens: Fake.Tokens) {
      b.server.setTokenFields([
        "access_token": .string(tokens.access), "refresh_token": tokens.refresh.map(JSON.string),
      ])
    }

    @Test func aRecordAtTheLimitIsStoredWhole() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let (id, tokens) = try fullLine(b)
      #expect(try lineBytes(id, record(b, tokens)) == Self.limit)
      give(b, tokens)

      try b.signIn(try b.auth(id: id))

      #expect(b.keychain.record(id) == record(b, tokens))
      #expect(b.keychain.commandLines.last.map { $0.utf8.count + 1 } == Self.limit)
    }

    @Test func aRecordOneByteOverLeavesTheAccessTokenInMemory() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let full = try fullLine(b)
      let (id, tokens) = (full.id + "x", full.tokens)
      #expect(try lineBytes(id, record(b, tokens)) == Self.limit + 1)
      give(b, tokens)
      let auth = try b.auth(id: id)

      try b.signIn(auth)

      #expect(try b.token(auth) == tokens.access)
      #expect(b.server.requests(.refresh).isEmpty)
      let stored = try #require(b.keychain.record(id))
      #expect(stored.accessToken == nil)
      #expect(stored.refreshToken == tokens.refresh)
      #expect(b.keychain.commandLines.allSatisfy { $0.utf8.count + 1 <= Self.limit })

      b.server.setTokenFields([:])
      let restarted = try b.auth(id: id)
      try bounded { restarted.load() }
      #expect(restarted.blocked == nil)
      #expect(try b.token(restarted) == b.server.issued.last?.access)
      #expect(b.server.requests(.refresh).map { $0.field("refresh_token") } == [tokens.refresh])
    }

    @Test func aLongTokenWithoutARefreshTokenLastsUntilSbdRestarts() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let tokens = Fake.Tokens(access: String(repeating: "a", count: 5_000), refresh: nil)
      give(b, tokens)
      // An earlier sign-in that a restart must not bring back.
      try b.seed(expiresIn: 3600)
      let auth = try b.loadedAuth()

      try b.signIn(auth)

      #expect(auth.blocked == nil)
      #expect(try b.token(auth) == tokens.access)
      #expect(b.keychain.items.isEmpty)
      let restarted = try b.loadedAuth()
      #expect(restarted.blocked == .needsSignIn)
      #expect(try b.hasNoToken(restarted))
    }

    @Test func aRecordThatIsTooLongWithoutTheAccessTokenFailsTheSignIn() throws {
      let b = try SignInBench()
      defer { b.remove() }
      give(b, Fake.Tokens(access: Fake.secret("Access"), refresh: String(repeating: "r", count: 5_000)))
      let auth = try b.auth()
      let start = try b.begin(auth)
      try b.approve(start)

      let text = try #require(try b.failure(auth, start), "the sign-in worked")

      #expect(text.contains("Keychain") && !text.contains("rrrrrrrr"), "\(text)")
      #expect(b.keychain.items.isEmpty)
      #expect(auth.blocked == .needsSignIn)
      #expect(try b.hasNoToken(auth))
    }

    @Test func aSignInThatCannotBeSavedStaysInMemoryUntilTheNextUse() throws {
      let b = try SignInBench()
      defer { b.remove() }
      try b.keychain.fail(.add)
      let auth = try b.auth()

      let tokens = try b.signIn(auth)
      #expect(auth.blocked == nil)
      #expect(try b.token(auth) == tokens.access)
      #expect(b.keychain.items.isEmpty)

      try b.keychain.fail(.add, false)
      #expect(try b.token(auth) == tokens.access)
      #expect(b.keychain.record() == record(b, tokens))
    }

    @Test func aRefreshThatCannotBeSavedStaysInMemoryUntilTheNextUse() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let seeded = try b.seed()
      let auth = try b.loadedAuth()
      try b.keychain.fail(.add)

      let token = try b.token(auth)
      let issued = try #require(b.server.issued.last)
      #expect(token == issued.access)
      #expect(b.keychain.record() == seeded)
      #expect(!b.logs.lines.isEmpty)
      let refresh = try #require(issued.refresh)
      #expect(b.logs.lines.allSatisfy { !$0.contains(issued.access) && !$0.contains(refresh) })

      try b.keychain.fail(.add, false)
      #expect(try b.token(auth) == issued.access)
      #expect(b.keychain.record()?.refreshToken == issued.refresh)
      #expect(b.server.requests(.refresh).count == 1)
    }

    /// Another person may have signed in the first time.
    @Test func aSignInThatCannotBeSavedRemovesTheOlderOne() throws {
      let b = try SignInBench()
      defer { b.remove() }
      try b.seed(expiresIn: 3600)
      let auth = try b.loadedAuth()
      try b.keychain.fail(.add)

      let tokens = try b.signIn(auth)

      #expect(b.keychain.items.isEmpty)
      let restarted = try b.loadedAuth()
      #expect(restarted.blocked == .needsSignIn)
      #expect(try b.token(auth) == tokens.access)

      try b.keychain.fail(.add, false)
      #expect(try b.token(auth) == tokens.access)
      #expect(b.keychain.record() == record(b, tokens))
    }

    @Test(arguments: [false, true])
    func anOlderSignInThatCannotBeRemovedGoesAtTheNextUse(_ refreshes: Bool) throws {
      let b = try SignInBench()
      defer { b.remove() }
      let seeded = try b.seed(expiresIn: 3600)
      let auth = try b.loadedAuth()
      try b.keychain.fail(.add)
      try b.keychain.fail(.delete)
      try b.signIn(auth)
      #expect(b.keychain.record() == seeded)
      try b.keychain.fail(.delete, false)
      if refreshes { b.clock.advance(seconds: 7200) }

      let token = try b.token(auth)

      #expect(token == b.server.issued.last?.access)
      #expect(b.server.requests(.refresh).count == (refreshes ? 1 : 0))
      #expect(b.keychain.items.isEmpty)
    }

    /// Once the new sign-in has its own item, a failed write leaves that item.
    @Test func aFailedWriteAfterASavedSignInKeepsItsItem() throws {
      let b = try SignInBench()
      defer { b.remove() }
      try b.seed(expiresIn: 3600)
      let auth = try b.loadedAuth()
      let saved = record(b, try b.signIn(auth))
      try b.keychain.fail(.add)
      b.clock.advance(seconds: 7200)

      _ = try b.token(auth)

      #expect(b.server.requests(.refresh).count == 1)
      #expect(b.keychain.record() == saved)
    }

    @Test func aRefreshTokenOverTheLimitStoresNothing() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let long = JSON.string(String(repeating: "r", count: 200_000))
      b.server.setTokenFields(["refresh_token": long])
      let auth = try b.auth()
      let start = try b.begin(auth)
      try b.approve(start)

      let text = try #require(try b.failure(auth, start), "the sign-in worked")

      #expect(text.contains("refresh_token") && !text.contains("rrrr"), "\(text.prefix(200))")
      #expect(b.keychain.items.isEmpty)

      let seeded = try b.seed()
      let restarted = try b.loadedAuth()
      #expect(try b.hasNoToken(restarted))
      #expect(restarted.blocked == nil)
      #expect(b.keychain.record() == seeded)
    }

    @Test func aKeychainThatCannotBeReadIsNotASignOut() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let seeded = try b.seed(expiresIn: 3600)
      try b.keychain.fail(.find)
      let auth = try b.loadedAuth()
      guard case .failed = auth.blocked else {
        Issue.record("the state is \(String(describing: auth.blocked))")
        return
      }
      #expect(!auth.progress.signedIn)

      try b.keychain.fail(.find, false)
      try bounded { auth.load() }

      #expect(auth.blocked == nil)
      #expect(try b.token(auth) == seeded.accessToken)
    }

    /// The app asks for these every few seconds, also while a refresh holds the token lock.
    @Test func theStateRunsNoSecurityAndWaitsForNoRefresh() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let unread = try b.auth()
      try b.seed()
      let auth = try b.loadedAuth()
      let gate = b.server.hold(.refresh)
      defer { gate.open() }
      let refresh = Worker { try auth.header().secret }
      try gate.waitForEntry()
      let calls = b.keychain.calls.count

      for auth in [unread, auth] {
        _ = try bounded { (auth.blocked, auth.isSet, auth.progress) }
      }

      #expect(b.keychain.calls.count == calls)
      #expect(!refresh.isDone)
    }
  }
}

// MARK: - Text

/// Where a server repeats a secret in its error.
enum EchoPlace: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case error, description
  /// Far enough in that the cut at 200 characters goes through the secret.
  case cutDescription

  func answer(_ status: Int, _ secret: String) -> FakeSignInServer.Answer {
    switch self {
    case .error: Fake.json(status, ["error": .string(secret)])
    case .description: Fake.json(status, ["error": "invalid_grant", "error_description": .string("no \(secret)")])
    case .cutDescription:
      Fake.json(
        status,
        ["error": "invalid_grant", "error_description": .string(String(repeating: "z", count: 180) + secret)])
    }
  }
}

extension MCPAuthTests {
  @Suite struct TextTests {
    /// Checks that no text holds the start of a secret, which also finds a secret that was cut.
    private func expectNone(
      of secrets: [String?], in texts: [String], sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
      for secret in secrets {
        let start = try #require(secret, sourceLocation: sourceLocation).prefix(12)
        for text in texts { #expect(!text.contains(start), "\(text)", sourceLocation: sourceLocation) }
      }
    }

    /// A bench whose registered client has a secret in its token requests.
    private func benchWithSecret() throws -> SignInBench {
      let b = try SignInBench()
      b.server.setServerMetadata(["token_endpoint_auth_methods_supported": ["client_secret_post"]])
      b.server.setRegistration(["client_secret": .string(Fake.secret("Secret"))])
      return b
    }

    @Test(arguments: ["code", "code_verifier", "client_secret"], EchoPlace.allCases)
    func anExchangeThatEchoesASecretShowsNone(_ field: String, _ place: EchoPlace) throws {
      let b = try benchWithSecret()
      defer { b.remove() }
      b.server.answer(.code) { place.answer(400, $0.field(field) ?? "") }
      let auth = try b.auth()
      let start = try b.begin(auth)
      try b.approve(start)

      let error = try #require(try b.failure(auth, start))

      let sent = try #require(b.server.requests(.code).first)
      try expectNone(
        of: [sent.field("code"), sent.field("code_verifier"), sent.field("client_secret"), start.state],
        in: [error] + b.shownTexts(auth) + b.keychain.calls)
    }

    @Test(arguments: ["refresh_token", "client_secret", "access"], EchoPlace.allCases)
    func aRefreshThatEchoesASecretShowsNone(_ field: String, _ place: EchoPlace) throws {
      let b = try benchWithSecret()
      defer { b.remove() }
      let auth = try b.auth()
      let tokens = try b.signIn(auth)
      b.clock.advance(seconds: 7200)

      // A 503 keeps the sign-in, and the 400 with invalid_grant ends it.
      var texts: [String] = []
      for status in [503, 400] {
        b.server.answer(.refresh) { place.answer(status, field == "access" ? tokens.access : $0.field(field) ?? "") }
        texts += [try failureText { try auth.header() }].compactMap { $0 } + b.shownTexts(auth)
      }

      #expect(!texts.isEmpty)
      let sent = try #require(b.server.requests(.refresh).first)
      try expectNone(
        of: [tokens.access, tokens.refresh, sent.field("client_secret")], in: texts + b.keychain.calls)
    }

    @Test func anErrorOfARedirectIsShort() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let origin = "https://" + String(repeating: "a", count: 100_000)
      b.server.answer(.initialize) { _ in throw MCPError.redirected(to: origin) }
      let auth = try b.auth()

      let text = try #require(try failureText { try b.beginDirectly(auth) })

      #expect(text.contains("redirected") && text.count < 1_000, "\(text.prefix(200))")
    }

    /// `URL.host` decodes the percent-encoded host of a redirect, so the host can hold any character.
    @Test func anErrorOfARedirectHoldsNoTerminalCodeAndNoSplitSecret() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let seeded = try b.seed()
      let refresh = try #require(seeded.refreshToken)
      let code = "\u{1B}[31m"
      let auth = try b.loadedAuth()
      b.server.answer(.refresh) { _ in
        throw MCPError.redirected(
          to: "https://\(code)red\u{7}.example.com/\(refresh.prefix(4))\(code)\(refresh.dropFirst(4))")
      }
      b.server.answer(.initialize) { _ in throw MCPError.redirected(to: "https://\(code)red\u{7}.example.com:443") }

      let texts = [try failureText { try auth.header() }, try failureText { try b.beginDirectly(auth) }]
        .compactMap { $0 }

      #expect(texts.count == 2 && texts.allSatisfy { $0.contains("https://red.example.com") }, "\(texts)")
      let shown = texts + b.shownTexts(auth)
      #expect(!shown.contains { $0.unicodeScalars.contains { $0.properties.generalCategory == .control } }, "\(shown)")
      try expectNone(of: [refresh], in: shown)
    }

    @Test func aBasicHeaderThatComesBackShowsNoSecret() throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.setServerMetadata(["token_endpoint_auth_methods_supported": ["client_secret_basic"]])
      b.server.setRegistration(["client_secret": .string(Fake.secret("Secret"))])
      b.server.answer(.code) {
        Fake.json(400, ["error": .string($0.header("Authorization")?.replacingOccurrences(of: "=", with: "") ?? "")])
      }
      let auth = try b.auth()
      let start = try b.begin(auth)
      try b.approve(start)

      let error = try #require(try b.failure(auth, start))

      let header = try #require(b.server.requests(.code).first?.header("Authorization"))
      try expectNone(of: [String(header.dropFirst("Basic ".count))], in: [error] + b.shownTexts(auth))
    }

    @Test func aCallbackThatEchoesASecretShowsNone() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let secret = Fake.secret("Secret")
      b.server.setServerMetadata(["token_endpoint_auth_methods_supported": ["client_secret_post"]])
      b.server.setRegistration(["client_secret": .string(secret)])
      let auth = try b.auth()
      let start = try b.begin(auth)
      let code = Fake.secret("Code")

      let padding = String(repeating: "z", count: 185)
      try b.callBack(
        start,
        "error=\(secret)&error_description=\(start.state)-\(code)\(padding)\(secret)&code=\(code)&state=\(start.state)")

      let error = try #require(try b.failure(auth, start))
      try expectNone(of: [secret, code, start.state], in: [error] + b.shownTexts(auth))
    }

    @Test func aURLOfTheServersMetadataIsLoggedWithoutItsQuery() throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.setServerMetadata(["token_endpoint": "http://auth.example.com/x?sbtest-query=1"])
      let auth = try b.auth()

      #expect(try failureText { try b.beginDirectly(auth) } != nil)

      #expect(b.logs.lines.contains { $0.contains("http://auth.example.com/x") })
      #expect(b.logs.lines.allSatisfy { !$0.contains("sbtest-query") })
    }

    @Test func aWholeLifeLogsNoSecretAndNoQuery() throws {
      let b = try benchWithSecret()
      defer { b.remove() }
      b.browser.fail("sbtest no browser")
      let auth = try b.auth()
      let start = try b.begin(auth)
      let code = try b.approve(start)
      try b.outcome(auth, start)
      b.clock.advance(seconds: 7200)
      _ = try b.token(auth)
      try bounded { try auth.signOut() }

      let grant = try #require(b.server.requests(.code).first)
      let secrets = b.server.issued.flatMap { [$0.access, $0.refresh] }
      #expect(b.server.issued.count == 2)
      try expectNone(
        of: secrets + [code, start.state, grant.field("code_verifier"), grant.field("client_secret")],
        in: b.shownTexts(auth) + b.keychain.calls)
      for line in b.logs.lines {
        #expect(line.firstMatch(of: #/https?://[^\s]*\?/#) == nil, "\(line)")
      }
    }
  }
}

// MARK: - The transport

/// sbd's own transport, against a server on this Mac.
extension MCPAuthTests {
  @Suite struct TransportTests {
    @Test(arguments: [302, 307], [true, false])
    func aRedirectIsNotFollowed(_ status: Int, _ sameOrigin: Bool) throws {
      let b = try SignInBench()
      defer { b.remove() }
      let (asked, other) = (try CannedServer(), try CannedServer())
      defer {
        asked.stop()
        other.stop()
      }
      asked.answer(
        "/mcp", status: "\(status) Moved", headers: ["Location": (sameOrigin ? asked : other).base + "/elsewhere"])
      let auth = try b.liveAuth(url: asked.base + "/mcp")

      #expect(try failureText { try b.beginDirectly(auth) } != nil)

      #expect(asked.paths == ["/mcp"])
      #expect(other.paths.isEmpty)
    }

    /// The metadata names a server on this Mac, so a sign-in that took it would ask for that server's metadata.
    @Test func anAnswerOver256KBIsRefused() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let server = try CannedServer()
      defer { server.stop() }
      let metadata = "/.well-known/oauth-protected-resource/mcp"
      server.answer("/mcp", status: "401 Unauthorized")
      let json: JSON = [
        "resource": .string(server.base + "/mcp"), "authorization_servers": [.string(server.base)],
        "padding": .string(String(repeating: "x", count: 256 * 1024)),
      ]
      server.answer(metadata, status: "200 OK", headers: ["Content-Type": "application/json"], body: json.text)
      let auth = try b.liveAuth(url: server.base + "/mcp")

      #expect(try failureText { try b.beginDirectly(auth) }?.contains("over 256 KB") == true)

      #expect(server.paths == ["/mcp", metadata])
    }
  }
}

// MARK: - Several hosts

extension MCPAuthTests {
  @Suite struct HostQuestionTests {
    private static let own = "auth.example.com"
    private static let promise = "authorization_response_iss_parameter_supported"
    private static let cases: [(String, String, SignInHosts)] = [
      (
        "authorization_endpoint", Fake.otherPage,
        .init(issuer: own, page: "login.example.net", token: own, registration: own)
      ),
      (
        "token_endpoint", Fake.otherToken, .init(issuer: own, page: own, token: "tokens.example.net", registration: own)
      ),
      (
        "registration_endpoint", Fake.otherRegister,
        .init(issuer: own, page: own, token: own, registration: "apps.example.net")
      ),
      (
        "token_endpoint", "https://auth.example.com:8443/token",
        .init(issuer: own, page: own, token: "auth.example.com:8443", registration: own)
      ),
    ]

    @Test(arguments: cases)
    func anUnansweredQuestionSendsNothing(_ key: String, _ url: String, _ hosts: SignInHosts) throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.setServerMetadata([key: .string(url)])
      let auth = try b.auth()

      let answer = try bounded { try b.answer(auth) { _ in false } }

      #expect(answer == .question(SignInBench.asked(hosts)))
      #expect(b.server.requests.allSatisfy { [.initialize, .resourceMetadata, .serverMetadata].contains($0.endpoint) })
      #expect(b.browser.opened.isEmpty)
      #expect(auth.progress == SignInProgress(signedIn: false, waiting: false))
      #expect(!b.logs.lines.contains { $0.contains("failed") })
    }

    @Test(arguments: cases.prefix(3))
    func aYesSignsInAndTheSignInIsRenewedAfterARestart(_ key: String, _ url: String, _ hosts: SignInHosts) throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.setServerMetadata([key: .string(url)])
      let auth = try b.auth()
      let start = try bounded { try b.beginDirectly(auth) { $0 == SignInBench.asked(hosts) } }
      try b.approve(start)
      try b.outcome(auth, start)
      #expect(b.keychain.record()?.hostsPassed == true)

      b.clock.advance(seconds: 3600)
      let next = try b.loadedAuth()
      #expect(try b.token(next) == b.server.issued.last?.access)

      #expect(b.server.requests(.refresh).count == 1)
      #expect(b.keychain.record()?.hostsPassed == true)
    }

    @Test func aManifestsClientLeavesTheRegistrationOut() throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.setServerMetadata(["registration_endpoint": .string(Fake.otherRegister)])

      _ = try b.begin(try b.auth(clientId: "acme-app"))
    }

    @Test func aSignInOnOneHostAsksNothing() throws {
      let b = try SignInBench()
      defer { b.remove() }
      let auth = try b.auth()

      try b.signIn(auth)

      let record = try #require(b.keychain.record())
      #expect(record.hostsPassed == nil)
    }

    /// The callback names the issuer or fails, so there is nothing to ask.
    @Test(arguments: ["", "&iss=https://login.example.net", "&iss=\(Fake.issuer)"])
    func aPromisedIssuerAsksNothingAndOnlyItsCallbackSignsIn(_ iss: String) throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.setServerMetadata([
        "authorization_endpoint": .string(Fake.otherPage), "token_endpoint": .string(Fake.otherToken),
        Self.promise: true,
      ])
      let auth = try b.auth()
      let start = try b.begin(auth)

      try b.callBack(start, "code=\(b.server.consent(start.url))&state=\(start.state)\(iss)")

      let signsIn = iss.hasSuffix(Fake.issuer)
      #expect(try (b.failure(auth, start) == nil) == signsIn)
      #expect(b.server.requests(.code).count == (signsIn ? 1 : 0))
      #expect(try b.loadedAuth().isSet == signsIn)
    }

    @Test(arguments: ["?tenant=1", "?"]) func aPromiseOnAPageWithAQueryAsks(_ query: String) throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.setServerMetadata(["authorization_endpoint": .string(Fake.otherPage + query), Self.promise: true])

      let answer = try bounded { try b.answer(b.auth()) { _ in false } }

      #expect(answer == .question(SignInBench.asked(Self.cases[0].2)))
    }

    @Test(arguments: SignInEnder.allCases) func anEndDuringTheLookupComesBeforeTheQuestion(_ ender: SignInEnder) throws
    {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.setServerMetadata(["token_endpoint": .string(Fake.otherToken)])
      let auth = try b.auth()
      let gate = b.server.hold(.serverMetadata)
      defer { gate.open() }
      let wasAsked = OSAllocatedUnfairLock(initialState: false)
      let begin = Worker {
        try b.answer(auth) { _ in
          wasAsked.withLock { $0 = true }
          return true
        }
      }
      try gate.waitForEntry()

      switch ender {
      case .cancel: try bounded { auth.cancel("sbtest cancelled") }
      case .signOut: try bounded { try auth.signOut() }
      case .close: try bounded { auth.close() }
      case .newer: _ = try bounded { try b.answer(auth) { _ in false } }
      }
      gate.open()

      #expect(try failureText { try begin.get() } != nil)
      #expect(!wasAsked.withLock { $0 })
      #expect(b.server.requests(.registration).isEmpty && b.browser.opened.isEmpty)
    }

    /// The end comes while the user's yes is saved.
    @Test func aCancelDuringTheAnswerEndsTheSignIn() throws {
      for yes in [true, false] {
        let b = try SignInBench()
        defer { b.remove() }
        b.server.setServerMetadata(["token_endpoint": .string(Fake.otherToken)])
        let auth = try b.auth()

        let error = try failureText {
          try b.answer(auth) { _ in
            auth.cancel("sbtest cancelled")
            return yes
          }
        }

        #expect(error == "sbtest cancelled")
        #expect(b.server.requests(.registration).isEmpty && b.browser.opened.isEmpty)
      }
    }

    @Test func aYesThatCannotBeSavedSendsNothing() throws {
      let b = try SignInBench()
      defer { b.remove() }
      b.server.setServerMetadata(["token_endpoint": .string(Fake.otherToken)])
      let auth = try b.auth()

      let error = try failureText { try b.answer(auth) { _ in throw APIError("sbtest can't save") } }

      #expect(error == "sbtest can't save")
      #expect(b.server.requests(.registration).isEmpty && b.browser.opened.isEmpty)
    }

    @Test func anOlderSignInWithATokenEndpointElsewhereIsNotRenewed() throws {
      let b = try SignInBench()
      defer { b.remove() }
      var record = try b.seed()
      record.tokenEndpoint = Fake.otherToken
      try b.keychain.seed(record)

      let auth = try b.loadedAuth()

      #expect(auth.blocked == .needsSignIn)
      #expect(try b.hasNoToken(auth))
      #expect(b.server.requests.isEmpty)
    }
  }
}
