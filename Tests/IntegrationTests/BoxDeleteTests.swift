import Foundation
import SwitchboardCore
import Testing

private let workspace = Instance.boxWorkspace
private let mergedNumber = 170_005
/// The words that only the refusal of a box delete holds.
private let refusalWords = "sbd doesn't delete per-session boxes"
private let keptLine = "Kept \(workspace). Delete it with `coder delete \(workspace) --yes` once you no longer need it."
/// RemovalGuard's host rule, which keeps the Done sweep and the follow-through's `rm-worktree` off a box session.
private let hostRule = "runs on \(Instance.boxesHostName), and sbd removes only sessions on this Mac"

/// sbd never deletes a per-session box that ran (the plan's D17). `rm --worktree`, `rm --done --worktree`, and
/// `cleanup` refuse with one message, change nothing, and name the commands that remove the session and delete the box
/// by hand. `rm` and `rm --done` remove the session and keep the box. A shared box's worktree goes as before.
@Suite(.blocking(timeLimit: .seconds(300))) struct BoxDeleteTests {
  // MARK: Fixtures

  private func untrackedFile(_ sbd: Instance) -> String { "\(sbd.perSessionCheckout(workspace))/notes.txt" }

  /// A session on its own box whose claude answered, with an untracked file in the box's checkout.
  private func dirtyBoxSession(_ sbd: Instance) throws -> String {
    let id = try sbd.readyBoxSession()
    try "work".write(toFile: untrackedFile(sbd), atomically: true, encoding: .utf8)
    return id
  }

  /// A session on its own box whose PR merged at the checkout's tip, once the poller has read the PR. The checkout's
  /// origin names PostHog/posthog on GitHub, and git sends its fetches to the stubs' origin.
  private func mergedBoxSession(_ github: FakeGitHub) throws -> (Instance, String) {
    let sbd = try Instance.remoteBoxes(config: Instance.gitHubConfig(github))
    let id = try sbd.readyBoxSession()
    let checkout = sbd.perSessionCheckout(workspace)
    try sbd.git(checkout, "remote", "set-url", "origin", Instance.posthogURL)
    try sbd.git(checkout, "config", "url.\(sbd.posthogOrigin).insteadOf", Instance.posthogURL)
    let tip = try sbd.git(checkout, "rev-parse", "HEAD")
    github.addPR(copying: 122_953, number: mergedNumber, branch: Instance.boxBranch, head: tip)
    github.change(mergedNumber) { $0["state"] = "MERGED" }
    // sbd read the checkout's origin while the box started, and it reads it again only after a minute.
    try sbd.advanceClock(61_000)
    try sbd.waitFor("the poller's read of the merged PR", timeout: 30) {
      try sbd.poll(all: true)
      let pr = try sbd.get(id).pr
      return pr?.number == mergedNumber && pr?.state == .merged
    }
    return (sbd, id)
  }

  /// Expects the refusal for the session `id`, which names the workspace and both commands.
  private func expectRefusal(_ text: String, _ id: String, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(text.contains(refusalWords), "\(text)", sourceLocation: sourceLocation)
    #expect(
      text.contains("Run `sb rm \(id)` to remove the session and keep the box"), "\(text)",
      sourceLocation: sourceLocation)
    #expect(
      text.contains("`coder delete \(workspace) --yes` to delete the box once it holds nothing you need"), "\(text)",
      sourceLocation: sourceLocation)
  }

  /// Expects the session listed with its box record, no `coder delete`, the box running, and the box's site still
  /// registered with its socket.
  private func expectKept(_ sbd: Instance, _ id: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
    #expect(try sbd.client.sessions().map(\.id).contains(id), sourceLocation: sourceLocation)
    let box = try sbd.storedSession(id)["box"]
    #expect(box?["workspace"] == .string(workspace), "\(box?.text ?? "no box")", sourceLocation: sourceLocation)
    #expect(
      box?["deletedAt"] == nil || box?["deletedAt"] == .null, "\(box?.text ?? "no box")", sourceLocation: sourceLocation
    )
    #expect(sbd.coderDeletes().isEmpty, "\(sbd.coderLog())", sourceLocation: sourceLocation)
    #expect(sbd.coderStatus(workspace) == "running", sourceLocation: sourceLocation)
    #expect(
      FileManager.default.fileExists(atPath: sbd.boxSocket(session: id)), "the box's site is gone",
      sourceLocation: sourceLocation)
  }

  // MARK: The refusals

  @Test func rmWorktreeRefusesAndKeepsTheBox() throws {
    let sbd = try Instance.remoteBoxes()
    let id = try dirtyBoxSession(sbd)

    let r = try sbd.run("rm", id, "--worktree")

    #expect(r.status != 0, "\(text(r))")
    expectRefusal(r.stderr, id)
    try expectKept(sbd, id)
    #expect(FileManager.default.fileExists(atPath: untrackedFile(sbd)))
    #expect(try sbd.get(id).claudePid != nil, "the refusal stopped claude")
  }

  /// `sb rm --done` exits 0 when it skips a session, so its skip carries the refusal. The removal job's queue refuses
  /// the session with the same message.
  @Test func rmDoneWorktreeRefusesAndKeepsTheBox() throws {
    let sbd = try Instance.remoteBoxes()
    let id = try dirtyBoxSession(sbd)
    try sbd.markSessionDone(id)

    let r = try sbd.run(["rm", "--done", "--worktree", "--yes", "--json"], timeout: 120)
    let queued = try sbd.queueRemoval([id], scope: "done", worktree: true)

    #expect(r.status == 0, "\(text(r))")
    let result = try #require(JSON.parse(r.stdout), "\(text(r))")
    #expect(result["removed"]?.array?.isEmpty == true, "\(r.stdout)")
    expectRefusal(result["skipped"]?.array?.first { $0["id"]?.string == id }?["reason"]?.string ?? "", id)
    #expect(queued["queued"]?.array?.isEmpty == true, "\(queued.text)")
    expectRefusal(queued["skipped"]?.array?.first { $0["id"]?.string == id }?["reason"]?.string ?? "", id)
    try expectKept(sbd, id)
    #expect(try sbd.removal(id) == nil)
    #expect(FileManager.default.fileExists(atPath: untrackedFile(sbd)))
  }

  @Test func cleanupRefusesAndKeepsTheBox() throws {
    let github = try FakeGitHub()
    let (sbd, id) = try mergedBoxSession(github)

    let r = try sbd.run("cleanup", id, "--json")

    #expect(r.status != 0, "\(text(r))")
    expectRefusal(r.stderr, id)
    try expectKept(sbd, id)
    #expect(try sbd.events(id, kind: "cleanup").isEmpty)
    #expect(try sbd.get(id).claudePid != nil, "the refusal stopped claude")
  }

  /// The poller shows the refusal as the cleanup's blocker, so the app offers no Clean Up for the session.
  @Test func cleanupBlockerShowsTheRefusal() throws {
    let github = try FakeGitHub()
    let (sbd, id) = try mergedBoxSession(github)

    var cleanup: CleanupStatus?
    try sbd.waitFor("the poller's cleanup check", timeout: 30) {
      try sbd.poll(all: true)
      cleanup = try sbd.get(id).cleanup
      return cleanup != nil
    }

    #expect(cleanup?.state == .blocked, "\(String(describing: cleanup))")
    expectRefusal(cleanup?.reason ?? "", id)
    try expectKept(sbd, id)
  }

  // MARK: Removing the session and keeping the box

  @Test func plainRmKeepsTheBox() throws {
    let sbd = try Instance.remoteBoxes()
    let id = try sbd.readyBoxSession()

    let r = try sbd.run("rm", id)

    #expect(r.status == 0, "\(text(r))")
    #expect(r.stdout.contains(keptLine), "\(text(r))")
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.coderDeletes().isEmpty)
    #expect(sbd.coderStatus(workspace) == "running")
    #expect(!FileManager.default.fileExists(atPath: sbd.boxSocket(session: id)), "the box's site is still registered")
  }

  @Test func rmDoneKeepsTheBox() throws {
    let sbd = try Instance.remoteBoxes()
    let id = try sbd.readyBoxSession()
    try sbd.markSessionDone(id)

    let r = try sbd.run(["rm", "--done", "--yes"], timeout: 120)

    #expect(r.status == 0, "\(text(r))")
    #expect(r.stdout.contains(keptLine), "\(text(r))")
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.coderDeletes().isEmpty)
    #expect(sbd.coderStatus(workspace) == "running")
  }

  // MARK: sbd's own removals

  @Test func theDoneSweepNeverDeletesABox() throws {
    let sbd = try Instance.remoteBoxes(config: ["removeDoneAfterDays": 1])
    let id = try dirtyBoxSession(sbd)
    try sbd.markSessionDone(id)

    let run = try AutoRemoveDoneTests().sweep(sbd, after: AutoRemoveDoneTests.dayMs + AutoRemoveDoneTests.hourMs)

    #expect(run.queued.isEmpty, "\(run)")
    let skip = run.skipped.first { $0.id == id }
    #expect(skip?.reason.contains(hostRule) == true, "\(run.skipped)")
    try expectKept(sbd, id)
    #expect(try sbd.removal(id) == nil)
  }

  /// sbd refuses to arm `rm-worktree` on a session on a host, and RemovalGuard's host rule holds one that reached the
  /// follow-through some other way.
  @Test func followThroughNeverDeletesABox() throws {
    let sbd = try Instance.remoteBoxes()
    let id = try dirtyBoxSession(sbd)
    let name = try sbd.get(id).name
    let conversation = try idleConversation(sbd)

    let r = try sbd.run(
      [
        "wait", "--json", conversation.id, "--kind", "session", "--target", id, "--state", "done", "--then",
        "rm-worktree",
      ])
    try sbd.markSessionDone(id)

    #expect(r.status != 0, "\(text(r))")
    #expect(
      r.stderr.contains(
        "then rm-worktree acts only on a session on this Mac, and \(name) runs on \(Instance.boxesHostName)"),
      "\(r.stderr)")
    #expect(try sbd.client.sessions().allSatisfy { $0.waits.isEmpty })
    try expectKept(sbd, id)
  }

  // MARK: A shared box

  @Test func aSharedBoxWorktreeIsStillRemoved() throws {
    let sbd = try Instance.remoteHogli()
    let (repo, _) = try sbd.makeBoxRepoWithOrigin()
    let summary = try sbd.newOnHost(
      "~/sb-box-repo", host: Instance.hogliHostName, "--branch", "tester/shared", "--prompt", "hello")
    let id = try sbd.id(of: summary)
    let s = try sbd.waitFor(id, "the first reply on the shared box", timeout: 60) {
      $0.lastReply == "Done: hello" && $0.claudePid != nil
    }
    let listed = real(s.cwd)

    let r = try sbd.run("rm", id, "--worktree")

    #expect(r.status == 0, "\(text(r))")
    #expect(!r.stdout.contains("coder delete") && !r.stderr.contains(refusalWords), "\(text(r))")
    #expect(!FileManager.default.fileExists(atPath: s.cwd))
    let worktrees = try sbd.git(repo, "worktree", "list", "--porcelain")
    #expect(!worktrees.contains(listed) && !worktrees.contains(s.cwd), "\(worktrees)")
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.coderDeletes().isEmpty)
    #expect(sbd.coderStatus("devbox-\(Instance.coderUser)") == "running")
  }
}
