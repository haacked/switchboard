import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// The Inbox detail's header with a long name, at the detail's minimum width and at its width in a 1024 pt window.
@MainActor
@Suite struct TriageDetailHeaderLayout {
  static let longName = "Typo-tolerant search with fuzzy matching across every field"
  static let repoName = "posthog"
  static let branch = "haacked/typo-tolerant-search-with-fuzzy-matching"
  static let head = "haacked/typo-tolerant-search"

  func session(name: String, head: String = "") -> SessionSummary {
    var s = needsItem("layout")
    s.name = name
    s.repo = "/Users/me/dev/posthog/\(Self.repoName)"
    s.branch = Self.branch
    var pr = PRSummary(
      PullRequest(
        id: "PR_4812", number: 4812, url: "https://github.com/PostHog/posthog/pull/4812", repo: "PostHog/posthog",
        title: "Add typo-tolerant search", head: head))
    pr.checks = "SUCCESS"
    s.pr = pr
    return s
  }

  func host(_ session: SessionSummary, width: CGFloat = DetailWidth.minimum) -> HostedView {
    HostedView(
      TriageDetail(session: session)
        .environmentObject(offlineModel())
        .frame(width: width))
  }

  /// The name leaves room on its line for the state and the buttons, so a long one truncates.
  @Test(arguments: DetailWidth.all)
  func aLongNameKeepsAReadableWidth(width: CGFloat) throws {
    let hosted = host(session(name: Self.longName), width: width)

    let name = try #require(hosted.staticTexts(Self.longName).first?.frame?.width)
    #expect(name >= 80, "\(name) pt")
    #expect(hosted.staticTexts(Self.repoName).count == 1)
    #expect(hosted.staticTexts(Self.branch).count == 1)
  }

  @Test func thePRLinkShowsItsWholeStatusAtTheMinimumWidth() throws {
    let s = session(name: Self.longName, head: Self.head)
    let hosted = host(s)

    let line = try #require(s.pr?.line)
    let link = try #require(hosted.prLinks.first)
    #expect(link.label == PRLink.accessibilityLabel(line))
    // The header has 12 pt of padding on each side. The line wraps when it is wider than the rest.
    let whole = NSHostingController(rootView: Text(verbatim: line).font(TypeScale.secondary.font))
      .sizeThatFits(in: CGSize(width: DetailWidth.minimum - 24, height: .greatestFiniteMagnitude))
    let shown = try #require(link.frame)
    #expect(shown.width >= whole.width - 1, "\(shown.width) pt of \(whole.width)")
    #expect(shown.height >= whole.height - 1, "\(shown.height) pt of \(whole.height)")
    let help = link.help ?? ""
    #expect(help.contains("Add typo-tolerant search"))
  }
}
