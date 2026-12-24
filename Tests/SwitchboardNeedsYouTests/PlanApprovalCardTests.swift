import Foundation
import Testing

@testable import SwitchboardCore

/// Claude Code 2.1.336 ignores an allow of ExitPlanMode without `updatedInput` and keeps its own dialog open. A plan
/// approval sends the call's input back unchanged, and switches the session to auto mode when the session's auto mode
/// is on or the user picked the auto mode extra.
@Suite struct PlanApprovalCardTests {
  static let planInput: [String: JSON] = [
    "plan": "# Cache the flags\n\nAdd a cache.\n", "planFilePath": "/w/plans/cache.md",
  ]
  static let setModeAuto: JSON = [["type": "setMode", "mode": "auto", "destination": "session"]]

  /// A plan of several KB whose text holds quotes, backslashes, CRLF, tabs, text outside the BMP, a closing tag, a
  /// shell substitution, and the word null.
  static let longPlan: String = {
    let line = "Step: say \"hi\" \\ back\\slash\ttab\r\ncaf\u{E9} \u{1F680} </plan> $(echo pwned) null\n"
    return "# A long plan\n\n" + String(repeating: line, count: 80)
  }()

  /// Inputs that ExitPlanMode can carry. The stored PermissionRequest is JSON text, so each one goes through it.
  static let inputs: [JSON] = [
    .object(planInput),
    ["plan": .string(longPlan), "planFilePath": "/w/plans/long.md"],
    ["plan": ""],
    ["plan": "null"],
    ["plan": .null],
    [
      "plan": "Run the tests.", "allowedPrompts": [["tool": "Bash", "prompt": "run tests"]], "count": 42,
      "id": "42", "nested": ["empty": "", "flag": false],
    ],
  ]

  /// The card that a PermissionRequest for `name` opens. `mode` is the mode that the hook reports, or none.
  func card(_ name: String, _ input: JSON, mode: String? = "plan") throws -> Card {
    var request: [String: JSON] = ["tool_name": .string(name), "tool_input": input]
    if let mode { request["permission_mode"] = .string(mode) }
    // The event that opens the card is stored as JSON text, so the request goes through it.
    let stored = try JSONCoding.decode(JSON.self, from: JSON.object(request).text)
    var call = request
    call["tool_use_id"] = "c1"
    return facts(promptTurn(call, try #require(stored.object))).cards[0]
  }

  func planApproval(_ input: JSON = .object(planInput), mode: String? = "plan") throws -> Card {
    try card("ExitPlanMode", input, mode: mode)
  }

  /// The hook output of an allow whose decision holds `fields`.
  func output(_ fields: [String: JSON]) -> JSON {
    ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": .object(fields)]]
  }

  // MARK: The allow

  @Test func aPlanApprovalInAnAutoSessionSendsItsInputAndSwitchesToAuto() throws {
    let card = try planApproval()

    let decision = card.allow(nil, autoMode: true).decision

    #expect(
      decision.hookOutput
        == output([
          "behavior": "allow", "updatedInput": .object(Self.planInput), "updatedPermissions": Self.setModeAuto,
        ]))
  }

  /// Claude Code then leaves plan mode in manual mode.
  @Test func aPlanApprovalWithoutAutoModeSendsOnlyItsInput() throws {
    let card = try planApproval()

    let decision = card.allow(nil, autoMode: false).decision

    #expect(decision.hookOutput == output(["behavior": "allow", "updatedInput": .object(Self.planInput)]))
  }

  @Test func theAutoExtraSwitchesAManualSessionToAutoWithThePlanApproval() throws {
    let card = try planApproval()

    let decision = card.allow(.autoMode, autoMode: false).decision

    #expect(
      decision.hookOutput
        == output([
          "behavior": "allow", "updatedInput": .object(Self.planInput), "updatedPermissions": Self.setModeAuto,
        ]))
  }

  @Test func theAutoExtraInAnAutoSessionSendsOneModeSwitch() throws {
    let card = try planApproval()

    let decision = card.allow(.autoMode, autoMode: true).decision

    #expect(decision.hookOutput["hookSpecificOutput"]?["decision"]?["updatedPermissions"] == Self.setModeAuto)
  }

  @Test(arguments: inputs, [true, false])
  func aPlanApprovalSendsTheCallsInputExactly(input: JSON, autoMode: Bool) throws {
    let card = try planApproval(input)

    let printed = card.allow(nil, autoMode: autoMode).decision.hookOutput.text

    let decision = try JSONCoding.decode(JSON.self, from: printed)["hookSpecificOutput"]?["decision"]
    #expect(decision?["updatedInput"] == input)
  }

  @Test func theLongPlanIsSeveralKilobytes() {
    #expect(Self.longPlan.utf8.count > 4_096)
  }

  /// Only a plan approval sends its input back. The other allows stay as they were.
  @Test(
    arguments: [
      ("Bash", JSON.object(["command": "touch x"]), "default"),
      ("Bash", ["command": "touch x"], "plan"),
      ("Write", ["file_path": "/w/plans/start.md", "content": "# Plan\n"], "plan"),
      ("Edit", ["file_path": "/w/a.txt", "old_string": "a", "new_string": "b"], "acceptEdits"),
      ("WebFetch", ["url": "https://example.com"], "auto"),
    ] as [(String, JSON, String)])
  func anAllowOfAnotherCardSendsNoInputAndNoModeSwitch(name: String, input: JSON, mode: String) throws {
    let card = try card(name, input, mode: mode)

    let decision = card.allow(nil, autoMode: true).decision

    #expect(decision.hookOutput == output(["behavior": "allow"]))
  }

  @Test func theAutoExtraOfAnotherCardSendsOnlyTheModeSwitch() throws {
    let card = try card("Bash", ["command": "touch x"], mode: "default")

    let decision = card.allow(.autoMode, autoMode: false).decision

    #expect(decision.hookOutput == output(["behavior": "allow", "updatedPermissions": Self.setModeAuto]))
  }

  // MARK: The auto mode extra

  @Test func aPlanApprovalInAnAutoSessionLeavesItInAutoMode() throws {
    #expect(try planApproval().allow(nil, autoMode: true).mode == "auto")
  }

  @Test func aPlanApprovalWithoutAutoModeLeavesTheSessionInManualMode() throws {
    #expect(try planApproval().allow(nil, autoMode: false).mode == "default")
  }

  @Test func theAutoExtraOfAPlanApprovalLeavesTheSessionInAutoMode() throws {
    #expect(try planApproval().allow(.autoMode, autoMode: false).mode == "auto")
  }

  @Test func anAllowOfAnotherCardLeavesTheModeAlone() throws {
    let bash = try card("Bash", ["command": "ls"], mode: "default")

    #expect(bash.allow(nil, autoMode: true).mode == nil)
    #expect(bash.allow(.always, autoMode: true).mode == nil)
    #expect(bash.allow(.autoMode, autoMode: false).mode == "auto")
  }

  @Test func aPlanApprovalRefusesAlwaysEvenWithSuggestions() throws {
    var card = try planApproval()
    card.permissionSuggestions = [
      [
        "type": "addRules", "rules": [["toolName": "ExitPlanMode"]], "behavior": "allow",
        "destination": "localSettings",
      ]
    ]

    #expect(card.refusal(.always) != nil)
    #expect(!card.offeredExtras.contains(.always))
  }

  @Test func aPlanApprovalFromPlanModeOffersAutoMode() throws {
    let card = try planApproval()

    #expect(card.refusal(.autoMode) == nil)
  }

  /// A plan-mode card that does not approve the plan still refuses auto mode. A Write of a `.md` file in plan mode
  /// shows as a plan, but it does not leave plan mode. A tool whose name only resembles ExitPlanMode is not one.
  @Test(
    arguments: [
      ("Bash", JSON.object(["command": "touch x"])),
      ("Write", ["file_path": "/w/plans/start.md", "content": "# Plan\n"]),
      ("Edit", ["file_path": "/w/a.txt", "old_string": "a", "new_string": "b"]),
      ("WebFetch", ["url": "https://example.com"]),
      ("mcp__plans__ExitPlanMode", .object(planInput)),
      ("exitplanmode", .object(planInput)),
      ("ExitPlanModeV2", .object(planInput)),
    ] as [(String, JSON)])
  func aPlanModeCardThatIsNotAPlanApprovalRefusesAutoMode(name: String, input: JSON) throws {
    let card = try card(name, input)

    #expect(card.refusal(.autoMode) == "card 3 came from plan mode")
  }

  @Test func aQuestionFromPlanModeRefusesAutoMode() {
    let card = facts(promptTurn(ask(), ask(id: nil).merging(["permission_mode": "plan"]) { $1 })).cards[0]

    #expect(card.refusal(.autoMode) == "card 3 isn't a permission prompt")
  }

  /// sbd can't find a plan dialog on the screen, so a closed hook removes the card, and no allow reaches it.
  @Test func aPlanApprovalWhoseHookClosedLeavesNoCard() throws {
    var call = tool("ExitPlanMode", Self.planInput, id: "c1")
    call["permission_mode"] = "plan"
    var request = tool("ExitPlanMode", Self.planInput)
    request["permission_mode"] = "plan"

    let closed = facts(promptTurn(call, request) + [event("card_closed", 3, ["card": 3])])

    #expect(closed.cards.isEmpty)
  }

  @Test func aPlanApprovalWithoutAReportedModeRefusesAutoMode() throws {
    let card = try planApproval(mode: nil)

    #expect(card.refusal(.autoMode) == "card 3's hook didn't report the permission mode")
  }

  /// The spec lets a plan approval offer auto mode only from plan mode. From auto mode, the switch does nothing.
  @Test func aPlanApprovalFromAutoModeRefusesAutoMode() throws {
    let card = try planApproval(mode: "auto")

    #expect(card.refusal(.autoMode) == "s1 is already in auto mode")
  }

  @Test(arguments: ["bypassPermissions", "dontAsk"])
  func aPlanApprovalFromAModeOtherThanPlanRefusesAutoMode(mode: String) throws {
    let card = try planApproval(mode: mode)

    #expect(card.refusal(.autoMode) == "card 3 came from \(mode) mode")
  }
}
