import Foundation
import SwitchboardCore
import Testing

/// Removing the worktree of a session that is marked Done: what starts it, what holds and cancels it, and what a
/// resume brings back. DoneWorktreeRefusalTests covers the checks, and DoneWorktreeRestartTests covers a stop of sbd.
@Suite(.blocking(timeLimit: .seconds(180))) struct DoneWorktreeTests {
  /// Longer than any test runs, so only a move of the clock ends it.
  private let delay = 600
  private let pastDelay: Int64 = 700_000

  /// A session that is marked Done and whose removal waits for the delay.
  private func waiting() throws -> (Instance, String, SessionSummary) {
    let sbd = try Instance.removingDoneWorktrees(delay: delay)
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    try sbd.sb("done", s.id)
    try #require(try sbd.doneWorktreeState(s.id) == "waiting")
    return (sbd, repo, s)
  }

  // MARK: The round trip

  @Test func aDoneSessionLosesItsWorktreeAndAResumeBringsItBack() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    let claude = try sbd.waitForClaudePid(s.id)
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("done", s.id)

    let record = try sbd.expectDoneRemoved(repo, s, at: tip)
    #expect(record["commit"]?.string == tip)
    #expect(record["branch"]?.string == s.branch)
    #expect(!Processes.exists(claude))
    let events = try sbd.events(s.id, after: mark)
    #expect(events.contains { $0.kind == "done-worktree-removed" })
    #expect(events.last { $0.kind == "worktree" }?.data["gone"] == true)
    #expect(!events.contains { $0.kind == "cleanup" }, "a session with a cleanup event can't recreate its worktree")

    try sbd.expectResumeWorks(s, at: tip)
  }

  @Test func theShippedDefaultRemovesTheWorktree() throws {
    let sbd = try Instance.removingDoneWorktrees(config: ["doneWorktrees": .null])
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    try #require(try sbd.config()["doneWorktrees"] == .null)

    try sbd.sb("done", s.id)

    try sbd.expectDoneRemoved(repo, s, at: tip)
  }

  @Test func filesThatAToolMakesAgainAreDeletedAndListed() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    try sbd.ignore("node_modules", in: repo)
    try write("x", to: "\(s.cwd)/node_modules/dep/index.js")

    try sbd.sb("done", s.id)

    let record = try sbd.expectDoneRemoved(repo, s, at: tip)
    #expect(record.text.contains("node_modules"), Comment(rawValue: record.text))
    // The app reads `ls` each second, so `ls` leaves out the paths.
    let listed = try sbd.sb("ls", "--json")
    #expect(listed.contains("doneWorktree") && !listed.contains("node_modules"), Comment(rawValue: listed))
    try sbd.expectResumeWorks(s, at: tip)
    #expect(!itemExists(at: "\(s.cwd)/node_modules"))
  }

  /// No tool that sbd knows makes `scratch.bin`, so only the repository's `rebuildable` list lets it go.
  @Test func aNameThatTheRepositoryListsAsRebuildableIsDeleted() throws {
    let sbd = try Instance.removingDoneWorktrees(
      config: ["reclaim": ["repos": ["acme/widgets": ["rebuildable": ["scratch.bin"]]]]])
    let repo = try sbd.gitHubCheckout("acme/widgets")
    let s = try sbd.worktreeSession(repo)
    try sbd.ignore("scratch.bin", in: repo)
    try write("x", to: "\(s.cwd)/scratch.bin")

    try sbd.sb("done", s.id)

    let record = try sbd.expectDoneRemoved(repo, s, at: try sbd.git(repo, "rev-parse", "main"))
    #expect(record.text.contains("scratch.bin"), Comment(rawValue: record.text))
  }

  // MARK: Commits that a resume still finds

  /// The stored commit is older than the amend, so a check against it would keep the worktree for a false reason.
  @Test func anAmendedBranchIsRemovedAndResumesAtTheAmendedCommit() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let old = try sbd.tip(s)
    _ = try turn(sbd, s.id, "read the commit")
    try sbd.waitFor("sbd to store the commit") { try sbd.storedHead(s.id) == old }
    try Repos.git(s.cwd, Repos.identity + ["commit", "-q", "--amend", "-m", "amended"])
    try sbd.push(s)
    let amended = try sbd.tip(s)
    try #require(amended != old)
    try #require(try sbd.storedHead(s.id) == old)

    try sbd.sb("done", s.id)

    try sbd.expectDoneRemoved(repo, s, at: amended)
    #expect(try sbd.storedHead(s.id) == amended)
    try sbd.expectResumeWorks(s, at: amended)
  }

  /// The squash merge left the commits on no remote. The local branch keeps them, and the merged PR names them.
  @Test func aMergedPRsHeadIsRemovedAndResumes() throws {
    let m = try MergedPRRepo(config: doneWorktreesOn)
    let s = try m.merged(.breaker)
    try m.pollUntilDone(s)
    let tip = try m.sbd.tip(s)

    try m.sbd.sb("done", s.id)

    try m.sbd.expectDoneRemoved(m.repo, s, at: tip)
    try m.sbd.expectResumeWorks(s, at: tip)
  }

  /// A finished rebase leaves commits that only the worktree's HEAD log names. The pushed branch has their changes.
  @Test func aFinishedRebaseDoesNotKeepTheWorktree() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    try Repos.commit(repo, "second")
    try sbd.git(repo, "push", "-q", "origin", "main")
    try write("more", to: "\(s.cwd)/\(workFile)")
    try Repos.git(s.cwd, Repos.identity + ["commit", "-q", "-a", "--fixup", "HEAD"])
    try Repos.git(
      s.cwd, Repos.identity + ["-c", "sequence.editor=true", "rebase", "-q", "-i", "--autosquash", "main"])
    try sbd.push(s)
    let tip = try sbd.tip(s)
    let log = try sbd.git(s.cwd, "reflog", "HEAD", "--format=%H %gs").split(separator: "\n")
    let pick = try #require(log.first { $0.contains("rebase (pick)") }?.prefix(40))
    try #require(try sbd.git(repo, "for-each-ref", "--contains", String(pick)) == "")

    try sbd.sb("done", s.id)

    try sbd.expectDoneRemoved(repo, s, at: tip)
    try sbd.expectResumeWorks(s, at: tip)
  }

  // MARK: The setting

  @Test func aRepositoryThatTurnsItOffKeepsItsWorktrees() throws {
    let sbd = try Instance.removingDoneWorktrees(
      config: ["doneWorktrees": ["remove": true, "repos": ["Acme/Widgets": ["remove": false]]]])
    let repo = try sbd.gitHubCheckout("acme/widgets")
    let other = try sbd.gitHubCheckout("acme/gadgets")
    let s = try sbd.worktreeSession(repo)
    let claude = try sbd.waitForClaudePid(s.id)
    let before = try sbd.worktreeState(repo, s)

    try sbd.sb("done", s.id)

    try sbd.passTheDoneQueue(other)
    #expect(try sbd.worktreeState(repo, s) == before)
    #expect(try sbd.doneWorktree(s.id) == nil)
    #expect(Processes.exists(claude))
  }

  @Test func aRepositoryThatTurnsItOnRemovesItsWorktreesWithTheGlobalValueOff() throws {
    let sbd = try Instance.removingDoneWorktrees(
      config: ["doneWorktrees": ["remove": false, "repos": ["Acme/Widgets": ["remove": true]]]])
    let repo = try sbd.gitHubCheckout("acme/widgets")
    let s = try sbd.worktreeSession(repo)

    try sbd.sb("done", s.id)

    try sbd.expectDoneRemoved(repo, s, at: try sbd.git(repo, "rev-parse", "main"))
  }

  /// sbd can't tell what the user wants, so it keeps the worktree although the default is on.
  @Test(arguments: [
    Named("a misspelled key", #"{"doneWorktrees": {"remove": true, "removed": false}}"#),
    Named("a file that isn't JSON", #"{"doneWorktrees": {"remove": true}"#),
  ])
  func aSettingThatCannotBeReadKeepsTheWorktree(_ config: Named<String>) throws {
    let (sbd, repo, s) = try waiting()
    let claude = try sbd.waitForClaudePid(s.id)
    let before = try sbd.worktreeState(repo, s)
    try config.value.write(toFile: sbd.home.config, atomically: true, encoding: .utf8)

    try sbd.advanceClock(pastDelay)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains(sbd.home.config), Comment(rawValue: reason))
    #expect(try sbd.worktreeState(repo, s) == before)
    #expect(Processes.exists(claude))
  }

  /// sbd read the setting when it started, so only a second read finds the change.
  @Test func turningTheSettingOffInsideTheDelayKeepsTheWorktree() throws {
    let (sbd, repo, s) = try waiting()
    let before = try sbd.worktreeState(repo, s)
    try sbd.set("doneWorktrees", to: ["remove": false])

    try sbd.advanceClock(pastDelay)

    try sbd.waitFor("sbd to clear the record", timeout: 60) { try sbd.doneWorktree(s.id) == nil }
    #expect(try sbd.worktreeState(repo, s) == before)
  }

  /// The panes are closed by then, so only the read right before the rename finds the change.
  @Test func turningTheSettingOffBeforeTheRenameKeepsTheWorktree() throws {
    let held = try HeldDoneWorktree(at: DoneGate.rename)
    try held.sbd.set("doneWorktrees", to: ["remove": false])

    try held.sbd.release(DoneGate.rename)

    try held.sbd.waitUntilDoneWorktreeSettles(held.s.id)
    #expect(try held.sbd.doneWorktreeState(held.s.id) != "removed")
    #expect(try held.sbd.folderNumber(held.s.cwd) == held.folder)
  }

  /// The setting of the repository may differ from the global one, so an unknown repository keeps the worktree.
  @Test func anOriginThatGitCannotReadKeepsTheWorktree() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    sbd.stopSbd()
    try sbd.putBeforeGit(
      "case \"$*\" in *'remote get-url origin') [ -e '\(sbd.gate("fail-origin"))' ] && exit 128;; esac")
    try sbd.startSbd()
    sbd.hold("fail-origin")

    try sbd.expectDoneKeeps(repo, s, because: ["origin"]) { try sbd.release("fail-origin") }
  }

  // MARK: The delay, and what cancels it

  @Test func theDelayLeavesTheSessionAsItIs() throws {
    let (sbd, repo, s) = try waiting()
    let claude = try sbd.waitForClaudePid(s.id)

    try tick(sbd)

    #expect(try sbd.doneWorktreeState(s.id) == "waiting")
    #expect(itemExists(at: "\(s.cwd)/\(workFile)"))
    #expect(Processes.exists(claude))
    let tip = try sbd.tip(s)
    try sbd.advanceClock(pastDelay)
    try sbd.expectDoneRemoved(repo, s, at: tip)
  }

  @Test(arguments: ["undone", "resume", "pause"])
  func aCommandInsideTheDelayCancelsTheRemoval(_ command: String) throws {
    let (sbd, repo, s) = try waiting()
    let before = try sbd.worktreeState(repo, s)
    // `aResumeOfASessionWhoseClaudeRunsCancelsTheRemoval` covers a claude that runs.
    if command == "resume" { try sbd.stop(s.id) }

    try sbd.sb(command, s.id)

    #expect(try sbd.doneWorktree(s.id) == nil)
    try sbd.passTheDoneQueue(repo, advancing: pastDelay)
    #expect(try sbd.doneWorktree(s.id) == nil)
    #expect(try sbd.worktreeState(repo, s).files == before.files)
  }

  @Test func aResumeOfASessionWhoseClaudeRunsCancelsTheRemoval() throws {
    let (sbd, repo, s) = try waiting()
    let claude = try sbd.waitForClaudePid(s.id)
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("resume", s.id, "--message", "carry on now")

    #expect(try sbd.doneWorktree(s.id) == nil)
    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 1) == ["carry on now"])
    try sbd.passTheDoneQueue(repo, advancing: pastDelay)
    #expect(try sbd.doneWorktree(s.id) == nil)
    #expect(itemExists(at: "\(s.cwd)/\(workFile)"))
    #expect(Processes.exists(claude))
  }

  @Test func aPromptAfterTheMarkKeepsTheWorktree() throws {
    let (sbd, repo, s) = try waiting()
    let claude = try sbd.waitForClaudePid(s.id)

    _ = try turn(sbd, s.id, "one more thing")

    try sbd.waitForDoneWorktree(s.id, "kept")
    try sbd.waitForDoneWorktreeReason(s.id, "prompt", "message")
    try sbd.passTheDoneQueue(repo, advancing: pastDelay)
    #expect(try sbd.doneWorktreeState(s.id) == "kept")
    #expect(itemExists(at: "\(s.cwd)/\(workFile)"))
    #expect(Processes.exists(claude))
  }

  /// The paste waits at a gate, so claude gets the message only after the mark.
  @Test func aMessageSentBeforeTheMarkThatArrivesAfterItKeepsTheWorktree() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    _ = try turn(sbd, s.id, "first")
    sbd.hold("hold-paste")
    try sbd.sb("send", s.id, "one more thing")

    try sbd.sb("done", s.id)

    let held = try sbd.waitForDoneWorktreeReason(s.id, "a message is on its way")
    #expect(held["state"]?.string == "waiting")
    try sbd.release("hold-paste")
    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("a prompt or a message came"), Comment(rawValue: reason))
    #expect(itemExists(at: "\(s.cwd)/\(workFile)"))
  }

  /// The user can cancel the queued removal, and that must not bring this one back.
  @Test func aQueuedRemovalClearsTheRecordForGood() throws {
    let (sbd, repo, s) = try waiting()
    let result = try sbd.queueRemoval([s.id])
    try #require(queued(result) == [s.id], Comment(rawValue: result.text))
    #expect(try sbd.doneWorktree(s.id) == nil)
    let undone = try sbd.cancelRemoval([s.id])
    try #require(cancelled(undone) == [s.id], Comment(rawValue: undone.text))

    try sbd.passTheDoneQueue(repo, advancing: pastDelay)

    #expect(try sbd.doneWorktree(s.id) == nil)
    #expect(itemExists(at: "\(s.cwd)/\(workFile)"))
  }

  // MARK: What holds it

  /// A subagent whose SubagentStop never arrived would otherwise hold the removal forever.
  @Test func aSubagentThatWentQuietHoldsNothing() throws {
    let (sbd, repo, s) = try waiting()
    let tip = try sbd.tip(s)
    try sbd.postHook(s.id, "SubagentStart", ["agent_id": "agent-1"])
    try sbd.waitFor(s.id, "the subagent") { $0.subagents == 1 }

    try sbd.advanceClock(pastDelay + Attention.subagentQuietMs)

    try sbd.expectDoneRemoved(repo, s, at: tip)
  }

  /// A call that the subagent started has not ended, however long the subagent is quiet.
  @Test func aSubagentsOpenCallHoldsTheRemoval() throws {
    let (sbd, _, s) = try waiting()
    try sbd.postHook(s.id, "SubagentStart", ["agent_id": "agent-1"])
    try sbd.postHook(
      s.id, "PreToolUse",
      ["agent_id": "agent-1", "tool_name": "Bash", "tool_use_id": "t1", "tool_input": ["command": "sleep 9"]])
    try sbd.waitFor(s.id, "the subagent") { $0.subagents == 1 }

    try sbd.advanceClock(pastDelay + Attention.subagentQuietMs)

    let record = try sbd.waitForDoneWorktreeReason(s.id, "subagent")
    #expect(record["state"]?.string == "waiting")
    #expect(itemExists(at: "\(s.cwd)/\(workFile)"))
  }

  /// The session's own claude runs the command, so the turn still runs when the delay ends.
  @Test func aSessionThatMarksItselfDoneFinishesItsTurnFirst() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    let holdTurn = "hold-turn"
    sbd.hold(holdTurn)
    try sbd.writeSbScript("self-done", ["done", s.id])
    let path = sbd.gate("self-done.sh")
    let script = try String(contentsOfFile: path, encoding: .utf8)
    try "\(script)while [ -e \"$SB_HOME/\(holdTurn)\" ]; do sleep 0.05; done\n"
      .write(toFile: path, atomically: true, encoding: .utf8)
    try sbd.sb("send", s.id, "run self-done")
    let r = try sbd.scriptResult("self-done")
    try #require(r.status == 0, Comment(rawValue: r.stderr))

    try sbd.waitForDoneWorktreeReason(s.id, "turn")
    #expect(try sbd.doneWorktreeState(s.id) == "waiting")
    #expect(itemExists(at: "\(s.cwd)/\(workFile)"))
    try sbd.release(holdTurn)

    try sbd.expectDoneRemoved(repo, s, at: tip)
    try sbd.expectResumeWorks(s, at: tip)
  }

  @Test func aRunningSubagentHoldsTheRemoval() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    try sbd.postHook(s.id, "SubagentStart", ["agent_id": "agent-1"])
    try sbd.waitFor(s.id, "the subagent") { $0.subagents == 1 }

    try sbd.sb("done", s.id)

    try sbd.waitForDoneWorktreeReason(s.id, "subagent")
    #expect(try sbd.doneWorktreeState(s.id) == "waiting")
    #expect(itemExists(at: "\(s.cwd)/\(workFile)"))
    try sbd.postHook(s.id, "SubagentStop", ["agent_id": "agent-1"])
    try sbd.expectDoneRemoved(repo, s, at: tip)
  }

  /// A dev server never ends, so a job that held the removal would hold it forever.
  @Test func claudesBackgroundJobStopsWithTheRemoval() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    try sbd.sb("send", s.id, "background 600")
    try sbd.waitFor(s.id, "the job") { $0.lastReply == "Started a job of 600 s." && $0.backgroundJobs == 1 }
    let job = try #require(sbd.stubPid("job.pid"))

    try sbd.sb("done", s.id)

    try sbd.expectDoneRemoved(repo, s, at: tip)
    #expect(!runsSleep(job))
  }

  /// The stub starts a `sleep 0.05` after another while its job runs, so each slow look meets one that started after
  /// sbd recorded the panes.
  @Test func aProcessThatClaudeStartsDuringTheCheckDoesNotKeepTheWorktree() throws {
    let sbd = try Instance.removingDoneWorktrees(config: Instance.shortStopWait)
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    try sbd.sb("send", s.id, "background 600")
    try sbd.waitFor(s.id, "the job") { $0.lastReply == "Started a job of 600 s." && $0.backgroundJobs == 1 }
    let job = try #require(sbd.stubPid("job.pid"))
    sbd.hold(DoneGate.slowLook)

    try sbd.sb("done", s.id)

    try sbd.waitUntilDoneWorktreeSettles(s.id)
    let record = try #require(try sbd.doneWorktree(s.id))
    try #require(record["state"]?.string == "removed", Comment(rawValue: record.text))
    try sbd.expectDoneRemoved(repo, s, at: tip)
    #expect(!runsSleep(job))
  }

  @Test func aGitCommandThatDoesNotAnswerHoldsTheRemoval() throws {
    let sbd = try Instance.removingDoneWorktrees(config: ["gitTimeoutSeconds": 1])
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    let claude = try sbd.waitForClaudePid(s.id)
    let holdGit = "hold-git"
    sbd.stopSbd()
    try sbd.putBeforeGit("while [ -e '\(sbd.gate(holdGit))' ]; do sleep 0.05; done")
    try sbd.startSbd()
    sbd.hold(holdGit)

    try sbd.sb("done", s.id)

    let record = try sbd.waitForDoneWorktreeReason(s.id, "answer")
    #expect(record["state"]?.string == "waiting")
    #expect(try #require(record["notBefore"]?.int) - (try #require(record["marked"]?.int)) >= 60_000)
    #expect(itemExists(at: "\(s.cwd)/\(workFile)"))
    #expect(Processes.exists(claude))
    try sbd.release(holdGit)
    try sbd.passGitPauses(s.id)
    try sbd.expectDoneRemoved(repo, s, at: tip)
  }

  // MARK: Sessions that nothing happens to

  @Test func aSessionThatIsDoneOnlyThroughItsMergedPRKeepsItsWorktree() throws {
    let m = try MergedPRRepo(config: doneWorktreesOn)
    let s = try m.merged(.breaker)
    try m.pollUntilDone(s)
    let before = try m.sbd.worktreeState(m.repo, s).files

    try m.sbd.passTheDoneQueue(m.repo)

    #expect(try m.sbd.doneWorktree(s.id) == nil)
    #expect(try m.sbd.worktreeState(m.repo, s).files == before)
  }

  /// The second `sb done` changes nothing, because the session is Done and has no record.
  @Test func aSessionThatWasDoneBeforeTheSettingWasOnKeepsItsWorktree() throws {
    let sbd = try Instance(config: ["removalDelaySeconds": 0])
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let before = try sbd.worktreeState(repo, s).files
    try sbd.markSessionDone(s.id)
    try sbd.waitFor("no record", timeout: 60) { try sbd.doneWorktree(s.id) == nil }

    try sbd.restart(setting: "doneWorktrees", to: ["remove": true])
    try sbd.sb("done", s.id)

    try sbd.passTheDoneQueue(repo)
    #expect(try sbd.doneWorktree(s.id) == nil)
    #expect(try sbd.worktreeState(repo, s).files == before)
  }

  /// sbd made no worktree for this session, so it has no `repo`.
  @Test func aSessionInAFolderThatSbdDidNotMakeGetsNoRecord() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let mine = try sbd.addWorktree(repo, "haacked/mine")
    let s = try new(sbd, mine, "mine")
    try #require(try sbd.storedSession(s.id)["repo"]?.string == nil)

    try sbd.sb("done", s.id)

    #expect(try sbd.doneWorktree(s.id) == nil)
    try sbd.passTheDoneQueue(repo)
    #expect(try sbd.doneWorktree(s.id) == nil)
    #expect(itemExists(at: "\(mine)/.git"))
  }

  // MARK: The request

  /// Every git command that sbd starts waits, so an answer shows that no git command ran before it.
  @Test func doneAnswersBeforeAnyGitCommandRuns() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    let holdGit = "hold-git"
    sbd.stopSbd()
    try sbd.putBeforeGit("while [ -e '\(sbd.gate(holdGit))' ]; do sleep 0.05; done")
    try sbd.startSbd()
    sbd.hold(holdGit)

    let done = try BackgroundSb(sbd, ["done", s.id])
    let answered = done.exits(within: 10)
    let list = try BackgroundSb(sbd, ["ls"])
    let listed = list.exits(within: 10)

    #expect(answered, "sb done waited for git")
    #expect(listed, "the check blocks sbd's other requests")
    #expect(itemExists(at: "\(s.cwd)/\(workFile)"))
    try sbd.release(holdGit)
    // sbd tries again after 60 seconds when git took too long to answer.
    if answered, listed, try sbd.doneWorktreeState(s.id) == "waiting" { try sbd.advanceClock(61_000) }
    try sbd.expectDoneRemoved(repo, s, at: tip)
  }

  // MARK: Races before and after the rename

  @Test func aFileWrittenBeforeTheRenameKeepsTheWorktree() throws {
    let held = try HeldDoneWorktree(at: DoneGate.rename)
    let (sbd, s) = (held.sbd, held.s)
    try write("mine", to: "\(s.cwd)/late.txt")

    try sbd.release(DoneGate.rename)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("uncommitted"), Comment(rawValue: reason))
    #expect(try String(contentsOfFile: "\(s.cwd)/late.txt", encoding: .utf8) == "mine")
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    #expect(!itemExists(at: sbd.asideFolder(s.id)))
  }

  /// The process started after sbd stopped the session, so only the look at the renamed folder finds it.
  @Test func aProcessThatStartsBeforeTheRenameBringsTheFolderBack() throws {
    let held = try HeldDoneWorktree(at: DoneGate.rename)
    let (sbd, s) = (held.sbd, held.s)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    try strays.spawn("/bin/sleep", ["600"], cwd: s.cwd)
    let pid = try #require(strays.spawned.first?.processIdentifier)
    try sbd.waitFor("the process to run sleep") { runsSleep(pid) }

    try sbd.release(DoneGate.rename)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("\(pid)"), Comment(rawValue: reason))
    #expect(Processes.exists(Int(pid)), "sbd ended \(pid)")
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    #expect(!itemExists(at: sbd.asideFolder(s.id)))
  }

  /// The process can still make a file in the folder after the rename.
  @Test func aFolderHeldOpenAfterTheRenameBringsTheFolderBack() throws {
    let held = try HeldDoneWorktree(at: DoneGate.aside)
    let (sbd, s) = (held.sbd, held.s)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let pid = try holdFolder(strays, sbd.asideFolder(s.id))

    try sbd.release(DoneGate.aside)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("\(pid)"), Comment(rawValue: reason))
    #expect(reason.contains("stopped"), Comment(rawValue: reason))
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
  }

  /// The process opens the folder while sbd moves the files, so only the look after the moves finds it.
  @Test func aFolderHeldOpenDuringTheMovesBringsTheFolderAndTheFilesBack() throws {
    let held = try HeldDoneWorktree(afterSaving: 1)
    let (sbd, s) = (held.sbd, held.s)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let pid = try holdFolder(strays, sbd.asideFolder(s.id))

    try sbd.release(DoneGate.save(1))

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("\(pid)"), Comment(rawValue: reason))
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    sbd.expectFilesInPlace(try #require(held.files), s)
  }

  /// The new session would get a new folder at the path that the removed one had, or run in a folder that sbd is
  /// about to move back.
  @Test(arguments: [DoneGate.aside, DoneGate.dropped])
  func aNewSessionInAFolderThatIsSetAsideIsRefused(_ gate: String) throws {
    let held = try HeldDoneWorktree(at: gate)
    let (sbd, s) = (held.sbd, held.s)

    let r = try sbd.run("new", held.repo, "--branch", "haacked/feature", "--json")

    #expect(r.status != 0)
    #expect(r.stderr.contains("removing the worktree"), Comment(rawValue: r.stderr))
    #expect(!itemExists(at: s.cwd))
    try sbd.release(gate)
    try sbd.expectDoneRemoved(held.repo, s, at: held.tip)
    try sbd.expectResumeWorks(s, at: held.tip)
  }

  /// Something can still need the folder after the last check has looked for it.
  @Test func aScheduleAddedDuringTheLastCheckBringsTheFolderBack() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let folder = try sbd.folderNumber(s.cwd)
    sbd.stopSbd()
    let (hold, reached) = ("hold-last-check", "last-check")
    try sbd.putBeforeGit(
      """
      case "$*" in *rev-list*) [ -e '\(sbd.gate(hold))' ] && : >'\(sbd.gate(reached))'
      while [ -e '\(sbd.gate(hold))' ]; do sleep 0.05; done ;; esac
      """)
    try sbd.startSbd()
    sbd.hold(DoneGate.aside)
    try sbd.sb("done", s.id)
    try sbd.waitUntilAside(s)
    sbd.hold(hold)
    try sbd.release(DoneGate.aside)
    try sbd.waitFor("the last check to run git") { itemExists(at: sbd.gate(reached)) }

    let made = try JSONCoding.decode(
      ScheduleRow.self, from: sbd.sb("schedule", s.id, "--every", "30m", "check the build", "--json")
    ).schedule
    try sbd.release(hold)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("has the schedule \(made.id)"), Comment(rawValue: reason))
    #expect(try sbd.folderNumber(s.cwd) == folder)
  }

  /// sbd did not make what is there, so it neither replaces nor deletes it.
  @Test func somethingAtTheAsidePathKeepsTheWorktree() throws {
    let held = try HeldDoneWorktree(at: DoneGate.rename)
    let (sbd, s) = (held.sbd, held.s)
    let theirs = "\(sbd.asideFolder(s.id))/theirs.txt"
    try write("theirs", to: theirs)

    try sbd.release(DoneGate.rename)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains(sbd.asideFolder(s.id)), Comment(rawValue: reason))
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    #expect(try String(contentsOfFile: theirs, encoding: .utf8) == "theirs")
  }

  /// Supacode would delete the worktree with its branch, so sbd must not hand the worktree to it.
  @Test func aLockAfterTheLastCheckBringsTheFolderBack() throws {
    let held = try HeldDoneWorktree(at: DoneGate.releasing)
    let (sbd, s) = (held.sbd, held.s)
    try sbd.git(held.repo, "worktree", "lock", "--reason", supacodeLock, s.cwd)

    try sbd.release(DoneGate.releasing)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("lock"), Comment(rawValue: reason))
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    #expect(try sbd.git(held.repo, "rev-parse", "refs/heads/haacked/feature") == held.tip)
    #expect(try sbd.git(s.cwd, "status", "--porcelain") == "")
  }

  @Test func aSecondSessionStartedBeforeTheRenameKeepsTheWorktree() throws {
    let held = try HeldDoneWorktree(at: DoneGate.rename)
    let (sbd, s) = (held.sbd, held.s)
    let second = try sbd.worktreeSession(held.repo)
    try #require(second.cwd == s.cwd)

    try sbd.release(DoneGate.rename)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains(second.id), Comment(rawValue: reason))
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    #expect(try sbd.get(second.id).live)
  }

  /// The other commit has the same files and is on the remote, so only the comparison with the stored commit finds
  /// the move.
  @Test func aBranchThatMovesAfterTheRenameBringsTheFolderBack() throws {
    let held = try HeldDoneWorktree(at: DoneGate.aside)
    let (sbd, repo, s) = (held.sbd, held.repo, held.s)
    let branch = try #require(s.branch)
    let moved = try Repos.git(
      repo, Repos.identity + ["commit-tree", "\(held.tip)^{tree}", "-p", held.tip, "-m", "from elsewhere"])
    try sbd.git(repo, "push", "-q", "origin", "\(moved):refs/heads/\(branch)")
    try sbd.git(repo, "update-ref", "refs/heads/\(branch)", moved)

    try sbd.release(DoneGate.aside)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect([branch, "commit"].contains(where: reason.contains), Comment(rawValue: reason))
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    #expect(try sbd.git(repo, "rev-parse", "refs/heads/\(branch)") == moved)
    try sbd.expectResumeWorks(s, at: moved)
  }

  /// The branch moves after the last check, so only the comparison right before git drops its record finds it.
  @Test func aBranchThatMovesAfterTheReleaseBringsTheFolderBack() throws {
    let held = try HeldDoneWorktree(at: DoneGate.releasing)
    let (sbd, repo, s) = (held.sbd, held.repo, held.s)
    let moved = try Repos.git(
      repo, Repos.identity + ["commit-tree", "\(held.tip)^{tree}", "-p", held.tip, "-m", "from elsewhere"])
    try sbd.git(repo, "update-ref", "refs/heads/haacked/feature", moved)

    try sbd.release(DoneGate.releasing)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("moved to the commit \(moved.prefix(7))"), Comment(rawValue: reason))
    #expect(reason.contains("stopped"), Comment(rawValue: reason))
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    #expect(try sbd.listsWorktree(repo, s))
  }

  /// git has no time limit here, because a kill can leave half of its record. So the record says what sbd waits for.
  @Test func theRecordSaysThatGitDropsTheWorktree() throws {
    let held = try HeldDoneWorktree(at: DoneGate.releasing)

    let reason = try held.sbd.doneWorktree(held.s.id)?["reason"]?.string ?? ""

    #expect(reason.contains("git"), Comment(rawValue: reason))
    try held.sbd.release(DoneGate.releasing)
    #expect(try held.sbd.waitForDoneWorktree(held.s.id, "removed")["reason"]?.string == nil)
  }

  /// Another program makes the path again, so the folder has no place to go back to and a removal would hide it.
  @Test func aFolderMadeAtThePathAfterTheRenameLosesNothing() throws {
    let held = try HeldDoneWorktree(at: DoneGate.aside)
    let (sbd, s) = (held.sbd, held.s)
    try write("theirs", to: "\(s.cwd)/theirs.txt")

    try sbd.release(DoneGate.aside)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains(sbd.asideFolder(s.id)), Comment(rawValue: reason))
    #expect(reason.contains("stopped"), Comment(rawValue: reason))
    #expect(try String(contentsOfFile: "\(s.cwd)/theirs.txt", encoding: .utf8) == "theirs")
    #expect(try sbd.folderNumber(sbd.asideFolder(s.id)) == held.folder)
  }

  @Test(arguments: [DoneGate.rename, DoneGate.aside])
  func undoneBeforeTheReleaseLeavesTheFolderInPlace(_ gate: String) throws {
    let held = try HeldDoneWorktree(at: gate)
    try held.sbd.sb("undone", held.s.id)

    try held.sbd.release(gate)

    try held.expectBackAndResumes()
  }

  /// What stopped the removal is no reason to keep a record once the session is not done.
  @Test func undoneClearsTheRecordWhenTheRemovalFails() throws {
    let held = try HeldDoneWorktree(at: DoneGate.aside)
    let (sbd, s) = (held.sbd, held.s)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    _ = try holdFolder(strays, sbd.asideFolder(s.id))
    try sbd.sb("undone", s.id)

    try sbd.release(DoneGate.aside)

    try sbd.waitFor("the folder to be back", timeout: 60) { itemExists(at: s.cwd) }
    try sbd.waitFor("the record to go", timeout: 60) { try sbd.doneWorktree(s.id) == nil }
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
  }

  @Test func undoneAfterTheReleaseFinishesTheRemoval() throws {
    let held = try HeldDoneWorktree(at: DoneGate.releasing)
    let (sbd, s) = (held.sbd, held.s)
    try sbd.sb("undone", s.id)

    try sbd.release(DoneGate.releasing)

    try sbd.waitForDoneWorktree(s.id, "removed")
    #expect(!itemExists(at: s.cwd))
    try sbd.expectResumeWorks(s, at: held.tip)
  }

  /// A resume at this point would make the folder again while sbd still holds it.
  @Test func aResumeDuringTheRemovalIsRefused() throws {
    let held = try HeldDoneWorktree(at: DoneGate.releasing)
    let (sbd, s) = (held.sbd, held.s)

    let r = try sbd.run("resume", s.id, "--message", "too early")

    #expect(r.status != 0)
    #expect(r.stderr.contains("worktree"), Comment(rawValue: r.stderr))
    #expect(!r.stderr.contains("deleted"), Comment(rawValue: r.stderr))
    #expect(!itemExists(at: s.cwd))
    try sbd.release(DoneGate.releasing)
    try sbd.waitForDoneWorktree(s.id, "removed")
    try sbd.expectResumeWorks(s, at: held.tip)
  }

  /// The second mark is a new one, so the removal that started from the first one ends and its delay starts over.
  @Test func undoneAndDoneBeforeTheRenameStartTheDelayAgain() throws {
    let held = try HeldDoneWorktree(at: DoneGate.rename)
    let (sbd, s) = (held.sbd, held.s)
    let first = try #require(try sbd.doneWorktree(s.id)?["marked"]?.int)
    try sbd.sb("undone", s.id)
    try sbd.sb("done", s.id)
    let second = try #require(try sbd.doneWorktree(s.id)?["marked"]?.int)
    #expect(second > first)
    sbd.hold(DoneGate.check)
    try sbd.release(DoneGate.rename)

    try tick(sbd)

    #expect(try sbd.doneWorktree(s.id)?["marked"]?.int == second)
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    try sbd.release(DoneGate.check)
    try sbd.expectDoneRemoved(held.repo, s, at: held.tip)
    try sbd.expectResumeWorks(s, at: held.tip)
  }

  /// Neither request may replace the record that names the folder.
  @Test func undoneAndDoneWhileTheFolderIsAsideFinishTheRemoval() throws {
    let held = try HeldDoneWorktree(at: DoneGate.aside)
    let (sbd, s) = (held.sbd, held.s)
    let before = try sbd.doneWorktree(s.id)
    try sbd.sb("undone", s.id)
    #expect(try sbd.doneWorktree(s.id) == before)
    try sbd.sb("done", s.id)
    #expect(try sbd.doneWorktree(s.id) == before)

    try sbd.release(DoneGate.aside)

    try sbd.expectDoneRemoved(held.repo, s, at: held.tip)
    try sbd.expectResumeWorks(s, at: held.tip)
  }

  /// The refusal names the worktree, so the user knows why sbd takes no message for a moment.
  @Test func aMessageDuringTheRemovalIsRefused() throws {
    let held = try HeldDoneWorktree(at: DoneGate.aside)
    let (sbd, s) = (held.sbd, held.s)

    let r = try sbd.run("send", s.id, "wait for me")

    #expect(r.status != 0)
    #expect(r.stderr.contains("removing the worktree"), Comment(rawValue: r.stderr))
    try sbd.release(DoneGate.aside)
    try sbd.expectDoneRemoved(held.repo, s, at: held.tip)
  }

  /// Each of these would delete the folder, or the session with the files that sbd saved for it.
  @Test(arguments: [DoneGate.save(3), DoneGate.releasing])
  func aDeleteDuringTheRemovalIsRefused(_ gate: String) throws {
    let held =
      try gate == DoneGate.releasing ? HeldDoneWorktree(withFilesAt: gate) : HeldDoneWorktree(afterSaving: 3)
    let (sbd, s) = (held.sbd, held.s)
    let files = try #require(held.files)

    for command in [["rm", s.id], ["rm", s.id, "--worktree"], ["cleanup", s.id]] {
      let r = try sbd.run(command)
      #expect(r.status != 0, Comment(rawValue: "\(command)"))
      #expect(r.stderr.contains("removing the worktree"), Comment(rawValue: "\(command): \(r.stderr)"))
    }
    let result = try sbd.queueRemoval([s.id])
    #expect(queued(result).isEmpty, Comment(rawValue: result.text))
    #expect(result.text.contains("removing the worktree"), Comment(rawValue: result.text))

    #expect(try sbd.folderNumber(sbd.asideFolder(s.id)) == held.folder)
    sbd.expectEachFileOnce(files, s)
    try sbd.release(gate)
    try sbd.expectDoneRemoved(held.repo, s, at: held.tip)
    try sbd.expectResumeWorks(s, at: held.tip)
    sbd.expectFilesInPlace(files, s)
  }

  /// Each request checks the folder, then waits for a starting MCP server. sbd waits for the server for 10 s, so the
  /// removal has to reach `gate` in that time. The removal doesn't see a session that isn't stored in the folder yet.
  @Test(arguments: ["new", "followup-start"], [DoneGate.releasing, nil])
  func aStartThatWaitedForAnMCPServerSavesNoSessionInARemovedFolder(_ op: String, _ gate: String?) throws {
    let server = try MCPGate(open: true)
    let held = try HeldDoneWorktree(
      at: DoneGate.rename, config: ["mcpServers": ["slow": Instance.stubServer("slow", gate: server)]])
    let (sbd, repo, s) = (held.sbd, held.repo, held.s)
    let followup = try add(sbd, ["prompt": "hello"])
    let sessions = try sbd.listedIds()
    if let gate { sbd.hold(gate) }
    try sbd.restartServer(try sbd.waitForRunning("slow"), behind: server)
    let new = Outcome.detached {
      do {
        _ = try Client(home: sbd.home).call(
          op, ["path": .string(repo), "branch": "haacked/feature", "session": .string(followup.id)])
        return "no error"
      } catch {
        return "\(error)"
      }
    }
    try server.waitForRequest(sbd, new)
    try sbd.release(DoneGate.rename)
    if gate == nil {
      try sbd.expectDoneRemoved(repo, s, at: held.tip)
    } else {
      try sbd.waitForDoneWorktree(s.id, "releasing")
    }

    let error = try server.open(sbd, after: new)

    #expect(error.contains(gate == nil ? "no folder" : "removing the worktree"), "\(error)")
    #expect(try sbd.listedIds() == sessions)
    #expect(try sbd.events(followup.id).map(\.kind) == ["followup"])
    if let gate { try sbd.release(gate) }
    try sbd.expectDoneRemoved(repo, s, at: held.tip)
    try sbd.expectResumeWorks(s, at: held.tip)
  }

  @Test func aPromptWhileTheFolderIsAsideBringsTheFolderBack() throws {
    let held = try HeldDoneWorktree(at: DoneGate.aside)
    let (sbd, s) = (held.sbd, held.s)
    try sbd.postHook(s.id, "UserPromptSubmit", ["prompt": "wait for me"])

    try sbd.release(DoneGate.aside)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("prompt"), Comment(rawValue: reason))
    #expect(reason.contains("stopped"), Comment(rawValue: reason))
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    #expect(!itemExists(at: sbd.asideFolder(s.id)))
  }

  @Test func aPromptBeforeTheRenameKeepsTheWorktreeAndSaysThatClaudeIsStopped() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let s = try sbd.pushedSession(try sbd.repoWithOrigin())
    let folder = try sbd.folderNumber(s.cwd)
    sbd.hold(DoneGate.rename)
    try sbd.sb("done", s.id)
    try sbd.waitFor("the removal to stop claude", timeout: 60) { try sbd.doneWorktree(s.id)?["claudeStopped"] == true }
    try sbd.postHook(s.id, "UserPromptSubmit", ["prompt": "wait for me"])

    try sbd.release(DoneGate.rename)

    let record = try sbd.waitForDoneWorktreeReason(s.id, "stopped")
    #expect(record["state"]?.string == "kept")
    #expect(record["reason"]?.string?.contains("prompt") == true, Comment(rawValue: record.text))
    #expect(try sbd.folderNumber(s.cwd) == folder)
  }

  /// The user stopped claude before the mark, so the reason must not say that sbd did.
  @Test func aReasonDoesNotSayThatSbdStoppedAClaudeThatHadAlreadyExited() throws {
    let held = try HeldDoneWorktree(at: DoneGate.rename)
    let (sbd, s) = (held.sbd, held.s)
    try sbd.postHook(s.id, "UserPromptSubmit", ["prompt": "wait for me"])

    try sbd.release(DoneGate.rename)

    let record = try sbd.waitForDoneWorktree(s.id, "kept")
    #expect(record["reason"]?.string?.contains("prompt") == true, Comment(rawValue: record.text))
    #expect(record["reason"]?.string?.contains("stopped") == false, Comment(rawValue: record.text))
    #expect((record["claudeStopped"] ?? .null) == .null, Comment(rawValue: record.text))
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
  }

  /// The app reads a session's terminals to show it, and that starts a missing shell in the folder.
  @Test func noTerminalOpensInTheFolderDuringTheRemoval() throws {
    let held = try HeldDoneWorktree(at: DoneGate.rename)
    let (sbd, s) = (held.sbd, held.s)

    #expect(throws: (any Error).self) { try sbd.client.terminals(s.id) }

    try sbd.release(DoneGate.rename)
    try sbd.expectDoneRemoved(held.repo, s, at: held.tip)
  }

  /// git then has no record to put the folder back under. The folder still holds every file.
  @Test func aPruneWhileTheFolderIsAsideLosesNoFile() throws {
    let held = try HeldDoneWorktree(at: DoneGate.aside)
    let (sbd, s) = (held.sbd, held.s)
    try sbd.git(held.repo, "worktree", "prune")
    try #require(try !sbd.listsWorktree(held.repo, s))

    try sbd.release(DoneGate.aside)

    try sbd.waitForDoneWorktree(s.id, "kept")
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    #expect(itemExists(at: "\(s.cwd)/\(workFile)"))
  }

  /// The record holds the only path to the files, so a delete of the session waits until the user moves them.
  @Test func rmRefusesASessionWhoseFilesAreStillSetAside() throws {
    let held = try HeldDoneWorktree(at: DoneGate.aside)
    let (sbd, s) = (held.sbd, held.s)
    try write("theirs", to: "\(s.cwd)/theirs.txt")
    try sbd.release(DoneGate.aside)
    let record = try sbd.waitForDoneWorktree(s.id, "kept")

    let r = try sbd.run("rm", s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains(sbd.asideFolder(s.id)), Comment(rawValue: r.stderr))
    let queue = try sbd.queueRemoval([s.id])
    #expect(queued(queue).isEmpty, Comment(rawValue: queue.text))
    #expect(queue.text.contains(sbd.asideFolder(s.id)), Comment(rawValue: queue.text))
    try sbd.sb("undone", s.id)
    try sbd.sb("done", s.id)
    try tick(sbd)
    #expect(try sbd.doneWorktree(s.id) == record)
    #expect(try sbd.folderNumber(sbd.asideFolder(s.id)) == held.folder)
  }

  // MARK: After the removal

  /// A second check would look at a missing folder and replace the record with a false reason.
  @Test func undoneAndDoneAfterTheRemovalKeepTheRecord() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    try sbd.ignore("node_modules", in: repo)
    try write("x", to: "\(s.cwd)/node_modules/dep/index.js")
    try sbd.sb("done", s.id)
    let record = try sbd.expectDoneRemoved(repo, s, at: tip)
    try #require(record.text.contains("node_modules"))

    try sbd.sb("undone", s.id)
    #expect(try sbd.doneWorktree(s.id) == record)
    try sbd.sb("done", s.id)

    try sbd.passTheDoneQueue(repo)
    #expect(try sbd.doneWorktree(s.id) == record)
    try sbd.expectResumeWorks(s, at: tip)
  }

  /// git takes a branch whose name ends in a space that is not ASCII, and a trim of git's output would cut it off.
  @Test func aBranchThatEndsInASpaceComesBack() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let branch = "haacked/other\u{a0}"
    try sbd.git(s.cwd, "switch", "-q", "-c", branch)
    try write("MODE=dev", to: "\(s.cwd)/.env")
    try sbd.ignore(".env", in: repo)
    try sbd.push(s)
    let tip = try sbd.tip(s)

    try sbd.sb("done", s.id)

    try sbd.waitForDoneWorktree(s.id, "removed")
    try sbd.sb("resume", s.id, "--message", "go on")
    // The helper that runs git trims its output too.
    #expect(try sbd.git(s.cwd, "rev-parse", "--symbolic-full-name", "HEAD") + "\u{a0}" == "refs/heads/\(branch)")
    #expect(try sbd.tip(s) == tip)
    #expect(try String(contentsOfFile: "\(s.cwd)/.env", encoding: .utf8) == "MODE=dev")
  }

  /// A resume leaves the session Done, so the next `sb done` must still start a removal.
  @Test func doneAfterAResumeRemovesTheWorktreeAgain() throws {
    let (sbd, repo, s, tip) = try removed()
    try sbd.expectResumeWorks(s, at: tip)
    #expect(try sbd.doneWorktreeState(s.id) == "returned")
    try sbd.waitFor(s.id, "the turn to end") { $0.state == .done }

    try sbd.sb("done", s.id)

    try sbd.expectDoneRemoved(repo, s, at: tip)
  }

  @Test func doneOnASessionWhoseFolderTheUserDeletedStartsNothing() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    try sbd.stop(s.id)
    try sbd.git(repo, "worktree", "remove", "--force", s.cwd)

    try sbd.sb("done", s.id)

    try sbd.passTheDoneQueue(repo)
    #expect(try sbd.doneWorktree(s.id) == nil)
  }

  @Test func aFolderThatTheUserDeletesDuringTheDelayLeavesNoRecord() throws {
    let (sbd, repo, s) = try waiting()
    try sbd.stop(s.id)
    try sbd.git(repo, "worktree", "remove", "--force", s.cwd)
    try #require(try sbd.doneWorktreeState(s.id) == "waiting")

    try sbd.passTheDoneQueue(repo, advancing: pastDelay)

    #expect(try sbd.doneWorktree(s.id) == nil)
  }

  /// A session whose worktree is gone, and the commit of its branch.
  private func removed() throws -> (Instance, String, SessionSummary, String) {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    try sbd.sb("done", s.id)
    try sbd.expectDoneRemoved(repo, s, at: tip)
    return (sbd, repo, s, tip)
  }

  @Test(arguments: [[], ["--worktree"]])
  func rmDeletesTheSessionAndKeepsTheBranch(_ flags: [String]) throws {
    let (sbd, repo, s, tip) = try removed()

    let r = try sbd.run(["rm", s.id] + flags)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    try sbd.waitUntilGone(s.id)
    #expect(try sbd.localBranch(repo, "haacked/feature"))
    #expect(try sbd.git(repo, "rev-parse", "haacked/feature") == tip)
  }

  @Test func rmDeletesTheBranchOfAMergedPR() throws {
    let m = try MergedPRRepo(config: doneWorktreesOn)
    let s = try m.merged(.breaker)
    try m.pollUntilDone(s)
    try m.sbd.sb("done", s.id)
    try m.sbd.waitForDoneWorktree(s.id, "removed")

    let r = try m.sbd.run("rm", s.id, "--worktree", "--delete-branch")

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    try m.sbd.waitUntilGone(s.id)
    #expect(try !m.sbd.localBranch(m.repo, RemovalPR.breaker.branch))
  }

  /// A `cleanup` event would stop a later resume from making the worktree again.
  @Test func cleanupLeavesTheSessionAbleToResume() throws {
    let m = try MergedPRRepo(config: doneWorktreesOn)
    let sbd = m.sbd
    let s = try m.merged(.breaker)
    try m.pollUntilDone(s)
    let tip = try sbd.tip(s)
    try sbd.sb("done", s.id)
    try sbd.expectDoneRemoved(m.repo, s, at: tip)

    let r = try sbd.run("cleanup", s.id, "--json")

    #expect(r.status != 0, Comment(rawValue: r.stdout))
    #expect(r.stderr.contains("\(s.cwd) is gone"), Comment(rawValue: r.stderr))
    #expect(try sbd.events(s.id, kind: "cleanup").isEmpty)
    #expect(try sbd.doneWorktreeState(s.id) == "removed")
    try sbd.expectResumeWorks(s, at: tip)
  }

  @Test func theDoneSweepRemovesTheSession() throws {
    let (sbd, repo, s, tip) = try removed()
    let sweeps = AutoRemoveDoneTests()
    try sweeps.setDays(sbd, 1)

    let run = try sweeps.sweep(sbd, after: 2 * AutoRemoveDoneTests.dayMs)

    #expect(run.queued == [s.id], Comment(rawValue: "\(run)"))
    try sbd.waitUntilGone(s.id)
    #expect(try sbd.git(repo, "rev-parse", "haacked/feature") == tip)
  }
}
