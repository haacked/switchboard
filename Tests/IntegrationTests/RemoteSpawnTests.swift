import Foundation
import SwitchboardCore
import Testing

/// `sb spawn --host` from this Mac, end to end over the ssh stub: the host's `repos`, the box's git, and the launch
/// on the box. The unit suite `RemoteSpawnUnitTests` covers the lookup's other shapes and the refusals.
@Suite(.blocking(timeLimit: .seconds(180))) struct RemoteSpawnTests {
  @Test func spawnWithAHostFromTheMacStartsOnTheBoxInAWorktreeOfTheCheckoutThatTheHostsReposName() throws {
    let sbd = try Instance.remote(config: Instance.shortHostWait)
    let repo = try Repos.create("\(sbd.boxHome)/sb-box-repo", origin: "https://github.com/o/n.git")
    try sbd.restart(
      setting: "hosts",
      to: ["mini": Instance.remoteHost(Instance.boxDestination, ["repos": ["o/n": .string(repo)]])])
    try sbd.connectHost()

    let summary = try #require(
      JSON.parse(
        try sbd.sb("spawn", "--host", "mini", "--repo", "o/n", "--branch", "b", "--prompt", "p", "--json")))

    let id = try sbd.id(of: summary)
    let cwd = try #require(summary["cwd"]?.string)
    #expect(summary["host"] == "mini")
    #expect(real(cwd) == real("\(sbd.boxHome)/worktrees/sb-box-repo/b"), "\(cwd)")
    #expect(try sbd.git(cwd, "branch", "--show-current") == "b")
    #expect(real(try sbd.git(cwd, "rev-parse", "--path-format=absolute", "--git-common-dir")) == real("\(repo)/.git"))
    let onMac = (try? FileManager.default.contentsOfDirectory(atPath: "\(sbd.home.path)/worktrees")) ?? []
    #expect(onMac.isEmpty, "this Mac's worktree root holds \(onMac)")
    try sbd.waitFor(id, "the first reply on the box", timeout: 30) { $0.lastReply == "Done: p" }

    // sb passes a path for a host as typed, so the box resolves its ~.
    let byPath = try #require(
      JSON.parse(
        try sbd.sb("spawn", "--host", "mini", "--repo", "~/sb-box-repo", "--branch", "c", "--prompt", "p", "--json")))
    #expect(byPath["host"] == "mini")
    #expect(byPath["repo"]?.string.map(real) == real(repo))

    // The MCP spawn tool also passes a path for a host as typed.
    let byTool = try MCPClient(sbd).call(
      "spawn", ["repository": "~/sb-box-repo", "branch": "d", "prompt": "p", "host": "mini"]
    ).decode(JSON.self)
    #expect(byTool["host"] == "mini")
    #expect(byTool["repo"]?.string.map(real) == real(repo))
  }

  /// The New Session sheet can hold a host list from before config.json gave the folder of the picked repository to
  /// another one.
  @Test func aNewThatNamesARepositoryRunsInTheFolderThatConfigGivesItNow() throws {
    let sbd = try Instance.remote(config: Instance.shortHostWait, startingSbd: false)
    let a = try Repos.create("\(sbd.boxHome)/a")
    let b = try Repos.create("\(sbd.boxHome)/b")
    func giveRepos(_ repos: [String: JSON]) throws {
      try sbd.set(
        "hosts", to: ["mini": Instance.remoteHost(Instance.boxDestination, ["repos": .object(repos)])])
      try sbd.startSbd()
      try sbd.connectHost()
    }
    func start(_ requestId: String) throws -> SessionSummary {
      try sbd.client.call(
        "new", ["path": "", "repository": "Acme/Ledger", "host": "mini", "requestId": .string(requestId)],
        as: SessionSummary.self)
    }
    try giveRepos(["Acme/Ledger": .string(a)])
    let first = try start("r1")
    #expect(real(first.cwd) == real(a))

    sbd.stopSbd()
    try giveRepos(["Acme/Ledger": .string(b), "Acme/Charts": .string(a)])

    #expect(real(try start("r2").cwd) == real(b))
    #expect(try start("r1").id == first.id, "a repeat made a second session")
  }

  /// A failed `sb new --host` prints the id that the same command takes to try again.
  @Test func aFailedNewPrintsTheRequestIdThatMakesOneSession() throws {
    let sbd = try Instance.remote(config: Instance.shortHostWait)
    try sbd.connectHost()
    let command = ["new", "~/sb-late-repo", "--host", "mini", "--json", "--prompt", "p"]

    let failed = try sbd.run(command)
    #expect(failed.status == 1)
    let id = try requestId(in: failed.stderr)

    _ = try Repos.create("\(sbd.boxHome)/sb-late-repo")
    let again = command + ["--request-id", id]
    let made = try sbd.id(of: #require(JSON.parse(try sbd.sb(again))))
    #expect(try sbd.id(of: #require(JSON.parse(try sbd.sb(again)))) == made)

    let other = try sbd.run(again + ["--name", "other"])
    #expect(other.status == 1)
    #expect(other.stderr.contains(made), "\(other.stderr)")
    #expect(!other.stderr.contains("--request-id"), "\(other.stderr)")
  }

  /// The id that a failed `sb new` printed after `--request-id`.
  private func requestId(in stderr: String) throws -> String {
    let words = stderr.split(whereSeparator: \.isWhitespace).map(String.init)
    let flag = try #require(words.firstIndex(of: "--request-id"), "\(stderr)")
    return try #require(words.dropFirst(flag + 1).first)
  }

  /// The box's tmux gives no answer to the first start of a Claude pane, which comes after sbd saved the session. The
  /// printed id is the one that the failed request sent only if the same command with it returns that session.
  @Test func theRequestIdOfANewWhoseStartGotNoAnswerReturnsTheSessionThatItMade() throws {
    let sbd = try Instance.remote(boxBin: true, startingSbd: false)
    let lose = sbd.gate("lose-claude")
    try sbd.installBoxTmuxGates()
    try sbd.startSbd()
    try sbd.connectHost()
    _ = try sbd.makeBoxFolder()
    sbd.hold("lose-claude")
    let command = ["new", "~/sb-box-repo", "--host", "mini", "--json", "--prompt", "p"]

    let failed = try sbd.run(command)
    #expect(failed.status == 1)
    #expect(!FileManager.default.fileExists(atPath: lose), "no start of a Claude pane reached the box's tmux")
    let id = try requestId(in: failed.stderr)

    let made = try sbd.id(of: #require(JSON.parse(try sbd.sb(command + ["--request-id", id]))))
    #expect(failed.stderr.contains(made), "\(failed.stderr)")
    let sessions = try JSONCoding.decode([SessionSummary].self, from: try sbd.sb("ls", "--json"))
    #expect(sessions.map(\.id) == [made])
  }

  /// sbd ends while `git worktree add` runs, so `sb new` reads the end of the connection in place of an answer. An
  /// error that sbd answered names any session that the start made, so it prints no id.
  @Test func aNewOnThisMacPrintsTheRequestIdUnlessSbdAnsweredTheError() throws {
    let sbd = try Instance()
    let repo = try sbd.makeRepo()
    let answered = try sbd.run("new", "\(sbd.home.path)/no-such-folder")
    #expect(answered.status == 1)
    #expect(!answered.stderr.contains("--request-id"), "\(answered.stderr)")

    let ran = sbd.gate("hook-ran")
    let gate = sbd.gate("hook-gate")
    try writeScript(
      "\(repo)/.git/hooks/post-checkout", ": > '\(ran)'\nwhile [ -e '\(gate)' ]; do /bin/sleep 0.05; done")
    sbd.hold("hook-gate")
    defer { try? sbd.release("hook-gate") }
    let new = try BackgroundSb(sbd, ["new", repo, "--branch", "b"])
    try sbd.waitFor("git worktree add to run the hook") { FileManager.default.fileExists(atPath: ran) }
    sbd.killSbd()

    let unanswered = try new.finish()
    #expect(unanswered.status == 1)
    _ = try requestId(in: unanswered.stderr)
  }
}
