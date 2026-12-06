import SwitchboardCore
import Testing

@testable import SwitchboardApp

private let now: Int64 = 1_800_000_000_000

private func session(_ id: String, links: [ExternalLink]) -> SessionSummary {
  var s = notedSession([], id: id)
  s.links = links
  return s
}

/// Swift Testing reads test arguments outside the main actor, so the links that `openLink`'s tests take live at file
/// scope.
private let openSlackLink = ExternalLink(
  id: "fabc12", title: "Slack thread in C0123ABCD", url: "https://acme.slack.com/archives/C0123ABCD/p1700000000123456",
  by: .found, t: now - 60_000)
private let openWebLink = ExternalLink(
  id: "l3", title: "Flag RFC", url: "https://example.com/rfc/flags", by: .you, t: now - 180_000)
private let groupWebLink = ExternalLink(
  id: "l2", title: "Design doc", url: "https://example.com/design", by: .you, t: now - 120_000)
private let groupSlackLink = ExternalLink(
  id: "l4", title: "Rollout thread", url: "https://acme.slack.com/archives/C0123ABCD/p1700000000123456", by: .you,
  t: now - 240_000)

/// Group links that `sb` added from a terminal, which wait for approval in the app. sbd filled in the untitled
/// link's title from its URL, and the row shows a shorter form of that title.
private let pendingTitledLink = ExternalLink(
  id: "l5", title: "RFC", url: "https://example.com/rfc", by: .you, t: now - 300_000, approved: false)
private let pendingUntitledLink = ExternalLink(
  id: "l6", title: try! ExternalLink.cleanTitle(nil, url: "https://example.com/rfc/flags"),
  url: "https://example.com/rfc/flags", by: .you, t: now - 360_000, approved: false)
/// Group links that need no approval: one that the app added, and one that an older sbd stored.
private let approvedGroupLink = ExternalLink(
  id: "l7", title: "Design doc", url: "https://example.com/design", by: .you, t: now - 120_000, approved: true)
private let legacyGroupLink = ExternalLink(
  id: "l8", title: "Runbook", url: "https://example.com/runbook", by: .you, t: now - 120_000)
/// Claude's link to an artifact, which sbd never approves.
private let groupArtifactLink = ExternalLink(
  id: "l10", title: "https://claude.ai/artifact/AbCdEfGhIjKlMnOpQrStUv",
  url: "https://claude.ai/artifact/AbCdEfGhIjKlMnOpQrStUv", by: .claude, t: now - 120_000, approved: false)

/// sbd decides what Remove does: it deletes an added link and hides a found one. The app always removes as you.
@MainActor
@Suite struct BoardModelLinksTests {
  // MARK: Remove on a row of the group's list

  static let found = ExternalLink(
    id: "fabc12", title: "Slack thread in C0123ABCD",
    url: "https://acme.slack.com/archives/C0123ABCD/p1700000000123456",
    by: .found, t: now - 60_000)
  static let added = ExternalLink(
    id: "l2", title: "Design doc", url: "https://example.com/design", by: .you, t: now - 120_000)

  /// The rows of group g1, which holds s2. Session s2 found the Slack thread, and the group has the design doc.
  static func rows() -> [LinkRows.Row] {
    let group = GroupSummary(SessionGroup(id: "g1", name: "Flags", created: 0, links: [added]), sessions: ["s2"])
    return LinkRows(group: group, liveSessions: ["s2": session("s2", links: [found])], now: now).rows
  }

  @Test func removeOnAGroupRowSendsGroupLinkRmWithTheGroup() async throws {
    let row = try #require(Self.rows().first { $0.owner == .group("g1") })

    let sent = await firstRequest { $0.removeLink(row) }

    #expect(sent.op == "group-link-rm")
    #expect(sent.args == ["group": "g1", "link": "l2", "by": "you"])
  }

  @Test func removeOnASessionRowSendsLinkRmWithTheRowsSession() async throws {
    let row = try #require(Self.rows().first { $0.owner == .session("s2") })

    let sent = await firstRequest { $0.removeLink(row) }

    #expect(sent.op == "link-rm")
    #expect(sent.args == ["session": "s2", "link": "fabc12", "by": "you"])
  }

  @Test func removeOnASidePanelRowSendsLinkRmWithTheSession() async throws {
    let row = try #require(LinkRows(session: session("s1", links: [Self.found]), now: now).rows.first)

    let sent = await firstRequest { $0.removeLink(row) }

    #expect(sent.op == "link-rm")
    #expect(sent.args == ["session": "s1", "link": "fabc12", "by": "you"])
  }

  // MARK: Open records link-open

  /// sbd records an Open of any session link. A Slack link's Open clears its new-reply mark. The Open tests wait at
  /// most 3 seconds for a request, because `firstRequest` waits forever when the model sends nothing.
  @Test(arguments: [openSlackLink, openWebLink])
  func openOnASidePanelRowSendsLinkOpenWithTheSessionAndTheLink(_ link: ExternalLink) async throws {
    let row = try #require(LinkRows(session: session("s1", links: [link]), now: now).rows.first)
    let (model, sent) = recordingModel()

    model.openLink(row)
    await sent.wait(for: "link-open")

    let args = try #require(sent.value.first { $0.op == "link-open" }?.args)
    #expect(args.filter { $0.key != "at" } == ["session": "s1", "link": .string(link.id), "by": "you"])
  }

  @Test func openOnAGroupListsSessionRowSendsLinkOpenWithTheRowsSession() async throws {
    let row = try #require(Self.rows().first { $0.owner == .session("s2") })
    let (model, sent) = recordingModel()

    model.openLink(row)
    await sent.wait(for: "link-open")

    let args = try #require(sent.value.first { $0.op == "link-open" }?.args)
    #expect(args.filter { $0.key != "at" } == ["session": "s2", "link": "fabc12", "by": "you"])
  }

  /// The request waits on the model's queue, so it carries the time of the click for sbd to record.
  @Test func openSendsTheTimeOfTheClick() async throws {
    let row = try #require(LinkRows(session: session("s1", links: [Self.found]), now: now).rows.first)
    let (model, sent) = recordingModel()

    let before = nowMs()
    model.openLink(row)
    let after = nowMs()
    await sent.wait(for: "link-open")

    let at = try #require(sent.value.first { $0.op == "link-open" }?.args["at"]?.int)
    #expect((before...after).contains(Int64(at)))
  }

  @Test func openOnASessionRowSendsOneRequest() async throws {
    let row = try #require(LinkRows(session: session("s1", links: [Self.found]), now: now).rows.first)
    let (model, sent) = recordingModel()

    model.openLink(row)
    model.removeLink(row)
    await sent.wait(for: "link-rm")

    #expect(sent.ops == ["link-open", "link-rm"])
  }

  /// A group's own link has no session, and sbd keeps no Open time for it. The model's requests run in order on one
  /// queue, so a request sent after the Open shows whether the Open sent anything.
  @Test(arguments: [groupWebLink, groupSlackLink])
  func openOnAGroupsOwnRowSendsNothing(_ link: ExternalLink) async throws {
    let group = GroupSummary(SessionGroup(id: "g1", name: "Flags", created: 0, links: [link]), sessions: [])
    let row = try #require(LinkRows(group: group, liveSessions: [:], now: now).rows.first)
    try #require(row.owner == .group("g1"))
    let sentinel = try #require(Self.rows().first { $0.owner == .session("s2") })
    let (model, sent) = recordingModel()

    model.openLink(row)
    model.removeLink(sentinel)
    await sent.wait(for: "link-rm")

    #expect(sent.ops == ["link-rm"])
  }

  /// The Artifacts popover removes a group link to a claude.ai artifact by the link's id, because Links leaves it out.
  @Test func removeByIdOnAGroupSendsGroupLinkRm() async {
    let sent = await firstRequest { $0.removeLink("l9", of: .group("g1")) }

    #expect(sent.op == "group-link-rm")
    #expect(sent.args == ["group": "g1", "link": "l9", "by": "you"])
  }

  // MARK: Approve on a pending row

  static func groupRow(_ link: ExternalLink) throws -> LinkRows.Row {
    let group = GroupSummary(SessionGroup(id: "g1", name: "Flags", created: 0, links: [link]), sessions: [])
    return try #require(LinkRows(group: group, liveSessions: [:], now: now).rows.first)
  }

  /// sbd approves a link only when the URL and title match the stored link exactly, so the app sends the stored
  /// title even where the row shows a shorter form of it.
  @Test(arguments: [pendingTitledLink, pendingUntitledLink])
  func approveOnAPendingGroupRowSendsGroupLinkApproveWithTheShownLink(_ link: ExternalLink) async throws {
    let row = try Self.groupRow(link)
    let model = offlineModel()

    let sent = await firstSent(model) { model.approveLink(row) }

    #expect(sent.op == "group-link-approve")
    #expect(
      sent.args == ["group": "g1", "link": .string(link.id), "url": .string(link.url), "title": .string(link.title)])
  }

  /// The untitled case above tells the stored title from the shown one only when the two differ.
  @Test func anUntitledPendingRowShowsAShorterTitleThanTheStoredOne() throws {
    let row = try Self.groupRow(pendingUntitledLink)

    #expect(row.title != row.link.title)
  }

  /// The model's requests run in order on one queue, so a request sent after Approve shows whether Approve sent
  /// anything.
  @Test(arguments: [approvedGroupLink, legacyGroupLink])
  func approveOnAGroupRowThatDoesNotWaitSendsNothing(_ link: ExternalLink) async throws {
    let row = try Self.groupRow(link)
    let sentinel = try #require(Self.rows().first { $0.owner == .session("s2") })
    let (model, sent) = recordingModel()

    model.approveLink(row)
    model.removeLink(sentinel)
    await sent.wait(for: "link-rm")

    #expect(sent.ops == ["link-rm"])
  }

  /// Approve on an artifact row sends the group's link itself, which carries the stored title.
  @Test func approveOnAPendingLinkSendsGroupLinkApproveWithTheStoredLink() async {
    let model = offlineModel()

    let sent = await firstSent(model) { model.approveLink(pendingUntitledLink, of: "g1") }

    #expect(sent.op == "group-link-approve")
    #expect(
      sent.args == [
        "group": "g1", "link": .string(pendingUntitledLink.id), "url": .string(pendingUntitledLink.url),
        "title": .string(pendingUntitledLink.title),
      ])
  }

  @Test(arguments: [approvedGroupLink, legacyGroupLink, groupArtifactLink])
  func approveOnALinkThatDoesNotWaitSendsNothing(_ link: ExternalLink) async {
    let model = offlineModel()

    let (op, _) = await firstSent(model) { model.approveLink(link, of: "g1") }

    #expect(op == "stop")
  }

  @Test func approveOnASessionRowSendsNothing() async throws {
    var found = Self.found
    found.approved = false
    let row = try #require(LinkRows(session: session("s1", links: [found]), now: now).rows.first)
    let sentinel = try #require(Self.rows().first { $0.owner == .session("s2") })
    let (model, sent) = recordingModel()

    model.approveLink(row)
    model.removeLink(sentinel)
    await sent.wait(for: "link-rm")

    #expect(sent.ops == ["link-rm"])
  }
}
