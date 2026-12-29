import Foundation
import SwitchboardCore
import Testing

/// The GitHub owner/name that `reclaim.repos` keys the test repo's settings by.
private let repository = "acme/widgets"
/// The ignore patterns of the test repo. `node_modules` has no trailing slash, because git treats a symlink as a file,
/// and a pattern with a slash would leave a symlinked `node_modules` untracked instead of ignored.
private let excludes = "node_modules\n.notes/\n.env\n.env.*\nscratch.bin\n"
/// The last line that the restore stub prints when it fails with status 3.
private let failedLine = "install failed with status 3"
private let message = "check the logs"

extension Instance {
  fileprivate var restoreStub: String { "\(home.path)/restore-stub" }
  /// Each line is the physical folder that one run of the restore stub ran in.
  fileprivate var restoreMarker: String { "\(home.path)/restore-marker" }
  /// The exit status of the next restore. The stub exits 0 when the file is missing.
  fileprivate var restoreExit: String { "\(home.path)/restore-exit" }
  /// The restore stub waits while this file exists, for at most 60 s.
  fileprivate var restoreHold: String { "\(home.path)/restore-hold" }
  /// The file in the home that `sleepingRestore` writes its pid to.
  fileprivate var restorePidFile: String { "restore.pid" }
  /// The acme/widgets checkout that `reclaimable` makes.
  fileprivate var widgets: String { "\(home.path)/widgets" }

  fileprivate func restoreRuns() -> [String] {
    ((try? String(contentsOfFile: restoreMarker, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
  }

  fileprivate func failRestores(with status: Int) throws {
    try "\(status)\n".write(toFile: restoreExit, atomically: true, encoding: .utf8)
  }

  /// The `reclaim` field of `sb get --json`, or nil when the session isn't reclaimed.
  fileprivate func reclaimField(_ id: String) throws -> JSON? {
    let field = try summaryJSON(id)["reclaim"]
    return field == .null ? nil : field
  }

  fileprivate func reclaimState(_ id: String) throws -> String? { try reclaimField(id)?["state"]?.string }

  fileprivate func reclaim(_ id: String, _ more: [String] = []) throws -> CommandResult {
    try run(["reclaim", id] + more + ["--json"])
  }

  /// Runs `sb reclaim` and requires that it succeeded and left the session reclaimed. A trash on another volume
  /// deletes the paths after the command returns, and the reclaim stays `reclaiming` until those deletes end.
  fileprivate func reclaimed(_ s: SessionSummary) throws {
    let r = try reclaim(s.id)
    try #require(r.status == 0, Comment(rawValue: text(r)))
    try waitFor("the reclaim", timeout: 30) { try reclaimState(s.id) == "reclaimed" }
  }

  fileprivate func reclaimEvents(_ id: String, _ kind: String, after mark: Int64 = 0) throws -> [Event] {
    try events(id, after: mark).filter { $0.kind == kind }
  }
}

private func write(_ path: String, _ text: String = "x") throws {
  try FileManager.default.createDirectory(
    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
  try text.write(toFile: path, atomically: true, encoding: .utf8)
}

/// The restore stub. It records the folder it runs in, prints two lines, waits while the hold file exists, and exits
/// with the status in the exit file.
private func restoreStub(_ sbd: Instance) -> String {
  """
  #!/bin/sh
  pwd -P >> '\(sbd.restoreMarker)'
  echo "installing packages"
  i=0
  while [ -e '\(sbd.restoreHold)' ] && [ $i -lt 600 ]; do sleep 0.1; i=$((i+1)); done
  status=$(cat '\(sbd.restoreExit)' 2>/dev/null || echo 0)
  if [ "$status" != 0 ]; then echo "install failed with status $status"; fi
  exit "$status"
  """
}

/// Replaces the restore stub with a shell that records its folder and pid and then waits on a 600 s sleep, as a
/// restore such as `pnpm i && pnpm build` waits on its commands. The kernel hides the environment of /bin/sh and
/// /bin/sleep, so sbd can find the orphaned restore only by the pid that it recorded.
private func sleepingRestore(_ sbd: Instance) throws {
  let script = """
    #!/bin/sh
    pwd -P >> '\(sbd.restoreMarker)'
    echo $$ > '\(sbd.home.path)/\(sbd.restorePidFile)'
    /bin/sleep 600
    """
  try script.write(toFile: sbd.restoreStub, atomically: true, encoding: .utf8)
}

/// An sbd with a fake GitHub and a `reclaim` section whose repo entry for acme/widgets runs the restore stub.
/// Restores run under `$SHELL -lc`, so sbd gets /bin/sh as its SHELL and never loads the user's login profile.
private func reclaimInstance(
  _ github: FakeGitHub, restore: Bool = true, reclaim more: [String: JSON] = [:], repo repoMore: [String: JSON] = [:],
  config extra: [String: JSON] = [:], accounts: [String] = []
) throws -> Instance {
  let config: [String: JSON] = [
    "github": [
      "gh": .string("\(FakeGitHub.fixtures)/gh-stub"), "url": .string(github.url), "pollSeconds": 0,
      "events": ["mode": "shadow"],
    ]
  ]
  let sbd = try Instance(accounts: accounts, config: config.merging(extra) { $1 }, startingSbd: false)
  try restoreStub(sbd).write(toFile: sbd.restoreStub, atomically: true, encoding: .utf8)
  try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sbd.restoreStub)
  var repoConfig: [String: JSON] = ["keep": [], "rebuildable": []]
  if restore { repoConfig["restore"] = .string(sbd.restoreStub) }
  repoConfig.merge(repoMore) { $1 }
  var reclaim: [String: JSON] = [
    "restoreTimeoutSeconds": 1800, "maxConcurrentRestores": 2,
    "keep": [".notes", ".env", ".env.*", ".claude/settings.local.json"],
    "repos": .object([repository: .object(repoConfig)]),
  ]
  reclaim.merge(more) { $1 }
  try sbd.set("reclaim", to: .object(reclaim))
  sbd.sbdEnvironment["SHELL"] = "/bin/sh"
  try sbd.startSbd()
  return sbd
}

/// A worktree session of acme/widgets after its first reply, with a `node_modules` of a few files, `.notes/plan.md`,
/// `.env`, and `.env.local`, all ignored. The session's shell pane is open. With `stopped`, its claude is stopped.
private func reclaimable(
  _ github: FakeGitHub, stopped: Bool = true, nodeModules: Bool = true, restore: Bool = true,
  reclaim more: [String: JSON] = [:], repo repoMore: [String: JSON] = [:], config extra: [String: JSON] = [:],
  accounts: [String] = []
) throws -> (Instance, SessionSummary) {
  let sbd = try reclaimInstance(
    github, restore: restore, reclaim: more, repo: repoMore, config: extra, accounts: accounts)
  let repo = try Repos.create(sbd.widgets, origin: "https://github.com/\(repository).git")
  try excludes.write(toFile: "\(repo)/.git/info/exclude", atomically: true, encoding: .utf8)
  let s = try reclaimableSession(sbd, stopped: stopped, nodeModules: nodeModules)
  return (sbd, s)
}

/// Another worktree session of the acme/widgets checkout that `reclaimable` made, on `branch`, with the same files.
private func reclaimableSession(
  _ sbd: Instance, branch: String = "haacked/feature", stopped: Bool = true, nodeModules: Bool = true
) throws -> SessionSummary {
  let s = try sbd.worktreeSession(sbd.widgets, branch: branch)
  try sbd.waitFor(s.id, "sbd's read of the repository") { $0.repository == repository }
  _ = try sbd.client.terminals(s.id)
  if nodeModules {
    try write("\(s.cwd)/node_modules/left-pad/index.js", "module.exports = pad")
    try write("\(s.cwd)/node_modules/left-pad/package.json", "{}")
    try write("\(s.cwd)/node_modules/.bin/left-pad", "#!/bin/sh")
  }
  try write("\(s.cwd)/.notes/plan.md", "the plan")
  try write("\(s.cwd)/.env", "SECRET=1")
  try write("\(s.cwd)/.env.local", "LOCAL=1")
  if stopped { try sbd.stop(s.id) }
  return s
}

/// A reclaimed session whose restore, started by a message, failed with status 3. The message stays held.
private func failedRestore(_ github: FakeGitHub) throws -> (Instance, SessionSummary) {
  let (sbd, s) = try reclaimable(github)
  try sbd.reclaimed(s)
  try sbd.failRestores(with: 3)
  try sbd.sb("send", s.id, message)
  try sbd.waitFor("the restore to fail", timeout: 30) { try sbd.reclaimState(s.id) == "failed" }
  return (sbd, s)
}

/// Resumes the session as an MCP server scoped to its project does, and moves the session out of that project while
/// git's `post-checkout` hook holds the checkout. sbd checks the scope again once the folder is back, so it refuses
/// the resume after a good checkout. It returns the resume's error.
private func resumeRefusedAfterTheCheckout(_ sbd: Instance, _ s: SessionSummary) throws -> String {
  let flags = try decode(GroupSummary.self, sbd.sb("group", "add", "--json", "Flags", s.id))
  try FileManager.default.removeItem(atPath: s.cwd)
  let repos = try Repos()
  let hold = try repos.holdCheckouts(in: sbd.widgets)
  let resumed = Outcome.detached {
    do {
      _ = try Client(home: sbd.home).call("resume", ["session": .string(s.id), "scope": .string(flags.id)])
      return "no error"
    } catch {
      return "\(error)"
    }
  }
  try sbd.waitFor("git to reach the post-checkout hook", timeout: 60) {
    if let early = resumed.result { throw TestError(description: "the resume ended before the checkout: \(early)") }
    return FileManager.default.fileExists(atPath: hold + ".held")
  }
  try sbd.sb("group", "move", s.id, "--ungrouped")
  try FileManager.default.removeItem(atPath: hold)
  try #require(resumed.done.wait(timeout: .now() + 30 * Instance.timeoutScale) == .success)
  let error = try #require(try resumed.result?.get())
  try #require(error.contains("is not in project"), Comment(rawValue: error))
  withExtendedLifetime(repos) {}
  return error
}

/// Runs `sb reclaim` and expects a refusal whose message holds one of `words`, with nothing reclaimed.
/// An unknown command prints the whole usage, which holds most words, so the refusal must not be that.
private func expectRefusal(_ sbd: Instance, _ s: SessionSummary, _ words: [String]) throws {
  let r = try sbd.reclaim(s.id)

  #expect(r.status != 0)
  #expect(!r.stderr.contains("unknown command"), Comment(rawValue: r.stderr))
  let said = r.stderr.lowercased()
  #expect(words.contains { said.contains($0.lowercased()) }, Comment(rawValue: r.stderr))
  #expect(try sbd.reclaimField(s.id) == nil)
  #expect(try sbd.reclaimEvents(s.id, "reclaimed").isEmpty)
  #expect(FileManager.default.fileExists(atPath: "\(s.cwd)/node_modules/left-pad/index.js"))
}

@Suite(.blocking(timeLimit: .seconds(180))) struct ReclaimGateTests {
  @Test func refusesARepoWithNoRestoreCommand() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, restore: false)

    try expectRefusal(sbd, s, ["restore command"])
  }

  @Test func refusesWhileClaudeRuns() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, stopped: false)
    try #require(try sbd.get(s.id).live)

    try expectRefusal(sbd, s, ["claude is running"])
  }

  @Test func refusesWhileATurnRuns() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, stopped: false)
    try sbd.sb("send", s.id, "slow 30")
    try sbd.waitFor("the turn to start") {
      try sbd.events(s.id).contains { $0.kind == "UserPromptSubmit" && $0.data["prompt"]?.string == "slow 30" }
    }

    try expectRefusal(sbd, s, ["turn"])
  }

  @Test func refusesAProcessWhoseFolderIsInsideTheWorktree() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sleep")
    p.arguments = ["600"]
    p.currentDirectoryURL = URL(fileURLWithPath: "\(s.cwd)/node_modules/left-pad")
    try p.run()
    defer { p.terminate() }

    try expectRefusal(sbd, s, ["\(p.processIdentifier)", "uses", "process"])
  }

  /// The exemption covers the session's idle shell only, not a command that the shell runs.
  @Test func refusesACommandRunningInTheSessionsShellPane() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, stopped: false)
    let t = try sbd.client.terminals(s.id)
    let pidFile = "\(sbd.home.path)/shell-child.pid"
    let command = "sh -c 'echo $$ > \(pidFile); exec sleep 600'"
    try #require(
      try runCommand(t.tmux, ["-S", t.socket, "send-keys", "-t", "=\(t.shell):", command, "Enter"]).status == 0)
    let pid = try sbd.waitFor("the shell's command", fetch: { sbd.stubPid("shell-child.pid") }, until: { _ in true })
    try sbd.stop(s.id)

    try expectRefusal(sbd, s, ["\(pid)", "uses", "process"])
  }

  /// The command took the shell's place with `exec`, so the pane's process has no child.
  @Test func refusesACommandThatReplacedTheSessionsShell() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, stopped: false)
    let t = try sbd.client.terminals(s.id)
    try #require(
      try runCommand(t.tmux, ["-S", t.socket, "send-keys", "-t", "=\(t.shell):", "exec sleep 600", "Enter"]).status == 0
    )
    try sbd.waitFor("sleep to replace the shell") {
      try sbd.tmux("display-message", "-p", "-t", "=\(t.shell):", "#{pane_current_command}").stdout.hasPrefix("sleep")
    }
    try sbd.stop(s.id)

    try expectRefusal(sbd, s, ["uses", "process"])
  }

  /// The pane keeps the shell that config.json named when the pane started.
  @Test func aShellPaneFromBeforeAChangeOfShellIsStillIdle() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    try sbd.restart(setting: "shell", to: "/bin/bash")

    try sbd.reclaimed(s)
  }

  @Test func refusesASessionThatIsAlreadyReclaimed() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    try sbd.reclaimed(s)
    let events = try sbd.reclaimEvents(s.id, "reclaimed").count

    let r = try sbd.reclaim(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("already reclaimed"), Comment(rawValue: r.stderr))
    #expect(try sbd.reclaimState(s.id) == "reclaimed")
    #expect(try sbd.reclaimEvents(s.id, "reclaimed").count == events)
  }

  @Test func refusesASessionWhoseFolderIsGone() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    try FileManager.default.removeItem(atPath: s.cwd)

    let r = try sbd.reclaim(s.id)

    #expect(r.status != 0)
    #expect(!r.stderr.contains("unknown command"), Comment(rawValue: r.stderr))
    #expect(["gone", "does not exist", "missing"].contains { r.stderr.contains($0) }, Comment(rawValue: r.stderr))
    #expect(try sbd.reclaimField(s.id) == nil)
  }

  @Test func refusesAScheduleRunInFlight() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    let scripts = ScheduleScriptTests()
    let made = try scripts.addScript(sbd, s.id, try scripts.sleeper(sbd, pidFile: "run.pid"))
    try scripts.runNow(sbd, made.id)
    _ = try scripts.runPid(sbd, "run.pid")

    try expectRefusal(sbd, s, ["schedule"])
  }

  @Test func refusesASessionWithAQueuedStart() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, config: ["liveCap": 1])
    let busy = try sbd.new(prompt: "slow 30", name: "busy")
    try sbd.waitFor(busy.id, "the busy session's slow tool") { $0.state == .working && $0.claudePid != nil }
    try sbd.sb("send", s.id, message)
    try sbd.waitFor(s.id, "the queued start") { $0.reason.hasPrefix("queued") }

    try expectRefusal(sbd, s, ["queued", "starting"])
  }

  @Test func refusesAWorktreeWithNoRebuildablePath() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, nodeModules: false)

    let r = try sbd.reclaim(s.id)

    #expect(r.status != 0)
    #expect(!r.stderr.contains("unknown command"), Comment(rawValue: r.stderr))
    #expect(r.stderr.contains("rebuildable"), Comment(rawValue: r.stderr))
    #expect(try sbd.reclaimField(s.id) == nil)
    #expect(FileManager.default.fileExists(atPath: "\(s.cwd)/.notes/plan.md"))
  }

  /// The kind check is the gate's first, so a session that fails it names no other check. A chat's folder holds no
  /// repo, so without the kind check the gate would refuse it for its missing GitHub remote instead.
  @Test(arguments: ["conversation", "chat"])
  func refusesASessionThatIsNotAWorkSession(_ kind: String) throws {
    let github = try FakeGitHub()
    let sbd = try reclaimInstance(github)
    let s =
      try kind == "conversation"
      ? idleConversation(sbd, name: "Plan the cache fix") : chat(sbd, addGroup(sbd, "Widgets").name)
    try #require(try sbd.get(s.id).kind != .work)
    try #require(!s.cwd.isEmpty && FileManager.default.fileExists(atPath: s.cwd), Comment(rawValue: s.cwd))
    try write("\(s.cwd)/node_modules/left-pad/index.js", "module.exports = pad")

    try expectRefusal(sbd, s, ["work session"])
  }

  /// A deferred question outlives claude's stop, so the card stays open with claude stopped.
  @Test func refusesAStoppedSessionWithAnOpenCard() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, stopped: false)
    try sbd.sb("send", s.id, "pick")
    try sbd.waitFor(s.id, "the card") { !$0.cards.isEmpty }
    try sbd.stop(s.id)
    try sbd.waitFor(s.id, "the deferred card") { !$0.live && $0.claudePid == nil && $0.cards.first?.deferred == true }

    try expectRefusal(sbd, s, ["open card"])
  }

  @Test func refusesASessionThatIsBeingDeleted() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, config: ["removalDelaySeconds": 86_400])
    try sbd.holdForRemoval(s.id)
    try #require(try sbd.get(s.id).removal?.holdsSession == true)

    try expectRefusal(sbd, s, ["being deleted"])
  }

  /// The idle shell pane runs in the folder, and reclaim leaves it open.
  @Test func theSessionsIdleShellDoesNotRefuse() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    let t = try sbd.client.terminals(s.id)

    try sbd.reclaimed(s)

    #expect(try runCommand(t.tmux, ["-S", t.socket, "has-session", "-t", "=\(t.shell)"]).status == 0)
  }

  /// claude is running and the repo has no restore command. A plain run names only the first failing check.
  @Test func dryRunListsEveryFailingCheck() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, stopped: false, restore: false)

    let r = try sbd.reclaim(s.id, ["--dry-run"])

    let json = try #require(JSON.parse(r.stdout), Comment(rawValue: text(r)))
    let checks = try #require(json["checks"]?.array, Comment(rawValue: r.stdout))
    let failed = Set(checks.filter { $0["ok"] == false }.compactMap { $0["check"]?.string })
    #expect(failed.isSuperset(of: ["claude stopped", "restore command"]), Comment(rawValue: r.stdout))
  }

  /// sb reads any word that starts with `--` as a switch and any other word as an argument, so a misspelled
  /// `--dry-run` must not reach sbd as a reclaim.
  @Test(
    arguments: [
      ["--dryrun"], ["--dry"], ["--skip-command"], ["--dry-run", "--repo", "x"], ["-dry-run"], ["\u{2014}dry-run"],
      ["\u{2013}dry-run"], ["dry-run"], ["--dry-run", "extra"],
    ])
  func refusesAFlagThatReclaimDoesNotDefine(_ flags: [String]) throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)

    let r = try sbd.run(["reclaim", s.id] + flags)

    #expect(r.status != 0)
    #expect(
      r.stderr.contains("doesn't take \(flags.last { $0 != "x" && $0 != "--dry-run" } ?? "")"),
      Comment(rawValue: r.stderr))
    #expect(try sbd.reclaimField(s.id) == nil)
    #expect(itemExists(at: "\(s.cwd)/node_modules/left-pad/index.js"))
  }

  @Test(arguments: ["--skipcommand", "-skip-command", "\u{2014}skip-command", "skip-command"])
  func restoreRefusesAWordThatItDoesNotDefine(_ word: String) throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    try sbd.reclaimed(s)

    let r = try sbd.run(["restore", s.id, word])

    #expect(r.status != 0)
    #expect(r.stderr.contains("doesn't take \(word)"), Comment(rawValue: r.stderr))
    #expect(try sbd.reclaimState(s.id) == "reclaimed")
    #expect(sbd.restoreRuns().isEmpty)
  }

  /// The plain output names every check, passing or failing. Here the repo has no restore command.
  @Test func plainDryRunPrintsTheVerdictOfEveryCheck() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, restore: false)

    let r = try sbd.run(["reclaim", s.id, "--dry-run"])

    #expect(r.status == 0, Comment(rawValue: text(r)))
    for check in ["claude stopped", "not shared", "settings", "rebuildable files", "folder users"] {
      #expect(r.stdout.contains("ok (\(check))"), Comment(rawValue: r.stdout))
    }
    #expect(r.stdout.contains("refuses (restore command):"), Comment(rawValue: r.stdout))
  }

  /// Only the reclaimed session's starts wait for the restore, so a second session in the folder would start claude
  /// without the files.
  @Test func refusesASessionWhoseFolderAnotherSessionRunsIn() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    let other = try sbd.worktreeSession(sbd.widgets)
    try #require(other.cwd == s.cwd)
    try sbd.stop(other.id)

    try expectRefusal(sbd, s, ["also runs in"])
  }

  /// git lists the ignored paths from the checkout's top folder. A session in a subfolder would join them onto its
  /// own folder, so the root's ignored `build/` would name the subfolder's tracked `build/`.
  @Test func refusesASessionInASubfolderOfItsCheckout() throws {
    let github = try FakeGitHub()
    let sbd = try reclaimInstance(github)
    let repo = try Repos.create(sbd.widgets, origin: "https://github.com/\(repository).git")
    try "/build/\n".write(toFile: "\(repo)/.git/info/exclude", atomically: true, encoding: .utf8)
    try FileManager.default.createDirectory(atPath: "\(repo)/tools/build", withIntermediateDirectories: true)
    try sbd.commit(repo, "tools/build/src.c")
    try write("\(repo)/tools/build/src.c", "uncommitted")
    try write("\(repo)/build/out.o")
    let created = try sbd.client.call(
      "new", ["path": .string("\(repo)/tools"), "prompt": "hello"], as: SessionSummary.self)
    let s = try sbd.waitFor(created.id, "the first reply") { $0.lastReply == "Done: hello" }
    try #require(s.cwd.hasSuffix("/tools"), Comment(rawValue: s.cwd))
    try sbd.stop(s.id)

    let r = try sbd.reclaim(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("top folder"), Comment(rawValue: r.stderr))
    #expect(try sbd.reclaimField(s.id) == nil)
    #expect(try String(contentsOfFile: "\(repo)/tools/build/src.c", encoding: .utf8) == "uncommitted")
  }
}

@Suite(.blocking(timeLimit: .seconds(180))) struct ReclaimTests {
  // MARK: What reclaim deletes and keeps

  @Test func reclaimDeletesNodeModulesAndRecordsTheReclaim() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)

    let r = try sbd.reclaim(s.id)

    #expect(r.status == 0, Comment(rawValue: text(r)))
    #expect(!itemExists(at: "\(s.cwd)/node_modules"))
    let field = try #require(try sbd.reclaimField(s.id))
    #expect(field["state"] == "reclaimed")
    #expect(try sbd.reclaimEvents(s.id, "reclaimed").count == 1)
    try sbd.waitFor("the freed space", timeout: 30) { try sbd.reclaimField(s.id)?["freedBytes"]?.double != nil }
  }

  /// Each row is where the outside claude's folder sits, and whether the reclaim refuses its import. The refusal
  /// comes before any claude gets a signal, and the other ref of the request still imports.
  @Test(arguments: [("", true), ("/frontend/src", true), ("-other", false)])
  func importRefusesAClaudeInAReclaimedFolderBeforeItStopsAnyClaude(_ suffix: String, _ refuses: Bool) throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, accounts: ["A"])
    try sbd.reclaimed(s)
    let (folder, elsewhere) = (s.cwd + suffix, "\(sbd.home.path)/elsewhere")
    for path in [folder, elsewhere] {
      try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }
    let (inside, outside) = (try stubClaude(), try stubClaude())
    defer { for p in [inside, outside] where p.isRunning { kill(p.processIdentifier, SIGKILL) } }
    let ids = (inside: UUID().uuidString.lowercased(), outside: UUID().uuidString.lowercased())
    try sbd.writeAgents(
      "A",
      [
        agent(ids.inside, cwd: folder, name: "inside", pid: Int(inside.processIdentifier), status: "idle"),
        agent(ids.outside, cwd: elsewhere, name: "outside", pid: Int(outside.processIdentifier), status: "idle"),
      ])

    let result = try sbd.client.importSessions(["inside", "outside"], stop: ["inside", "outside"])

    #expect(result.imported.map(\.claudeSessionId) == (refuses ? [ids.outside] : [ids.inside, ids.outside]))
    #expect(result.refused.map(\.ref) == (refuses ? ["inside"] : []))
    #expect(result.refused.allSatisfy { $0.reason.contains("sb restore \(s.id)") })
    outside.waitUntilExit()
    if !refuses { inside.waitUntilExit() }
    #expect(inside.isRunning == refuses)
    #expect(try sbd.reclaimState(s.id) == "reclaimed")
  }

  /// The worktree root sits inside the reclaimed checkout, so sbd makes the new worktree before it can refuse it.
  @Test func aRefusedStartLeavesNoWorktreeAndNoStartedFollowup() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    try sbd.reclaimed(s)
    let root = "\(s.cwd)/trees"
    try sbd.restart(setting: "worktreeRoot", to: .string(root))
    let followup = try sbd.client.call(
      "followup-add", ["prompt": "Fix the cache.", "repository": .string(repository), "branch": "nested-followup"],
      as: SessionSummary.self)
    let requests: [(op: String, args: [String: JSON], branch: String)] = [
      ("new", ["path": .string(sbd.widgets), "branch": "nested-new", "prompt": "hello"], "nested-new"),
      ("followup-start", ["session": .string(followup.id), "path": .string(sbd.widgets)], "nested-followup"),
    ]

    for (op, args, branch) in requests {
      #expect(failure(sbd, op, args).contains("sb restore \(s.id)"), "\(op)")

      #expect(!itemExists(at: "\(root)/widgets/\(branch)"), "\(op)")
      let made = try runCommand("/usr/bin/git", ["-C", sbd.widgets, "branch", "--list", branch])
      #expect(made.stdout.isEmpty, "\(op)")
    }
    #expect(try sbd.get(followup.id).state == .notStarted)
  }

  @Test func notesAndEnvFilesSurvive() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)

    try sbd.reclaimed(s)

    #expect(!itemExists(at: "\(s.cwd)/node_modules"))
    #expect(try String(contentsOfFile: "\(s.cwd)/.notes/plan.md", encoding: .utf8) == "the plan")
    #expect(try String(contentsOfFile: "\(s.cwd)/.env", encoding: .utf8) == "SECRET=1")
    #expect(try String(contentsOfFile: "\(s.cwd)/.env.local", encoding: .utf8) == "LOCAL=1")
  }

  @Test func trackedAndUncommittedFilesSurvive() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    try sbd.commit(s.cwd, "tracked.txt")
    try write("\(s.cwd)/tracked.txt", "changed")
    try write("\(s.cwd)/staged.txt", "staged")
    try sbd.git(s.cwd, "add", "staged.txt")
    try write("\(s.cwd)/wip.txt", "work in progress")

    try sbd.reclaimed(s)

    #expect(!itemExists(at: "\(s.cwd)/node_modules"))
    #expect(try String(contentsOfFile: "\(s.cwd)/tracked.txt", encoding: .utf8) == "changed")
    #expect(try String(contentsOfFile: "\(s.cwd)/staged.txt", encoding: .utf8) == "staged")
    #expect(try String(contentsOfFile: "\(s.cwd)/wip.txt", encoding: .utf8) == "work in progress")
    #expect(FileManager.default.fileExists(atPath: "\(s.cwd)/.git"))
  }

  /// A trash on another volume deletes the paths in place instead of renaming them.
  @Test(arguments: [false, true])
  func symlinkedNodeModulesLosesOnlyTheLink(_ otherVolume: Bool) throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, nodeModules: false, config: ["testTrashOtherVolume": .bool(otherVolume)])
    let target = "\(sbd.home.path)/shared/node_modules"
    try write("\(target)/left-pad/index.js", "module.exports = pad")
    try FileManager.default.createSymbolicLink(atPath: "\(s.cwd)/node_modules", withDestinationPath: target)

    try sbd.reclaimed(s)

    #expect(!itemExists(at: "\(s.cwd)/node_modules"))
    #expect(try String(contentsOfFile: "\(target)/left-pad/index.js", encoding: .utf8) == "module.exports = pad")
  }

  /// Purging the trash must not follow a link inside a moved folder either.
  @Test(arguments: [false, true])
  func symlinkInsideNodeModulesKeepsItsTarget(_ otherVolume: Bool) throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, config: ["testTrashOtherVolume": .bool(otherVolume)])
    let outside = "\(sbd.home.path)/outside/tool"
    try write("\(outside)/main.js", "tool")
    try FileManager.default.createSymbolicLink(atPath: "\(s.cwd)/node_modules/.bin/tool", withDestinationPath: outside)

    try sbd.reclaimed(s)

    #expect(!itemExists(at: "\(s.cwd)/node_modules"))
    #expect(try String(contentsOfFile: "\(outside)/main.js", encoding: .utf8) == "tool")
  }

  @Test func unknownIgnoredFileStaysAndDryRunListsIt() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    try write("\(s.cwd)/scratch.bin", "mine")

    let dry = try sbd.reclaim(s.id, ["--dry-run"])

    #expect(dry.status == 0, Comment(rawValue: text(dry)))
    #expect(dry.stdout.contains("scratch.bin"), Comment(rawValue: dry.stdout))
    try sbd.reclaimed(s)
    #expect(!itemExists(at: "\(s.cwd)/node_modules"))
    #expect(try String(contentsOfFile: "\(s.cwd)/scratch.bin", encoding: .utf8) == "mine")
  }

  @Test func dryRunDeletesNothing() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)

    let r = try sbd.reclaim(s.id, ["--dry-run"])

    #expect(r.status == 0, Comment(rawValue: text(r)))
    #expect(!r.stderr.contains("unknown command"))
    #expect(FileManager.default.fileExists(atPath: "\(s.cwd)/node_modules/left-pad/index.js"))
    #expect(try sbd.reclaimField(s.id) == nil)
    #expect(try sbd.reclaimEvents(s.id, "reclaimed").isEmpty)
  }

  /// A repo's `keep` adds to the global `keep`, which still keeps `.env`.
  @Test func reposKeepAddsToTheGlobalKeep() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, repo: ["keep": ["web/node_modules"]])
    try write("\(s.cwd)/web/node_modules/x/index.js", "x")

    try sbd.reclaimed(s)

    #expect(!itemExists(at: "\(s.cwd)/node_modules"))
    #expect(FileManager.default.fileExists(atPath: "\(s.cwd)/web/node_modules/x/index.js"))
    #expect(FileManager.default.fileExists(atPath: "\(s.cwd)/.env"))
  }

  @Test func reposRebuildableListAddsANameToDelete() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, repo: ["rebuildable": ["scratch.bin"]])
    try write("\(s.cwd)/scratch.bin", "generated")

    try sbd.reclaimed(s)

    #expect(!itemExists(at: "\(s.cwd)/scratch.bin"))
  }

  @Test func pausingASessionDoesNotReclaimIt() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, stopped: false)
    try sbd.pauseJSON(s.id)
    try sbd.waitForPausedExit(s.id)

    try sbd.tickThrice()
    try sbd.advanceClock(7 * 24 * 3_600_000)

    #expect(try sbd.reclaimField(s.id) == nil)
    #expect(FileManager.default.fileExists(atPath: "\(s.cwd)/node_modules/left-pad/index.js"))
  }

  // MARK: CLI and JSON

  @Test func lsJSONCarriesReclaim() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    try sbd.reclaimed(s)

    let rows = try #require(JSON.parse(try sbd.sb("ls", "--json"))?.array)

    let row = try #require(rows.first { $0["id"]?.string == s.id })
    #expect(row["reclaim"]?["state"] == "reclaimed")
  }

  @Test func listShowsAnIdleSession() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)

    let r = try sbd.run(["reclaim", "--list", "--json"])

    #expect(r.status == 0, Comment(rawValue: text(r)))
    let rows = try #require(JSON.parse(r.stdout)?["sessions"]?.array, Comment(rawValue: r.stdout))
    let row = try #require(rows.first { $0["session"]?.string == s.id }, Comment(rawValue: r.stdout))
    #expect(row["refusal"] == nil, Comment(rawValue: r.stdout))
    #expect((row["deletes"]?.double ?? 0) > 0, Comment(rawValue: r.stdout))
  }

  // MARK: Hold and restore

  @Test func openingAReclaimedSessionRunsNoRestore() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    try sbd.reclaimed(s)
    let mark = try sbd.lastEventId(s.id)

    for args in [["open", s.id], ["open", s.id, "--terminals", "--json"]] {
      let r = try sbd.run(args)
      #expect(r.status == 0, Comment(rawValue: text(r)))
    }
    try sbd.tickThrice()

    #expect(sbd.restoreRuns().isEmpty)
    #expect(try sbd.launchEvents(s.id, after: mark).isEmpty)
    #expect(try sbd.reclaimState(s.id) == "reclaimed")
  }

  @Test func messageSentWhileReclaimedIsHeldAndDeliveredAfterTheRestore() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    try sbd.reclaimed(s)
    let mark = try sbd.lastEventId(s.id)

    let reply = try #require(JSON.parse(try sbd.sb("send", "--json", s.id, message)))

    #expect(reply["delivery"] == "queued")
    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 1, timeout: 60) == [message])
    let restored = try #require(try sbd.reclaimEvents(s.id, "restored", after: mark).first)
    let prompt = try #require(try sbd.reclaimEvents(s.id, "UserPromptSubmit", after: mark).first)
    #expect(restored.id < prompt.id)
    #expect(sbd.restoreRuns() == [real(s.cwd)])
    #expect(try sbd.reclaimField(s.id) == nil)
  }

  @Test func resumingAPausedReclaimedSessionRestoresThenLaunches() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, stopped: false)
    try sbd.pauseJSON(s.id)
    try sbd.waitForPausedExit(s.id)
    try sbd.reclaimed(s)
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("resume", s.id)

    try sbd.waitForPrompts(s.id, after: mark, count: 1, timeout: 60)
    let restored = try #require(try sbd.reclaimEvents(s.id, "restored", after: mark).first)
    let launch = try #require(try sbd.launchEvents(s.id, after: mark).first)
    #expect(restored.id < launch.id)
    #expect(sbd.restoreRuns().count == 1)
    #expect(try sbd.reclaimField(s.id) == nil)
    #expect(try sbd.pauseField(s.id) == nil)
  }

  /// The restore runs in the session's folder, so the resume first recreates a folder that is gone.
  @Test(arguments: [false, true])
  func resumingAReclaimedSessionWhoseWorktreeIsGoneRecreatesItThenRestores(paused: Bool) throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, stopped: !paused)
    if paused {
      try sbd.pauseJSON(s.id)
      try sbd.waitForPausedExit(s.id)
    }
    try sbd.reclaimed(s)
    try FileManager.default.removeItem(atPath: s.cwd)
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("resume", s.id)

    try sbd.waitFor("claude's launch", timeout: 60) { try !sbd.launchEvents(s.id, after: mark).isEmpty }
    #expect(sbd.restoreRuns() == [real(s.cwd)])
    #expect(try sbd.git(s.cwd, "symbolic-ref", "--short", "HEAD") == "haacked/feature")
    #expect(try sbd.reclaimField(s.id) == nil)
    #expect(try sbd.pauseField(s.id) == nil)
  }

  /// `sb restore` refuses a failed restore's session whose folder is gone, so the resume starts the restore again.
  @Test func resumingASessionWhoseRestoreFailedAndWhoseWorktreeIsGoneRestoresAgain() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try failedRestore(github)
    try sbd.failRestores(with: 0)
    try FileManager.default.removeItem(atPath: s.cwd)
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("resume", s.id)

    try sbd.waitFor("claude's launch", timeout: 60) { try !sbd.launchEvents(s.id, after: mark).isEmpty }
    #expect(sbd.restoreRuns().count == 2)
    #expect(try sbd.git(s.cwd, "symbolic-ref", "--short", "HEAD") == "haacked/feature")
    #expect(try sbd.reclaimField(s.id) == nil)
  }

  /// A restore that waits for a slot has started no command, so the resume recreates its folder and queues it again.
  @Test func resumingASessionWhoseRestoreWaitsForASlotAndWhoseWorktreeIsGoneRecreatesItThenRestores() throws {
    let github = try FakeGitHub()
    let (sbd, first) = try reclaimable(github, reclaim: ["maxConcurrentRestores": 1])
    let second = try reclaimableSession(sbd, branch: "haacked/second")
    try sbd.reclaimed(first)
    try sbd.reclaimed(second)
    FileManager.default.createFile(atPath: sbd.restoreHold, contents: nil)
    defer { try? FileManager.default.removeItem(atPath: sbd.restoreHold) }
    try sbd.sb("send", first.id, message)
    try sbd.waitFor("the first restore to start", timeout: 30) { !sbd.restoreRuns().isEmpty }
    try sbd.sb("restore", second.id)
    try #require(try sbd.reclaimField(second.id)?["restoreSince"]?.int == nil)
    try FileManager.default.removeItem(atPath: second.cwd)
    let mark = try sbd.lastEventId(second.id)

    try sbd.sb("resume", second.id)

    #expect(try sbd.git(second.cwd, "symbolic-ref", "--short", "HEAD") == "haacked/second")
    #expect(sbd.restoreRuns() == [real(first.cwd)])
    try FileManager.default.removeItem(atPath: sbd.restoreHold)
    try sbd.waitFor("claude's launch", timeout: 60) { try !sbd.launchEvents(second.id, after: mark).isEmpty }
    #expect(Set(sbd.restoreRuns()) == [real(first.cwd), real(second.cwd)])
    #expect(try sbd.reclaimField(second.id) == nil)
  }

  /// The restore fails in the missing folder when its slot opens, so the session says why nothing starts.
  @Test func aRefusedResumeKeepsTheRestoreThatWaitsForASlot() throws {
    let github = try FakeGitHub()
    let (sbd, first) = try reclaimable(github, reclaim: ["maxConcurrentRestores": 1])
    let second = try reclaimableSession(sbd, branch: "haacked/second")
    try sbd.reclaimed(first)
    try sbd.reclaimed(second)
    FileManager.default.createFile(atPath: sbd.restoreHold, contents: nil)
    defer { try? FileManager.default.removeItem(atPath: sbd.restoreHold) }
    try sbd.sb("send", first.id, message)
    try sbd.waitFor("the first restore to start", timeout: 30) { !sbd.restoreRuns().isEmpty }
    try sbd.sb("restore", second.id)
    try FileManager.default.removeItem(atPath: second.cwd)
    try sbd.git(first.cwd, "worktree", "prune")
    try sbd.git(first.cwd, "update-ref", "-d", "refs/heads/haacked/second")

    #expect(try sbd.run("resume", second.id).status != 0)

    #expect(try sbd.reclaimField(second.id)?["state"]?.string == "restoring")
    try FileManager.default.removeItem(atPath: sbd.restoreHold)
    try sbd.waitFor("the second restore to fail", timeout: 60) {
      try sbd.reclaimField(second.id)?["state"]?.string == "failed"
    }
  }

  /// The restore keeps its place in the queue through the resume, so a resume that sbd refuses can't lose it.
  @Test func aResumeRefusedAfterTheCheckoutKeepsTheRestoreThatWaitsForASlot() throws {
    let github = try FakeGitHub()
    let (sbd, first) = try reclaimable(github, reclaim: ["maxConcurrentRestores": 1])
    let second = try reclaimableSession(sbd, branch: "haacked/second")
    try sbd.reclaimed(first)
    try sbd.reclaimed(second)
    let folders = [first, second].map { real($0.cwd) }
    FileManager.default.createFile(atPath: sbd.restoreHold, contents: nil)
    defer { try? FileManager.default.removeItem(atPath: sbd.restoreHold) }
    try sbd.sb("send", first.id, message)
    try sbd.waitFor("the first restore to start", timeout: 30) { !sbd.restoreRuns().isEmpty }
    try sbd.sb("restore", second.id)
    let mark = try sbd.lastEventId(second.id)

    _ = try resumeRefusedAfterTheCheckout(sbd, second)

    #expect(try sbd.git(second.cwd, "symbolic-ref", "--short", "HEAD") == "haacked/second")
    let waiting = try #require(try sbd.reclaimField(second.id))
    try #require(waiting["state"] == "restoring", Comment(rawValue: waiting.text))
    #expect(waiting["restoreSince"]?.int == nil, Comment(rawValue: waiting.text))
    #expect(sbd.restoreRuns() == [folders[0]])
    #expect(try sbd.launchEvents(second.id, after: mark).isEmpty)
    try FileManager.default.removeItem(atPath: sbd.restoreHold)
    try sbd.waitFor("claude's launch", timeout: 60) { try !sbd.launchEvents(second.id, after: mark).isEmpty }
    #expect(sbd.restoreRuns() == folders)
    #expect(try sbd.reclaimField(second.id) == nil)
    #expect(try sbd.launchEvents(second.id, after: mark).count == 1)
  }

  /// A failed restore waits for `sb restore`, and a resume that sbd refuses is no such request. Each row is the
  /// reclaim's state before the resume, which the refused resume leaves.
  @Test(arguments: ["failed", "reclaimed"])
  func aResumeRefusedAfterTheCheckoutLeavesTheReclaimAsItWas(_ state: String) throws {
    let github = try FakeGitHub()
    let (sbd, s) = try state == "failed" ? failedRestore(github) : reclaimable(github)
    if state == "failed" { try sbd.failRestores(with: 0) } else { try sbd.reclaimed(s) }
    let runs = sbd.restoreRuns()
    let mark = try sbd.lastEventId(s.id)

    _ = try resumeRefusedAfterTheCheckout(sbd, s)
    try sbd.tickThrice()

    #expect(try sbd.git(s.cwd, "symbolic-ref", "--short", "HEAD") == "haacked/feature")
    let reclaim = try #require(try sbd.reclaimField(s.id))
    #expect(reclaim["state"]?.string == state, Comment(rawValue: reclaim.text))
    #expect((reclaim["failure"]?.string != nil) == (state == "failed"), Comment(rawValue: reclaim.text))
    #expect(sbd.restoreRuns() == runs)
    #expect(try sbd.launchEvents(s.id, after: mark).isEmpty)
  }

  /// With one slot, the second restore waits behind the first, and the third behind the second. Each row is whether
  /// the slot opens while git checks the second session's folder out. No restore runs in a folder that git still
  /// fills, so the third restore then goes ahead of the second.
  @Test(arguments: [true, false])
  func aRestoreKeepsItsPlaceInTheQueueWhileGitChecksItsFolderOut(slotOpensDuringTheCheckout: Bool) throws {
    let github = try FakeGitHub()
    let (sbd, first) = try reclaimable(github, reclaim: ["maxConcurrentRestores": 1])
    let second = try reclaimableSession(sbd, branch: "haacked/second")
    let third = try reclaimableSession(sbd, branch: "haacked/third")
    for s in [first, second, third] { try sbd.reclaimed(s) }
    let folders = [first, second, third].map { real($0.cwd) }
    FileManager.default.createFile(atPath: sbd.restoreHold, contents: nil)
    defer { try? FileManager.default.removeItem(atPath: sbd.restoreHold) }
    try sbd.sb("send", first.id, message)
    try sbd.waitFor("the first restore to start", timeout: 30) { !sbd.restoreRuns().isEmpty }
    try sbd.sb("restore", second.id)
    try sbd.sb("restore", third.id)
    try FileManager.default.removeItem(atPath: second.cwd)
    let repos = try Repos()
    let hold = try repos.holdCheckouts(in: sbd.widgets)
    let mark = try sbd.lastEventId(second.id)
    let resumed = Outcome.detached { try sbd.run("resume", second.id, "--message", message) }
    try sbd.waitFor("git to reach the post-checkout hook", timeout: 60) {
      FileManager.default.fileExists(atPath: hold + ".held")
    }

    if slotOpensDuringTheCheckout {
      try FileManager.default.removeItem(atPath: sbd.restoreHold)
      try sbd.waitFor("the third restore to end", timeout: 60) { try sbd.reclaimField(third.id) == nil }
      try sbd.tickThrice()
    }

    let waiting = try #require(try sbd.reclaimField(second.id))
    #expect(waiting["state"] == "restoring", Comment(rawValue: waiting.text))
    #expect(waiting["restoreSince"]?.int == nil, Comment(rawValue: waiting.text))
    #expect(sbd.restoreRuns() == (slotOpensDuringTheCheckout ? [folders[0], folders[2]] : [folders[0]]))
    try FileManager.default.removeItem(atPath: hold)
    #expect(resumed.done.wait(timeout: .now() + 30 * Instance.timeoutScale) == .success)
    #expect(try resumed.result?.get().status == 0)
    if !slotOpensDuringTheCheckout { #expect(try sbd.launchEvents(second.id, after: mark).isEmpty) }
    try? FileManager.default.removeItem(atPath: sbd.restoreHold)
    #expect(try sbd.waitForPrompts(second.id, after: mark, count: 1, timeout: 60) == [message])
    #expect(try sbd.launchEvents(second.id, after: mark).count == 1)
    try sbd.waitFor("the third restore to end", timeout: 60) { try sbd.reclaimField(third.id) == nil }
    #expect(
      sbd.restoreRuns() == (slotOpensDuringTheCheckout ? [folders[0], folders[2], folders[1]] : folders))
    withExtendedLifetime(repos) {}
  }

  /// sbd can't stop the command of a restore that it already started, and the command runs in a folder inside the
  /// one that the resume would recreate. A restore outlives its removed session by up to 5 seconds.
  @Test(arguments: [false, true])
  func aRestoreThatRunsInAFolderInsideTheGoneWorktreeRefusesTheResume(sessionRemoved: Bool) throws {
    let github = try FakeGitHub()
    let (sbd, outer) = try reclaimable(github)
    let nested = try Repos.create("\(outer.cwd)/nested", origin: "https://github.com/\(repository).git")
    try excludes.write(toFile: "\(nested)/.git/info/exclude", atomically: true, encoding: .utf8)
    let created = try sbd.client.call("new", ["path": .string(nested), "prompt": "hello"], as: SessionSummary.self)
    let inner = try sbd.waitFor(created.id, "the first reply") { $0.lastReply == "Done: hello" }
    try #require(inner.cwd == nested)
    _ = try sbd.client.terminals(inner.id)
    try write("\(nested)/node_modules/left-pad/index.js", "module.exports = pad")
    try sbd.stop(inner.id)
    try sbd.reclaimed(inner)
    if sessionRemoved {
      let stub = try String(contentsOfFile: sbd.restoreStub, encoding: .utf8)
      try stub.replacingOccurrences(of: "#!/bin/sh\n", with: "#!/bin/sh\ntrap '' TERM\n")
        .write(toFile: sbd.restoreStub, atomically: true, encoding: .utf8)
    }
    FileManager.default.createFile(atPath: sbd.restoreHold, contents: nil)
    defer { try? FileManager.default.removeItem(atPath: sbd.restoreHold) }
    try sbd.sb("restore", inner.id)
    try sbd.waitFor("the inner session's restore to start", timeout: 30) { !sbd.restoreRuns().isEmpty }
    try FileManager.default.removeItem(atPath: outer.cwd)
    let mark = try sbd.lastEventId(outer.id)
    if sessionRemoved { try sbd.sb("rm", inner.id) }

    let refused = try sbd.run("resume", outer.id)

    #expect(refused.status != 0)
    #expect(refused.stderr.contains("the restore of"), Comment(rawValue: refused.stderr))
    #expect(!FileManager.default.fileExists(atPath: outer.cwd))
    #expect(try sbd.launchEvents(outer.id, after: mark).isEmpty)
    try FileManager.default.removeItem(atPath: sbd.restoreHold)
    try sbd.waitFor("the resume after the restore ended", timeout: 60) {
      try sbd.run("resume", outer.id).status == 0
    }
    #expect(try sbd.git(outer.cwd, "symbolic-ref", "--short", "HEAD") == "haacked/feature")
  }

  /// The restore command would run in a folder that git still fills.
  @Test func noRestoreStartsWhileGitChecksTheReclaimedSessionsFolderOut() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    try sbd.reclaimed(s)
    try FileManager.default.removeItem(atPath: s.cwd)
    let repos = try Repos()
    let hold = try repos.holdCheckouts(in: sbd.widgets)
    let mark = try sbd.lastEventId(s.id)
    let first = Outcome.detached { try sbd.run("resume", s.id) }
    try sbd.waitFor("git to reach the post-checkout hook", timeout: 60) {
      FileManager.default.fileExists(atPath: hold + ".held")
    }

    let restore = try sbd.run("restore", s.id)
    try sbd.sb("send", s.id, message)
    try sbd.tickThrice()

    #expect(restore.status != 0)
    #expect(restore.stderr.contains("is recreating the worktree"), Comment(rawValue: restore.stderr))
    #expect(sbd.restoreRuns().isEmpty)
    try FileManager.default.removeItem(atPath: hold)
    #expect(first.done.wait(timeout: .now() + 30 * Instance.timeoutScale) == .success)
    try sbd.waitFor("claude's launch", timeout: 60) { try !sbd.launchEvents(s.id, after: mark).isEmpty }
    #expect(sbd.restoreRuns() == [real(s.cwd)])
    withExtendedLifetime(repos) {}
  }

  /// The pause would keep claude from starting at the restore's end, so `sb restore` sends the user to `sb resume`.
  @Test(arguments: [[String](), ["--skip-command"]])
  func restoringAPausedReclaimedSessionRefusesWithTheResumeHint(_ more: [String]) throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, stopped: false)
    try sbd.pauseJSON(s.id)
    try sbd.waitForPausedExit(s.id)
    try sbd.reclaimed(s)

    let r = try sbd.run(["restore", s.id] + more)

    #expect(r.status != 0)
    #expect(r.stderr.contains("sb resume"), Comment(rawValue: r.stderr))
    #expect(try sbd.reclaimState(s.id) == "reclaimed")
    #expect(sbd.restoreRuns().isEmpty)
  }

  @Test func restoreWithNoMessageWaitingStartsClaude() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    try sbd.reclaimed(s)
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("restore", s.id)

    try sbd.waitFor("the restore to end", timeout: 60) { try sbd.reclaimField(s.id) == nil }
    try sbd.waitFor("claude's launch", timeout: 30) { try !sbd.launchEvents(s.id, after: mark).isEmpty }
    #expect(sbd.restoreRuns().count == 1)
  }

  @Test func failedRestoreNeedsTheUserAndKeepsTheMessageHeld() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try failedRestore(github)

    try sbd.tickThrice()

    let after = try sbd.get(s.id)
    #expect(after.state == .needsYou)
    #expect(!after.live)
    #expect(after.heldMessages == 1)
    #expect(!sbd.transcriptContains(s, message))
    #expect(try sbd.reclaimEvents(s.id, "restored").isEmpty)
  }

  @Test func failedRestoreRecordsTheLastLogLine() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try failedRestore(github)

    let field = try #require(try sbd.reclaimField(s.id))

    #expect(field.text.contains(failedLine), Comment(rawValue: field.text))
  }

  @Test func restoreWritesItsOutputToTheRestoreLog() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try failedRestore(github)

    let log = try String(contentsOfFile: "\(sbd.home.reclaimedFolder(s.id))/restore.log", encoding: .utf8)

    #expect(log.contains("installing packages"), "\(log)")
    #expect(log.contains(failedLine), "\(log)")
  }

  @Test func retryRunsTheRestoreAgainAndDeliversTheHeldMessage() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try failedRestore(github)
    try sbd.failRestores(with: 0)
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("restore", s.id)

    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 1, timeout: 60) == [message])
    #expect(sbd.restoreRuns().count == 2)
    #expect(try sbd.reclaimEvents(s.id, "restored", after: mark).count == 1)
    #expect(try sbd.reclaimField(s.id) == nil)
  }

  @Test func startAnywayLaunchesWithoutTheRestoreCommand() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try failedRestore(github)
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("restore", s.id, "--skip-command")

    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 1, timeout: 60) == [message])
    #expect(sbd.restoreRuns().count == 1)
    #expect(try sbd.reclaimField(s.id) == nil)
  }

  @Test func restoreTimeoutFails() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, reclaim: ["restoreTimeoutSeconds": 1])
    try sbd.reclaimed(s)
    FileManager.default.createFile(atPath: sbd.restoreHold, contents: nil)
    defer { try? FileManager.default.removeItem(atPath: sbd.restoreHold) }
    try sbd.sb("send", s.id, message)
    try sbd.waitFor("the restore to start", timeout: 30) { !sbd.restoreRuns().isEmpty }

    try sbd.advanceClock(2_000)

    try sbd.waitFor("the restore to time out", timeout: 30) { try sbd.reclaimState(s.id) == "failed" }
    #expect(try sbd.get(s.id).state == .needsYou)
    #expect(try sbd.get(s.id).heldMessages == 1)
  }

  @Test func sbdRestartDuringARestoreFailsIt() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    try sbd.reclaimed(s)
    FileManager.default.createFile(atPath: sbd.restoreHold, contents: nil)
    defer { try? FileManager.default.removeItem(atPath: sbd.restoreHold) }
    try sbd.sb("send", s.id, message)
    try sbd.waitFor("the restore to start", timeout: 30) { !sbd.restoreRuns().isEmpty }

    sbd.stopSbd()
    try sbd.startSbd()

    try sbd.waitFor("the restore to fail", timeout: 30) { try sbd.reclaimState(s.id) == "failed" }
    #expect(try sbd.get(s.id).state == .needsYou)
    #expect(try sbd.get(s.id).heldMessages == 1)
  }

  /// sbd's own exit leaves the restore running, so only the restart's recovery can stop it. The restore's sleep
  /// outlasts the wait below.
  @Test func sbdRestartDuringARestoreStopsItsOrphanedProcess() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    try sleepingRestore(sbd)
    try sbd.reclaimed(s)
    try sbd.sb("send", s.id, message)
    let pid = try sbd.waitFor(
      "the restore's pid", timeout: 30, fetch: { sbd.stubPid(sbd.restorePidFile) }, until: { _ in true })
    sbd.stopSbd()
    try sbd.waitFor("launchd to adopt the restore") { ProcessTable.readLocal().row(Int(pid))?.ppid == 1 }
    try #require(sbd.runs(Int(pid)), "sbd's exit stopped the restore")

    try sbd.startSbd()

    try sbd.waitFor("the orphaned restore to stop", timeout: 30) { !sbd.runs(Int(pid)) }
    // sbd records the failure only once it has stopped the orphan.
    try sbd.waitFor("the restore to fail", timeout: 30) { try sbd.reclaimState(s.id) == "failed" }
  }

  /// Writes the record that a crash between the `reclaiming` record and the moves leaves. No gate stops sbd there, so
  /// the test writes it to the store while sbd is stopped.
  private func recordReclaiming(_ sbd: Instance, _ s: SessionSummary) throws {
    let record = #"{"state":"reclaiming","at":1,"repository":"\#(repository)","paths":["node_modules/"]}"#
    let r = try sbd.sqlite(
      "UPDATE sessions SET json = json_set(json, '$.reclaim', json('\(record)')) WHERE id = '\(s.id)'")
    try #require(r.status == 0, Comment(rawValue: r.stderr))
  }

  @Test func sbdRestartFinishesTheMovesOfAReclaimThatWasReclaiming() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    sbd.stopSbd()
    try recordReclaiming(sbd, s)

    try sbd.startSbd()

    try sbd.waitFor("the reclaim to finish", timeout: 30) { try sbd.reclaimState(s.id) == "reclaimed" }
    let log = try String(contentsOfFile: sbd.home.log, encoding: .utf8)
    #expect(!itemExists(at: "\(s.cwd)/node_modules"), Comment(rawValue: log))
    #expect(try sbd.reclaimEvents(s.id, "reclaimed").count == 1)
  }

  /// sbd can't list the panes when it starts, so it doesn't know that the shell in the folder is the session's own.
  @Test func aRestartThatCannotListThePanesFinishesTheMoves() throws {
    let (tmux, flag) = try PaneListTests.failingTmux("list-panes", once: true)
    defer { try? FileManager.default.removeItem(atPath: (flag as NSString).deletingLastPathComponent) }
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, config: ["tmux": .string(tmux)])
    sbd.stopSbd()
    try sbd.set("tickSeconds", to: 3600)
    try recordReclaiming(sbd, s)
    FileManager.default.createFile(atPath: flag, contents: nil)

    try sbd.startSbd()

    try sbd.waitFor("the reclaim to finish", timeout: 30) { try sbd.reclaimState(s.id) == "reclaimed" }
    let log = try String(contentsOfFile: sbd.home.log, encoding: .utf8)
    #expect(!itemExists(at: flag), "sbd listed no panes")
    #expect(!itemExists(at: "\(s.cwd)/node_modules"), Comment(rawValue: log))
  }

  /// The second restore waits for the first one's slot, and it records no start time until it runs.
  @Test func aRestoreBeyondMaxConcurrentRestoresWaitsForASlot() throws {
    let github = try FakeGitHub()
    let (sbd, first) = try reclaimable(github, reclaim: ["maxConcurrentRestores": 1])
    let second = try reclaimableSession(sbd, branch: "haacked/second")
    try sbd.reclaimed(first)
    try sbd.reclaimed(second)
    FileManager.default.createFile(atPath: sbd.restoreHold, contents: nil)
    defer { try? FileManager.default.removeItem(atPath: sbd.restoreHold) }
    let firstMark = try sbd.lastEventId(first.id)
    let secondMark = try sbd.lastEventId(second.id)
    try sbd.sb("send", first.id, message)
    try sbd.waitFor("the first restore to start", timeout: 30) { !sbd.restoreRuns().isEmpty }

    try sbd.sb("send", second.id, message)

    let running = try #require(try sbd.reclaimField(first.id))
    #expect(running["state"] == "restoring")
    #expect(running["restoreSince"]?.int != nil, Comment(rawValue: running.text))
    let waiting = try #require(try sbd.reclaimField(second.id))
    #expect(waiting["state"] == "restoring")
    #expect(waiting["restoreSince"]?.int == nil, Comment(rawValue: waiting.text))
    #expect(sbd.restoreRuns() == [real(first.cwd)])

    try FileManager.default.removeItem(atPath: sbd.restoreHold)

    #expect(try sbd.waitForPrompts(first.id, after: firstMark, count: 1, timeout: 60) == [message])
    #expect(try sbd.waitForPrompts(second.id, after: secondMark, count: 1, timeout: 60) == [message])
    #expect(Set(sbd.restoreRuns()) == [real(first.cwd), real(second.cwd)])
    #expect(try sbd.reclaimField(second.id) == nil)
  }

  @Test func aResolvedWaitRestoresTheSessionThenResumesClaude() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github, stopped: false)
    try sbd.sb("wait", s.id, "--kind", "date", "--until", "1h")
    try sbd.stop(s.id)
    try #require(try !sbd.get(s.id).waits.isEmpty)
    try sbd.reclaimed(s)
    let mark = try sbd.lastEventId(s.id)

    try sbd.advanceClock(2 * 3_600_000)

    let prompts = try sbd.waitForPrompts(s.id, after: mark, count: 1, timeout: 60)
    #expect(prompts.first?.hasPrefix("Switchboard:") == true, "\(prompts)")
    let restored = try #require(try sbd.reclaimEvents(s.id, "restored", after: mark).first)
    let launch = try #require(try sbd.launchEvents(s.id, after: mark).first)
    #expect(restored.id < launch.id)
    #expect(sbd.restoreRuns() == [real(s.cwd)])
    #expect(try sbd.reclaimField(s.id) == nil)
  }

  @Test func aScriptScheduleOfAReclaimedSessionRunsOnlyAfterTheRestore() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    try sbd.reclaimed(s)
    try write(sbd.restoreHold)
    let marks = "\(sbd.home.path)/marks"
    _ = try sbd.sb(["schedule", s.id, "--every", "1m", "--script", "echo ran >>\(shellQuote(marks))", "--json"])

    try sbd.advanceClock(ScheduleFireTests.every + 30_000)
    try sbd.waitFor("the restore to start", timeout: 30) { sbd.restoreRuns().count == 1 }
    try sbd.advanceClock(ScheduleFireTests.every + 30_000)
    sleep(2)
    #expect(!itemExists(at: marks))
    #expect(try sbd.reclaimState(s.id) == "restoring")

    try FileManager.default.removeItem(atPath: sbd.restoreHold)
    try sbd.waitFor("the restore to end", timeout: 60) { try sbd.reclaimField(s.id) == nil }
    try sbd.advanceClock(ScheduleFireTests.every + 30_000)
    try sbd.waitFor("the script to run", timeout: 30) { itemExists(at: marks) }
    #expect(sbd.restoreRuns().count == 1)
  }

  /// The restore runs below no pane, so only sbd's own cancel stops it. The restore's sleep outlasts the wait below.
  @Test func removingASessionStopsItsRunningRestore() throws {
    let github = try FakeGitHub()
    let (sbd, first) = try reclaimable(github, reclaim: ["maxConcurrentRestores": 1])
    let second = try reclaimableSession(sbd, branch: "haacked/second")
    try sleepingRestore(sbd)
    try sbd.reclaimed(first)
    try sbd.reclaimed(second)
    try sbd.sb("send", first.id, message)
    let pid = try sbd.waitFor(
      "the restore's pid", timeout: 30, fetch: { sbd.stubPid(sbd.restorePidFile) }, until: { _ in true })
    try sbd.sb("send", second.id, message)
    try #require(try sbd.reclaimField(second.id)?["restoreSince"]?.int == nil)

    try sbd.sb("rm", first.id)

    try sbd.waitFor("the removed session's restore to stop", timeout: 30) { !sbd.runs(Int(pid)) }
    try sbd.waitFor("the second restore to take the slot", timeout: 30) { sbd.restoreRuns().count == 2 }
  }

  /// Start Now asks for claude, so it gets the refusal that names `sb restore`. Showing the session does not.
  @Test func startNowRefusesAReclaimedSessionWithTheRestoreHint() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    try sbd.reclaimed(s)

    let r = try sbd.run(["live", "--next", s.id])

    #expect(r.status != 0)
    #expect(r.stderr.contains("sb restore \(s.id)"), Comment(rawValue: text(r)))
    #expect(try sbd.reclaimState(s.id) == "reclaimed")
    #expect(sbd.restoreRuns().isEmpty)
  }

  /// `sb restore` asks for claude with no message. The request is part of the saved record, so the restore that
  /// waited for a slot through a restart still starts claude.
  @Test func aQueuedRestoreStartsClaudeAfterARestart() throws {
    let github = try FakeGitHub()
    let (sbd, first) = try reclaimable(github, reclaim: ["maxConcurrentRestores": 1])
    let second = try reclaimableSession(sbd, branch: "haacked/second")
    try sbd.reclaimed(first)
    try sbd.reclaimed(second)
    FileManager.default.createFile(atPath: sbd.restoreHold, contents: nil)
    defer { try? FileManager.default.removeItem(atPath: sbd.restoreHold) }
    try sbd.sb("send", first.id, message)
    try sbd.waitFor("the first restore to start", timeout: 30) { !sbd.restoreRuns().isEmpty }
    try sbd.sb("restore", second.id)
    try #require(try sbd.reclaimField(second.id)?["restoreSince"]?.int == nil)

    let mark = try sbd.lastEventId(second.id)
    sbd.stopSbd()
    try FileManager.default.removeItem(atPath: sbd.restoreHold)
    try sbd.startSbd()

    try sbd.waitFor("the second session's reclaim to end", timeout: 60) { try sbd.reclaimField(second.id) == nil }
    try sbd.waitFor("claude's launch", timeout: 30) { try !sbd.launchEvents(second.id, after: mark).isEmpty }
  }

  /// git lists the ignored `node_modules/` as one path, so the status of the session's checkout doesn't show the
  /// edit inside the dependency's own checkout.
  @Test func aDependencyCheckoutWithAnEditStaysInPlace() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try reclaimable(github)
    let dependency = "\(s.cwd)/vendor/node_modules/dep"
    let cloned = try runCommand("/usr/bin/git", ["clone", "-q", sbd.widgets, dependency])
    try #require(cloned.status == 0, Comment(rawValue: cloned.stderr))
    try write("\(dependency)/local-notes.md", "a local edit")

    try sbd.reclaimed(s)

    #expect(try String(contentsOfFile: "\(dependency)/local-notes.md", encoding: .utf8) == "a local edit")
    #expect(!itemExists(at: "\(s.cwd)/node_modules"))
  }

  @Test func removingAReclaimedSessionDeletesItsReclaimedFolder() throws {
    let github = try FakeGitHub()
    let (sbd, s) = try failedRestore(github)
    try #require(FileManager.default.fileExists(atPath: sbd.home.reclaimedFolder(s.id)))

    try sbd.sb("rm", s.id)

    // sbd deletes the folder on its trash queue after `rm` returns.
    try sbd.waitFor("the reclaimed folder to go") { !itemExists(at: sbd.home.reclaimedFolder(s.id)) }
  }
}
