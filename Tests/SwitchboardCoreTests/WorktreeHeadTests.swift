import Testing

@testable import SwitchboardCore

@Suite struct WorktreeHeadTests {
  @Test func parsesABranchAndADetachedHead() {
    #expect(WorktreeHead(revParse: "\nabc\nrefs/heads/me/x\n") == WorktreeHead(commit: "abc", branch: "me/x"))
    #expect(WorktreeHead(revParse: "\nabc\nHEAD\n") == WorktreeHead(commit: "abc", branch: nil))
  }

  /// The first is a folder inside a checkout. The second is what git prints when a tag has the name HEAD.
  @Test(arguments: ["sub/\nabc\nrefs/heads/x\n", "\nabc\n\n", "\nabc\n", ""])
  func refusesOutputThatDoesNotNameTheWorktreesHead(_ output: String) {
    #expect(WorktreeHead(revParse: output) == nil)
  }

  /// Codex sends Interrupt and no Stop when Escape ends a turn. A subagent's Stop leaves the main turn running.
  @Test(arguments: [("Stop", false), ("Interrupt", true)])
  func anEventEndsTheMainTurn(_ kind: String, fromASubagentToo: Bool) {
    #expect(Event(session: "s", t: 1, kind: kind, data: [:]).endsTurn)
    #expect(Event(session: "s", t: 1, kind: kind, data: ["agent_id": "a"]).endsTurn == fromASubagentToo)
  }

  @Test func theEventSetsTheFactAndMovesNoActivity() throws {
    var facts = SessionFacts()
    let head = WorktreeHead(commit: "abc", branch: "x")
    facts.apply(Event(id: 1, session: "s", t: 5, kind: WorktreeHead.event, data: try JSON(encoding: head)))
    #expect(facts.worktreeHead?.value == head)
    #expect(facts.lastActivity == 0)
    #expect(try JSONCoding.convert(facts, to: SessionFacts.self) == facts)
  }
}
