import Foundation
import SwitchboardCore
import Testing

/// The head branch of the recorded PR 122953 in PostHog/posthog.
let mergedBranch = "haacked/cdp-dlq-breaker-counts-lookups"

extension Instance {
  /// A repo whose origin is a bare repo in the home, with main pushed.
  func repoWithOrigin() throws -> String {
    let repo = try makeRepo()
    let origin = "\(home.path)/origin.git"
    try git(home.path, "init", "-q", "--bare", origin)
    try git(repo, "remote", "add", "origin", origin)
    try git(repo, "push", "-q", "origin", "main")
    return repo
  }

  /// A session in a worktree that sbd made, after its first reply.
  func worktreeSession(_ repo: String, branch: String = "haacked/feature") throws -> SessionSummary {
    let s = try client.call(
      "new", ["path": .string(repo), "branch": .string(branch), "prompt": "hello"], as: SessionSummary.self)
    return try waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }
  }

  func deleteSession(_ id: String) throws -> CommandResult { try run(["rm", id, "--worktree"]) }

  func intact(_ s: SessionSummary) throws -> Bool {
    try FileManager.default.fileExists(atPath: s.cwd) && client.sessions().map(\.id).contains(s.id)
  }
}

/// The two commands that remove a worktree after they wait for the session's processes.
enum WorktreeRemoval: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case cleanup
  case rm

  var testDescription: String { self == .cleanup ? "sb cleanup" : "sb rm --worktree" }
}

extension Instance {
  func removeWorktree(_ how: WorktreeRemoval, _ id: String) throws -> CommandResult {
    switch how {
    case .cleanup: try run(["cleanup", id, "--json"])
    case .rm: try deleteSession(id)
    }
  }

  func localBranchExists(_ repo: String, _ name: String) throws -> Bool {
    try runCommand("/usr/bin/git", ["-C", repo, "show-ref", "--verify", "--quiet", "refs/heads/\(name)"]).status == 0
  }

  func cleanupCount(_ id: String) throws -> Int { try events(id).filter { $0.kind == "cleanup" }.count }
}

/// Whether the text names the pid as a whole number.
func names(_ text: String, _ pid: pid_t) -> Bool {
  text.contains(try! Regex("\\b\(pid)\\b"))
}

/// A suite that removes the worktree of a finished session while processes of the test run.
protocol RemovesWorktrees {}

extension RemovesWorktrees {
  /// A session in a worktree that sbd made on PR 122953's branch, after a commit of a.txt. GitHub reports the PR
  /// as merged at the branch tip, so both `sb cleanup` and `sb rm --worktree` accept it.
  func finishedSession(_ github: FakeGitHub, config: [String: JSON] = [:]) throws
    -> (Instance, String, SessionSummary)
  {
    let sbd = try Instance.withGitHub(github, config: config)
    let repo = try Repos.create("\(sbd.home.path)/posthog", origin: "https://github.com/PostHog/posthog.git")
    let s = try sbd.worktreeSession(repo, branch: mergedBranch)
    try sbd.commit(s.cwd, "a.txt")
    try setPRAtTip(github, sbd, s.cwd)
    try sbd.poll(all: true)
    return (sbd, repo, s)
  }

  func expectKept(_ sbd: Instance, _ repo: String, _ s: SessionSummary) throws {
    #expect(try sbd.client.sessions().map(\.id).contains(s.id))
    #expect(FileManager.default.fileExists(atPath: s.cwd))
    #expect(try sbd.localBranchExists(repo, mergedBranch))
    #expect(try sbd.cleanupCount(s.id) == 0)
  }

  func expectRemoved(_ how: WorktreeRemoval, _ sbd: Instance, _ s: SessionSummary) throws {
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
    switch how {
    case .cleanup: #expect(try sbd.cleanupCount(s.id) == 1)
    case .rm: #expect(try !sbd.client.sessions().map(\.id).contains(s.id))
    }
  }

  /// Runs `start`, which starts processes of the session and registers them with the strays, and waits until each
  /// runs sleep. The removal must succeed, send SIGTERM to each process, and remove the worktree. launchd reaps each
  /// process after the removal, so the test waits a short time for them to go.
  func expectStopAndRemoval(
    _ how: WorktreeRemoval, _ start: (Instance, SessionSummary, Terminals, Strays) throws -> Void
  ) throws {
    let github = try FakeGitHub()
    let (sbd, _, s) = try finishedSession(github, config: Instance.shortStopWait)
    let terminals = try sbd.client.terminals(s.id)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    try start(sbd, s, terminals, strays)
    let pids = try sbd.waitFor("the started processes to run sleep", fetch: strays.pids) {
      !$0.isEmpty && $0.allSatisfy(runsSleep)
    }

    let r = try sbd.removeWorktree(how, s.id)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    try expectRemoved(how, sbd, s)
    try expectStopped(sbd, pids)
  }
}
