import Testing

@testable import SwitchboardApp

@Suite struct InboxEmptyState {
  @Test func saysWhatShowsHereWhenNothingIsHidden() {
    #expect(
      InboxEmptyView.emptyMessage(hiddenNeedingYou: 0, hiddenKeptText: 0, scope: .orgs).hasPrefix(
        "Sessions show here when they need"))
  }

  @Test func countsTheSessionsTheOrgFilterHides() {
    #expect(
      InboxEmptyView.emptyMessage(hiddenNeedingYou: 1, hiddenKeptText: 0, scope: .orgs)
        == "1 session in an org the filter hides needs you.")
    #expect(
      InboxEmptyView.emptyMessage(hiddenNeedingYou: 3, hiddenKeptText: 0, scope: .orgs)
        == "3 sessions in orgs the filter hides need you.")
  }

  @Test func titleSaysNothingNeedsYouWhenNothingIsHidden() {
    #expect(
      InboxEmptyView.emptyTitle(hiddenNeedingYou: 0, hiddenKeptText: 0, scope: .orgs, hasPlanProposals: false)
        == "Nothing needs you")
    #expect(
      InboxEmptyView.emptyTitle(hiddenNeedingYou: 0, hiddenKeptText: 0, scope: .orgs, hasPlanProposals: true)
        == "No session needs you")
  }

  @Test func titleNamesTheFilterWhenItHidesSessionsThatNeedYou() {
    #expect(
      InboxEmptyView.emptyTitle(hiddenNeedingYou: 2, hiddenKeptText: 0, scope: .orgs, hasPlanProposals: false)
        == "Nothing in these orgs needs you")
    #expect(
      InboxEmptyView.emptyTitle(hiddenNeedingYou: 2, hiddenKeptText: 0, scope: .orgs, hasPlanProposals: true)
        == "No session in these orgs needs you")
  }
}
