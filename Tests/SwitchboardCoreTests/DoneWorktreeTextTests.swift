import Testing

@testable import SwitchboardCore

/// The lines that `sb get` and `sb done` print about the worktree of a session that was marked Done.
@Suite struct DoneWorktreeTextTests {
  static let reason = "the worktree has uncommitted files (2)"

  func lines(_ state: DoneWorktree.State, _ change: (inout DoneWorktree) -> Void = { _ in }) -> [String] {
    session(state, change).doneWorktreeLines
  }

  func session(
    _ state: DoneWorktree.State?, _ change: (inout DoneWorktree) -> Void = { _ in }
  ) -> SessionSummary {
    var s = SessionSummary(
      id: "s1", name: "fix", cwd: "/worktrees/fix", repo: "/repos/r", branch: "fix", claudeSessionId: "c", state: .done,
      reason: "", since: 0, lastActivity: 0, live: false, claudePid: nil, attached: false, lastReply: nil, waits: [],
      notes: [], markedDone: true)
    s.doneWorktree = state.map {
      var record = DoneWorktree(marked: 1, notBefore: 1)
      record.state = $0
      change(&record)
      return Box(record)
    }
    return s
  }

  @Test func aSessionWithoutARecordHasNoLine() {
    let s = SessionSummary(
      id: "s1", name: "fix", cwd: "/tmp", repo: nil, branch: nil, claudeSessionId: "c", state: .done, reason: "",
      since: 0, lastActivity: 0, live: false, claudePid: nil, attached: false, lastReply: nil, waits: [], notes: [])

    #expect(s.doneWorktreeLines.isEmpty)
  }

  @Test func eachOutcomeHasItsOwnLine() {
    let texts = [DoneWorktree.State.waiting, .kept, .removed, .returned].map { lines($0) }

    #expect(!texts.contains { $0.isEmpty || $0.contains("") }, "\(texts)")
    #expect(Set(texts).count == texts.count, "\(texts)")
  }

  /// `done` on a worktree whose resume is unfinished sets a reason on a `removed` or `returned` record.
  @Test(arguments: [DoneWorktree.State.waiting, .kept, .removed, .returned])
  func theReasonShowsInEveryStateThatCanHaveOne(_ state: DoneWorktree.State) {
    let text = lines(state) { $0.reason = Self.reason }.joined(separator: "\n")

    #expect(text.contains(Self.reason), "\(text)")
  }

  @Test func aRemovedWorktreeNamesTheCommandThatBringsItBack() {
    let text = lines(.removed).joined(separator: "\n")

    #expect(text.contains("sb resume s1"), "\(text)")
  }

  /// `undone` drops the record of a worktree whose resume broke off.
  @Test(arguments: [DoneWorktree.State?.none, .removed, .kept, .returned])
  func anUnfinishedResumeNamesItsCommandAndNoOtherOutcome(_ state: DoneWorktree.State?) {
    var s = session(state)
    s.resumeUnfinished = true

    #expect(s.doneWorktreeLines == ["worktree: waiting for a resume to finish. Bring it back with: sb resume s1"])
  }

  /// `sb cleanup` leaves the record of a worktree that sbd kept.
  @Test func aWorktreeThatCleanupRemovedHasNoLine() {
    var s = session(.kept)
    s.cleanup = CleanupStatus(state: .removed)

    #expect(s.doneWorktreeLines.isEmpty)
  }

  @Test func theReasonOfAWaitingRemovalDoesNotRepeatThatItWaits() {
    let text = lines(.waiting) { $0.reason = "\(DoneWorktree.holdPrefix)a turn runs" }

    #expect(text == ["worktree: waiting to be removed: a turn runs"])
  }

  /// sbd deletes these paths for good, and only a tool makes them again.
  @Test(arguments: [DoneWorktree.State.removed, .returned])
  func theDeletedPathsShow(_ state: DoneWorktree.State) {
    let text = lines(state) { $0.deleted = ["node_modules/", ".build/"] }.joined(separator: "\n")

    #expect(text.contains("node_modules"), "\(text)")
    #expect(text.contains(".build"), "\(text)")
  }

  /// A path can hold a line break, which would look like another line of `sb get`.
  @Test func aLineBreakInAPathStaysInsideItsLine() {
    let all = lines(.removed) { $0.deleted = ["two\nlines"] }

    #expect(all.contains { $0.contains("two") && $0.contains("lines") }, "\(all)")
    #expect(!all.contains { $0.contains("\n") }, "\(all)")
  }

  @Test(
    arguments: [
      (nil, nil), ("the branch moved", nil), ("the branch moved. sbd set it aside at /aside/worktree.", .setAside),
    ] as [(String?, DoneWorktree.Cause?)])
  func aWorktreeThatIsSetAsideNamesItsFolderOnceAndNoResume(_ reason: String?, _ cause: DoneWorktree.Cause?) {
    var s = session(.kept) {
      $0.reason = reason
      $0.cause = cause
    }
    s.worktreeSetAside = "/aside/worktree"

    let text = s.doneWorktreeLines.joined(separator: "\n")

    #expect(text.components(separatedBy: "/aside/worktree").count == 2, "\(text)")
    #expect(!text.contains("sb resume"), "\(text)")
    #expect(text.contains("to another place") && text.contains("then resume"), "\(text)")
    #expect(!text.contains(".."), "\(text)")
  }

  @Test(arguments: [
    ("/w/fix has uncommitted files", true), ("sbd can't read /w/fix/a.txt", true),
    ("a volume is in /private/w/fix.", true),
    ("something is at /w/fix", true), ("s2 also runs in /w/fix-2.", false),
    ("sbd moved it to /w/fix.rejected-1", false),
    ("/w/fixed is locked, and /w/fix is not", true), ("a prompt came", false),
  ])
  func aTextNamesAPathAndNotOneBesideIt(_ text: String, _ names: Bool) {
    #expect(DoneWorktree.names("/w/fix", in: text) == names)
  }

  @Test(arguments: ["a file is in the way", "a file is in the way."])
  func theResumeCommandFollowsOnePeriod(_ reason: String) {
    var s = session(.kept) { $0.reason = reason }
    s.resumeUnfinished = true

    #expect(
      s.doneWorktreeLines == [
        "worktree: waiting for a resume to finish: a file is in the way. Bring it back with: sb resume s1"
      ])
  }
}
