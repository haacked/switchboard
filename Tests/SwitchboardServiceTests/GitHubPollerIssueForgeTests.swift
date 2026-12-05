import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// A GitLab source must not go to GitHub: checkedSources leaves it out, so the poll sends no issues query and stores
/// no source error for its path.
@Suite struct GitHubPollerIssueForgeTests {
  @Test func aGitLabSourceSendsNoGitHubRequest() throws {
    let h = try PollerHarness()
    var githubCalls = 0
    h.poller.client.transport = { _ in
      githubCalls += 1
      throw APIError("github should not be called for a GitLab source")
    }
    h.service.queue.sync {
      h.service.issueSettings.sources = [
        IssueSource(name: "acme/billing/ledger", host: "gitlab.com"),
        IssueSource(name: "acme/ledger", host: "gitlab.com"),
      ]
    }

    let error = h.poller.queue.sync { () -> String? in
      var stats = GitHubPoller.Stats()
      return h.poller.refreshIssues(all: true, now: nowMs(), stats: &stats)
    }

    #expect(error == nil)
    #expect(githubCalls == 0)
    #expect(h.service.queue.sync { h.service.issueCache.sourceErrors }.isEmpty)
  }
}
