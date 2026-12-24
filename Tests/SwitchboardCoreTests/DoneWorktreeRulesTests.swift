import Foundation
import Testing

@testable import SwitchboardCore

/// The rules that decide about a Done session's worktree without git or the file system.
@Suite struct DoneWorktreeRulesTests {
  // MARK: The names in the worktree's git folder

  static let knownNames = [
    "HEAD", "index", "gitdir", "commondir", "ORIG_HEAD", "FETCH_HEAD", "COMMIT_EDITMSG", "AUTO_MERGE", "REBASE_HEAD",
  ]

  @Test(arguments: knownNames)
  func aFileThatEveryWorktreeMayHaveIsAllowed(_ name: String) {
    #expect(DoneWorktree.unknownEntry(inGitFolder: [name: .file(size: 41)]) == nil)
  }

  @Test func aFinishedWorktreesGitFolderIsAllowed() {
    var entries = Dictionary(uniqueKeysWithValues: Self.knownNames.map { ($0, GitFolderEntry.file(size: 41)) })
    entries["logs"] = .folder(["HEAD": .file(size: 200)])
    entries["refs"] = .folder([:])
    entries["MERGE_RR"] = .file(size: 0)

    #expect(DoneWorktree.unknownEntry(inGitFolder: entries) == nil)
  }

  /// Each name is the only entry, so the rule must refuse it for itself.
  @Test(arguments: [
    // git leaves these while an operation runs.
    "MERGE_HEAD", "MERGE_MODE", "MERGE_MSG", "CHERRY_PICK_HEAD", "REVERT_HEAD", "SQUASH_MSG", "BISECT_LOG",
    "BISECT_START", "index.lock", "HEAD.lock",
    // git's own settings and state for one worktree.
    "config.worktree", "locked", "shallow",
    // A tool wrote these.
    "hogli-preflight-fetched", "hogli-verify-stamp.json", "codex-thread.json", "lint-staged_unstaged.patch",
    // A name that differs from a known one only in letter case or by a suffix.
    "head", "INDEX", "HEAD ", "index.bak",
  ])
  func anyOtherFileIsNamed(_ name: String) {
    #expect(DoneWorktree.unknownEntry(inGitFolder: [name: .file(size: 0)]) == name)
  }

  @Test(arguments: ["rebase-merge", "rebase-apply", "sequencer", "modules", "info", "tool-state"])
  func anyOtherFolderIsNamed(_ name: String) {
    #expect(DoneWorktree.unknownEntry(inGitFolder: [name: .folder([:])]) == name)
  }

  @Test(
    arguments: [
      ("logs", .folder(["HEAD": .file(size: 1), "refs": .folder([:])])),
      ("logs", .folder(["HEAD": .folder([:])])),
      ("logs", .file(size: 1)),
      ("refs", .folder(["worktree": .folder(["mine": .file(size: 41)])])),
      ("refs", .folder(["bisect": .folder([:])])),
      ("refs", .file(size: 1)),
      ("MERGE_RR", .file(size: 1)),
      ("MERGE_RR", .folder([:])),
      ("HEAD", .folder([:])),
      ("HEAD", .other),
      ("index", .other),
    ] as [(String, GitFolderEntry)])
  func aKnownNameWithOtherContentsIsNamed(_ name: String, _ entry: GitFolderEntry) throws {
    let refused = try #require(DoneWorktree.unknownEntry(inGitFolder: [name: entry]))

    #expect(refused.hasPrefix(name), "\(refused)")
  }

  // MARK: What holds and what cancels a removal

  /// A session that is Done, that nothing holds, and that the settings let go.
  private let ready = DoneWorktree.Facts()

  private func facts(_ change: (inout DoneWorktree.Facts) -> Void) -> DoneWorktree.Facts {
    var facts = ready
    change(&facts)
    return facts
  }

  @Test func aSessionThatNothingHoldsGoesOn() {
    #expect(DoneWorktree.next(ready) == .go)
  }

  @Test func aBackgroundJobHoldsNothing() {
    #expect(DoneWorktree.next(facts { $0.backgroundJobs = 2 }) == .go)
  }

  static let holds: [Named<@Sendable (inout DoneWorktree.Facts) -> Void>] = [
    Named("a turn") { $0.turnRunning = true },
    Named("a subagent") { $0.subagentRunning = true },
    Named("a message on its way") { $0.messageWaits = true },
    Named("a start, a merge, or a recreate") { $0.busy = "is merging its PR" },
    Named("a schedule's run") { $0.scheduleRunning = true },
    Named("a restore") { $0.restoring = true },
  ]

  @Test(arguments: holds)
  func workInProgressHoldsTheRemovalWithAReason(
    _ hold: Named<@Sendable (inout DoneWorktree.Facts) -> Void>
  ) {
    guard case .hold(let reason) = DoneWorktree.next(facts(hold.value)) else {
      Issue.record("\(hold) does not hold the removal")
      return
    }
    #expect(!reason.isEmpty)
  }

  static let clears: [Named<@Sendable (inout DoneWorktree.Facts) -> Void>] = [
    Named("undone") { $0.done = false },
    Named("a launch of claude") { $0.launchedSinceMark = true },
    Named("a removal") { $0.removalQueued = true },
    Named("a pause") { $0.paused = true },
  ]

  /// Each one cancels also while a turn runs, or a held removal would start after the user changed their mind.
  @Test(arguments: clears, [false, true])
  func aCancelClearsTheRecord(_ cancel: Named<@Sendable (inout DoneWorktree.Facts) -> Void>, held: Bool) {
    let next = DoneWorktree.next(
      facts {
        $0.turnRunning = held
        cancel.value(&$0)
      })

    #expect(next == .clear)
  }

  /// The prompt's own turn runs right after it, so the prompt outweighs the hold.
  @Test(arguments: [false, true])
  func aPromptSinceTheMarkKeepsTheWorktreeWithAReason(held: Bool) {
    let next = DoneWorktree.next(
      facts {
        $0.turnRunning = held
        $0.promptedSinceMark = true
      })

    guard case .keep(let reason) = next else {
      Issue.record("a prompt gives \(next)")
      return
    }
    #expect(reason.contains("prompt") || reason.contains("message"), "\(reason)")
  }

  // MARK: The HEAD log

  private let zero = String(repeating: "0", count: 40)
  private func commit(_ digit: Character) -> String { String(repeating: digit, count: 40) }

  private func log(_ entries: (old: String, new: String, message: String)...) -> String {
    entries.map { "\($0.old) \($0.new) Ann Lee <ann@example.com> 1798085232 -0800\t\($0.message)\n" }.joined()
  }

  @Test func aLogWhoseCommitsAreAllReachableNamesNone() {
    let text = log(
      (zero, commit("a"), ""), (commit("a"), commit("b"), "commit: work"), (commit("b"), commit("b"), "reset: moving"))

    #expect(HeadLog.lost(in: text) { [commit("a"), commit("b")].contains($0) } == [])
  }

  @Test(arguments: ["commit: work", "commit (amend): work", "checkout: moving from a to b", "reset: moving to b", ""])
  func aCommitThatNothingElseReachesIsLost(_ message: String) {
    let text = log((commit("a"), commit("b"), message), (commit("b"), commit("a"), "checkout: moving back"))

    #expect(HeadLog.lost(in: text) { $0 == commit("a") } == [commit("b")])
  }

  @Test(arguments: ["rebase (pick): Work", "rebase (fixup): Work", "rebase -i (squash): Work", "rebase: Work"])
  func aRebasesOwnCommitIsNotLost(_ message: String) {
    let text = log((commit("a"), commit("b"), message), (commit("b"), commit("a"), "rebase (finish): returning"))

    #expect(HeadLog.lost(in: text) { $0 == commit("a") } == [])
  }

  /// The first rebase made `b` and the user aborted it, so only the log names `b`. The second one finished.
  @Test(arguments: ["rebase (abort): returning to refs/heads/work", nil])
  func aCommitOfARebaseThatDidNotFinishIsLost(_ end: String?) {
    let first = log(
      (commit("a"), commit("c"), "rebase (start): checkout main"), (commit("c"), commit("b"), "rebase (pick): Work"))
    let abort = end.map { log((commit("b"), commit("a"), $0)) } ?? ""
    let second = log(
      (end == nil ? commit("b") : commit("a"), commit("c"), "rebase (start): checkout main"),
      (commit("c"), commit("d"), "rebase (pick): Work"), (commit("d"), commit("e"), "rebase (squash): Work"),
      (commit("e"), commit("e"), "rebase (finish): returning to refs/heads/work"))

    let lost = HeadLog.lost(in: first + abort + second) { [commit("a"), commit("c"), commit("e")].contains($0) }

    #expect(lost == [commit("b")])
  }

  /// The commit's own message has the word, but the entry is not a rebase's.
  @Test func aCommitWhoseMessageMentionsARebaseIsLost() {
    let text = log((commit("a"), commit("b"), "commit: rebase the queue"))

    #expect(HeadLog.lost(in: text) { $0 == commit("a") } == [commit("b")])
  }

  /// The user made the commit, and a rebase then moved off it.
  @Test func aCommitThatARebaseEntryAlsoNamesIsStillLost() {
    let text = log(
      (commit("a"), commit("b"), "commit: work"), (commit("b"), commit("a"), "rebase (start): checkout main"))

    #expect(HeadLog.lost(in: text) { $0 == commit("a") } == [commit("b")])
  }

  /// git cuts the start of an old log, so the first entry's old commit has no entry of its own.
  @Test func theOldCommitOfTheFirstEntryCounts() {
    let text = log((commit("b"), commit("a"), "checkout: moving from b to a"))

    #expect(HeadLog.lost(in: text) { $0 == commit("a") } == [commit("b")])
  }

  /// git drops old entries that no ref reaches, so an entry's old commit can have no entry of its own.
  @Test func theOldCommitAfterAGapCounts() {
    let text = log(
      (commit("a"), commit("a"), "reset: moving"), (commit("b"), commit("a"), "rebase (start): checkout main"))

    #expect(HeadLog.lost(in: text) { $0 == commit("a") } == [commit("b")])
  }

  /// git writes no tab when the entry has no message.
  @Test func anEntryWithoutAMessageCounts() {
    let text = "\(commit("a")) \(commit("b")) Ann Lee <ann@example.com> 1798085232 -0800\n"

    #expect(HeadLog.lost(in: text) { $0 == commit("a") } == [commit("b")])
  }

  /// nil says that sbd can't read the log, and the caller refuses.
  @Test(arguments: ["not a log line\n", "abc def Ann <a@b> 1 +0000\tcommit: x\n"])
  func aLineThatIsNotALogEntryGivesNoAnswer(_ line: String) {
    #expect(HeadLog.lost(in: line) { _ in true } == nil)
  }
}
