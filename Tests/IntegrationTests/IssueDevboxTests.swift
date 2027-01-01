import Foundation
import SwitchboardCore
import Testing

private let running = Instance.coderWorkspace("running")
private let stopped = Instance.coderWorkspace("stopped", build: 2)
private let onDevbox = Instance.onDevbox
private let currency = "acme/ledger#4312"
private let retries = "acme/ledger#4500"
private let currencyBranch = "robin/4312-invoice-pdf-currency"

private func fakeIssue(
  _ number: Int, _ title: String, in repo: String = "acme/ledger", author: String = "robin-k",
  body: String = "Totals show USD."
) -> FakeGitHub.FakeIssue {
  FakeGitHub.FakeIssue(repo: repo, number: number, title: title, body: body, author: author)
}

/// A private sbd with the shared hogli host `devbox`, whose workspace the stubs list as `box`, and a GitHub poller that
/// asks a fake. The host's `repos` list acme/ledger at the box's `boxCheckout`. This Mac has a checkout of each issue's
/// repository, so a start that drops its host goes through here. ana-m is a teammate.
private final class IssueDevboxBench {
  let github: FakeGitHub
  let repos: Repos
  /// This Mac's checkout of acme/ledger.
  let repo: String
  let sbd: Instance

  /// `more` holds more hosts, and `settings` holds more keys of config.json. `prepare` runs before sbd starts. With
  /// `connecting`, the host's link is up when this returns. With `codex`, there is a Codex account.
  init(
    _ box: JSON?,
    _ issues: [FakeGitHub.FakeIssue] = [
      fakeIssue(4312, "Invoice PDF currency", author: "ana-m"),
      fakeIssue(4500, "Refund webhook retries", author: "zed-q"),
    ],
    presets: [JSON] = [["name": "brief", "prompt": "Be brief.\n\n{body}"]], hosts more: [String: JSON] = [:],
    config settings: [String: JSON] = [:], codex: Bool = false, connecting: Bool = true,
    prepare: (Instance) throws -> Void = { _ in }
  ) throws {
    github = try FakeGitHub()
    repos = try Repos()
    repo = try repos.make("acme/ledger")
    let config: [String: JSON] = [
      "issues": ["team": ["labels": [], "people": ["ana-m"]], "presets": .array(presets)],
      "repoRoots": [.string(repos.root)], "branchPrefix": "robin/",
    ]
    sbd = try Instance.remoteHogli(
      workspace: Instance.hogliWorkspace, box: box, host: ["repos": ["acme/ledger": "~/sb-box-repo"]], hosts: more,
      config: Instance.gitHubConfig(github).merging(config) { $1 }.merging(settings) { $1 },
      accounts: codex ? ["A"] : [], codexAccounts: codex ? [".codex-work"] : [], boxBin: true, startingSbd: false)
    try Repos.create(sbd.boxCheckout, origin: "https://github.com/acme/ledger.git")
    try prepare(sbd)
    try sbd.startSbd()
    for issue in issues { github.put(issue) }
    for name in Set(issues.map(\.repo)).sorted() {
      if name != "acme/ledger" { try repos.make(name) }
      try sbd.sb("issues", "source", "add", name)
    }
    let polled = try sbd.poll(all: true)
    try #require(polled["issuesError"] == nil, "\(polled)")
    if connecting { try sbd.connectHost(Instance.hogliHostName) }
  }

  /// The session of an `issues-start` that must make one.
  func started(_ issue: String, _ extra: [String: JSON]) throws -> SessionSummary {
    try sbd.client.call(
      "issues-start", extra.merging(["issue": .string(issue)]) { $1 }, as: SessionSummary.self, timeout: 90)
  }

  /// Sends `issues-start` and `items-start`, which sbd must both refuse for `reason`, and expects that they leave no
  /// session, and no branch or worktree on this Mac. It returns the errors.
  @discardableResult func expectRefused(
    _ issue: String, _ extra: [String: JSON] = onDevbox, for reason: String,
    sourceLocation: SourceLocation = #_sourceLocation
  ) throws -> [String] {
    let requests: [(op: String, args: [String: JSON])] = [
      ("issues-start", ["issue": .string(issue)]), ("items-start", ["source": "issues", "id": .string(issue)]),
    ]
    return try sbd.expectNoTrace(in: repo, sourceLocation: sourceLocation) {
      requests.map { op, args in
        let error = failure(sbd, op, args.merging(extra) { $1 }, timeout: 90)
        #expect(
          error != "no error" && error.contains(reason), "\(op) \(issue) \(JSON.object(extra).text): \(error)",
          sourceLocation: sourceLocation)
        return error
      }
    }
  }
}

/// A start of an issue on a host, with `issues-start` and with `items-start`. ExtensionDevboxTests covers the checks of
/// the devbox that every source shares. A test that only refuses sends all its requests to one sbd, because each start
/// of an sbd with a box takes seconds.
@Suite(.blocking(timeLimit: .seconds(300))) struct IssueDevboxTests {
  // MARK: A start on the devbox

  /// What a start makes, without the ids and the paths that differ between two instances.
  private struct Started: Equatable {
    var host: String?
    var branch: String?
    var name: String
    var project: String?
    var prompt: String
    var issues: [SessionIssue]?
    var mode: String?
    var hasItem: Bool
    var isInTheBoxesWorktree: Bool
  }

  /// Starts the teammate's issue and then the outsider's on one sbd with `command`.
  private func started(_ command: [String], id: (JSON) -> JSON?) throws -> [Started] {
    let b = try IssueDevboxBench(running, config: ["autoMode": true])
    _ = try addGroup(b.sbd, "Flags")
    let options = ["--preset", "brief", "--project", "Flags", "--host", Instance.hogliHostName, "--json"]

    return try [currency, retries].map { issue in
      let answer = try parse(b.sbd.run(command + [issue] + options))

      let made = try #require(id(answer)?.string, "\(answer.text)")
      let s = try b.sbd.waitFor(made, "the first reply", timeout: 30) { $0.lastReply != nil }
      return Started(
        host: s.host, branch: s.branch, name: s.name, project: s.groupName, prompt: try b.sbd.firstPrompt(s),
        issues: s.issues, mode: try b.sbd.launchMode(s), hasItem: s.item != nil,
        isInTheBoxesWorktree: real(s.cwd) == real(b.sbd.boxWorktree(s.branch ?? "")))
    }
  }

  /// The teammate's issue starts in the mode of `autoMode`, and the outsider's in manual mode.
  @Test func bothCommandsMakeTheSameSessionOnTheDevbox() throws {
    let native = try started(["issues", "start"]) { $0["id"] }
    let items = try started(["items", "start", "issues"]) { $0["started"]?["id"] }

    #expect(items == native)
    #expect(native.map(\.host) == [Instance.hogliHostName, Instance.hogliHostName])
    #expect(native.map(\.branch) == [currencyBranch, "robin/4500-refund-webhook-retries"])
    #expect(native.map { $0.issues?.map(\.number) } == [[4312], [4500]])
    #expect(native.map(\.mode) == ["auto", "default"])
    for s in native {
      #expect(s.project == "Flags")
      #expect(s.prompt.contains("Be brief."), "\(s.prompt)")
      #expect(!s.hasItem && s.isInTheBoxesWorktree)
    }
  }

  /// The devbox's checkout decides whether the branch is free, and this Mac's doesn't.
  @Test func aBranchAFolderOrASessionOnTheDevboxRefusesTheStart() throws {
    let b = try IssueDevboxBench(running)
    let folder = b.sbd.boxWorktree(currencyBranch)
    try Repos.git(b.repo, "branch", currencyBranch)

    try Repos.git(b.sbd.boxCheckout, "branch", currencyBranch)
    try b.expectRefused(currency, for: "branch \(currencyBranch) or its worktree exists")
    try Repos.git(b.sbd.boxCheckout, "branch", "-D", currencyBranch)
    try Repos.git(b.sbd.boxCheckout, "branch", "robin")
    try b.expectRefused(currency, for: "git can't make the branch \(currencyBranch)")
    try Repos.git(b.sbd.boxCheckout, "branch", "-D", "robin")
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    try b.expectRefused(currency, for: "branch \(currencyBranch) or its worktree exists")
    try FileManager.default.removeItem(atPath: folder)

    let s = try b.started(currency, onDevbox)
    #expect(s.host == Instance.hogliHostName)
    #expect(s.branch == currencyBranch)

    // Now only sbd's check of its sessions can name the session.
    for target in [[:], ["host": "local"], onDevbox] {
      try b.expectRefused(currency, target, for: s.id)
    }
  }

  /// The first start has no session yet, so only the issue's slot can refuse the second one.
  @Test func aSecondStartWhileTheFirstChecksTheDevboxIsRefused() throws {
    let b = try IssueDevboxBench(running) { try $0.installBoxGit() }
    try b.sbd.holdBoxGit("remote -v")
    defer { try? b.sbd.releaseBoxGit() }
    let first = BackgroundCall(
      b.sbd, "issues-start", onDevbox.merging(["issue": .string(currency)]) { $1 })
    try b.sbd.waitFor("the check of the checkout's remote", timeout: 30) { b.sbd.boxGitHeld }

    let second = failure(b.sbd, "issues-start", ["issue": .string(currency), "host": "local"], timeout: 90)

    #expect(second.contains("a start of this issue is already in flight"), "\(second)")
    try b.sbd.releaseBoxGit()
    let answer = try #require(first.wait(60))
    #expect(answer.hasPrefix("ok"), "\(answer)")
    #expect(try ls(b.sbd).map(\.host) == [Instance.hogliHostName])
  }

  // MARK: The box doesn't run

  /// The refused start asks hogli to start the box, so the same request goes through once the box runs.
  @Test func aStoppedBoxStartsAndTheNextRequestStartsTheSession() throws {
    let b = try IssueDevboxBench(stopped, connecting: false)

    let error = failure(
      b.sbd, "issues-start", onDevbox.merging(["issue": .string(currency)]) { $1 }, timeout: 90)
    #expect(error.contains("\(Instance.hogliWorkspace) is starting"), "\(error)")
    try b.sbd.waitForLink(Instance.hogliHostName, .connected)
    #expect(try ls(b.sbd).isEmpty, "sbd started the session once the box ran")

    let s = try b.started(currency, onDevbox)

    #expect(s.host == Instance.hogliHostName)
    #expect(b.sbd.hogliLog().count == 1)
  }

  /// Every check that needs no answer from the devbox runs before the check that starts the box. The last start is the
  /// control, which starts the box.
  @Test func aStartThatNoAnswerOfTheBoxCanSaveStartsNoBox() throws {
    let body = String(repeating: "x", count: 1_000)
    let naming = { (bytes: Int) in JSON.string(String(repeating: "{body}", count: bytes / body.count + 1)) }
    let b = try IssueDevboxBench(
      stopped,
      [
        fakeIssue(4312, "Invoice PDF currency"), fakeIssue(4500, "Refund webhook retries", body: body),
        fakeIssue(4600, "No checkout on the devbox", in: "acme/unlisted"),
      ],
      presets: [
        ["name": "brief", "prompt": "Be brief.\n\n{body}"],
        ["name": "hostLong", "prompt": naming(WorkItems.maxHostPrompt)],
        ["name": "macLong", "prompt": naming(WorkItems.maxPrompt)],
      ],
      hosts: ["boxes": Instance.perSessionHost()], codex: true, connecting: false)
    let project = try b.sbd.codexProject()
    let worker = try b.sbd.session(in: "acme/ledger", branch: "robin/4312-other-work")
    // sbd reads the checkout's repository after the session starts. Until then the branch names no issue.
    try b.sbd.waitFor(worker.id, "its repository") { $0.repository != nil }

    let targets: [(args: [String: JSON], reason: String)] = [
      (["host": "nowhere"], "no host named nowhere"), (["host": 7], "the name of a host"),
      (["host": "boxes"], "makes a new devbox for each session"),
      (onDevbox.merging(["path": .string(b.repo)]) { $1 }, "takes no folder"),
      (onDevbox.merging(["group": .string(project.id)]) { $1 }, project.name),
      (onDevbox.merging(["preset": "hostLong"]) { $1 }, "at most \(WorkItems.maxHostPrompt)"),
      (["preset": "macLong"], "at most \(WorkItems.maxPrompt)"),
    ]
    for (args, reason) in targets { try b.expectRefused(retries, args, for: reason) }
    // The app offers Clone and Choose Folder for this text, and both work on this Mac only.
    for error in try b.expectRefused("acme/unlisted#4600", for: "have no acme/unlisted") {
      #expect(!error.contains(Followup.missingCheckout), "\(error)")
    }
    try b.expectRefused(currency, for: worker.id)
    // git can't read this folder, so sbd can't tell which repository's issue 4600 the session names.
    let broken = "\(b.sbd.home.path)/broken"
    try FileManager.default.createDirectory(atPath: broken, withIntermediateDirectories: true)
    try "gitdir: /nowhere\n".write(toFile: "\(broken)/.git", atomically: true, encoding: .utf8)
    let unread = try b.sbd.client.call("new", ["path": .string(broken), "name": "unread"], as: SessionSummary.self)
    _ = try b.sbd.client.call("issue", ["session": .string(unread.id), "issue": "#4600"])
    try b.expectRefused("acme/unlisted#4600", for: unread.id)
    #expect(try b.started("acme/unlisted#4600", ["host": "local"]).host == nil)
    // sbd read this folder and found no repository, so the session's issue 4500 is not the one of acme/ledger. The
    // control below still reaches the box.
    let plain = try b.sbd.new(name: "plain")
    _ = try b.sbd.client.call("issue", ["session": .string(plain.id), "issue": "#4500"])
    try b.sbd.waitFor(plain.id, "sbd's read of the folder") { $0.repositoryRead == true && $0.repository == nil }
    // Two sessions on this Mac can work on one issue.
    #expect(try b.started(currency, ["host": "local"]).host == nil)

    try b.sbd.passBoxTicks()
    #expect(b.sbd.hogliLog().isEmpty)
    #expect(b.sbd.coderStatus(Instance.hogliWorkspace) == "stopped")
    let control = failure(
      b.sbd, "issues-start", onDevbox.merging(["issue": .string(retries)]) { $1 }, timeout: 90)
    #expect(control.contains("is starting"), "\(control)")
    try b.sbd.waitForHogliRuns(1)
  }

  // MARK: The box gives no answer

  /// Claude may run with the issue's prompt, so sbd keeps the session.
  @Test func aLostAnswerToClaudesStartNamesTheNewSession() throws {
    let b = try IssueDevboxBench(running) { try $0.installBoxTmuxGates() }
    b.sbd.hold("lose-claude")

    let error = failure(
      b.sbd, "issues-start", onDevbox.merging(["issue": .string(currency)]) { $1 }, timeout: 90)

    #expect(
      !FileManager.default.fileExists(atPath: b.sbd.gate("lose-claude")),
      "no start of a Claude pane reached the box's tmux")
    let sessions = try ls(b.sbd)
    let s = try #require(sessions.first)
    #expect(sessions.count == 1)
    #expect(s.issues?.map(\.number) == [4312])
    #expect(error.contains(WorkItems.unansweredStart), "\(error)")
    #expect(error.contains(s.id), "\(error)")
  }

  /// The box answered that no pane started, so the error doesn't ask the user to check for a claude.
  @Test func aRefusedStartOfClaudeNamesTheNewSession() throws {
    let b = try IssueDevboxBench(running) { try $0.installBoxTmuxGates() }
    b.sbd.hold("refuse-claude")

    let error = failure(
      b.sbd, "issues-start", onDevbox.merging(["issue": .string(currency)]) { $1 }, timeout: 90)

    let s = try #require(try ls(b.sbd).first)
    #expect(error.contains(s.id), "\(error)")
    #expect(error.contains(WorkItems.failedStart), "\(error)")
    #expect(!error.contains(WorkItems.unansweredStart), "\(error)")
  }
}
