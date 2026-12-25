import Foundation
import SwitchboardCore
import Testing

/// A stop of sbd in the middle of a removal. The next sbd puts the folder back, or finishes when git has already
/// dropped its record. Each test kills sbd, so sbd gets no chance to finish its step.
@Suite(.blocking(timeLimit: .seconds(180))) struct DoneWorktreeRestartTests {
  @Test func theDelayGoesOnAfterARestart() throws {
    let sbd = try Instance.removingDoneWorktrees(delay: 600)
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    try sbd.sb("done", s.id)
    let record = try sbd.waitForDoneWorktree(s.id, "waiting")

    sbd.killSbd()
    try sbd.startSbd()

    #expect(try sbd.doneWorktree(s.id) == record)
    try tick(sbd)
    #expect(itemExists(at: "\(s.cwd)/\(workFile)"))
    try sbd.advanceClock(700_000)
    try sbd.expectDoneRemoved(repo, s, at: tip)
    try sbd.expectResumeWorks(s, at: tip)
  }

  /// The panes are closed, and the folder is at `cwd`.
  @Test func aStopBeforeTheRenameStartsTheRemovalAgain() throws {
    let held = try HeldDoneWorktree(at: DoneGate.rename)
    try #require(try held.sbd.doneWorktreeState(held.s.id) == "waiting")
    try #require(try held.sbd.folderNumber(held.s.cwd) == held.folder)

    try held.restart(from: DoneGate.rename)

    try held.sbd.expectDoneRemoved(held.repo, held.s, at: held.tip)
    try held.sbd.expectResumeWorks(held.s, at: held.tip)
  }

  /// git still has its record in both states, so the folder goes back before sbd checks anything again.
  @Test(arguments: [DoneGate.aside, DoneGate.releasing])
  func aStopBeforeGitDropsTheWorktreePutsTheFolderBackAndTriesAgain(_ gate: String) throws {
    let held = try HeldDoneWorktree(at: gate)
    let (sbd, s) = (held.sbd, held.s)

    try held.restart(from: gate, holding: DoneGate.check)

    try sbd.waitFor("the folder to be back", timeout: 60) {
      try itemExists(at: s.cwd) && sbd.doneWorktreeState(s.id) == "waiting"
    }
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    #expect(try sbd.tip(s) == held.tip)
    #expect(try sbd.git(s.cwd, "status", "--porcelain") == "")
    #expect(!itemExists(at: sbd.asideFolder(s.id)))
    try sbd.release(DoneGate.check)
    try sbd.expectDoneRemoved(held.repo, s, at: held.tip)
    try sbd.expectResumeWorks(s, at: held.tip)
  }

  @Test func aStopAfterUndonePutsTheFolderBackForGood() throws {
    let held = try HeldDoneWorktree(at: DoneGate.aside)
    let (sbd, s) = (held.sbd, held.s)
    try sbd.sb("undone", s.id)

    try held.restart(from: DoneGate.aside)

    try sbd.waitFor("the folder to be back", timeout: 60) { itemExists(at: s.cwd) }
    try sbd.waitFor("sbd to clear the record", timeout: 60) { try sbd.doneWorktree(s.id) == nil }
    try held.expectBackAndResumes()
  }

  /// sbd stores `movingAside` before it renames the folder, so it can die in between.
  @Test func aStopBetweenTheStoredStateAndTheRenameKeepsTheFolder() throws {
    let held = try HeldDoneWorktree(at: DoneGate.aside)
    let (sbd, s) = (held.sbd, held.s)

    try held.restart(from: DoneGate.aside, holding: DoneGate.check) {
      try FileManager.default.moveItem(atPath: sbd.asideFolder(s.id), toPath: s.cwd)
    }

    try sbd.waitForDoneWorktree(s.id, "waiting")
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    try sbd.release(DoneGate.check)
    try sbd.expectDoneRemoved(held.repo, s, at: held.tip)
    try sbd.expectResumeWorks(s, at: held.tip)
  }

  private static func set(_ state: DoneWorktree.State, in session: inout Session) {
    var record = session.doneWorktree!.value
    record.state = state
    session.doneWorktree = Box(record)
  }

  static let lostStates: [Named<@Sendable (inout Session) -> Void>] = [
    Named("waiting") {
      let old = $0.doneWorktree!.value
      $0.doneWorktree = Box(DoneWorktree(marked: old.marked, notBefore: old.notBefore))
    },
    Named("no mark") {
      $0.doneWorktree = nil
      $0.done = false
    },
    Named("no record") { $0.doneWorktree = nil },
    Named("removed before") { set(.removed, in: &$0) },
    Named("returned before") { set(.returned, in: &$0) },
    Named("kept before") { set(.kept, in: &$0) },
  ]

  /// A power loss can keep the rename and lose the `movingAside` that sbd stored before it. The store then holds
  /// whatever the session had before, and the folder that is set aside is the only one.
  @Test(arguments: lostStates)
  func aFolderThatIsSetAsideComesBackWhateverTheStoreSays(
    _ lost: Named<@Sendable (inout Session) -> Void>
  ) throws {
    let held = try HeldDoneWorktree(at: DoneGate.aside)
    let (sbd, s) = (held.sbd, held.s)
    sbd.hold(DoneGate.check)

    var stored: DoneWorktree.State?
    try held.restart(from: DoneGate.aside) {
      try sbd.changeStoredSession(s.id) {
        lost.value(&$0)
        stored = $0.doneWorktree?.value.state
      }
    }

    try sbd.waitFor("the folder to be back", timeout: 60) { itemExists(at: s.cwd) }
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    #expect(!itemExists(at: sbd.asideFolder(s.id)))
    #expect(try sbd.git(s.cwd, "status", "--porcelain") == "")
    try sbd.waitFor("the record to settle", timeout: 60) {
      try ![DoneWorktree.State.removed, .returned, .movingAside].contains {
        try sbd.doneWorktreeState(s.id) == $0.rawValue
      }
    }
    if let stored, stored != .waiting {
      let record = try sbd.waitForDoneWorktreeReason(s.id, "set aside and put it back")
      #expect(record["state"] == "kept", Comment(rawValue: record.text))
    }
    try sbd.release(DoneGate.check)
  }

  /// The removal stopped claude before sbd went down, and the reason must still say so.
  @Test func aPromptBeforeARestartKeepsTheWorktreeAndSaysThatClaudeIsStopped() throws {
    let held = try HeldDoneWorktree(at: DoneGate.aside)
    let (sbd, s) = (held.sbd, held.s)
    try sbd.postHook(s.id, "UserPromptSubmit", ["prompt": "wait for me"])
    try sbd.waitFor("the cancel") { try sbd.doneWorktree(s.id)?["promptedWhileAside"] == true }

    try held.restart(from: DoneGate.aside)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("prompt"), Comment(rawValue: reason))
    #expect(reason.contains("stopped"), Comment(rawValue: reason))
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
  }

  /// The first try stopped claude. A second one after the restart refuses at its first check.
  @Test func aRefusalOfALaterTrySaysThatClaudeIsStopped() throws {
    let held = try HeldDoneWorktree(at: DoneGate.aside)
    let (sbd, s) = (held.sbd, held.s)
    sbd.hold(DoneGate.check)
    try held.restart(from: DoneGate.aside)
    try sbd.waitFor("the folder to be back", timeout: 60) { itemExists(at: s.cwd) }
    try write("mine", to: "\(s.cwd)/mine.txt")

    try sbd.release(DoneGate.check)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("uncommitted"), Comment(rawValue: reason))
    #expect(reason.contains("stopped"), Comment(rawValue: reason))
  }

  /// The process could still write to the folder after sbd's last look at it.
  @Test func aFolderInUseWaitsForItsDeletion() throws {
    let held = try HeldDoneWorktree(at: DoneGate.dropped)
    let (sbd, s) = (held.sbd, held.s)
    let strays = Strays(sbd)
    defer { strays.killAll() }

    var pid: pid_t = 0
    try held.restart(from: DoneGate.dropped) { pid = try holdFolder(strays, sbd.asideFolder(s.id)) }

    let record = try sbd.waitForDoneWorktreeReason(s.id, "\(pid)")
    #expect(record["state"]?.string == "releasing")
    #expect(try sbd.folderNumber(sbd.asideFolder(s.id)) == held.folder)
    strays.killAll()
    try sbd.advanceClock(70_000)
    try sbd.expectDoneRemoved(held.repo, s, at: held.tip)
    try sbd.expectResumeWorks(s, at: held.tip)
  }

  @Test func aStopAfterGitDroppedTheWorktreeFinishesTheRemoval() throws {
    let held = try HeldDoneWorktree(at: DoneGate.dropped)
    let (sbd, s) = (held.sbd, held.s)
    try #require(try sbd.doneWorktreeState(s.id) == "releasing")
    try #require(try sbd.folderNumber(sbd.asideFolder(s.id)) == held.folder)

    try held.restart(from: DoneGate.dropped)

    try sbd.expectDoneRemoved(held.repo, s, at: held.tip)
    try sbd.expectResumeWorks(s, at: held.tip)
  }

  /// Only the folder that sbd set aside still shows what the session's files were.
  @Test func aBranchThatLostTheCommitWhileSbdWasStoppedKeepsTheFilesSetAside() throws {
    let held = try HeldDoneWorktree(at: DoneGate.dropped)
    let (sbd, s) = (held.sbd, held.s)

    try held.restart(from: DoneGate.dropped) {
      try sbd.git(held.repo, "update-ref", "refs/heads/haacked/feature", "main")
      try sbd.changeStoredSession(s.id) {
        var record = try #require($0.doneWorktree?.value)
        record.deleted = ["node_modules/"]
        $0.doneWorktree = Box(record)
      }
    }

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains(sbd.asideFolder(s.id)), Comment(rawValue: reason))
    #expect(try sbd.folderNumber(sbd.asideFolder(s.id)) == held.folder)
    #expect(itemExists(at: "\(sbd.asideFolder(s.id))/\(workFile)"))

    let summary = try decode(SessionSummary.self, sbd.sb("get", s.id, "--json"))
    #expect(summary.worktreeSetAside == sbd.asideFolder(s.id))
    #expect(!summary.hasTerminals && !summary.needsWorktreeResume)
    for command in ["open", "resume"] {
      let refused = try sbd.run(command, s.id)
      #expect(refused.status != 0)
      #expect(refused.stderr.contains(sbd.asideFolder(s.id)), Comment(rawValue: "\(command): \(refused.stderr)"))
      #expect(!refused.stderr.contains("sb resume"), Comment(rawValue: "\(command): \(refused.stderr)"))
    }
    for flags in [[s.id], [s.id, "--worktree"], ["--done", "--worktree", "--yes"]] {
      let r = try sbd.run(["rm"] + flags, timeout: 120)
      // `rm --done` lists the session as skipped, which is no failure.
      #expect((r.status == 0) == flags.contains("--done"), "\(flags): \(r)")
      #expect((r.stdout + r.stderr).contains(sbd.asideFolder(s.id)), "\(flags): \(r)")
      #expect(itemExists(at: "\(sbd.asideFolder(s.id))/\(workFile)"), "\(flags)")
    }
    #expect(!itemExists(at: s.cwd))
    try FileManager.default.moveItem(atPath: sbd.asideFolder(s.id), toPath: "\(sbd.home.path)/mine")
    try sbd.git(held.repo, "update-ref", "refs/heads/haacked/feature", held.tip)
    #expect(try sbd.get(s.id).needsWorktreeResume)
    try sbd.sb("resume", s.id)
    #expect(itemExists(at: s.cwd))
    let record = try #require(try sbd.doneWorktree(s.id))
    #expect(record["state"] == "returned", Comment(rawValue: record.text))
    #expect((record["reason"] ?? .null) == .null, Comment(rawValue: record.text))
    // sbd deleted nothing, because the user has the folder with everything in it.
    #expect((record["deleted"] ?? .null) == .null, Comment(rawValue: record.text))
  }

  @Test(arguments: [DoneGate.aside, DoneGate.releasing, DoneGate.dropped])
  func somethingAtBothPlacesChangesNothing(_ gate: String) throws {
    let held = try HeldDoneWorktree(at: gate)
    let (sbd, s) = (held.sbd, held.s)

    try held.restart(from: gate) { try write("theirs", to: "\(s.cwd)/theirs.txt") }

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains(s.cwd), Comment(rawValue: reason))
    #expect(reason.contains(sbd.asideFolder(s.id)), Comment(rawValue: reason))
    #expect(try String(contentsOfFile: "\(s.cwd)/theirs.txt", encoding: .utf8) == "theirs")
    #expect(try sbd.folderNumber(sbd.asideFolder(s.id)) == held.folder)
    #expect(itemExists(at: "\(sbd.asideFolder(s.id))/\(workFile)"))
    // The user clears the place and puts the worktree back.
    try FileManager.default.removeItem(atPath: s.cwd)
    #expect(try !sbd.sb("get", s.id).contains("is at both paths"))
    try FileManager.default.moveItem(atPath: sbd.asideFolder(s.id), toPath: s.cwd)
    let text = try sbd.sb("get", s.id)
    #expect(!text.contains("both paths") && !text.contains(sbd.asideFolder(s.id)), Comment(rawValue: text))
  }

  /// The copy in the folder can be newer than the saved one.
  @Test func aSavedFileThatIsAlsoInTheFolderKeepsTheFolderSetAside() throws {
    let held = try HeldDoneWorktree(withFilesAt: DoneGate.dropped)
    let (sbd, s) = (held.sbd, held.s)
    let copy = "\(sbd.asideFolder(s.id))/.env"

    try held.restart(from: DoneGate.dropped) { try write("newer", to: copy) }

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains(".env is in the folder"), Comment(rawValue: reason))
    #expect(reason.contains(sbd.asideFolder(s.id)), Comment(rawValue: reason))
    #expect(try String(contentsOfFile: copy, encoding: .utf8) == "newer")
    #expect(try sbd.folderNumber(sbd.asideFolder(s.id)) == held.folder)
    #expect(FileCopy(at: "\(sbd.savedFiles(s.id))/.env") == held.files?.copies[".env"])
  }

  /// The folder went before sbd stored that the removal ended.
  @Test func aRemovalThatFinishedOnTheDiskIsRecorded() throws {
    let held = try HeldDoneWorktree(withFilesAt: DoneGate.dropped)
    let (sbd, s) = (held.sbd, held.s)
    let files = try #require(held.files)

    try held.restart(from: DoneGate.dropped, holding: DoneGate.recovery) {
      try FileManager.default.removeItem(atPath: sbd.asideFolder(s.id))
    }
    #expect(try sbd.doneWorktreeState(s.id) == "releasing")
    try sbd.release(DoneGate.recovery)

    try sbd.expectDoneRemoved(held.repo, s, at: held.tip)
    sbd.expectFilesSaved(files, s)
    try sbd.expectResumeWorks(s, at: held.tip)
    sbd.expectFilesInPlace(files, s)
  }

  @Test func aFolderLeftAfterTheRemovalIsDeletedAtTheNextStart() throws {
    let sbd = try Instance.removingDoneWorktrees()
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    let tip = try sbd.tip(s)
    try sbd.sb("done", s.id)
    let record = try sbd.expectDoneRemoved(repo, s, at: tip)

    sbd.killSbd()
    try write("left over", to: "\(sbd.asideFolder(s.id))/left.txt")
    try sbd.startSbd()

    try sbd.waitFor("sbd to delete the leftover folder", timeout: 60) { !itemExists(at: sbd.asideFolder(s.id)) }
    #expect(try sbd.doneWorktree(s.id) == record)
    try sbd.expectResumeWorks(s, at: tip)
  }

  /// Nothing shows whether git dropped the worktree, so sbd moves nothing until git answers.
  @Test func aRecoveryWithoutAnAnswerFromGitMovesNothing() throws {
    let held = try HeldDoneWorktree(at: DoneGate.releasing, config: ["gitTimeoutSeconds": 1])
    let (sbd, s) = (held.sbd, held.s)
    let holdGit = "hold-git"
    try held.restart(from: DoneGate.releasing, holding: holdGit) {
      try sbd.putBeforeGit("while [ -e '\(sbd.gate(holdGit))' ]; do sleep 0.05; done")
    }

    let record = try sbd.waitForDoneWorktreeReason(s.id, "answer")

    #expect(record["state"]?.string == "releasing")
    #expect(try sbd.folderNumber(sbd.asideFolder(s.id)) == held.folder)
    #expect(!itemExists(at: s.cwd))
    try sbd.release(holdGit)
    try sbd.passGitPauses(s.id)
    try sbd.expectDoneRemoved(held.repo, s, at: held.tip)
    try sbd.expectResumeWorks(s, at: held.tip)
  }

  @Test func aFolderThatIsGoneFromBothPathsIsReported() throws {
    let held = try HeldDoneWorktree(at: DoneGate.aside)
    let (sbd, s) = (held.sbd, held.s)

    try held.restart(from: DoneGate.aside) { try FileManager.default.removeItem(atPath: sbd.asideFolder(s.id)) }

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("neither"), Comment(rawValue: reason))
    #expect(try sbd.git(held.repo, "rev-parse", "refs/heads/haacked/feature") == held.tip)
  }

  /// A power loss can lose the state that says that the folder is set aside. A new session at the path would then stop
  /// the recovery from moving the folder back.
  @Test(arguments: lostStates.filter { ["waiting", "no record", "kept before"].contains($0.testDescription) })
  func aNewSessionBeforeTheRecoveryIsRefusedWhateverTheStoreSays(
    _ lost: Named<@Sendable (inout Session) -> Void>
  ) throws {
    let held = try HeldDoneWorktree(at: DoneGate.aside)
    let (sbd, s) = (held.sbd, held.s)
    sbd.hold(DoneGate.recovery)
    sbd.hold(DoneGate.check)
    try held.restart(from: DoneGate.aside, storing: lost.value)

    let r = try sbd.run("new", held.repo, "--branch", "haacked/feature", "--json")

    #expect(r.status != 0)
    #expect(r.stderr.contains(sbd.asideFolder(s.id)), Comment(rawValue: r.stderr))
    #expect(!itemExists(at: s.cwd))
    #expect(try sbd.folderNumber(sbd.asideFolder(s.id)) == held.folder)
    try sbd.release(DoneGate.recovery)
    try sbd.waitFor("the folder to be back", timeout: 60) { itemExists(at: s.cwd) }
    #expect(try sbd.folderNumber(s.cwd) == held.folder)
    try sbd.release(DoneGate.check)
  }

  /// A resume before the recovery would make the worktree again while its own folder is still set aside.
  @Test func aResumeBeforeTheRecoveryIsRefused() throws {
    let held = try HeldDoneWorktree(at: DoneGate.aside)
    let (sbd, s) = (held.sbd, held.s)
    try sbd.sb("undone", s.id)
    try held.restart(from: DoneGate.aside, holding: DoneGate.recovery)

    let r = try sbd.run("resume", s.id, "--message", "too early")

    #expect(r.status != 0)
    #expect(!itemExists(at: s.cwd))
    #expect(try sbd.folderNumber(sbd.asideFolder(s.id)) == held.folder)
    try sbd.release(DoneGate.recovery)
    try held.expectBackAndResumes()
  }
}
