import Foundation
import SwitchboardCore
import Testing

/// A private sbd, a `FakeMCP` with a made-up tracker's tools, a manifest for them, and a checkout of acme/ledger. The
/// tracker's ids, tools, and names are invented.
final class ExtensionBench {
  static let id = "acme.tickets"
  static let key = "tok_FAKE_ticket_7d21"

  let fake: FakeMCP
  let keychain: FakeKeychain
  let repos: Repos
  let repo: String
  let sbd: Instance
  /// The manifest file that `add` installs.
  let file: String

  /// `rows` are what `list_tickets` answers, a page at a time when the call has `skip` and `take`.
  init(rows: [JSON] = ExtensionBench.rows, besideApp: Bool = false) throws {
    fake = try FakeMCP()
    repos = try Repos()
    repo = try repos.make("acme/ledger")
    try Repos.git(repo, "update-ref", "refs/remotes/origin/main", "main")
    keychain = try FakeKeychain(in: repos.root)
    file = "\(repos.root)/tickets.json"
    sbd = try Instance(
      config: [
        "extensions": ["allowLoopback": true, "security": .string(keychain.path)],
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

  /// The arguments of each call of the tool, oldest first.
  func calls(_ tool: String) -> [JSON] {
    fake.calls.filter { $0["name"]?.string == tool }.compactMap { $0["arguments"] }
  }

  var folder: String { "\(sbd.home.extensions)/\(Self.id)" }
}
