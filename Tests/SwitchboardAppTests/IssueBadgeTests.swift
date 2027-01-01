import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardApp

private let posthog = "PostHog/posthog"

private func session(_ issues: [SessionIssue], prRepo: String?, prHost: String? = nil) -> SessionSummary {
  var s = needsItem("a")
  s.issues = issues
  s.pr = prRepo.map {
    PRSummary(
      PullRequest(
        id: "PR_1", number: 1,
        url: "https://\(prHost ?? "github.com")/\($0)/\(prHost == nil ? "pull" : "-/merge_requests")/1",
        repo: $0))
  }
  return s
}

private func label(_ issues: [SessionIssue], prRepo: String?, prHost: String? = nil) -> String {
  IssueBadge.label(for: session(issues, prRepo: prRepo, prHost: prHost))
}

private func tooltip(_ issues: [SessionIssue], prRepo: String?) -> String {
  IssueBadge.tooltip(for: session(issues, prRepo: prRepo))
}

@Suite struct IssueBadgeTests {
  @Suite struct Label {
    @Test func oneIssueShowsItsNumber() {
      #expect(label([bodyIssue(174)], prRepo: posthog) == "#174")
    }

    @Test func moreIssuesShowTheFirstAndHowManyMore() {
      #expect(label([bodyIssue(174), bodyIssue(9, "PostHog/charts")], prRepo: posthog) == "#174 +1")
      #expect(label([bodyIssue(1), bodyIssue(2), bodyIssue(3)], prRepo: posthog) == "#1 +2")
    }

    @Test func firstIssueInAnotherRepoShowsItsRepo() {
      #expect(label([bodyIssue(9, "PostHog/charts")], prRepo: posthog) == "PostHog/charts#9")
    }

    @Test func aGitLabIssueBesideAGitHubPRShowsItsHost() {
      let gitlab = SessionIssue(repo: posthog, number: 174, via: .set, host: "gitlab.com")
      #expect(label([gitlab], prRepo: posthog) == "gitlab.com/PostHog/posthog#174")
      #expect(label([gitlab], prRepo: posthog, prHost: "gitlab.com") == "#174")
    }

    @Test(arguments: ["posthog/posthog", "POSTHOG/POSTHOG", "PostHog/PostHog"])
    func firstIssueInThePRsRepoMatchesWithoutRegardToCase(_ prRepo: String) {
      #expect(label([bodyIssue(174)], prRepo: prRepo) == "#174")
    }

    @Test func branchIssueWithoutAPRShowsItsNumber() {
      #expect(label([branchIssue], prRepo: nil) == "#123")
    }

    @Test func anIssueInTheRepoOfASessionWithoutAPRShowsItsNumber() {
      var s = session([bodyIssue(174)], prRepo: nil)
      #expect(IssueBadge.label(for: s) == "PostHog/posthog#174")

      s.repository = posthog
      #expect(IssueBadge.label(for: s) == "#174")
    }

    @Test func noIssuesGiveAnEmptyLabel() {
      #expect(label([], prRepo: posthog) == "")
    }
  }

  @Suite struct Tooltip {
    @Test func namesTheIssueAndThePRBody() {
      #expect(tooltip([bodyIssue(174)], prRepo: posthog) == "Issue #174 (PR body)")
    }

    @Test func namesTheBranchName() {
      #expect(tooltip([branchIssue], prRepo: nil) == "Issue #123 (branch name)")
    }

    @Test func namesAnIssueSetByHand() {
      let set = SessionIssue(repo: posthog, number: 5, via: .set, url: "https://github.com/PostHog/posthog/issues/5")

      #expect(tooltip([set], prRepo: posthog).hasPrefix("Issue #5 ("))
    }

    @Test func listsEveryIssueOnePerLine() {
      let text = tooltip([bodyIssue(174), bodyIssue(9, "PostHog/charts")], prRepo: posthog)

      #expect(text == "Issue #174 (PR body)\nIssue PostHog/charts#9 (PR body)")
    }
  }

  @Suite struct Link {
    @Test func linkIsTheFirstIssuesLink() {
      let issues = [bodyIssue(174), bodyIssue(9, "PostHog/charts")]

      #expect(IssueBadge.link(for: issues) == URL(string: "https://github.com/PostHog/posthog/issues/174"))
    }

    @Test func firstIssueWithoutAURLHasNoLinkEvenWhenALaterOneHas() {
      #expect(IssueBadge.link(for: [branchIssue, bodyIssue(174)]) == nil)
    }

    @Test func noIssuesHaveNoLink() {
      #expect(IssueBadge.link(for: []) == nil)
    }

    /// Any local process can record a `pr` event, and the app opens the link
    /// with NSWorkspace, so a decoded url that isn't https gives no link.
    @Test(arguments: [
      "file:///tmp/x", "http://github.com/PostHog/posthog/issues/174", "javascript:alert(1)", "",
      "/Applications/Calculator.app",
    ])
    func urlThatIsNotHttpsGivesNoLink(_ url: String) throws {
      let json: JSON = ["repo": .string(posthog), "number": 174, "via": "body", "url": .string(url)]
      let issue = try JSONCoding.convert(json, to: SessionIssue.self)

      #expect(IssueBadge.link(for: [issue]) == nil)
    }
  }
}
