import Foundation
import SwitchboardCore
import Testing

/// `extensions/posthog.selfdriving.json` as it ships, without a change.
@Suite struct SelfDrivingExtensionManifestTests {
  private static let file = coreFixtures.deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("extensions/posthog.selfdriving.json")
  private static let id = "0a1b2c3d-0000-4000-8000-000000000001"

  private let text: String
  private let manifest: ExtensionManifest
  private let settings: [String: String]

  init() throws {
    text = try String(contentsOf: Self.file, encoding: .utf8)
    manifest = try ExtensionManifest(text: text)
    settings = manifest.filled(["project": "2"])
  }

  private func report(_ name: String = "report-unclaimed", _ changes: [String: JSON] = [:]) throws -> JSON {
    let file = coreFixtures.appendingPathComponent("selfdriving/\(name).json")
    var report = try #require(JSON.parse(try String(contentsOf: file, encoding: .utf8))?.object)
    for (key, value) in changes { report[key] = value }
    return .object(report)
  }

  private func builtIn(_ answer: JSON) throws -> InboxReportDetail {
    try InboxReportDetail.parse(answer, appURL: "https://us.posthog.com", projectId: 2)
  }

  @Test func theFileIsAcceptedAndAsksForWhatItNeeds() {
    #expect(text.utf8.count < ExtensionManifest.maxBytes)
    #expect(manifest.id == "posthog.selfdriving")
    let asks = manifest.permissions
    #expect(asks.server == "https://mcp.posthog.com/mcp")
    #expect(asks.reads.map(\.tool) == ["inbox-reports-list", "inbox-reports-retrieve"])
    #expect(Set(asks.writes.map(\.tool)) == ["inbox-report-actions-run", "inbox-reports-claim"])
    #expect(asks.guarded == true)
    #expect(asks.hostsMayRead == false)
    #expect(asks.sessionServer == nil)
    #expect(asks.prompt == nil)
    #expect(asks.startNote?.hasPrefix(SelfDriving.claimNote) == true)
  }

  @Test func theFileHoldsNoIdAndNoKey() throws {
    #expect(text.range(of: "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}", options: .regularExpression) == nil)
    #expect(text.range(of: "ph[a-z]_|@", options: .regularExpression) == nil)
    let defaults = Set(try #require(manifest.permissions.defaults).keys)
    #expect(defaults == ["tags", "app"])
  }

  /// sbd takes these texts for a definite refusal of a start. They are texts that the built-in tab takes for a refused
  /// claim, and no others.
  @Test func theRefusalsAreTheTextsOfTheBuiltInTab() throws {
    let refusals = try #require(manifest.permissions.refusals)
    #expect(refusals.count == 4)
    for refusal in refusals {
      let code = PostHogMCP.classify(status: 200, text: "409 \(refusal).").code
      #expect(code == (refusal.contains("scope") ? .scope : .claimConflict), "\(refusal)")
    }
    for other in ["This claim is no longer active", "Reports with this status cannot be claimed"] {
      #expect(!refusals.contains { other.contains($0) })
    }
  }

  @Test(
    arguments: [
      "feat(flags): Cache flag definitions per team", "Realtime cohort lag: updates arrive late", "fix!: \"Quoted\" id",
      "12 flags fail", "修正", "", nil,
    ] as [String?])
  func aStartHasTheBranchAndTheNameOfTheBuiltInTab(_ title: String?) throws {
    let answer = try report("report-unclaimed", ["title": title.map(JSON.string) ?? .null])
    let report = try builtIn(answer).report
    let item = try #require(manifest.item(from: answer, settings: settings))

    let branch = try #require(manifest.branch(for: item, prefix: ""))

    #expect(branch == SelfDriving.branch(for: report, prefix: ""))
    #expect(manifest.sessionName(for: item, branch: branch) == SelfDriving.sessionName(for: report))
  }

  @Test(
    arguments: [nil, "", "not a url", "http://us.posthog.com/x", "https://eu.posthog.com/project/2/inbox/1"]
      as [String?])
  func aReportWithoutAnHttpsPageGetsTheAddressOfItsInbox(_ url: String?) throws {
    let answer = try report("report-unclaimed", ["_posthogUrl": url.map(JSON.string) ?? .null])

    let item = try #require(manifest.item(from: answer, settings: settings))

    let fallback = SelfDriving.reportURL(appURL: "https://us.posthog.com", projectId: 2, id: Self.id)
    #expect(item.url == (url?.hasPrefix("https") == true ? url : fallback))
  }

  /// The built-in tab shows P2 in yellow, which the format doesn't have.
  @Test func eachPriorityHasItsToneAndItsPlaceInTheList() throws {
    let priorities = ["P9", nil, "P4", "P3", "P2", "P1", "P0"] as [String?]
    let answers = try priorities.enumerated().map { i, priority in
      try report(
        "report-unclaimed",
        ["id": .string("0a1b2c3d-0000-4000-8000-00000000000\(i)"), "priority": priority.map(JSON.string) ?? .null])
    }

    let items = WorkItems.ranked(
      manifest.sorted(answers.compactMap { manifest.item(from: $0, settings: settings) }))

    #expect(items.map(\.id) == SelfDriving.sorted(try answers.map { try builtIn($0).report }).map(\.id))
    #expect(items.map { $0.badges.map(\.text) } == [["P0"], ["P1"], ["P2"], ["P3"], ["P4"], ["P9"], ["P?"]])
    #expect(
      items.map { $0.badges.map(\.tone) } == [
        [.critical], [.critical], [.warning], [.info], [.neutral], [.neutral], [.neutral],
      ])
  }

  @Test(arguments: ["report-claimed", "report-assignee-string"])
  func theDetailHasTheHolderOfTheBuiltInTab(_ name: String) throws {
    let answer = try report(name)
    let claim = try #require(try builtIn(answer).holder)

    let holder = try #require(
      try manifest.detail(id: Self.id, answer: answer, cached: nil, settings: settings).holder)

    #expect(holder.name == claim.person)
    #expect(holder.claimId == claim.claimId)
    #expect(holder.since == claim.claimedAt)
  }

  /// The two places where the extension shows more than the built-in tab, for an answer that PostHog doesn't send.
  @Test func anEmptySummaryShowsItsLeadAndAMissingValueKeepsTheRows() throws {
    let empty = try report("report-unclaimed", ["summary": "", "repo_slug": .null, "priority": .null])
    let row = try #require(manifest.item(from: try report(), settings: settings))

    let detail = try manifest.detail(id: Self.id, answer: empty, cached: row, settings: settings)

    let theirs = try builtIn(empty)
    #expect(theirs.summary == "")
    #expect(detail.body == empty["summary_lead"]?.string)
    #expect(theirs.report.repoSlug == nil && theirs.report.priority == nil)
    #expect(detail.item.repo == "PostHog/posthog")
    #expect(detail.item.badges.map(\.text) == ["P1"])
  }
}
