import Testing

@testable import SwitchboardCore

/// `SessionSummary.reasonLine`, which `sb ls`, `sb get`, and the brief text line print.
@Suite struct ReasonLineTests {
  private func session(reason: String = "Needs a review") -> SessionSummary {
    SessionSummary(
      id: "s1", name: "fix-cache", cwd: "/tmp", repo: nil, branch: nil, claudeSessionId: "c1", state: .needsYou,
      reason: reason, since: 0, lastActivity: 0, live: true, claudePid: nil, attached: false, lastReply: nil,
      waits: [], notes: [])
  }

  @Test func aPlainSessionsReasonLineIsItsReason() {
    let s = session()

    #expect(s.reasonLine == "Needs a review")
  }

  @Test func anAcknowledgedSessionsReasonLineSaysSo() {
    var s = session()
    s.acknowledged = true

    #expect(s.reasonLine == "Needs a review (acknowledged)")
  }

  @Test func aSessionThatIsNotAcknowledgedHasNoMark() {
    var s = session()
    s.acknowledged = false

    #expect(s.reasonLine == "Needs a review")
  }
}
