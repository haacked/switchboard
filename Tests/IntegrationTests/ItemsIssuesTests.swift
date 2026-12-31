import Foundation
import SwitchboardCore
import Testing

private let ledger = "acme/ledger"
private let ledgerWeb = "acme/ledger-web"

/// An issue of acme/ledger that was updated on the day `day` of November 2026.
private func fakeIssue(
  _ number: Int, _ title: String, in repo: String = ledger, day: Int, labels: [String] = [], assignees: [String] = [],
  author: String? = "robin-k"
) -> FakeGitHub.FakeIssue {
  FakeGitHub.FakeIssue(
    repo: repo, number: number, title: title, body: "Totals show USD.", labels: labels, assignees: assignees,
    author: author, updatedAt: String(format: "2026-11-%02dT10:00:00Z", day))
}

/// A private sbd for one test whose GitHub poller asks a fake, and a checkout of acme/ledger in `repoRoots`. No poll
/// runs unless a test asks. It holds the fake, whose deinit closes its socket, and the repos, whose deinit deletes the
/// checkout.
private final class IssuesBench {
  /// An issue under its section, as `sb` lists it.
  struct Row: Equatable {
    var section: String?
    var id: String

    init(_ section: String?, _ id: String) {
      self.section = section
      self.id = id
    }
  }

  let github: FakeGitHub
  let repos: Repos
  let repo: String
  let sbd: Instance

  init(_ issues: [FakeGitHub.FakeIssue], backlog: [String] = [], config extra: [String: JSON] = [:]) throws {
    github = try FakeGitHub()
    repos = try Repos()
    repo = try repos.make(ledger)
    let team = IssueTeam(labels: ["team/billing"], people: ["ana-m"], backlog: backlog)
    let presets: JSON = [
      ["name": "plain", "prompt": "{title}\n\n{url}\n\n{body}"], ["name": "brief", "prompt": "Be brief.\n\n{body}"],
    ]
    sbd = try Instance(
      config: Instance.gitHubConfig(github).merging([
        "issues": ["team": try JSON(encoding: team), "presets": presets], "repoRoots": [.string(repos.root)],
        "branchPrefix": "robin/",
      ]) { $1 }.merging(extra) { $1 })
    for issue in issues { github.put(issue) }
    for repo in Set(issues.map(\.repo)).sorted() { try sbd.sb("issues", "source", "add", repo) }
    let polled = try sbd.poll(all: true)
    try #require(polled["issuesError"] == nil, "\(polled)")
  }

  func items(_ args: String...) throws -> WorkItemList {
    try decode(WorkItemList.self, sbd.sb(["items", "issues"] + args + ["--json"]))
  }

  /// The rows of the view, or of the first one.
  func rows(view: String? = nil) throws -> [Row] {
    let list = try view.map { try items("--view", $0) } ?? items()
    return list.items.map { Row($0.section, $0.id) }
  }

  /// The rows of the text that `sb issues` prints with `flags`. Its headings start at the margin, and its issues don't.
  func printed(_ flags: String...) throws -> [Row] {
    var section = ""
    var rows: [Row] = []
    for line in try sbd.sb(["issues"] + flags).split(separator: "\n") {
      if line.hasPrefix("  ") {
        rows.append(Row(section, String(line.dropFirst(2).prefix { $0 != " " })))
      } else {
        section = line.prefix { $0 != "(" }.trimmingCharacters(in: .whitespaces)
      }
    }
    return rows
  }
}

/// `sb items` over Issues, against what `sb issues` does.
@Suite(.blocking(timeLimit: .seconds(240))) struct ItemsIssuesTests {
  @Test func itemsListsWhatSbIssuesListsInEachView() throws {
    let b = try IssuesBench(
      [
        fakeIssue(4312, "Invoice PDF currency", day: 1, assignees: ["robin-k"]),
        fakeIssue(4313, "Export times out", day: 9, assignees: ["robin-k"]),
        fakeIssue(4400, "Totals round twice", in: ledgerWeb, day: 2, labels: ["team/billing"]),
        fakeIssue(4500, "Refund webhook retries", day: 3, assignees: ["ana-m"]),
        fakeIssue(4600, "Typo on the pricing page", day: 4, assignees: ["zed-q"]),
        fakeIssue(4700, "Card fees", day: 5, labels: ["team/billing", "icebox"]),
        fakeIssue(4800, "Old export bug", day: 6, labels: ["icebox"], assignees: ["robin-k"]),
        fakeIssue(4900, "Sort the ledger", day: 7), fakeIssue(4950, "Dark mode", day: 8),
        fakeIssue(4990, "Not mine", day: 10),
      ], backlog: ["icebox"])
    _ = try b.sbd.client.call("issues-dismiss", ["issue": "acme/ledger#4990"])
    let set = try b.sbd.session(in: ledger, branch: "robin/sort-work")
    try b.sbd.sb("issue", set.id, "acme/ledger#4900")
    let onBranch = try b.sbd.session(in: ledger, branch: "robin/4950-dark-mode", folder: "ledger-2")
    // sbd reads the checkout's repository after the session starts. Until then the branch names no issue.
    try b.sbd.waitFor(onBranch.id, "its repository") { $0.repository != nil }

    let all = try b.rows()
    #expect(
      all == [
        .init("Assigned to me", "acme/ledger#4313"), .init("Assigned to me", "acme/ledger#4312"),
        .init("Team unassigned", "acme/ledger-web#4400"), .init("Team assigned to others", "acme/ledger#4500"),
        .init("Other", "acme/ledger#4600"), .init("Being worked on", "acme/ledger#4950"),
        .init("Being worked on", "acme/ledger#4900"), .init("Backlog", "acme/ledger#4800"),
        .init("Backlog", "acme/ledger#4700"),
      ])
    #expect(try all == b.printed())
    #expect(try b.rows(view: "mine") == b.printed("--mine"))
    #expect(try b.rows(view: "no-backlog") == b.printed("--no-backlog"))
    #expect(try b.rows(view: "team") == all.filter { $0.section != "Other" })

    let listed = try decode(IssueList.self, b.sbd.sb("issues", "--json"))
    let sessions: [String: String] = try b.items().items.reduce(into: [:]) { $0[$1.id] = $1.session }
    let tabSessions: [String: String] = listed.issues.reduce(into: [:]) { $0[$1.issue.ref] = $1.session }
    #expect(sessions == ["acme/ledger#4900": set.id, "acme/ledger#4950": onBranch.id])
    #expect(sessions == tabSessions)

    let source = try #require(try decode([SourceDescriptor].self, b.sbd.sb("items", "--json")).first)
    #expect(source.actions.map(\.id) == ["dismiss", "follow-up"])
    #expect(source.count == 3)
    #expect(source.count == listed.count(shows: { _ in true }))
  }

  @Test func aRefreshReadsANewIssue() throws {
    let b = try IssuesBench([fakeIssue(4312, "Invoice PDF currency", day: 1)])
    // A later poll reads only the issues that changed since the last one.
    var new = fakeIssue(4313, "Export times out", day: 2)
    new.updatedAt = "2099-01-01T00:00:00Z"
    b.github.put(new)

    #expect(try b.items().items.map(\.id) == ["acme/ledger#4312"])
    #expect(try b.items("--refresh").items.map(\.id) == ["acme/ledger#4313", "acme/ledger#4312"])
    #expect(try b.items().items.map(\.id) == ["acme/ledger#4313", "acme/ledger#4312"])
  }

  // MARK: Start

  /// What a start makes, without the ids and the paths that differ between two instances.
  private struct Started: Equatable {
    var branch: String?
    var name: String
    var project: String?
    var prompt: String
    var issues: [SessionIssue]?
    var links: [String]
    var mode: String?
    var hasClaudeArgs: Bool
    var hasItem: Bool
    /// Whether the worktree is of the folder that `--path` names.
    var isInTheChosenRepo: Bool
  }

  /// Starts 4312 by `author` on its own sbd with `command`, which makes a session with every option.
  private func started(author: String?, _ command: [String], id: (JSON) -> JSON?) throws -> Started {
    let b = try IssuesBench(
      [fakeIssue(4312, "Invoice PDF currency", day: 1, author: author)],
      config: ["autoMode": true, "claudeArgs": ["--verbose"]])
    _ = try addGroup(b.sbd, "Flags")
    let folder = try b.repos.make(ledger, at: "\(b.repos.root)/elsewhere/books")
    let options = ["--preset", "brief", "--project", "Flags", "--path", folder, "--json"]

    let answer = try parse(b.sbd.run(command + ["acme/ledger#4312"] + options))

    let made = try #require(id(answer)?.string, "\(answer.text)")
    let s = try b.sbd.waitFor(made, "the first reply", timeout: 30) { $0.lastReply != nil }
    #expect(try ls(b.sbd).map(\.id) == [made])
    return Started(
      branch: s.branch, name: s.name, project: s.groupName, prompt: try b.sbd.firstPrompt(s), issues: s.issues,
      links: (s.links ?? []).map { "\($0.title) \($0.url)" }, mode: try b.sbd.launchMode(s),
      hasClaudeArgs: try b.sbd.launch(s).contains("--verbose"), hasItem: s.item != nil,
      isInTheChosenRepo: s.cwd.hasSuffix("/worktrees/books/robin/4312-invoice-pdf-currency"))
  }

  @Test(arguments: [("ana-m", "auto"), ("zed-q", "default"), (nil, "default")] as [(String?, String)])
  func itemsStartMakesTheSessionThatIssuesStartMakes(_ author: String?, _ mode: String) throws {
    let native = try started(author: author, ["issues", "start"]) { $0["id"] }
    let item = try started(author: author, ["items", "start", "issues"]) { $0["started"]?["id"] }

    #expect(item == native)
    #expect(item.branch == "robin/4312-invoice-pdf-currency")
    #expect(item.issues?.map(\.number) == [4312])
    #expect(item.project == "Flags")
    #expect(item.prompt.contains("Be brief."), "\(item.prompt)")
    #expect(item.mode == mode)
    #expect(item.hasClaudeArgs == (mode == "auto"), "a session in manual mode launches without claudeArgs")
    #expect(!item.hasItem && item.isInTheChosenRepo)
  }

  /// The session on 4312 has another branch than a start would make, in another checkout. Only sbd's check of its
  /// sessions can refuse that start.
  @Test func aStartThatCannotRunIsRefusedAndStartsNothing() throws {
    let b = try IssuesBench([
      fakeIssue(4312, "Invoice PDF currency", day: 1), fakeIssue(4500, "Refund webhook retries", day: 2),
      fakeIssue(4400, "Totals round twice", in: ledgerWeb, day: 3),
    ])
    let worker = try b.sbd.session(in: ledger, branch: "robin/4312-other-work")
    try b.sbd.waitFor(worker.id, "its repository") { $0.repository != nil }
    let taken = "robin/4500-refund-webhook-retries"
    try Repos.git(b.repo, "branch", taken)

    let second = try b.sbd.run("items", "start", "issues", "acme/ledger#4312", "--json")
    #expect(second.status != 0, "\(text(second))")
    #expect(second.stderr.contains(worker.id), "\(text(second))")

    for (id, refusal) in [
      ("acme/ledger#4500", "branch \(taken) or its worktree exists"),
      ("acme/ledger-web#4400", "\(Followup.missingCheckout) acme/ledger-web"),
    ] {
      let item = try b.sbd.run("items", "start", "issues", id, "--json")
      let native = try b.sbd.run("issues", "start", id, "--json")

      #expect(item.status != 0 && native.status != 0, "\(id): \(text(item)), \(text(native))")
      #expect(item.stderr.contains(refusal), "\(id): \(text(item))")
      #expect(item.stderr == native.stderr, "\(id)")
    }
    #expect(try ls(b.sbd).map(\.id) == [worker.id])
  }

  /// This Mac has a checkout of the issue's repository, so a start that dropped its host would go through here.
  @Test func anIssueStartsOnNoHost() throws {
    let b = try IssuesBench(
      [fakeIssue(4312, "Invoice PDF currency", day: 1)],
      config: Instance.hostsConfig(["mini": Instance.remoteHost(Instance.boxDestination)]))

    let r = try b.sbd.expectNoTrace(in: b.repo) {
      try b.sbd.run("items", "start", "issues", "acme/ledger#4312", "--host", "mini", "--json")
    }

    #expect(r.status != 0, "\(text(r))")
    #expect(r.stderr.contains("only on this Mac"), "\(text(r))")
  }
}
