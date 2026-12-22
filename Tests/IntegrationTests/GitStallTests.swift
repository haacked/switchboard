import Foundation
import SwitchboardCore
import Testing

extension Instance {
  /// The health in `sb poll --stats --json`.
  func pollHealth() throws -> PollHealth {
    let output = try sb("poll", "--stats", "--json")
    let health = try #require(JSON.parse(output)?["health"], "sb poll --stats --json has no health: \(output)")
    return try JSONCoding.decode(PollHealth.self, from: health.text)
  }
}

/// Makes every git command in the repo of `dir` that reads commits wait without end, as git can while it loads tens of
/// thousands of packs from a slow disk. git opens `objects/info/commit-graph` before it reads a commit, and the open of
/// a named pipe waits until a writer opens it, which nothing does. Commands that read only refs, the index, or the
/// config still answer. Returns the pipe's path.
private func stallCommitReads(_ dir: String) throws -> String {
  let common = try Repos.git(dir, "rev-parse", "--path-format=absolute", "--git-common-dir")
  let pipe = "\(common)/objects/info/commit-graph"
  // The runner's git config can turn the commit graph off, and git then never opens the pipe.
  try Repos.git(dir, "config", "core.commitGraph", "true")
  try FileManager.default.createDirectory(atPath: "\(common)/objects/info", withIntermediateDirectories: true)
  guard mkfifo(pipe, 0o600) == 0 else { throw TestError(description: "mkfifo \(pipe) failed: errno \(errno)") }
  return pipe
}

/// The lines of sbd's log that report a git command that ran past its timeout.
private func timeoutsLogged(_ sbd: Instance) throws -> Int {
  try String(contentsOfFile: sbd.home.log, encoding: .utf8).components(separatedBy: "\n")
    .filter { $0.contains("didn't answer within") }.count
}

/// A git command that doesn't answer holds neither the GitHub poll nor a removal, and never passes a removal's check.
@Suite(.blocking(timeLimit: .seconds(120))) struct GitStallTests {
  @Test func aGitThatDoesNotAnswerHoldsNeitherThePollNorItsGitHubReads() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github, config: ["gitTimeoutSeconds": 1])
    github.change(DepotTests.number) { $0["baseRefName"] = "main" }
    let s = try sbd.session(in: DepotTests.posthog, branch: DepotTests.branch)
    _ = try sbd.git(s.cwd, "update-ref", "refs/remotes/origin/main", "main")
    _ = try sbd.git(s.cwd, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")
    try sbd.poll(all: true)
    try sbd.waitFor(s.id, "the PR") { $0.pr?.number == DepotTests.number }
    try sbd.poll()
    let counted = try sbd.waitFor(s.id, "the PR and its count") {
      $0.pr?.number == DepotTests.number && $0.divergence != nil
    }.divergence
    let pipe = try stallCommitReads(s.cwd)
    defer { unlink(pipe) }
    github.change(DepotTests.number) { $0["title"] = "Renamed while git hangs" }

    let start = Date()
    try sbd.poll(all: true)
    #expect(Date().timeIntervalSince(start) < 20)
    try sbd.waitFor(s.id, "the renamed PR") { $0.pr?.title == "Renamed while git hangs" }
    #expect(try sbd.get(s.id).divergence == counted, "a count that git didn't redo stays")
    let stalls = try sbd.pollHealth().stalls
    #expect(stalls.count == 1, "\(stalls)")
    #expect(stalls.first?.command.hasPrefix("rev-list") == true, "\(stalls)")

    // The repo's stall keeps the next poll from starting git there. A git that ran would time out and log it.
    let timeouts = try timeoutsLogged(sbd)
    github.change(DepotTests.number) { $0["title"] = "Renamed again" }
    try sbd.poll(all: true)
    try sbd.waitFor(s.id, "the PR renamed again") { $0.pr?.title == "Renamed again" }
    #expect(try sbd.pollHealth().stalls == stalls)
    #expect(try timeoutsLogged(sbd) == timeouts)
  }

  /// git status can't count the worktree's files, so the worktree may hold uncommitted work.
  @Test func aGitThatDoesNotAnswerKeepsTheWorktree() throws {
    let sbd = try Instance(config: ["gitTimeoutSeconds": 1])
    let s = try sbd.worktreeSession(try sbd.repoWithOrigin())
    let pipe = try stallCommitReads(s.cwd)
    defer { unlink(pipe) }

    let r = try sbd.deleteSession(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("didn't answer"), Comment(rawValue: r.stderr))
    #expect(FileManager.default.fileExists(atPath: s.cwd))
    #expect(try sbd.client.sessions().map(\.id) == [s.id])
  }
}
