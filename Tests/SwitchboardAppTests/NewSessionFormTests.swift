import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardApp

@Suite struct NewSessionFormTests {
  static let alpha = KnownRepo(path: "/Users/me/dev/alpha", name: "alpha", used: 20)
  static let beta = KnownRepo(path: "/Users/me/dev/beta", name: "beta", used: 30)

  /// A group with the given account folder, or none.
  static func group(_ id: String, account: String? = nil) -> GroupSummary {
    var g = GroupSummary(SessionGroup(id: id, name: id, created: 0), sessions: [])
    g.account = account
    return g
  }

  /// A work session in group `g1` whose main checkout is `checkout`.
  static func member(_ checkout: String, group: String = "g1") -> SessionSummary {
    var s = needsItem(UUID().uuidString)
    s.group = group
    s.checkout = checkout
    return s
  }

  /// The sheet first offers the list kept from its last opening, whose order is stale once a session
  /// started in another repository.
  @Test func sbdsListReplacesTheRepoSelectedFromTheKeptList() {
    let form = NewSessionView.Form()

    form.offer([Self.alpha, Self.beta])
    form.offer([Self.beta, Self.alpha])

    #expect(form.repo == Self.beta)
  }

  @Test func sbdsListKeepsTheRepoThatTheUserPicked() {
    let form = NewSessionView.Form()

    form.offer([Self.alpha, Self.beta])
    form.pick(Self.alpha)
    form.offer([Self.beta, Self.alpha])

    #expect(form.repo == Self.alpha)
  }

  @Test func selectsNothingUntilAListArrives() {
    let form = NewSessionView.Form()

    form.offer(nil)
    #expect(form.repo == nil)
    form.offer([Self.alpha])
    #expect(form.repo == Self.alpha)
  }

  @Test func requestIsNilWithoutARepo() {
    #expect(NewSessionView.Form().request(worktree: false, groups: []) == nil)
  }

  @Test func requestTrimsFieldsAndDropsBlankOnes() throws {
    let form = NewSessionView.Form()
    form.pick(Self.alpha)
    form.name = "  fix  "
    form.prompt = " \n "
    form.account = "  "

    let r = try #require(form.request(worktree: false, groups: []))

    #expect(r.path == Self.alpha.path)
    #expect(r.name == "fix")
    #expect(r.prompt == nil)
    #expect(r.account == nil)
  }

  @Test func requestSendsTheBranchOnlyWithAWorktree() throws {
    let form = NewSessionView.Form()
    form.pick(Self.alpha)
    form.branch = "me/fix"

    #expect(try #require(form.request(worktree: true, groups: [])).branch == "me/fix")
    #expect(try #require(form.request(worktree: true, groups: [])).worktree == true)
    #expect(try #require(form.request(worktree: false, groups: [])).branch == nil)
  }

  @Test func requestCarriesThePresetGroup() throws {
    let grouped = NewSessionView.Form(group: "g1")
    grouped.pick(Self.alpha)
    let plain = NewSessionView.Form()
    plain.pick(Self.alpha)

    #expect(try #require(grouped.request(worktree: false, groups: [])).group == "g1")
    #expect(try #require(plain.request(worktree: false, groups: [])).group == nil)
  }

  // MARK: Start in plan mode

  @Test func requestSendsNoPlanModeWhenTheToggleIsOff() throws {
    let form = NewSessionView.Form()
    form.pick(Self.alpha)

    #expect(try #require(form.request(worktree: false, groups: [])).planMode == nil)
  }

  @Test func requestSendsPlanModeWhenTheToggleIsOn() throws {
    let form = NewSessionView.Form()
    form.pick(Self.alpha)
    form.planMode = true

    #expect(try #require(form.request(worktree: false, groups: [])).planMode == true)
  }

  // MARK: The default repository for a group

  @Test func offerSelectsTheRepoMostOfTheGroupsSessionsUse() {
    let form = NewSessionView.Form(group: "g1")

    form.offer([Self.alpha, Self.beta], sessions: [Self.member(Self.beta.path), Self.member(Self.beta.path)])

    #expect(form.repo == Self.beta)
  }

  @Test func offerFallsBackToTheMostRecentRepoForAnEmptyGroup() {
    let form = NewSessionView.Form(group: "g1")

    form.offer([Self.alpha, Self.beta], sessions: [Self.member(Self.beta.path, group: "g2")])

    #expect(form.repo == Self.alpha)
  }

  /// Until the user picks, each offer re-applies the default, so a later list can move it.
  @Test func aLaterOfferReDefaultsUntilTheUserPicks() {
    let form = NewSessionView.Form(group: "g1")
    form.offer([Self.alpha, Self.beta], sessions: [Self.member(Self.beta.path)])
    #expect(form.repo == Self.beta)

    form.offer([Self.beta, Self.alpha], sessions: [Self.member(Self.alpha.path), Self.member(Self.alpha.path)])

    #expect(form.repo == Self.alpha)
  }

  @Test func choosingAGroupReDefaultsAnUnpickedRepo() {
    let form = NewSessionView.Form()
    form.offer([Self.alpha, Self.beta], sessions: [Self.member(Self.beta.path)])
    #expect(form.repo == Self.alpha)

    form.choose(group: "g1")

    #expect(form.repo == Self.beta)
  }

  @Test func choosingAGroupKeepsAPickedRepo() {
    let form = NewSessionView.Form()
    form.offer([Self.alpha, Self.beta], sessions: [Self.member(Self.beta.path)])
    form.pick(Self.alpha)

    form.choose(group: "g1")

    #expect(form.repo == Self.alpha)
  }

  // MARK: The account that Start sends

  /// The group's account is fixed, so the sheet sends none and sbd applies the group's.
  @Test func requestSendsNoAccountForAGroupWithAnAccount() throws {
    let form = NewSessionView.Form(group: "g1")
    form.pick(Self.alpha)
    form.account = ""

    let r = try #require(form.request(worktree: false, groups: [Self.group("g1", account: "/accounts/B")]))

    #expect(r.account == nil)
  }

  /// A Group change after an Account pick leaves the old account in the form, which must not be sent.
  @Test func requestDropsAStaleAccountWhenTheGroupHasOne() throws {
    let form = NewSessionView.Form(group: "g1")
    form.pick(Self.alpha)
    form.account = "/accounts/A"

    let r = try #require(form.request(worktree: false, groups: [Self.group("g1", account: "/accounts/B")]))

    #expect(r.account == nil)
  }

  @Test func requestSendsTheChosenAccountForAGroupWithoutOne() throws {
    let form = NewSessionView.Form(group: "g1")
    form.pick(Self.alpha)
    form.account = "/accounts/A"

    let r = try #require(form.request(worktree: false, groups: [Self.group("g1")]))

    #expect(r.account == "/accounts/A")
  }

  @Test(arguments: [nil, "g1"] as [String?])
  func requestSendsNoAccountWhenNoneIsChosen(group: String?) throws {
    let form = NewSessionView.Form(group: group)
    form.pick(Self.alpha)
    form.account = ""

    let r = try #require(form.request(worktree: false, groups: [Self.group("g1")]))

    #expect(r.account == nil)
  }

  @Test func theRequestOfANewTaskNamesTheConversationAsParent() throws {
    let form = NewSessionView.Form(parent: "m")
    form.pick(Self.alpha)

    let request = try #require(form.request(worktree: false, groups: []))

    #expect(request.parent == "m")
  }

  @Test func theRequestWithoutAParentNamesNone() throws {
    let form = NewSessionView.Form()
    form.pick(Self.alpha)

    let request = try #require(form.request(worktree: false, groups: []))

    #expect(request.parent == nil)
  }

  // MARK: Plan mode on a Codex account

  static let claudeWork = "/Users/me/.claude-work"
  static let codexWork = "/Users/me/.codex-work"
  /// The active Claude account and a Codex account.
  static let accounts = [
    AccountInfo(name: "work", folder: claudeWork, active: true, sessions: 1),
    AccountInfo(name: "codex-work", folder: codexWork, active: false, sessions: 1, agent: .codex),
  ]

  /// One way that the sheet's choices decide the account that the session runs on. sbd takes the group's account
  /// first, then the chosen one, then the parent's, then the active one, which is always a Claude account.
  struct AccountShape: Sendable, CustomTestStringConvertible {
    var label: String
    /// The Account picker's folder, or empty for the default.
    var picked: String = ""
    /// The group's account when the sheet has a group. A group with nil runs on no account of its own.
    var group: String?? = .none
    /// The account and agent of the session that starts this one.
    var parent: Agent?
    var refused: Bool
    var testDescription: String { label }
  }

  static let accountShapes: [AccountShape] = [
    AccountShape(label: "Codex picked", picked: codexWork, refused: true),
    AccountShape(label: "Codex picked in a group with no account", picked: codexWork, group: .some(nil), refused: true),
    AccountShape(label: "a group on Codex with no pick", group: codexWork, refused: true),
    AccountShape(
      label: "a group on Codex with a stale Claude pick", picked: claudeWork, group: codexWork, refused: true),
    AccountShape(
      label: "a stale Codex pick in a group on Claude", picked: codexWork, group: claudeWork, refused: false),
    AccountShape(label: "a group on Codex with a Claude parent", group: codexWork, parent: .claude, refused: true),
    AccountShape(label: "a Codex parent with no pick", parent: .codex, refused: true),
    AccountShape(label: "a Codex parent with Claude picked", picked: claudeWork, parent: .codex, refused: false),
    AccountShape(label: "a Claude parent with Codex picked", picked: codexWork, parent: .claude, refused: true),
    AccountShape(label: "a Codex parent in a group on Claude", group: claudeWork, parent: .codex, refused: false),
    AccountShape(label: "the active account", refused: false),
    AccountShape(label: "Claude picked", picked: claudeWork, refused: false),
  ]

  /// A session on the account of `agent` that starts the new session.
  static func parent(_ agent: Agent) -> SessionSummary {
    var s = needsItem("p")
    s.account = agent == .codex ? codexWork : claudeWork
    s.agent = agent
    return s
  }

  /// A form with a repository, plan mode on, and the shape's choices, with the groups and the parent it needs.
  static func planModeForm(_ shape: AccountShape) -> (NewSessionView.Form, [GroupSummary], SessionSummary?) {
    let form = NewSessionView.Form(group: shape.group == nil ? nil : "g1", parent: shape.parent == nil ? nil : "p")
    form.pick(alpha)
    form.account = shape.picked
    form.planMode = true
    let groups = shape.group.map { [group("g1", account: $0)] } ?? []
    return (form, groups, shape.parent.map(parent))
  }

  /// No flag starts Codex in plan mode, so sbd refuses it (H11), and the sheet turns Start off first.
  @Test(arguments: accountShapes)
  func newSessionPlanModeStartsOnlyOnAClaudeAccount(_ shape: AccountShape) {
    let (form, groups, parent) = Self.planModeForm(shape)

    let refusal = form.planModeRefusal(accounts: Self.accounts, groups: groups, parent: parent)

    #expect((refusal != nil) == shape.refused)
  }

  @Test func newSessionPlanModeRefusalSaysCodexHasNoPlanMode() throws {
    let (form, groups, parent) = Self.planModeForm(
      AccountShape(label: "Codex picked", picked: Self.codexWork, refused: true))

    let refusal = try #require(form.planModeRefusal(accounts: Self.accounts, groups: groups, parent: parent))

    #expect(refusal.contains("Codex"))
    #expect(refusal.localizedCaseInsensitiveContains("plan mode"))
  }

  @Test(arguments: accountShapes)
  func newSessionWithoutPlanModeStartsOnEveryAccount(_ shape: AccountShape) {
    let (form, groups, parent) = Self.planModeForm(shape)
    form.planMode = false

    #expect(form.planModeRefusal(accounts: Self.accounts, groups: groups, parent: parent) == nil)
  }

  /// A Codex account is a choice like any other, so Start sends it.
  @Test func newSessionRequestSendsAPickedCodexAccount() throws {
    let form = NewSessionView.Form()
    form.pick(Self.alpha)
    form.account = Self.codexWork

    #expect(try #require(form.request(worktree: false, groups: [])).account == Self.codexWork)
  }
}
