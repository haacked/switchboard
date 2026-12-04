import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// A session whose PR is in `state` and conflicts with main.
private func conflicted(_ state: PRState = .open, session: AttentionState = .needsYou) -> SessionSummary {
  var s = needsItem("a", state: session)
  s.pr = PRSummary(
    PullRequest(
      id: "PR_a", number: 1, url: "https://github.com/acme/widgets/pull/1", repo: "acme/widgets", state: state,
      mergeable: .conflicting))
  return s
}

@Suite struct MergeBaseTests {
  @Test func openPRThatConflictsOffersItsBase() {
    #expect(conflicted().mergeBase == "main")
  }

  @Test(arguments: [PRState.merged, .closed])
  func prThatIsNotOpenOffersNoMerge(_ state: PRState) {
    #expect(conflicted(state).mergeBase == nil)
  }

  @Test func sessionWithoutAFolderOffersNoMerge() {
    var s = conflicted()
    s.cwd = ""
    #expect(s.mergeBase == nil)
  }

  @Test func prSummaryWithoutABaseOffersNoMerge() {
    var s = conflicted()
    s.pr?.base = nil
    #expect(s.mergeBase == nil)
  }

  @Test func workingSessionOffersNoMerge() {
    #expect(conflicted(session: .working).mergeBase == nil)
  }

  @Test func prThatMergesCleanlyOffersNoMerge() {
    var s = conflicted()
    s.pr?.mergeable = .mergeable
    #expect(s.mergeBase == nil)
  }
}

@Suite struct MergeBaseButtonMessageTests {
  /// The item's own message asks the session to pull first, and sbd matches the button's message to the conflict's rule.
  @Test func theButtonSendsTheItemsMessageWhenTheItemOffersTheMerge() {
    let behind = Attention.mergeBaseMessage(
      base: "main", remote: BranchDivergence(base: "origin/feature", ahead: 0, behind: 1))
    let item = TriageItem(
      title: "Which database should I use?", kind: .question, summary: "",
      options: [TriageOption(label: "Merge main", action: .send, message: behind)], source: .fallback)

    #expect(MergeBaseButton.message(item, base: "main") == behind)
  }

  /// A turn's own option can share the rule's label and ask for less, so the button sends the rule's message.
  @Test func theButtonSkipsATurnsOptionWithTheSameLabel() {
    let turns = TriageOption(label: "Merge main", action: .send, message: "Merge main locally and don't push.")
    let rules = TriageOption(label: "Merge main", action: .send, message: Attention.mergeBaseMessage(base: "main"))
    let item = TriageItem(
      title: "Which database should I use?", kind: .question, summary: "", options: [turns, rules], source: .fallback)

    #expect(MergeBaseButton.message(item, base: "main") == Attention.mergeBaseMessage(base: "main"))
  }

  @Test func theButtonSendsThePlainMessageWithoutTheItemsMerge() {
    #expect(MergeBaseButton.message(nil, base: "main") == Attention.mergeBaseMessage(base: "main"))
  }
}
