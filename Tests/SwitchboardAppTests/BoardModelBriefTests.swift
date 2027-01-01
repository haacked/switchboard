import SwitchboardCore
import Testing

@testable import SwitchboardApp

private func withPR(_ s: SessionSummary) -> SessionSummary {
  var s = s
  s.pr = PRSummary(
    PullRequest(id: "PR_\(s.id)", number: 42, url: "https://github.com/acme/shop/pull/42", repo: "acme/shop"))
  return s
}

/// A session in the Inbox. The Inbox shows its summary, which opens no terminal, until the Terminal toggle is on.
private func inboxSession(_ id: String) -> SessionSummary { withPR(needsItem(id)) }

/// A session with terminals. Its view also sends `open` when it is selected.
private func terminalSession(_ id: String) -> SessionSummary {
  var s = withPR(needsItem(id, state: .working))
  s.triage = nil
  return s
}

/// A session whose worktree the cleanup removed. Its view has no terminals, so it sends no `open`.
private func cleanedSession(_ id: String) -> SessionSummary {
  var s = terminalSession(id)
  s.cleanup = CleanupStatus(state: .removed)
  return s
}

/// A model in the active app with its main window open. It records every request, also those that applying `list`
/// sends.
@MainActor
private func lookingModel(_ list: [SessionSummary]) -> (BoardModel, SentRequests) {
  let (model, sent) = recordingModel()
  model.isAppActive = { true }
  model.showsMainWindow = { true }
  model.apply(.success(list), followups: nil)
  return (model, sent)
}

extension SentRequests {
  fileprivate func briefs(of id: String) -> Int {
    value.count(where: { $0.op == "brief" && $0.args["session"]?.string == id })
  }

  /// Waits until sbd has got `count` `brief` requests for the session.
  @MainActor fileprivate func waitForBrief(of id: String, count: Int = 1) async {
    await settle { self.briefs(of: id) >= count }
  }
}

/// Waits longer than `TerminalConnection.stoppedRest`, in case the model also waits for the selection to rest.
@MainActor
private func rest() async { try? await Task.sleep(for: .seconds(1)) }

/// A `brief` request tells sbd that the user is looking at a session. The model sends one per look, also when the
/// session's view sends `open`.
///
/// A test that expects no request rests on the session, then selects another one and waits for that one's request. The
/// model sends in order, so an unexpected request would arrive first.
@MainActor
@Suite struct BoardModelBriefTests {
  @Test func selectingASessionWithoutTerminalsSendsOneBriefThatNamesOnlyTheSession() async throws {
    let (model, sent) = lookingModel([cleanedSession("a"), cleanedSession("b")])

    model.selection = "a"
    await sent.waitForBrief(of: "a")

    let request = try #require(sent.value.first { $0.op == "brief" && $0.args["session"] == "a" })
    #expect(request.args == ["session": "a"])
    #expect(sent.briefs(of: "a") == 1)
    #expect(sent.briefs(of: "b") == 0)
  }

  @Test func movingToAnInboxItemsSummarySendsOneBrief() async {
    let (model, sent) = lookingModel([inboxSession("a"), inboxSession("b")])

    model.inboxFocus = "b"
    await sent.waitForBrief(of: "b")

    #expect(sent.briefs(of: "b") == 1)
  }

  @Test func refreshesOfASelectedSessionSendNoOtherBrief() async throws {
    let a = cleanedSession("a")
    let b = cleanedSession("b")
    let (model, sent) = lookingModel([a, b])
    model.selection = "a"
    await sent.waitForBrief(of: "a")

    try applyRefreshes(of: a, beside: b, to: model)
    model.selection = "b"
    await sent.waitForBrief(of: "b")

    #expect(sent.briefs(of: "a") == 1)
    #expect(sent.briefs(of: "b") == 1)
  }

  @Test func refreshesOfTheCurrentInboxItemSendNoOtherBrief() async throws {
    let a = inboxSession("a")
    let b = inboxSession("b")
    let c = cleanedSession("c")
    let (model, sent) = lookingModel([a, b, c])
    model.inboxFocus = "b"
    await sent.waitForBrief(of: "b")

    try applyRefreshes(of: b, beside: a, c, to: model)
    model.selection = "c"
    await sent.waitForBrief(of: "c")

    #expect(sent.briefs(of: "b") == 1)
    #expect(sent.briefs(of: "c") == 1)
  }

  @Test func selectingASessionAgainAfterAnotherSendsAnotherBrief() async {
    let (model, sent) = lookingModel([cleanedSession("a"), cleanedSession("b")])

    model.selection = "a"
    await sent.waitForBrief(of: "a")
    model.selection = "b"
    await sent.waitForBrief(of: "b")
    model.selection = "a"
    await sent.waitForBrief(of: "a", count: 2)

    #expect(sent.briefs(of: "a") == 2)
    #expect(sent.briefs(of: "b") == 1)
  }

  @Test func selectingASessionWithTerminalsSendsOneBrief() async {
    let (model, sent) = lookingModel([terminalSession("t"), cleanedSession("a")])

    model.selection = "t"
    await sent.waitForBrief(of: "t")
    await rest()
    model.selection = "a"
    await sent.waitForBrief(of: "a")

    #expect(sent.briefs(of: "t") == 1)
    #expect(sent.briefs(of: "a") == 1)
  }

  @Test func anInboxItemThatShowsItsTerminalSendsOneBrief() async {
    let b = inboxSession("b")
    let (model, sent) = lookingModel([inboxSession("a"), b, cleanedSession("c")])
    model.showingTerminal = true
    #expect(TriageDetail.pane(for: b, showingTerminal: model.showingTerminal) == .terminal)

    model.inboxFocus = "b"
    await sent.waitForBrief(of: "b")
    await rest()
    model.selection = "c"
    await sent.waitForBrief(of: "c")

    #expect(sent.briefs(of: "b") == 1)
    #expect(sent.briefs(of: "c") == 1)
  }

  /// `open` starts a stopped claude, and `ack` and `chat-read` mark things as seen.
  @Test func lookingAtASessionSendsNothingButBriefs() async {
    let (model, sent) = lookingModel([inboxSession("a"), inboxSession("b"), cleanedSession("c")])

    model.inboxFocus = "b"
    await sent.waitForBrief(of: "b")
    model.selection = "c"
    await sent.waitForBrief(of: "c")

    #expect(Set(sent.ops) == ["brief"])
  }

  /// The Inbox shows its first item without a click.
  @Test func theFirstInboxItemSendsOneBrief() async {
    let (_, sent) = lookingModel([inboxSession("a")])

    await sent.waitForBrief(of: "a")

    #expect(sent.briefs(of: "a") == 1)
  }

  @Test(arguments: SessionKind.allCases.filter { $0 != .work })
  func aSessionThatIsNotWorkSendsNoBrief(_ kind: SessionKind) async {
    var other = cleanedSession("m")
    other.kind = kind
    let (model, sent) = lookingModel([other, cleanedSession("a")])

    model.selection = "m"
    await rest()
    model.selection = "a"
    await sent.waitForBrief(of: "a")

    #expect(sent.briefs(of: "m") == 0)
    #expect(sent.briefs(of: "a") == 1)
  }

  /// A docket row runs no claude and has no PR of its own.
  @Test func aDocketRowSendsNoBrief() async {
    let (model, sent) = lookingModel([docketSession("m"), cleanedSession("a")])

    model.selection = "m"
    await rest()
    model.selection = "a"
    await sent.waitForBrief(of: "a")

    #expect(sent.briefs(of: "m") == 0)
    #expect(sent.briefs(of: "a") == 1)
  }

  /// The detail pane shows the multi-selection, although "a" stays the selected session.
  @Test func aSelectionOfTwoSessionsSendsNoBrief() async throws {
    let (model, sent) = lookingModel([cleanedSession("a"), cleanedSession("b"), cleanedSession("c")])

    model.selection = "a"
    model.selection(in: .sessions).wrappedValue = ["a", "b"]
    try #require(model.showsMultiSelectionPane)
    await rest()
    model.selection(in: .sessions).wrappedValue = ["c"]
    await sent.waitForBrief(of: "c")

    #expect(sent.briefs(of: "a") == 0)
    #expect(sent.briefs(of: "b") == 0)
  }

  @Test(arguments: [(false, true), (true, false)])
  func aHiddenAppSendsOneBriefOnceItIsInFront(_ active: Bool, _ window: Bool) async {
    let (model, sent) = recordingModel()
    (model.isAppActive, model.showsMainWindow) = ({ active }, { window })
    model.apply(.success([cleanedSession("a")]), followups: nil)
    model.selection = "a"
    model.noteFront()
    await rest()
    #expect(sent.briefs(of: "a") == 0)

    (model.isAppActive, model.showsMainWindow) = ({ true }, { true })
    model.noteFront()
    await sent.waitForBrief(of: "a")
    model.noteFront()
    await rest()

    #expect(sent.briefs(of: "a") == 1)
  }

  /// The app can go to the background between the selection and the end of its rest.
  @Test func anAppThatLeavesTheFrontDuringTheRestSendsNoBrief() async {
    let (model, sent) = lookingModel([cleanedSession("a")])

    model.selection = "a"
    model.isAppActive = { false }
    await rest()

    #expect(sent.briefs(of: "a") == 0)
  }

  /// Moving through the sidebar passes sessions.
  @Test func aSessionThatTheSelectionPassesSendsNoBrief() async {
    let (model, sent) = lookingModel([cleanedSession("a"), cleanedSession("b")])

    model.selection = "a"
    model.selection = "b"
    await sent.waitForBrief(of: "b")

    #expect(sent.briefs(of: "a") == 0)
  }

  /// Hiding the terminal is not another look.
  @Test func hidingTheTerminalOfAnInboxItemSendsNoOtherBrief() async {
    let (model, sent) = lookingModel([inboxSession("a"), cleanedSession("c")])
    model.showingTerminal = true
    await sent.waitForBrief(of: "a")

    model.showingTerminal = false
    await rest()
    model.selection = "c"
    await sent.waitForBrief(of: "c")

    #expect(sent.briefs(of: "a") == 1)
  }

  /// The view sends `open` only when it appears, so nothing else tells sbd that the user came back.
  @Test(arguments: [true, false])
  func comingBackToTheAppOnATerminalSendsAnotherBrief(_ selected: Bool) async {
    let (model, sent) = lookingModel([selected ? terminalSession("t") : inboxSession("t")])
    if selected { model.selection = "t" } else { model.showingTerminal = true }
    await sent.waitForBrief(of: "t")
    await rest()
    #expect(sent.briefs(of: "t") == 1)

    model.isAppActive = { false }
    model.noteFront()
    model.isAppActive = { true }
    model.noteFront()
    await sent.waitForBrief(of: "t", count: 2)
    model.noteFront()
    await rest()

    #expect(sent.briefs(of: "t") == 2)
  }

  /// The view sends its `open` while the app is in the background, and sends no other one when the user comes back.
  @Test func comingBackToATerminalThatAppearedInTheBackgroundSendsOneBrief() async {
    let (model, sent) = lookingModel([])
    model.isAppActive = { false }
    model.noteFront()
    model.apply(.success([terminalSession("t")]), followups: nil)
    model.selection = "t"
    await rest()
    #expect(sent.briefs(of: "t") == 0)

    model.isAppActive = { true }
    model.noteFront()
    await sent.waitForBrief(of: "t")
    model.noteFront()
    await rest()

    #expect(sent.briefs(of: "t") == 1)
  }

  /// `recordingModel` starts no poll, so only the request's own refresh would read the follow-ups.
  @Test func aBriefStartsNoFullRefresh() async {
    let (model, sent) = lookingModel([cleanedSession("a")])

    model.selection = "a"
    await sent.waitForBrief(of: "a")
    await rest()

    #expect(model.followupsRead == .distantPast)
  }

  @Test func selectingATerminalAgainSendsAnotherBrief() async {
    let (model, sent) = lookingModel([terminalSession("t"), cleanedSession("a")])
    model.selection = "t"
    await sent.waitForBrief(of: "t")
    model.selection = "a"
    await sent.waitForBrief(of: "a")

    model.selection = "t"
    await sent.waitForBrief(of: "t", count: 2)
    await rest()

    #expect(sent.briefs(of: "t") == 2)
  }

  /// Cleanup removed the worktree, so the Terminal toggle shows a view without terminals.
  @Test func aCleanedInboxItemWithTheTerminalOnSendsOneBrief() async {
    var a = inboxSession("a")
    a.cleanup = CleanupStatus(state: .removed)
    let (model, sent) = lookingModel([])
    model.showingTerminal = true
    model.apply(.success([a]), followups: nil)

    await sent.waitForBrief(of: "a")

    #expect(sent.briefs(of: "a") == 1)
  }

  @Test func aRefusedBriefShowsNoErrorBanner() async {
    let (model, sent) = recordingModel { op, _ in op == "brief" ? "no such session" : nil }
    (model.isAppActive, model.showsMainWindow) = ({ true }, { true })
    model.apply(.success([cleanedSession("a")]), followups: nil)

    model.selection = "a"
    await sent.waitForBrief(of: "a")
    await rest()

    #expect(model.actionError == nil)
    #expect(sent.briefs(of: "a") == 1)
  }

  /// Applies `s` unchanged, then with another activity time, then with a new brief.
  private func applyRefreshes(of s: SessionSummary, beside others: SessionSummary..., to model: BoardModel) throws {
    var active = s
    active.lastActivity += 1_000
    var briefed = active
    let brief: JSON = ["goal": "Coupons expire.", "breaks": [], "unchecked": [], "outOfDate": false]
    briefed.prBrief = Box(try JSONCoding.convert(brief, to: PRBriefSummary.self))
    for version in [s, active, briefed] { model.apply(.success([version] + others), followups: nil) }
  }
}
