import Foundation
import SwitchboardCore
import Testing

/// The gate file that keeps a turn running after the request in it got its answer.
private let holdTurn = "hold-turn"

/// A state that `sb rm` refuses, and the text that names it in the refusal.
private struct RefusedShape: Sendable {
  let name: String
  let refusal: String
  var flags = ["--worktree"]
  let apply: @Sendable (Instance, String, SessionSummary) throws -> Void

  static let all: [RefusedShape] = [
    RefusedShape(name: "modified", refusal: "uncommitted") { sbd, _, s in
      try pushedFile(sbd, s)
      try write("changed", s, "tracked.txt")
    },
    RefusedShape(name: "untracked", refusal: "uncommitted") { _, _, s in try write("new", s, "notes.txt") },
    RefusedShape(name: "assume-unchanged", refusal: "git status skips") { sbd, _, s in
      try pushedFile(sbd, s)
      try sbd.git(s.cwd, "update-index", "--assume-unchanged", "tracked.txt")
      try write("changed", s, "tracked.txt")
    },
    RefusedShape(name: "unpushed", refusal: "not on a pushed branch") { sbd, _, s in
      try sbd.commit(s.cwd, "local.txt")
    },
    RefusedShape(name: "locked", refusal: "is a locked worktree") { sbd, repo, s in
      try sbd.git(repo, "worktree", "lock", s.cwd)
    },
    RefusedShape(name: "shared", refusal: "also runs in") { sbd, repo, s in
      let other = try sbd.worktreeSession(repo, branch: branch("shared"))
      try #require(other.cwd == s.cwd)
    },
    RefusedShape(name: "to-do", refusal: "has an open to-do") { sbd, _, s in
      _ = try sbd.addTodo(s.id, "tell Alex in #flags that the fix shipped")
    },
    RefusedShape(name: "unmerged", refusal: "merged", flags: ["--worktree", "--delete-branch"]) { sbd, _, s in
      try pushedFile(sbd, s)
    },
  ]

  static func branch(_ name: String) -> String { "haacked/\(name)" }

  private static func write(_ text: String, _ s: SessionSummary, _ file: String) throws {
    try text.write(toFile: "\(s.cwd)/\(file)", atomically: true, encoding: .utf8)
  }

  private static func pushedFile(_ sbd: Instance, _ s: SessionSummary) throws {
    try sbd.commit(s.cwd, "tracked.txt")
    try sbd.git(s.cwd, "push", "-q", "origin", "HEAD")
  }
}

/// Work that lands in the worktree after the request's checks passed.
enum LateWork: String, CaseIterable, Sendable {
  case file
  case commit
  /// claude writes the file when the stop reaches it, which is after the job's first check.
  case fileDuringTheStop
}

/// A request that sbd refuses for a session that the removal job holds.
enum RefusedAct: String, CaseIterable, Sendable {
  case send
  case open
  case pause

  func arguments(_ id: String) -> [String] { self == .send ? ["send", id, "keep this session"] : [rawValue, id] }
}

/// How the job takes the worktree's folder away, with the gate before the block that does it.
enum FolderStep: String, CaseIterable, Sendable {
  case moveToTheTrash
  case deleteInPlace

  var gate: String { self == .moveToTheTrash ? "hold-removal-rename" : "hold-removal-delete" }
  /// The config that makes sbd treat the trash as on another volume, so the worktree goes in place.
  var config: [String: JSON] { self == .moveToTheTrash ? [:] : ["testTrashOtherVolume": true] }
}

/// `sb rm <self> --worktree` from inside a work session: sbd checks the worktree at the request and removes the
/// session once its turn ends.
@Suite(.blocking(timeLimit: .seconds(180))) struct SelfRemovalTests {
  // MARK: Helpers

  private func cleanSession(_ sbd: Instance) throws -> (repo: String, s: SessionSummary) {
    let repo = try sbd.repoWithOrigin()
    return (repo, try sbd.worktreeSession(repo))
  }

  /// Runs `sb` with the arguments in the session's Claude pane, inside a turn that ends once `hold-turn` is gone.
  private func runInHeldTurn(_ sbd: Instance, _ id: String, _ args: [String]) throws -> CommandResult {
    sbd.hold(holdTurn)
    try sbd.writeSbScript("self-rm", args)
    let path = sbd.gate("self-rm.sh")
    let script = try String(contentsOfFile: path, encoding: .utf8)
    try "\(script)while [ -e \"$SB_HOME/\(holdTurn)\" ]; do sleep 0.05; done\n"
      .write(toFile: path, atomically: true, encoding: .utf8)
    try sbd.sb("send", id, "run self-rm")
    return try sbd.scriptResult("self-rm")
  }

  private func runInShell(_ sbd: Instance, _ t: Terminals, _ name: String, _ args: [String]) throws -> CommandResult {
    try sbd.writeSbScript(name, args)
    try sbd.typeInShell(t, "sh \"$SB_HOME/\(name).sh\"")
    return try sbd.scriptResult(name)
  }

  /// Asks for the removal in a turn that keeps running, and checks that sbd stored the request.
  private func requestInHeldTurn(_ sbd: Instance, _ id: String, _ flags: [String] = []) throws {
    let r = try runInHeldTurn(sbd, id, ["rm", id, "--worktree"] + flags)
    try #require(r.status == 0, Comment(rawValue: r.stderr))
    try #require(try sbd.get(id).atTurnEnd?.value.removal != nil)
  }

  /// Asks for the removal from the shell pane while no turn runs. The caller holds the job, because the removal
  /// closes the pane that the command runs in.
  private func requestFromShell(_ sbd: Instance, _ t: Terminals, _ id: String) throws {
    let r = try runInShell(sbd, t, "self-rm", ["rm", id, "--worktree"])
    try #require(r.status == 0, Comment(rawValue: r.stderr))
  }

  /// Queues the session's removal of itself behind another session's, which the job holds at `hold-removal`.
  private func queueBehindAnother(
    _ sbd: Instance, _ repo: String, _ t: Terminals, _ id: String
  ) throws -> SessionSummary {
    let first = try sbd.worktreeSession(repo, branch: "haacked/first")
    sbd.hold(holdRemoval)
    try sbd.holdForRemoval(first.id)
    try sbd.waitForRemoval(first.id, "running")
    try requestFromShell(sbd, t, id)
    try sbd.waitForRemoval(id, "queued")
    return first
  }

  /// Types a prompt into the Claude pane and waits for its reply. `sb send` can't reach a session that the job holds.
  private func typedTurn(_ sbd: Instance, _ t: Terminals, _ id: String, _ text: String) throws {
    try sbd.typeLine(t, pane: t.claude, text)
    try sbd.waitFor(id, "the reply to \(text)", timeout: 30) { $0.lastReply == "Done: \(text)" }
  }

  private func waitUntilCancelled(_ sbd: Instance, _ id: String) throws {
    try sbd.waitFor("the removal of \(id) to be cancelled", timeout: 60) {
      try !sbd.events(id, kind: "turn-end-cancelled").isEmpty
    }
  }

  /// Checks after several ticks that no removal waits and that the session, its folder, and its claude are there.
  private func expectKept(
    _ sbd: Instance, _ s: SessionSummary, claude: Int?, sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    try tick(sbd)
    let now = try sbd.get(s.id)
    #expect(now.atTurnEnd == nil, sourceLocation: sourceLocation)
    #expect(now.removal == nil, sourceLocation: sourceLocation)
    #expect(try sbd.intact(s), sourceLocation: sourceLocation)
    if let claude { #expect(Processes.exists(claude), "sbd ended claude", sourceLocation: sourceLocation) }
  }

  private func expectGone(
    _ sbd: Instance, _ repo: String, _ s: SessionSummary, sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    try sbd.waitUntilGone(s.id)
    #expect(!FileManager.default.fileExists(atPath: s.cwd), sourceLocation: sourceLocation)
    #expect(
      try !sbd.git(repo, "worktree", "list", "--porcelain").contains(s.cwd), sourceLocation: sourceLocation)
  }

  // MARK: The removal

  @Test func aCleanSessionFinishesItsTurnAndThenGoesWithItsWorktree() throws {
    let sbd = try Instance()
    let (repo, s) = try cleanSession(sbd)
    let claude = try sbd.waitForClaudePid(s.id)
    sbd.hold(holdRemoval)

    let r = try runInHeldTurn(sbd, s.id, ["rm", s.id, "--worktree", "--json"])
    try tick(sbd)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    let answer = try parse(r)
    #expect(answer["removes_at_turn_end"]?.string == s.id)
    #expect(answer["note"]?.string?.contains("sb resume \(s.id)") == true, Comment(rawValue: answer.text))
    #expect(answer["removed"] == nil)
    let asked = try #require(try sbd.get(s.id).atTurnEnd?.value.removal)
    #expect(!asked.branch && !asked.remoteBranch)
    #expect(try sbd.removal(s.id) == nil, "the job took the session during its turn")
    #expect(Processes.exists(claude), "sbd ended claude during its turn")
    #expect(try sbd.intact(s))
    let shown = try sbd.sb("get", s.id)
    #expect(shown.contains("at turn end:  removes itself and its worktree"), Comment(rawValue: shown))

    try sbd.release(holdTurn)
    try sbd.waitForRemoval(s.id, "running")
    #expect(try sbd.get(s.id).lastReply == "Ran self-rm.")
    try sbd.release(holdRemoval)

    try expectGone(sbd, repo, s)
    #expect(try sbd.localBranch(repo, RefusedShape.branch("feature")))
  }

  /// No turn runs, so the next tick hands the removal to the job.
  @Test func aRequestFromTheShellPaneRemovesAnIdleSession() throws {
    let sbd = try Instance()
    let (repo, s) = try cleanSession(sbd)
    let terminals = try sbd.client.terminals(s.id)
    sbd.hold(holdRemoval)

    let r = try runInShell(sbd, terminals, "self-rm", ["rm", s.id, "--worktree"])

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(r.stdout.contains("sb resume \(s.id)"), Comment(rawValue: r.stdout))
    #expect(!r.stdout.contains("removed \(s.id)"), Comment(rawValue: r.stdout))
    try sbd.waitForRemoval(s.id, "running")
    try sbd.release(holdRemoval)
    try expectGone(sbd, repo, s)
  }

  @Test func aMergedBranchGoesOnlyWithDeleteBranch() throws {
    let m = try MergedPRRepo()
    let kept = try m.merged(.breaker)
    let deleted = try m.merged(.groups)
    try m.pollUntilDone(kept, deleted)

    try requestInHeldTurn(m.sbd, kept.id)
    try m.sbd.release(holdTurn)
    try expectGone(m.sbd, m.repo, kept)
    try FileManager.default.removeItem(atPath: m.sbd.gate("self-rm.status"))
    try requestInHeldTurn(m.sbd, deleted.id, ["--delete-branch"])
    try m.sbd.release(holdTurn)
    try expectGone(m.sbd, m.repo, deleted)

    #expect(try m.sbd.localBranch(m.repo, RemovalPR.breaker.branch))
    #expect(try !m.sbd.localBranch(m.repo, RemovalPR.groups.branch))
  }

  // MARK: Refusals at the request

  @Test func theRequestGivesTheRefusalThatRmGivesFromOutside() throws {
    let sbd = try Instance()
    let repo = try sbd.repoWithOrigin()
    for shape in RefusedShape.all {
      let label = Comment(rawValue: shape.name)
      let s = try sbd.worktreeSession(repo, branch: RefusedShape.branch(shape.name))
      let claude = try sbd.waitForClaudePid(s.id)
      try shape.apply(sbd, repo, s)
      let script = "self-\(shape.name)"
      let args = ["rm", s.id] + shape.flags

      let outside = try sbd.run(args)
      try sbd.writeSbScript(script, args)
      try sbd.sb("send", s.id, "run \(script)")
      let inside = try sbd.scriptResult(script)
      try sbd.waitFor(s.id, "the turn to end") { $0.lastReply == "Ran \(script)." }

      #expect(outside.status != 0, label)
      #expect(outside.stderr.contains(shape.refusal), "\(shape.name): \(outside.stderr)")
      #expect(inside.status == outside.status, label)
      #expect(inside.stderr == outside.stderr, label)
      #expect(try sbd.events(s.id, kind: "removal-requested").isEmpty, label)
      try expectKept(sbd, s, claude: claude)
    }
  }

  @Test func aPausedSessionIsRefused() throws {
    let sbd = try Instance()
    let (_, s) = try cleanSession(sbd)
    let terminals = try sbd.client.terminals(s.id)
    try sbd.sb("pause", s.id)

    let r = try runInShell(sbd, terminals, "self-rm", ["rm", s.id, "--worktree"])

    #expect(r.status != 0, Comment(rawValue: r.stdout))
    #expect(r.stderr.contains("is paused"), Comment(rawValue: r.stderr))
    try expectKept(sbd, s, claude: nil)
  }

  @Test func aManagerConversationIsRefused() throws {
    let sbd = try Instance()
    let c = try idleConversation(sbd)
    let claude = try sbd.waitForClaudePid(c.id)
    try sbd.writeSbScript("self-rm", ["rm", c.id, "--worktree"])

    try sbd.sb("send", c.id, "run self-rm")
    let r = try sbd.scriptResult("self-rm")

    #expect(r.status != 0, Comment(rawValue: r.stdout))
    #expect(r.stderr.contains("only you can end a conversation"), Comment(rawValue: r.stderr))
    try expectKept(sbd, c, claude: claude)
  }

  /// git waits inside the request's checks while a whole turn starts and ends, so only the prompt count shows it.
  /// A prompt with `sent` goes through `sb send`, which sbd takes because the request itself deletes nothing.
  @Test(arguments: [
    ("keep this session", false),
    (#"<cross-session-message from="sxyz12">wait</cross-session-message>"#, false),
    ("keep this session", true),
  ])
  func aPromptDuringTheRequestsChecksRefusesTheRequest(_ prompt: String, sent: Bool) throws {
    let sbd = try Instance()
    let (_, s) = try cleanSession(sbd)
    let gate = try sbd.holdRemovalChecks()
    let claude = try sbd.waitForClaudePid(s.id)
    let terminals = try sbd.client.terminals(s.id)
    try sbd.writeSbScript("self-rm", ["rm", s.id, "--worktree"])

    try sbd.typeInShell(terminals, "sh \"$SB_HOME/self-rm.sh\"")
    try sbd.waitFor("the request's git check to start", timeout: 30) {
      FileManager.default.fileExists(atPath: gate.started)
    }
    if sent {
      try sbd.sb("send", s.id, prompt)
      try sbd.waitFor(s.id, "the reply to the message", timeout: 30) { $0.lastReply == "Done: \(prompt)" }
    } else {
      try typedTurn(sbd, terminals, s.id, prompt)
    }
    gate.release()
    let r = try sbd.scriptResult("self-rm")

    #expect(r.status != 0, Comment(rawValue: r.stdout))
    #expect(r.stderr.contains("prompt"), Comment(rawValue: r.stderr))
    try expectKept(sbd, s, claude: claude)
  }

  // MARK: Work after the request

  @Test(arguments: LateWork.allCases)
  func workAfterTheRequestFailsTheRemovalAndKeepsTheFolder(_ work: LateWork) throws {
    let sbd = try Instance()
    let (repo, s) = try cleanSession(sbd)
    let file = "\(s.cwd)/late.txt"
    if work == .fileDuringTheStop {
      try sbd.sb("send", s.id, "onterm late.txt")
      try sbd.waitFor(s.id, "the stub to arm its SIGTERM file") { $0.lastReply?.contains("when I stop") == true }
    }

    try requestInHeldTurn(sbd, s.id)
    switch work {
    case .file: try "late".write(toFile: file, atomically: true, encoding: .utf8)
    case .commit: try sbd.commit(s.cwd, "late.txt")
    case .fileDuringTheStop: break
    }
    try sbd.release(holdTurn)
    try sbd.waitForRemoval(s.id, "failed")

    let failed = try sbd.get(s.id)
    #expect(failed.state == .needsYou, "\(failed.state): \(failed.reason)")
    #expect(failed.reason.hasPrefix("Delete failed: "), Comment(rawValue: failed.reason))
    #expect(failed.atTurnEnd == nil)
    #expect(try sbd.intact(s))
    #expect(FileManager.default.fileExists(atPath: file))

    if work == .file {
      try FileManager.default.removeItem(atPath: file)
      _ = try sbd.client.call("rm-retry", ["session": .string(s.id)])
      try expectGone(sbd, repo, s)
    } else {
      _ = try sbd.client.call("rm-keep", ["session": .string(s.id)])
      try expectKept(sbd, s, claude: nil)
      #expect(FileManager.default.fileExists(atPath: file))
    }
  }

  // MARK: Prompts after the request

  /// The message waits in sbd's queue until the turn ends, so the removal has to wait for it.
  @Test func aMessageDuringTheTurnCancelsTheRemoval() throws {
    let sbd = try Instance()
    let (_, s) = try cleanSession(sbd)
    let claude = try sbd.waitForClaudePid(s.id)
    try requestInHeldTurn(sbd, s.id)

    try sbd.sb("send", s.id, "keep this session")
    try sbd.release(holdTurn)

    try sbd.waitFor(s.id, "the reply to the message", timeout: 30) { $0.lastReply == "Done: keep this session" }
    try waitUntilCancelled(sbd, s.id)
    try expectKept(sbd, s, claude: claude)
  }

  /// sbd refuses the pause because its sender names another session as itself.
  @Test func aPauseFromAMisnamedSenderCancelsTheRemoval() throws {
    let sbd = try Instance()
    let (_, s) = try cleanSession(sbd)
    let claude = try sbd.waitForClaudePid(s.id)
    let worker = try sbd.idleSession(name: "worker")
    let other = try sbd.idleSession(name: "other")
    try requestInHeldTurn(sbd, s.id)

    try sbd.writeScript("pause-other", "CLAUDECODE=1 SB_SESSION_ID=\(other.id) '\(Instance.bin)/sb' pause \(s.id)")
    try sbd.sb("send", worker.id, "run pause-other")
    let refused = try sbd.scriptResult("pause-other")

    #expect(refused.stderr.contains("but it runs inside worker"), Comment(rawValue: refused.stderr))
    try waitUntilCancelled(sbd, s.id)
    try sbd.release(holdTurn)
    try sbd.waitFor(s.id, "the turn to end") { $0.lastReply == "Ran self-rm." }
    try expectKept(sbd, s, claude: claude)
  }

  /// The message left sbd's queue for the paste queue, and a job's report then confirmed a prompt that wasn't it. sbd
  /// counts the paste until it ends, so the request is refused before and accepted after.
  @Test func aPasteThatHasNotRunRefusesTheRequestUntilItEnds() throws {
    let sbd = try Instance()
    let (repo, s) = try cleanSession(sbd)
    let terminals = try sbd.client.terminals(s.id)
    sbd.hold("hold-paste")
    try sbd.sb("send", s.id, "keep this session")
    try sbd.waitFor(s.id, "the message to leave the queue") { ($0.heldMessages ?? 0) == 0 }
    try sbd.postHook(
      s.id, "UserPromptSubmit", ["prompt": "<task-notification>done</task-notification>", "prompt_id": "report"])
    try sbd.postHook(s.id, "Stop", ["prompt_id": "report", "last_assistant_message": "The job is done."])

    let refused = try runInShell(sbd, terminals, "early-rm", ["rm", s.id, "--worktree"])

    #expect(refused.status != 0)
    #expect(refused.stderr.contains("a message waits"), Comment(rawValue: refused.stderr))
    #expect(try sbd.get(s.id).atTurnEnd == nil)
    try sbd.release("hold-paste")
    try sbd.waitFor(s.id, "the reply to the message", timeout: 30) { $0.lastReply == "Done: keep this session" }
    sbd.hold(holdRemoval)
    try requestFromShell(sbd, terminals, s.id)
    try sbd.waitForRemoval(s.id, "running")
    try sbd.release(holdRemoval)
    try expectGone(sbd, repo, s)
  }

  /// The job is busy with another session, so the removal is still queued when the prompt arrives.
  @Test func aPromptWhileTheRemovalIsQueuedCancelsIt() throws {
    let sbd = try Instance()
    let (repo, s) = try cleanSession(sbd)
    let claude = try sbd.waitForClaudePid(s.id)
    let terminals = try sbd.client.terminals(s.id)
    let first = try queueBehindAnother(sbd, repo, terminals, s.id)

    try typedTurn(sbd, terminals, s.id, "keep this session")
    try waitUntilCancelled(sbd, s.id)
    try sbd.release(holdRemoval)

    try sbd.waitUntilGone(first.id)
    try expectKept(sbd, s, claude: claude)
  }

  @Test func resumeWhileTheRemovalIsQueuedCancelsItAndDeliversTheMessage() throws {
    let sbd = try Instance()
    let (repo, s) = try cleanSession(sbd)
    let claude = try sbd.waitForClaudePid(s.id)
    let terminals = try sbd.client.terminals(s.id)
    let first = try queueBehindAnother(sbd, repo, terminals, s.id)

    try sbd.sb("resume", s.id, "--message", "keep this session")
    #expect(try sbd.events(s.id, kind: "turn-end-cancelled").count == 1)
    try sbd.waitFor(s.id, "the reply to the message", timeout: 30) { $0.lastReply == "Done: keep this session" }
    try sbd.release(holdRemoval)

    try sbd.waitUntilGone(first.id)
    try expectKept(sbd, s, claude: claude)
  }

  /// The message cancels the queued removal, so sbd then takes it.
  @Test func aMessageWhileTheRemovalIsQueuedCancelsItAndArrives() throws {
    let sbd = try Instance()
    let (repo, s) = try cleanSession(sbd)
    let claude = try sbd.waitForClaudePid(s.id)
    let terminals = try sbd.client.terminals(s.id)
    let first = try queueBehindAnother(sbd, repo, terminals, s.id)

    try sbd.sb("send", s.id, "keep this session")

    #expect(try sbd.events(s.id, kind: "turn-end-cancelled").count == 1)
    try sbd.waitFor(s.id, "the reply to the message", timeout: 30) { $0.lastReply == "Done: keep this session" }
    try sbd.release(holdRemoval)
    try sbd.waitUntilGone(first.id)
    try expectKept(sbd, s, claude: claude)
  }

  /// The job runs the removal, so sbd refuses the request. The request still shows that someone wants the session.
  @Test(arguments: RefusedAct.allCases)
  func aRequestThatTheJobRefusesStillCancelsTheRemoval(_ act: RefusedAct) throws {
    let sbd = try Instance()
    let (_, s) = try cleanSession(sbd)
    let claude = try sbd.waitForClaudePid(s.id)
    let terminals = try sbd.client.terminals(s.id)
    sbd.hold(holdRemoval)
    try requestFromShell(sbd, terminals, s.id)
    try sbd.waitForRemoval(s.id, "running")

    let refused = try sbd.run(act.arguments(s.id))

    #expect(refused.status != 0, Comment(rawValue: refused.stdout))
    #expect(refused.stderr.contains("sbd cancelled that"), Comment(rawValue: refused.stderr))
    try sbd.release(holdRemoval)
    try waitUntilCancelled(sbd, s.id)
    try expectKept(sbd, s, claude: claude)
  }

  /// The job stopped claude and ran its checks again. A resume before the folder goes keeps the session, with claude
  /// stopped. Without one, the job removes the session.
  @Test(arguments: FolderStep.allCases, [false, true])
  func aResumeAfterTheStopKeepsTheFolder(_ step: FolderStep, resumes: Bool) throws {
    let sbd = try Instance(config: step.config)
    let (repo, s) = try cleanSession(sbd)
    let terminals = try sbd.client.terminals(s.id)
    sbd.hold(holdRemoval)
    sbd.hold(step.gate)
    try requestFromShell(sbd, terminals, s.id)
    try sbd.waitForRemoval(s.id, "running")
    try sbd.release(holdRemoval)
    try sbd.waitFor(s.id, "the job to stop claude", timeout: 60) { !$0.live }

    if resumes {
      let refused = try sbd.run("resume", s.id)
      // The test's `sb` counts as the app. Under load, sbd can fail to read the app's processes.
      let refusals = ["sbd cancelled that", "can't confirm that the app sent this"]
      #expect(refusals.contains { refused.stderr.contains($0) }, Comment(rawValue: refused.stderr))
    }
    try sbd.release(step.gate)

    guard resumes else { return try expectGone(sbd, repo, s) }
    try waitUntilCancelled(sbd, s.id)
    try expectKept(sbd, s, claude: nil)
  }

  /// A whole turn starts and ends while the job holds the session and before it stops anything. Without a write, git
  /// finds nothing to refuse, so only the prompt count keeps the session. With one, the job's first git check fails,
  /// and the prompt still cancels the removal, so the session shows no failed delete.
  @Test(arguments: [false, true])
  func aTurnWhileTheJobHoldsTheSessionKeepsTheSession(writes: Bool) throws {
    let sbd = try Instance()
    let (_, s) = try cleanSession(sbd)
    let claude = try sbd.waitForClaudePid(s.id)
    let terminals = try sbd.client.terminals(s.id)
    let file = "\(s.cwd)/late.txt"
    sbd.hold(holdRemoval)
    try requestFromShell(sbd, terminals, s.id)
    try sbd.waitForRemoval(s.id, "running")

    try typedTurn(sbd, terminals, s.id, "keep this session")
    if writes { try "late".write(toFile: file, atomically: true, encoding: .utf8) }
    try sbd.release(holdRemoval)

    try sbd.waitFor("the job to let go of \(s.id)", timeout: 60) { try sbd.removalState(s.id) != "running" }
    #expect(try sbd.intact(s))
    #expect(FileManager.default.fileExists(atPath: file) == writes)
    try waitUntilCancelled(sbd, s.id)
    try expectKept(sbd, s, claude: claude)
  }

  @Test(arguments: [false, true])
  func resumeCancelsTheRemoval(fromInside: Bool) throws {
    let sbd = try Instance()
    let (_, s) = try cleanSession(sbd)
    let claude = try sbd.waitForClaudePid(s.id)
    let terminals = try sbd.client.terminals(s.id)
    try requestInHeldTurn(sbd, s.id)

    if fromInside {
      let r = try runInShell(sbd, terminals, "self-resume", ["resume", s.id])
      #expect(r.status == 0, Comment(rawValue: r.stderr))
    } else {
      try sbd.sb("resume", s.id)
    }
    #expect(try sbd.get(s.id).atTurnEnd == nil)
    try sbd.release(holdTurn)

    try sbd.waitFor(s.id, "the turn to end") { $0.lastReply == "Ran self-rm." }
    #expect(try sbd.events(s.id, kind: "turn-end-cancelled").count == 1)
    try expectKept(sbd, s, claude: claude)
  }

  // MARK: Turns that no user started

  /// A prompt's text can't prove who wrote it, so the report turn of a background job cancels the removal as any
  /// prompt does. The turn starts and ends while the job holds the session.
  @Test func aJobsReportCancelsTheRemoval() throws {
    let sbd = try Instance()
    let (_, s) = try cleanSession(sbd)
    let claude = try sbd.waitForClaudePid(s.id)
    let terminals = try sbd.client.terminals(s.id)
    try sbd.sb("send", s.id, "background 1 held")
    try sbd.waitFor(s.id, "the turn that starts the job") { $0.lastReply == "Started a job of 1 s." }
    sbd.hold(holdRemoval)
    try requestFromShell(sbd, terminals, s.id)
    try sbd.waitForRemoval(s.id, "running")

    sbd.hold("report")
    try sbd.waitFor("the job's report turn to end", timeout: 30) {
      let events = try sbd.events(s.id)
      let report = events.first {
        $0.kind == "UserPromptSubmit" && $0.data["prompt"]?.string?.hasPrefix("<task-notification>") == true
      }
      return report.map { r in events.contains { $0.kind == "Stop" && $0.id > r.id } } ?? false
    }
    try sbd.release(holdRemoval)

    try waitUntilCancelled(sbd, s.id)
    try expectKept(sbd, s, claude: claude)
  }

  /// A subagent can outlast the turn that started it.
  @Test func aSubagentThatRunsAtTheStopHoldsTheRemovalBack() throws {
    let sbd = try Instance()
    let (repo, s) = try cleanSession(sbd)
    let terminals = try sbd.client.terminals(s.id)
    sbd.hold(holdRemoval)
    try requestFromShell(sbd, terminals, s.id)
    try sbd.waitForRemoval(s.id, "running")

    try expectRearmed(
      sbd, s, start: { try sbd.postHook(s.id, "SubagentStart", ["agent_id": "agent-1"]) },
      end: { try sbd.postHook(s.id, "SubagentStop", ["agent_id": "agent-1"]) })

    try expectGone(sbd, repo, s)
  }

  /// Opens the work with `start`, lets the job reach its stop, and checks that the request is stored again and that
  /// nothing stopped. `end` ends the work.
  private func expectRearmed(
    _ sbd: Instance, _ s: SessionSummary, start: () throws -> Void, end: () throws -> Void
  ) throws {
    let claude = try sbd.waitForClaudePid(s.id)
    try start()
    try sbd.release(holdRemoval)
    try sbd.waitFor(s.id, "the request to be stored again", timeout: 60) {
      $0.removal == nil && $0.atTurnEnd?.value.removal != nil
    }
    #expect(Processes.exists(claude), "sbd ended claude")
    #expect(try sbd.intact(s))
    #expect(try sbd.events(s.id, kind: "turn-end-cancelled").isEmpty)
    try end()
  }

  // MARK: Restarts

  /// claude's hooks from while sbd was down are lost, so sbd can't tell whether the turn that runs is the turn that
  /// asked.
  @Test func aRestartDuringTheTurnDropsTheRequest() throws {
    let sbd = try Instance()
    let (_, s) = try cleanSession(sbd)
    let claude = try sbd.waitForClaudePid(s.id)
    try requestInHeldTurn(sbd, s.id)

    sbd.stopSbd()
    try sbd.startSbd()
    try waitUntilCancelled(sbd, s.id)
    try sbd.release(holdTurn)

    try sbd.waitFor(s.id, "the turn to end") { $0.lastReply == "Ran self-rm." }
    try expectKept(sbd, s, claude: claude)
  }

  /// claude ends while sbd is down, so sbd can't tell whether a prompt arrived.
  @Test func aRestartAfterClaudeDiedUnseenDropsTheRequest() throws {
    let sbd = try Instance()
    let (_, s) = try cleanSession(sbd)
    let claude = try sbd.waitForClaudePid(s.id)
    try requestInHeldTurn(sbd, s.id)

    sbd.stopSbd()
    kill(pid_t(claude), SIGKILL)
    try sbd.release(holdTurn)
    try sbd.startSbd()

    try waitUntilCancelled(sbd, s.id)
    try expectKept(sbd, s, claude: nil)
  }

  /// sbd ends while the job runs the removal. The job may have deleted part of the worktree in place, so the removal
  /// fails where the user sees it, and nothing more goes.
  @Test func aRestartWhileTheJobHoldsTheSessionFailsTheRemoval() throws {
    let sbd = try Instance()
    let (_, s) = try cleanSession(sbd)
    let claude = try sbd.waitForClaudePid(s.id)
    let terminals = try sbd.client.terminals(s.id)
    sbd.hold(holdRemoval)
    try requestFromShell(sbd, terminals, s.id)
    try sbd.waitForRemoval(s.id, "running")

    sbd.killSbd()
    try sbd.startSbd()
    let failed = try sbd.waitForRemoval(s.id, "failed")
    try sbd.release(holdRemoval)

    #expect(failed["error"]?.string?.contains("restarted") == true, "\(failed)")
    try tick(sbd)
    #expect(try sbd.get(s.id).atTurnEnd == nil)
    #expect(try sbd.get(s.id).removal?.state == .failed)
    #expect(try sbd.intact(s))
    #expect(Processes.exists(claude), "sbd ended claude")
  }

  // MARK: Commands that stay as they were

  /// `rm` without `--worktree` asks for no handoff. The removal can end the pane before the script records a status.
  @Test func plainRmFromTheClaudePaneKeepsTheWorktree() throws {
    let sbd = try Instance()
    let (repo, s) = try cleanSession(sbd)
    try sbd.writeSbScript("plain", ["rm", s.id])

    try sbd.sb("send", s.id, "run plain")

    try sbd.waitUntilGone(s.id)
    #expect(FileManager.default.fileExists(atPath: s.cwd))
    #expect(try sbd.localBranch(repo, RefusedShape.branch("feature")))
  }
}
