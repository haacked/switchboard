import Foundation
import SwitchboardCore
import Testing

private let host = Instance.boxesHostName
private let startingReason = "Starting \(Instance.boxWorkspace)"
private let keptLine =
  "Kept \(Instance.boxWorkspace). Delete it with `coder delete \(Instance.boxWorkspace) --yes` once you no longer "
  + "need it."
private let idleSeconds: Int64 = 60
private let idleMs = idleSeconds * 1000
private let idleHost: [String: JSON] = ["linkIdleSeconds": .number(Double(idleSeconds))]

/// A region of the host, the workspace that a session on `branch` gets there, and hogli's argv that creates it.
private let regions: [(String?, String, [String])] = [
  (nil, Instance.boxWorkspace, Instance.createArgv),
  (
    "eu-central-1", "\(Instance.boxWorkspace)-eu",
    ["devbox:start", "feat-x", "--no-start-app", "--region", "eu-central-1"]
  ),
]

/// A perSession hogli host gives each session its own box, which hogli-stub creates from the branch's label with its
/// own home under `ssh-stub/homes`. sbd checks the branch out in the box's `~/posthog`, runs one link and one socket
/// per box, and launches claude once the box runs.
@Suite(.blocking(timeLimit: .seconds(300))) struct PerSessionBoxTests {
  // MARK: Fixtures

  private func sessionIds(_ answer: JSON?) -> [String] {
    (answer?["result"]?.array ?? []).compactMap { $0["id"]?.string }
  }

  /// A session on its own box whose claude answered and stopped, and whose link closed once the site was idle.
  private func idleClosedBoxSession(_ sbd: Instance) throws -> String {
    let id = try sbd.readyBoxSession()
    try sbd.stop(id)
    try sbd.advanceClock(idleMs + 1_000)
    try sbd.waitFor(id, "the idle close of the box's link", timeout: 30) { $0.link == .disconnected }
    return id
  }

  /// The full name of the upstream of the checkout's branch, or nil when git can't resolve one.
  private func upstream(_ sbd: Instance, _ checkout: String) -> String? {
    try? sbd.git(checkout, "rev-parse", "--symbolic-full-name", "@{upstream}")
  }

  /// Runs `sb spawn` for `repository` on the host with the branch `tester/kid`, and returns the session's id.
  private func spawnKid(_ sbd: Instance, _ repository: String) throws -> String {
    let r = try sbd.run(
      ["spawn", "--host", host, "--repo", repository, "--branch", "tester/kid", "--prompt", "hello", "--json"],
      timeout: 30)
    return try sbd.id(of: try #require(JSON.parse(r.stdout), "\(text(r))"))
  }

  /// Removes the repositories from the session's box record, as a record that an older sbd stored has none. It runs
  /// while sbd is stopped.
  private func removeSavedRepositories(_ sbd: Instance, _ id: String) throws {
    let r = try sbd.sqlite("UPDATE sessions SET json = json_remove(json, '$.box.repositories') WHERE id = '\(id)'")
    try #require(r.status == 0, "\(r.stderr)")
  }

  /// Leaves the box stopped under its own id, as Coder's autostop does once its link closed. The clock then moves
  /// past the 30 s that sbd keeps a read of `coder list`.
  private func stopTheSessionsBox(_ sbd: Instance) throws {
    try sbd.setCoderWorkspace(
      Instance.boxWorkspace, Instance.coderWorkspace("stopped", build: 2, id: sbd.coderId(Instance.boxWorkspace)))
    try sbd.advanceClock(31_000)
  }

  // MARK: Creating the box

  @Test func newReturnsAtOnceWithTheStartingReason() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.holdBoxTool("start")

    let r = try sbd.newOnBoxes(Instance.boxBranch, ["--prompt", "hello"])
    try #require(r.status == 0, "\(text(r))")
    try sbd.waitForHogliRuns(1)
    let summary = JSON.parse(r.stdout)
    try sbd.openBoxGate("start")

    #expect(summary?["host"] == .string(host), "\(r.stdout)")
    #expect(summary?["box"] == .string(Instance.boxWorkspace), "\(r.stdout)")
    #expect(summary?["reason"] == .string(startingReason), "\(r.stdout)")
  }

  @Test(arguments: regions)
  func itCreatesTheBoxWithItsLabelNoStartAppAndRegion(region: String?, name: String, argv: [String]) throws {
    let sbd = try Instance.remoteBoxes(host: region.map { ["region": .string($0)] } ?? [:])

    let id = try sbd.readyBoxSession()

    #expect(sbd.hogliLog() == [argv])
    #expect(sbd.coderState()["workspaces"]?.object.map { Array($0.keys) } == [name])
    #expect(sbd.coderStatus(name) == "running")
    #expect(try sbd.summaryJSON(id)["box"] == .string(name))
  }

  @Test func itRecordsTheWorkspaceAndItsId() throws {
    let sbd = try Instance.remoteBoxes()

    let id = try sbd.readyBoxSession()
    let box = try sbd.storedSession(id)["box"]

    #expect(box?["workspace"] == .string(Instance.boxWorkspace), "\(box?.text ?? "no box")")
    #expect(box?["id"]?.string == sbd.coderId(Instance.boxWorkspace), "\(box?.text ?? "no box")")
    #expect(box?["id"]?.string?.isEmpty == false, "\(box?.text ?? "no box")")
    #expect(box?["ran"] == true, "\(box?.text ?? "no box")")
  }

  @Test func itChecksOutAnExistingRemoteBranch() throws {
    let sbd = try Instance.remoteBoxes()
    let name = "devbox-tester-existing"

    let id = try sbd.readyBoxSession(Instance.existingBranch)
    let checkout = sbd.perSessionCheckout(name)

    #expect(try sbd.git(checkout, "branch", "--show-current") == Instance.existingBranch)
    #expect(
      try sbd.git(checkout, "rev-parse", "HEAD")
        == sbd.git(sbd.posthogOrigin, "rev-parse", "refs/heads/\(Instance.existingBranch)"))
    #expect(try real(sbd.get(id).cwd) == real(checkout))
  }

  /// A clone whose fetch refspec names only main never gets the branch from `git fetch origin`, so sbd asks origin for
  /// the branch itself.
  @Test func itChecksOutARemoteBranchThatASingleBranchCloneLeftOut() throws {
    let sbd = try Instance.remoteBoxes()
    let name = "devbox-tester-existing"
    try sbd.holdBoxTool("start")
    let id = try sbd.newBoxSession(Instance.existingBranch)
    let checkout = sbd.perSessionCheckout(name)
    // hogli-stub marks the workspace starting once its clone is done.
    try sbd.waitFor("hogli's clone", timeout: 30) { sbd.coderStatus(name) == "starting" }

    try sbd.git(checkout, "config", "remote.origin.fetch", "+refs/heads/main:refs/remotes/origin/main")
    try sbd.git(checkout, "update-ref", "-d", "refs/remotes/origin/\(Instance.existingBranch)")
    try sbd.openBoxGate("start")
    try sbd.waitFor(id, "the first reply on the new box", timeout: 60) { $0.lastReply == "Done: hello" }

    #expect(try sbd.git(checkout, "branch", "--show-current") == Instance.existingBranch)
    #expect(
      try sbd.git(checkout, "rev-parse", "HEAD")
        == sbd.git(sbd.posthogOrigin, "rev-parse", "refs/heads/\(Instance.existingBranch)"))
    #expect(
      try sbd.git(checkout, "config", "branch.\(Instance.existingBranch).merge")
        == "refs/heads/\(Instance.existingBranch)")
    #expect(upstream(sbd, checkout) == "refs/remotes/origin/\(Instance.existingBranch)")
  }

  /// The branch switches before git writes its upstream. An attempt that switched and failed to write the upstream
  /// leaves the branch current, and the retry still sets the upstream.
  @Test func aCheckoutRetrySetsTheUpstreamThatAFailedAttemptLeftOut() throws {
    let sbd = try Instance.remoteBoxes()
    let name = "devbox-tester-existing"
    try sbd.holdBoxTool("start")
    let id = try sbd.newBoxSession(Instance.existingBranch)
    let checkout = sbd.perSessionCheckout(name)
    try sbd.waitFor("hogli's clone", timeout: 30) { sbd.coderStatus(name) == "starting" }

    // git writes no config while the lock exists.
    let lock = "\(checkout)/.git/config.lock"
    #expect(FileManager.default.createFile(atPath: lock, contents: Data()))
    try sbd.openBoxGate("start")
    let retry = try sbd.waitForBoxEvent(id, "retrying")
    let switched = try sbd.git(checkout, "branch", "--show-current")
    try FileManager.default.removeItem(atPath: lock)
    try sbd.advanceClock(Instance.minute + 1_000)
    try sbd.waitFor(id, "the reply once the checkout runs", timeout: 60) { $0.lastReply == "Done: hello" }

    #expect(switched == Instance.existingBranch, "\(retry)")
    #expect(try sbd.git(checkout, "branch", "--show-current") == Instance.existingBranch)
    #expect(upstream(sbd, checkout) == "refs/remotes/origin/\(Instance.existingBranch)")
  }

  @Test func itCreatesANewBranchAtTheBoxHead() throws {
    let sbd = try Instance.remoteBoxes()

    let id = try sbd.readyBoxSession()
    let checkout = sbd.perSessionCheckout(Instance.boxWorkspace)

    #expect(try sbd.git(checkout, "branch", "--show-current") == Instance.boxBranch)
    #expect(try sbd.git(checkout, "rev-parse", "HEAD") == sbd.git(sbd.posthogOrigin, "rev-parse", "refs/heads/main"))
    #expect(try real(sbd.get(id).cwd) == real(checkout))
  }

  @Test func itLaunchesClaudeWithThePromptOnceTheBoxRuns() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.holdBoxTool("start")

    let id = try sbd.newBoxSession()
    try sbd.waitForHogliRuns(1)
    for _ in 0..<3 { try sbd.advanceClock(31_000) }
    let whileCreating = sbd.stubCalls(in: sbd.perSessionSB(Instance.boxWorkspace)).count
    let held = try sbd.get(id)
    let screen = try sbd.run("screen", id)
    try sbd.openBoxGate("start")
    let replied = try sbd.waitFor(id, "the reply once the box runs", timeout: 60) { $0.lastReply == "Done: hello" }

    #expect(whileCreating == 0)
    #expect(held.claudePid == nil)
    #expect(held.preparing == true)
    #expect(replied.preparing == nil)
    #expect(held.reason == startingReason, "\(held.reason)")
    #expect(held.state == .working, "\(held.state)")
    #expect(screen.status != 0, "\(text(screen))")
    #expect(screen.stderr.contains("sbd is creating \(Instance.boxWorkspace)"), "\(screen.stderr)")
    #expect(replied.claudePid != nil)
    #expect(sbd.stubCalls(in: sbd.perSessionSB(Instance.boxWorkspace)).count >= 1)
    #expect(sbd.boxStubCalls().isEmpty, "a claude ran in the shared box's home")
  }

  /// The box's link is up while git fetches in the box's checkout. The session stays unread until the branch is
  /// checked out, so no tick starts claude on the box's old branch.
  @Test func noClaudeStartsUntilTheBranchIsCheckedOut() throws {
    let sbd = try Instance.remoteBoxes(boxBin: true, startingSbd: false)
    try sbd.installBoxGit()
    try sbd.startSbd()
    try sbd.holdBoxGit("fetch origin")

    let id = try sbd.newBoxSession()
    try sbd.waitFor("the box's git fetch to wait", timeout: 60) { sbd.boxGitHeld }
    for _ in 0..<3 {
      try sbd.advanceClock(31_000)
      usleep(200_000)
    }
    let held = try sbd.get(id)
    let launchedWhileHeld = sbd.stubCalls(in: sbd.perSessionSB(Instance.boxWorkspace)).count
    try sbd.releaseBoxGit()
    try sbd.waitFor(id, "the reply once the branch is checked out", timeout: 60) { $0.lastReply == "Done: hello" }

    #expect(held.link == .connected, "\(String(describing: held.link))")
    #expect(held.claudePid == nil)
    #expect(launchedWhileHeld == 0)
    #expect(
      try sbd.git(sbd.perSessionCheckout(Instance.boxWorkspace), "branch", "--show-current") == Instance.boxBranch)
  }

  // MARK: One link and one socket per box

  @Test func eachBoxHasItsOwnLinkAndSocket() throws {
    let sbd = try Instance.remoteBoxes()

    let a = try sbd.readyBoxSession("tester/feat-a")
    let b = try sbd.readyBoxSession("tester/feat-b")
    let destinations = Set(sbd.sshStubMasters().compactMap { $0.first { $0.hasPrefix("coder.") } })

    #expect(destinations == ["coder.devbox-tester-feat-a", "coder.devbox-tester-feat-b"])
    for id in [a, b] {
      var info = stat()
      #expect(lstat(sbd.boxSocket(session: id), &info) == 0, "no socket for \(id)")
      #expect(info.st_mode & S_IFMT == S_IFSOCK)
    }
    #expect(sbd.stubCalls(in: sbd.perSessionSB("devbox-tester-feat-a")).count >= 1)
    #expect(sbd.stubCalls(in: sbd.perSessionSB("devbox-tester-feat-b")).count >= 1)
    #expect(sbd.boxStubCalls().isEmpty, "a claude ran in the shared box's home")
    #expect(!FileManager.default.fileExists(atPath: sbd.hostSocket(host)))
  }

  @Test func aBoxSocketSeesOnlyItsOwnSession() throws {
    let sbd = try Instance.remoteBoxes()
    let a = try sbd.readyBoxSession("tester/feat-a")
    let b = try sbd.readyBoxSession("tester/feat-b")
    let socket = sbd.boxSocket(session: a)
    let sentToB = try sbd.events(b, kind: "sent").count

    let ls = try sbd.sendLine(Instance.requestLine("ls"), to: socket)
    let own = try sbd.sendLine(Instance.requestLine("get", ["session": .string(a)]), to: socket)
    let other = try sbd.sendLine(Instance.requestLine("get", ["session": .string(b)]), to: socket)
    let send = try sbd.sendLine(Instance.requestLine("send", ["session": .string(b), "text": "hi"]), to: socket)

    #expect(sessionIds(ls) == [a], "\(ls?.text ?? "no answer")")
    #expect(own?["result"]?["id"] == .string(a), "\(own?.text ?? "no answer")")
    #expect(other?["ok"] == false, "\(other?.text ?? "no answer")")
    #expect(send?["ok"] == false, "\(send?.text ?? "no answer")")
    #expect(try sbd.events(b, kind: "sent").count == sentToB)
  }

  // MARK: What sb new and sb spawn take

  @Test(arguments: ["running", "stopped", "failed"])
  func newRefusesAWorkspaceThatAlreadyExists(status: String) throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.setCoderWorkspace(Instance.boxWorkspace, Instance.coderWorkspace(status, build: 1))
    let before = sbd.coderState()

    let r = try sbd.newOnBoxes(Instance.boxBranch)

    #expect(r.status == 1, "\(text(r))")
    #expect(
      r.stderr.contains("\(Instance.boxWorkspace) already exists, and sbd didn't create it for this session"),
      "\(r.stderr)")
    #expect(r.stdout.isEmpty)
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.hogliLog().isEmpty)
    #expect(sbd.coderDeletes().isEmpty)
    #expect(sbd.coderState() == before)
  }

  /// hogli resolves a label to the user's box in the other region when the exact name is missing.
  @Test func newRefusesALabelThatTheOtherRegionHolds() throws {
    let sbd = try Instance.remoteBoxes()
    let twin = "\(Instance.boxWorkspace)-eu"
    try sbd.setCoderWorkspace(twin, Instance.coderWorkspace("running", build: 1))
    let before = sbd.coderState()

    let r = try sbd.newOnBoxes(Instance.boxBranch)

    #expect(r.status == 1, "\(text(r))")
    #expect(
      r.stderr.contains("\(twin) already has the label feat-x, so hogli would use it instead of creating"),
      "\(r.stderr)")
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.hogliLog().isEmpty)
    #expect(sbd.coderState() == before)
  }

  @Test func newRefusesWithoutABranch() throws {
    let sbd = try Instance.remoteBoxes()

    let r = try sbd.newOnBoxes(nil)

    #expect(r.status == 1, "\(text(r))")
    #expect(
      r.stderr.contains("a session on boxes needs --branch, because its box takes its label from the branch"),
      "\(r.stderr)")
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.hogliLog().isEmpty)
  }

  /// `tester/feat-x` and `feat-x` derive one label. hogli waits before it writes the first box, so `coder list` doesn't
  /// list it yet. Only the box record of the first session refuses the second.
  @Test func newRefusesABranchWhoseBoxAnotherSessionIsCreating() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.holdBoxTool("begin")
    let first = try sbd.newBoxSession(Instance.boxBranch)
    try sbd.waitForHogliRuns(1)

    let r = try sbd.newOnBoxes("feat-x")
    let sessions = try sbd.client.sessions().map(\.id)
    let runs = sbd.hogliLog().count
    try sbd.openBoxGate("begin")

    #expect(r.status == 1, "\(text(r))")
    #expect(r.stderr.contains("\(Instance.boxWorkspace) is the box of"), "\(r.stderr)")
    #expect(r.stderr.contains("Name another branch"), "\(r.stderr)")
    #expect(sessions == [first])
    #expect(runs == 1)
  }

  @Test func newRefusesWhenCoderListFails() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.setBoxTool("list.error", "error: query workspaces: dial tcp: lookup coder.example.test: no such host\n")

    let r = try sbd.newOnBoxes(Instance.boxBranch)

    #expect(r.status == 1, "\(text(r))")
    #expect(r.stderr.contains("sbd can't tell whether \(Instance.boxWorkspace) exists"), "\(r.stderr)")
    #expect(r.stderr.contains("no such host"), "\(r.stderr)")
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.hogliLog().isEmpty)
  }

  @Test(arguments: ["-x", "--force", "a..b"])
  func newRefusesABranchThatGitRejects(branch: String) throws {
    let sbd = try Instance.remoteBoxes()

    let r = try sbd.newOnBoxes(branch)

    #expect(r.status == 1, "\(text(r))")
    #expect(r.stderr.contains("\(branch) is not a name that git takes for a branch"), "\(r.stderr)")
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.hogliLog().isEmpty)
  }

  /// The folder must be a value of the host's `repos` as typed, because the box doesn't exist yet to resolve it.
  @Test(arguments: ["~/other", "~/posthog/", "~/posthog/sub", "~/./posthog", "/home/tester/posthog", "posthog"])
  func newRefusesAFolderNotInRepos(folder: String) throws {
    let sbd = try Instance.remoteBoxes()

    let r = try sbd.newOnBoxes(Instance.boxBranch, folder: folder)

    #expect(r.status == 1, "\(text(r))")
    #expect(!r.stderr.isEmpty)
    #expect(r.stdout.isEmpty)
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.hogliLog().isEmpty)
    #expect(sbd.coderState()["workspaces"]?.object?.isEmpty == true)
  }

  /// The box's checkout starts a new branch at its own HEAD, so a base would be ignored.
  @Test func newRefusesBase() throws {
    let sbd = try Instance.remoteBoxes()

    let r = try sbd.newOnBoxes(Instance.boxBranch, ["--base", "main"])

    #expect(r.status == 1, "\(text(r))")
    #expect(r.stderr.contains("so it takes no --base"), "\(r.stderr)")
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.hogliLog().isEmpty)
  }

  @Test func newRefusesWorktree() throws {
    let sbd = try Instance.remoteBoxes()

    let r = try sbd.newOnBoxes(Instance.boxBranch, ["--worktree"])

    #expect(r.status == 1, "\(text(r))")
    #expect(
      r.stderr.contains("a session on boxes runs in its own box's checkout, not in a worktree"), "\(r.stderr)")
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.hogliLog().isEmpty)
  }

  @Test func spawnUsesTheReposKey() throws {
    let sbd = try Instance.remoteBoxes()

    let r = try sbd.run(
      ["spawn", "--host", host, "--repo", "PostHog/posthog", "--branch", "tester/kid", "--prompt", "hello", "--json"],
      timeout: 30)
    let summary = try #require(JSON.parse(r.stdout), "\(text(r))")
    let id = try sbd.id(of: summary)
    try sbd.waitFor(id, "the reply on the spawned box", timeout: 60) { $0.lastReply == "Done: hello" }

    #expect(r.status == 0, "\(text(r))")
    #expect(summary["box"] == "devbox-tester-kid", "\(r.stdout)")
    #expect(sbd.hogliLog() == [["devbox:start", "kid", "--no-start-app", "--region", "us-east-1"]])
    #expect(try sbd.git(sbd.perSessionCheckout("devbox-tester-kid"), "branch", "--show-current") == "tester/kid")
  }

  @Test(arguments: ["~/posthog", "PostHog/other", "PostHog/posthog/"])
  func spawnRefusesARepoThatIsNotAReposKey(repo: String) throws {
    let sbd = try Instance.remoteBoxes()

    let r = try sbd.run(
      ["spawn", "--host", host, "--repo", repo, "--branch", "tester/kid", "--prompt", "hello", "--json"], timeout: 30)

    #expect(r.status == 1, "\(text(r))")
    #expect(r.stdout.isEmpty)
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.hogliLog().isEmpty)
  }

  /// The plan's D7: a perSession host's row of `sb host ls` counts its sessions that have a box record.
  @Test func hostLsCountsTheBoxesOfAPerSessionHost() throws {
    let sbd = try Instance.remoteBoxes()
    _ = try sbd.newBoxSession("tester/feat-a")
    _ = try sbd.newBoxSession("tester/feat-b")

    let rows = try #require(JSON.parse(try sbd.sb("host", "ls", "--json"))?.array)
    let row = rows.first { $0["name"] == .string(host) }
    try sbd.waitFor("both boxes to run", timeout: 30) {
      sbd.coderStatus("devbox-tester-feat-a") == "running" && sbd.coderStatus("devbox-tester-feat-b") == "running"
    }

    #expect(row?["boxes"] == 2, "\(row?.text ?? "no row")")
    #expect(row?.object?.keys.contains("box") == false, "\(row?.text ?? "no row")")
  }

  // MARK: A restart

  /// The retry schedule lives in the box record, so a restart keeps the retry's time instead of starting again at
  /// once, and a box that is ready keeps its record.
  @Test func aRestartResumesACreationAndKeepsAReadyBox() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.setBoxTool("begin.error", "Coder is unreachable\n")
    let id = try sbd.newBoxSession()
    try sbd.waitForBoxEvent(id, "retrying")

    sbd.stopSbd()
    try sbd.clearBoxTool("begin.error")
    try sbd.startSbd()
    for _ in 0..<3 { try sbd.advanceClock(31_000) }
    let runsBeforeTheRetry = sbd.hogliLog().count
    let heldRetry = try sbd.storedSession(id)["box"]?["retryAt"]
    try sbd.advanceClock(5 * Instance.minute)
    try sbd.waitFor(id, "the reply once the box runs", timeout: 60) { $0.lastReply == "Done: hello" }
    let runsWhenReady = sbd.hogliLog().count
    let recorded = try sbd.storedSession(id)["box"]?["id"]?.string
    sbd.stopSbd()
    try sbd.startSbd()
    // A restarted sbd's clock starts again at the real time, so it moves past the first run's events.
    try sbd.advanceClock(7 * Instance.minute)
    try sbd.sb("send", id, "after the restart")
    try sbd.waitFor(id, "the reply after the restart", timeout: 60) { $0.lastReply == "Done: after the restart" }

    #expect(runsBeforeTheRetry == 1)
    #expect(heldRetry != nil && heldRetry != .null, "\(heldRetry?.text ?? "no retryAt")")
    #expect(runsWhenReady == 2)
    #expect(sbd.hogliLog().count == 2)
    #expect(sbd.coderStatus(Instance.boxWorkspace) == "running")
    #expect(recorded != nil && recorded == sbd.coderId(Instance.boxWorkspace))
    #expect(try sbd.storedSession(id)["box"]?["id"]?.string == recorded)
    #expect(try sbd.summaryJSON(id)["box"] == .string(Instance.boxWorkspace))
  }

  /// A box that ran but whose link never connects tries its setup again each minute for an hour, then stops, closes
  /// its link, and needs the user.
  @Test func aBoxThatRanButNeverConnectsStopsAfterAnHour() throws {
    let sbd = try Instance.remoteBoxes(config: Instance.shortHostWait)
    try sbd.setSSHStub("refuse", "ssh: connect to host coder.\(Instance.boxWorkspace) port 22: Connection refused\n")
    let id = try sbd.newBoxSession()
    _ = try sbd.waitForBoxEvent(id, "retrying")

    try sbd.advanceClock(61 * Instance.minute)
    _ = try sbd.waitForBoxEvent(id, "failed")
    let summary = try sbd.waitFor(id, "Needs you", timeout: 30) { $0.state == .needsYou }

    #expect(try sbd.storedSession(id)["box"]?["ran"] == true)
    #expect(summary.link == .disconnected, "\(String(describing: summary.link))")
    #expect(sbd.hogliLog().count == 1)
    #expect(sbd.coderDeletes().isEmpty)
  }

  // MARK: Idle close

  @Test func anIdleBoxLinkClosesAndASendReopensIt() throws {
    let sbd = try Instance.remoteBoxes(host: idleHost)
    let id = try sbd.readyBoxSession()
    try sbd.stop(id)

    try sbd.advanceClock(idleMs - 10_000)
    // A box's link shows on its session. The host's row of `sb host ls` shows no link for a perSession host.
    try stays("the box's link before the idle time", for: Instance.timeoutScale) { try sbd.get(id).link == .connected }
    try sbd.advanceClock(11_000)
    try sbd.waitFor(id, "the idle close of the box's link", timeout: 30) { $0.link == .disconnected }
    try sbd.waitFor("the close's log line") {
      ((try? String(contentsOfFile: sbd.home.log, encoding: .utf8)) ?? "").contains("closed the idle link")
    }
    let masters = sbd.sshStubMasters().count
    try sbd.sb("send", id, "again")
    try sbd.waitFor(id, "the reply after the link reopens", timeout: 60) { $0.lastReply == "Done: again" }

    #expect(try sbd.get(id).link == .connected)
    #expect(sbd.sshStubMasters().count == masters + 1, "\(sbd.sshStubMasters().dropFirst(masters))")
    #expect(sbd.hogliLog().count == 1)
    #expect(sbd.autostarts().isEmpty, "\(sbd.autostarts())")
  }

  // MARK: The checkout's repository

  /// The checkout fetches the branch from origin, so origin must be the repository. A push URL for it doesn't count.
  @Test func aSpawnWhoseOriginOnlyPushesToTheRepositoryStartsNoClaude() throws {
    let sbd = try Instance.remoteBoxes(host: ["repos": ["PostHog/other": .string(Instance.posthogFolder)]])
    let kid = "devbox-tester-kid"
    try sbd.holdBoxTool("start")
    let id = try spawnKid(sbd, "PostHog/other")
    try sbd.waitFor("hogli's clone", timeout: 30) { sbd.coderStatus(kid) == "starting" }

    try sbd.git(
      sbd.perSessionCheckout(kid), "remote", "set-url", "--push", "origin", "https://github.com/PostHog/other.git")
    try sbd.openBoxGate("start")
    let retry = try sbd.waitForBoxEvent(id, "retrying")
    try sbd.advanceClock(2 * Instance.minute)

    #expect(retry.data["error"]?.string?.contains("has no origin on github.com for PostHog/other") == true, "\(retry)")
    #expect(sbd.stubCalls(in: sbd.perSessionSB(kid)).isEmpty)
    #expect(try sbd.get(id).claudePid == nil)
  }

  /// The box's record keeps the repository that the session was started for. When config.json gives the folder to the
  /// repository that the box's checkout holds, that checkout is still the wrong one.
  @Test func aCheckoutWhoseFolderTheReposGaveToItsRepositoryStartsNoClaude() throws {
    let sbd = try Instance.remoteBoxes(host: ["repos": ["PostHog/other": .string(Instance.posthogFolder)]])
    let kid = "devbox-tester-kid"
    let id = try spawnKid(sbd, "PostHog/other")
    _ = try sbd.waitForBoxEvent(id, "retrying")

    sbd.stopSbd()
    try sbd.set("hosts", to: [host: Instance.perSessionHost()])
    try sbd.startSbd()
    try sbd.advanceClock(2 * Instance.minute)
    let retry = try sbd.waitForBoxEvent(id, "retrying", 2)
    try sbd.advanceClock(2 * Instance.minute)

    #expect(retry.data["error"]?.string?.contains("has no origin on github.com for PostHog/other") == true, "\(retry)")
    #expect(sbd.stubCalls(in: sbd.perSessionSB(kid)).isEmpty)
    #expect(try sbd.get(id).claudePid == nil)
  }

  /// The checkout holds the repository that the session was started for, so another name for its folder in config.json
  /// doesn't stop the session.
  @Test func aCheckoutOfTheSessionsRepositoryStartsClaudeAfterTheReposGaveItsFolderAway() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.setBoxTool("begin.error", "Coder is unreachable\n")
    let id = try spawnKid(sbd, "PostHog/posthog")
    _ = try sbd.waitForBoxEvent(id, "retrying")

    sbd.stopSbd()
    try sbd.clearBoxTool("begin.error")
    try sbd.set(
      "hosts", to: [host: Instance.perSessionHost(["repos": ["PostHog/other": .string(Instance.posthogFolder)]])])
    try sbd.startSbd()
    try sbd.advanceClock(6 * Instance.minute)

    try sbd.waitFor(id, "the reply once the box runs", timeout: 60) { $0.lastReply == "Done: hello" }
  }

  /// One origin can't be on github.com for both repositories that share a folder. The spawn is for the repository that
  /// the checkout holds, so only the other one's name causes the refusal.
  @Test func aSpawnInAFolderThatTwoRepositoriesShareStartsNoClaude() throws {
    let folder = JSON.string(Instance.posthogFolder)
    let sbd = try Instance.remoteBoxes(host: ["repos": ["PostHog/other": folder, "PostHog/posthog": folder]])
    let id = try spawnKid(sbd, "PostHog/posthog")
    let retry = try sbd.waitForBoxEvent(id, "retrying")
    try sbd.advanceClock(2 * Instance.minute)

    #expect(retry.data["error"]?.string?.contains("has no origin on github.com for PostHog/other") == true, "\(retry)")
    #expect(sbd.stubCalls(in: sbd.perSessionSB("devbox-tester-kid")).isEmpty)
    #expect(try sbd.get(id).claudePid == nil)
  }

  /// A record that an older sbd stored names no repository. When the host's repos still name the checkout's repository
  /// for the folder, the session starts.
  @Test func aRecordWithoutARepositoryStartsClaudeWhenTheReposStillNameItsFolder() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.setBoxTool("begin.error", "Coder is unreachable\n")
    let id = try spawnKid(sbd, "PostHog/posthog")
    _ = try sbd.waitForBoxEvent(id, "retrying")

    sbd.stopSbd()
    try sbd.clearBoxTool("begin.error")
    try removeSavedRepositories(sbd, id)
    try sbd.startSbd()
    try sbd.advanceClock(6 * Instance.minute)

    try sbd.waitFor(id, "the reply once the box runs", timeout: 60) { $0.lastReply == "Done: hello" }
  }

  /// A record that an older sbd stored names no repository, so the host's repos name it. When they name none for the
  /// folder, the checkout can't show which repository it must hold, so sbd refuses it.
  @Test func aRecordWithoutARepositoryStartsNoClaudeWhenTheReposNoLongerNameItsFolder() throws {
    let sbd = try Instance.remoteBoxes(host: ["repos": ["PostHog/other": .string(Instance.posthogFolder)]])
    let kid = "devbox-tester-kid"
    let id = try spawnKid(sbd, "PostHog/other")
    _ = try sbd.waitForBoxEvent(id, "retrying")

    sbd.stopSbd()
    try removeSavedRepositories(sbd, id)
    try sbd.set("hosts", to: [host: Instance.perSessionHost(["repos": ["PostHog/other": "~/other"]])])
    try sbd.startSbd()
    try sbd.advanceClock(2 * Instance.minute)
    let retry = try sbd.waitForBoxEvent(id, "retrying", 2)
    try sbd.advanceClock(2 * Instance.minute)

    #expect(retry.data["error"]?.string?.contains("no longer name ~/posthog") == true, "\(retry)")
    #expect(sbd.stubCalls(in: sbd.perSessionSB(kid)).isEmpty)
    #expect(try sbd.get(id).claudePid == nil)
  }

  // MARK: The box's id

  /// A box's link connects only on a read of `coder list` from the last few seconds, so a workspace that took the
  /// box's name after an older read is never reached.
  @Test func aBoxLinkConnectsOnlyOnAFreshRead() throws {
    let sbd = try Instance.remoteBoxes(host: idleHost)
    let id = try idleClosedBoxSession(sbd)
    let masters = sbd.sshStubMasters().count
    let other = "other-\(UUID().uuidString.lowercased())"

    try sbd.setCoderWorkspace(Instance.boxWorkspace, Instance.coderWorkspace("running", build: 1, id: other))
    try sbd.advanceClock(10_000)
    try sbd.sb("send", id, "again")
    let failed = try sbd.waitForBoxEvent(id, "failed")

    #expect(failed.data["error"]?.string?.contains("with an id other than the one sbd recorded") == true, "\(failed)")
    #expect(sbd.sshStubMasters().count == masters, "\(sbd.sshStubMasters().dropFirst(masters))")
  }

  /// A read that lists the box's name with another id while the box's link is up closes the link, because sbd can't
  /// show that the connection reached the box that it created.
  @Test func aReadThatListsAnotherIdClosesTheBoxLink() throws {
    let sbd = try Instance.remoteBoxes()
    let id = try sbd.readyBoxSession()
    let other = "other-\(UUID().uuidString.lowercased())"

    try sbd.setCoderWorkspace(Instance.boxWorkspace, Instance.coderWorkspace("running", build: 1, id: other))
    try sbd.advanceClock(31_000)
    try sbd.waitFor(id, "the box's link to close", timeout: 30) { $0.link == .disconnected }
    let failed = try sbd.waitForBoxEvent(id, "failed")
    let masters = sbd.sshStubMasters().count
    for _ in 0..<3 { try sbd.advanceClock(31_000) }

    #expect(failed.data["error"]?.string?.contains("with an id other than the one sbd recorded") == true, "\(failed)")
    #expect(sbd.sshStubMasters().count == masters, "\(sbd.sshStubMasters().dropFirst(masters))")
  }

  /// hogli creates a workspace that Coder no longer lists. A start of a ready box whose workspace went before hogli
  /// read Coder leaves a new workspace, which sbd neither starts nor connects to, and the line says how to delete it.
  @Test func aStartThatCreatedANewWorkspaceSaysSoAndConnectsNothing() throws {
    let sbd = try Instance.remoteBoxes(host: idleHost)
    let id = try idleClosedBoxSession(sbd)
    try stopTheSessionsBox(sbd)
    let recorded = sbd.coderId(Instance.boxWorkspace)
    let masters = sbd.sshStubMasters().count
    try sbd.holdBoxTool("begin")

    try sbd.sb("send", id, "again")
    try sbd.waitForHogliRuns(2)
    try sbd.setCoderWorkspace(Instance.boxWorkspace, nil)
    try sbd.openBoxGate("begin")
    let failed = try sbd.waitForBoxEvent(id, "failed")
    for _ in 0..<3 { try sbd.advanceClock(31_000) }

    let error = failed.data["error"]?.string ?? ""
    #expect(error.contains("hogli created a new \(Instance.boxWorkspace)"), "\(failed)")
    #expect(error.contains("`coder delete \(Instance.boxWorkspace) --yes`"), "\(failed)")
    #expect(sbd.coderId(Instance.boxWorkspace) != recorded)
    #expect(sbd.hogliLog().count == 2, "\(sbd.hogliLog())")
    #expect(sbd.sshStubMasters().count == masters, "\(sbd.sshStubMasters().dropFirst(masters))")
  }

  /// `coder list` lists only the workspaces of Coder's login, so a list after the login changed says nothing about
  /// the box, and `rm` keeps the session.
  @Test func rmAfterTheCoderLoginChangedKeepsTheSession() throws {
    let sbd = try Instance.remoteBoxes(host: idleHost)
    let id = try idleClosedBoxSession(sbd)
    try sbd.setCoderWorkspace(
      Instance.boxWorkspace,
      Instance.coderWorkspace("running", id: sbd.coderId(Instance.boxWorkspace), owner: Instance.coderUser))
    var state = sbd.coderState().object ?? [:]
    state["user"] = "other"
    try sbd.setCoderState(.object(state))
    try sbd.advanceClock(31_000)

    let r = try sbd.run("rm", id)

    #expect(r.status != 0, "\(text(r))")
    #expect(!r.stdout.contains("coder list no longer lists"), "\(text(r))")
    #expect(try sbd.client.sessions().map(\.id) == [id])
  }

  // MARK: Opens

  /// The open behind a saved retry lives in memory. A restart queues it again from the retry, so the retry runs and
  /// the session starts.
  @Test func aRestartKeepsTheOpenBehindASavedRetry() throws {
    let sbd = try Instance.remoteBoxes(host: idleHost)
    let id = try idleClosedBoxSession(sbd)
    try stopTheSessionsBox(sbd)
    try sbd.setBoxTool("start.error", Instance.capacityOutput)

    _ = try sbd.run("open", id)
    try sbd.waitForHogliRuns(2)
    _ = try sbd.waitFor(
      "the record's retryAt", fetch: { try sbd.storedSession(id)["box"]?["retryAt"] },
      until: { $0 != .null })
    sbd.stopSbd()
    try sbd.clearBoxTool("start.error")
    try sbd.startSbd()
    for _ in 0..<3 { try sbd.advanceClock(31_000) }
    let runsBeforeTheRetry = sbd.hogliLog().count
    try sbd.advanceClock(5 * Instance.minute)
    try sbd.waitFor(id, "the session's claude once the box runs", timeout: 60) {
      $0.link == .connected && $0.claudePid != nil
    }

    #expect(runsBeforeTheRetry == 2, "\(sbd.hogliLog())")
    #expect(sbd.hogliLog().count == 3, "\(sbd.hogliLog())")
  }

  /// An open after the creation stopped on a failed checkout starts the box that stopped since, then checks out the
  /// branch.
  @Test func openAfterAFailedCheckoutStartsTheBoxThatStoppedSince() throws {
    let sbd = try Instance.remoteBoxes(config: Instance.shortHostWait)
    try sbd.holdBoxTool("start")
    let id = try sbd.newBoxSession()
    let checkout = sbd.perSessionCheckout(Instance.boxWorkspace)
    try sbd.waitFor("hogli's clone", timeout: 30) { sbd.coderStatus(Instance.boxWorkspace) == "starting" }
    try sbd.git(checkout, "config", "remote.origin.uploadpack", "\(sbd.home.path)/no-such-upload-pack")
    try sbd.openBoxGate("start")
    _ = try sbd.waitForBoxEvent(id, "retrying")
    try sbd.advanceClock(61 * Instance.minute)
    _ = try sbd.waitForBoxEvent(id, "failed")

    try stopTheSessionsBox(sbd)
    try sbd.git(checkout, "config", "--unset", "remote.origin.uploadpack")
    let opened = try sbd.run("open", id)
    try sbd.waitForHogliRuns(2)
    try sbd.openBoxGate("start")
    try sbd.waitFor(id, "the reply once the box runs", timeout: 60) { $0.lastReply == "Done: hello" }

    #expect(opened.status == 0, "\(text(opened))")
    #expect(sbd.hogliLog().count == 2, "\(sbd.hogliLog())")
    #expect(sbd.coderStatus(Instance.boxWorkspace) == "running")
  }

  /// An open after the creation stopped refuses a workspace that took the box's name, and neither its Needs you line
  /// nor `sb rm` gives a delete command for it, because sbd can't show that it is the session's box.
  @Test func openAfterAFailedCheckoutRefusesAWorkspaceWithAnotherId() throws {
    let sbd = try Instance.remoteBoxes(config: Instance.shortHostWait)
    try sbd.holdBoxTool("start")
    let id = try sbd.newBoxSession()
    let checkout = sbd.perSessionCheckout(Instance.boxWorkspace)
    try sbd.waitFor("hogli's clone", timeout: 30) { sbd.coderStatus(Instance.boxWorkspace) == "starting" }
    try sbd.git(checkout, "config", "remote.origin.uploadpack", "\(sbd.home.path)/no-such-upload-pack")
    try sbd.openBoxGate("start")
    _ = try sbd.waitForBoxEvent(id, "retrying")
    try sbd.advanceClock(61 * Instance.minute)
    _ = try sbd.waitForBoxEvent(id, "failed")
    let other = "other-\(UUID().uuidString.lowercased())"
    try sbd.setCoderWorkspace(Instance.boxWorkspace, Instance.coderWorkspace("stopped", build: 1, id: other))
    try sbd.advanceClock(31_000)

    let opened = try sbd.run("open", id)
    let refused = try sbd.waitForBoxEvent(id, "failed", 2)
    let removed = try sbd.run("rm", id)

    #expect(opened.status == 0, "\(text(opened))")
    let line = refused.data["error"]?.string ?? ""
    #expect(line.contains("with an id other than the one sbd recorded"), "\(refused)")
    #expect(line.contains("sb rm \(id)"), "\(refused)")
    #expect(!line.contains("coder delete"), "\(refused)")
    #expect(sbd.hogliLog().count == 1, "\(sbd.hogliLog())")
    #expect(removed.status == 0, "\(text(removed))")
    #expect(removed.stdout.contains("left that workspace alone"), "\(text(removed))")
    #expect(!removed.stdout.contains("coder delete"), "\(text(removed))")
  }

  // MARK: Removal

  /// A perSession host has no `sb host connect`, so the refusal names the open that starts the box.
  @Test func rmOfAStoppedBoxNamesOpen() throws {
    let sbd = try Instance.remoteBoxes(host: idleHost)
    let id = try idleClosedBoxSession(sbd)
    try stopTheSessionsBox(sbd)

    let r = try sbd.run("rm", id)

    #expect(r.status == 1, "\(text(r))")
    #expect(
      r.stderr.contains("\(Instance.boxWorkspace) is stopped. Run `sb open \(id)` to start it"), "\(r.stderr)")
    #expect(!r.stderr.contains("sb host connect"), "\(r.stderr)")
    #expect(try sbd.client.sessions().map(\.id) == [id])
    #expect(sbd.hogliLog().count == 1)
    #expect(sbd.coderStatus(Instance.boxWorkspace) == "stopped")
  }

  /// An open starts a stopped box whatever `autoStart` says. The removal then keeps the box.
  @Test func openStartsAStoppedBoxWithAutoStartOffAndRmKeepsIt() throws {
    let sbd = try Instance.remoteBoxes(host: idleHost.merging(["autoStart": false]) { $1 })
    let id = try idleClosedBoxSession(sbd)
    try stopTheSessionsBox(sbd)

    let opened = try sbd.run("open", id)
    try sbd.waitForHogliRuns(2)
    try sbd.waitFor(id, "claude to run once the box runs", timeout: 60) { $0.claudePid != nil }
    let removed = try sbd.run("rm", id)

    #expect(opened.status == 0, "\(text(opened))")
    #expect(sbd.hogliLog().count == 2, "\(sbd.hogliLog())")
    #expect(sbd.hogliLog().last == ["devbox:start", "feat-x", "--region", "us-east-1"], "\(sbd.hogliLog())")
    #expect(sbd.autostarts().isEmpty, "\(sbd.autostarts())")
    #expect(removed.status == 0, "\(text(removed))")
    #expect(removed.stdout.contains(keptLine), "\(text(removed))")
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.coderDeletes().isEmpty)
  }

  @Test func rmRefusesWhileHogliRuns() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.holdBoxTool("start")
    let id = try sbd.newBoxSession()
    try sbd.waitForHogliRuns(1)

    let plain = try sbd.run("rm", id)
    let worktree = try sbd.run("rm", id, "--worktree")
    let sessions = try sbd.client.sessions().map(\.id)
    try sbd.openBoxGate("start")

    #expect(plain.status == 1, "\(text(plain))")
    #expect(plain.stderr.contains("its box is being created"), "\(plain.stderr)")
    #expect(worktree.status != 0, "\(text(worktree))")
    #expect(sessions == [id])
    #expect(sbd.coderDeletes().isEmpty)
  }

  // MARK: The live cap

  @Test func liveCapCountsClaudesAcrossBoxes() throws {
    let sbd = try Instance.remoteBoxes(host: ["liveCap": 1])
    let a = try sbd.readyBoxSession("tester/feat-a")

    let b = try sbd.newBoxSession("tester/feat-b")
    let queued = try sbd.waitFor(b, "the queued start on the second box", timeout: 60) {
      $0.claudePid == nil && $0.reason.contains("queued") && $0.reason.contains("1 of 1")
    }
    let ranOnB = sbd.stubCalls(in: sbd.perSessionSB("devbox-tester-feat-b")).count
    // sbd stops an idle claude itself to free the slot, so this stop can find a's claude already stopped.
    let stop = try sbd.run("stop", a)
    #expect(
      stop.status == 0 || stop.stderr.contains("the claude process changed")
        || stop.stderr.contains("is not running"), "\(text(stop))")
    try sbd.waitFor(a, "the first box's claude to stop", timeout: 30) { $0.claudePid == nil && !$0.live }
    try sbd.waitFor(b, "the second box's reply once a slot frees", timeout: 60) { $0.lastReply == "Done: hello" }

    #expect(queued.claudePid == nil)
    #expect(ranOnB == 0)
    #expect(sbd.coderStatus("devbox-tester-feat-b") == "running")
  }

  // MARK: Review fixes

  /// The box's checkout must have a remote for each repository that `repos` gives its folder, so a spawn for a
  /// repository never runs its prompt in another repository's checkout.
  @Test func aSpawnWhoseCheckoutLacksTheRepositoryStartsNoClaude() throws {
    let sbd = try Instance.remoteBoxes(host: ["repos": ["PostHog/other": .string(Instance.posthogFolder)]])
    let kid = "devbox-tester-kid"

    let r = try sbd.run(
      ["spawn", "--host", host, "--repo", "PostHog/other", "--branch", "tester/kid", "--prompt", "hello", "--json"],
      timeout: 30)
    let id = try sbd.id(of: try #require(JSON.parse(r.stdout), "\(text(r))"))
    let retry = try sbd.waitForBoxEvent(id, "retrying")
    try sbd.advanceClock(2 * Instance.minute)

    #expect(retry.data["error"]?.string?.contains("has no origin on github.com for PostHog/other") == true, "\(retry)")
    #expect(sbd.stubCalls(in: sbd.perSessionSB(kid)).isEmpty)
    #expect(try sbd.get(id).claudePid == nil)
  }

  /// An attempt whose checkout fails records `box retrying`. The retry that checks out the branch on the same
  /// connection records `link_up`, which clears the box's reason.
  @Test func aCheckoutThatSucceedsOnARetryClearsTheStartingReason() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.holdBoxTool("start")
    let id = try sbd.newBoxSession()
    let checkout = sbd.perSessionCheckout(Instance.boxWorkspace)
    try sbd.waitFor("hogli's clone", timeout: 30) { sbd.coderStatus(Instance.boxWorkspace) == "starting" }

    try sbd.git(checkout, "config", "remote.origin.uploadpack", "\(sbd.home.path)/no-such-upload-pack")
    try sbd.openBoxGate("start")
    let retry = try sbd.waitForBoxEvent(id, "retrying")
    try sbd.git(checkout, "config", "--unset", "remote.origin.uploadpack")
    try sbd.advanceClock(Instance.minute + 1_000)
    try sbd.waitFor(id, "the reply once the checkout runs", timeout: 60) { $0.lastReply == "Done: hello" }
    let kinds = try sbd.events(id).map(\.kind)

    #expect(retry.data["error"]?.string?.contains("git fetch origin") == true, "\(retry)")
    #expect(try sbd.get(id).reason != startingReason)
    #expect(
      (kinds.lastIndex(of: "link_up") ?? -1) > (kinds.lastIndex(of: "box") ?? Int.max), "\(kinds)")
  }

  /// A ready box's record holds its id. A workspace that `coder list` lists under the box's name with another id is
  /// not the box, so sbd neither starts it nor opens a link to it.
  @Test(arguments: ["running", "stopped"])
  func aWorkspaceWithAnotherIdIsNeitherStartedNorConnected(status: String) throws {
    let sbd = try Instance.remoteBoxes(host: idleHost)
    let id = try idleClosedBoxSession(sbd)
    let masters = sbd.sshStubMasters().count
    let other = "other-\(UUID().uuidString.lowercased())"

    try sbd.setCoderWorkspace(Instance.boxWorkspace, Instance.coderWorkspace(status, build: 1, id: other))
    try sbd.advanceClock(31_000)
    try sbd.sb("send", id, "again")
    let failed = try sbd.waitForBoxEvent(id, "failed")
    for _ in 0..<3 { try sbd.advanceClock(31_000) }

    #expect(failed.data["error"]?.string?.contains("with an id other than the one sbd recorded") == true, "\(failed)")
    #expect(sbd.sshStubMasters().count == masters, "\(sbd.sshStubMasters().dropFirst(masters))")
    #expect(sbd.hogliLog().count == 1)
    #expect(sbd.coderId(Instance.boxWorkspace) == other)
  }

  /// The start schedule of a ready box lives in its record, so a restart keeps the retry's time.
  @Test func aRestartKeepsTheStartScheduleOfAReadyBox() throws {
    let sbd = try Instance.remoteBoxes(host: idleHost)
    let id = try idleClosedBoxSession(sbd)
    try stopTheSessionsBox(sbd)
    try sbd.setBoxTool("start.error", Instance.capacityOutput)

    _ = try sbd.run("open", id)
    try sbd.waitForHogliRuns(2)
    _ = try sbd.waitFor(
      "the record's retryAt", fetch: { try sbd.storedSession(id)["box"]?["retryAt"] },
      until: { $0 != .null })
    sbd.stopSbd()
    try sbd.clearBoxTool("start.error")
    try sbd.startSbd()
    try sbd.sb("send", id, "after the restart")
    for _ in 0..<3 { try sbd.advanceClock(31_000) }
    let runsBeforeTheRetry = sbd.hogliLog().count
    try sbd.advanceClock(5 * Instance.minute)
    try sbd.waitFor(id, "the reply after the retry", timeout: 60) { $0.lastReply == "Done: after the restart" }

    #expect(runsBeforeTheRetry == 2, "\(sbd.hogliLog())")
    #expect(sbd.hogliLog().count == 3, "\(sbd.hogliLog())")
  }

  /// A ready box that Coder no longer lists holds nothing of the session, so `rm` forgets the session without it.
  @Test func rmOfAReadyBoxThatCoderNoLongerListsForgetsTheSession() throws {
    let sbd = try Instance.remoteBoxes(host: idleHost)
    let id = try idleClosedBoxSession(sbd)
    let masters = sbd.sshStubMasters().count
    try sbd.setCoderWorkspace(Instance.boxWorkspace, nil)
    try sbd.advanceClock(31_000)

    let r = try sbd.run("rm", id)

    #expect(r.status == 0, "\(text(r))")
    #expect(
      r.stdout.contains("coder list no longer lists \(Instance.boxWorkspace), so sbd removed the session"),
      "\(text(r))")
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.sshStubMasters().count == masters)
    #expect(sbd.hogliLog().count == 1)
  }

  /// The removal job of `sb rm --done` keeps the line that `sb rm` prints for a ready box that Coder no longer
  /// lists.
  @Test func rmDoneOfAReadyBoxThatCoderNoLongerListsPrintsTheLine() throws {
    let sbd = try Instance.remoteBoxes(host: idleHost)
    let id = try idleClosedBoxSession(sbd)
    try sbd.setCoderWorkspace(Instance.boxWorkspace, nil)
    try sbd.advanceClock(31_000)
    try sbd.sb("done", id)

    let r = try sbd.run(["rm", "--done", "--yes"], timeout: 120)

    #expect(r.stdout.contains("coder list no longer lists \(Instance.boxWorkspace)"), "\(text(r))")
    #expect(try sbd.client.sessions().isEmpty)
  }

  /// The removal job of `sb rm --done` keeps the line that says that sbd kept the box of a session whose host
  /// config.json no longer lists.
  @Test func rmDoneOfABoxOnAnUnlistedHostPrintsTheKeptLine() throws {
    let sbd = try Instance.remoteBoxes()
    let id = try sbd.readyBoxSession()
    try sbd.stop(id)
    sbd.stopSbd()
    try sbd.set("hosts", to: [:])
    try sbd.startSbd()
    try sbd.sb("done", id)

    let r = try sbd.run(["rm", "--done", "--yes"], timeout: 120)

    #expect(r.stdout.contains(keptLine), "\(text(r))")
    #expect(try sbd.client.sessions().isEmpty)
  }

  /// The removal uses the box's site to remove the session's launcher folder, so the site outlives the forget.
  @Test func rmOfAReadyBoxRemovesTheSessionFolderOnTheBox() throws {
    let sbd = try Instance.remoteBoxes()
    let id = try sbd.readyBoxSession()
    try sbd.stop(id)
    let folder = "\(sbd.perSessionSB(Instance.boxWorkspace))/sessions/\(id)"
    let before = FileManager.default.fileExists(atPath: folder)

    let r = try sbd.run("rm", id)

    #expect(before)
    #expect(r.status == 0, "\(text(r))")
    #expect(r.stdout.contains(keptLine), "\(text(r))")
    #expect(!FileManager.default.fileExists(atPath: folder))
    #expect(try sbd.client.sessions().isEmpty)
  }
}
