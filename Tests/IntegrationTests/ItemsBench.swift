import Foundation
import SwitchboardCore
import Testing

/// A private sbd for one test whose `extensions.fixture` names a file, and a checkout of acme/ledger in `repoRoots`.
/// It holds the repos, whose deinit deletes the checkout and the file.
final class ItemsBench {
  static let repository = "acme/ledger"
  static let url = "https://example.com/SEC-12"
  static let branch = "robin/fixture-sec-12-rotate-the-key"
  /// The gate file that holds a start after its checks and before it makes the session.
  static let sessionGate = "hold-items-session"

  /// SEC-12 is only in the view `mine`, SEC-13 is in every view and has no repo, Ana holds SEC-14, and the user
  /// holds SEC-15.
  static let items: [JSON] = [
    item("SEC-12", "Rotate the key", ["views": ["mine"], "fields": [["label": "Team", "value": "Infra"]]]),
    ["id": "SEC-13", "title": "Audit the logs"],
    item("SEC-14", "Close the port", ["holder": ["name": "Ana", "since": "2026-12-01T10:00:00Z", "isYou": false]]),
    item("SEC-15", "Renew the cert", ["holder": ["name": "Robin", "since": "2026-12-01T10:00:00Z", "isYou": true]]),
  ]

  /// An item of acme/ledger with a URL and a body.
  static func item(_ id: String, _ title: String, _ extra: [String: JSON] = [:]) -> JSON {
    let plain: [String: JSON] = [
      "id": .string(id), "title": .string(title), "url": .string("https://example.com/\(id)"),
      "repo": .string(repository), "body": "The key leaked.",
    ]
    return .object(plain.merging(extra) { $1 })
  }

  static func fixture(_ items: [JSON]) -> String {
    let file: JSON = [
      "views": [["id": "open", "title": "Open"], ["id": "mine", "title": "Mine"]],
      "actions": [["id": "snooze", "title": "Snooze", "confirm": "Snooze this item?"]], "items": .array(items),
    ]
    return file.text
  }

  let repos: Repos
  let repo: String
  /// The path of the fixture file.
  let file: String
  let sbd: Instance

  init(
    items: [JSON] = ItemsBench.items, accounts: [String] = [], codexAccounts: [String] = [],
    config extra: [String: JSON] = [:], besideApp: Bool = false
  ) throws {
    repos = try Repos()
    repo = try repos.make(Self.repository)
    // Without a pushed main, the first commit counts as unpushed and sbd refuses to remove the worktree.
    try Repos.git(repo, "update-ref", "refs/remotes/origin/main", "main")
    file = "\(repos.root)/items.json"
    // sbd reads the file when it starts.
    try Self.fixture(items).write(toFile: file, atomically: true, encoding: .utf8)
    let config: [String: JSON] = [
      "extensions": ["fixture": .string(file)], "repoRoots": [.string(repos.root)], "branchPrefix": "robin/",
      "issues": ["presets": [["name": "plain", "prompt": "{title}\n\n{url}\n\n{body}"]]],
    ]
    sbd = try Instance(
      accounts: accounts, codexAccounts: codexAccounts, inheriting: accounts.isEmpty ? .scratch : .unset,
      config: config.merging(extra) { $1 }, besideApp: besideApp)
  }

  // MARK: Reading

  /// What `sb items <args> --json` prints for a list.
  func list(_ args: String...) throws -> WorkItemList {
    try decode(WorkItemList.self, sbd.sb(["items"] + args + ["--json"]))
  }

  func refresh() throws -> WorkItemList { try list("fixture", "--view", "mine", "--refresh") }

  /// Replaces the file's items and makes sbd read them.
  func replaceItems(_ items: [JSON]) throws {
    try Self.fixture(items).write(toFile: file, atomically: true, encoding: .utf8)
    try #require(try refresh().error == nil)
  }

  /// Gives SEC-12 a title that no session's branch holds. Only sbd's check of its sessions can then refuse a second
  /// start, because the second start's branch and worktree are free.
  func renameTheItem() throws { try replaceItems([Self.item("SEC-12", "Renamed since the start")]) }

  // MARK: Starting

  func startCommand(_ id: String = "SEC-12", _ extra: [String] = []) -> [String] {
    ["items", "start", "fixture", id] + extra + ["--json"]
  }

  func tryStart(_ id: String = "SEC-12", _ extra: String...) throws -> CommandResult {
    try sbd.run(startCommand(id, extra))
  }

  /// The session of a start that must make one.
  func start(_ id: String = "SEC-12", _ extra: String...) throws -> SessionSummary {
    try started(try sbd.run(startCommand(id, extra)))
  }

  /// The session that a start printed.
  func started(_ r: CommandResult) throws -> SessionSummary {
    try #require(r.status == 0, "\(text(r))")
    return try #require(try decode(ItemStart.self, r.stdout).started, "\(text(r))")
  }

  // MARK: What a start leaves

  func traces() throws -> StartTraces { try sbd.startTraces(in: repo) }

  func expectNoTrace<T>(sourceLocation: SourceLocation = #_sourceLocation, _ body: () throws -> T) throws -> T {
    try sbd.expectNoTrace(in: repo, sourceLocation: sourceLocation, body)
  }
}

/// Everything that a start makes. A refused start leaves the traces equal.
struct StartTraces: Equatable {
  var sessions: [String]
  /// The item of each session that has one.
  var items: [WorkItemRef]
  var branches: String
  var worktrees: String
  /// Every path below the folder of sbd's worktrees.
  var folders: [String]
}

extension Instance {
  func startTraces(in repo: String) throws -> StartTraces {
    let sessions = try ls(self)
    return StartTraces(
      sessions: sessions.map(\.id).sorted(), items: sessions.compactMap { $0.item?.value },
      branches: try Repos.git(repo, "for-each-ref", "--format=%(refname)", "refs/heads"),
      worktrees: try Repos.git(repo, "worktree", "list", "--porcelain"),
      folders: (FileManager.default.subpaths(atPath: "\(home.path)/worktrees") ?? []).sorted())
  }

  /// Runs `body` and expects that it leaves no session, branch of `repo`, worktree, or folder.
  func expectNoTrace<T>(
    in repo: String, sourceLocation: SourceLocation = #_sourceLocation, _ body: () throws -> T
  ) throws -> T {
    let before = try startTraces(in: repo)
    let result = try body()
    #expect(try startTraces(in: repo) == before, sourceLocation: sourceLocation)
    return result
  }
}
