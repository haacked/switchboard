import Foundation
import Testing

@testable import SwitchboardCore

/// The `account-moved` fact, and `accountDialogDue`, which decides whether the tick reads a session's pane for
/// Claude Code's account dialog. sbd reads the pane exactly when the current launch follows a move, or resumes a
/// session on a host, claude took no main prompt since, claude reported SessionStart, no account card opened for that
/// launch, and the pane has not shown claude past the dialog.
@Suite struct AccountMoveFacts {
  // MARK: The fact

  @Test func accountMovedRecordsTheAccounts() {
    let move = facts([accountMoved(7)]).accountMove

    #expect(move?.from == movedFrom)
    #expect(move?.to == movedTo)
  }

  @Test func accountMovedRecordsItsTime() {
    #expect(facts([accountMoved(7)]).accountMove?.at == 7)
  }

  @Test func aNewMoveIsNotPrompted() {
    #expect(facts([accountMoved(7)]).accountMove?.prompted == false)
  }

  @Test func aNewMoveHasNoDialogLaunch() {
    #expect(facts([accountMoved(7)]).accountMove?.dialogLaunch == nil)
  }

  @Test func noMoveHasNoFact() {
    #expect(facts([event("resumed", 1)]).accountMove == nil)
  }

  @Test(arguments: ["go on", peerMessage, LoginResume.message])
  func aMainPromptMarksTheMovePrompted(_ prompt: String) {
    let f = facts([accountMoved(0), event("resumed", 1), event("UserPromptSubmit", 2, ["prompt": .string(prompt)])])

    #expect(f.accountMove?.prompted == true)
  }

  @Test func aSubagentsPromptLeavesTheMoveUnprompted() {
    let f = facts([
      accountMoved(0), event("resumed", 1), event("UserPromptSubmit", 2, ["prompt": "look", "agent_id": "a1"]),
    ])

    #expect(f.accountMove?.prompted == false)
  }

  @Test func anAccountDialogRecordsItsLaunch() {
    #expect(facts(accountLaunch()).accountMove?.dialogLaunch == 1)
  }

  @Test func aSecondMoveReplacesTheFirst() {
    let f = facts([
      accountMoved(0), event("resumed", 1), event("UserPromptSubmit", 2, ["prompt": "go"]),
      accountMoved(5, from: movedTo, to: movedFrom),
    ])

    #expect(f.accountMove?.from == movedTo)
    #expect(f.accountMove?.to == movedFrom)
    #expect(f.accountMove?.at == 5)
    #expect(f.accountMove?.prompted == false)
  }

  /// A move changes the account that the session runs under, not the account that owns the conversation. Until
  /// claude takes a prompt under the new account, the conversation still belongs to the account it left first.
  @Test func aSecondMoveBeforeAnyPromptKeepsTheFirstMovesSource() {
    let other = "/accounts/.claude-personal"
    let f = facts([accountMoved(0), accountMoved(5, from: movedTo, to: other)])

    #expect(f.accountMove?.from == movedFrom)
    #expect(f.accountMove?.to == other)
    #expect(f.accountMove?.at == 5)
  }

  /// Copy forks the conversation under the account that the session moved to, with no prompt. The fork belongs
  /// to that account, so the next move leaves it.
  @Test func aMoveAfterACopyLeavesTheAccountThatTheCopyWentTo() {
    let other = "/accounts/.claude-personal"
    let f = facts([
      accountMoved(0), event("resumed", 1), event("SessionStart", 2, ["source": "resume"]),
      event("SessionEnd", 3, ["reason": "resume"]), event("SessionStart", 4, ["source": "fork"]),
      event("stopped", 5), accountMoved(6, from: movedTo, to: other),
    ])

    #expect(f.accountMove?.from == movedTo)
    #expect(f.accountMove?.to == other)
  }

  @Test func aSubagentsForkLeavesTheMoveUnprompted() {
    let f = facts([
      accountMoved(0), event("resumed", 1), event("SessionStart", 2, ["source": "fork", "agent_id": "a1"]),
    ])

    #expect(f.accountMove?.prompted == false)
  }

  @Test(arguments: ["resume", "startup", "clear", "compact"])
  func aSessionStartThatIsNoForkLeavesTheMoveUnprompted(_ source: String) {
    let f = facts([accountMoved(0), event("resumed", 1), event("SessionStart", 2, ["source": .string(source)])])

    #expect(f.accountMove?.prompted == false)
  }

  /// sbd stores the facts in snapshots.
  @Test func theFactSurvivesEncoding() throws {
    let f = facts(accountLaunch())

    let decoded = try JSONCoding.decode(SessionFacts.self, from: try JSONCoding.encode(f))

    #expect(decoded.accountMove == f.accountMove)
  }

  // MARK: When the check is due

  @Test func aSessionThatWasNeverMovedIsNotDue() {
    #expect(
      !facts([event("started", 1, ["prompt": "hello"]), event("SessionStart", 2)]).accountDialogDue(
        passed: nil, onHost: false))
  }

  @Test func emptyFactsAreNotDue() {
    #expect(!SessionFacts().accountDialogDue(passed: nil, onHost: false))
  }

  @Test(arguments: ["started", "resumed"])
  func aLaunchAfterAMoveIsDueOnceClaudeStarts(_ launch: String) {
    #expect(
      facts([accountMoved(0), event(launch, 1, ["prompt": "hello"]), event("SessionStart", 2)])
        .accountDialogDue(passed: nil, onHost: false))
  }

  /// Claude Code draws the account dialog after SessionStart, so the pane can't show it before.
  @Test func aLaunchWhoseClaudeHasNotStartedIsNotDue() {
    #expect(
      !facts([accountMoved(0), event("resumed", 1, ["prompt": "hello"])]).accountDialogDue(passed: nil, onHost: false))
  }

  /// A session that an older sbd resumed can sit at the dialog for hours before the new sbd starts. The new sbd has
  /// seen no pane, so the check is due however long ago claude started.
  @Test func aLaunchStaysDueHoweverLongAgoClaudeStarted() {
    var f = facts([accountMoved(0), event("resumed", 1), event("SessionStart", 2, ["source": "resume"])])
    f.apply(event("job", 2 + 24 * 3_600_000, ["count": 0]))

    #expect(f.accountDialogDue(passed: nil, onHost: false))
  }

  /// A claude that showed no dialog stays unprompted until a message arrives, so the check ends once the pane
  /// shows claude's prompt box.
  @Test func aLaunchWhosePaneShowedClaudePastTheDialogIsNotDue() {
    let f = facts([accountMoved(0), event("resumed", 1), event("SessionStart", 2, ["source": "resume"])])

    #expect(!f.accountDialogDue(passed: 1, onHost: false))
  }

  @Test func anEarlierLaunchThatGotPastTheDialogLeavesThisLaunchDue() {
    let f = facts([
      accountMoved(0), event("resumed", 1), event("SessionStart", 2), event("stopped", 3), event("resumed", 4),
      event("SessionStart", 5),
    ])

    #expect(f.accountDialogDue(passed: 1, onHost: false))
  }

  /// Claude Code can draw the dialog when a message arrives, so a paste makes the launch due again.
  @Test func aPasteAfterClaudeGotPastTheDialogIsDue() {
    let f = facts([
      accountMoved(0), event("resumed", 1), event("SessionStart", 2), event("pasting", 3, ["text": "next"]),
    ])

    #expect(f.accountDialogDue(passed: 1, onHost: false))
  }

  @Test func aLaunchPromptThatClaudeHasNotTakenKeepsTheLaunchDue() {
    let f = facts([accountMoved(0), event("resumed", 1, ["prompt": "hello"]), event("SessionStart", 2)])

    #expect(f.accountDialogDue(passed: 1, onHost: false))
  }

  @Test func aMoveWithoutALaunchIsNotDue() {
    #expect(!facts([accountMoved(0)]).accountDialogDue(passed: nil, onHost: false))
  }

  /// The launch that runs now started before the move, so its claude never saw the moved conversation.
  @Test func aMoveAfterTheLastLaunchIsNotDue() {
    #expect(
      !facts([event("resumed", 1), event("stopped", 2), accountMoved(3)]).accountDialogDue(passed: nil, onHost: false))
  }

  /// sbd records `account-moved` and then `resumed` in the same millisecond when a send moves a stopped session.
  @Test func aLaunchInTheSameMillisecondAsTheMoveIsDue() {
    #expect(
      facts([accountMoved(5), event("resumed", 5, ["prompt": "hello"]), event("SessionStart", 6)])
        .accountDialogDue(passed: nil, onHost: false))
  }

  @Test(arguments: ["go on", peerMessage, LoginResume.message])
  func aMainPromptAfterTheLaunchEndsTheCheck(_ prompt: String) {
    let f = facts([
      accountMoved(0), event("resumed", 1), event("SessionStart", 2),
      event("UserPromptSubmit", 3, ["prompt": .string(prompt)]),
    ])

    #expect(!f.accountDialogDue(passed: nil, onHost: false))
  }

  @Test func aSubagentsPromptLeavesTheCheckDue() {
    let f = facts([
      accountMoved(0), event("resumed", 1), event("SessionStart", 2),
      event("UserPromptSubmit", 3, ["prompt": "look", "agent_id": "a1"]),
    ])

    #expect(f.accountDialogDue(passed: nil, onHost: false))
  }

  @Test func aCardForThisLaunchEndsTheCheck() {
    #expect(!facts(accountLaunch()).accountDialogDue(passed: nil, onHost: false))
  }

  /// One card per launch: a dialog that sbd saw leave does not make the same launch due again.
  @Test(arguments: [false, true])
  func aClosedCardDoesNotMakeItsLaunchDueAgain(_ left: Bool) {
    #expect(!facts(accountLaunch() + [accountClosed(5, left: left)]).accountDialogDue(passed: nil, onHost: false))
  }

  /// After Exit, the next launch of the still-unprompted move shows the dialog again.
  @Test func aLaterLaunchAfterExitIsDue() {
    let f = facts(
      accountLaunch() + [
        accountClosed(5), event("exited", 7), event("resumed", 8, ["prompt": "hello"]), event("SessionStart", 9),
      ])

    #expect(f.accountDialogDue(passed: nil, onHost: false))
  }

  @Test func aLaterLaunchAfterAPromptIsNotDue() {
    let f = facts([
      accountMoved(0), event("resumed", 1), event("UserPromptSubmit", 2, ["prompt": "go"]),
      event("Stop", 3, ["last_assistant_message": "Done: go"]), event("stopped", 4), event("resumed", 5),
      event("SessionStart", 6),
    ])

    #expect(!f.accountDialogDue(passed: nil, onHost: false))
  }

  @Test func aNewMoveAfterAPromptIsDueAtItsLaunch() {
    let f = facts([
      accountMoved(0), event("resumed", 1), event("UserPromptSubmit", 2, ["prompt": "go"]), event("stopped", 3),
      accountMoved(4, from: movedTo, to: movedFrom), event("resumed", 5), event("SessionStart", 6),
    ])

    #expect(f.accountDialogDue(passed: nil, onHost: false))
  }

  // MARK: When the check is due on a host

  static let hostResume = [event("resumed", 1), event("SessionStart", 2, ["source": "resume"])]

  /// sbd never moves a session on a host, so there each resume counts.
  @Test func aResumeWithoutAMoveIsDueOnlyOnAHost() {
    let f = facts(Self.hostResume)

    #expect(f.accountDialogDue(passed: nil, onHost: true))
    #expect(!f.accountDialogDue(passed: nil, onHost: false))
    #expect(!f.accountDialogDue(passed: 1, onHost: true))
  }

  @Test func aHostsResumeIsNotDueBeforeClaudeStarts() {
    #expect(!facts([event("resumed", 1)]).accountDialogDue(passed: nil, onHost: true))
  }

  @Test func aNewConversationOnAHostIsNotDue() {
    #expect(!facts([event("started", 1), event("SessionStart", 2)]).accountDialogDue(passed: nil, onHost: true))
  }

  @Test(arguments: [
    event("UserPromptSubmit", 3, ["prompt": "go"]), event("SessionStart", 3, ["source": "fork"]), accountDialog(),
  ])
  func aPromptAForkAndACardEndTheCheckOnAHost(_ end: Event) {
    let f = facts(Self.hostResume + [end])

    #expect(!f.accountDialogDue(passed: nil, onHost: true))
  }

  @Test func theNextResumeOnAHostIsDueAgain() {
    let f = facts(
      Self.hostResume + [accountDialog(), accountClosed(5), event("resumed", 8), event("SessionStart", 9)])

    #expect(f.accountDialogDue(passed: nil, onHost: true))
  }

  /// The hold would delay every message to a host.
  @Test func aHostsResumeHoldsNoPasteBeforeTheCard() {
    #expect(!facts(Self.hostResume).accountDialogHoldsPaste(passed: nil))
    #expect(facts(Self.hostResume + [accountDialog()]).accountDialogHoldsPaste(passed: nil))
  }

  /// One launch, and what sbd does in it: whether the tick reads the pane for the dialog, and whether a paste goes to a
  /// screen that shows the dialog under an old empty prompt box.
  struct DialogRow: CustomTestStringConvertible, Sendable {
    var testDescription: String
    var events: [Event]
    var onHost = true
    var due: Bool
    var pastesIntoDialog: Bool

    init(_ name: String, _ events: [Event], onHost: Bool = true, due: Bool, pastesIntoDialog: Bool) {
      (testDescription, self.events, self.onHost, self.due, self.pastesIntoDialog) =
        (name, events, onHost, due, pastesIntoDialog)
    }
  }

  static let answered = event("answered", 6, ["card": 5, "behavior": "allow"])
  static let mainPrompt = event("UserPromptSubmit", 7, ["prompt": "go"])
  static let fork = event("SessionStart", 7, ["source": "fork"])
  static let hostCard = hostResume + [accountDialog(from: nil, to: nil)]

  /// On a host, sbd reads the pane until the launch's card opens, and one card opens per launch. A paste stays away
  /// from the dialog until claude takes a prompt or forks, with or without a card. sbd presses Enter on Copy and
  /// doesn't wait for the dialog to leave, so the screen can show it after the card's answer.
  @Test(arguments: [
    DialogRow("a host's resume", hostResume, due: true, pastesIntoDialog: false),
    DialogRow("a host's resume, on this Mac", hostResume, onHost: false, due: false, pastesIntoDialog: true),
    DialogRow("an open card", hostCard, due: false, pastesIntoDialog: false),
    DialogRow("an answered card", hostCard + [answered], due: false, pastesIntoDialog: false),
    DialogRow(
      "a card whose dialog left", hostCard + [accountClosed(5, prompt: nil, left: true)], due: false,
      pastesIntoDialog: false),
    DialogRow(
      "a subagent's prompt after the card",
      hostCard + [answered, event("UserPromptSubmit", 7, ["prompt": "look", "agent_id": "a1"])], due: false,
      pastesIntoDialog: false),
    DialogRow("a prompt", hostResume + [mainPrompt], due: false, pastesIntoDialog: true),
    DialogRow("a fork", hostResume + [fork], due: false, pastesIntoDialog: true),
    DialogRow("a prompt after the card", hostCard + [answered, mainPrompt], due: false, pastesIntoDialog: true),
    DialogRow("a fork after the card", hostCard + [answered, fork], due: false, pastesIntoDialog: true),
    DialogRow(
      "the next resume after an exit at the card",
      hostCard + [accountClosed(5), event("resumed", 8), event("SessionStart", 9, ["source": "resume"])], due: true,
      pastesIntoDialog: false),
    DialogRow(
      "a new conversation after a card",
      hostCard + [accountClosed(5), event("started", 8), event("SessionStart", 9)], due: false,
      pastesIntoDialog: true),
    DialogRow(
      "a new conversation", [event("started", 1), event("SessionStart", 2)], due: false, pastesIntoDialog: true),
    DialogRow(
      "an answered card, on this Mac without a move", hostCard + [answered], onHost: false, due: false,
      pastesIntoDialog: true),
    DialogRow(
      "an answered card after a move, on this Mac", accountLaunch() + [answered], onHost: false, due: false,
      pastesIntoDialog: false),
  ])
  func aLaunchReadsThePaneAndKeepsAPasteFromTheDialog(_ row: DialogRow) throws {
    let f = facts(row.events)
    let screen = try ClaudeScreenAccount.dialogUnderAPromptBox()
    try #require(ClaudeScreen.promptIsEmpty(screen))
    let canShow = f.launchCanShowAccountDialog(onHost: row.onHost)

    #expect(f.accountDialogDue(passed: nil, onHost: row.onHost) == row.due)
    #expect(ClaudeScreen.takesPaste(screen, canShowAccountDialog: canShow) == row.pastesIntoDialog)
  }

  // MARK: When a paste waits for the dialog

  static let bareResume = [accountMoved(0), event("resumed", 1), event("SessionStart", 2, ["source": "resume"])]

  @Test func aSessionThatWasNeverMovedHoldsNoPaste() {
    let f = facts([event("started", 1), event("SessionStart", 2)])

    #expect(!f.accountDialogHoldsPaste(passed: nil))
    #expect(!f.launchFollowsMove)
  }

  /// Claude Code draws the dialog after SessionStart, so the launch holds each paste until its pane showed claude
  /// past the dialog.
  @Test func aLaunchAfterAMoveHoldsAPasteUntilItsPaneShowedClaudePastTheDialog() {
    let f = facts(Self.bareResume)

    #expect(f.launchFollowsMove)
    #expect(f.accountDialogHoldsPaste(passed: nil))
    #expect(!f.accountDialogHoldsPaste(passed: 1))
  }

  @Test func anEarlierLaunchThatGotPastTheDialogDoesNotLetThisLaunchPaste() {
    let f = facts(Self.bareResume + [event("stopped", 3), event("resumed", 4), event("SessionStart", 5)])

    #expect(f.accountDialogHoldsPaste(passed: 1))
  }

  @Test func anOpenCardHoldsAPasteWhateverThePaneShowed() {
    #expect(facts(accountLaunch()).accountDialogHoldsPaste(passed: 1))
  }

  /// The card of this launch closed, by an answer in the terminal or by sbd's own.
  @Test(arguments: [
    accountClosed(5, prompt: nil, left: true), event("answered", 6, ["card": 5, "behavior": "allow"]),
  ])
  func aLaunchWhoseCardClosedHoldsNoPaste(_ close: Event) {
    let f = facts(accountLaunch() + [close])

    #expect(f.accountCard == nil)
    #expect(!f.accountDialogHoldsPaste(passed: nil))
  }

  @Test(arguments: [
    event("UserPromptSubmit", 3, ["prompt": "go"]), event("SessionStart", 3, ["source": "fork"]),
  ])
  func aLaunchWhoseClaudeTookAPromptOrForkedHoldsNoPaste(_ taken: Event) {
    let f = facts(Self.bareResume + [taken])

    #expect(!f.launchFollowsMove)
    #expect(!f.accountDialogHoldsPaste(passed: nil))
  }

  @Test func aLaunchBeforeTheMoveHoldsNoPaste() {
    let f = facts([event("resumed", 1), event("SessionStart", 2), accountMoved(3)])

    #expect(!f.accountDialogHoldsPaste(passed: nil))
  }
}

/// The Inbox item of an account card.
@Suite struct AccountCardItem {
  static let limitMessage = "You've hit your weekly limit · resets Dec 13 at 7pm (UTC)"

  func item(_ card: Card = accountCard()) -> TriageItem { Triage.cardItem(card) }

  /// A card whose dialog showed a menu that sbd did not read.
  func cardWithoutAMenu() -> Card { accountCard(items: []) }

  func limitCard(account: String? = movedFrom, message: String? = Self.limitMessage) -> Card {
    facts([accountMoved(0), event("resumed", 1), accountDialog(limitAccount: account, limitMessage: message)])
      .cards[0]
  }

  @Test func theTitleAsksWhichAccountContinues() {
    #expect(item().title == "Choose which account continues the session")
  }

  @Test func theItemIsACardsApproval() {
    let item = item()

    #expect(item.kind == .approval)
    #expect(item.source == .card)
  }

  @Test func aDialogWithCopyOffersCopyThenExit() {
    let item = item()

    #expect(item.options.map(\.label) == ["Copy and continue", "Exit"])
    #expect(item.options.map(\.action) == [.allow, .deny])
    #expect(item.options.map(\.recommended) == [true, false])
  }

  /// sbd presses Enter only in the menu that it reads, so a card with any other menu offers neither Copy nor
  /// Exit, and no offered answer can fail on the menu.
  @Test(arguments: [
    [], ["Exit Claude Code", "Change login"],
    ["Exit Claude Code", "Change login", "Copy to other@example.com and continue"],
    ["Exit Claude Code", "Change login", "Continue, and don't ask again for user@example.com"],
    ["Exit Claude Code", "Change login", "Copy to user@example.com and", "continue"],
    ["Change login", "Exit Claude Code", "Copy to user@example.com and continue"],
    ["Exit Claude Code", "Copy to user@example.com and continue"],
  ])
  func aCardWithAnotherMenuOffersNoOption(_ items: [String]) {
    let item = item(accountCard(items: items))

    #expect(item.options.isEmpty)
    #expect(item.summary.contains("Answer it in the terminal"))
    #expect(!item.summary.contains("Exit stops"))
  }

  @Test func theSummaryNamesTheAccountsOfTheMove() {
    let summary = item().summary

    #expect(summary.contains(TurnFailure.accountName(movedFrom)))
    #expect(summary.contains(TurnFailure.accountName(movedTo)))
  }

  /// sbd moves no session on a host, so a card there holds no `from` and no `to`.
  @Test func theSummaryOfACardWithoutAMoveSaysThatClaudeRunsAsTheLogin() throws {
    let card = try #require(
      facts([event("resumed", 1), event("SessionStart", 2), accountDialog(from: nil, to: nil)]).cards.first)

    let summary = item(card).summary

    #expect(summary.contains("It started under another account. Claude runs as"))
    #expect(!summary.contains("Switchboard moved it"))
  }

  @Test func theSummaryQuotesTheLoginInACodeSpan() {
    #expect(item().summary.contains(Triage.codeSpan(capturedAccountLogin)))
  }

  @Test(arguments: [true, false])
  func theSummarySendsTheUserToTheTerminal(_ copy: Bool) {
    let summary = item(copy ? accountCard() : cardWithoutAMenu()).summary

    #expect(summary.contains("Change login") == copy)
    #expect(summary.contains("terminal"))
  }

  @Test func theSummarySaysExitKeepsTheMessageForTheNextStart() {
    #expect(item().summary.contains("next start"))
  }

  /// A launch without a prompt gives Exit no message to keep.
  @Test func theSummaryOfALaunchWithoutAPromptPromisesNoKeptMessage() throws {
    let card = try #require(facts(accountLaunch(prompt: nil)).cards.first)

    let summary = item(card).summary

    #expect(summary.contains("Exit stops claude."))
    #expect(!summary.contains("keeps your message"))
  }

  @Test func theSummarySaysTheLastTurnStoppedOnTheLimit() {
    let summary = item(limitCard()).summary

    #expect(summary.contains("usage limit"))
    #expect(summary.contains(TurnFailure.accountName(movedFrom)))
  }

  @Test func theSummaryQuotesTheLimitMessage() {
    #expect(item(limitCard()).summary.contains("weekly limit"))
  }

  @Test func aCardWithoutALimitSaysNothingOfALimit() {
    #expect(!item().summary.contains("usage limit"))
  }

  @Test func anAccountCardBlocksTheSession() {
    #expect(Triage.hasBlockingPrompt(cards: [accountCard()], openPrompt: false))
  }

  /// The usage limit that stopped the last turn is still open, and the card's reason decides the item.
  @Test func theCardOutranksAnOpenUsageLimit() throws {
    let f = facts([
      event("SessionStart", 0), event("UserPromptSubmit", 1, ["prompt": "go"]),
      event(
        "StopFailure", 2,
        ["error": "rate_limit", "last_assistant_message": .string(Self.limitMessage), "account": .string(movedFrom)]),
      event("stopped", 3), accountMoved(4), event("resumed", 5), event("SessionStart", 6, ["source": "resume"]),
      accountDialog(t: 7, launch: 5, limitAccount: movedFrom, limitMessage: Self.limitMessage),
    ])
    try #require(f.turnFailure != nil)

    let verdict = Attention.evaluate(session(), f, now: 8)

    #expect(verdict == Verdict(state: .needsYou, reason: AccountCards.reason))
  }

  @Test func theSessionsItemIsTheCardsItem() throws {
    let f = facts(accountLaunch())
    let verdict = Attention.evaluate(session(), f, now: 4)

    let built = try #require(Triage.item(f, verdict, kind: .work))

    #expect(built.source == .card)
    #expect(built.options.map(\.label) == ["Copy and continue", "Exit"])
  }
}

/// `StartupDialogWatch`, which decides when a startup card's dialog has left the screen.
@Suite struct StartupDialogWatchChecks {
  /// What each check in turn returns, for checks of (card, shown).
  func checks(_ checks: [(Int64, Bool)]) -> [Bool] {
    var watch = StartupDialogWatch()
    return checks.map { watch.check(card: $0.0, shown: $0.1) }
  }

  @Test func aShownDialogStays() {
    #expect(checks([(5, true), (5, true)]) == [false, false])
  }

  @Test func oneMissStays() {
    #expect(checks([(5, true), (5, false)]) == [false, false])
  }

  @Test func theSecondMissInARowLeaves() {
    #expect(checks([(5, true), (5, false), (5, false)]) == [false, false, true])
  }

  /// A redraw, such as when a terminal attaches and resizes the pane, can show the prompt box for one check.
  @Test func aSightingBetweenTwoMissesIsARedraw() {
    #expect(checks([(5, false), (5, true), (5, false)]) == [false, false, false])
  }

  @Test func aMissOnAnEarlierCardDoesNotCountForALaterOne() {
    #expect(checks([(5, false), (8, false), (8, false)]) == [false, false, true])
  }
}

@Suite struct AccountDialogPassedChecks {
  func passed(_ checks: [(Int64, Bool)]) -> Int64? {
    var watch = AccountDialogPassed()
    for (launch, box) in checks { watch.check(launch: launch, promptBox: box) }
    return watch.passed
  }

  @Test func noCheckHasPassedNoLaunch() {
    #expect(AccountDialogPassed().passed == nil)
  }

  /// claude can draw its prompt box before it draws the dialog over it.
  @Test func onePromptBoxIsNotEnough() {
    #expect(passed([(1, true)]) == nil)
  }

  @Test func twoPromptBoxesInARowPassTheLaunch() {
    #expect(passed([(1, true), (1, true)]) == 1)
  }

  @Test func aCheckWithoutAPromptBoxStartsTheCountAgain() {
    #expect(passed([(1, true), (1, false), (1, true)]) == nil)
  }

  @Test func aLaterCheckWithoutAPromptBoxUndoesThePass() {
    #expect(passed([(1, true), (1, true), (1, false)]) == nil)
  }

  @Test func aSightingOnAnEarlierLaunchDoesNotCountForALaterOne() {
    #expect(passed([(1, true), (4, true)]) == nil)
  }

  @Test func aNewLaunchDropsTheEarlierPass() {
    #expect(passed([(1, true), (1, true), (4, false)]) == nil)
  }
}
