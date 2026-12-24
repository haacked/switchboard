import Foundation
import Testing

@testable import SwitchboardCore

private let ownRepo = "PostHog/posthog"
private let reviewAndConflict = ["review required", "conflicts with master"]
private let reviewAndConflictCaution = "#144914: review required, conflicts with master"

private func known(
  _ number: Int = 144914, repo: String = ownRepo, blockers: [String] = reviewAndConflict, owner: String? = nil
) -> PRCrossCheck.KnownPR {
  PRCrossCheck.KnownPR(repo: repo, number: number, blockers: blockers, owner: owner)
}

private func choice(
  _ label: String, message: String? = nil, action: TriageAction = .send, recommended: Bool = true
) -> TriageOption {
  TriageOption(label: label, action: action, message: message, recommended: recommended)
}

private func cautioned(_ label: String, recommended: Bool = true, caution: String = "draft") -> TriageOption {
  var option = choice(label, recommended: recommended)
  option.caution = caution
  return option
}

private func crossItem(
  title: String = "Pick what to do next", options: [TriageOption] = [], callouts: [Callout] = [],
  decisions: [PendingDecision] = [], source: TriageSource = .summary
) -> TriageItem {
  TriageItem(
    title: title, kind: .decision, summary: "The session asks what to do next.", options: options,
    callouts: callouts, decisions: decisions, source: source)
}

/// The item after the check. The lookup answers only for a PR in `others`, matching its repo without regard to case.
private func checked(
  _ item: TriageItem, repo: String? = ownRepo, own: PRCrossCheck.KnownPR? = nil, others: [PRCrossCheck.KnownPR] = []
) -> TriageItem {
  var item = item
  var list: DecisionList?
  PRCrossCheck.apply(to: &item, list: &list, repo: repo, own: own) { r, n in
    others.first { $0.repo.lowercased() == r.lowercased() && $0.number == n }
  }
  return item
}

private func mergeDecision(_ question: String, options: [PendingDecision.Option]) -> PendingDecision {
  PendingDecision(number: 1, header: "Merge", question: question, options: options)
}

@Suite struct PRCrossCheckSources {
  @Test(arguments: [TriageSource.summary, .fallback, .session])
  func aCheckedSourceDemotesAnOptionThatMergesABlockedPR(source: TriageSource) {
    let item = crossItem(options: [choice("Merge #144914")], source: source)

    let result = checked(item, others: [known()])

    #expect(result.options[0].recommended == false)
    #expect(result.options[0].caution == reviewAndConflictCaution)
  }

  @Test(arguments: [TriageSource.rule, .card, .report])
  func anUncheckedSourceLeavesTheItemUntouched(source: TriageSource) {
    let item = crossItem(
      title: "Enqueue #144914?", options: [choice("Merge #144914")],
      decisions: [mergeDecision("Merge #144914?", options: [.init(label: "Yes", recommended: true)])], source: source)

    let result = checked(item, own: known(), others: [known()])

    #expect(result == item)
  }
}

@Suite struct PRCrossCheckMergeVerbs {
  @Test(arguments: [
    "Merge #144914", "merge #144914", "MERGE #144914", "Merging #144914 now", "Enqueue #144914", "Enqueue it: #144914",
    "Queue #144914", "Land #144914", "Ship #144914", "SHIP #144914", "Go ahead and merge #144914",
  ])
  func aLabelWithAMergeVerbAndABlockedPRIsDemoted(label: String) {
    let item = crossItem(options: [choice(label)])

    let result = checked(item, others: [known()])

    #expect(result.options[0].recommended == false)
    #expect(result.options[0].caution == reviewAndConflictCaution)
  }

  @Test func aMessageWithAMergeVerbAndABlockedPRIsDemoted() {
    let item = crossItem(options: [choice("Yes", message: "Enqueue #144914.")])

    let result = checked(item, others: [known()])

    #expect(result.options[0].recommended == false)
    #expect(result.options[0].caution == reviewAndConflictCaution)
  }

  @Test func aLabelAndAMessageThatSayTheSameThingGiveTheSameCautionAndCallout() {
    let inLabel = checked(crossItem(options: [choice("Merge #144914.")]), others: [known()])
    let inMessage = checked(crossItem(options: [choice("Yes", message: "Merge #144914.")]), others: [known()])

    #expect(inLabel.options[0].caution == inMessage.options[0].caution)
    #expect(inLabel.options[0].recommended == inMessage.options[0].recommended)
    #expect(inLabel.callouts == inMessage.callouts)
  }

  @Test func anOptionThatNamesABlockedPRWithoutAMergeVerbIsUntouched() {
    let item = crossItem(options: [choice("Review #144914")])

    let result = checked(item, others: [known()])

    #expect(result == item)
  }

  @Test func aWordThatOnlyContainsAMergeVerbIsNotOne() {
    let item = crossItem(options: [choice("Read the emergency notes on #144914")])

    let result = checked(item, others: [known()])

    #expect(result == item)
  }
}

@Suite struct PRCrossCheckReferences {
  @Test(arguments: [
    "Merge #144914", "Merge #144914.", "Merge #144914?", "Merge (#144914)", "Merge PostHog/posthog#144914",
    "Merge PostHog/posthog#144914.", "Merge https://github.com/PostHog/posthog/pull/144914",
    "Merge https://github.com/PostHog/posthog/pull/144914.",
  ])
  func eachWayOfWritingTheRepoPRResolvesIt(label: String) {
    let item = crossItem(options: [choice(label)])

    let result = checked(item, others: [known()])

    #expect(result.options[0].caution == reviewAndConflictCaution)
  }

  @Test(arguments: [
    "Merge other/repo#7", "Merge other/repo#7.", "Merge https://github.com/other/repo/pull/7",
    "Merge https://github.com/other/repo/pull/7.",
  ])
  func aRefToAnotherRepoResolvesInThatRepo(label: String) {
    let item = crossItem(options: [choice(label)])
    let readyHere = known(7, blockers: [])
    let blockedThere = known(7, repo: "other/repo", blockers: ["draft"])

    let result = checked(item, others: [readyHere, blockedThere])

    #expect(result.options[0].caution == "other/repo#7: draft")
  }

  @Test func aBareRefResolvesInTheItemsRepoNotAnother() {
    let item = crossItem(options: [choice("Merge #7")])
    let readyHere = known(7, blockers: [])
    let blockedThere = known(7, repo: "other/repo", blockers: ["draft"])

    let result = checked(item, others: [readyHere, blockedThere])

    #expect(result == item)
  }

  @Test func aBareRefWithoutARepoChangesNothing() {
    let item = crossItem(options: [choice("Merge #144914")])

    let result = checked(item, repo: nil, others: [known()])

    #expect(result == item)
  }

  @Test func anUnknownPRChangesNothing() {
    let item = crossItem(options: [choice("Merge #144914")])

    let result = checked(item, others: [])

    #expect(result == item)
  }

  @Test func aPRWithNoBlockersChangesNothing() {
    let item = crossItem(options: [choice("Merge #144914")])

    let result = checked(item, others: [known(blockers: [])])

    #expect(result == item)
  }
}

/// sbd's rules write the text of the options they add, so that text never relays a claim that sbd's facts contradict.
@Suite struct PRCrossCheckRuleOptions {
  struct Row: CustomTestStringConvertible, Sendable {
    let name: String
    let option: TriageOption
    let builtBySbd: Bool
    let cautioned: Bool
    var testDescription: String { name }
  }

  static let rows: [Row] = [
    Row(
      name: "rule option that names the PR and says no merge",
      option: choice("Address the review", message: "Address the changes on #144914, then push. Don't merge it."),
      builtBySbd: true, cautioned: false),
    Row(
      name: "rule option that names the PR and merges",
      option: choice("Address the review", message: "Address the changes on #144914, then merge it."),
      builtBySbd: true, cautioned: false),
    Row(
      name: "rule option that merges without naming a PR under a title that names one",
      option: choice("Merge main", message: "Merge origin/main into this branch, resolve the conflicts, and push."),
      builtBySbd: true, cautioned: false),
    Row(
      name: "rule option without a merge verb",
      option: choice("Address the review", message: "Address the changes on #144914."),
      builtBySbd: true, cautioned: false),
    Row(
      name: "session option with the same text that says no merge",
      option: choice("Address the review", message: "Address the changes on #144914, then push. Don't merge it."),
      builtBySbd: false, cautioned: true),
    Row(
      name: "session option with the same text that merges",
      option: choice("Address the review", message: "Address the changes on #144914, then merge it."),
      builtBySbd: false, cautioned: true),
    Row(
      name: "rule merge action on the own blocked PR",
      option: choice("Merge", action: .merge), builtBySbd: true, cautioned: true),
  ]

  @Test(arguments: rows)
  func aRuleOptionGetsNoCautionFromItsOwnText(row: Row) {
    var option = row.option
    if row.builtBySbd { option.byRule = true }
    let item = crossItem(title: "Bob asked for changes on #144914", options: [option], source: .session)

    let result = checked(item, own: known())

    #expect((result.options[0].caution != nil) == row.cautioned)
    #expect(result.options[0].recommended == !row.cautioned)
  }

  @Test func aRuleOptionAddsNoCalloutOfItsOwn() {
    var option = choice("Address the review", message: "Address the changes on #144914, then merge it.")
    option.byRule = true
    let item = crossItem(title: "Bob asked for changes", options: [option], source: .session)

    let result = checked(item, own: known())

    #expect(result.callouts.isEmpty)
  }
}

@Suite struct PRCrossCheckTitle {
  @Test func anOptionThatNamesNoPRUsesTheTitlesPRAndVerb() {
    let item = crossItem(title: "Enqueue #144914?", options: [choice("Yes"), choice("No", recommended: false)])

    let result = checked(item, others: [known()])

    #expect(result.options[0].recommended == false)
    #expect(result.options[0].caution == reviewAndConflictCaution)
  }

  @Test func aNegatedOptionUnderAMergeTitleIsUntouched() {
    let no = choice("No", recommended: false)
    let item = crossItem(title: "Enqueue #144914?", options: [choice("Yes"), no])

    let result = checked(item, others: [known()])

    #expect(result.options[1] == no)
  }

  /// An option that names a PR acts only by its own merge verb, so a repair under a merge title keeps its star.
  @Test func anOptionThatNamesTheTitlesPRWithoutAVerbKeepsItsRecommendation() {
    let item = crossItem(title: "Merge #144914?", options: [choice("Fix the failing checks on #144914")])

    let result = checked(item, others: [known()])

    #expect(result.options[0].recommended == true)
    #expect(result.options[0].caution == nil)
    #expect(result.callouts.map(\.title) == [reviewAndConflictCaution])
  }

  @Test func aYesThatRepeatsTheTitlesPRTakesTheTitlesMerge() {
    let item = crossItem(title: "Enqueue #144914?", options: [choice("Yes, go ahead with #144914")])

    let result = checked(item, others: [known()])

    #expect(result.options[0].recommended == false)
    #expect(result.options[0].caution == reviewAndConflictCaution)
  }

  @Test func aLabelThatPutsTheMergeOffKeepsItsRecommendation() {
    let item = crossItem(options: [choice("Merging #144914 can wait")])

    let result = checked(item, others: [known()])

    #expect(result.options[0].recommended == true)
    #expect(result.options[0].caution == nil)
  }

  @Test func anOptionThatAsksToMergeTakesThePRFromATitleWithoutAVerb() {
    let item = crossItem(title: "Next step for #144914?", options: [choice("Enqueue it")])

    let result = checked(item, others: [known()])

    #expect(result.options[0].recommended == false)
    #expect(result.options[0].caution == reviewAndConflictCaution)
  }

  @Test func aNoAfterTheMergeVerbDoesNotKeepTheRecommendation() {
    let item = crossItem(options: [choice("Merge #144914, it has no conflicts")])

    let result = checked(item, others: [known()])

    #expect(result.options[0].recommended == false)
    #expect(result.options[0].caution == reviewAndConflictCaution)
  }

  @Test func theStoredDecisionListLosesTheRecommendationToo() {
    let decision = mergeDecision(
      "Enqueue #144914?", options: [PendingDecision.Option(label: "Yes", recommended: true), .init(label: "No")])
    var item = crossItem(decisions: [decision])
    var list: DecisionList? = DecisionList(decisions: [decision], ref: "stop:1")

    PRCrossCheck.apply(to: &item, list: &list, repo: ownRepo, own: nil) { r, n in
      known().same(repo: r, number: n) ? known() : nil
    }

    #expect(list?.decisions[0].options.map(\.recommended) == [false, false])
    #expect(item.decisions[0].options.map(\.recommended) == [false, false])
  }

  @Test(arguments: ["Yes, enqueue #144914 and wait for it to land", "Yes, merge #144914, it has no conflicts"])
  func aNegationWordInTheMessageDoesNotKeepAYesRecommended(message: String) {
    let item = crossItem(options: [choice("Yes", message: message)])

    let result = checked(item, others: [known()])

    #expect(result.options[0].recommended == false)
    #expect(result.options[0].caution == reviewAndConflictCaution)
  }

  @Test func aTitleWithoutAMergeVerbLendsNothing() {
    let item = crossItem(title: "Look at #144914?", options: [choice("Yes")])

    let result = checked(item, others: [known()])

    #expect(result == item)
  }

  @Test func anOptionThatNamesItsOwnPRDoesNotUseTheTitlesPR() {
    let mergeReady = choice("Merge #2")
    let item = crossItem(title: "Enqueue #1?", options: [mergeReady])

    let result = checked(item, others: [known(1), known(2, blockers: [])])

    #expect(result.options == [mergeReady])
  }

  @Test func aTitleThatMergesABlockedPRGivesACalloutWhenEveryOptionIsNegated() {
    let options = [choice("Not yet"), choice("Hold for review", recommended: false)]
    let item = crossItem(title: "Merge #144914?", options: options)

    let result = checked(item, others: [known()])

    #expect(result.callouts.map(\.title) == ["#144914: review required, conflicts with master"])
  }

  @Test func aTitleThatMergesABlockedPRLeavesNegatedOptionsUntouched() {
    let options = [choice("Not yet"), choice("Hold for review", recommended: false)]
    let item = crossItem(title: "Merge #144914?", options: options)

    let result = checked(item, others: [known()])

    #expect(result.options == options)
  }
}

@Suite struct PRCrossCheckOwnPR {
  @Test func aMergeActionActsOnTheSessionsPR() {
    let item = crossItem(options: [choice("Merge", action: .merge)])

    let result = checked(item, own: known())

    #expect(result.options[0].recommended == false)
    #expect(result.options[0].caution == reviewAndConflictCaution)
  }

  @Test func aMergeActionGivesACalloutForTheSessionsPR() {
    let item = crossItem(options: [choice("Merge", action: .merge)])

    let result = checked(item, own: known())

    #expect(result.callouts.map(\.title) == ["#144914: review required, conflicts with master"])
  }

  @Test func aMergeActionWithoutASessionPRChangesNothing() {
    let item = crossItem(options: [choice("Merge", action: .merge)])

    let result = checked(item, own: nil, others: [known()])

    #expect(result == item)
  }

  @Test func aMergeActionOnAReadySessionPRChangesNothing() {
    let item = crossItem(options: [choice("Merge", action: .merge)])

    let result = checked(item, own: known(blockers: []))

    #expect(result == item)
  }

  @Test func theSessionsPRWinsOverTheLookupForTheSamePR() {
    let item = crossItem(options: [choice("Merge #144914")])

    let result = checked(item, own: known(blockers: []), others: [known()])

    #expect(result == item)
  }

  @Test func theSessionsPRMatchesItsRepoWithoutRegardToCase() {
    let item = crossItem(options: [choice("Merge posthog/POSTHOG#144914")])

    let result = checked(item, own: known(repo: "PostHog/PostHog"))

    #expect(result.options[0].caution == reviewAndConflictCaution)
  }

  @Test func aRefToAnotherNumberFallsThroughToTheLookup() {
    let item = crossItem(options: [choice("Merge #2")])

    let result = checked(item, own: known(1), others: [known(2, blockers: ["draft"])])

    #expect(result.options[0].caution == "#2: draft")
  }

  @Test func theSessionsPRAndTheLookupGiveTheSameResultForTheSameFacts() {
    let item = crossItem(options: [choice("Merge #144914")])

    let viaOwn = checked(item, own: known())
    let viaLookup = checked(item, others: [known()])

    #expect(viaOwn == viaLookup)
  }

  @Test func aMergeActionAndARefToTheSessionsPRGiveTheSameCautionAndCallout() {
    let byAction = checked(crossItem(options: [choice("Merge", action: .merge)]), own: known())
    let byRef = checked(crossItem(options: [choice("Merge #144914")]), own: known())

    #expect(byAction.options[0].caution == byRef.options[0].caution)
    #expect(byAction.callouts == byRef.callouts)
  }
}

@Suite struct PRCrossCheckNegation {
  @Test(arguments: [
    "No", "Not yet, merge #144914 later", "Don't merge #144914 yet", "Never merge #144914",
    "Hold off on merging #144914",
    "Wait, then merge #144914", "Skip merging #144914", "Merge #144914 later", "Cancel the merge of #144914",
  ])
  func aNegatedOptionIsNeverDemoted(label: String) {
    let option = choice(label)
    let item = crossItem(title: "Enqueue #144914?", options: [option])

    let result = checked(item, others: [known()])

    #expect(result.options[0].recommended == true)
    #expect(result.options[0].caution == nil)
  }

  @Test(arguments: ["Merge #144914 now", "Merge #144914 and notify the team", "Merge #144914, nothing else changes"])
  func aWordThatOnlyContainsANegationWordIsNotOne(label: String) {
    let item = crossItem(options: [choice(label)])

    let result = checked(item, others: [known()])

    #expect(result.options[0].caution == reviewAndConflictCaution)
  }
}

@Suite struct PRCrossCheckEffects {
  @Test func aBlockedPRGivesAWarningCallout() {
    let item = crossItem(options: [choice("Merge #144914")])

    let result = checked(item, others: [known()])

    #expect(result.callouts.map(\.kind) == [.warning])
  }

  @Test func theCalloutTitleNamesTheBareRefAndTheBlockers() {
    let item = crossItem(options: [choice("Merge #144914")])

    let result = checked(item, others: [known()])

    #expect(result.callouts.map(\.title) == ["#144914: review required, conflicts with master"])
  }

  @Test func theCalloutTitleNamesTheRepoOfAPRInAnotherRepo() {
    let item = crossItem(options: [choice("Merge other/repo#7")])

    let result = checked(item, others: [known(7, repo: "other/repo", blockers: ["draft"])])

    #expect(result.callouts.map(\.title) == ["other/repo#7: draft"])
  }

  @Test func theCalloutHasABody() throws {
    let item = crossItem(options: [choice("Merge #144914")])

    let result = checked(item, others: [known()])

    let callout = try #require(result.callouts.first)
    #expect(!callout.body.isEmpty)
  }

  @Test func theCalloutBodyNamesTheSessionThatOwnsThePR() throws {
    let item = crossItem(options: [choice("Merge #144914")])

    let result = checked(item, others: [known(owner: "fix-login-flow")])

    let callout = try #require(result.callouts.first)
    #expect(callout.body.contains("fix-login-flow"))
  }

  @Test func anActingOptionThatWasNotRecommendedStillGetsTheCaution() {
    let item = crossItem(options: [choice("Merge #144914", recommended: false), choice("Something else")])

    let result = checked(item, others: [known()])

    #expect(result.options[0].caution == reviewAndConflictCaution)
  }

  @Test func anOptionThatDoesNotActIsUntouched() {
    let other = choice("Write the release notes", recommended: false)
    let item = crossItem(options: [choice("Merge #144914"), other])

    let result = checked(item, others: [known()])

    #expect(result.options[1] == other)
  }

  @Test func everyActingOptionIsDemoted() {
    let item = crossItem(options: [choice("Merge #144914"), choice("Enqueue #144914", recommended: false)])

    let result = checked(item, others: [known()])

    #expect(result.options.map(\.caution) == [reviewAndConflictCaution, reviewAndConflictCaution])
    #expect(result.options.map(\.recommended) == [false, false])
  }

  @Test func twoOptionsOnTheSamePRGiveOneCallout() {
    let item = crossItem(options: [choice("Merge #144914"), choice("Enqueue #144914", recommended: false)])

    let result = checked(item, others: [known()])

    #expect(result.callouts.count == 1)
  }

  @Test func theTitleAndAnOptionOnTheSamePRGiveOneCallout() {
    let item = crossItem(title: "Enqueue #144914?", options: [choice("Yes, merge #144914")])

    let result = checked(item, others: [known()])

    #expect(result.callouts.count == 1)
  }

  @Test func twoBlockedPRsGiveACalloutEach() {
    let item = crossItem(options: [choice("Merge #1"), choice("Merge #2", recommended: false)])

    let result = checked(item, others: [known(1, blockers: ["draft"]), known(2, blockers: ["checks failed"])])

    #expect(Set(result.callouts.map(\.title)) == ["#1: draft", "#2: checks failed"])
  }

  @Test func theCheckKeepsTheItemsOwnCallouts() {
    let existing = Callout(kind: .info, title: "CI is slow today")
    let item = crossItem(options: [choice("Merge #144914")], callouts: [existing])

    let result = checked(item, others: [known()])

    #expect(result.callouts.contains(existing))
  }

  @Test func anOptionThatNamesAReadyAndABlockedPRIsDemotedForTheBlockedOne() {
    let item = crossItem(options: [choice("Merge #1 and #2")])

    let result = checked(item, others: [known(1, blockers: []), known(2, blockers: ["draft"])])

    #expect(result.options[0].recommended == false)
    #expect(result.options[0].caution == "#2: draft")
  }

  @Test func anOptionThatNamesAReadyAndABlockedPRGivesACalloutForOnlyTheBlockedOne() {
    let item = crossItem(options: [choice("Merge #1 and #2")])

    let result = checked(item, others: [known(1, blockers: []), known(2, blockers: ["draft"])])

    #expect(result.callouts.map(\.title) == ["#2: draft"])
  }

  @Test func aDemotedItemHasNoPrimary() {
    let item = crossItem(title: "Enqueue #144914?", options: [choice("Yes"), choice("No", recommended: false)])

    let result = checked(item, others: [known()])

    #expect(result.primary == nil)
  }
}

@Suite struct PRCrossCheckDecisions {
  @Test func aDecisionThatMergesABlockedPRDemotesItsOptions() {
    let decision = mergeDecision(
      "Merge #144914 now?",
      options: [.init(label: "Yes", recommended: true), .init(label: "Merge it", recommended: true)])
    let item = crossItem(decisions: [decision])

    let result = checked(item, others: [known()])

    #expect(result.decisions[0].options.map(\.recommended) == [false, false])
  }

  @Test func aDecisionThatMergesABlockedPRLeavesNegatedOptionsAlone() {
    let decision = mergeDecision(
      "Merge #144914 now?", options: [.init(label: "Yes"), .init(label: "Hold until it's approved", recommended: true)])
    let item = crossItem(decisions: [decision])

    let result = checked(item, others: [known()])

    #expect(result.decisions[0].options[1].recommended == true)
  }

  @Test func aDecisionThatMergesABlockedPRGivesTheItemACallout() {
    let decision = mergeDecision(
      "Enqueue #144914?", options: [.init(label: "Yes", recommended: true), .init(label: "No")])
    let item = crossItem(decisions: [decision])

    let result = checked(item, others: [known()])

    #expect(result.callouts.map(\.title) == ["#144914: review required, conflicts with master"])
  }

  @Test func aDecisionWithoutAMergeVerbIsUntouched() {
    let decision = mergeDecision(
      "Who should review #144914?", options: [.init(label: "alice", recommended: true), .init(label: "bob")])
    let item = crossItem(decisions: [decision])

    let result = checked(item, others: [known()])

    #expect(result == item)
  }

  @Test func aDecisionOnAReadyPRIsUntouched() {
    let decision = mergeDecision(
      "Merge #144914 now?", options: [.init(label: "Yes", recommended: true), .init(label: "No")])
    let item = crossItem(decisions: [decision])

    let result = checked(item, others: [known(blockers: [])])

    #expect(result == item)
  }
}

@Suite struct TriageItemPrimaryCaution {
  @Test func aSingleOptionWithACautionIsNotPrimary() {
    let item = crossItem(options: [cautioned("Merge #144914", recommended: false)])

    #expect(item.primary == nil)
  }

  @Test func aSingleOptionWithACautionHasNoPrimaryIndex() {
    let item = crossItem(options: [cautioned("Merge #144914", recommended: false)])

    #expect(item.primaryIndex == nil)
  }

  @Test func aRecommendedOptionWithACautionIsNotPrimary() {
    let item = crossItem(options: [cautioned("Merge #144914"), choice("Wait", recommended: false)])

    #expect(item.primary == nil)
  }

  @Test func aSingleOptionWithoutACautionIsStillPrimary() {
    let only = choice("Merge #144914", recommended: false)
    let item = crossItem(options: [only])

    #expect(item.primary == only)
  }
}

@Suite struct TriageOptionCaution {
  @Test func anOptionHasNoCautionByDefault() {
    #expect(choice("Merge #144914").caution == nil)
  }

  @Test func aCautionSurvivesEncoding() throws {
    let option = cautioned("Merge #144914", caution: reviewAndConflictCaution)

    let decoded = try JSONCoding.decode(TriageOption.self, from: try JSONCoding.encode(option))

    #expect(decoded.caution == reviewAndConflictCaution)
  }

  @Test func anOptionRecordedBeforeCautionsHasNone() throws {
    let option = try JSONCoding.decode(
      TriageOption.self, from: #"{"label":"Merge #144914","action":"send","recommended":true}"#)

    #expect(option.caution == nil)
  }
}

@Suite struct PRSummaryBlockers {
  @Test func anApprovedMergeablePassingOpenPRHasNone() {
    let summary = PRSummary(samplePR(reviewDecision: .approved, checks: "SUCCESS"))

    #expect(summary.blockers == [])
  }

  @Test func aMergedPRIsAlreadyMerged() {
    let summary = PRSummary(samplePR(state: .merged, reviewDecision: .approved, checks: "SUCCESS"))

    #expect(summary.blockers == ["already merged"])
  }

  @Test func aClosedPRIsClosed() {
    let summary = PRSummary(samplePR(state: .closed, reviewDecision: .approved, checks: "SUCCESS"))

    #expect(summary.blockers == ["closed"])
  }

  @Test func aDraftIsADraft() {
    let summary = PRSummary(samplePR(draft: true, reviewDecision: .approved, checks: "SUCCESS"))

    #expect(summary.blockers == ["draft"])
  }

  @Test func aPRThatNeedsAReviewSaysSo() {
    let summary = PRSummary(samplePR(reviewDecision: .reviewRequired, checks: "SUCCESS"))

    #expect(summary.blockers == ["review required"])
  }

  @Test func aPRWithChangesRequestedSaysSo() {
    let summary = PRSummary(samplePR(reviewDecision: .changesRequested, checks: "SUCCESS"))

    #expect(summary.blockers == ["changes requested"])
  }

  @Test func aConflictingPRNamesItsBase() {
    let summary = PRSummary(
      samplePR(base: "master", mergeable: .conflicting, reviewDecision: .approved, checks: "SUCCESS"))

    #expect(summary.blockers == ["conflicts with master"])
  }

  @Test func aConflictingPRWithoutABaseSaysItsBase() {
    var summary = PRSummary(samplePR(mergeable: .conflicting, reviewDecision: .approved, checks: "SUCCESS"))
    summary.base = nil

    #expect(summary.blockers == ["conflicts with its base"])
  }

  @Test func aMergeRequestThatGitLabBlocksNamesWhy() {
    var pr = samplePR(mergeable: .blocked, reviewDecision: .approved, checks: "SUCCESS")
    pr.mergeStatus = "discussions_not_resolved"

    #expect(pr.blockers == ["blocked on unresolved discussions"])
    #expect(PRSummary(pr).blockers == ["blocked on GitLab"])
  }

  @Test(arguments: ["FAILURE", "ERROR"])
  func failedChecksBlock(checks: String) {
    let summary = PRSummary(samplePR(reviewDecision: .approved, checks: checks))

    #expect(summary.blockers == ["checks failed"])
  }

  @Test(arguments: ["SUCCESS", "PENDING", "EXPECTED", nil] as [String?])
  func checksThatHaveNotFailedDoNotBlock(checks: String?) {
    let summary = PRSummary(samplePR(reviewDecision: .approved, checks: checks))

    #expect(summary.blockers == [])
  }

  @Test(arguments: [Mergeable.unknown, nil] as [Mergeable?])
  func anUnknownMergeabilityDoesNotBlock(mergeable: Mergeable?) {
    let summary = PRSummary(samplePR(mergeable: mergeable, reviewDecision: .approved, checks: "SUCCESS"))

    #expect(summary.blockers == [])
  }

  @Test func aBaseThatRequiresNoReviewDoesNotBlock() {
    let summary = PRSummary(samplePR(reviewDecision: nil, checks: "SUCCESS"))

    #expect(summary.blockers == [])
  }

  @Test func blockersFollowTheListedOrder() {
    let summary = PRSummary(samplePR(mergeable: .conflicting, reviewDecision: .reviewRequired, checks: "FAILURE"))

    #expect(summary.blockers == ["review required", "conflicts with main", "checks failed"])
  }

  /// The status of a draft is Draft whatever its review decision, so the review is not listed.
  @Test func aDraftListsDraftInPlaceOfItsReview() {
    let summary = PRSummary(
      samplePR(draft: true, mergeable: .conflicting, reviewDecision: .reviewRequired, checks: "FAILURE"))

    #expect(summary.blockers == ["draft", "conflicts with main", "checks failed"])
  }

  static let decisions: [ReviewDecision?] = [.approved, .reviewRequired, .changesRequested, nil]

  /// The cross-check reads a session's own PR and another session's summary, so the two must agree.
  @Test(arguments: ["SUCCESS", "PENDING", "EXPECTED", "FAILURE", "ERROR", nil] as [String?], decisions)
  func aPRAndItsSummaryGiveTheSameBlockers(checks: String?, decision: ReviewDecision?) {
    for mergeable in [Mergeable.mergeable, .conflicting, .unknown, nil] as [Mergeable?] {
      let pr = samplePR(mergeable: mergeable, reviewDecision: decision, checks: checks)

      #expect(pr.blockers == PRSummary(pr).blockers)
    }
  }

  @Test(arguments: ["SUCCESS", "PENDING", nil] as [String?], decisions)
  func aFailedApprovalCheckBlocksAsAMissingReview(others: String?, decision: ReviewDecision?) {
    let pr = withApprovalGap(samplePR(reviewDecision: decision), others: others)

    #expect(pr.blockers == [decision == .changesRequested ? "changes requested" : "review required"])
    #expect(PRSummary(pr).blockers == pr.blockers)
  }

  @Test func aChangeRequestWithoutAReviewDecisionBlocks() {
    var pr = samplePR(reviewDecision: nil, checks: "SUCCESS")
    pr.verdicts = [
      Review(author: "alice", state: "CHANGES_REQUESTED", submittedAt: "2026-10-25T00:00:00Z", commit: pr.headSha)
    ]

    #expect(PRSummary(pr).status == .changesRequested)
    #expect(pr.blockers == ["changes requested"])
  }
}
