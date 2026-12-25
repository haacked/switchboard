import Foundation
import SwitchboardCore
import Testing

@Suite(.blocking(timeLimit: .seconds(120))) struct AuditCommandTests: ManagerSkillSuite {
  /// A question goes ahead of a wait. It stays there when Escape interrupts the turn that reports a background job,
  /// because the user never answered.
  @Test func aQuestionStaysAheadOfAWaitAfterAnInterruptedJobReport() throws {
    let sbd = try instance()
    let s = try sbd.new(prompt: "ask which one")
    try sbd.waitFor(s.id, "the question") { $0.state == .needsYou }
    try sbd.sb("wait", s.id, "the deploy")
    #expect(try sbd.get(s.id).state == .needsYou)
    #expect(try sbd.sb("audit") == "No findings in 1 session.\n")

    try sbd.writeAgents(
      "A", [["sessionId": .string(s.claudeSessionId), "cwd": .string(s.cwd), "status": "idle", "pid": .number(1)]])
    try hookPrompt(sbd, s, "<task-notification>the job ended</task-notification>")
    #expect(try sbd.get(s.id).state == .working)
    // Claude Code sends no hook after Escape. sbd asks `claude agents` once the turn has been quiet for 10 s.
    try sbd.advanceClock(11_000)
    let after = try sbd.waitFor(s.id, "the question again") { $0.state == .needsYou }
    #expect(after.triage != nil)
    #expect(try sbd.sb("audit") == "No findings in 1 session.\n")
    #expect(JSON.parse(try sbd.sb("audit", "--json"))?.array?.isEmpty == true)
  }

  /// The Board line of a session that asks a question names its running job.
  @Test func auditPrintsAFindingAsTextAndAsJSON() throws {
    let sbd = try instance()
    let s = try sbd.new(prompt: "background 100 held ask")
    try sbd.waitFor(s.id, "the question") { $0.state == .needsYou && $0.backgroundJobs == 1 }

    let line = try sbd.sb("audit")
    #expect(line.hasPrefix("\(s.name) (\(s.id)): board-line: the Board says "), "\(line)")
    let rows = try #require(JSON.parse(try sbd.sb("audit", "--json"))?.array)
    #expect(rows.count == 1)
    #expect(rows.first?["id"]?.string == s.id)
    #expect(rows.first?["findings"]?.array?.first?["check"]?.string == "board-line")
  }
}
