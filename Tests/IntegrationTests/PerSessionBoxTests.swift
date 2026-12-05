import Foundation
import SwitchboardCore
import Testing

private let host = Instance.boxesHostName
private let branch = "tester/feat-x"
private let workspace = "devbox-tester-feat-x"
private let minute: Int64 = 60_000
private let createArgv = ["devbox:start", "feat-x", "--no-start-app", "--region", "us-east-1"]
private let startingReason = "Starting \(workspace)"
private let boxSocketRefusal = "a session on a per-session box can't start sessions. Start them from the Mac"

/// What hogli prints when Coder has no capacity. hogli prints its error last, in red.
private let capacityOutput =
  "Waiting for the build...\n\u{1B}[31mVcpuLimitExceeded: no c7i.4xlarge capacity in us-east-1\u{1B}[0m\n"

/// A region of the host, the workspace that a session on `branch` gets there, and hogli's argv that creates it.
private let regions: [(String?, String, [String])] = [
  (nil, workspace, createArgv),
  ("eu-central-1", "\(workspace)-eu", ["devbox:start", "feat-x", "--no-start-app", "--region", "eu-central-1"]),
]

/// A perSession hogli host gives each session its own box, which hogli-stub creates from the branch's label with its
/// own home under `ssh-stub/homes`. sbd checks the branch out in the box's `~/posthog`, runs one link and one socket
/// per box, and launches claude once the box runs.
@Suite(.blocking(timeLimit: .seconds(300))) struct PerSessionBoxTests {
  // MARK: Fixtures

  private func waitForHogliRuns(_ sbd: Instance, _ count: Int) throws {
    try sbd.waitFor("hogli's run \(count)", timeout: 30) { sbd.hogliLog().count >= count }
  }

  @discardableResult
  private func waitForBoxEvent(_ sbd: Instance, _ id: String, _ state: String) throws -> Event {
    try sbd.waitFor(
      "a box event with state \(state) for \(id)", timeout: 30,
      fetch: { try sbd.events(id, kind: "box").last { $0.data["state"]?.string == state } }, until: { _ in true })
  }

  /// Starts a session on its own box, and returns its id once `sb new` returned.
  private func newSession(_ sbd: Instance, _ branch: String = branch, prompt: String = "hello") throws -> String {
    let r = try sbd.newOnBoxes(branch, ["--prompt", prompt])
    try #require(r.status == 0, "\(text(r))")
    return try sbd.id(of: try #require(JSON.parse(r.stdout), "\(r.stdout)"))
  }

  /// A session whose box was created and whose claude answered the prompt.
  private func readySession(_ sbd: Instance, _ branch: String = branch, prompt: String = "hello") throws -> String {
    let id = try newSession(sbd, branch, prompt: prompt)
    try sbd.waitFor(id, "the first reply on the new box", timeout: 60) {
      $0.lastReply == "Done: \(prompt)" && $0.claudePid != nil
    }
    return id
  }

  private func sessionIds(_ answer: JSON?) -> [String] {
    (answer?["result"]?.array ?? []).compactMap { $0["id"]?.string }
  }

  private func modified(_ path: String) throws -> Date {
    try #require(try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)
  }

  // MARK: Creating the box

  @Test func newReturnsAtOnceWithTheStartingReason() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.holdBoxTool("start")

    let r = try sbd.newOnBoxes(branch, ["--prompt", "hello"])
    try #require(r.status == 0, "\(text(r))")
    try waitForHogliRuns(sbd, 1)
    let summary = JSON.parse(r.stdout)
    try sbd.openBoxGate("start")

    #expect(summary?["host"] == .string(host), "\(r.stdout)")
    #expect(summary?["box"] == .string(workspace), "\(r.stdout)")
    #expect(summary?["reason"] == .string(startingReason), "\(r.stdout)")
  }

  @Test(arguments: regions)
  func itCreatesTheBoxWithItsLabelNoStartAppAndRegion(region: String?, name: String, argv: [String]) throws {
    let sbd = try Instance.remoteBoxes(host: region.map { ["region": .string($0)] } ?? [:])

    let id = try readySession(sbd)

    #expect(sbd.hogliLog() == [argv])
    #expect(sbd.coderState()["workspaces"]?.object.map { Array($0.keys) } == [name])
    #expect(sbd.coderStatus(name) == "running")
    #expect(try sbd.summaryJSON(id)["box"] == .string(name))
  }

  @Test func itRecordsTheWorkspaceAndItsId() throws {
    let sbd = try Instance.remoteBoxes()

    let id = try readySession(sbd)
    let box = try sbd.storedSession(id)["box"]

    #expect(box?["workspace"] == .string(workspace), "\(box?.text ?? "no box")")
    #expect(box?["id"]?.string == sbd.coderId(workspace), "\(box?.text ?? "no box")")
    #expect(box?["id"]?.string?.isEmpty == false, "\(box?.text ?? "no box")")
    #expect(box?["ran"] == true, "\(box?.text ?? "no box")")
    #expect(box?["deletedAt"] == nil || box?["deletedAt"] == .null, "\(box?.text ?? "no box")")
  }

  @Test func itChecksOutAnExistingRemoteBranch() throws {
    let sbd = try Instance.remoteBoxes()
    let name = "devbox-tester-existing"

    let id = try readySession(sbd, Instance.existingBranch)
    let checkout = sbd.perSessionCheckout(name)

    #expect(try sbd.git(checkout, "branch", "--show-current") == Instance.existingBranch)
    #expect(
      try sbd.git(checkout, "rev-parse", "HEAD")
        == sbd.git(sbd.posthogOrigin, "rev-parse", "refs/heads/\(Instance.existingBranch)"))
    #expect(try real(sbd.get(id).cwd) == real(checkout))
  }

  @Test func itCreatesANewBranchAtTheBoxHead() throws {
    let sbd = try Instance.remoteBoxes()

    let id = try readySession(sbd)
    let checkout = sbd.perSessionCheckout(workspace)

    #expect(try sbd.git(checkout, "branch", "--show-current") == branch)
    #expect(try sbd.git(checkout, "rev-parse", "HEAD") == sbd.git(sbd.posthogOrigin, "rev-parse", "refs/heads/main"))
    #expect(try real(sbd.get(id).cwd) == real(checkout))
  }

  @Test func itLaunchesClaudeWithThePromptOnceTheBoxRuns() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.holdBoxTool("start")

    let id = try newSession(sbd)
    try waitForHogliRuns(sbd, 1)
    for _ in 0..<3 { try sbd.advanceClock(31_000) }
    let whileCreating = sbd.stubCalls(in: sbd.perSessionSB(workspace)).count
    let held = try sbd.get(id)
    try sbd.openBoxGate("start")
    let replied = try sbd.waitFor(id, "the reply once the box runs", timeout: 60) { $0.lastReply == "Done: hello" }

    #expect(whileCreating == 0)
    #expect(held.claudePid == nil)
    #expect(held.reason == startingReason, "\(held.reason)")
    #expect(replied.claudePid != nil)
    #expect(sbd.stubCalls(in: sbd.perSessionSB(workspace)).count >= 1)
    #expect(sbd.boxStubCalls().isEmpty, "a claude ran in the shared box's home")
  }

  @Test func aNewBoxGetsTheBoxCreatedMarker() throws {
    let sbd = try Instance.remoteBoxes()

    _ = try readySession(sbd)
    let marker = "\(sbd.perSessionSB(workspace))/box-created"

    #expect(FileManager.default.fileExists(atPath: marker))
    #expect(try modified(marker) <= modified("\(sbd.perSessionCheckout(workspace))/.git/HEAD"))
  }

  // MARK: One link and one socket per box

  @Test func eachBoxHasItsOwnLinkAndSocket() throws {
    let sbd = try Instance.remoteBoxes()

    let a = try readySession(sbd, "tester/feat-a")
    let b = try readySession(sbd, "tester/feat-b")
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
    let a = try readySession(sbd, "tester/feat-a")
    let b = try readySession(sbd, "tester/feat-b")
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

  @Test func aBoxsSbListsOnlyItsOwnSessionThroughTheCliRequest() throws {
    let sbd = try Instance.remoteBoxes()
    let a = try readySession(sbd, "tester/feat-a")
    _ = try readySession(sbd, "tester/feat-b")

    let ls = try sbd.perSessionSb("devbox-tester-feat-a", ["ls", "--json"], env: ["SB_SESSION_ID": a])

    #expect(ls.status == 0, "\(text(ls))")
    #expect((JSON.parse(ls.stdout)?.array ?? []).compactMap { $0["id"]?.string } == [a], "\(ls.stdout)")
  }

  /// A child of a session on a box would get a billed box of its own, which its parent's box can't see. Every way a
  /// program on the box can ask for a session is refused.
  @Test func aBoxSocketCantStartASession() throws {
    let sbd = try Instance.remoteBoxes()
    let a = try readySession(sbd)
    let socket = sbd.boxSocket(session: a)
    let claude = ["SB_SESSION_ID": a, "CLAUDECODE": "1"]
    let runs = sbd.hogliLog().count

    let cliNew = try sbd.perSessionSb(workspace, ["new", "~/posthog", "--branch", "tester/kid", "--json"], env: claude)
    let cliSpawn = try sbd.perSessionSb(
      workspace, ["spawn", "--repo", "PostHog/posthog", "--branch", "tester/kid", "--prompt", "p", "--json"],
      env: claude)
    let rawNew = try sbd.sendLine(
      Instance.requestLine("new", ["path": "~/posthog", "branch": "tester/kid"]), to: socket)
    let rawSpawn = try sbd.sendLine(
      Instance.requestLine("spawn", ["repository": "PostHog/posthog", "branch": "tester/kid", "prompt": "p"]),
      to: socket)

    for r in [cliNew, cliSpawn] {
      #expect(r.status == 1, "\(text(r))")
      #expect(r.stderr.contains(boxSocketRefusal), "\(r.stderr)")
    }
    for answer in [rawNew, rawSpawn] {
      #expect(answer?["ok"] == false, "\(answer?.text ?? "no answer")")
      #expect(answer?["error"]?.string?.contains(boxSocketRefusal) == true, "\(answer?.text ?? "no answer")")
    }
    #expect(try sbd.client.sessions().map(\.id) == [a])
    #expect(sbd.hogliLog().count == runs)
  }

  // MARK: What sb new and sb spawn take

  @Test(arguments: ["running", "stopped", "failed"])
  func newRefusesAWorkspaceThatAlreadyExists(status: String) throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.setCoderWorkspace(workspace, Instance.coderWorkspace(status, build: 1))
    let before = sbd.coderState()

    let r = try sbd.newOnBoxes(branch)

    #expect(r.status == 1, "\(text(r))")
    #expect(
      r.stderr.contains("\(workspace) already exists, and sbd didn't create it for this session"), "\(r.stderr)")
    #expect(r.stdout.isEmpty)
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.hogliLog().isEmpty)
    #expect(sbd.coderDeletes().isEmpty)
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

  /// The folder must be a value of the host's `repos` as typed, because the box doesn't exist yet to resolve it.
  @Test(arguments: ["~/other", "~/posthog/", "~/posthog/sub", "~/./posthog", "/home/tester/posthog", "posthog"])
  func newRefusesAFolderNotInRepos(folder: String) throws {
    let sbd = try Instance.remoteBoxes()

    let r = try sbd.newOnBoxes(branch, folder: folder)

    #expect(r.status == 1, "\(text(r))")
    #expect(!r.stderr.isEmpty)
    #expect(r.stdout.isEmpty)
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.hogliLog().isEmpty)
    #expect(sbd.coderState()["workspaces"]?.object?.isEmpty == true)
  }

  @Test func newRefusesWorktree() throws {
    let sbd = try Instance.remoteBoxes()

    let r = try sbd.newOnBoxes(branch, ["--worktree"])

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
    _ = try newSession(sbd, "tester/feat-a")
    _ = try newSession(sbd, "tester/feat-b")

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
    try sbd.setBoxTool("start.error", capacityOutput)
    let id = try newSession(sbd)
    try waitForBoxEvent(sbd, id, "retrying")

    sbd.stopSbd()
    try sbd.clearBoxTool("start.error")
    try sbd.startSbd()
    for _ in 0..<3 { try sbd.advanceClock(31_000) }
    let runsBeforeTheRetry = sbd.hogliLog().count
    try sbd.advanceClock(5 * minute)
    try sbd.waitFor(id, "the reply once the box runs", timeout: 60) { $0.lastReply == "Done: hello" }
    let runsWhenReady = sbd.hogliLog().count
    let recorded = try sbd.storedSession(id)["box"]?["id"]?.string
    sbd.stopSbd()
    try sbd.startSbd()
    // A restarted sbd's clock starts again at the real time, so it moves past the first run's events.
    try sbd.advanceClock(7 * minute)
    try sbd.sb("send", id, "after the restart")
    try sbd.waitFor(id, "the reply after the restart", timeout: 60) { $0.lastReply == "Done: after the restart" }

    #expect(runsBeforeTheRetry == 1)
    #expect(runsWhenReady == 2)
    #expect(sbd.hogliLog().count == 2)
    #expect(sbd.coderStatus(workspace) == "running")
    #expect(recorded != nil && recorded == sbd.coderId(workspace))
    #expect(try sbd.storedSession(id)["box"]?["id"]?.string == recorded)
    #expect(try sbd.summaryJSON(id)["box"] == .string(workspace))
  }

  /// A box that ran but whose link never connects tries its setup again each minute for an hour, then stops, closes
  /// its link, and needs the user.
  @Test func aBoxThatRanButNeverConnectsStopsAfterAnHour() throws {
    let sbd = try Instance.remoteBoxes(config: Instance.shortHostWait)
    try sbd.setSSHStub("refuse", "ssh: connect to host coder.\(workspace) port 22: Connection refused\n")
    let id = try newSession(sbd)
    _ = try waitForBoxEvent(sbd, id, "retrying")

    try sbd.advanceClock(61 * minute)
    _ = try waitForBoxEvent(sbd, id, "failed")
    let summary = try sbd.waitFor(id, "Needs you", timeout: 30) { $0.state == .needsYou }

    #expect(try sbd.storedSession(id)["box"]?["ran"] == true)
    #expect(summary.link != .connected)
    #expect(sbd.hogliLog().count == 1)
    #expect(sbd.coderDeletes().isEmpty)
  }

  // MARK: Removal

  @Test func plainRmKeepsAReadyBoxAndSaysSo() throws {
    let sbd = try Instance.remoteBoxes()
    let id = try readySession(sbd)

    let r = try sbd.run("rm", id)

    #expect(r.status == 0, "\(text(r))")
    #expect(
      r.stdout.contains(
        "Kept \(workspace). Delete it with `coder delete \(workspace) --yes` once you no longer need it."),
      "\(text(r))")
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.coderDeletes().isEmpty)
    #expect(sbd.coderStatus(workspace) == "running")
    #expect(!FileManager.default.fileExists(atPath: sbd.boxSocket(session: id)), "the box's site is still registered")
  }

  @Test func rmRefusesWhileHogliRuns() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.holdBoxTool("start")
    let id = try newSession(sbd)
    try waitForHogliRuns(sbd, 1)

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

  @Test func rmWorktreeOfAReadyBoxStillRefuses() throws {
    let sbd = try Instance.remoteBoxes()
    let id = try readySession(sbd)

    let r = try sbd.run("rm", id, "--worktree")

    #expect(r.status != 0, "\(text(r))")
    #expect(r.stderr.contains("deleting a per-session box comes in a later change"), "\(r.stderr)")
    #expect(try sbd.client.sessions().map(\.id) == [id])
    #expect(sbd.coderDeletes().isEmpty)
    #expect(sbd.coderStatus(workspace) == "running")
  }

  // MARK: The live cap

  @Test func liveCapCountsClaudesAcrossBoxes() throws {
    let sbd = try Instance.remoteBoxes(host: ["liveCap": 1])
    let a = try readySession(sbd, "tester/feat-a")

    let b = try newSession(sbd, "tester/feat-b")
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
}
