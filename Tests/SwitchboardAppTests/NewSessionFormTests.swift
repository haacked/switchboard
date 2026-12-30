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
    AccountShape(label: "a group on an unlisted Codex folder", group: "/Users/me/.codex-other", refused: true),
    AccountShape(label: "a group on an unlisted .Codex-work", group: "/Users/me/.Codex-work", refused: true),
    AccountShape(label: "an unlisted .Codex-work picked", picked: "/Users/me/.Codex-work", refused: true),
    AccountShape(label: "a group on an unlisted .CODEX", group: "/Users/me/.CODEX", refused: true),
    AccountShape(label: "a group on an unlisted .Codexwork", group: "/Users/me/.Codexwork", refused: false),
    AccountShape(label: "a group on an unlisted Claude folder", group: "/Users/me/.Claude-other", refused: false),
  ]

  /// A folder and the agent that the app gives it with `accounts` listed.
  struct FolderAgent: Sendable, CustomTestStringConvertible {
    var folder: String
    var agent: Agent
    var testDescription: String { folder }
  }

  /// sbd counts a folder that no list names as a Codex account when its name is a Codex folder name in any case
  /// (`CodexAccount.whyCodex`), and the app has to agree, or the sheet offers a start that sbd refuses.
  @Test(arguments: [
    FolderAgent(folder: codexWork, agent: .codex),
    FolderAgent(folder: claudeWork, agent: .claude),
    FolderAgent(folder: "/Users/me/.codex", agent: .codex),
    FolderAgent(folder: "/Users/me/.codex-other", agent: .codex),
    FolderAgent(folder: "/Users/me/.Codex-work", agent: .codex),
    FolderAgent(folder: "/Users/me/.CODEX", agent: .codex),
    FolderAgent(folder: "/Users/me/.CODEX-Other/", agent: .codex),
    FolderAgent(folder: "/Users/me/.codex-", agent: .claude),
    FolderAgent(folder: "/Users/me/.Codex-", agent: .claude),
    FolderAgent(folder: "/Users/me/.codexwork", agent: .claude),
    FolderAgent(folder: "/Users/me/.Codexwork", agent: .claude),
    FolderAgent(folder: "/Users/me/codex-work", agent: .claude),
    FolderAgent(folder: "/Users/me/.claude-other", agent: .claude),
    FolderAgent(folder: "/Users/me/.Claude-other", agent: .claude),
  ])
  func theAgentOfAFolderFollowsItsListingThenItsNameInAnyCase(_ row: FolderAgent) {
    #expect(AccountInfo.agent(ofFolder: row.folder, in: Self.accounts) == row.agent)
  }

  /// A session on the account of `agent` that starts the new session.
  static func parent(_ agent: Agent) -> SessionSummary {
    var s = needsItem("p")
    s.account = agent == .codex ? codexWork : claudeWork
    s.agent = agent
    return s
  }

  /// A mode that sbd refuses on a Codex account.
  enum ClaudeOnlyMode: CaseIterable, Sendable { case plan, manual }

  /// A form with a repository, the mode, and the shape's choices, with the groups and the parent it needs.
  static func modeForm(_ mode: ClaudeOnlyMode?, _ shape: AccountShape) -> (
    NewSessionView.Form, [GroupSummary], SessionSummary?
  ) {
    let form = NewSessionView.Form(
      request: NewSessionRequest(
        group: shape.group == nil ? nil : "g1", manualMode: mode == .manual, parent: shape.parent == nil ? nil : "p"))
    form.pick(alpha)
    form.account = shape.picked
    form.planMode = mode == .plan
    let groups = shape.group.map { [group("g1", account: $0)] } ?? []
    return (form, groups, shape.parent.map(parent))
  }

  /// No flag starts Codex in plan mode (H11), and sbd can't confirm that Codex asks before it acts in manual mode. sbd
  /// refuses both, and the sheet turns Start off first.
  @Test(arguments: accountShapes, ClaudeOnlyMode.allCases)
  func newSessionPlanOrManualModeStartsOnlyOnAClaudeAccount(_ shape: AccountShape, _ mode: ClaudeOnlyMode) {
    let (form, groups, parent) = Self.modeForm(mode, shape)

    let refusal = form.codexModeRefusal(accounts: Self.accounts, groups: groups, parent: parent)

    #expect((refusal != nil) == shape.refused)
  }

  @Test(arguments: ClaudeOnlyMode.allCases)
  func newSessionModeRefusalNamesCodexAndTheReason(_ mode: ClaudeOnlyMode) throws {
    let (form, groups, parent) = Self.modeForm(
      mode, AccountShape(label: "Codex picked", picked: Self.codexWork, refused: true))

    let refusal = try #require(form.codexModeRefusal(accounts: Self.accounts, groups: groups, parent: parent))

    #expect(refusal.contains("Codex"))
    #expect(refusal.contains("plan mode") == (mode == .plan))
    #expect(refusal.contains("asks before it acts") == (mode == .manual))
  }

  /// A session on a host runs Claude under the host's login, so a Codex account refuses neither mode there.
  @Test(arguments: accountShapes, ClaudeOnlyMode.allCases)
  func newSessionPlanOrManualModeOnAHostStartsOnEveryAccount(_ shape: AccountShape, _ mode: ClaudeOnlyMode) {
    let (form, groups, parent) = Self.modeForm(mode, shape)
    form.host = "devbox"

    #expect(form.codexModeRefusal(accounts: Self.accounts, groups: groups, parent: parent) == nil)
  }

  @Test(arguments: accountShapes)
  func newSessionWithoutPlanOrManualModeStartsOnEveryAccount(_ shape: AccountShape) {
    let (form, groups, parent) = Self.modeForm(nil, shape)

    #expect(form.codexModeRefusal(accounts: Self.accounts, groups: groups, parent: parent) == nil)
  }

  /// A Codex account is a choice like any other, so Start sends it.
  @Test func newSessionRequestSendsAPickedCodexAccount() throws {
    let form = NewSessionView.Form()
    form.pick(Self.alpha)
    form.account = Self.codexWork

    #expect(try #require(form.request(worktree: false, groups: [])).account == Self.codexWork)
  }

  // MARK: Run on

  static let devbox = HostStatus(
    name: "devbox", kind: "hogli", layout: "shared",
    repos: ["PostHog/posthog": "~/posthog", "PostHog/charts": "~/charts"])
  static let boxes = HostStatus(
    name: "boxes", kind: "hogli", layout: "perSession", repos: ["PostHog/posthog": "~/posthog"])
  static let bare = HostStatus(name: "bare", kind: "ssh", layout: "shared")
  static let typo = HostStatus(
    name: "typo", kind: "hogli", problem: "a hogli host with the shared layout needs a workspace")
  static let hosts = [devbox, boxes, bare, typo]

  @Test func theSheetOffersOnlyTheHostsWithoutAProblem() {
    #expect(NewSessionView.Form.usable(Self.hosts).map(\.name) == ["devbox", "boxes", "bare"])
  }

  /// A host's checkout replaces the local repository, and a session on a host takes no account.
  @Test func aSharedHostSendsItsFirstRepoByNameWithTheWorktreeAndNoAccount() throws {
    let form = NewSessionView.Form()
    form.pick(Self.alpha)
    form.account = "/Users/me/.claude-work"
    form.host = "devbox"
    form.branch = " haacked/x "

    let request = try #require(form.request(worktree: true, groups: [], hosts: Self.hosts))

    #expect(request.host == "devbox")
    #expect(request.path == "~/charts")
    #expect(request.branch == "haacked/x")
    #expect(request.worktree == true)
    #expect(request.account == nil)
  }

  /// The request carries the issue, so the host's first checkout would start the issue's session in another
  /// repository.
  @Test func aHostStartsInTheCheckoutOfTheRepositoryThatTheRequestNames() throws {
    let form = NewSessionView.Form(request: NewSessionRequest(repo: "PostHog/posthog", branch: "haacked/42"))
    form.host = "devbox"

    #expect(try #require(form.request(worktree: true, groups: [], hosts: Self.hosts)).path == "~/posthog")
  }

  @Test func aHostWithoutACheckoutOfTheNamedRepositoryWaitsForTheUsersPick() throws {
    let form = NewSessionView.Form(request: NewSessionRequest(repo: "Acme/Ledger"))
    form.host = "devbox"

    #expect(form.request(worktree: false, groups: [], hosts: Self.hosts) == nil)
    #expect(form.hostRefusal(Self.hosts)?.contains("Acme/Ledger") == true)

    form.hostRepo = "PostHog/charts"

    #expect(try #require(form.request(worktree: false, groups: [], hosts: Self.hosts)).path == "~/charts")
    #expect(form.hostRefusal(Self.hosts) == nil)
  }

  /// The sheet reads the hosts again when sbd answers again, and config.json can give the folder to another
  /// repository by then.
  @Test func aNewerListOfTheHostResolvesThePickByItsName() throws {
    let before = HostStatus(
      name: "devbox", kind: "ssh", layout: "shared", repos: ["Acme/Charts": "~/charts", "Acme/Ledger": "~/src"])
    let after = HostStatus(
      name: "devbox", kind: "ssh", layout: "shared", repos: ["Acme/Charts": "~/src", "Acme/Ledger": "~/ledger"])
    let form = NewSessionView.Form()
    form.host = "devbox"
    form.hostRepo = "Acme/Ledger"

    #expect(try #require(form.request(worktree: false, groups: [], hosts: [before])).path == "~/src")
    #expect(try #require(form.request(worktree: false, groups: [], hosts: [after])).path == "~/ledger")
    #expect(form.hostSelection([after])?.name == "Acme/Ledger")
  }

  /// GitHub names ignore case, so config.json can change a key's case and still name the same repository.
  @Test func aNewerListThatChangesOnlyTheCaseOfTheKeyKeepsThePick() throws {
    let after = HostStatus(
      name: "devbox", kind: "ssh", layout: "shared", repos: ["Acme/Charts": "~/charts", "acme/ledger": "~/ledger"])
    let form = NewSessionView.Form()
    form.host = "devbox"
    form.hostRepo = "Acme/Ledger"

    #expect(try #require(form.request(worktree: false, groups: [], hosts: [after])).path == "~/ledger")
  }

  /// One selection among a host's checkouts.
  struct HostPick: CustomTestStringConvertible, Sendable {
    var repos: [String: String]
    /// The repository that the user picked, or nil for no pick.
    var pick: String?
    /// The repository that the request names.
    var named: String?
    /// The owner/name of the selected row, or nil when Start waits for a pick.
    var selects: String?

    var testDescription: String {
      "pick \(pick ?? "none"), request \(named ?? "none"), among \(repos.keys.sorted())"
    }
  }

  static let twoCases = ["Acme/Ledger": "~/main", "acme/ledger": "~/release", "Acme/Charts": "~/charts"]
  static let plain = ["Acme/Charts": "~/charts", "Acme/Ledger": "~/ledger"]

  /// config.json can hold two keys that differ only in case, and a newer list can lack the picked repository. A
  /// pick that names no row selects nothing, so Start never sends a checkout that the user did not choose.
  @Test(arguments: [
    HostPick(repos: twoCases, pick: "acme/ledger", selects: "acme/ledger"),
    HostPick(repos: twoCases, pick: "Acme/Ledger", selects: "Acme/Ledger"),
    HostPick(repos: twoCases, pick: "ACME/LEDGER", selects: "Acme/Ledger"),
    HostPick(repos: twoCases, named: "acme/ledger", selects: "acme/ledger"),
    HostPick(repos: plain, pick: "acme/ledger", selects: "Acme/Ledger"),
    HostPick(repos: ["Acme/Other": "~/other"], pick: "Acme/Ledger", selects: nil),
    HostPick(repos: plain, pick: "Acme/Gone", named: "Acme/Ledger", selects: nil),
    HostPick(repos: plain, pick: "Acme/Charts", named: "Acme/Ledger", selects: "Acme/Charts"),
    HostPick(repos: plain, named: "Acme/Gone", selects: nil),
    HostPick(repos: plain, selects: "Acme/Charts"),
  ])
  func aHostSelectsTheRowThatThePickOrTheRequestNames(_ row: HostPick) {
    let host = HostStatus(name: "devbox", kind: "ssh", layout: "shared", repos: row.repos)
    let form = NewSessionView.Form(request: NewSessionRequest(repo: row.named))
    form.host = "devbox"
    form.hostRepo = row.pick

    #expect(form.hostSelection([host])?.name == row.selects)
    #expect(form.request(worktree: false, groups: [], hosts: [host])?.path == row.selects.flatMap { row.repos[$0] })
    #expect((form.hostRefusal([host]) == nil) == (row.selects != nil))
  }

  /// A work session in `group` whose repository on GitHub is `repository`.
  static func worker(on repository: String, group: String = "g1") -> SessionSummary {
    var s = needsItem(UUID().uuidString)
    s.group = group
    s.repository = repository
    return s
  }

  /// What a host selects for a project when neither the user nor the request names a repository.
  struct ProjectPick: CustomTestStringConvertible, Sendable {
    var group: String?
    /// The repositories of the work sessions in `g1`.
    var sessions: [String]
    var pick: String?
    var named: String?
    var selects: String

    var testDescription: String {
      "project \(group ?? "none"), sessions \(sessions), pick \(pick ?? "none"), request \(named ?? "none")"
    }
  }

  /// This Mac selects the repository that most of the project's sessions use, and a host does the same among its
  /// checkouts.
  @Test(arguments: [
    ProjectPick(group: "g1", sessions: ["Acme/Ledger", "acme/ledger", "Acme/Charts"], selects: "Acme/Ledger"),
    ProjectPick(group: "g1", sessions: ["Acme/Ledger", "Acme/Charts"], selects: "Acme/Charts"),
    ProjectPick(group: "g1", sessions: ["Acme/Elsewhere"], selects: "Acme/Charts"),
    ProjectPick(group: "g1", sessions: [], selects: "Acme/Charts"),
    ProjectPick(group: "g2", sessions: ["Acme/Ledger"], selects: "Acme/Charts"),
    ProjectPick(group: nil, sessions: ["Acme/Ledger"], selects: "Acme/Charts"),
    ProjectPick(group: "g1", sessions: ["Acme/Ledger"], pick: "Acme/Charts", selects: "Acme/Charts"),
    ProjectPick(group: "g1", sessions: ["Acme/Charts"], named: "Acme/Ledger", selects: "Acme/Ledger"),
  ])
  func aHostSelectsTheRepositoryThatTheProjectsSessionsUseMost(_ row: ProjectPick) {
    let host = HostStatus(name: "devbox", kind: "ssh", layout: "shared", repos: Self.plain)
    let form = NewSessionView.Form(request: NewSessionRequest(group: row.group, repo: row.named))
    form.offer([], sessions: row.sessions.map { Self.worker(on: $0) })
    form.host = "devbox"
    form.hostRepo = row.pick

    #expect(form.hostSelection([host])?.name == row.selects)
  }

  @Test func choosingAProjectSelectsItsRepositoryOnAHost() {
    let host = HostStatus(name: "devbox", kind: "ssh", layout: "shared", repos: Self.plain)
    let form = NewSessionView.Form()
    form.offer([], sessions: [Self.worker(on: "Acme/Ledger")])
    form.host = "devbox"
    #expect(form.hostSelection([host])?.name == "Acme/Charts")

    form.choose(group: "g1")

    #expect(form.hostSelection([host])?.name == "Acme/Ledger")
  }

  /// The pick was made among the first host's repositories, so the next host selects the request's repository.
  @Test func anotherHostForgetsTheRepositoryThatTheUserPicked() throws {
    let repos = ["Acme/Charts": "~/charts", "Acme/Ledger": "~/ledger"]
    let a = HostStatus(name: "a", kind: "ssh", layout: "shared", repos: repos)
    let b = HostStatus(name: "b", kind: "ssh", layout: "shared", repos: repos)
    let form = NewSessionView.Form(request: NewSessionRequest(repo: "Acme/Ledger"))
    form.host = "a"
    form.hostRepo = "Acme/Charts"
    #expect(try #require(form.request(worktree: false, groups: [], hosts: [a, b])).path == "~/charts")

    form.host = "b"

    #expect(try #require(form.request(worktree: false, groups: [], hosts: [a, b])).path == "~/ledger")
  }

  /// sbd refuses a session on a stopped box while it starts the box, and it goes on with a Start that it got.
  @Test func aStartOnAHostKeepsTheSheetUntilSbdMadeTheSession() throws {
    let form = NewSessionView.Form()
    form.host = "devbox"
    let request = try #require(form.request(worktree: false, groups: [], hosts: Self.hosts))
    var answer: ((Bool) -> Void)?
    var closed = 0

    form.start(request, create: { _, done in answer = done }, close: { closed += 1 })
    #expect(form.starting)
    #expect(closed == 0)

    let refuse = try #require(answer)
    refuse(false)
    #expect(!form.starting)
    #expect(form.startRefused)
    #expect(closed == 0)

    form.start(request, create: { _, done in answer = done }, close: { closed += 1 })
    let accept = try #require(answer)
    accept(true)
    #expect(!form.starting)
    #expect(!form.startRefused)
    #expect(closed == 1)
  }

  @Test func aStartOnThisMacClosesTheSheetAtOnce() throws {
    let form = NewSessionView.Form()
    form.offer([Self.alpha])
    let request = try #require(form.request(worktree: false, groups: []))
    var sent: [String] = []
    var closed = 0

    form.start(request, create: { request, _ in sent.append(request.path) }, close: { closed += 1 })

    #expect(sent == [Self.alpha.path])
    #expect(!form.starting)
    #expect(closed == 1)
  }

  // MARK: The request id

  @Test func everyRequestOfAFormCarriesOneRequestIdAlsoAfterARefusedStartAndAnEdit() throws {
    let form = NewSessionView.Form()
    form.host = "devbox"
    form.prompt = "first"
    let first = try #require(form.request(worktree: false, groups: [], hosts: Self.hosts))
    let id = try #require(first.requestId)
    #expect(!id.isEmpty)
    #expect(try #require(form.request(worktree: false, groups: [], hosts: Self.hosts)).requestId == id)

    form.start(first, create: { _, done in done(false) }, close: {})
    #expect(form.startRefused)
    form.prompt = "second"
    form.branch = "me/fix"
    let edited = try #require(form.request(worktree: true, groups: [], hosts: Self.hosts))

    #expect(edited.prompt == "second")
    #expect(edited.requestId == id)
  }

  @Test func aRequestForThisMacCarriesARequestId() throws {
    let form = NewSessionView.Form()
    form.pick(Self.alpha)

    #expect(try #require(form.request(worktree: false, groups: [])).requestId?.isEmpty == false)
  }

  @Test func twoFormsCarryDifferentRequestIds() throws {
    let ids = try (0..<2).map { _ -> String in
      let form = NewSessionView.Form()
      form.pick(Self.alpha)
      let request = try #require(form.request(worktree: false, groups: []))
      return try #require(request.requestId)
    }

    #expect(ids[0] != ids[1])
  }

  /// `sb spawn` resolves a relative `repos` folder in the host's home, and sbd's `new` refuses a folder on a shared
  /// host that is neither absolute nor below `~`.
  @Test func aSharedHostSendsARelativeCheckoutBelowTheHostsHome() throws {
    let mini = HostStatus(name: "mini", kind: "ssh", layout: "shared", repos: ["Acme/Ledger": "src/ledger"])
    let form = NewSessionView.Form()
    form.host = "mini"

    #expect(try #require(form.request(worktree: false, groups: [], hosts: [mini])).path == "~/src/ledger")
  }

  /// sbd takes the folder of a session on a perSession host only as the host's `repos` type it.
  @Test func aPerSessionHostSendsARelativeCheckoutAsTyped() throws {
    let own = HostStatus(name: "own", kind: "hogli", layout: "perSession", repos: ["PostHog/posthog": "posthog"])
    let form = NewSessionView.Form()
    form.host = "own"
    form.branch = "haacked/x"

    #expect(try #require(form.request(worktree: false, groups: [], hosts: [own])).path == "posthog")
  }

  @Test func aSharedHostSendsTheRepoThatTheUserPicked() throws {
    let form = NewSessionView.Form()
    form.host = "devbox"
    form.hostRepo = "PostHog/posthog"

    #expect(try #require(form.request(worktree: false, groups: [], hosts: Self.hosts)).path == "~/posthog")
  }

  /// A perSession host names each session's devbox from its branch and checks the branch out in the box's own
  /// checkout, so the sheet needs a branch and sends no worktree.
  @Test func aPerSessionHostNeedsABranchAndSendsNoWorktree() throws {
    let form = NewSessionView.Form()
    form.host = "boxes"

    #expect(form.request(worktree: true, groups: [], hosts: Self.hosts) == nil)
    #expect(form.hostRefusal(Self.hosts)?.contains("branch") == true)

    form.branch = "haacked/x"
    let request = try #require(form.request(worktree: true, groups: [], hosts: Self.hosts))

    #expect(request.path == "~/posthog")
    #expect(request.branch == "haacked/x")
    #expect(request.worktree == nil)
    #expect(form.hostRefusal(Self.hosts) == nil)

    let toggleOff = try #require(form.request(worktree: false, groups: [], hosts: Self.hosts))
    #expect(toggleOff.branch == "haacked/x")
    #expect(toggleOff.worktree == nil)
  }

  @Test func aHostWithoutReposCantStartASession() {
    let form = NewSessionView.Form()
    form.host = "bare"

    #expect(form.request(worktree: false, groups: [], hosts: Self.hosts) == nil)
    #expect(form.hostRefusal(Self.hosts)?.contains("repos") == true)
  }

  @Test func theSheetStartsOnTheParentsHost() {
    let form = NewSessionView.Form()

    form.startOn(parentHost: "devbox")

    #expect(form.host == "devbox")
    #expect(form.hostRefusal([]) == "Switchboard is reading the hosts…")
  }

  /// sbd refuses a request from this Mac that names no host under a parent on a host, so This Mac must say so.
  @Test func thisMacUnderAParentOnAHostNamesThisMac() throws {
    let form = NewSessionView.Form()
    form.pick(Self.alpha)
    form.startOn(parentHost: "devbox")
    form.host = nil

    #expect(try #require(form.request(worktree: false, groups: [], hosts: Self.hosts)).host == SessionHost.local)
  }

  @Test func thisMacWithoutAParentOnAHostNamesNoHost() throws {
    let form = NewSessionView.Form()
    form.pick(Self.alpha)

    #expect(try #require(form.request(worktree: false, groups: [], hosts: Self.hosts)).host == nil)
  }

  /// sbd refuses a session that runs Claude in a project of a Codex account.
  @Test func aHostSessionInAProjectOfACodexAccountIsRefused() {
    let form = NewSessionView.Form(group: "g1")
    form.host = "devbox"
    let groups = [Self.group("g1", account: Self.codexWork)]

    #expect(form.request(worktree: false, groups: groups, hosts: Self.hosts, accounts: Self.accounts) == nil)
    #expect(
      form.hostRefusal(Self.hosts, accounts: Self.accounts, groups: groups)?.contains("Codex") == true)
  }
}
