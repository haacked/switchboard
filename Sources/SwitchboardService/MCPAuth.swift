import Foundation
import SwitchboardCore
import os

/// One extension's sign-in to its MCP server: the browser sign-in, the tokens, their refresh, and their Keychain item.
/// No error or log line holds a token, the code, the verifier, or the client's secret.
///
/// A caller may hold the library's `changing` lock. `tokenLock` comes after it, and `state` comes last.
final class MCPAuth: ExtensionCredential, @unchecked Sendable {
  /// Gets the tokens of a sign-in. It passes them to `store`, or throws to end the sign-in without them.
  typealias Finish = (_ attempt: String, _ tokens: MCPOAuth.Record) throws -> Void

  private static let maxAnswerBytes = 256 * 1024
  /// The limit for the discovery and the registration together, and for each token request.
  private static let deadline: TimeInterval = 30
  /// The OAuth errors that say that the refresh token or the client no longer works.
  private static let refusals: Set<String> = [
    "invalid_grant", "invalid_client", "unauthorized_client", "unsupported_grant_type", "invalid_request",
    "invalid_scope", "invalid_target",
  ]

  /// One browser sign-in. `state` guards its variables.
  private final class Attempt {
    let id: String
    var listener: OAuthCallbackListener?
    var secrets: [String] = []
    /// The first result wins. An attempt without one is the current attempt, unless it is saving.
    var outcome: Result<Void, Error>?
    /// Whether `store` has begun to write its tokens. From then on, nothing but the attempt itself ends it.
    var isSaving = false
    let ended = DispatchSemaphore(value: 0)
    let saved = DispatchSemaphore(value: 0)

    init(id: String) { self.id = id }

    /// The listener's rules hold the attempt, so an attempt that ended must not hold the listener.
    func takeListener() -> OAuthCallbackListener? {
      defer { listener = nil }
      return listener
    }
  }

  private enum Access {
    case unread, signedOut, signedIn
    /// The Keychain can't be read.
    case failed(String)
  }

  private struct State {
    var access = Access.unread
    /// Why the last sign-in failed or ended.
    var problem: String?
    /// The last attempt, which stays after it ended.
    var attempt: Attempt?
    /// The attempt whose tokens are being written, which can be older than `attempt`. `store` holds `tokenLock`, so
    /// there is one at most.
    var saving: Attempt?
    var isClosed = false
    /// How many refreshes failed and kept the sign-in, and why the last one did.
    var failedRefreshes = 0
    var refreshError: APIError?
  }

  /// The server refused a refresh in a way that ends the sign-in.
  private struct Refused: Error, CustomStringConvertible { let description: String }

  private let id: String
  private let name: String
  let server: ExtensionManifest.Server
  private let security: String
  private let open: (String) throws -> Void
  private let seconds: Int
  private let allowLoopback: Bool
  private let transport: OperationHTTP.Transport
  private let nowMs: () -> Int64
  private let random: (Int) -> Data
  private let log: (String) -> Void

  private let state = OSAllocatedUnfairLock(uncheckedState: State())
  /// Held for every read, write, and deletion of the Keychain item and through a refresh, so two callers never spend
  /// one refresh token. It guards `record`, `saveProblem`, and `itemIsOlder`.
  private let tokenLock = NSLock()
  private var record: MCPOAuth.Record?
  /// Why the Keychain doesn't hold `record` yet, or nil when it does.
  private var saveProblem: String?
  /// Whether the Keychain can still hold the item of a sign-in before `record`'s.
  private var itemIsOlder = false

  init(
    id: String, name: String, server: ExtensionManifest.Server, security: String,
    open: @escaping (String) throws -> Void, seconds: Int, allowLoopback: Bool,
    transport: @escaping OperationHTTP.Transport = {
      try BoundedRequest.send($0, maxBytes: MCPAuth.maxAnswerBytes, policy: .isolated)
    },
    nowMs: @escaping () -> Int64 = { SwitchboardCore.nowMs() },
    random: @escaping (Int) -> Data = OAuth.secureRandom,
    log: @escaping (String) -> Void = { logLine($0) }
  ) {
    self.id = id
    self.name = name
    self.server = server
    self.security = security
    self.open = open
    self.seconds = seconds
    self.allowLoopback = allowLoopback
    self.transport = transport
    self.nowMs = nowMs
    self.random = random
    self.log = log
  }

  /// Logs the text without the query of any URL, because the sign-in server can put anything there.
  private func note(_ text: String) {
    log("\(id): " + text.replacing(#/(://[^\s?]*)\?\S*/#) { "\($0.1)?…" })
  }

  private var signInCommand: String { "sb ext signin \(id)" }

  // MARK: What the source and the app read

  var blocked: SourceDescriptor.State? {
    switch state.withLockUnchecked({ $0.access }) {
    case .signedOut: .needsSignIn
    case .failed(let why): .failed(why)
    case .unread, .signedIn: nil
    }
  }

  var isSet: Bool { progress.signedIn }

  var isUnknown: Bool { needsRead }

  var signIn: SignInProgress? { progress }

  var progress: SignInProgress {
    state.withLockUnchecked { state in
      var signedIn = false
      if case .signedIn = state.access { signedIn = true }
      let waiting = state.attempt.map { $0.outcome == nil } ?? false
      return SignInProgress(signedIn: signedIn, waiting: waiting, error: state.problem)
    }
  }

  // MARK: The sign-in

  /// Begins a sign-in and opens its page. It ends an earlier one that still waits. A thread then waits for the browser,
  /// exchanges the code, and passes the tokens to `finish`. `check` throws to refuse the sign-in. It runs once a
  /// `cancel` can end this sign-in, so no change that cancels one falls between the two.
  ///
  /// `isAllowed` says whether the user said yes to exactly these hosts at this server URL. It runs, without a lock held,
  /// when the sign-in uses different hosts and sbd could accept a callback that doesn't name the issuer. For false, this
  /// answers the same value as the question, and nothing was registered, opened, or sent to a token endpoint.
  func begin(
    check: () throws -> Void = {}, isAllowed: (ApprovedSignIn) throws -> Bool, finish: @escaping Finish
  ) throws -> SignInAnswer {
    let attempt = Attempt(id: OAuth.base64URL(random(9)))
    end("a newer sign-in replaced this one", next: attempt)
    do {
      try requireCurrent(attempt)
      try check()
      load()
      let http = OperationHTTP(transport: transport, deadline: Self.deadline)
      let found = try discover(http)
      let hosts = try found.server.signInHosts(registers: server.oauth?.clientId == nil)
      if !hosts.isOneHost, !found.server.provesItsPage {
        try requireCurrent(attempt)
        let asked = ApprovedSignIn(server: server.url.absoluteString, hosts: hosts)
        guard try isAllowed(asked) else {
          try endWithQuestion(attempt)
          return .question(asked)
        }
      }
      let pkce = OAuthPKCE.make(random: random)
      let listener = try listen(for: attempt, pkce, found.server)
      let redirectURI = "http://127.0.0.1:\(listener.port)\(OAuthCallback.path)"
      let client = try client(of: found.server, redirectURI: redirectURI, http)
      let secrets = [pkce.state, pkce.verifier, client.secret].compactMap { $0 }
      state.withLockUnchecked { _ in attempt.secrets = secrets }
      let url = MCPOAuth.authorizeURL(
        found.server, clientId: client.id, redirectURI: redirectURI, pkce: pkce, resource: found.resource.resource,
        scope: found.scope
      ).absoluteString
      let record = MCPOAuth.Record(
        server: server.url.absoluteString, manifestClientId: server.oauth?.clientId,
        resource: found.resource.resource, issuer: found.server.issuer, clientId: client.id,
        clientSecret: client.secret, clientAuth: client.auth,
        tokenEndpoint: found.server.tokenEndpoint.absoluteString, hostsPassed: hosts.isOneHost ? nil : true)
      exchangeLater(
        attempt, listener, for: record, verifier: pkce.verifier, redirectURI: redirectURI, secrets: secrets,
        finish: finish)
      try requireCurrent(attempt)
      note("the sign-in started")
      var openError: String?
      do {
        try open(url)
      } catch {
        openError = "\(error)".replacingOccurrences(of: url, with: "the sign-in page")
        note("the browser didn't open")
      }
      return .started(
        SignInStart(
          attempt: attempt.id, url: url, timeoutSeconds: seconds, opened: openError == nil, openError: openError))
    } catch {
      finishAttempt(attempt, .failure(error))
      // What ended the attempt says more than the step that failed after it.
      try requireCurrent(attempt)
      throw error
    }
  }

  /// Waits on a thread of its own for the callback, exchanges the code, and passes the record with its tokens to
  /// `finish`.
  private func exchangeLater(
    _ attempt: Attempt, _ listener: OAuthCallbackListener, for record: MCPOAuth.Record, verifier: String,
    redirectURI: String, secrets: [String], finish: @escaping Finish
  ) {
    let thread = Thread { [self] in
      finishAttempt(
        attempt,
        Result {
          let code = try listener.result()
          try requireCurrent(attempt)
          let grant = MCPOAuth.Grant.code(code, verifier: verifier, redirectURI: redirectURI)
          var record = record
          record.take(try requestTokens(grant, for: record, secrets: [code] + secrets))
          try finish(attempt.id, record)
        })
    }
    thread.name = "mcp-signin"
    thread.start()
  }

  /// Waits until the attempt has ended, and throws why it failed. It works until the next attempt begins.
  func outcome(_ attempt: String) throws {
    guard let current = state.withLockUnchecked({ $0.attempt }), current.id == attempt else {
      throw APIError("no sign-in \(attempt) to \(name) is waiting. Run \(signInCommand) again")
    }
    current.ended.wait()
    current.ended.signal()
    try state.withLockUnchecked { _ in current.outcome }?.get()
  }

  /// Ends the sign-in that waits, if any, with the reason, so its tokens are never stored. One whose tokens are being
  /// written already succeeds. This then waits for the write, also when a newer sign-in replaced that one.
  func cancel(_ reason: String) { end(reason) }

  /// Ends the attempt that waits, and makes `next` the current one unless this MCPAuth is closed. An attempt whose
  /// tokens are being written ends by itself. No write of an earlier attempt runs once this returns.
  private func end(_ reason: String, next: Attempt? = nil, closing: Bool = false) {
    let error = APIError(reason)
    let (ended, listener, saving) = state.withLockUnchecked { state -> (Attempt?, OAuthCallbackListener?, Attempt?) in
      if closing { state.isClosed = true }
      let old = state.attempt
      if let next {
        if state.isClosed {
          next.outcome = .failure(closedError)
        } else {
          state.attempt = next
          state.problem = nil
        }
      }
      guard let old, old.outcome == nil, !old.isSaving else { return (nil, nil, state.saving) }
      old.outcome = .failure(error)
      return (old, old.takeListener(), state.saving)
    }
    ended?.ended.signal()
    listener?.cancel(error)
    saving?.saved.wait()
    saving?.saved.signal()
  }

  /// Ends the attempt with its own outcome, unless something else ended it.
  private func finishAttempt(_ attempt: Attempt, _ outcome: Result<Void, Error>) {
    let (isFirst, listener) = state.withLockUnchecked { state -> (Bool, OAuthCallbackListener?) in
      guard attempt.outcome == nil else { return (false, nil) }
      attempt.outcome = outcome
      if state.attempt === attempt, case .failure(let error) = outcome { state.problem = "\(error)" }
      return (true, attempt.takeListener())
    }
    guard isFirst else { return }
    switch outcome {
    case .success: note("the sign-in finished")
    case .failure(let error):
      note("the sign-in failed: \(error)")
      listener?.cancel(error)
    }
    attempt.ended.signal()
  }

  /// Ends the attempt without a problem to show, or throws what already ended it.
  private func endWithQuestion(_ attempt: Attempt) throws {
    try state.withLockUnchecked { _ in
      try attempt.outcome?.get()
      attempt.outcome = .failure(APIError("the sign-in needs your yes to its hosts"))
    }
    attempt.ended.signal()
    note("the sign-in asks about its hosts")
  }

  private func requireCurrent(_ attempt: Attempt) throws {
    try state.withLockUnchecked { _ in try attempt.outcome?.get() }
  }

  private var closedError: APIError { APIError("\(name) changed, so sbd stopped using this sign-in") }

  /// Binds the callback. It holds `state`, so an attempt that a newer one replaced can't take the newer one's port.
  private func listen(
    for attempt: Attempt, _ pkce: OAuthPKCE, _ metadata: MCPOAuth.ServerMetadata
  ) throws -> OAuthCallbackListener {
    let command = signInCommand
    let rules = OAuthCallbackListener.Rules(
      endsOnWrongState: false,
      issuer: .init(issuer: metadata.issuer, required: metadata.promisesIssuer),
      server: "the sign-in server",
      secrets: { [state] in state.withLockUnchecked { _ in attempt.secrets } },
      donePage: "Switchboard has your sign-in. You can close this tab.",
      failedPage: "The sign-in failed. Switchboard shows the reason.",
      timedOut: "the sign-in didn't finish within the time limit. Run \(command) again",
      portInUse: {
        "127.0.0.1:\($0) is in use, so sbd can't receive the sign-in. Close what holds it (lsof -i :\($0)) and run \(command) again"
      })
    return try state.withLockUnchecked { _ in
      try attempt.outcome?.get()
      attempt.secrets = [pkce.state, pkce.verifier]
      let listener = try OAuthCallbackListener(
        port: server.oauth?.callbackPort ?? 0, expectedState: pkce.state, rules: rules,
        deadline: Date().addingTimeInterval(TimeInterval(seconds)))
      attempt.listener = listener
      return listener
    }
  }

  // MARK: Discovery

  private func discover(_ http: OperationHTTP) throws -> (
    resource: MCPOAuth.ResourceMetadata, server: MCPOAuth.ServerMetadata, scope: String?
  ) {
    let message = MCPClient.request(id: 1, method: "initialize", params: MCPClient.initializeParams)
    let request = post(
      Data(message.text.utf8), "application/json", to: server.url, accept: "application/json, text/event-stream")
    let (status, headers, _) = try send(request, over: http, to: name)
    guard status == 401 || (200..<300).contains(status) else {
      throw APIError("\(name) answered HTTP \(status), so sbd can't tell how to sign in")
    }
    let challenge = status == 401 ? headers["www-authenticate"].flatMap(MCPOAuth.challenge) : nil
    let resource = try resourceMetadata(challenge, http)
    for url in MCPOAuth.serverMetadataURLs(issuer: resource.issuerURL) {
      guard let json = try metadata(at: url, of: "the sign-in server", http) else { continue }
      let server = try MCPOAuth.serverMetadata(json, issuer: resource.issuer, allowLoopback: allowLoopback)
      return (resource, server, MCPOAuth.scope(challenge: challenge?.scope, resource: resource, server: server))
    }
    throw APIError("\(name)'s sign-in server has no metadata where sbd looks for it")
  }

  private func resourceMetadata(
    _ challenge: MCPOAuth.Challenge?, _ http: OperationHTTP
  ) throws -> MCPOAuth.ResourceMetadata {
    func read(_ json: JSON, _ source: MCPOAuth.ResourceMetadata.Source) throws -> MCPOAuth.ResourceMetadata {
      try MCPOAuth.resourceMetadata(json, server: server.url, from: source, allowLoopback: allowLoopback)
    }
    if let url = try challenge?.resourceMetadataURL(allowLoopback: allowLoopback) {
      guard let json = try metadata(at: url, of: name, http) else {
        throw APIError("\(name) has no sign-in metadata at the URL that it names")
      }
      return try read(json, .challenge)
    }
    for (source, url) in MCPOAuth.resourceMetadataURLs(server: server.url) {
      if let json = try metadata(at: url, of: name, http) { return try read(json, source) }
    }
    throw APIError("\(name) has no sign-in metadata, so sbd can't sign in to it")
  }

  /// The JSON at the URL, or nil for a 4xx and for a body that isn't JSON.
  private func metadata(at url: URL, of server: String, _ http: OperationHTTP) throws -> JSON? {
    var request = URLRequest(url: url)
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let (status, _, body) = try send(request, over: http, to: server)
    if (400..<500).contains(status) { return nil }
    guard (200..<300).contains(status) else { throw APIError("\(server) answered HTTP \(status) for its metadata") }
    return JSON.parse(body)
  }

  /// The manifest's client, or one that the sign-in server registers now.
  private func client(
    of metadata: MCPOAuth.ServerMetadata, redirectURI: String, _ http: OperationHTTP
  ) throws -> MCPOAuth.Client {
    if let id = server.oauth?.clientId { return MCPOAuth.Client(id: id, secret: nil, auth: .none) }
    guard let endpoint = metadata.registrationEndpoint else {
      throw APIError(
        "\(name)'s sign-in server doesn't register apps by itself, so its manifest needs server.oauth.clientId")
    }
    let registration = try MCPOAuth.registration(redirectURI: redirectURI, server: metadata)
    let request = post(Data(registration.text.utf8), "application/json", to: endpoint)
    let (status, _, body) = try send(request, over: http, to: "the sign-in server")
    guard (200..<300).contains(status) else { throw APIError(MCPOAuth.failure(status: status, body: body)) }
    guard let json = JSON.parse(body) else { throw APIError("the registration's answer isn't JSON") }
    if let redirects = json["redirect_uris"], redirects.array?.contains(.string(redirectURI)) != true {
      throw APIError("the sign-in server registered another redirect URI than the one that sbd asked for")
    }
    return try MCPOAuth.client(registered: json)
  }

  // MARK: Requests

  private func post(_ body: Data, _ type: String, to url: URL, accept: String = "application/json") -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue(accept, forHTTPHeaderField: "Accept")
    request.setValue(type, forHTTPHeaderField: "Content-Type")
    request.httpBody = body
    return request
  }

  /// Every request of the sign-in and of a refresh goes through here. The error holds none of the secrets.
  private func send(
    _ request: URLRequest, over http: OperationHTTP, to server: String, secrets: [String] = []
  ) throws -> (Int, [String: String], Data) {
    var request = request
    request.httpShouldHandleCookies = false
    request.cachePolicy = .reloadIgnoringLocalCacheData
    let problem: MCPError
    do {
      return try http.send(request)
    } catch OperationHTTP.Failure.failed(URLError.timedOut) {
      problem = .timedOut(http.deadline)
    } catch let failure as OperationHTTP.Failure {
      problem = failure.mcpError
    }
    // The error of a redirect names the origin that the server chose, whose host can hold any character.
    throw APIError(OAuth.clean(problem.message(server: server), secrets))
  }

  /// Posts the grant to the record's token endpoint. It throws `Refused` for an answer that ends a sign-in.
  private func requestTokens(
    _ grant: MCPOAuth.Grant, for record: MCPOAuth.Record, secrets: [String]
  ) throws -> MCPOAuth.Tokens {
    let form = MCPOAuth.tokenRequest(grant, resource: record.resource, client: record.client)
    let endpoint = try MCPOAuth.url(record.tokenEndpoint, allowLoopback: allowLoopback, at: "token_endpoint")
    var request = post(form.body, "application/x-www-form-urlencoded", to: endpoint)
    if let header = form.authorization { request.setValue(header, forHTTPHeaderField: "Authorization") }
    // A server can repeat the client's Basic credentials without their padding.
    let basic = form.authorization.map { String($0.dropFirst("Basic ".count).prefix { $0 != "=" }) }
    let secrets = secrets + [record.clientSecret, basic].compactMap { $0 }
    let sentAtMs = nowMs()
    let http = OperationHTTP(transport: transport, deadline: Self.deadline)
    let (status, _, body) = try send(request, over: http, to: "the sign-in server", secrets: secrets)
    let json = JSON.parse(body)
    guard (200..<300).contains(status) else {
      let text = MCPOAuth.failure(status: status, body: body, secrets: secrets)
      if [400, 401, 403].contains(status), let error = json?["error"]?.string, Self.refusals.contains(error) {
        throw Refused(description: text)
      }
      throw APIError(text)
    }
    guard let json else { throw APIError("the sign-in server's answer isn't JSON") }
    return try MCPOAuth.tokens(json, nowMs: sentAtMs)
  }

  // MARK: The tokens

  func load() {
    guard needsRead else { return }
    tokenLock.withLock { if !isClosed { read() } }
  }

  func header() throws -> (name: String, value: String, secret: String) {
    let seen = state.withLockUnchecked { $0.failedRefreshes }
    let token = try tokenLock.withLock {
      let record = try current()
      if saveProblem != nil { save() }
      // Without a refresh token, the access token serves until it expires.
      let endsAtMs = record.refreshToken == nil ? record.expiresAtMs : record.renewAtMs
      if let token = record.accessToken, endsAtMs.map({ nowMs() < $0 }) ?? true { return token }
      return try refresh(record, since: seen)
    }
    return ("Authorization", "Bearer \(token)", token)
  }

  func rejected(_ secret: String, afterRetry: Bool) throws -> Bool {
    let seen = state.withLockUnchecked { $0.failedRefreshes }
    return try tokenLock.withLock {
      let record = try current()
      guard record.accessToken == secret else { return !afterRetry }
      if afterRetry {
        forget("\(name) refused the new token")
        return false
      }
      _ = try refresh(record, since: seen)
      return true
    }
  }

  /// Saves the tokens of the attempt. It throws and writes nothing when the attempt has ended.
  func store(_ record: MCPOAuth.Record, _ attempt: String) throws {
    try tokenLock.withLock {
      let current = try state.withLockUnchecked { state -> Attempt in
        guard let current = state.attempt, current.id == attempt else {
          throw APIError("a newer sign-in replaced this one")
        }
        try current.outcome?.get()
        guard current.outcome == nil, !current.isSaving else { throw APIError("this sign-in is already saved") }
        current.isSaving = true
        state.saving = current
        return current
      }
      defer {
        state.withLockUnchecked { $0.saving = nil }
        current.saved.signal()
      }
      _ = try stored(record)
      self.record = record
      itemIsOlder = true
      save()
      state.withLockUnchecked { state in
        state.access = .signedIn
        state.problem = nil
      }
    }
  }

  /// Ends a sign-in that waits, and deletes the tokens. A refresh that runs ends first. When the deletion fails, the
  /// sign-in stays.
  func signOut() throws {
    end("the sign-out ended this sign-in")
    try tokenLock.withLock {
      if isClosed { throw closedError }
      try ExtensionKey.delete(id: id, security: security)
      clear(nil)
      note("signed out")
    }
  }

  /// Ends a sign-in that waits, and stops every later request and write. The Keychain item stays. A refresh that runs
  /// saves its tokens first, because a replacement reads them.
  func close() {
    end(closedError.description, closing: true)
    tokenLock.withLock { clear(nil) }
  }

  private var isClosed: Bool { state.withLockUnchecked { $0.isClosed } }

  /// Whether no read of the Keychain has worked. After an end of the sign-in, an item that sbd couldn't delete must not
  /// come back, so a signed-out MCPAuth doesn't read again.
  private var needsRead: Bool {
    switch state.withLockUnchecked({ $0.access }) {
    case .unread, .failed: true
    case .signedOut, .signedIn: false
    }
  }

  // MARK: Under tokenLock

  /// The sign-in, or the reason that sbd has none.
  private func current() throws -> MCPOAuth.Record {
    if isClosed { throw closedError }
    read()
    if let record { return record }
    let (access, problem) = state.withLockUnchecked { ($0.access, $0.problem) }
    if case .failed(let why) = access { throw APIError(why) }
    throw needsSignIn(problem)
  }

  private func needsSignIn(_ reason: String?) -> APIError {
    APIError("\(name) needs you to sign in\(reason.map { " (\($0))" } ?? ""). Run \(signInCommand)")
  }

  private func read() {
    guard needsRead else { return }
    var access = Access.signedOut
    do {
      if let found = try Self.saved(id, for: server, security: security, allowLoopback: allowLoopback) {
        record = found
        access = .signedIn
      }
    } catch {
      access = .failed("\(error)")
    }
    state.withLockUnchecked { $0.access = access }
  }

  /// Spends the refresh token and answers the new access token. `seen` is the count of failed refreshes when the caller
  /// asked. A caller that waited while a refresh failed gets that failure, and sends nothing.
  private func refresh(_ record: MCPOAuth.Record, since seen: Int) throws -> String {
    let (failures, error) = state.withLockUnchecked { ($0.failedRefreshes, $0.refreshError) }
    if failures != seen, let error { throw error }
    guard let refreshToken = record.refreshToken else {
      let reason = "the sign-in expired, and the server gave no way to renew it"
      forget(reason)
      throw needsSignIn(reason)
    }
    let tokens: MCPOAuth.Tokens
    do {
      tokens = try requestTokens(
        .refresh(refreshToken), for: record, secrets: [refreshToken, record.accessToken].compactMap { $0 })
    } catch let refused as Refused {
      forget(refused.description)
      throw needsSignIn(refused.description)
    } catch {
      note("the refresh failed: \(error)")
      let failure = APIError(
        "sbd couldn't renew the sign-in to \(name): \(error). If it keeps failing, run \(signInCommand)")
      state.withLockUnchecked { state in
        state.failedRefreshes += 1
        state.refreshError = failure
      }
      throw failure
    }
    var renewed = record
    renewed.take(tokens)
    self.record = renewed
    save()
    return tokens.accessToken
  }

  /// The Keychain's sign-in of the extension to this exact server and client, or nil when it has none.
  static func saved(
    _ id: String, for server: ExtensionManifest.Server, security: String, allowLoopback: Bool
  ) throws -> MCPOAuth.Record? {
    try ExtensionKey.stored(id: id, account: account(server), security: security, what: "sign-in")
      .flatMap(MCPOAuth.Record.decode)
      .flatMap { $0.usable(for: server, allowLoopback: allowLoopback) ? $0 : nil }
  }

  private static func account(_ server: ExtensionManifest.Server) -> String { "oauth:\(server.origin)" }

  private var account: String { Self.account(server) }

  /// The text of the record for the Keychain, without an access token that makes it too long for `security -i`. nil
  /// when nothing would be left to sign in with.
  private func stored(_ record: MCPOAuth.Record) throws -> String? {
    func fits(_ text: String) -> Bool {
      (try? Keychain.addCommandLine(service: ExtensionKey.service(id), account: account, value: text)) != nil
    }
    let whole = try record.encoded()
    if fits(whole) { return whole }
    var short = record
    short.accessToken = nil
    let text = try short.encoded()
    guard fits(text) else { throw APIError("the sign-in to \(name) is too long for a Keychain item") }
    return record.refreshToken == nil ? nil : text
  }

  /// Makes the Keychain hold `record`. After a failure, the next use tries again. Until then the item of an earlier
  /// sign-in goes, because it would come back when sbd restarts, and can be another person's. An older item of the
  /// same sign-in stays.
  private func save() {
    guard let record else { return }
    do {
      if let text = try stored(record) {
        try Keychain.setGenericPassword(
          service: ExtensionKey.service(id), account: account, value: text, security: security)
      } else {
        try ExtensionKey.delete(id: id, security: security)
      }
      saveProblem = nil
      itemIsOlder = false
    } catch {
      let problem = "\(error)"
      if problem != saveProblem { note("can't save the sign-in to the Keychain: \(problem)") }
      saveProblem = problem
      if itemIsOlder, (try? ExtensionKey.delete(id: id, security: security)) != nil { itemIsOlder = false }
    }
  }

  /// Ends the sign-in for the reason and deletes its item.
  private func forget(_ reason: String) {
    note("the sign-in ended: \(reason)")
    clear(reason)
    do {
      try ExtensionKey.delete(id: id, security: security)
    } catch {
      note("can't delete the sign-in from the Keychain: \(error)")
    }
  }

  private func clear(_ reason: String?) {
    record = nil
    saveProblem = nil
    itemIsOlder = false
    state.withLockUnchecked { state in
      state.access = .signedOut
      state.problem = reason
    }
  }
}
