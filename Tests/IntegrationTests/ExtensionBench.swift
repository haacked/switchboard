import Foundation
import SwitchboardCore
import Testing
import os

/// A private sbd, a `FakeMCP` with a made-up tracker's tools, a manifest for them, and a checkout of acme/ledger. The
/// tracker's ids, tools, and names are invented.
final class ExtensionBench {
  static let id = "acme.tickets"
  static let key = "tok_FAKE_ticket_7d21"

  let fake: FakeMCP
  /// The authorization server that `fake` names, with `signIn`.
  let oauth: FakeOAuth
  let keychain: FakeKeychain
  let browser: BrowserStub
  let repos: Repos
  let repo: String
  let sbd: Instance
  /// The manifest file that `add` installs.
  let file: String
  let github: FakeGitHub?
  /// What the tracker holds. The tools read and change it.
  private let tracker = Tracker()

  /// `rows` are what `list_tickets` answers, a page at a time when the call has `skip` and `take`.
  /// With `github`, the GitHub poller asks that fake, and only when a test polls. With `signIn`, the tracker takes only
  /// the tokens of `oauth`. With `marketplaces`, config.json names them and sbd's gh is Fixtures/gh-api-stub, so a test
  /// sets what the marketplaces hold. `github` has its own gh, so it doesn't go with `marketplaces`. `tmux` is the path
  /// of the tmux that sbd runs.
  convenience init(
    rows: [JSON] = ExtensionBench.rows, accounts: [String] = [], codexAccounts: [String] = [], besideApp: Bool = false,
    github: FakeGitHub? = nil, signIn: Bool = false, signInSeconds: Int = 60,
    marketplaces: [MarketplaceRef]? = nil, tmux: String? = nil
  ) throws {
    try self.init(
      rows: rows, github: github, signIn: signIn, signInSeconds: signInSeconds, marketplaces: marketplaces
    ) {
      try Instance(
        accounts: accounts, codexAccounts: codexAccounts, inheriting: accounts.isEmpty ? .scratch : .unset,
        config: $0.merging(tmux.map { ["tmux": .string($0)] } ?? [:]) { $1 },
        besideApp: besideApp)
    }
  }

  /// The bench with the shared hogli host `devbox`, whose workspace the stubs list as `box`. The host's `repos` list
  /// acme/ledger at the box's `boxCheckout`. This Mac has a checkout of it too, so a start that drops its host goes
  /// through here. `extra` holds more keys of the host, `more` holds more hosts, and `settings` holds more keys of
  /// config.json. `prepare` runs before sbd starts. With `connecting`, the host's link is up when this returns. With
  /// `codex`, there is a Codex account.
  convenience init(
    devbox box: JSON?, rows: [JSON] = ExtensionBench.rows, host extra: [String: JSON] = [:],
    hosts more: [String: JSON] = [:], config settings: [String: JSON] = [:], github: FakeGitHub? = nil,
    codex: Bool = false, connecting: Bool = true, prepare: (Instance) throws -> Void = { _ in }
  ) throws {
    try self.init(rows: rows, github: github) { config in
      let listsLedger: [String: JSON] = ["repos": ["acme/ledger": "~/sb-box-repo"]]
      let sbd = try Instance.remoteHogli(
        workspace: Instance.hogliWorkspace, box: box, host: listsLedger.merging(extra) { $1 }, hosts: more,
        config: config.merging(settings) { $1 }, accounts: codex ? ["A"] : [],
        codexAccounts: codex ? [".codex-work"] : [], boxBin: true, startingSbd: false)
      try Repos.create(sbd.boxCheckout, origin: "https://github.com/acme/ledger.git")
      try prepare(sbd)
      try sbd.startSbd()
      return sbd
    }
    if connecting { try sbd.connectHost(Instance.hogliHostName) }
  }

  /// `makeSbd` gets the config.json keys of the bench and returns an sbd that runs.
  private init(
    rows: [JSON], github: FakeGitHub?, signIn: Bool = false, signInSeconds: Int = 60,
    marketplaces: [MarketplaceRef]? = nil, makeSbd: ([String: JSON]) throws -> Instance
  ) throws {
    try #require(github == nil || marketplaces == nil)
    self.github = github
    fake = try FakeMCP()
    oauth = try FakeOAuth()
    if signIn { fake.requireSignIn(at: oauth) }
    repos = try Repos()
    repo = try repos.make("acme/ledger")
    try Repos.git(repo, "update-ref", "refs/remotes/origin/main", "main")
    keychain = try FakeKeychain(in: repos.root)
    browser = try BrowserStub(.loggingIn, in: repos.root)
    file = "\(repos.root)/tickets.json"
    var extensions: [String: JSON] = [
      "allowLoopback": true, "security": .string(keychain.path), "open": .string(browser.path),
      "signInSeconds": .number(Double(signInSeconds)),
    ]
    var gitHub = github.map(Instance.gitHubConfig) ?? [:]
    if let marketplaces {
      extensions["marketplaces"] = .array(marketplaces.map { .string($0.text) })
      // Nothing listens on port 9, so no request can reach the real API.
      gitHub["github"] = [
        "gh": .string("\(FakeGitHub.fixtures)/gh-api-stub"), "url": "http://127.0.0.1:9/graphql", "pollSeconds": 0,
      ]
    }
    let config: [String: JSON] = [
      "extensions": .object(extensions),
      "repoRoots": [.string(repos.root)], "branchPrefix": "robin/",
      "issues": ["presets": [["name": "plain", "prompt": "{title}\n\n{url}\n\n{body}"]]],
    ]
    sbd = try makeSbd(config.merging(gitHub) { $1 })
    serve(rows)
    fake.add("read_ticket") { [tracker] args in
      let row = tracker.row(args["key"])
      return .object(row.merging(["notes": "The key leaked.", "team": "Infra"]) { own, _ in own })
    }
    fake.add("snooze_ticket", result: ["content": [["type": "text", "text": "Snoozed."]]])
    fake.add("close_ticket") { [tracker] args in
      tracker.change(args["key"], ["phase": "CLOSED"])
      return ["closed": args["key"] ?? .null]
    }
    for tool in ["take_ticket", "take_over_ticket"] {
      fake.add(tool) { [tracker] in ["claim": ["id": .string(tracker.take($0["key"]))]] }
    }
    fake.add("add_ticket_link") { ["linked": $0["url"] ?? .null] }
    fake.add("set_ticket_phase") { [tracker] args in
      tracker.change(args["key"], ["phase": args["phase"] ?? .null])
      return ["phase": args["phase"] ?? .null]
    }
    fake.add("drop_ticket") { [tracker] args in
      tracker.change(args["key"], ["phase": "OPEN", "owner": .null, "takenAt": .null])
      return ["dropped": args["key"] ?? .null]
    }
  }

  /// The tracker's rows. It has its own lock, because a tool runs under the fake's.
  private final class Tracker: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (rows: [JSON](), claims: 0))

    var rows: [JSON] {
      get { state.withLock { $0.rows } }
      set { state.withLock { $0.rows = newValue } }
    }

    func row(_ key: JSON?) -> [String: JSON] { rows.first { $0["key"] == key }?.object ?? [:] }

    func change(_ key: JSON?, _ fields: [String: JSON]) {
      state.withLock { Self.change(&$0.rows, key, fields) }
    }

    /// Gives the item to Robin, and answers the id of the claim.
    func take(_ key: JSON?) -> String {
      state.withLock { state in
        state.claims += 1
        let since = JSON.string("2026-12-01T10:00:0\(state.claims)Z")
        Self.change(&state.rows, key, ["phase": "TAKEN", "owner": "Robin", "takenAt": since])
        return "C-\(state.claims)"
      }
    }

    private static func change(_ rows: inout [JSON], _ key: JSON?, _ fields: [String: JSON]) {
      for i in rows.indices where rows[i]["key"] == key {
        rows[i] = .object((rows[i].object ?? [:]).merging(fields) { $1 })
      }
    }
  }

  static func row(_ key: String, _ title: String, _ extra: [String: JSON] = [:]) -> JSON {
    let plain: [String: JSON] = [
      "key": .string(key), "name": .string(title), "link": .string("https://tickets.example.com/\(key)"),
      "repository": "acme/ledger", "urgency": "low", "phase": "OPEN",
    ]
    return .object(plain.merging(extra) { $1 })
  }

  static let rows = [row("T-1", "Rotate the key"), row("T-2", "Audit the logs", ["urgency": "high"])]

  /// Makes `list_tickets` answer the rows, or the page of them that `skip` and `take` name.
  func serve(_ rows: [JSON], total: Int? = nil) {
    tracker.rows = rows
    fake.add("list_tickets") { [tracker] args in
      let rows = tracker.rows
      let skip = args["skip"]?.int ?? 0
      let take = args["take"]?.int ?? rows.count
      var answer: [String: JSON] = ["tickets": .array(Array(rows.dropFirst(skip).prefix(take)))]
      if let total { answer["count"] = .number(Double(total)) }
      return .object(answer)
    }
  }

  // MARK: The manifest

  /// The manifest with `changes` over its top-level keys.
  func manifest(_ changes: [String: JSON] = [:]) -> JSON {
    let base: [String: JSON] = [
      "schema": 1, "id": .string(Self.id), "name": "Tickets", "version": "1.0.0",
      "server": ["transport": "http", "url": .string(fake.url.absoluteString), "auth": "none"],
      "list": [
        "tool": "list_tickets", "rows": "$.tickets", "total": "$.count",
        "views": [
          ["id": "open", "title": "Open", "args": ["phase": "open"]],
          ["id": "all", "title": "All"],
        ],
      ],
      "item": [
        "id": "$.key", "title": "$.name", "url": "$.link", "repo": "$.repository", "status": "$.phase",
        "rank": ["value": "$.urgency", "order": ["high", "low"]],
      ],
      "detail": [
        "tool": "read_ticket", "args": ["key": "{item.id}"], "body": "$.notes",
        "fields": [["label": "Team", "value": "$.team"]],
        "holder": ["name": "$.owner", "when": ["path": "$.phase", "equals": "TAKEN"]],
      ],
      "actions": [
        ["id": "snooze", "title": "Snooze", "tool": "snooze_ticket", "args": ["key": "{item.id}"]],
        ["id": "close", "title": "Close", "tool": "close_ticket", "args": ["key": "{item.id}"]],
      ],
    ]
    return .object(base.merging(changes) { $1 })
  }

  /// The `server` of a manifest without a sign-in, with `extra` over its keys.
  func server(_ extra: [String: JSON]) -> JSON {
    let plain: [String: JSON] = ["transport": "http", "url": .string(fake.url.absoluteString), "auth": "none"]
    return .object(plain.merging(extra) { $1 })
  }

  /// The `server.command` that `FakeMCP.takesCommands` reads.
  static let command: JSON = ["tool": "exec", "argument": "command", "prefix": "call --json"]

  /// The keys of a manifest whose server takes an API key.
  var withKey: [String: JSON] {
    [
      "server": [
        "transport": "http", "url": .string(fake.url.absoluteString), "auth": "apiKey",
        "apiKey": ["header": "Authorization", "prefix": "Bearer ", "setting": "token"],
      ],
      "settings": [["key": "token", "label": "API key", "type": "secret"]],
    ]
  }

  /// The keys of a manifest whose server takes a browser sign-in. `client` is its `server.oauth`, and `url` another
  /// server than `fake`.
  func withSignIn(client: JSON? = nil, url: String? = nil) -> [String: JSON] {
    var server: [String: JSON] = [
      "transport": "http", "url": .string(url ?? fake.url.absoluteString), "auth": "oauth",
    ]
    server["oauth"] = client
    return ["server": .object(server)]
  }

  /// The keys of `withSignIn` with the view `open` alone, so one read of the list is one call.
  var withSignInAndOneView: [String: JSON] {
    withSignIn().merging([
      "list": ["tool": "list_tickets", "rows": "$.tickets", "views": [["id": "open", "title": "Open"]]]
    ]) { $1 }
  }

  /// The keys of a manifest whose link tells the tracker about each event, with a tool for each.
  var withLink: [String: JSON] { linked([:]) }

  /// `withLink` with `changes` over the keys of its link. A null leaves the key out.
  func linked(_ changes: [String: JSON]) -> [String: JSON] {
    let link: [String: JSON] = [
      "start": [["tool": "take_ticket", "args": ["key": "{item.id}", "note": "Switchboard: {session.name}"]]],
      "startToken": "$.claim.id",
      "takeover": [["tool": "take_over_ticket", "args": ["key": "{item.id}"]]],
      "pullRequest": [["tool": "add_ticket_link", "args": ["key": "{item.id}", "url": "{pr.url}"]]],
      "endWithPullRequest": [["tool": "set_ticket_phase", "args": ["key": "{item.id}", "phase": "REVIEW"]]],
      "endMerged": [["tool": "close_ticket", "args": ["key": "{item.id}"]]],
      "endWithoutPullRequest": [["tool": "drop_ticket", "args": ["key": "{item.id}", "claim": "{link.token}"]]],
    ]
    return [
      "detail": [
        "tool": "read_ticket", "args": ["key": "{item.id}"], "body": "$.notes",
        "holder": ["name": "$.owner", "since": "$.takenAt", "when": ["path": "$.phase", "equals": "TAKEN"]],
      ],
      "link": .object(link.merging(changes) { $1 }.filter { $0.value != .null }),
    ]
  }

  func write(_ manifest: JSON) throws { try manifest.prettyText.write(toFile: file, atomically: true, encoding: .utf8) }

  // MARK: Commands

  /// What `sb ext add` prints for the manifest.
  @discardableResult
  func add(_ changes: [String: JSON] = [:], approve: Bool = true) throws -> ExtensionInfo {
    try write(manifest(changes))
    return try ext(["add", file] + (approve ? ["--yes"] : []))
  }

  func ext(_ args: [String]) throws -> ExtensionInfo {
    try decode(ExtensionInfo.self, sbd.sb(["ext"] + args + ["--json"]))
  }

  func setKey(_ key: String = ExtensionBench.key) throws -> CommandResult {
    try sbd.run(["ext", "set", Self.id, "token", "--json"], input: Data(key.utf8), timeout: 60)
  }

  func infos() throws -> [ExtensionInfo] { try decode([ExtensionInfo].self, sbd.sb("ext", "--json")) }

  func list(_ args: String...) throws -> WorkItemList {
    try decode(WorkItemList.self, sbd.sb(["items", Self.id] + args + ["--json"]))
  }

  /// The sources that extensions add. sbd also lists its built-in ones.
  func sources() throws -> [SourceDescriptor] {
    try decode([SourceDescriptor].self, sbd.sb("items", "--json")).filter { $0.kind == .extension }
  }

  // MARK: The sign-in

  /// Runs `sb ext signin`, which waits until the sign-in ends.
  func runSignIn(_ flags: String...) throws -> CommandResult {
    try sbd.run(["ext", "signin", Self.id] + flags, timeout: 60)
  }

  /// Signs in through the browser stub, and fails the test when that doesn't work.
  func signIn() throws {
    let r = try runSignIn("--json")
    try #require(r.status == 0, "\(text(r))\n\(log)")
  }

  /// What sbd asks about for the fake MCP server with the sign-in server's hosts as they are now.
  var asked: ApprovedSignIn { ApprovedSignIn(server: fake.url.absoluteString, hosts: oauth.hosts) }

  /// Asks for a sign-in without waiting for its end, as the app does. `answer` is what the user said yes to.
  func beginSignIn(answer: ApprovedSignIn? = nil) throws -> SignInAnswer {
    var args: [String: JSON] = ["id": .string(Self.id)]
    if let answer { args["answer"] = try JSON(encoding: answer) }
    return try sbd.client.call("extension-signin", args, as: SignInAnswer.self, timeout: 60)
  }

  /// Begins a sign-in that must not ask.
  func startSignIn(answer: ApprovedSignIn? = nil) throws -> SignInStart {
    switch try beginSignIn(answer: answer) {
    case .started(let start): return start
    case .question(let asked): throw TestError(description: "sbd asked about \(asked)")
    }
  }

  /// The hosts that config.json holds as the user's yes.
  func approvedSignIn() throws -> ApprovedSignIn? {
    let entry = try #require(try sbd.config()["extensions"]?["installed"]?[Self.id])
    return try JSONCoding.convert(entry, to: InstalledExtension.self).approvedSignIn
  }

  func waitForSignIn(_ attempt: String) throws -> JSON {
    try sbd.client.call(
      "extension-signin-wait", ["id": .string(Self.id), "attempt": .string(attempt)], timeout: 60)
  }

  var log: String { (try? String(contentsOfFile: sbd.home.log, encoding: .utf8)) ?? "" }

  func state() throws -> SourceDescriptor.State? { try infos().first { $0.id == Self.id }?.state }

  /// The extension's `signIn` in `sb ext --json`.
  func progress() throws -> SignInProgress? {
    try infos().first { $0.id == Self.id }?.signIn
  }

  static let service = "switchboard-ext-\(id)"

  var accounts: [String] { keychain.accounts(service: Self.service) }

  private var account: String { "oauth:http:127.0.0.1:\(fake.url.port ?? 0)" }

  /// The sign-in that the Keychain holds for `fake`.
  var record: MCPOAuth.Record? {
    keychain.value(account: account, service: Self.service).flatMap(MCPOAuth.Record.decode)
  }

  /// Replaces the sign-in that the Keychain holds for `fake`, while sbd is stopped.
  func store(_ record: MCPOAuth.Record) throws {
    try keychain.store(record.encoded(), account: account, service: Self.service)
  }

  var itemsFile: String { "\(folder)/items.json" }

  /// The arguments of each call of the tool, oldest first.
  func calls(_ tool: String) -> [JSON] {
    fake.toolCalls.filter { $0.name == tool }.map(\.arguments)
  }

  var folder: String { "\(sbd.home.extensions)/\(Self.id)" }

  // MARK: Links

  /// Changes T-1 in the tracker, as a person there does.
  func change(_ fields: [String: JSON]) { tracker.change("T-1", fields) }

  /// Makes every later call of the tool a tool error, which changes nothing in the tracker.
  func refuse(_ tool: String, _ why: String) {
    fake.add(tool, result: ["isError": true, "content": [["type": "text", "text": .string(why)]]])
  }

  func startArgs(_ id: String = "T-1", _ extra: [String: JSON] = [:]) -> [String: JSON] {
    ["source": .string(Self.id), "id": .string(id)].merging(extra) { $1 }
  }

  func start(_ id: String = "T-1", _ extra: [String: JSON] = [:]) throws -> ItemStart {
    try sbd.client.call("items-start", startArgs(id, extra), as: ItemStart.self, timeout: 90)
  }

  /// The session of a start that must make one.
  func started(_ id: String = "T-1", _ extra: [String: JSON] = [:]) throws -> SessionSummary {
    let answer = try start(id, extra)
    return try #require(answer.started, "\(String(describing: answer.heldBy))")
  }

  /// The message of the error that a start fails with, or "no error".
  func startFailure(_ id: String = "T-1", _ extra: [String: JSON] = [:]) -> String {
    do {
      _ = try sbd.client.call("items-start", startArgs(id, extra), timeout: 90)
      return "no error"
    } catch {
      return "\(error)"
    }
  }

  /// A start that a gate or the fake holds.
  func backgroundStart(_ id: String = "T-1", _ flags: [String] = []) throws -> BackgroundSb {
    try BackgroundSb(sbd, ["items", "start", Self.id, id] + flags + ["--json"])
  }

  /// sbd's records of the links with items of extensions.
  func records() throws -> [JSON] {
    let r = try sbd.sqlite("SELECT json FROM item_links ORDER BY source, item")
    try #require(r.status == 0, "\(text(r))")
    return r.stdout.split(separator: "\n").compactMap { JSON.parse(String($0)) }
  }

  func waitForNoRecord(timeout: Double = 30) throws {
    try sbd.waitFor("the link's record to go", timeout: timeout) { try records().isEmpty }
  }

  /// How many failures the log shows with this wait after them.
  func waits(of seconds: Int) -> Int {
    let log = (try? String(contentsOfFile: sbd.home.log, encoding: .utf8)) ?? ""
    return log.components(separatedBy: "waits \(seconds) s ").count - 1
  }

  /// Waits until sbd has recorded a failure that waits this long, so a later advance of the clock counts from it.
  func waitForFailure(waiting seconds: Int = 30) throws {
    try sbd.waitFor("a failure that waits \(seconds) s", timeout: 30) { waits(of: seconds) > 0 }
  }

  /// How many failures the log shows, whatever their wait.
  var failures: Int {
    let log = (try? String(contentsOfFile: sbd.home.log, encoding: .utf8)) ?? ""
    return log.components(separatedBy: " s to be settled:").count - 1
  }

  /// Lets a link's call fail until its wait is 120 s. No wait of a test takes that long, so a call that comes without
  /// an advance of the clock shows that something cleared the wait.
  func failUntilTheWaitIsLong() throws {
    try waitForFailure(waiting: 30)
    try sbd.advanceClock(31_000)
    try waitForFailure(waiting: 60)
    try sbd.advanceClock(61_000)
    try waitForFailure(waiting: 120)
  }

  /// Waits until a settle has found that the extension can't make the link's next call.
  func waitForBlock() throws { try waitForFailure(waiting: 300) }

  /// The tools that sbd called, oldest first, without the reads of the list. Those can come at any time.
  var linkCalls: [String] { fake.toolCalls.map(\.name).filter { $0 != "list_tickets" } }

  /// The tools that sbd called, oldest first, without the reads of the list and of an item.
  var writes: [String] { linkCalls.filter { $0 != "read_ticket" } }

  /// `links` of the extension's source in `items-sources`.
  func sourceLinks() throws -> JSON? {
    try sbd.client.call("items-sources").array?.first { $0["id"] == .string(Self.id) }?["links"]
  }

  /// The answer of `sb ext rm`.
  func remove() throws -> JSON? { JSON.parse(try sbd.sb("ext", "rm", Self.id, "--json")) }

  /// Runs `body` while sbd can't save an extension's entry in config.json.
  func withUnsavableConfig(_ body: () throws -> Void) throws {
    let good = try String(contentsOfFile: sbd.home.config, encoding: .utf8)
    var config = try sbd.config()
    var section = try #require(config["extensions"]?.object)
    section["installed"] = "broken"
    config["extensions"] = .object(section)
    try JSON.object(config).text.write(toFile: sbd.home.config, atomically: true, encoding: .utf8)
    defer { try? good.write(toFile: sbd.home.config, atomically: true, encoding: .utf8) }
    try body()
  }

  /// Moves sbd's clock past the longest wait after a failure, a few times, so every link has had several turns.
  func passWaits() throws {
    for _ in 0..<3 {
      try sbd.advanceClock(31 * 60_000)
      try tick(sbd)
    }
  }

  /// Gives the session's branch a PR on the fake GitHub, with the branch's tip as its head, and polls until the session
  /// shows it. `url` replaces the PR's github.com URL.
  @discardableResult
  func givePR(_ s: SessionSummary, number: Int = 41, url: String? = nil, state: String = "OPEN") throws -> String {
    let github = try #require(github)
    let url = url ?? "https://github.com/acme/ledger/pull/\(number)"
    github.addPR(
      copying: 122_953, number: number, branch: try #require(s.branch), head: try Repos.git(s.cwd, "rev-parse", "HEAD"))
    github.change(number) {
      var repository = $0["repository"]?.object ?? [:]
      repository["nameWithOwner"] = "acme/ledger"
      $0["repository"] = .object(repository)
      // sbd takes a PR whose head has another owner for a fork's.
      $0["headRepositoryOwner"] = ["login": "acme"]
      $0["url"] = .string(url)
      $0["state"] = .string(state)
    }
    try sbd.waitFor("the session's PR", timeout: 30) {
      try sbd.poll(all: true)
      let pr = try sbd.get(s.id).pr
      return pr?.url == url && pr?.state.rawValue.uppercased() == state
    }
    return url
  }
}
