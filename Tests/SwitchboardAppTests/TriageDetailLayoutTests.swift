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

  /// The detail's width in a 1024 pt window, where the sidebar hides and the list has its ideal width.
  static let narrowWindowWidth: CGFloat = {
    typealias Split = ListDetailSplit<EmptyView, EmptyView>
    return 1024 - Split.listIdealWidth - Split.dividerWidth
  }()

  func host(_ session: SessionSummary, width: CGFloat? = nil) -> HostedView {
    HostedView(
      TriageDetail(session: session)
        .environmentObject(offlineModel())
        .frame(width: width ?? ListDetailSplit<EmptyView, EmptyView>.detailMinWidth))
  }

  /// The name leaves room on its line for the state and the buttons, so a long one truncates.
  @Test(arguments: [narrowWindowWidth, 443, 340])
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
    #expect(try #require(link.frame?.width) >= idealWidth(Text(verbatim: line).font(.caption)) - 1)
    let help = link.object.value(forKey: "accessibilityHelp") as? String ?? ""
    #expect(help.contains("Add typo-tolerant search"))
  }
}

@MainActor
@Suite struct ReasonLineWidths {
  @Test(
    arguments: [
      // Both fit in the 400 pt that the gap leaves.
      (reason: 100, place: 200, expected: (100, 200)),
      // The place alone shrinks while it keeps more than half the line.
      (reason: 150, place: 300, expected: (150, 250)),
      // At half the line the place stops, and the reason shrinks.
      (reason: 900, place: 300, expected: (200, 200)),
      // A place under half the line never shrinks.
      (reason: 900, place: 120, expected: (280, 120)),
    ] as [(reason: CGFloat, place: CGFloat, expected: (CGFloat, CGFloat))])
  func thePlaceShrinksToHalfTheLineBeforeTheReason(reason: CGFloat, place: CGFloat, expected: (CGFloat, CGFloat)) {
    let widths = ReasonLine.widths(reason: reason, place: place, line: 400 + ReasonLine.spacing)

    #expect(widths.reason == expected.0)
    #expect(widths.place == expected.1)
  }

  @Test func aLineNarrowerThanTheGapGivesNoNegativeWidth() {
    let widths = ReasonLine.widths(reason: 100, place: 100, line: 0)

    #expect(widths.reason == 0)
    #expect(widths.place == 0)
  }
}
