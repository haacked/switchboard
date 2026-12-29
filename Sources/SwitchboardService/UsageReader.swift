import Foundation
import SwitchboardCore

/// Reads each account's plan usage on a timer and when `sb usage` asks. A
/// Claude account's usage comes from the endpoint that claude's `/usage`
/// reads. A Codex account's comes from `codex app-server`, or from its newest
/// rollout when that read fails. One read runs at a time, on `queue`. The
/// last reading of each account stays in `readings`, which any thread may
/// read. `lock` guards `readings`, so the reader is Sendable.
final class UsageReader: @unchecked Sendable {
  unowned let service: Service
  let settings: UsageSettings
  let queue = DispatchQueue(label: "sbd.usage")
  private var timer: DispatchSourceTimer?
  private let lock = NSLock()
  private var readings: [String: Last] = [:]
  /// The folders of the Codex accounts whose last live read failed. `lock` guards it.
  private var failingLiveReads: Set<String> = []

  init(service: Service, settings: UsageSettings) {
    self.service = service
    self.settings = settings
  }

  /// Reads every account now, and again every `pollSeconds`.
  func start() {
    guard settings.pollSeconds > 0 else { return }
    let t = DispatchSource.makeTimerSource(queue: queue)
    t.schedule(deadline: .now(), repeating: settings.pollSeconds)
    t.setEventHandler { [self] in _ = readAll() }
    t.resume()
    timer = t
  }

  /// Reads every account and returns the readings. The caller must not be on
  /// the service's queue.
  func read() -> [AccountUsage] {
    queue.sync { readAll() }
  }

  /// The last reading of each account, in the order of `sb account`. An
  /// account that was never read has no limits.
  func latest() -> [AccountUsage] {
    let accounts = service.queue.sync { service.listedAccounts() }
    return lock.withLock {
      accounts.map { readings[$0.folder]?.usage ?? AccountUsage(name: $0.name, folder: $0.folder, agent: $0.agent) }
    }
  }

  /// The last reading of one account, from any thread.
  func latest(_ folder: String) -> AccountUsage? {
    lock.withLock { readings[ClaudeAccount.normalize(folder)]?.usage }
  }

  /// Whether the account in the config folder may spend more, from the last
  /// reading. Auto-continue calls it from the service's queue. It reads no
  /// network. Only a spent limit says no. An account that sbd has not read
  /// says yes.
  func hasBudget(account: String) -> Bool {
    latest(account)?.budget().isSpent != true
  }

  /// Whether a read of the account succeeded after `since`. A failed read keeps the last good read's `checked`,
  /// so only a reading without an error counts.
  func loginWorks(account: String, since: Int64) -> Bool {
    guard let reading = latest(account), reading.error == nil, let checked = reading.checked else { return false }
    return checked > since
  }

  /// Reads one account now and returns the reading. The caller must not be on
  /// the service's queue.
  func read(_ account: Account) -> AccountUsage {
    queue.sync { keep([reading(account)])[0] }
  }

  private func readAll() -> [AccountUsage] {
    let accounts = service.queue.sync { service.usageAccounts() }
    return keep(concurrentMap(accounts) { reading($0) })
  }

  private func keep(_ fresh: [AccountUsage]) -> [AccountUsage] {
    lock.withLock {
      fresh.map { reading in
        let kept = Self.kept(reading, over: readings[reading.folder])
        readings[reading.folder] = kept
        return kept.usage
      }
    }
  }

  /// The reading that sbd stores for `fresh` when `old` is the account's last reading. A failed read keeps the
  /// limits, `credits`, `checked`, and `source` of the last reading. A fallback, which is a rollout reading or a
  /// reading without limits, keeps them too when the last reading's `checked` is not earlier, as when a failed live
  /// Codex read falls back to an older rollout. After a sign-out the folder may hold another login, so a fallback
  /// then keeps nothing. A reading that sbd fetched is stored as read, whatever the clock says.
  static func kept(_ fresh: AccountUsage, over last: Last?) -> Last {
    let signedOut = fresh.signedOut == true || (fresh.error != nil && last?.signedOutSince == true)
    guard let last else { return Last(usage: fresh, signedOutSince: signedOut) }
    let old = last.usage
    let isFallback = fresh.source == .rollout || fresh.checked == nil
    let lastIsNoOlder = !last.signedOutSince && old.checked.map { $0 >= (fresh.checked ?? .min) } == true
    guard fresh.error != nil || (isFallback && lastIsNoOlder) else { return Last(usage: fresh, signedOutSince: false) }
    var kept = fresh
    kept.limits = old.limits
    kept.credits = old.credits
    kept.checked = old.checked
    kept.source = old.source
    return Last(usage: kept, signedOutSince: signedOut)
  }

  /// An account's last reading.
  struct Last: Equatable {
    var usage: AccountUsage
    /// Whether a read found the account signed out and every read since then failed.
    var signedOutSince = false
  }

  private func reading(_ account: Account) -> AccountUsage {
    switch account {
    case .claude(let claude): reading(claude)
    case .codex(let codex): reading(codex)
    }
  }

  private func reading(_ account: ClaudeAccount) -> AccountUsage {
    let oauth = oauthAccount(account)
    var usage = AccountUsage(name: account.name, folder: account.folder, email: oauth?["emailAddress"]?.string)
    do {
      let token = try accessToken(account)
      let data = try fetch(token)
      usage.limits = try Usage.parse(data, plan: oauth?["planDisplayName"]?.string)
      usage.credits = Usage.credits(data)
      usage.checked = nowMs()
    } catch {
      usage.fail(with: error)
    }
    return usage
  }

  /// The account's access token. A token that expires within a minute is
  /// refreshed first, through claude.
  private func accessToken(_ account: ClaudeAccount) throws -> String {
    let login = Self.loginCommand(
      account, claude: service.config.claude, base: ProcessInfo.processInfo.environment,
      configured: service.config.env)
    guard var creds = try credentials(account) else { throw SignedOut(login: login) }
    if expiresSoon(creds.expiresAt) {
      refresh(account)
      guard let fresh = try credentials(account), !expiresSoon(fresh.expiresAt) else {
        throw APIError("the access token expired and claude could not refresh it; run `\(login)` and /login")
      }
      creds = fresh
    }
    return creds.token
  }

  /// A token this close to expiry could expire before the request arrives.
  private static let refreshMarginMs: Int64 = 60_000

  private func expiresSoon(_ expiresAt: Int64?) -> Bool {
    guard let expiresAt else { return false }
    return expiresAt < nowMs() + Self.refreshMarginMs
  }

  /// The credentials that claude itself uses, or nil when it has none. They
  /// come from the login keychain, else from .credentials.json. The keychain
  /// can hold items of the same service under other accounts, so the lookup
  /// names claude's. It throws when the keychain read fails for a reason other
  /// than a missing item and the file holds no login, because a locked
  /// keychain does not mean the account signed out.
  private func credentials(_ account: ClaudeAccount) throws -> (token: String, expiresAt: Int64?)? {
    var keychainFailure: String?
    if settings.keychain {
      let user = ClaudeAccount.keychainAccount(environment: claudeEnvironment(account))
      let (read, timedOut) = Keychain.genericPassword(
        service: account.keychainService, account: user, security: settings.security)
      switch Self.itemLogin(read, timedOut: timedOut, security: settings.security) {
      case .login(let token, let expiresAt): return (token, expiresAt)
      case .signedOut: return nil
      case .noItem: break
      case .unread(let reason): keychainFailure = reason
      }
    }
    if let creds = FileManager.default.contents(atPath: account.credentialsFile).flatMap(
      Usage.credentials)
    {
      return creds
    }
    if let keychainFailure { throw APIError("could not read the login from the keychain: \(keychainFailure)") }
    return nil
  }

  /// What a read of claude's keychain item says about the account's login.
  enum ItemLogin: Equatable {
    case login(token: String, expiresAt: Int64?)
    /// The item holds JSON other than null without a login. claude then ignores .credentials.json.
    case signedOut
    /// The keychain has no item, or the item holds no JSON value or null. claude then reads .credentials.json.
    case noItem
    /// The read failed, so it says nothing about the login.
    case unread(String)
  }

  /// A read that timed out is a failed read, because its output can be cut short whatever its status.
  static func itemLogin(_ read: Keychain.Read, timedOut: Bool, security: String) -> ItemLogin {
    if timedOut { return .unread("\(security) did not answer within 10 s") }
    switch read {
    case .found(let stdout):
      let data = Data(stdout.utf8)
      guard let item = try? JSONCoding.decoder.decode(JSON.self, from: data), item != .null else { return .noItem }
      return Usage.credentials(from: data).map { .login(token: $0.token, expiresAt: $0.expiresAt) } ?? .signedOut
    case .notFound: return .noItem
    case .failed(let reason, _): return .unread(reason)
    case .cannotRun(let error): return .unread("\(error)")
    }
  }

  /// Why `security find-generic-password` failed, or nil when it succeeded or
  /// found no item. A missing item means the account is signed out.
  static func keychainFailure(status: Int32, stderr: String) -> String? {
    Keychain.failure(status: status, stderr: stderr)
  }

  /// claude refreshes an expired token when `claude mcp get` looks up the
  /// claude.ai connectors. The server name does not need to exist.
  private func refresh(_ account: ClaudeAccount) {
    guard let claude = findExecutable(service.config.claude) else { return }
    _ = try? runCommand(
      claude, ["mcp", "get", "switchboard-usage-refresh"], env: claudeEnvironment(account), timeout: 30)
  }

  private func claudeEnvironment(_ account: ClaudeAccount) -> [String: String] {
    Self.claudeEnvironment(account, base: ProcessInfo.processInfo.environment, configured: service.config.env)
  }

  /// The command line that signs `account` in, for the user to copy. claude stores the login in the keychain item of
  /// the USER it gets. The command sets the USER that `claudeEnvironment` gives the keychain read when config.env, which
  /// is `configured`, sets one, or when the USER of `base` is not `loginName`. `base` is sbd's environment, which always
  /// has a USER. In other cases the user's terminal normally has the same USER, and a longer command wraps sooner in
  /// `sb`.
  static func loginCommand(
    _ account: ClaudeAccount, claude: String, base: [String: String], configured: [String: String],
    loginName: String = NSUserName()
  ) -> String {
    let command = account.command(claude)
    guard configured["USER"] != nil || base["USER"] != loginName,
      let user = claudeEnvironment(account, base: base, configured: configured)["USER"]
    else { return command }
    return "USER=\(shellQuote(user)) \(command)"
  }

  /// The environment of the claude that refreshes `account`: `base`, then the USER of `configured`, which is
  /// config.env, then the account's folder. USER picks claude's keychain item. This expands it as `paneEnv` does, so
  /// the refresh, the keychain read, and the panes use the same item.
  static func claudeEnvironment(
    _ account: ClaudeAccount, base: [String: String], configured: [String: String]
  ) -> [String: String] {
    var env = base
    if let user = configured["USER"] { env["USER"] = user.expandingTilde }
    account.apply(to: &env)
    return env
  }

  /// After `codex login status` says the account is signed in, the limits
  /// that `codex app-server` reads, checked now. When that read fails, the
  /// limits of the account's newest rollout, with source `rollout` and checked
  /// when Codex reported them. A failed live read records no error, because
  /// an API-key login and an older codex can't make it. Without a rollout
  /// that has limits, the reading has no limits and no error. A rollout that
  /// can't be read is an error.
  private func reading(_ account: CodexAccount) -> AccountUsage {
    var usage = AccountUsage(name: account.name, folder: account.folder, agent: .codex)
    do {
      let (codex, env) = try requireCodexLogin(account)
      if let live = liveCodexLimits(account, codex: codex, env: env) {
        usage.limits = live
        usage.checked = nowMs()
      } else if let rollout = try CodexRollout.rateLimits(home: account.folder, on: service.mac.machine) {
        usage.limits = rollout.limits
        usage.checked = rollout.checked
        usage.source = .rollout
      }
    } catch {
      usage.fail(with: error)
    }
    return usage
  }

  /// How long `codex login status` may take before the reading records an error.
  private static let codexLoginTimeout = 10.0

  /// How long `codex app-server` may take to answer before the reading falls back to the rollout.
  private static let codexAppServerTimeout = 15.0

  /// Runs `codex login status` under the account, and returns the codex
  /// program and the account's environment. A keyring login leaves no
  /// auth.json, so only codex can tell whether the account is signed in.
  private func requireCodexLogin(_ account: CodexAccount) throws -> (codex: String, env: [String: String]) {
    let program = service.config.codex
    guard let codex = findExecutable(program) else {
      throw APIError("can't find \(program). Set \"codex\" in \(service.home.config) to its path")
    }
    let env = Self.codexEnvironment(
      account, base: ProcessInfo.processInfo.environment, configured: service.config.env)
    try Self.checkCodexLogin(
      runCommand(codex, ["login", "status"], env: env, timeout: Self.codexLoginTimeout), login: account.loginCommand)
    return (codex, env)
  }

  /// The environment of the codex that reads `account`: `base`, then `configured`, which is config.env, then the
  /// account's folder. A proxy that config.env sets for the panes reaches the live read too. Only a value that
  /// starts with a tilde is expanded, because `expandingTilde` turns the `//` of a URL into `/`.
  static func codexEnvironment(
    _ account: CodexAccount, base: [String: String], configured: [String: String]
  ) -> [String: String] {
    var env = base
    for (key, value) in configured { env[key] = value.hasPrefix("~") ? value.expandingTilde : value }
    account.apply(to: &env)
    return env
  }

  /// The account's limits from `codex app-server`, or nil when the read fails. It logs the first failure and no
  /// other until a read succeeds, because an API-key login fails every read.
  private func liveCodexLimits(_ account: CodexAccount, codex: String, env: [String: String]) -> [UsageLimit]? {
    do {
      let limits = try Self.readLiveCodexLimits(codex, env: env)
      lock.withLock { _ = failingLiveReads.remove(account.folder) }
      return limits
    } catch {
      let isFirst = lock.withLock { failingLiveReads.insert(account.folder).inserted }
      if isFirst { logLine("can't read the live Codex limits of \(account.folder): \(error)") }
      return nil
    }
  }

  /// The limits that `codex app-server` answers `account/rateLimits/read` with. It throws when the read fails or
  /// the answer has no usable window. app-server exits when its stdin closes, before it answers a request that
  /// is still open, so the read waits for the answer before it closes stdin. app-server speaks JSON-RPC and not MCP,
  /// so this sends its own handshake over the MCP transport.
  private static func readLiveCodexLimits(_ codex: String, env: [String: String]) throws -> [UsageLimit] {
    let name = "codex app-server"
    let server: MCPStdioTransport
    do {
      server = try MCPStdioTransport(
        program: codex, arguments: ["app-server"], environment: env, timeout: codexAppServerTimeout)
    } catch let error as MCPError {
      throw APIError(error.message(server: name))
    }
    defer { server.close() }
    func request(_ id: Int, _ method: String, _ params: JSON) throws -> JSON {
      try server.send(MCPClient.request(id: id, method: method, params: params), id: id)
    }
    do {
      _ = try request(
        1, "initialize", ["clientInfo": ["name": "sbd", "title": .null, "version": "1"], "capabilities": .null])
      _ = try server.send(["method": "initialized"], id: nil)
      let result = try request(2, "account/rateLimits/read", ["excludeResetCreditDetails": true])
      guard let limits = CodexRollout.liveLimits(result) else {
        throw APIError("\(name) reported no usable limit window")
      }
      return limits
    } catch let error as MCPError {
      let stderr = server.terminate()
      let message = error.message(server: name)
      throw APIError(stderr.isEmpty ? message : "\(message): \(oneLine(stderr, max: 300))")
    }
  }

  /// Throws `SignedOut` when `codex login status` exits 1 and says the account
  /// is not logged in, and another error when it fails otherwise or the timeout
  /// ends it. codex also exits 1 when it can't load its config or read its
  /// login, and logging in again fixes neither. A codex that SIGTERM ends may
  /// exit 1, so it checks the timeout first.
  static func checkCodexLogin(_ r: CommandResult, login: String) throws {
    if r.timedOut { throw APIError("`codex login status` did not answer within \(Int(codexLoginTimeout)) s") }
    switch r.status {
    case 0: return
    case 1 where (r.stderr + r.stdout).contains("Not logged in"): throw SignedOut(login: login, then: "")
    default: throw APIError("`codex login status` failed: \(r.problem)")
    }
  }

  private func fetch(_ token: String) throws -> Data {
    guard let url = URL(string: settings.url) else { throw APIError("usage.url \(settings.url) is not a URL") }
    var request = URLRequest(url: url, timeoutInterval: 15)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let (status, _, data): (Int, [String: String], Data)
    do {
      (status, _, data) = try httpRequest(request)
    } catch {
      throw APIError("the usage request failed: \(error.localizedDescription)")
    }
    guard status == 200 else { throw APIError("the usage endpoint answered HTTP \(status)") }
    return data
  }

  /// The account that claude records in the folder's .claude.json.
  private func oauthAccount(_ account: ClaudeAccount) -> JSON? {
    let json = FileManager.default.contents(atPath: account.configFile).flatMap {
      try? JSONCoding.decoder.decode(JSON.self, from: $0)
    }
    return json?["oauthAccount"]
  }
}

extension Service {
  func usageRequest(_ args: JSON) -> [AccountUsage] {
    guard let reader = usageReader else { return [] }
    return args["refresh"]?.bool == true ? reader.read() : reader.latest()
  }
}

extension UsageReader: QuotaBudget {}

extension AccountUsage {
  /// Records why the read failed. Only an account with no credentials is
  /// signed out: any other failure, such as a locked keychain, leaves
  /// `signedOut` unset.
  mutating func fail(with error: Error) {
    self.error = "\(error)"
    if error is SignedOut { signedOut = true }
  }
}

/// The account has no credentials, so its agent would ask for a login.
struct SignedOut: Error, CustomStringConvertible {
  /// The command that starts the login.
  var login: String
  /// What the user does once `login` runs. claude needs /login. codex login signs in by itself.
  var then = " and /login"
  var description: String { "not signed in; run `\(login)`\(then)" }
}
