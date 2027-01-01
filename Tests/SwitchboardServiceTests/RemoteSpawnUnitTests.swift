import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

// `spawn` and `new` with a host, a remote parent, or `local`, run in process against the bench's host mini.

private func run(_ script: String, in folder: String) throws -> String {
  let p = gitShell(script, in: folder)
  let out = Pipe()
  p.standardOutput = out
  p.standardError = FileHandle.nullDevice
  try p.run()
  let data = out.fileHandleForReading.readDataToEndOfFile()
  p.waitUntilExit()
  guard p.terminationStatus == 0 else { throw APIError("\(script) exited with \(p.terminationStatus)") }
  return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// A checkout on branch main with one commit, whose origin is github.com/`repository`.
private func makeCheckout(_ path: String, _ repository: String) throws {
  try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
  _ = try run(
    "git init -q -b main . && git commit -q --allow-empty -m first"
      + " && \(addOfflineOrigin(repository))", in: path)
}

/// The checkouts that this Mac's config.json and mini's `repos` name. The Mac and mini name different checkouts
/// for the same `owner/name`, so a lookup in the wrong map lands in the wrong folder. The bench's box shares this
/// Mac's files, so every path here also exists on the box.
private struct Layout {
  let root: String
  var macN: String { "\(root)/mac/n" }
  var macTrees: String { "\(root)/trees" }
  var boxN: String { "\(root)/box/n" }
  var account: String { "\(root)/account" }

  init() throws {
    root = try makeShortTempFolder()
    try makeCheckout(macN, "o/n")
    try makeCheckout("\(root)/mac/widgets", "solo/widgets")
    try makeCheckout("\(root)/mac/nothere", "x/nothere")
    try makeCheckout("\(root)/roots/y/rootonly", "y/rootonly")
    try makeCheckout(boxN, "o/n")
    try makeCheckout("\(root)/box/acme-widgets", "acme/widgets")
    try makeCheckout("\(root)/box/other-widgets", "other/widgets")
    try FileManager.default.createDirectory(atPath: macTrees, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: account, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: URL(fileURLWithPath: "\(account)/.claude.json"))
  }

  func close() { try? FileManager.default.removeItem(atPath: root) }

  var hostRepos: JSON {
    [
      "o/n": .string(boxN), "acme/widgets": .string("\(root)/box/acme-widgets"),
      "other/widgets": .string("\(root)/box/other-widgets"), "t/tilde": "~/tilderepo",
    ]
  }

  /// A local session that a test starts by mistake runs no claude or tmux and makes its worktree in `macTrees`.
  var macConfig: [String: JSON] {
    [
      "claude": "/usr/bin/true", "tmux": "/usr/bin/true", "worktreeRoot": .string(macTrees),
      "repos": [
        "o/n": .string(macN), "solo/widgets": .string("\(root)/mac/widgets"),
        "x/nothere": .string("\(root)/mac/nothere"),
      ],
      "repoRoots": [.string("\(root)/roots")], "claudeConfigDirs": [.string(account)], "codexHomes": [],
      "sessionNames": ["enabled": false],
    ]
  }

  /// The folders under this Mac's worktree root.
  func macWorktrees() -> [String] { (try? FileManager.default.subpathsOfDirectory(atPath: macTrees)) ?? [] }
}

private func withSpawnBench(_ body: (Service, BoxFacts, Layout) throws -> Void) throws {
  let layout = try Layout()
  defer { layout.close() }
  try withReadyService(host: ["repos": layout.hostRepos], config: layout.macConfig) { _, service, facts in
    try body(service, facts, layout)
  }
}

private func spawnArgs(_ repository: String, _ branch: String, _ extra: [String: JSON] = [:]) -> JSON {
  .object(
    ["repository": .string(repository), "branch": .string(branch), "prompt": "hello"].merging(extra) { $1 })
}

/// A started session on mini with the id `box`.
private func addParentOnMini(_ service: Service, _ facts: BoxFacts) throws {
  let cwd = "\(facts.home)/work"
  try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
  var parent = Session(id: "box", name: "box", cwd: cwd, claudeSessionId: "u-box", created: 5)
  parent.host = "mini"
  parent.started = true
  service.queue.sync { service.entries["box"] = Service.Entry(session: parent) }
}

private func ids(_ service: Service) -> Set<String> { service.queue.sync { Set(service.entries.keys) } }

/// The folder of a worktree on `branch` of the checkout at `repo` under mini's worktree root, which is the host's
/// default `~/worktrees`.
private func boxWorktree(_ facts: BoxFacts, repo: String, _ branch: String) -> String {
  "\(real(facts.home))/worktrees/\((real(repo) as NSString).lastPathComponent)/\(branch)"
}

/// The text of the session's claude.sh on the box, with its conversation id replaced.
private func launcher(_ service: Service, _ facts: BoxFacts, _ id: String) throws -> String {
  let claudeSessionId = try #require(service.queue.sync { service.entries[id]?.session.claudeSessionId })
  let text = try String(contentsOfFile: "\(facts.home)/.sb/sessions/\(id)/claude.sh", encoding: .utf8)
  return text.replacingOccurrences(of: claudeSessionId, with: "<conversation>")
}

@Suite struct RemoteSpawnUnitTests {
  // MARK: The repository lookup on a host

  @Test(.timeLimit(.minutes(2)), arguments: ["o/n", "O/N", "n"])
  func aSpawnWithAHostStartsInAWorktreeOfTheCheckoutThatTheHostsReposName(repository: String) throws {
    try withSpawnBench { service, facts, layout in
      let s = try onLargeStack { try service.spawn(spawnArgs(repository, "b1", ["host": "mini"])) }

      #expect(s.host == "mini")
      #expect(s.repo.map(real) == real(layout.boxN))
      #expect(real(s.cwd) == boxWorktree(facts, repo: layout.boxN, "b1"))
      #expect(
        try run("git rev-parse --path-format=absolute --git-common-dir", in: s.cwd) == real("\(layout.boxN)/.git"))
      #expect(layout.macWorktrees().isEmpty, "\(layout.macWorktrees())")
    }
  }

  /// A checkout path in `repos` that starts with `~` names a folder under the host's home.
  @Test(.timeLimit(.minutes(2)))
  func aSpawnWithAHostExpandsATildeInTheHostsReposOnTheHost() throws {
    try withSpawnBench { service, facts, layout in
      try makeCheckout("\(facts.home)/tilderepo", "t/tilde")

      let s = try onLargeStack { try service.spawn(spawnArgs("t/tilde", "b1", ["host": "mini"])) }

      #expect(s.host == "mini")
      #expect(s.repo.map(real) == real("\(facts.home)/tilderepo"))
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func aSpawnWithAHostRefusesABareNameThatMatchesSeveralOfTheHostsRepos() throws {
    try withSpawnBench { service, _, layout in
      do {
        _ = try onLargeStack { try service.spawn(spawnArgs("widgets", "b1", ["host": "mini"])) }
        Issue.record("spawn picked one of two repositories named widgets")
      } catch {
        #expect("\(error)".contains("acme/widgets"), "\(error)")
        #expect("\(error)".contains("other/widgets"), "\(error)")
      }

      #expect(ids(service).isEmpty)
      #expect(layout.macWorktrees().isEmpty, "\(layout.macWorktrees())")
    }
  }

  /// A host looks repositories up in its own `repos` only, never in this Mac's `repos` or `repoRoots`.
  @Test(.timeLimit(.minutes(2)), arguments: ["nothere", "x/nothere", "rootonly", "y/rootonly"])
  func aSpawnWithAHostRefusesARepositoryThatOnlyThisMacKnows(repository: String) throws {
    try withSpawnBench { service, _, layout in
      #expect(throws: (any Error).self) {
        try onLargeStack { try service.spawn(spawnArgs(repository, "b1", ["host": "mini"])) }
      }

      #expect(ids(service).isEmpty)
      #expect(layout.macWorktrees().isEmpty, "\(layout.macWorktrees())")
    }
  }

  /// `<home>` stands for the box's home.
  @Test(.timeLimit(.minutes(2)), arguments: ["~/pathrepo", "~/pathrepo/sub", "<home>/pathrepo"])
  func aSpawnWithAHostResolvesAPathToItsCheckoutOnTheHost(path: String) throws {
    try withSpawnBench { service, facts, layout in
      try makeCheckout("\(facts.home)/pathrepo", "p/pathrepo")
      try FileManager.default.createDirectory(atPath: "\(facts.home)/pathrepo/sub", withIntermediateDirectories: true)
      let repository = path.replacingOccurrences(of: "<home>", with: facts.home)

      let s = try onLargeStack { try service.spawn(spawnArgs(repository, "b1", ["host": "mini"])) }

      #expect(s.host == "mini")
      #expect(s.repo.map(real) == real("\(facts.home)/pathrepo"))
      #expect(real(s.cwd) == boxWorktree(facts, repo: "\(facts.home)/pathrepo", "b1"))
      #expect(layout.macWorktrees().isEmpty, "\(layout.macWorktrees())")
    }
  }

  /// The branch check runs on the host's checkout. This Mac's checkout of o/n has no branch `taken`.
  @Test(.timeLimit(.minutes(2)))
  func aSpawnWithAHostRefusesABranchThatTheHostsCheckoutHas() throws {
    try withSpawnBench { service, _, layout in
      _ = try run("git branch taken", in: layout.boxN)

      do {
        _ = try onLargeStack { try service.spawn(spawnArgs("o/n", "taken", ["host": "mini"])) }
        Issue.record("spawn started a session on a branch that the host's checkout has")
      } catch {
        #expect("\(error)".contains("branch taken"), "\(error)")
      }

      #expect(ids(service).isEmpty)
      #expect(layout.macWorktrees().isEmpty, "\(layout.macWorktrees())")
    }
  }

  // MARK: Refusals before the host

  /// mini's link never connected, so a refusal that waited on the host would connect it and fail after 30 s.
  /// Without the host, each request succeeds on this Mac, whose config.json resolves o/n and the account.
  @Test(.timeLimit(.minutes(1)), arguments: ["followup", "after", "account"])
  func aSpawnWithAHostAndAFollowupAfterOrAccountFailsBeforeItTouchesTheHost(shape: String) throws {
    let layout = try Layout()
    defer { layout.close() }
    let hosts: [String: JSON] = [
      "mini": ["kind": "ssh", "destination": .string(LinkBench.destination), "repos": layout.hostRepos]
    ]
    let config = layout.macConfig.merging(["hostWaitSeconds": 30]) { $1 }
    try withHostService(hosts: hosts, config: config) { service, _ in
      let link = try #require(service.sites.link(.host("mini")))
      let before = link.status.state
      let extra: [String: JSON] =
        switch shape {
        case "followup": ["followup": true]
        case "after": ["followup": true, "after": "pr:12"]
        default: ["account": .string(layout.account)]
        }

      do {
        _ = try onLargeStack { try service.spawn(spawnArgs("o/n", "b1", extra.merging(["host": "mini"]) { $1 })) }
        Issue.record("spawn with a host took \(shape)")
      } catch {
        #expect(!(error is HostUnread), "\(error)")
        let text = "\(error)"
        let named = shape == "account" ? text.contains("account") : text.contains("after") || text.contains("follow")
        #expect(named, "\(error)")
      }

      #expect(link.status.state == before)
      #expect(ids(service).isEmpty)
      #expect(layout.macWorktrees().isEmpty, "\(layout.macWorktrees())")
    }
  }

  // MARK: The parent's host

  @Test(.timeLimit(.minutes(2)))
  func aSpawnWithAParentOnAHostAndNoHostStartsOnTheParentsHost() throws {
    try withSpawnBench { service, facts, layout in
      try addParentOnMini(service, facts)

      let s = try onLargeStack { try service.spawn(spawnArgs("o/n", "b1", ["parent": "box"])) }

      #expect(s.host == "mini")
      #expect(s.parent == "box")
      #expect(s.repo.map(real) == real(layout.boxN))
      #expect(real(s.cwd) == boxWorktree(facts, repo: layout.boxN, "b1"))
      #expect(layout.macWorktrees().isEmpty, "\(layout.macWorktrees())")
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func aSpawnWithLocalAndAParentOnAHostStartsOnThisMac() throws {
    try withSpawnBench { service, facts, layout in
      try addParentOnMini(service, facts)

      let s = try onLargeStack { try service.spawn(spawnArgs("o/n", "b1", ["parent": "box", "host": "local"])) }

      #expect(s.host == nil)
      #expect(s.parent == "box")
      #expect(s.repo.map(real) == real(layout.macN))
      #expect(real(s.cwd) == real("\(layout.macTrees)/n/b1"))
      #expect(service.queue.sync { service.entries[s.id]?.session.host } == nil)
    }
  }

  /// A session on a host runs under the host's login, so a child that takes its parent's host takes no account.
  @Test(.timeLimit(.minutes(2)))
  func aSpawnWithAParentOnAHostAndAnAccountFails() throws {
    try withSpawnBench { service, facts, layout in
      try addParentOnMini(service, facts)

      do {
        _ = try onLargeStack {
          try service.spawn(spawnArgs("o/n", "b1", ["parent": "box", "account": .string(layout.account)]))
        }
        Issue.record("spawn took an account for a session on mini")
      } catch {
        #expect("\(error)".contains("takes no account"), "\(error)")
      }

      #expect(ids(service) == ["box"])
      #expect(!FileManager.default.fileExists(atPath: "\(facts.home)/worktrees"))
    }
  }

  /// A follow-up starts on this Mac later, so it never takes its parent's host.
  @Test(.timeLimit(.minutes(2)))
  func aFollowupWithAParentOnAHostStaysOnThisMac() throws {
    try withSpawnBench { service, facts, _ in
      try addParentOnMini(service, facts)

      let s = try onLargeStack { try service.spawn(spawnArgs("o/n", "f1", ["parent": "box", "followup": true])) }

      #expect(s.host == nil)
      #expect(service.queue.sync { service.entries[s.id]?.session.host } == nil)
      #expect(!FileManager.default.fileExists(atPath: "\(facts.home)/worktrees"))
    }
  }

  /// A parent that sbd doesn't hold has no host to give.
  @Test(.timeLimit(.minutes(2)))
  func aSpawnWhoseParentSbdDoesNotHoldNeverStartsOnAHost() throws {
    try withSpawnBench { service, _, _ in
      let s = try? onLargeStack { try service.spawn(spawnArgs("o/n", "b1", ["parent": "gone"])) }

      #expect(s.map { $0.host == nil } ?? true, "\(String(describing: s))")
    }
  }

  // MARK: new

  /// What happens to the sessions on mini while git makes the worktree of a session whose parent is `build`.
  enum ParentChange: CaseIterable { case nameBecomesUnique, removedWithANamesakeOfItsId }

  /// `spawn` and `new` pick the host and the parent from one lookup of the name, so a change after it gives the
  /// session no other parent.
  @Test(.timeLimit(.minutes(2)), arguments: ["spawn", "new"], ParentChange.allCases)
  func aParentThatChangesWhileGitRunsIsNotLookedUpAgain(op: String, change: ParentChange) throws {
    try withSpawnBench { service, facts, layout in
      try addParentOnMini(service, facts)
      service.queue.sync {
        var twin = service.entries["box"]!.session
        twin.id = "twin"
        twin.name = change == .nameBecomesUnique ? "build" : "other"
        service.entries["twin"] = Service.Entry(session: twin)
        service.entries["box"]?.session.name = "build"
      }
      let (ran, gate) = ("\(layout.root)/ran", "\(layout.root)/gate")
      let hooks = "\(layout.root)/hooks"
      try FileManager.default.createDirectory(atPath: hooks, withIntermediateDirectories: true)
      try Data("#!/bin/sh\n: > '\(ran)'\nwhile [ ! -e '\(gate)' ]; do /bin/sleep 0.05; done\n".utf8)
        .write(to: URL(fileURLWithPath: "\(hooks)/post-checkout"))
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(hooks)/post-checkout")
      // The repo's own setting wins over a `core.hooksPath` in the user's Git configuration.
      _ = try run("git config core.hooksPath '\(hooks)'", in: layout.macN)
      Thread.detachNewThread {
        for _ in 0..<1200 where !FileManager.default.fileExists(atPath: ran) { usleep(50_000) }
        service.queue.sync {
          switch change {
          case .nameBecomesUnique: service.entries["twin"]?.session.name = "other"
          case .removedWithANamesakeOfItsId:
            service.entries["box"] = nil
            service.entries["twin"]?.session.name = "box"
          }
        }
        _ = FileManager.default.createFile(atPath: gate, contents: nil)
      }

      let s = try onLargeStack {
        op == "spawn"
          ? try service.spawn(spawnArgs("o/n", "b1", ["parent": "build", "host": "local"]))
          : try service.newSession(
            NewSession(path: layout.macN, branch: "b1", prompt: "hello", parent: "build", host: "local"))
      }

      #expect(FileManager.default.fileExists(atPath: ran), "git made the worktree without the hook")
      #expect(s.host == nil)
      #expect(s.parent == nil)
    }
  }

  /// A follow-up needs its parent, so `spawn` refuses a parent that it can't find before it looks for the checkout.
  @Test(.timeLimit(.minutes(2)))
  func aFollowupWhoseParentMatchesTwoSessionsIsRefusedBeforeTheCheckoutIsRead() throws {
    try withSpawnBench { service, facts, _ in
      try addParentOnMini(service, facts)
      service.queue.sync {
        for id in ["p1", "p2"] {
          var s = service.entries["box"]!.session
          s.id = id
          s.name = "build"
          service.entries[id] = Service.Entry(session: s)
        }
      }

      #expect {
        try onLargeStack { try service.spawn(spawnArgs("no/repo", "f1", ["parent": "build", "followup": true])) }
      } throws: { "\($0)".contains("build matches 2 sessions") }
      #expect(ids(service) == ["box", "p1", "p2"])
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func aFollowupWithAnExactParentThatIsGoneIsNotSavedUnderANamesake() throws {
    try withSpawnBench { service, facts, _ in
      try addParentOnMini(service, facts)
      service.queue.sync { service.entries["box"]?.session.name = "gone" }

      #expect(throws: APIError.self) {
        try service.addFollowup(["prompt": "p", "repository": "o/n", "parent": "gone"], exactParent: true)
      }
      #expect(ids(service) == ["box"])
    }
  }

  /// `sb new` expanded the folder on this Mac, so it is not a folder on the parent's host.
  @Test(.timeLimit(.minutes(2)))
  func newWithAParentOnAHostAndNoHostFailsAndMakesNoFolder() throws {
    try withSpawnBench { service, facts, layout in
      try addParentOnMini(service, facts)

      do {
        _ = try onLargeStack {
          try service.newSession(NewSession(path: layout.macN, branch: "b9", prompt: "hello", parent: "box"))
        }
        Issue.record("new started a session with a parent on mini and no host")
      } catch {
        #expect(
          "\(error)".contains("name --host mini or --host local: a folder typed on this Mac is not a folder on mini"),
          "\(error)")
      }

      #expect(ids(service) == ["box"])
      #expect(layout.macWorktrees().isEmpty, "\(layout.macWorktrees())")
      #expect(!FileManager.default.fileExists(atPath: "\(facts.home)/worktrees"))
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: [nil, "box"] as [String?])
  func newWithLocalStartsOnThisMacInTheFolderAsGiven(parent: String?) throws {
    try withSpawnBench { service, facts, layout in
      try addParentOnMini(service, facts)

      let s = try onLargeStack {
        try service.newSession(NewSession(path: layout.macN, prompt: "hello", parent: parent, host: "local"))
      }

      #expect(s.host == nil)
      #expect(real(s.cwd) == real(layout.macN))
      #expect(service.queue.sync { service.entries[s.id]?.session.host } == nil)
    }
  }

  // MARK: A `new` that names a repository

  @Test(.timeLimit(.minutes(2)), arguments: ["o/n", "O/N"])
  func newWithARepositoryStartsInTheFolderThatTheHostsReposName(repository: String) throws {
    try withSpawnBench { service, _, layout in
      let s = try onLargeStack {
        try service.newSession(NewSession(path: "", repository: repository, prompt: "hello", host: "mini"))
      }

      #expect(s.host == "mini")
      #expect(real(s.cwd) == real(layout.boxN))
    }
  }

  /// `repos` can name a folder inside a checkout that has no remote, and the session runs in that folder.
  @Test(.timeLimit(.minutes(2)), arguments: ["src/ledger/app", "~/src/ledger/app"])
  func newWithARepositoryRunsInTheFolderAsConfiguredBelowTheHostsHome(configured: String) throws {
    let repos: JSON = ["t/ledger": .string(configured)]
    try withReadyService(host: ["repos": repos], config: offlineConfig) { _, service, facts in
      let folder = "\(facts.home)/src/ledger/app"
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      _ = try run("git init -q -b main . && git commit -q --allow-empty -m first", in: "\(facts.home)/src/ledger")

      let s = try onLargeStack {
        try service.newSession(NewSession(path: "", repository: "t/ledger", prompt: "hello", host: "mini"))
      }

      #expect(real(s.cwd) == real(folder))
    }
  }

  /// A `new` with a repository that sbd refuses, and a part of the error.
  struct RefusedRepository: CustomTestStringConvertible, Sendable {
    var testDescription: String
    var path = ""
    var repository: String
    var host: String?
    var error: String
  }

  @Test(
    .timeLimit(.minutes(2)),
    arguments: [
      RefusedRepository(
        testDescription: "not in the host's repos", repository: "x/nothere", host: "mini", error: "have no x/nothere"),
      RefusedRepository(
        testDescription: "with a folder", path: "~/tilderepo", repository: "o/n", host: "mini", error: "not both"),
      RefusedRepository(
        testDescription: "on local", repository: "o/n", host: "local", error: "only a session on a host"),
      RefusedRepository(testDescription: "without a host", repository: "o/n", error: "only a session on a host"),
    ])
  func newRefusesARepositoryThatItCantResolveAndMakesNothing(_ row: RefusedRepository) throws {
    try withSpawnBench { service, facts, layout in
      let refused = refusal {
        try onLargeStack {
          try service.newSession(
            NewSession(path: row.path, repository: row.repository, branch: "b9", prompt: "hello", host: row.host))
        }
      }

      #expect(refused?.contains(row.error) == true, "\(refused ?? "new started a session")")
      #expect(ids(service).isEmpty)
      #expect(layout.macWorktrees().isEmpty, "\(layout.macWorktrees())")
      #expect(!FileManager.default.fileExists(atPath: "\(facts.home)/worktrees"))
    }
  }

  /// The app lists both keys, so each must lead to its own folder. Another case takes the first in sorted order.
  @Test(arguments: ["Acme/Ledger": "/main", "acme/ledger": "/release", "ACME/LEDGER": "/main", "Acme/Gone": nil])
  func aRepositoryResolvesToItsExactKeyBeforeOneInAnotherCase(repository: String, folder: String?) {
    let repos = ["acme/ledger": "/release", "Acme/Ledger": "/main", "Acme/Charts": "/charts"]

    #expect(Service.configuredCheckout(repository, in: repos) == folder)
  }

  // MARK: Parity

  /// `spawn --host mini` from this Mac and `spawn` with a parent on mini launch the same claude in the same
  /// worktree root, for each way to name the repository.
  @Test(.timeLimit(.minutes(3)), arguments: ["o/n", "n", "~/pathrepo"])
  func aSpawnWithAHostAndASpawnWithAParentOnThatHostLaunchTheSame(repository: String) throws {
    try withSpawnBench { service, facts, _ in
      try makeCheckout("\(facts.home)/pathrepo", "p/pathrepo")
      try addParentOnMini(service, facts)

      let named = try onLargeStack { try service.spawn(spawnArgs(repository, "p1", ["host": "mini"])) }
      let inherited = try onLargeStack { try service.spawn(spawnArgs(repository, "p2", ["parent": "box"])) }

      #expect(named.host == "mini")
      #expect(inherited.host == named.host)
      #expect(inherited.repo.map(real) == named.repo.map(real))
      #expect(
        (real(inherited.cwd) as NSString).deletingLastPathComponent
          == (real(named.cwd) as NSString).deletingLastPathComponent)
      #expect(try launcher(service, facts, inherited.id) == launcher(service, facts, named.id))
    }
  }
}
