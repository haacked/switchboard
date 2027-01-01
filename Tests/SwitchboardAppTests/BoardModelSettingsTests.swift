import AppKit
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// A write that the General tab of the Settings window sends to sbd.
enum SettingsWrite: String, CaseIterable, CustomTestStringConvertible, Sendable {
  case cap, autoMode, openShell, autoRemove, doneWorktree, account

  /// The op that carries the write.
  var op: String {
    switch self {
    case .cap: "live"
    case .autoMode: "auto-mode"
    case .openShell: "open-shell"
    case .autoRemove: "auto-remove"
    case .doneWorktree: "done-worktree"
    case .account: "account-use"
    }
  }

  @MainActor func run(_ model: BoardModel) {
    switch self {
    case .cap: model.setLiveCap(4)
    case .autoMode: model.setAutoMode(true)
    case .openShell: model.setOpenShell(false)
    case .autoRemove: model.setAutoRemoveDays(7)
    case .doneWorktree: model.setRemoveDoneWorktrees(false)
    case .account: model.setDefaultAccount(BoardModelSettingsTests.folder)
    }
  }
}

@MainActor
private final class TabBox {
  var tab: SettingsTab?
  /// The place of the Extensions pane at each opening.
  var extensions: [String?] = []
}

/// The Settings window's model: the General tab reads and writes the live cap, auto mode, the open shell setting,
/// the Done removal age, the Done worktree setting, and the account through sbd, and its refusals stay in the Settings
/// window instead of the main window's banner.
@MainActor
@Suite struct BoardModelSettingsTests {
  nonisolated static let folder = "/Users/me/.claude-work"
  nonisolated static let unusable = "sbd can't read config.json, so it keeps every session's worktree"
  nonisolated static let refusal = "the live cap is a whole number of at least 1"

  /// What the fake sbd answers.
  struct Sbd: Sendable {
    /// The cap that `live` answers, with or without a set. Nil answers no cap.
    var cap: Int? = 7
    /// The setting that `auto-mode` answers, with or without a set.
    var autoMode = false
    /// The setting that `open-shell` answers, with or without a set.
    var openShell = true
    /// The age that `auto-remove` answers, with or without a set.
    var autoRemoveDays = 0
    /// config.json's `doneWorktrees` section, from which `done-worktree` answers, with or without a set. Nil means that
    /// sbd can't use config.json, so it refuses reads and writes.
    var doneWorktrees: JSON? = ["remove": true]
    /// The op whose write sbd refuses with `refusal`. A read of that op, which has no arguments, is still answered.
    var refusing: String?
  }

  /// A model whose `send` records every request and answers as `sbd` says. `account-move` answers a plan that
  /// moves a session, so a dry run would open the move dialog.
  func model(_ sbd: Sbd = Sbd()) -> (BoardModel, SentRequests) {
    let model = offlineModel()
    let sent = SentRequests()
    model.send = { op, args in
      sent.append(op, args)
      if op == sbd.refusing, !args.isEmpty { throw APIError(Self.refusal) }
      switch op {
      case "live": return try JSON(encoding: LiveStatus(cap: sbd.cap, live: [], queued: []))
      case "auto-mode": return ["autoMode": .bool(sbd.autoMode)]
      case "open-shell": return ["openShell": .bool(sbd.openShell)]
      case "auto-remove":
        let run = AutoRemoveRun(at: 1, queued: [], skipped: [.init(id: "a", name: "fix-login", reason: "dirty")])
        return try JSON(encoding: AutoRemoveStatus(days: sbd.autoRemoveDays, lastRun: run))
      case "done-worktree":
        guard let section = sbd.doneWorktrees else { throw APIError(Self.unusable) }
        return try JSON(encoding: DoneWorktreeStatus(DoneWorktreeSettings(parsing: section)))
      case "account-move": return try JSON(encoding: AccountMove(account: Self.folder, moved: ["a"]))
      default: return .null
      }
    }
    return (model, sent)
  }

  /// Whether the model read each setting of the General tab without arguments after it sent the write of `op`.
  func rereads(_ sent: SentRequests, after op: String) -> Bool {
    let value = sent.value
    guard let write = value.firstIndex(where: { $0.op == op && !$0.args.isEmpty }) else { return false }
    let later = value[(write + 1)...]
    return later.contains { $0.op == "live" && $0.args.isEmpty }
      && later.contains { $0.op == "auto-mode" && $0.args.isEmpty }
      && later.contains { $0.op == "open-shell" && $0.args.isEmpty }
      && later.contains { $0.op == "auto-remove" && $0.args.isEmpty }
      && later.contains { $0.op == "done-worktree" && $0.args.isEmpty }
  }

  // MARK: - Reading

  /// A read with a `cap`, `autoMode`, `openShell`, or `days` argument would be a set. sbd answers open-shell off,
  /// which differs from the default, so that value can only come from the read.
  @Test func loadSettingsReadsTheCapAutoModeOpenShellAndAutoRemove() async {
    let (model, sent) = model(Sbd(cap: 7, autoMode: false, openShell: false, autoRemoveDays: 3))

    model.loadSettings()
    await settle {
      model.liveLimit != nil && model.defaultAutoMode != nil && model.openShellByDefault != nil
        && model.autoRemove != nil
    }

    #expect(model.liveLimit == .cap(7))
    #expect(model.defaultAutoMode == false)
    #expect(model.openShellByDefault == false)
    #expect(model.autoRemove?.days == 3)
    #expect(model.autoRemove?.lastRun?.skipped.map(\.name) == ["fix-login"])
    #expect(sent.value.allSatisfy { $0.args.isEmpty })
  }

  /// The error of an earlier read must not outlive a good one.
  @Test func loadSettingsKeepsTheErrorOfTheDoneWorktreeReadUntilAGoodOne() async {
    let (model, _) = model(Sbd(doneWorktrees: nil))

    model.loadSettings()
    await settle { model.doneWorktreesError != nil }

    #expect(model.doneWorktreesError == Self.unusable)
    model.send = self.model().0.send
    model.loadSettings()
    await settle { model.doneWorktrees != nil }
    #expect(model.doneWorktreesError == nil)
  }

  /// The General tab reads the setting again while it shows, because the user can fix config.json meanwhile.
  @Test func loadDoneWorktreesFollowsTheConfigFile() async {
    let (model, _) = model(Sbd(doneWorktrees: nil))

    model.loadDoneWorktrees()
    await settle { model.doneWorktreesError != nil }

    #expect(model.doneWorktreesError == Self.unusable)
    model.send = self.model(Sbd(doneWorktrees: ["remove": false])).0.send
    model.loadDoneWorktrees()
    await settle { model.doneWorktrees != nil }
    #expect(!model.removesDoneWorktrees)
    #expect(model.doneWorktreesError == nil)
  }

  /// The default is on, so the off value can only come from the read.
  @Test func loadSettingsReadsTheDoneWorktreeSettingWithoutArguments() async {
    let (model, sent) = model(
      Sbd(doneWorktrees: ["remove": false, "repos": ["PostHog/posthog": ["remove": true]]]))

    model.loadSettings()
    await settle { model.doneWorktrees != nil }

    #expect(!model.removesDoneWorktrees)
    #expect(model.doneWorktrees?.repos.keys.sorted() == ["PostHog/posthog"])
    #expect(sent.value.filter { $0.op == "done-worktree" }.map(\.args) == [[:]])
  }

  @Test func loadSettingsShowsTheDoneWorktreeSettingAsOn() async {
    let (model, _) = model()

    model.loadSettings()
    await settle { model.doneWorktrees != nil }

    #expect(model.removesDoneWorktrees)
  }

  @Test func theDoneWorktreeSettingIsNotShownAsOnBeforeSbdAnswers() {
    #expect(!offlineModel().removesDoneWorktrees)
  }

  /// sbd answers `remove: true` for a section with a key that it can't read. It then keeps every worktree.
  @Test func aDoneWorktreeSectionThatSbdCantReadIsNotShownAsOn() async {
    let (model, _) = model(Sbd(doneWorktrees: ["remove": true, "removed": false]))

    model.loadSettings()
    await settle { model.doneWorktrees != nil }

    #expect(model.doneWorktrees?.remove == true)
    #expect(model.doneWorktrees?.problem != nil)
    #expect(!model.removesDoneWorktrees)
  }

  /// sbd refuses the read when it can't use config.json at all. The value of an earlier read must not stay.
  @Test func aRefusedReadOfTheDoneWorktreeSettingIsNotShownAsOn() async {
    let (model, _) = model(Sbd(doneWorktrees: nil))
    model.doneWorktrees = DoneWorktreeStatus(DoneWorktreeSettings())
    #expect(model.removesDoneWorktrees)

    model.loadSettings()
    await settle { !model.removesDoneWorktrees }

    #expect(!model.removesDoneWorktrees)
  }

  @Test func loadSettingsReadsNoCap() async {
    let (model, _) = model(Sbd(cap: nil))

    model.loadSettings()
    await settle { model.liveLimit != nil }

    #expect(model.liveLimit == .unlimited)
  }

  // MARK: - Writing

  @Test func removeLiveCapSendsUnlimitedAndShowsSbdsAnswer() async {
    let (model, sent) = model(Sbd(cap: nil))
    model.liveLimit = .cap(3)

    model.removeLiveCap()
    await sent.wait(for: "live")
    await settle { model.pendingSettingWrites["live"] == 0 }

    #expect(sent.value.first { $0.op == "live" }?.args == ["unlimited": true])
    #expect(model.liveLimit == .unlimited)
  }

  /// sbd answers with the cap it keeps, so a refused removal shows the cap again.
  @Test func removeLiveCapShowsTheCapThatSbdKeeps() async {
    let (model, _) = model(Sbd(cap: 7, refusing: "live"))
    model.liveLimit = .cap(7)

    model.removeLiveCap()
    await settle { model.settingsError != nil && model.liveLimit == .cap(7) }

    #expect(model.liveLimit == .cap(7))
  }

  /// sbd answers with the cap it keeps. The model shows that, not the number it sent.
  @Test func setLiveCapSendsTheCapAndShowsSbdsAnswer() async {
    let (model, sent) = model(Sbd(cap: 9))

    model.setLiveCap(4)
    await settle { model.liveLimit == .cap(9) }

    #expect(sent.value.first { $0.op == "live" }?.args == ["cap": 4])
    #expect(model.liveLimit == .cap(9))
  }

  /// sbd answers writes in order. The answer to the first click must not undo the second click while the second is
  /// still on its way, or the Stepper's next click would count from the older cap.
  @Test func anOlderCapAnswerLeavesANewerPendingCap() async {
    let model = offlineModel()
    let sent = SentRequests()
    let release = DispatchSemaphore(value: 0)
    model.send = { op, args in
      sent.append(op, args)
      let cap = args["cap"]?.int ?? 3
      if cap == 5 { release.wait() }
      return try JSON(encoding: LiveStatus(cap: cap, live: [], queued: []))
    }
    model.liveLimit = .cap(3)

    model.setLiveCap(4)
    model.setLiveCap(5)
    await settle { model.pendingSettingWrites["live"] == 1 }

    #expect(model.liveLimit == .cap(5))
    release.signal()
    await settle { model.pendingSettingWrites["live"] == 0 }
    #expect(model.liveLimit == .cap(5))
  }

  /// sbd's answer wins over the value that the toggle sent.
  @Test func setAutoModeSendsTheSettingAndShowsSbdsAnswer() async {
    let (model, sent) = model(Sbd(autoMode: false))

    model.setAutoMode(true)
    await sent.wait(for: "auto-mode")
    await settle { model.defaultAutoMode == false }

    #expect(sent.value.first { $0.op == "auto-mode" }?.args == ["autoMode": true])
    #expect(model.defaultAutoMode == false)
  }

  /// sbd's answer wins over the value that the toggle sent.
  @Test func setOpenShellSendsTheSettingAndShowsSbdsAnswer() async {
    let (model, sent) = model(Sbd(openShell: true))

    model.setOpenShell(false)
    await sent.wait(for: "open-shell")
    await settle { model.openShellByDefault == true }

    #expect(sent.value.first { $0.op == "open-shell" }?.args == ["openShell": false])
    #expect(model.openShellByDefault == true)
  }

  /// sbd's answer wins over the value that the toggle sent.
  @Test func setRemoveDoneWorktreesSendsTheSettingAndShowsSbdsAnswer() async {
    let (model, sent) = model(Sbd(doneWorktrees: ["remove": true]))

    model.setRemoveDoneWorktrees(false)
    await sent.wait(for: "done-worktree")
    await settle { model.removesDoneWorktrees }

    #expect(sent.value.first { $0.op == "done-worktree" }?.args == ["remove": false])
    #expect(model.removesDoneWorktrees)
  }

  /// The user turns the setting on, and sbd then answers that it can't read another key of the section.
  @Test func turningTheDoneWorktreeSettingOnShowsTheProblemThatSbdAnswers() async {
    let (model, _) = model(Sbd(doneWorktrees: ["remove": true, "repos": 3]))
    model.doneWorktrees = DoneWorktreeStatus(DoneWorktreeSettings(parsing: ["remove": false]))

    model.setRemoveDoneWorktrees(true)
    await settle { model.doneWorktrees?.problem != nil }

    #expect(model.doneWorktrees?.problem?.contains("doneWorktrees.repos") == true)
    #expect(!model.removesDoneWorktrees)
  }

  /// sbd refuses the save and the read after it, so nothing confirms the value that the toggle sent.
  @Test func aRefusedSaveAndReadOfTheDoneWorktreeSettingIsNotShownAsOn() async {
    let (model, sent) = model(Sbd(doneWorktrees: nil))
    model.doneWorktrees = DoneWorktreeStatus(DoneWorktreeSettings(parsing: ["remove": false]))

    model.setRemoveDoneWorktrees(true)
    await settle { rereads(sent, after: "done-worktree") && !model.removesDoneWorktrees }

    #expect(model.settingsError?.contains(Self.unusable) == true)
    #expect(!model.removesDoneWorktrees)
  }

  /// The Settings window reads the last sweep again while it is open, so a sweep that the picker started shows.
  @Test func loadAutoRemoveReadsTheLastSweepWithoutArguments() async {
    let (model, sent) = model(Sbd(autoRemoveDays: 7))

    model.loadAutoRemove()
    await settle { model.autoRemove != nil }

    #expect(model.autoRemove?.days == 7)
    #expect(model.autoRemove?.lastRun?.skipped.map(\.name) == ["fix-login"])
    #expect(sent.value.allSatisfy { $0.op == "auto-remove" && $0.args.isEmpty })
  }

  /// sbd's answer wins over the age that the picker sent.
  @Test func setAutoRemoveDaysSendsTheAgeAndShowsSbdsAnswer() async {
    let (model, sent) = model(Sbd(autoRemoveDays: 1))

    model.setAutoRemoveDays(7)
    await sent.wait(for: "auto-remove")
    await settle { model.autoRemove?.days == 1 }

    #expect(sent.value.first { $0.op == "auto-remove" }?.args == ["days": 7])
    #expect(model.autoRemove?.days == 1)
  }

  /// The move dialog is attached to the main window, so it would open behind the Settings window.
  @Test func choosingAnAccountInSettingsSendsAccountUseWithoutAMoveOffer() async {
    let (model, sent) = model()

    model.setDefaultAccount(Self.folder)
    await sent.wait(for: "account-use")
    await pause()

    #expect(!sent.ops.contains("account-move"))
    #expect(sent.value.filter { $0.op == "account-use" }.map(\.args) == [["account": .string(Self.folder)]])
    #expect(model.switchingAccount == nil)
  }

  @Test func theToolbarStillOffersAMove() async {
    let sent = await firstRequest { $0.useAccount(Self.folder) }

    #expect(sent.op == "account-move")
    #expect(sent.args["dryRun"] == .bool(true))
  }

  // MARK: - Refusals stay in Settings

  @Test(arguments: SettingsWrite.allCases)
  func aRefusedWriteShowsInSettingsAndRereadsTheSettings(_ write: SettingsWrite) async {
    let (model, sent) = model(Sbd(refusing: write.op))

    write.run(model)
    await settle {
      model.settingsError != nil && rereads(sent, after: write.op) && model.liveLimit == .cap(7)
        && model.defaultAutoMode == false && model.openShellByDefault == true && model.removesDoneWorktrees
    }
    await pause()

    #expect(model.settingsError?.contains(Self.refusal) == true)
    #expect(model.actionError == nil)
    #expect(rereads(sent, after: write.op))
    #expect(model.liveLimit == .cap(7))
    #expect(model.defaultAutoMode == false)
    #expect(model.openShellByDefault == true)
    #expect(model.removesDoneWorktrees)
  }

  @Test(arguments: SettingsWrite.allCases)
  func aSuccessfulWriteClearsTheSettingsError(_ write: SettingsWrite) async {
    let (model, sent) = model()
    model.settingsError = "an older refusal"

    write.run(model)
    await sent.wait(for: write.op)
    await settle { model.settingsError == nil }

    #expect(model.settingsError == nil)
  }

  // MARK: - Opening the window

  /// A window that opens for the first time shows the tab that is selected when it opens.
  @Test func openSettingsSelectsTheTabBeforeItOpens() {
    let model = offlineModel()
    let seen = TabBox()
    let opened = Counter()
    model.showSettings = {
      seen.tab = model.settingsTab
      opened.increment()
    }

    model.openSettings(.advanced)

    #expect(seen.tab == .advanced)
    #expect(opened.value == 1)
  }

  /// `SB_SETTINGS` and the GUI check name the tab by its raw value.
  @Test func theTabsKeepTheirOrder() {
    #expect(
      SettingsTab.allCases.map(\.rawValue)
        == ["general", "terminal", "issues", "selfDriving", "extensions", "advanced"])
  }

  /// The second press finds the window open at another extension.
  @Test func thePaneIsAtTheExtensionBeforeTheWindowOpens() {
    let model = offlineModel()
    let seen = TabBox()
    model.showSettings = {
      seen.tab = model.settingsTab
      seen.extensions.append(model.paneExtension)
    }

    model.openPane(at: "acme.tickets")
    #expect(seen.tab == .extensions)
    model.settingsTab = .general
    model.openPane(at: "acme.other")

    #expect(seen.tab == .extensions)
    #expect(seen.extensions == ["acme.tickets", "acme.other"])
  }

  @Test func openSettingsWithoutARegisteredOpenerOnlySelectsTheTab() {
    let model = offlineModel()

    model.openSettings(.issues)

    #expect(model.settingsTab == .issues)
  }
}
