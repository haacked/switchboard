import Foundation
import SwitchboardCore
import Testing

@Suite(.blocking(timeLimit: .seconds(120))) struct AuditCommandTests: ManagerSkillSuite {
  /// A question goes ahead of a wait. The turn that reports a background job puts it behind the wait again when Escape
  /// interrupts that turn, though the user never answered.
  @Test func auditListsAQuestionThatAWaitHidesAfterAnInterruptedJobReport() throws {
    let sbd = try instance()
    let s = try sbd.new(prompt: "ask which one")
    try sbd.waitFor(s.id, "the question") { $0.state == .needsYou }
    try sbd.sb("wait", s.id, "the deploy")
    #expect(try sbd.get(s.id).state == .needsYou)
    #expect(try sbd.sb("audit") == "No findings in 1 session.\n")
    #expect(JSON.parse(try sbd.sb("audit", "--json"))?.array?.isEmpty == true)

    try sbd.writeAgents(
      "A", [["sessionId": .string(s.claudeSessionId), "cwd": .string(s.cwd), "status": "idle", "pid": .number(1)]])
    try hookPrompt(sbd, s, "<task-notification>the job ended</task-notification>")
    // Claude Code sends no hook after Escape. sbd asks `claude agents` once the turn has been quiet for 10 s.
    try sbd.advanceClock(11_000)
    try sbd.waitFor(s.id, "the wait") { $0.state == .waiting }
    let line = try sbd.sb("audit")
    #expect(line.hasPrefix("\(s.name) (\(s.id)): unanswered-question: asks "))
    let rows = try #require(JSON.parse(try sbd.sb("audit", "--json"))?.array)
    #expect(rows.count == 1)
    #expect(rows.first?["id"]?.string == s.id)
    #expect(rows.first?["findings"]?.array?.first?["check"]?.string == "unanswered-question")
  }
}
