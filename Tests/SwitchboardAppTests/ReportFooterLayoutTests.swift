import SwiftUI
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

/// The report's footer with a long project name, at the detail's width in a 1024 pt window, its width there with the
/// sidebar shown, and its minimum.
@MainActor
@Suite struct ReportFooterLayoutTests {
  private nonisolated static let hosts: [[HostStatus]] = [
    [],
    [HostStatus(name: "devbox", kind: "hogli", layout: "shared", repos: ["PostHog/posthog": "~/posthog"])],
  ]

  @Test(arguments: DetailWidth.all, hosts)
  func theFooterFitsTheDetail(width: CGFloat, hosts: [HostStatus]) throws {
    // A report without a repository has the longer button title, "Start Session in…".
    for slug in ["PostHog/posthog", nil] as [String?] {
      let report = reportFixture("0f1e2d3c-0000-4000-8000-00000000000a", repoSlug: slug)
      let model = selfDrivingModel([report])
      model.hosts = hosts
      let project = SessionGroup(
        id: "g1", name: "Typo-tolerant search with fuzzy matching across every field", created: 0)
      model.groups = [GroupSummary(project, sessions: [])]
      model.reportGroupPicks[report.id] = "g1"
      model.reportDetails[report.id] = .success(try reportDetailFixture(report, workState: "unclaimed"))
      try #require(model.showsStart(for: report.id))
      let offered = width - 2 * Spacing.medium

      let taken = fittedWidth(of: ReportFooter(report: report).environmentObject(model), offered: offered)

      #expect(taken <= offered + 0.5, "\(slug ?? "no repository"): the footer takes \(taken) pt of \(offered) pt")
    }
  }
}
