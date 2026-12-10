import Foundation
import Testing

@testable import SwitchboardCore

/// The `account-moved` fact, and `accountDialogDue`, which decides whether the tick reads a session's pane for
/// Claude Code's account dialog. sbd reads the pane exactly when the current launch follows a move that claude took
/// no main prompt after, claude reported SessionStart less than a window ago, and no account card opened for that
/// launch.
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

  /// sbd stores the facts in snapshots.
  @Test func theFactSurvivesEncoding() throws {
    let f = facts(accountLaunch())

    let decoded = try JSONCoding.decode(SessionFacts.self, from: try JSONCoding.encode(f))

    #expect(decoded.accountMove == f.accountMove)
  }

  // MARK: When the check is due

  @Test func aSessionThatWasNeverMovedIsNotDue() {
    #expect(!facts([event("started", 1, ["prompt": "hello"]), event("SessionStart", 2)]).accountDialogDue(at: 10))
  }

  @Test func emptyFactsAreNotDue() {
    #expect(!SessionFacts().accountDialogDue(at: 10))
  }

  @Test(arguments: ["started", "resumed"])
  func aLaunchAfterAMoveIsDueOnceClaudeStarts(_ launch: String) {
    #expect(
      facts([accountMoved(0), event(launch, 1, ["prompt": "hello"]), event("SessionStart", 2)]).accountDialogDue(at: 10)
    )
  }

  /// Claude Code draws the account dialog after SessionStart, so the pane can't show it before.
  @Test func aLaunchWhoseClaudeHasNotStartedIsNotDue() {
    #expect(!facts([accountMoved(0), event("resumed", 1, ["prompt": "hello"])]).accountDialogDue(at: 10))
  }

  /// A claude that showed no dialog stays unprompted until a message arrives, so the check ends after a window.
  @Test func theCheckEndsAWindowAfterSessionStart() {
    let f = facts([accountMoved(0), event("resumed", 1), event("SessionStart", 2, ["source": "resume"])])

    #expect(f.accountDialogDue(at: 2 + SessionFacts.accountDialogWindowMs - 1))
    #expect(!f.accountDialogDue(at: 2 + SessionFacts.accountDialogWindowMs))
  }

  @Test func aMoveWithoutALaunchIsNotDue() {
    #expect(!facts([accountMoved(0)]).accountDialogDue(at: 10))
  }

  /// The launch that runs now started before the move, so its claude never saw the moved conversation.
  @Test func aMoveAfterTheLastLaunchIsNotDue() {
    #expect(!facts([event("resumed", 1), event("stopped", 2), accountMoved(3)]).accountDialogDue(at: 10))
  }

  /// sbd records `account-moved` and then `resumed` in the same millisecond when a send moves a stopped session.
  @Test func aLaunchInTheSameMillisecondAsTheMoveIsDue() {
    #expect(
      facts([accountMoved(5), event("resumed", 5, ["prompt": "hello"]), event("SessionStart", 6)]).accountDialogDue(
        at: 10))
  }

  @Test(arguments: ["go on", peerMessage, LoginResume.message])
  func aMainPromptAfterTheLaunchEndsTheCheck(_ prompt: String) {
    let f = facts([
      accountMoved(0), event("resumed", 1), event("SessionStart", 2),
      event("UserPromptSubmit", 3, ["prompt": .string(prompt)]),
    ])

    #expect(!f.accountDialogDue(at: 10))
  }

  @Test func aSubagentsPromptLeavesTheCheckDue() {
    let f = facts([
      accountMoved(0), event("resumed", 1), event("SessionStart", 2),
      event("UserPromptSubmit", 3, ["prompt": "look", "agent_id": "a1"]),
    ])

    #expect(f.accountDialogDue(at: 10))
  }

  @Test func aCardForThisLaunchEndsTheCheck() {
    #expect(!facts(accountLaunch()).accountDialogDue(at: 10))
  }

  /// One card per launch: a dialog that sbd saw leave does not make the same launch due again.
  @Test(arguments: [false, true])
  func aClosedCardDoesNotMakeItsLaunchDueAgain(_ left: Bool) {
    #expect(!facts(accountLaunch() + [accountClosed(5, left: left)]).accountDialogDue(at: 10))
  }

  /// After Exit, the next launch of the still-unprompted move shows the dialog again.
  @Test func aLaterLaunchAfterExitIsDue() {
    let f = facts(
      accountLaunch() + [
        accountClosed(5), event("exited", 7), event("resumed", 8, ["prompt": "hello"]), event("SessionStart", 9),
      ])

    #expect(f.accountDialogDue(at: 10))
  }

  @Test func aLaterLaunchAfterAPromptIsNotDue() {
    let f = facts([
      accountMoved(0), event("resumed", 1), event("UserPromptSubmit", 2, ["prompt": "go"]),
      event("Stop", 3, ["last_assistant_message": "Done: go"]), event("stopped", 4), event("resumed", 5),
      event("SessionStart", 6),
    ])

    #expect(!f.accountDialogDue(at: 10))
  }

  @Test func aNewMoveAfterAPromptIsDueAtItsLaunch() {
    let f = facts([
      accountMoved(0), event("resumed", 1), event("UserPromptSubmit", 2, ["prompt": "go"]), event("stopped", 3),
      accountMoved(4, from: movedTo, to: movedFrom), event("resumed", 5), event("SessionStart", 6),
    ])

    #expect(f.accountDialogDue(at: 10))
  }
}

/// The Inbox item of an account card.
@Suite struct AccountCardItem {
  static let limitMessage = "You've hit your weekly limit · resets Dec 13 at 7pm (UTC)"

  func item(_ card: Card = accountCard()) -> TriageItem { Triage.cardItem(card) }

  /// A card whose dialog lists no Copy item for its login.
  func cardWithoutCopy() -> Card { accountCard(items: ["Exit Claude Code", "Change login"]) }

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

  /// sbd never picks Change login or an item that saves a setting, so a dialog without the Copy item offers Exit
  /// alone.
  @Test func aDialogWithoutCopyOffersOnlyExit() {
    let item = item(cardWithoutCopy())

    #expect(item.options.map(\.label) == ["Exit"])
    #expect(item.options.map(\.action) == [.deny])
  }

  @Test(arguments: [
    ["Exit Claude Code", "Change login", "Copy to other@example.com and continue"],
    ["Exit Claude Code", "Change login", "Continue, and don't ask again for user@example.com"],
    ["Exit Claude Code", "Change login", "Copy to user@example.com and", "continue"],
  ])
  func aDialogWithoutTheExactCopyItemOffersNoAllow(_ items: [String]) {
    #expect(!item(accountCard(items: items)).options.contains { $0.action == .allow })
  }

  @Test func theSummaryNamesTheAccountsOfTheMove() {
    let summary = item().summary

    #expect(summary.contains(TurnFailure.accountName(movedFrom)))
    #expect(summary.contains(TurnFailure.accountName(movedTo)))
  }

  @Test func theSummaryQuotesTheLoginInACodeSpan() {
    #expect(item().summary.contains(Triage.codeSpan(capturedAccountLogin)))
  }

  @Test(arguments: [true, false])
  func theSummarySaysToPickChangeLoginInTheTerminal(_ copy: Bool) {
    let summary = item(copy ? accountCard() : cardWithoutCopy()).summary

    #expect(summary.contains("Change login"))
    #expect(summary.contains("terminal"))
  }

  @Test func theSummarySaysExitKeepsTheMessageForTheNextStart() {
    #expect(item().summary.contains("next start"))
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

/// `AccountDialogWatch`, which decides when an account card's dialog has left the screen.
@Suite struct AccountDialogWatchChecks {
  /// What each check in turn returns, for checks of (card, shown).
  func checks(_ checks: [(Int64, Bool)]) -> [Bool] {
    var watch = AccountDialogWatch()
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

  /// A redraw, such as when a terminal attaches and resizes the pane, can hide the dialog for one check.
  @Test func aSightingBetweenTwoMissesIsARedraw() {
    #expect(checks([(5, false), (5, true), (5, false)]) == [false, false, false])
  }

  @Test func aMissOnAnEarlierCardDoesNotCountForALaterOne() {
    #expect(checks([(5, false), (8, false), (8, false)]) == [false, false, true])
  }
}
