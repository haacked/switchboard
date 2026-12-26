import CryptoKit
import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// A fault of a test's own helpers, such as a wait that ran out.
struct BenchFailure: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

// MARK: - Threads

/// Runs the body on a thread of its own. Every wait for it has a limit, so code that never returns fails the test.
final class Worker<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var outcome: Result<Value, Error>?
  private var port: thread_act_t?
  private let done = DispatchSemaphore(value: 0)

  init(_ body: @escaping () throws -> Value) {
    nonisolated(unsafe) let body = body
    let thread = Thread { [self] in
      lock.withLock { port = pthread_mach_thread_np(pthread_self()) }
      let result = Result { try body() }
      lock.withLock { outcome = result }
      done.signal()
    }
    thread.start()
  }

  /// The body's result. It throws a `BenchFailure` when the body takes longer.
  func result(within seconds: Double = 15) throws -> Result<Value, Error> {
    guard done.wait(timeout: .now() + seconds) == .success else {
      throw BenchFailure("the call didn't return within \(seconds) s")
    }
    done.signal()
    return lock.withLock { outcome! }
  }

  func get(within seconds: Double = 15) throws -> Value { try result(within: seconds).get() }

  var isDone: Bool { lock.withLock { outcome != nil } }

  /// Whether the kernel shows the body's thread as waiting, such as for a lock.
  private var isBlocked: Bool {
    guard let port = lock.withLock({ port }) else { return false }
    var info = thread_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        thread_info(port, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
      }
    }
    return status == KERN_SUCCESS && info.run_state == TH_STATE_WAITING
  }

  /// Returns once the body has returned or its thread waits. Two looks in a row must agree, because a thread can wait
  /// for an instant on its way.
  func settle(within seconds: Double = 10) throws {
    let deadline = Date().addingTimeInterval(seconds)
    var agreed = 0
    while agreed < 2 {
      guard Date() < deadline else { throw BenchFailure("the thread neither returned nor waited") }
      agreed = isDone || isBlocked ? agreed + 1 : 0
      usleep(2_000)
    }
  }
}

/// Runs the body with a limit on its time.
func bounded<Value>(_ body: @escaping () throws -> Value) throws -> Value { try Worker(body).get() }

/// The message of the error that the body throws, or nil when it returns. A `BenchFailure` passes through.
func failureText<Value>(_ body: @escaping () throws -> Value) throws -> String? {
  switch try Worker(body).result() {
  case .success: return nil
  case .failure(let error as BenchFailure): throw error
  case .failure(let error): return "\(error)"
  }
}

/// Holds the first caller of `pass` until the test opens it. Later callers go through.
final class Gate: @unchecked Sendable {
  private let lock = NSLock()
  private var taken = false
  private let entered = DispatchSemaphore(value: 0)
  private let opened = DispatchSemaphore(value: 0)

  func pass() throws {
    let holds = lock.withLock {
      defer { taken = true }
      return !taken
    }
    guard holds else { return }
    entered.signal()
    guard opened.wait(timeout: .now() + 20) == .success else { throw BenchFailure("the test never opened the gate") }
  }

  func waitForEntry(sourceLocation: SourceLocation = #_sourceLocation) throws {
    try #require(
      entered.wait(timeout: .now() + 10) == .success, "nothing reached the gate", sourceLocation: sourceLocation)
  }

  func open() { opened.signal() }
}

// MARK: - The sign-in server

/// An MCP server and its authorization server, as MCPAuth's transport sees them. A code works once and only with its
/// verifier, redirect URI, client, and resource. A refresh token that was rotated away gives `invalid_grant`, so two
/// refreshes with one token end the sign-in.
final class FakeSignInServer: @unchecked Sendable {
  static let mcp = "https://tickets.example.com/mcp"
  static let resourceMetadata = "https://tickets.example.com/.well-known/oauth-protected-resource/mcp"
  static let rootMetadata = "https://tickets.example.com/.well-known/oauth-protected-resource"
  static let issuer = "https://auth.example.com/tenant1"
  static let serverMetadata = "https://auth.example.com/.well-known/oauth-authorization-server/tenant1"
  static let openIDMetadata = "https://auth.example.com/.well-known/openid-configuration/tenant1"
  static let openIDMetadataUnderPath = "https://auth.example.com/tenant1/.well-known/openid-configuration"
  static let authorize = issuer + "/authorize"
  static let token = issuer + "/token"
  static let register = issuer + "/register"
  static let otherPage = "https://login.example.net/authorize"
  static let otherToken = "https://tokens.example.net/token"
  static let otherRegister = "https://apps.example.net/register"

  typealias Answer = (Int, [String: String], Data)

  enum Endpoint: String, Sendable {
    case initialize, resourceMetadata, serverMetadata, registration, code, refresh, other
  }

  struct Sent: Sendable {
    let endpoint: Endpoint
    let request: URLRequest
    /// Every value of each form field.
    let form: [String: [String]]
    var url: String { request.url?.absoluteString ?? "" }
    var json: JSON? { request.httpBody.flatMap { JSON.parse($0) } }
    func field(_ name: String) -> String? { form[name]?.first }
    func header(_ name: String) -> String? { request.value(forHTTPHeaderField: name) }
  }

  struct Tokens: Equatable, Sendable {
    let access: String
    let refresh: String?
  }

  private struct Code {
    let challenge: String?
    let redirect: String?
    let client: String?
    let resource: String?
  }

  private struct State {
    var log: [Sent] = []
    var gates: [Endpoint: Gate] = [:]
    var overrides: [Endpoint: (Sent) throws -> Answer] = [:]
    var resource: [String: JSON] = [
      "resource": .string(mcp), "authorization_servers": [.string(issuer)], "scopes_supported": ["ignored"],
    ]
    var server: [String: JSON] = [
      "issuer": .string(issuer), "authorization_endpoint": .string(authorize), "token_endpoint": .string(token),
      "registration_endpoint": .string(register), "code_challenge_methods_supported": ["S256"],
      "scopes_supported": ["read", "write", "offline_access"],
    ]
    var registration: [String: JSON] = [:]
    var tokenFields: [String: JSON?] = [:]
    var codes: [String: Code] = [:]
    var used: Set<String> = []
    var live: Set<String> = []
    var issued: [Tokens] = []
    var byCode: [String: Tokens] = [:]
    var clients = 0
  }

  private let lock = NSLock()
  private var state = State()
  private func locked<T>(_ body: (inout State) throws -> T) rethrows -> T { try lock.withLock { try body(&state) } }

  // MARK: What a test sets

  /// Sets fields of the authorization server's metadata. nil leaves the field out.
  func setServerMetadata(_ fields: [String: JSON?]) {
    locked { s in for (key, value) in fields { s.server[key] = value } }
  }
  func setResourceMetadata(_ fields: [String: JSON?]) {
    locked { s in for (key, value) in fields { s.resource[key] = value } }
  }
  /// Sets fields that every later registration answers.
  func setRegistration(_ fields: [String: JSON]) { locked { $0.registration = fields } }
  /// Sets fields that every later token answer has over the usual ones. nil leaves the field out.
  func setTokenFields(_ fields: [String: JSON?]) { locked { $0.tokenFields = fields } }
  /// Answers every later request of the endpoint, or goes back to the usual answer for nil.
  func answer(_ endpoint: Endpoint, _ body: ((Sent) throws -> Answer)?) { locked { $0.overrides[endpoint] = body } }
  /// Holds the endpoint's next request before it gets its answer.
  func hold(_ endpoint: Endpoint) -> Gate {
    let gate = Gate()
    locked { $0.gates[endpoint] = gate }
    return gate
  }
  /// Takes the refresh token, as one of an earlier sign-in.
  func accept(refresh: String) { locked { _ = $0.live.insert(refresh) } }

  // MARK: What a test reads

  var requests: [Sent] { locked { $0.log } }
  func requests(_ endpoint: Endpoint) -> [Sent] { requests.filter { $0.endpoint == endpoint } }
  /// Every token pair, oldest first.
  var issued: [Tokens] { locked { $0.issued } }
  func tokens(of code: String) -> Tokens? { locked { $0.byCode[code] } }

  // MARK: The browser's part

  /// Plays the consent page: it answers a new code for the authorize URL.
  func consent(_ url: String) -> String {
    let query = queryFields(url)
    let code = Self.secret("Code")
    locked {
      $0.codes[code] = Code(
        challenge: query["code_challenge"]?.first, redirect: query["redirect_uri"]?.first,
        client: query["client_id"]?.first, resource: query["resource"]?.first)
    }
    return code
  }

  // MARK: The transport

  func send(_ request: URLRequest) throws -> Answer {
    let form =
      request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("application/x-www-form-urlencoded") == true
      ? formFields(request.httpBody ?? Data()) : [:]
    let sent = Sent(endpoint: Self.endpoint(request, form), request: request, form: form)
    let (gate, override) = locked { s in
      s.log.append(sent)
      return (s.gates[sent.endpoint], s.overrides[sent.endpoint])
    }
    try gate?.pass()
    if let override { return try override(sent) }
    switch sent.endpoint {
    case .initialize:
      let challenge = "Bearer resource_metadata=\"\(Self.resourceMetadata)\", scope=\"read write\""
      return (401, ["www-authenticate": challenge], Data())
    case .resourceMetadata: return Self.json(200, .object(locked { $0.resource }))
    case .serverMetadata: return Self.json(200, .object(locked { $0.server }))
    case .registration: return registerClient(sent)
    case .code: return exchangeCode(sent)
    case .refresh: return refreshTokens(sent)
    case .other: return Self.json(404, ["error": "not found"])
    }
  }

  private static func endpoint(_ request: URLRequest, _ form: [String: [String]]) -> Endpoint {
    let url = request.url?.absoluteString ?? ""
    switch url {
    case mcp: return .initialize
    case resourceMetadata, rootMetadata: return .resourceMetadata
    case serverMetadata, openIDMetadata, openIDMetadataUnderPath: return .serverMetadata
    case register, otherRegister: return .registration
    case token, otherToken: return form["grant_type"] == ["refresh_token"] ? .refresh : .code
    default: return .other
    }
  }

  private func registerClient(_ sent: Sent) -> Answer {
    locked { s in
      s.clients += 1
      var answer = sent.json?.object ?? [:]
      answer["client_id"] = .string(String(format: "client-%04d", s.clients))
      answer.merge(s.registration) { $1 }
      return Self.json(201, .object(answer))
    }
  }

  private func exchangeCode(_ sent: Sent) -> Answer {
    locked { s in
      let verifier = sent.field("code_verifier") ?? ""
      guard let text = sent.field("code"), let code = s.codes[text], s.used.insert(text).inserted,
        code.challenge == s256(verifier), code.redirect == sent.field("redirect_uri"),
        code.resource == sent.field("resource"), code.client == (sent.field("client_id") ?? code.client)
      else { return Self.json(400, ["error": "invalid_grant", "error_description": "bad code"]) }
      let (tokens, answer) = issue(&s)
      s.byCode[text] = tokens
      return answer
    }
  }

  private func refreshTokens(_ sent: Sent) -> Answer {
    locked { s in
      guard let old = sent.field("refresh_token"), s.live.contains(old) else {
        return Self.json(400, ["error": "invalid_grant", "error_description": "unknown refresh token"])
      }
      let (tokens, answer) = issue(&s)
      if tokens.refresh != nil { s.live.remove(old) }
      return answer
    }
  }

  private func issue(_ s: inout State) -> (Tokens, Answer) {
    var fields: [String: JSON] = [
      "access_token": .string(Self.secret("Access")), "refresh_token": .string(Self.secret("Refresh")),
      "token_type": "Bearer", "expires_in": 3600,
    ]
    for (key, value) in s.tokenFields { fields[key] = value }
    let tokens = Tokens(access: fields["access_token"]?.string ?? "", refresh: fields["refresh_token"]?.string)
    if let refresh = tokens.refresh { s.live.insert(refresh) }
    s.issued.append(tokens)
    return (tokens, Self.json(200, .object(fields)))
  }

  /// A text of one length for each kind that no other text holds a part of.
  static func secret(_ kind: String) -> String {
    UUID().uuidString.replacingOccurrences(of: "-", with: "") + kind
  }

  static func json(_ status: Int, _ body: JSON) -> Answer {
    (status, ["content-type": "application/json"], Data(body.text.utf8))
  }
  static func html(_ status: Int) -> Answer {
    (status, ["content-type": "text/html"], Data("<html>sbtest</html>".utf8))
  }
}

/// The S256 challenge of the verifier, computed apart from the code under test.
func s256(_ verifier: String) -> String {
  base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
}

/// Every value of each field of a form, where a raw + is a space.
func formFields(_ body: Data) -> [String: [String]] {
  var parts = URLComponents()
  parts.percentEncodedQuery = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "+", with: "%20")
  return Dictionary(grouping: parts.queryItems ?? [], by: \.name).mapValues { $0.map { $0.value ?? "" } }
}

func queryFields(_ url: String) -> [String: [String]] {
  formFields(Data((URLComponents(string: url)?.percentEncodedQuery ?? "").utf8))
}

// MARK: - The Keychain

/// A `security` that keeps each item by its service and its account, and logs its runs. The shared security-stub
/// can't delete an item or hold a write.
struct SignInKeychain {
  enum Command: String {
    case add, find, delete
    /// A deletion that deletes the item and then exits with 1.
    case afterDelete = "after-delete"
  }

  let dir: String
  var path: String { "\(dir)/security" }

  init() throws {
    dir = FileManager.default.temporaryDirectory.appendingPathComponent("kc-signin-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: "\(dir)/items", withIntermediateDirectories: true)
    let script = """
      #!/bin/sh
      dir=$(dirname "$0")
      printf '%s\\n' "$*" >> "$dir/calls.log"
      if [ "$1" = -i ]; then
        IFS= read -r input
        printf '%s\\n' "$input" >> "$dir/lines.log"
        set -f
        set -- $input
      fi
      command=$1
      shift
      service= account= password=
      while [ $# -gt 0 ]; do
        case "$1" in
        -s) service=$2; shift 2 ;;
        -a) account=$2; shift 2 ;;
        -w) password=${2:-}; shift; [ $# -eq 0 ] || shift ;;
        *) shift ;;
        esac
      done
      set +f
      if [ -f "$dir/fail-${command%%-*}" ]; then
        echo "security: sbtest refused" >&2
        exit 1
      fi
      if [ "$command" = add-generic-password ]; then
        if [ -f "$dir/hold-add" ]; then
          touch "$dir/holding"
          while [ -f "$dir/hold-add" ]; do sleep 0.02; done
        fi
        printf '%s' "$password" > "$dir/new.$$"
        mv "$dir/new.$$" "$dir/items/$service,$account"
        printf '%s\\n' "$password" >> "$dir/writes.log"
        exit 0
      fi
      if [ -n "$account" ]; then
        file="$dir/items/$service,$account"
      else
        file=
        for item in "$dir/items/$service",*; do file=$item; break; done
      fi
      [ -f "$file" ] || exit 44
      case "$command" in
      find-generic-password) cat "$file"; echo ;;
      delete-generic-password) rm "$file"; [ ! -f "$dir/fail-after-delete" ] || exit 1 ;;
      *) exit 2 ;;
      esac
      """
    try script.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
  }

  func remove() { try? FileManager.default.removeItem(atPath: dir) }

  /// Makes every later run of the command exit with 1 and, but for `afterDelete`, change nothing, or ends that.
  func fail(_ command: Command, _ fails: Bool = true) throws {
    let marker = "\(dir)/fail-\(command.rawValue)"
    if fails {
      try Data().write(to: URL(fileURLWithPath: marker))
    } else {
      try FileManager.default.removeItem(atPath: marker)
    }
  }

  /// Makes every later write wait until `releaseWrites`, or for the 10 seconds that sbd gives `security`.
  func holdWrites() throws { try Data().write(to: URL(fileURLWithPath: "\(dir)/hold-add")) }
  func releaseWrites() { try? FileManager.default.removeItem(atPath: "\(dir)/hold-add") }
  /// Whether a write began to wait within the seconds.
  func holdsWrite(within seconds: Double) -> Bool {
    waitUntil(seconds: seconds) { FileManager.default.fileExists(atPath: "\(dir)/holding") }
  }

  private func lines(_ file: String) -> [String] {
    ((try? String(contentsOfFile: "\(dir)/\(file)", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
  }

  /// The arguments of each run.
  var calls: [String] { lines("calls.log") }
  /// Each command line that `security -i` read, without its line break.
  var commandLines: [String] { lines("lines.log") }
  /// The value of each write that succeeded, oldest first.
  var writes: [String] { lines("writes.log") }
  /// Each item's file name, which is its service, a comma, and its account.
  var items: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: "\(dir)/items")) ?? []).sorted() }

  static func item(_ id: String = SignInBench.id) -> String {
    "switchboard-ext-\(id),oauth:https:tickets.example.com:443"
  }

  func record(_ id: String = SignInBench.id) -> MCPOAuth.Record? {
    (try? String(contentsOfFile: "\(dir)/items/\(Self.item(id))", encoding: .utf8)).flatMap(MCPOAuth.Record.decode)
  }

  func seed(_ record: MCPOAuth.Record) throws {
    try record.encoded().write(toFile: "\(dir)/items/\(Self.item())", atomically: true, encoding: .utf8)
  }
}

// MARK: - The bench

final class SignInClock: @unchecked Sendable {
  private let lock = NSLock()
  private var ms: Int64 = 1_800_000_000_000
  var nowMs: Int64 { lock.withLock { ms } }
  func advance(seconds: Int64) { lock.withLock { ms += seconds * 1000 } }
}

/// The pages that sbd opened.
final class FakeBrowser: @unchecked Sendable {
  private let lock = NSLock()
  private var urls: [String] = []
  private var problem: String?

  var opened: [String] { lock.withLock { urls } }
  /// Makes every later open fail with the text and the URL, as a program that repeats its argument does.
  func fail(_ text: String) { lock.withLock { problem = text } }
  func open(_ url: String) throws {
    try lock.withLock {
      urls.append(url)
      if let problem { throw APIError("\(problem): \(url)") }
    }
  }
}

/// Bytes that differ in every call.
final class CountingRandom: @unchecked Sendable {
  private let lock = NSLock()
  private var calls: UInt64 = 0

  func bytes(_ count: Int) -> Data {
    let n = lock.withLock {
      calls += 1
      return calls
    }
    var data = Data()
    while data.count < count { data += Data(SHA256.hash(data: Data("sbtest-\(n)-\(data.count)".utf8))) }
    return data.prefix(count)
  }
}

/// The `finish` that stands in for the library. It only passes the tokens to `store`, so MCPAuth alone keeps late
/// tokens out.
final class FinishLog: @unchecked Sendable {
  private let condition = NSCondition()
  private var gate: Gate?
  private var ended = 0

  /// Holds the next `finish` before it stores.
  func hold() -> Gate {
    let gate = Gate()
    condition.withLock { self.gate = gate }
    return gate
  }

  func run(_ store: () throws -> Void) throws {
    defer {
      condition.withLock {
        ended += 1
        condition.broadcast()
      }
    }
    try condition.withLock { gate }?.pass()
    try store()
  }

  /// Whether this many calls end within the seconds. It returns as soon as they have.
  func reaches(_ count: Int, within seconds: Double) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    return condition.withLock {
      while ended < count { if !condition.wait(until: deadline) { return ended >= count } }
      return true
    }
  }
}

/// What `begin` answers.
struct StartedSignIn {
  let attempt: String
  let url: String
  let timeoutSeconds: Int
  let opened: Bool
  let openError: String?
  /// The port of the redirect URI.
  let port: Int
  let state: String
}

/// One extension's MCPAuth with fakes around it. Only this type calls MCPAuth's init and `store`.
/// The tests call `outcome`, `cancel`, `signOut`, `close`, and `progress` themselves.
struct SignInBench {
  static let id = "acme.tickets"

  let server = FakeSignInServer()
  let keychain: SignInKeychain
  let browser = FakeBrowser()
  let clock = SignInClock()
  let random = CountingRandom()
  let logs = LogLines()
  let finishes = FinishLog()

  init() throws { keychain = try SignInKeychain() }

  func remove() { keychain.remove() }

  func auth(
    id: String = SignInBench.id, url: String = FakeSignInServer.mcp, clientId: String? = nil, callbackPort: Int? = nil,
    seconds: Int = 30
  ) throws -> MCPAuth {
    let (server, browser, clock, random, logs) = (server, browser, clock, random, logs)
    return MCPAuth(
      id: id, name: "Tickets",
      server: ExtensionManifest.Server(
        url: try #require(URL(string: url)), apiKey: nil, oauth: .init(clientId: clientId, callbackPort: callbackPort)),
      security: keychain.path, open: { try browser.open($0) }, seconds: seconds, allowLoopback: false,
      transport: { try server.send($0) }, nowMs: { clock.nowMs }, random: { random.bytes($0) },
      log: { logs.append($0) })
  }

  /// An MCPAuth with sbd's own transport, for a server on this Mac.
  func liveAuth(url: String) throws -> MCPAuth {
    let (browser, logs) = (browser, logs)
    return MCPAuth(
      id: Self.id, name: "Tickets",
      server: ExtensionManifest.Server(
        url: try #require(URL(string: url)), apiKey: nil, oauth: .init(clientId: nil, callbackPort: nil)),
      security: keychain.path, open: { try browser.open($0) }, seconds: 30, allowLoopback: true,
      log: { logs.append($0) })
  }

  // MARK: The sign-in

  /// What sbd asks about when the sign-in of `auth` has these hosts.
  static func asked(_ hosts: SignInHosts, at server: String = FakeSignInServer.mcp) -> ApprovedSignIn {
    ApprovedSignIn(server: server, hosts: hosts)
  }

  /// What sbd answers when the user said yes to the values for which `isAllowed` is true.
  func answer(_ auth: MCPAuth, isAllowed: (ApprovedSignIn) throws -> Bool) throws -> SignInAnswer {
    let finishes = finishes
    return try auth.begin(isAllowed: isAllowed) { attempt, tokens in
      try finishes.run { try auth.store(tokens, attempt) }
    }
  }

  /// `begin` without a limit on its time, for a `Worker`. It throws a `BenchFailure` when sbd asks about the hosts.
  func beginDirectly(
    _ auth: MCPAuth, isAllowed: (ApprovedSignIn) throws -> Bool = { _ in false }
  ) throws -> StartedSignIn {
    guard case .started(let start) = try answer(auth, isAllowed: isAllowed) else {
      throw BenchFailure("sbd asked about the hosts")
    }
    let query = queryFields(start.url)
    guard let redirect = query["redirect_uri"]?.first, let port = URLComponents(string: redirect)?.port,
      let state = query["state"]?.first
    else { throw BenchFailure("the authorize URL has no redirect_uri with a port, or no state") }
    return StartedSignIn(
      attempt: start.attempt, url: start.url, timeoutSeconds: start.timeoutSeconds, opened: start.opened,
      openError: start.openError, port: port, state: state)
  }

  func begin(_ auth: MCPAuth) throws -> StartedSignIn { try bounded { try beginDirectly(auth) } }

  func outcome(_ auth: MCPAuth, _ start: StartedSignIn) throws { try bounded { try auth.outcome(start.attempt) } }

  /// Why the attempt failed, or nil when it signed in.
  func failure(_ auth: MCPAuth, _ start: StartedSignIn) throws -> String? {
    try failureText { try auth.outcome(start.attempt) }
  }

  /// The browser's request to the callback. The query starts after the `?`.
  @discardableResult
  func callBack(_ start: StartedSignIn, _ query: String) throws -> Int {
    let url = try #require(URL(string: "http://127.0.0.1:\(start.port)/callback?\(query)"))
    return try httpRequest(URLRequest(url: url, timeoutInterval: 5), limit: 5).0
  }

  /// The user's consent, which sends the browser back with a code. It answers the code.
  @discardableResult
  func approve(_ start: StartedSignIn) throws -> String {
    let code = server.consent(start.url)
    try callBack(start, "code=\(code)&state=\(start.state)")
    return code
  }

  /// A whole sign-in. It answers the tokens that the server gave.
  @discardableResult
  func signIn(_ auth: MCPAuth) throws -> FakeSignInServer.Tokens {
    let start = try begin(auth)
    let code = try approve(start)
    try outcome(auth, start)
    return try #require(server.tokens(of: code))
  }

  // MARK: The tokens

  /// The token of a request that sbd would send now.
  func token(_ auth: MCPAuth) throws -> String { try bounded { try auth.header().secret } }

  /// Whether `header` throws.
  func hasNoToken(_ auth: MCPAuth) throws -> Bool {
    switch try Worker({ try auth.header() }).result() {
    case .success: return false
    case .failure: return true
    }
  }

  /// Puts a sign-in of an earlier sbd in the Keychain, whose refresh token the server takes. It answers its record.
  @discardableResult
  func seed(expiresIn seconds: Int64? = -10, refresh: String? = FakeSignInServer.secret("Refresh")) throws
    -> MCPOAuth.Record
  {
    let expiresAtMs = seconds.map { clock.nowMs + $0 * 1000 }
    let record = MCPOAuth.Record(
      server: FakeSignInServer.mcp, manifestClientId: nil, resource: FakeSignInServer.mcp,
      issuer: FakeSignInServer.issuer, clientId: "client-0000", clientSecret: nil, clientAuth: .none,
      tokenEndpoint: FakeSignInServer.token, refreshToken: refresh, accessToken: FakeSignInServer.secret("Access"),
      expiresAtMs: expiresAtMs, renewAtMs: expiresAtMs.map { $0 - 60_000 })
    if let refresh { server.accept(refresh: refresh) }
    try keychain.seed(record)
    return record
  }

  func loadedAuth() throws -> MCPAuth {
    let auth = try auth()
    try bounded { auth.load() }
    return auth
  }

  /// Every text that sbd showed or logged: the log, the state, and the progress.
  func shownTexts(_ auth: MCPAuth) -> [String] {
    logs.lines + [auth.blocked.map { "\($0)" }, auth.progress.error].compactMap { $0 }
  }
}

// MARK: - A server on this Mac

/// An HTTP server on 127.0.0.1 that answers each path with a canned response, for sbd's own transport.
final class CannedServer: @unchecked Sendable {
  let port: Int
  private let fd: Int32
  private let lock = NSLock()
  private var seen: [String] = []
  private var stopped = false
  private var responses: [String: String] = [:]

  init() throws {
    fd = try LocalPort.listen(0)
    port = try #require(boundPort(fd))
    Thread { [self] in serve() }.start()
  }

  var base: String { "http://127.0.0.1:\(port)" }
  /// The path of each request, oldest first.
  var paths: [String] { lock.withLock { seen } }
  func stop() { lock.withLock { stopped = true } }

  func answer(_ path: String, status: String, headers: [String: String] = [:], body: String = "") {
    let lines = headers.map { "\($0): \($1)\r\n" }.joined()
    lock.withLock {
      responses[path] =
        "HTTP/1.1 \(status)\r\n\(lines)Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
    }
  }

  /// The whole request. A close with unread bytes would reset the connection before the client reads the answer.
  private static func request(_ client: Int32) -> String {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 16_384)
    while true {
      let count = read(client, &buffer, buffer.count)
      guard count > 0 else { break }
      data.append(contentsOf: buffer[..<count])
      guard let head = data.range(of: Data("\r\n\r\n".utf8)) else { continue }
      let length = String(decoding: data[..<head.lowerBound], as: UTF8.self).lowercased()
        .firstMatch(of: #/content-length: *(\d+)/#).flatMap { Int($0.1) }
      if data.count >= head.upperBound + (length ?? 0) { break }
    }
    return String(decoding: data, as: UTF8.self)
  }

  private func serve() {
    defer { close(fd) }
    while !lock.withLock({ stopped }) {
      var waiting = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      guard poll(&waiting, 1, 50) == 1 else { continue }
      let client = accept(fd, nil, nil)
      guard client >= 0 else { continue }
      defer { close(client) }
      UnixSocket.configure(client, timeout: 5)
      let words = Self.request(client).prefix { $0 != "\r\n" }.split(separator: " ")
      let path = words.count > 1 ? String(words[1]) : ""
      let response = lock.withLock {
        seen.append(path)
        return responses[path]
      }
      let missing = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
      try? UnixSocket.write(client, Data((response ?? missing).utf8))
    }
  }
}
