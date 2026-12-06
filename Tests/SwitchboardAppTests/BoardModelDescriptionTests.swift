import AppKit
import SwitchboardCore
import Testing

@testable import SwitchboardApp

@MainActor
@Suite struct BoardModelDescription {
  func model(description: String? = nil, by: Author? = nil, approved: Bool? = nil) -> BoardModel {
    let model = offlineModel()
    let group = SessionGroup(
      id: "g1", name: "Flags", description: description, descriptionBy: by, descriptionApproved: approved, created: 0)
    model.groups = [GroupSummary(group, sessions: [])]
    return model
  }

  /// The request that `describeGroup` sent, and the description the Board
  /// showed right after the call. A refresh after sbd answers can replace
  /// the groups, so the test reads the description before it awaits.
  func sent(_ model: BoardModel, _ text: String) async -> (String, [String: JSON], String?) {
    var shown: String?
    let (op, args) = await withCheckedContinuation { (sent: CheckedContinuation<(String, [String: JSON]), Never>) in
      model.send = { op, args in
        sent.resume(returning: (op, args))
        return .null
      }
      model.describeGroup("g1", text, opened: model.groups.first?.description)
      shown = model.groups.first { $0.id == "g1" }?.description
    }
    return (op, args, shown)
  }

  @Test func savesTheTrimmedTextAndShowsItBeforeSbdAnswers() async {
    let model = model()

    let (op, args, shown) = await sent(model, "  Flag  evaluation \n")

    #expect(op == "group-describe")
    #expect(args == ["group": "g1", "text": "Flag evaluation", "by": "you"])
    #expect(shown == "Flag evaluation")
  }

  @Test func blankTextClearsTheDescription() async {
    let model = model(description: "Flag evaluation")

    let (op, args, shown) = await sent(model, "   ")

    #expect(op == "group-describe")
    #expect(args == ["group": "g1", "clear": true])
    #expect(shown == nil)
  }

  @Test func unchangedOrTooLongTextSendsNothing() {
    let model = model(description: "Flag evaluation")
    let sent = countingSends(model)

    model.describeGroup("g1", "Flag evaluation", opened: "Flag evaluation")
    model.describeGroup(
      "g1", String(repeating: "a", count: SessionGroup.descriptionLimit + 1), opened: "Flag evaluation")

    #expect(sent.value == 0)
    #expect(model.groups[0].description == "Flag evaluation")
    #expect(model.actionError?.contains("280") == true)
  }

  /// The description field stays open only when the model refuses the text.
  @Test func onlyRefusedTextReportsFailure() {
    let model = model(description: "Flag evaluation")
    model.send = { _, _ in .null }

    #expect(model.describeGroup("g1", "Flag evaluation", opened: "Flag evaluation"))
    #expect(
      !model.describeGroup(
        "g1", String(repeating: "a", count: SessionGroup.descriptionLimit + 1), opened: "Flag evaluation"))
    #expect(model.describeGroup("g1", "New text", opened: "Flag evaluation"))
  }

  // MARK: Approve

  static let shown = "Ship the flag cache."

  /// The request that Approve sent, or `stop` when it sent nothing, and the author and approval that the Board
  /// showed right after the click.
  func clickApprove(_ model: BoardModel) async -> (op: String, args: [String: JSON], by: Author?, approved: Bool?) {
    var group: GroupSummary?
    let (op, args) = await firstSent(model) {
      model.approveGroupDescription("g1", shown: Self.shown)
      group = model.groups.first { $0.id == "g1" }
    }
    return (op, args, group?.descriptionBy, group?.descriptionApproved)
  }

  /// A description from `sb` in a terminal names the user as its author, or no author, and waits for approval.
  @Test(arguments: [Author?.none, .you])
  func approveOnAPendingUserDescriptionSendsTheShownText(_ by: Author?) async {
    let model = model(description: Self.shown, by: by, approved: false)

    let sent = await clickApprove(model)

    #expect(sent.op == "group-describe-approve")
    #expect(sent.args == ["group": "g1", "text": .string(Self.shown)])
  }

  /// A Claude description stored before approvals existed has no approval state, and still needs one.
  @Test(arguments: [false, nil] as [Bool?])
  func approveOnAClaudeDescriptionSendsTheShownText(_ approval: Bool?) async {
    let model = model(description: Self.shown, by: .claude, approved: approval)

    let sent = await clickApprove(model)

    #expect(sent.op == "group-describe-approve")
    #expect(sent.args == ["group": "g1", "text": .string(Self.shown)])
  }

  @Test(arguments: [Author?.none, .you, .claude])
  func approveShowsTheDescriptionAsTheUsersAndApprovedBeforeSbdAnswers(_ by: Author?) async {
    let model = model(description: Self.shown, by: by, approved: false)

    let sent = await clickApprove(model)

    #expect(sent.by == .you)
    #expect(sent.approved == true)
  }

  /// A description that the user wrote or approved, or one that an older sbd stored as the user's, has nothing to
  /// approve.
  @Test(arguments: [(Author?.none, Bool?.none), (.you, nil), (.you, true), (nil, true)])
  func approveOnATrustedDescriptionSendsNothing(_ by: Author?, _ approval: Bool?) async {
    let model = model(description: Self.shown, by: by, approved: approval)

    let (op, _) = await firstSent(model) { model.approveGroupDescription("g1", shown: Self.shown) }

    #expect(op == "stop")
  }

  @Test func approveWithoutADescriptionSendsNothing() async {
    let model = model()

    let (op, _) = await firstSent(model) { model.approveGroupDescription("g1", shown: Self.shown) }

    #expect(op == "stop")
  }

  /// sbd changed the text after the Approve button drew. The user did not see the new text, so Approve sends nothing.
  @Test(arguments: [Author?.none, .you, .claude])
  func approveAfterTheTextChangedSendsNothing(_ by: Author?) async {
    let model = model(description: "Ship the flag cache today.", by: by, approved: false)

    let (op, _) = await firstSent(model) { model.approveGroupDescription("g1", shown: Self.shown) }

    #expect(op == "stop")
    #expect(model.groups[0].descriptionApproved == false)
  }

  // MARK: Leaving the field

  /// The field saves when it loses focus, and a save from the app is approved. Opening a pending description and
  /// leaving the field without an edit must not approve it.
  @Test(arguments: [Author?.none, .you, .claude])
  func leavingAPendingDescriptionUneditedSendsNothing(_ by: Author?) async {
    let model = model(description: Self.shown, by: by, approved: false)

    let (op, _) = await firstSent(model) { _ = model.describeGroup("g1", Self.shown, opened: Self.shown) }

    #expect(op == "stop")
  }

  /// Text that differs from the shown text only in the whitespace that the model trims is not an edit.
  @Test func leavingAPendingDescriptionWithOnlyWhitespaceAddedSendsNothing() async {
    let model = model(description: Self.shown, by: .you, approved: false)

    let (op, _) = await firstSent(model) {
      _ = model.describeGroup("g1", "  \(Self.shown) \n", opened: Self.shown)
    }

    #expect(op == "stop")
  }

  @Test func leavingAPendingDescriptionUneditedKeepsItPending() {
    let model = model(description: Self.shown, by: .you, approved: false)
    model.send = { _, _ in .null }

    _ = model.describeGroup("g1", Self.shown, opened: Self.shown)

    #expect(model.groups[0].descriptionApproved == false)
  }

  /// An edit is the user's own text, which sbd stores as approved. The Board shows it so before sbd answers.
  @Test func editingAPendingDescriptionShowsItAsNotPendingBeforeSbdAnswers() async {
    let model = model(description: Self.shown, by: .you, approved: false)
    var approval: Bool?

    let (op, _) = await firstSent(model) {
      _ = model.describeGroup("g1", "Ship the flag cache today.", opened: Self.shown)
      approval = model.groups[0].descriptionApproved
    }

    #expect(op == "group-describe")
    #expect(approval != false)
  }
}
