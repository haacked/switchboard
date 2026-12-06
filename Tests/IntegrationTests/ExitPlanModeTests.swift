import Foundation
import SwitchboardCore
import Testing

/// A session in plan mode asks to approve its plan with ExitPlanMode. Claude Code 2.1.336 ignores an allow without
/// `updatedInput` and keeps its own dialog open, so the stub leaves such a call waiting.
@Suite(.blocking(timeLimit: .seconds(120))) struct ExitPlanModeTests {
  /// A plan of several KB whose text holds quotes, backslashes, CRLF, tabs, text outside the BMP, a closing tag, and
  /// a shell substitution.
  static let plan: String = {
    let line = "Step: say \"hi\" \\ back\\slash\ttab\r\ncaf\u{E9} \u{1F680} </plan> $(echo pwned) null\n"
    return "# Start a Session on a Report\n\n" + String(repeating: line, count: 80)
  }()

  static let setModeAuto: JSON = [["type": "setMode", "mode": "auto", "destination": "session"]]

  /// A session that switched to plan mode, whose stub asks to approve the plan in start.md once its card is open.
  func asked(_ sbd: Instance) throws -> (SessionSummary, Card) {
    try Self.plan.write(toFile: "\(sbd.home.path)/start.md", atomically: true, encoding: .utf8)
    let s = try sbd.new(prompt: "mode plan")
    try sbd.waitFor(s.id, "plan mode") { $0.lastReply == "Mode: plan" && $0.permissionMode == "plan" }
    try sbd.sb("send", s.id, "exitplan start")
    let asked = try sbd.waitFor(s.id, "the card") { $0.cards.first?.tool == "ExitPlanMode" }
    return (asked, try #require(asked.cards.first))
  }

  /// The decision that the session's PermissionRequest hook printed.
  func decision(_ sbd: Instance, _ s: SessionSummary) throws -> JSON {
    try sbd.waitFor("the hook's decision") { !sbd.permissionAnswers(s.claudeSessionId).isEmpty }
    return try #require(sbd.permissionAnswers(s.claudeSessionId).last)
  }

  @discardableResult
  func approved(_ sbd: Instance, _ id: String) throws -> SessionSummary {
    try sbd.waitFor(id, "the approved plan's reply") { $0.lastReply == "Plan approved" && $0.cards.isEmpty }
  }

  @Test func theCardKeepsThePlanWhole() throws {
    let sbd = try Instance()

    let (_, card) = try asked(sbd)

    #expect(card.input["plan"]?.string == Self.plan)
    #expect(Self.plan.utf8.count > 4_096)
  }

  @Test func allowSendsTheCallsInputBack() throws {
    let sbd = try Instance()
    let (s, card) = try asked(sbd)

    try sbd.sb("allow", s.id)

    let decision = try decision(sbd, s)
    #expect(decision["behavior"] == "allow")
    #expect(decision["updatedInput"] == card.input)
    #expect(decision["updatedInput"]?["plan"]?.string == Self.plan)
  }

  @Test func allowInAnAutoSessionLeavesPlanModeForAutoMode() throws {
    let sbd = try Instance(config: ["autoMode": true])
    let (s, _) = try asked(sbd)

    try sbd.sb("allow", s.id)

    #expect(try decision(sbd, s)["updatedPermissions"] == Self.setModeAuto)
    #expect(try approved(sbd, s.id).permissionMode == "auto")
    #expect(try sbd.events(s.id, kind: "answered").last?.data["permission_mode"] == "auto")
  }

  /// Without auto mode, Claude Code leaves plan mode in manual mode.
  @Test func allowWithoutAutoModeLeavesPlanModeForManualMode() throws {
    let sbd = try Instance()
    let (s, _) = try asked(sbd)

    try sbd.sb("allow", s.id)

    #expect(try decision(sbd, s)["updatedPermissions"] == nil)
    #expect(try approved(sbd, s.id).permissionMode == "default")
    #expect(try sbd.events(s.id, kind: "answered").last?.data["permission_mode"] == "default")
  }

  @Test func thePlanApprovalOffersAutoMode() throws {
    let sbd = try Instance()

    let (s, card) = try asked(sbd)

    #expect(card.offers(.autoMode))
    #expect(try sbd.sb("cards", s.id).contains("--auto offered"))
  }

  @Test func allowWithAutoSwitchesASessionWithoutAutoModeToAutoMode() throws {
    let sbd = try Instance()
    let (s, card) = try asked(sbd)

    try sbd.sb("allow", "--auto", s.id)

    let decision = try decision(sbd, s)
    #expect(decision["updatedInput"] == card.input)
    #expect(decision["updatedPermissions"] == Self.setModeAuto)
    #expect(try approved(sbd, s.id).permissionMode == "auto")
  }

  @Test func aBashCardInPlanModeStillRefusesAutoMode() throws {
    let sbd = try Instance()
    let s = try sbd.new(prompt: "mode plan")
    try sbd.waitFor(s.id, "plan mode") { $0.lastReply == "Mode: plan" && $0.permissionMode == "plan" }
    try sbd.sb("send", s.id, "perm touch x")
    let asked = try sbd.waitFor(s.id, "the card") { $0.cards.first?.tool == "Bash" }

    #expect(asked.cards.first?.offers(.autoMode) == false)
    #expect(throws: TestError.self) { try sbd.sb("allow", "--auto", s.id) }
    #expect(try sbd.get(s.id).cards.count == 1)
  }

  /// A session started in plan mode resumes in plan mode while claude still reports plan. Once the approval takes,
  /// claude reports auto mode, so a resume after a stop passes auto mode and no /plan.
  @Test func aResumeAfterTheApprovalStaysOutOfPlanMode() throws {
    let sbd = try Instance(config: ["autoMode": true])
    try Self.plan.write(toFile: "\(sbd.home.path)/start.md", atomically: true, encoding: .utf8)
    let s = try JSONCoding.decode(
      SessionSummary.self,
      from: try sbd.sb("new", "--json", "--plan-mode", "--prompt", "exitplan start", sbd.work))
    try sbd.waitFor(s.id, "the card") { $0.cards.first?.tool == "ExitPlanMode" }
    try sbd.sb("allow", s.id)
    try approved(sbd, s.id)

    try sbd.sb("stop", s.id)
    try sbd.waitFor(s.id, "claude to exit") { !$0.live }
    try sbd.sb("send", s.id, "again")

    try sbd.waitFor(s.id, "the resumed turn") { $0.lastReply == "Done: again" }
    let line = try #require(sbd.stubArgs().last { $0.contains(s.claudeSessionId) })
    #expect(line.hasSuffix("--permission-mode auto -- again"), "\(line)")
    #expect(try sbd.get(s.id).permissionMode == "auto")
  }
}
