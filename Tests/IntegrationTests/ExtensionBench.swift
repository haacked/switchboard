import Foundation
import SwitchboardCore
import Testing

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

  /// `rows` are what `list_tickets` answers, a page at a time when the call has `skip` and `take`. With `signIn`, the
  /// tracker takes only the tokens of `oauth`.
  init(
    rows: [JSON] = ExtensionBench.rows, besideApp: Bool = false, signIn: Bool = false, signInSeconds: Int = 60
  ) throws {
    fake = try FakeMCP()
    oauth = try FakeOAuth()
    if signIn { fake.requireSignIn(at: oauth) }
    repos = try Repos()
    repo = try repos.make("acme/ledger")
    try Repos.git(repo, "update-ref", "refs/remotes/origin/main", "main")
    keychain = try FakeKeychain(in: repos.root)
    browser = try BrowserStub(.loggingIn, in: repos.root)
    file = "\(repos.root)/tickets.json"
    sbd = try Instance(
      config: [
        "extensions": [
          "allowLoopback": true, "security": .string(keychain.path), "open": .string(browser.path),
          "signInSeconds": .number(Double(signInSeconds)),
        ],
        "repoRoots": [.string(repos.root)], "branchPrefix": "robin/",
        "issues": ["presets": [["name": "plain", "prompt": "{title}\n\n{url}\n\n{body}"]]],
      ], besideApp: besideApp)
    serve(rows)
    fake.add("read_ticket") { args in
      let row = rows.first { $0["key"] == args["key"] }?.object ?? [:]
      return .object(row.merging(["notes": "The key leaked.", "team": "Infra"]) { $1 })
    }
    fake.add("snooze_ticket", result: ["content": [["type": "text", "text": "Snoozed."]]])
    fake.add("close_ticket") { ["closed": $0["key"] ?? .null] }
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
    fake.add("list_tickets") { args in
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
  func signin(_ flags: String...) throws -> CommandResult {
    try sbd.run(["ext", "signin", Self.id] + flags, timeout: 60)
  }

  /// Signs in through the browser stub, and fails the test when that doesn't work.
  func signIn() throws {
    let r = try signin("--json")
    try #require(r.status == 0, "\(text(r))\n\(log)")
  }

  /// Begins a sign-in without waiting for its end, as the app does.
  func beginSignIn() throws -> SignInStart {
    try sbd.client.call("extension-signin", ["id": .string(Self.id)], as: SignInStart.self, timeout: 60)
  }

  func waitForSignIn(_ attempt: String) throws -> JSON {
    try sbd.client.call(
      "extension-signin-wait", ["id": .string(Self.id), "attempt": .string(attempt)], timeout: 60)
  }

  var log: String { (try? String(contentsOfFile: sbd.home.log, encoding: .utf8)) ?? "" }

  func state() throws -> SourceDescriptor.State? { try infos().first { $0.id == Self.id }?.state }

  /// The extension's `signIn` in `sb ext --json`.
  func progress() throws -> SignInProgress? {
    let info = JSON.parse(try sbd.sb("ext", "--json"))?.array?.first { $0["id"]?.string == Self.id }
    return try info?["signIn"].map { try JSONCoding.convert($0, to: SignInProgress.self) }
  }

  static let service = "switchboard-ext-\(id)"

  /// The accounts of the extension's Keychain items.
  var accounts: [String] { keychain.accounts(service: Self.service) }

  /// The sign-in that the Keychain holds for `fake`.
  var record: MCPOAuth.Record? {
    keychain.value(account: "oauth:http:127.0.0.1:\(fake.url.port ?? 0)", service: Self.service)
      .flatMap(MCPOAuth.Record.decode)
  }

  var itemsFile: String { "\(folder)/items.json" }

  /// The arguments of each call of the tool, oldest first.
  func calls(_ tool: String) -> [JSON] {
    fake.calls.filter { $0["name"]?.string == tool }.compactMap { $0["arguments"] }
  }

  var folder: String { "\(sbd.home.extensions)/\(Self.id)" }
}
