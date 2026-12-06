import SwitchboardCore
import Testing

@testable import SwitchboardApp

private func link(_ id: String, by: LinkAuthor = .you, url: String? = nil, approved: Bool?) -> ExternalLink {
  ExternalLink(
    id: id, title: "Link \(id)", url: url ?? "https://example.com/\(id)", by: by, t: 0, approved: approved)
}

private func group(
  description: String? = nil, by: Author? = nil, approved: Bool? = nil, links: [ExternalLink]? = nil
) -> GroupSummary {
  GroupSummary(
    SessionGroup(
      id: "g1", name: "Flags", description: description, descriptionBy: by, descriptionApproved: approved,
      created: 0, links: links),
    sessions: [])
}

/// What the project header and the description view show for changes that wait for the user's approval. A pending
/// description is one that the user wrote outside the app (`descriptionBy != .claude`, `descriptionApproved ==
/// false`). A pending link is one that the user added outside the app (`by == .you`, `approved == false`).
@MainActor
@Suite struct GroupPending {
  // MARK: The header's count

  @Test func aGroupWithNothingPendingCountsZero() {
    #expect(group().pendingApprovals == 0)
  }

  @Test(arguments: [Author?.none, .you])
  func aPendingUserDescriptionCountsOne(_ by: Author?) {
    #expect(group(description: "Ship the flag cache.", by: by, approved: false).pendingApprovals == 1)
  }

  /// An approved description, and one that an older sbd stored as the user's, wait for nothing.
  @Test(arguments: [(Author?.none, Bool?.none), (.you, nil), (.you, true)])
  func aTrustedDescriptionCountsZero(_ by: Author?, _ approved: Bool?) {
    #expect(group(description: "Ship the flag cache.", by: by, approved: approved).pendingApprovals == 0)
  }

  /// A pending description is one that the user wrote. A Claude description offers Approve in the
  /// description view, but the header does not count it.
  @Test func aClaudeDescriptionCountsZero() {
    #expect(group(description: "Ship the flag cache.", by: .claude, approved: false).pendingApprovals == 0)
  }

  @Test func eachPendingLinkCountsOne() {
    let links = [link("l1", approved: false), link("l2", approved: false)]

    #expect(group(links: links).pendingApprovals == 2)
  }

  @Test(arguments: [true, nil] as [Bool?])
  func aTrustedLinkCountsZero(_ approved: Bool?) {
    #expect(group(links: [link("l1", approved: approved)]).pendingApprovals == 0)
  }

  /// sbd refuses to approve Claude's link to an artifact, so it is not a change that waits.
  @Test func aClaudeArtifactLinkCountsZero() {
    let artifact = link("l1", by: .claude, url: "https://claude.ai/artifact/AbCdEfGhIjKlMnOpQrStUv", approved: false)

    #expect(group(links: [artifact]).pendingApprovals == 0)
  }

  @Test func aPendingDescriptionAndPendingLinksAddUp() {
    let links = [link("l1", approved: false), link("l2", approved: true), link("l3", approved: nil)]

    let pending = group(description: "Ship the flag cache.", by: .you, approved: false, links: links)

    #expect(pending.pendingApprovals == 2)
  }

  // MARK: The description view's note

  @Test(arguments: [Author?.none, .you])
  func aPendingUserDescriptionWaitsForYourApproval(_ by: Author?) {
    let pending = group(description: "Ship the flag cache.", by: by, approved: false)

    #expect(GroupDescriptionView.note(for: pending) == "Waits for your approval")
  }

  @Test(arguments: [false, nil] as [Bool?])
  func aClaudeDescriptionSaysClaudeWroteIt(_ approved: Bool?) {
    let claude = group(description: "Ship the flag cache.", by: .claude, approved: approved)

    #expect(GroupDescriptionView.note(for: claude) == "Written by Claude")
  }

  @Test(arguments: [(Author?.none, Bool?.none), (.you, nil), (.you, true)])
  func aTrustedDescriptionHasNoNote(_ by: Author?, _ approved: Bool?) {
    let trusted = group(description: "Ship the flag cache.", by: by, approved: approved)

    #expect(GroupDescriptionView.note(for: trusted) == nil)
  }

  @Test func aGroupWithoutADescriptionHasNoNote() {
    #expect(GroupDescriptionView.note(for: group()) == nil)
  }
}
