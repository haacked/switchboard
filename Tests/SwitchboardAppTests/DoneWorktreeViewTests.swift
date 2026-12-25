import AppKit
import SwiftUI
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

/// A stopped session that was marked Done, with a record in `state` of what sbd did with its worktree.
func doneSession(_ state: DoneWorktree.State, reason: String? = nil, id: String = "s1") -> SessionSummary {
  var s = notedSession([], id: id)
  s.markedDone = true
  var record = DoneWorktree(marked: 1, notBefore: 1)
  record.state = state
  record.reason = reason
  s.doneWorktree = Box(record)
  return s
}

/// A stopped session whose resume broke off, after `done` or `undone` dropped the record of the removal.
func unfinishedResume(id: String = "s1") -> SessionSummary {
  var s = notedSession([], id: id)
  s.resumeUnfinished = true
  return s
}

private func status(_ section: JSON) -> DoneWorktreeStatus {
  DoneWorktreeStatus(DoneWorktreeSettings(parsing: section))
}

extension HostedView {
  /// Whether an element's label or value contains `text`.
  fileprivate func shows(_ text: String) -> Bool {
    elements.contains {
      $0.label.contains(text) || ($0.object.value(forKey: "accessibilityValue") as? String)?.contains(text) == true
    }
  }
}

/// What the app shows about the worktree of a session that was marked Done, and how it offers Resume.
@MainActor
@Suite struct DoneWorktreeViewTests {
  static let reason = "the worktree has uncommitted files (2)"

  // MARK: The note in the header and on the Done card

  @Test func theNoteSaysThatTheWorktreeWasRemoved() {
    #expect(DoneWorktreeNote.text(doneSession(.removed))?.contains("Worktree removed") == true)
  }

  @Test func theNoteSaysThatTheWorktreeWasKeptAndWhy() {
    let text = DoneWorktreeNote.text(doneSession(.kept, reason: Self.reason))

    #expect(text?.contains("Worktree kept") == true, "\(text ?? "nil")")
    #expect(text?.contains(Self.reason) == true, "\(text ?? "nil")")
  }

  /// `done` on a worktree whose resume is unfinished sets a reason and leaves the state.
  @Test(arguments: [DoneWorktree.State.waiting, .removed, .returned])
  func theNoteHasTheReasonInEveryStateThatCanHaveOne(_ state: DoneWorktree.State) {
    let text = DoneWorktreeNote.text(doneSession(state, reason: Self.reason))

    #expect(text?.contains(Self.reason) == true, "\(text ?? "nil")")
  }

  @Test func theNoteDiffersForEachOutcome() {
    let texts = [DoneWorktree.State.waiting, .kept, .removed, .returned].map { DoneWorktreeNote.text(doneSession($0)) }

    #expect(!texts.contains(nil) && !texts.contains(""), "\(texts)")
    #expect(Set(texts).count == texts.count, "\(texts)")
  }

  @Test func aSessionWithoutARecordShowsNoNote() {
    #expect(DoneWorktreeNote.text(notedSession([])) == nil)
  }

  /// Nothing drops the record of a worktree that came back, so the note would stay for good.
  @Test func aSessionThatTheUserTookOutOfDoneAfterAResumeShowsNoNote() {
    var s = doneSession(.returned)
    s.markedDone = false

    #expect(DoneWorktreeNote.text(s) == nil)
  }

  /// sbd can keep a saved file after the worktree came back. A delete takes the file whatever the record says.
  @Test(arguments: [nil, DoneWorktree.State.removed, .returned, .kept])
  func theDeleteDialogAndIconNameTheSavedFiles(_ state: DoneWorktree.State?) {
    var s = state.map { doneSession($0) } ?? notedSession([])
    #expect(!BoardModel.deletePlan(s).message.contains("saved"))
    #expect(!BoardModel.deletePlan(s).summary.contains("saved"))

    s.savedFilesFolder = "/home/.sb/done-worktrees/s1"

    #expect(BoardModel.deletePlan(s).message.contains("the files that sbd saved from the worktree"))
    #expect(BoardModel.deletePlan(s).summary.contains("saved files"))
  }

  /// The card has two lines, and a long path would fill them.
  @Test func theCardPutsTheCauseBeforeThePath() {
    var s = doneSession(.kept)
    s.cwd = "/Users/me/dev/worktrees/switchboard/haacked/remove-worktree-on-done"
    let card = { (reason: String) in
      s.doneWorktree = doneSession(.kept, reason: reason).doneWorktree
      return DoneWorktreeNote.cardText(s)
    }

    #expect(card("\(s.cwd) has uncommitted files (1).") == "Worktree kept: has uncommitted files (1).")
    #expect(card("a.txt in \(s.cwd) is odd.") == "Worktree kept: a.txt in the worktree is odd.")
    #expect(card("sbd can't read \(s.cwd)/a.txt.") == "Worktree kept: sbd can't read a.txt.")
    #expect(card("\(s.cwd)-2 is locked.") == "Worktree kept: \(s.cwd)-2 is locked.")
    #expect(DoneWorktreeNote.text(s) == "Worktree kept: \(s.cwd)-2 is locked.")
    #expect(card("the trash holds /private\(s.cwd)/a.") == "Worktree kept: the trash holds /private\(s.cwd)/a.")
  }

  @Test func theCardKeepsTheFullReasonInItsTooltip() {
    var s = doneSession(.kept)
    s.cwd = "/worktrees/fix"
    s.doneWorktree = doneSession(.kept, reason: "/worktrees/fix has uncommitted files (1).").doneWorktree
    let hosted = HostedView(BoardCard(session: s).environmentObject(offlineModel()))

    #expect(hosted.shows("Worktree kept: has uncommitted files (1)."))
    #expect(!hosted.shows("Worktree kept: /worktrees/fix"))
    // The card is one accessibility element, which leaves out the help of the views inside it.
    let note = HostedView(DoneWorktreeNote(session: s, isOnCard: true))
    let helps = note.elements.map(\.object).filter { $0.responds(to: NSSelectorFromString("accessibilityHelp")) }
      .compactMap { $0.value(forKey: "accessibilityHelp") as? String }
    #expect(helps.contains { $0.contains("/worktrees/fix has uncommitted") }, "\(helps)")
  }

  @Test(arguments: [doneSession(.removed), unfinishedResume()])
  func aWorktreeThatWaitsForAResumeOffersNoReclaim(_ session: SessionSummary) {
    var back = session
    back.repo = "/repos/r"
    back.resumeUnfinished = nil
    back.doneWorktree = doneSession(.kept).doneWorktree
    #expect(ReclaimOffer.canReclaim(back))

    #expect(!ReclaimOffer.canReclaim(session))
  }

  @Test func theHeaderShowsTheReasonOfAKeptWorktree() {
    let model = offlineModel()
    let session = doneSession(.kept, reason: Self.reason)
    let hosted = HostedView(
      SessionHeader(session: session, conversationsMenu: nil).environmentObject(model).inlineLinks(model)
        .frame(width: 900))

    #expect(hosted.shows("Worktree kept"))
    #expect(hosted.shows(Self.reason))
  }

  @Test func theDoneCardShowsTheOutcome() {
    let model = offlineModel()

    #expect(HostedView(BoardCard(session: doneSession(.removed)).environmentObject(model)).shows("Worktree removed"))
    #expect(
      HostedView(BoardCard(session: doneSession(.kept, reason: Self.reason)).environmentObject(model))
        .shows("Worktree kept"))
  }

  @Test(arguments: [doneSession(.removed), unfinishedResume()])
  func theDoneCardResumesAWorktreeThatWaitsForAResume(_ session: SessionSummary) async throws {
    let (model, sent) = recordingModel([session])
    let hosted = HostedView(BoardCard(session: session).environmentObject(model))

    let button = try #require(hosted.elements.first { $0.role == "AXButton" && $0.label.hasPrefix("Resume") })
    button.press()
    await sent.wait(for: "resume")

    #expect(sent.value.first { $0.op == "resume" }?.args["session"] == .string(session.id))
  }

  @Test func theDoneCardOffersNoResumeForAKeptWorktree() {
    let hosted = HostedView(
      BoardCard(session: doneSession(.kept, reason: Self.reason)).environmentObject(offlineModel()))

    #expect(!hosted.elements.contains { $0.role == "AXButton" && $0.label.hasPrefix("Resume") })
  }

  // MARK: In place of the terminals

  @Test(arguments: [doneSession(.removed), unfinishedResume()])
  func theTerminalAreaOffersResume(_ session: SessionSummary) async throws {
    let (model, sent) = recordingModel([session])
    let hosted = HostedView(GoneWorktreeView(session: session).environmentObject(model))

    let button = try #require(hosted.elements.first { $0.role == "AXButton" && $0.label.hasPrefix("Resume") })
    button.press()
    await sent.wait(for: "resume")

    #expect(sent.value.first { $0.op == "resume" }?.args["session"] == .string(session.id))
  }

  /// sbd refuses a message until a resume brings the worktree back, so the Inbox offers Resume in its place.
  @Test(arguments: [doneSession(.removed), unfinishedResume()], [false, true])
  func theInboxShowsTheNoteAndOffersResume(_ session: SessionSummary, terminal: Bool) async throws {
    let (model, sent) = recordingModel([session])
    model.showingTerminal = terminal
    let hosted = HostedView(TriageDetail(session: session).environmentObject(model).frame(width: 600, height: 500))

    #expect(hosted.shows("Worktree"))
    // The side panel beside the terminals has a field for notes.
    if !terminal {
      #expect(!hosted.elements.contains { $0.role == "AXTextArea" || $0.role == "AXTextField" })
    }
    let button = try #require(hosted.elements.first { $0.role == "AXButton" && $0.label == "Resume" })
    button.press()
    await sent.wait(for: "resume")

    #expect(sent.value.first { $0.op == "resume" }?.args["session"] == .string(session.id))
  }

  /// The folder of an unfinished resume is there, so the text must not say that it is gone.
  @Test func theTerminalAreaTellsAGoneWorktreeFromAnUnfinishedResume() {
    let gone = GoneWorktreeView.message(doneSession(.removed))
    let unfinished = GoneWorktreeView.message(unfinishedResume())
    let removing = GoneWorktreeView.message(doneSession(.movingAside))

    #expect(!gone.isEmpty && !unfinished.isEmpty)
    #expect(gone != unfinished)
    #expect(removing.contains("is removing"), "\(removing)")
  }

  /// The session view then asks for its terminals again, because sbd ended the panes that it showed.
  @Test func onlyAKeptWorktreeWhoseClaudeSbdStoppedLostItsPanes() throws {
    func keptAfterStop(_ state: DoneWorktree.State, stopped: Bool?) throws -> Bool {
      var s = doneSession(state)
      var record = try #require(s.doneWorktree).value
      record.claudeStopped = stopped
      s.doneWorktree = Box(record)
      return s.keptAfterStop
    }

    #expect(try keptAfterStop(.kept, stopped: true))
    #expect(try !keptAfterStop(.kept, stopped: nil))
    #expect(try !keptAfterStop(.waiting, stopped: true))
  }

  /// The user added the worktree again, so the record still says `removed`.
  @Test func theTerminalAreaDoesNotSayThatAFolderIsGoneWhenItIsBack() {
    var back = doneSession(.removed)
    back.resumeUnfinished = true

    #expect(GoneWorktreeView.message(back) != GoneWorktreeView.message(doneSession(.removed)))
  }

  @Test func theTerminalAreaShowsTheReasonOfARemovedWorktree() {
    #expect(GoneWorktreeView.message(doneSession(.removed, reason: Self.reason)).contains(Self.reason))
  }

  /// The user removed the worktree that sbd kept, so the reason why sbd kept it is no longer true.
  @Test func theTerminalAreaAsksForAResumeWhenAKeptWorktreeIsGone() throws {
    var s = doneSession(.kept, reason: Self.reason)
    s.resumeUnfinished = true

    #expect(GoneWorktreeView.message(s) == GoneWorktreeView.message(unfinishedResume()))
    var record = try #require(s.doneWorktree).value
    record.cause = .savedFiles
    s.doneWorktree = Box(record)
    #expect(GoneWorktreeView.message(s).contains(Self.reason))
  }

  @Test func theTerminalAreaNamesTheFolderThatIsSetAsideAndOffersNoResume() {
    var s = doneSession(.kept)
    s.worktreeSetAside = "/home/.sb/done-worktrees/s1/worktree"
    let hosted = HostedView(GoneWorktreeView(session: s).environmentObject(offlineModel()))

    #expect(GoneWorktreeView.message(s).contains("/home/.sb/done-worktrees/s1/worktree"))
    #expect(GoneWorktreeView.message(s).contains("to another place"))
    #expect(GoneWorktreeView.message(s).contains("then resume"))
    #expect(!hosted.elements.contains { $0.role == "AXButton" })
    s.markedDone = false
    #expect(DoneWorktreeNote.text(s)?.contains("/home/.sb/done-worktrees/s1/worktree") == true)
  }

  // MARK: Opening the session

  /// A session link names a session by an id of sbd's form.
  nonisolated static let linkedId = "swb_knaka"

  enum Way: CaseIterable, Sendable {
    case sidebar, linkInTheApp, linkFromAnotherApp, doneCard
  }

  /// `open` with `terminals` is the first request for a session's terminals, and `terminals` is every later one. The
  /// session view sends neither for a session without `hasTerminals`.
  @Test(arguments: Way.allCases, [doneSession(.removed, id: linkedId), unfinishedResume(id: linkedId)])
  func openingASessionThatWaitsForAResumeAsksForNoTerminals(_ way: Way, _ session: SessionSummary) async throws {
    let (model, sent) = recordingModel([session, needsItem("other")])
    let link = try #require(URL(string: "switchboard://session/\(session.id)"))

    switch way {
    case .sidebar: model.selection = session.id
    case .linkInTheApp: #expect(model.openSessionLink(link))
    case .linkFromAnotherApp: model.openExternalLink(link)
    case .doneCard: model.openFromBoard(session.id)
    }
    model.focusTerminal()
    await pause()

    #expect(model.selection == session.id)
    let shown = try #require(model.selected)
    #expect(!shown.hasTerminals)
    #expect(!shown.wakesOnTerminalInput)
    #expect(model.terminalViewTarget == nil)
    #expect(SessionRunControl.of(shown) == .restart)
    #expect(!sent.ops.contains("open") && !sent.ops.contains("terminals"), "\(sent.ops)")
  }

  /// The session view asks for the terminals only when its `TerminalOpen` changes, and a resume changes nothing else
  /// that the value holds.
  @Test(arguments: [doneSession(.removed), unfinishedResume()])
  func theTerminalsComeBackAfterAResume(_ before: SessionSummary) {
    var after = before
    after.resumeUnfinished = nil
    after.doneWorktree = doneSession(.returned).doneWorktree

    #expect(after.hasTerminals)
    #expect(TerminalOpen(before, retry: 0) != TerminalOpen(after, retry: 0))
    #expect(SessionView.terminalsMinWidth(before) == 0)
    #expect(SessionView.terminalsMinWidth(after) > 0)
  }

  /// sbd refuses an open while the folder is set aside, so the view asks again once the folder is back.
  @Test(arguments: [DoneWorktree.State.movingAside, .releasing])
  func theTerminalsComeBackWhenARemovalEndsInKept(_ state: DoneWorktree.State) {
    #expect(TerminalOpen(doneSession(state), retry: 0) != TerminalOpen(doneSession(.kept), retry: 0))
  }

  /// A new value would read the terminals again and draw them anew.
  @Test func aChangeOfTheReasonDoesNotAskForTheTerminalsAgain() {
    #expect(
      TerminalOpen(doneSession(.kept), retry: 0) == TerminalOpen(doneSession(.kept, reason: Self.reason), retry: 0))
  }

  // MARK: Settings

  static let toggle = "Remove the worktree of a session marked done"

  @Test func theCaptionNamesEachRepositoryThatOverridesTheSetting() {
    let caption = DoneWorktreeSettingText.caption(
      status(["repos": ["PostHog/posthog": ["remove": false], "haacked/switchboard": ["remove": true]]]))

    #expect(caption.contains("PostHog/posthog"), "\(caption)")
    #expect(caption.contains("haacked/switchboard"), "\(caption)")
  }

  /// The two overrides do opposite things, so a list of names alone would mislead.
  @Test func theCaptionTellsAnOverrideThatKeepsFromOneThatRemoves() {
    let keeps = DoneWorktreeSettingText.caption(status(["repos": ["PostHog/posthog": ["remove": false]]]))
    let removes = DoneWorktreeSettingText.caption(status(["repos": ["PostHog/posthog": ["remove": true]]]))

    #expect(keeps.contains("sbd keeps the worktrees of PostHog/posthog."), "\(keeps)")
    #expect(removes.contains("sbd removes the worktrees of PostHog/posthog."), "\(removes)")
  }

  @Test(arguments: [nil, status([:]), status(["remove": false])])
  func theCaptionSaysWhatStaysAndWhereToSetARepository(_ status: DoneWorktreeStatus?) {
    let caption = DoneWorktreeSettingText.caption(status)

    #expect(caption.contains("branch"), "\(caption)")
    #expect(caption.contains("files"), "\(caption)")
    #expect(caption.contains("config.json"), "\(caption)")
  }

  @Test func theCaptionSaysWhySbdKeepsEveryWorktree() throws {
    let unreadable = status(["remove": true, "removed": false])

    #expect(DoneWorktreeSettingText.caption(unreadable).contains(try #require(unreadable.problem)))
  }

  @Test func theCaptionSaysWhySbdRefusedTheRead() {
    let error = "sbd can't read /home/.sb/config.json, so it keeps every session's worktree."

    #expect(DoneWorktreeSettingText.caption(nil, error: error) == error)

    let model = recordingModel().0
    model.doneWorktreesError = error
    #expect(HostedView(GeneralSettings().environmentObject(model)).shows(error))
  }

  /// The checkbox of the setting, which follows its title in the form.
  private func hostedToggle(_ model: BoardModel) -> (isOn: Bool?, isEnabled: Bool?)? {
    let hosted = HostedView(GeneralSettings().environmentObject(model))
    let title = hosted.elements.firstIndex {
      $0.object.value(forKey: "accessibilityValue") as? String == Self.toggle
    }
    guard let title, let box = hosted.elements[title...].first(where: { $0.role == "AXCheckBox" }) else { return nil }
    return (
      (box.object.value(forKey: "accessibilityValue") as? NSNumber)?.boolValue,
      box.object.value(forKey: "accessibilityEnabled") as? Bool
    )
  }

  @Test func theToggleShowsTheSettingAndCanChange() throws {
    let model = recordingModel().0
    model.doneWorktrees = status(["remove": true])

    let toggle = try #require(hostedToggle(model))

    #expect(toggle.isOn == true)
    #expect(toggle.isEnabled == true)
  }

  @Test func theToggleIsOffWhileSbdCantReadTheSection() throws {
    let model = recordingModel().0
    model.doneWorktrees = status(["remove": true, "removed": false])

    let toggle = try #require(hostedToggle(model))
    #expect(toggle.isOn == false)
    #expect(toggle.isEnabled == false)
  }

  @Test func theToggleCantChangeWhileSbdIsOffline() throws {
    let model = recordingModel().0
    model.doneWorktrees = status(["remove": true])
    model.unreachable = "can't reach sbd"

    #expect(try #require(hostedToggle(model)).isEnabled == false)
  }

  @Test func theToggleCantChangeBeforeSbdAnswers() throws {
    #expect(try #require(hostedToggle(recordingModel().0)).isEnabled == false)
  }
}
