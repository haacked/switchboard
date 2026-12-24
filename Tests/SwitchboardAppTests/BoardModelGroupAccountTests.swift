import AppKit
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// The group lane's account control: the request that sets or clears a
/// group's account, and the sessions that a change moves at their next launch.
@MainActor
@Suite struct BoardModelGroupAccount {
  nonisolated static let work = "/Users/me/.claude-work"
  nonisolated static let personal = "/Users/me/.claude-personal"

  /// A work session in `group` on `account`.
  func session(_ id: String, group: String? = "g1", account: String? = BoardModelGroupAccount.personal)
    -> SessionSummary
  {
    var s = SessionSummary(
      id: id, name: id, cwd: "/tmp/\(id)", repo: nil, branch: nil, claudeSessionId: id, state: .waiting, reason: "",
      since: 0, lastActivity: 0, live: false, claudePid: nil, attached: false, lastReply: nil, waits: [], notes: [])
    s.group = group
    s.account = account
    return s
  }

  func model(account: String? = nil, sessions: [SessionSummary] = [], followups: [SessionSummary] = []) -> BoardModel {
    let model = appliedModel(sessions, followups: followups)
    let members = (sessions + followups).filter { $0.group == "g1" || $0.chat == "g1" }.map(\.id)
    model.groups = [
      GroupSummary(SessionGroup(id: "g1", name: "Flags", created: 0, account: account), sessions: members),
      GroupSummary(
        SessionGroup(id: "g2", name: "Docs", created: 0), sessions: sessions.filter { $0.group == "g2" }.map(\.id)),
    ]
    return model
  }

  /// The request that `setGroupAccount` sent.
  func sent(_ model: BoardModel, _ folder: String?) async -> (String, [String: JSON]) {
    await withCheckedContinuation { (sent: CheckedContinuation<(String, [String: JSON]), Never>) in
      model.send = { op, args in
        sent.resume(returning: (op, args))
        return .null
      }
      model.setGroupAccount("g1", folder)
    }
  }

  // MARK: The request

  @Test func settingTheAccountSendsTheGroupAndTheFolder() async {
    let model = model()

    let (op, args) = await sent(model, Self.work)

    #expect(op == "group-account")
    #expect(args == ["group": "g1", "account": .string(Self.work)])
  }

  @Test func clearingTheAccountSendsClear() async {
    let model = model(account: Self.work)

    let (op, args) = await sent(model, nil)

    #expect(op == "group-account")
    #expect(args == ["group": "g1", "clear": true])
  }

  // MARK: The sessions that move

  @Test func aMemberOnAnotherAccountMoves() {
    let model = model(sessions: [session("a", account: Self.personal)])

    let moves = model.groupAccountMoves(group: "g1", folder: Self.work)

    #expect(moves.map(\.id) == ["a"])
  }

  @Test func aMemberAlreadyOnTheFolderStays() {
    let model = model(sessions: [session("a", account: Self.work), session("b", account: Self.personal)])

    let moves = model.groupAccountMoves(group: "g1", folder: Self.work)

    #expect(moves.map(\.id) == ["b"])
  }

  @Test func sessionsOutsideTheGroupStay() {
    let model = model(sessions: [
      session("a"), session("other", group: "g2"), session("loose", group: nil),
    ])

    let moves = model.groupAccountMoves(group: "g1", folder: Self.work)

    #expect(moves.map(\.id) == ["a"])
  }

  /// The chat follows the group's account too, but it is not a work session,
  /// so the confirmation does not list it.
  @Test func theGroupsChatIsNotListed() {
    var chat = session("chat")
    chat.kind = .chat
    chat.chat = "g1"
    let model = model(sessions: [session("a"), chat])

    let moves = model.groupAccountMoves(group: "g1", folder: Self.work)

    #expect(moves.map(\.id) == ["a"])
  }

  /// A follow-up that has not started has no folder and no conversation, and
  /// it takes the group's account when it starts.
  @Test func anUnstartedFollowupIsNotListed() {
    var followup = session("f")
    followup.cwd = ""
    followup.state = .notStarted
    let model = model(sessions: [session("a"), followup], followups: [followup])

    let moves = model.groupAccountMoves(group: "g1", folder: Self.work)

    #expect(moves.map(\.id) == ["a"])
  }

  /// A session on a host has no account of this Mac, and it stays under the host's Claude login.
  @Test func aSessionOnAHostIsNotListed() {
    var remote = session("remote", account: nil)
    remote.host = "mini"
    let model = model(sessions: [session("a"), remote])

    let moves = model.groupAccountMoves(group: "g1", folder: Self.work)

    #expect(moves.map(\.id) == ["a"])
  }

  @Test func noMembersOnAnotherAccountListsNone() {
    let model = model(sessions: [session("a", account: Self.work)])

    let moves = model.groupAccountMoves(group: "g1", folder: Self.work)

    #expect(moves.isEmpty)
  }

  // MARK: The text

  @Test func theLabelNamesTheAccountOrSaysItIsForNewSessions() {
    let accounts = [AccountInfo(name: "work", folder: Self.work, active: true, sessions: 1)]

    #expect(GroupAccountMenu.label(nil, accounts: accounts, usage: []) == "Account: for new sessions")
    #expect(GroupAccountMenu.label(Self.work, accounts: accounts, usage: []) == "Account: work")
    #expect(GroupAccountMenu.label(Self.personal, accounts: accounts, usage: []) == "Account: personal (missing)")
  }

  @Test func theLabelSaysASignedOutAccountIsNotSignedIn() {
    let accounts = [AccountInfo(name: "work", folder: Self.work, active: true, sessions: 1)]
    let usage = [AccountUsage(name: "work", folder: Self.work, signedOut: true)]

    #expect(GroupAccountMenu.label(Self.work, accounts: accounts, usage: usage) == "Account: work (not signed in)")
  }

  @Test func theMoveMessageCountsAndNamesTheSessions() {
    #expect(GroupAccountMenu.moveMessage([session("a")]).hasPrefix("1 session moves to it at the next launch: a."))
    #expect(
      GroupAccountMenu.moveMessage([session("a"), session("b")]).hasPrefix(
        "2 sessions move to it at the next launch: a, b."))
    #expect(
      GroupAccountMenu.moveMessage([session("a")]).contains("A session on a remote host keeps the host's login."))
  }
}

/// Codex accounts in the group account menu. sbd's `group-account` and `group-move` refuse a group whose
/// sessions run another agent than its account (H12), and the app shows their refusal.
extension BoardModelGroupAccount {
  nonisolated static let codexWork = "/Users/me/.codex-work"
  nonisolated static let codexHome = "/Users/me/.codex"
  nonisolated static let accounts = [
    AccountInfo(name: "work", folder: work, active: true, sessions: 1),
    AccountInfo(name: "personal", folder: personal, active: false, sessions: 1),
    AccountInfo(name: "codex-work", folder: codexWork, active: false, sessions: 1, agent: .codex),
    AccountInfo(name: "codex", folder: codexHome, active: false, sessions: 0, agent: .codex),
  ]
  nonisolated static let mismatch = "a runs Claude, and codex-work is a Codex account"

  /// A Codex work session on `account` in `group`.
  func codexSession(_ id: String, group: String? = "g1", account: String = BoardModelGroupAccount.codexWork)
    -> SessionSummary
  {
    var s = session(id, group: group, account: account)
    s.agent = .codex
    return s
  }

  @Test func theGroupAccountMenuOffersCodexAccounts() {
    let model = model()
    model.accounts = Self.accounts

    let rows = AccountMenu.rows(accounts: model.accounts, usage: model.usage)

    #expect(rows.map(\.account.folder).contains(Self.codexWork))
  }

  /// No session moves between agents, so a change to the other agent's account asks no move confirmation. sbd
  /// answers the request, and a refusal names the sessions.
  @Test func noClaudeMemberMovesToACodexAccount() {
    let model = model(sessions: [session("a", account: Self.personal), session("b", account: Self.work)])
    model.accounts = Self.accounts

    #expect(model.groupAccountMoves(group: "g1", folder: Self.codexWork).isEmpty)
  }

  /// sbd never moves a Codex thread to another account, Claude or Codex.
  @Test(arguments: [work, codexHome])
  func aCodexMemberIsNeverListedAsAnAccountMove(_ target: String) {
    let model = model(sessions: [codexSession("x"), session("a", account: Self.personal)])
    model.accounts = Self.accounts

    #expect(!model.groupAccountMoves(group: "g1", folder: target).map(\.id).contains("x"))
  }

  /// The lane menu and SB_GROUP_ACCOUNT ask first when Claude sessions would move, and send the change otherwise.
  @Test func requestGroupAccountSendsOnlyWhenNoSessionMoves() async {
    let (model, sent) = recordingModel([session("a", account: Self.personal)])
    model.accounts = Self.accounts

    #expect(model.requestGroupAccount("g1", Self.work).map(\.id) == ["a"])
    #expect(model.requestGroupAccount("g1", Self.codexWork).isEmpty)

    await settle { !sent.ops.isEmpty }
    #expect(sent.ops == ["group-account"])
  }

  @Test func aRefusedGroupAccountShowsSbdsRefusal() async {
    let (model, sent) = recordingModel([session("a")]) { op, _ in op == "group-account" ? Self.mismatch : nil }
    model.accounts = Self.accounts

    model.setGroupAccount("g1", Self.codexWork)

    await settle { model.actionError != nil }
    #expect(sent.ops == ["group-account"])
    #expect(model.actionError?.contains(Self.mismatch) == true)
  }

  @Test func aRefusedGroupMoveOfACodexSessionShowsSbdsRefusal() async {
    let refusal = "x runs Codex, and work is a Claude account"
    let (model, sent) = recordingModel([codexSession("x", group: "g2")]) { op, _ in
      op == "group-move" ? refusal : nil
    }
    model.groups = [
      GroupSummary(SessionGroup(id: "g1", name: "Flags", created: 0, account: Self.work), sessions: []),
      GroupSummary(SessionGroup(id: "g2", name: "Docs", created: 0), sessions: ["x"]),
    ]

    #expect(model.moveToGroup(["x"], "g1"))

    await settle { model.actionError != nil }
    #expect(sent.ops == ["group-move"])
    #expect(model.actionError?.contains(refusal) == true)
  }
}
