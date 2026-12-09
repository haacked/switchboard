import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private func issue(_ number: Int, host: String?, source: IssueSource, assignees: [String] = []) -> InboxIssue {
  InboxIssue(
    repo: "acme/ledger", number: number, title: "Invoice PDF currency",
    url: Issues.url(repo: "acme/ledger", number: number, host: host) ?? "", assignees: assignees,
    createdAt: "2026-11-01T10:00:00Z", updatedAt: "2026-11-10T10:00:00Z", sources: [source.key], host: host)
}

/// A `Service` in a temporary home whose config.json lists `sources`. The service never loads, so it starts no tmux
/// server and no claude.
private func withIssueService(sources: [IssueSource], _ body: (Service) throws -> Void) throws {
  let home = Home(path: try makeShortTempFolder())
  defer { try? FileManager.default.removeItem(atPath: home.path) }
  let config = JSON.object(["claude": "/usr/bin/false", "issues": ["sources": try JSON(encoding: sources)]])
  try config.text.write(toFile: home.config, atomically: true, encoding: .utf8)
  try body(try Service(home: home, sbPath: "/usr/bin/true"))
}

/// A GitHub and a GitLab source or issue with the same path and number stay apart in sbd's requests.
@Suite struct IssueForgeServiceTests {
  @Test(arguments: [nil, "bug"] as [String?])
  func removingAGitLabSourceKeepsTheGitHubSourceAndItsIssues(_ label: String?) throws {
    let github = IssueSource(name: "acme/ledger", label: label)
    let gitlab = IssueSource(name: "acme/ledger", label: label, host: "gitlab.com")
    try withIssueService(sources: [github, gitlab]) { service in
      service.queue.sync {
        service.issueCache.issues = [issue(7, host: nil, source: github), issue(7, host: "gitlab.com", source: gitlab)]
      }
      var args: [String: JSON] = ["source": "acme/ledger", "host": "gitlab.com"]
      if let label { args["label"] = .string(label) }

      _ = try service.queue.sync { try service.issuesRequest("issues-source-rm", .object(args)) }

      #expect(service.queue.sync { service.issueSettings.sources } == [github])
      #expect(service.queue.sync { service.issueCache.issues.map(\.id) } == ["acme/ledger#7"])
    }
  }

  @Test func removingAGitHubSourceByNameKeepsTheGitLabSource() throws {
    let github = IssueSource(name: "acme/ledger")
    let gitlab = IssueSource(name: "acme/ledger", host: "gitlab.com")
    try withIssueService(sources: [github, gitlab]) { service in
      _ = try service.queue.sync { try service.issuesRequest("issues-source-rm", ["source": "acme/ledger"]) }

      #expect(service.queue.sync { service.issueSettings.sources } == [gitlab])
    }
  }

  /// The `issues` reply buckets a GitLab issue by the GitLab username and carries the usernames to the app's trust
  /// check.
  @Test func theIssueListUsesTheGitLabUsernames() throws {
    let gitlab = IssueSource(name: "acme/ledger", host: "gitlab.com")
    try withIssueService(sources: [gitlab]) { service in
      service.queue.sync {
        service.issueCache.gitlabViewers = ["gitlab.com": "rkim"]
        service.issueCache.issues = [issue(7, host: "gitlab.com", source: gitlab, assignees: ["rkim"])]
      }

      let reply = try service.queue.sync { try service.issuesRequest("issues", .object([:])) }
      let list = try JSONCoding.decode(IssueList.self, from: reply.text)

      #expect(list.issues.map(\.bucket) == [.mine])
      #expect(list.gitlabViewers == ["gitlab.com": "rkim"])
    }
  }

  @Test func dismissingAGitLabIssueLeavesTheGitHubIssueOfTheSamePath() throws {
    let github = IssueSource(name: "acme/ledger")
    let gitlab = IssueSource(name: "acme/ledger", host: "gitlab.com")
    try withIssueService(sources: [github, gitlab]) { service in
      service.queue.sync {
        service.issueCache.issues = [issue(7, host: nil, source: github), issue(7, host: "gitlab.com", source: gitlab)]
      }

      _ = try service.queue.sync {
        try service.issuesRequest("issues-dismiss", ["issue": "https://gitlab.com/acme/ledger/-/issues/7"])
      }

      let dismissed = service.queue.sync { service.issueCache.dismissed }
      #expect(dismissed["gitlab.com/acme/ledger#7"] != nil)
      #expect(dismissed["acme/ledger#7"] == nil)
    }
  }

  @Test(
    arguments: [
      ["source": "acme/ledger", "host": "gitlab.com"],
      ["sources": [["source": "robin-k/dotkit"], ["source": "acme/ledger", "host": "gitlab.com"]]],
      ["host": "gitlab.com", "sources": [["source": "acme/ledger"]]],
      ["host": "gitlab.com", "sources": []],
    ] as [JSON])
  func addingAGitLabSourceIsRefusedAndAddsNothing(_ args: JSON) throws {
    try withIssueService(sources: []) { service in
      let error = #expect(throws: APIError.self) {
        try service.queue.sync { try service.issuesRequest("issues-source-add", args) }
      }

      #expect(error?.description == "sbd can't add a GitLab source yet")
      #expect(service.queue.sync { service.issueSettings.sources }.isEmpty)
    }
  }

  @Test func aNullHostAddsAGitHubSource() throws {
    try withIssueService(sources: []) { service in
      _ = try service.queue.sync {
        try service.issuesRequest("issues-source-add", ["source": "acme/ledger", "host": .null])
      }

      #expect(service.queue.sync { service.issueSettings.sources } == [IssueSource(name: "acme/ledger")])
    }
  }

  /// hostKey reads `gitlab.example/typo` as `gitlab.example`, so a malformed host must not reach the match.
  @Test(arguments: ["gitlab.example/typo", "gitlab.example:abc"])
  func removingWithAMalformedHostIsRefusedAndRemovesNothing(_ host: String) throws {
    let gitlab = IssueSource(name: "acme/ledger", host: "gitlab.example")
    try withIssueService(sources: [gitlab]) { service in
      let error = #expect(throws: APIError.self) {
        try service.queue.sync {
          try service.issuesRequest("issues-source-rm", ["source": "acme/ledger", "host": .string(host)])
        }
      }

      #expect(error?.description.contains("as a GitLab host") == true)
      #expect(service.queue.sync { service.issueSettings.sources } == [gitlab])
    }
  }

  /// A GitLab source's key starts with its host and a colon, which a request without a host can put in the name.
  @Test(arguments: ["label", "person"])
  func removingByFiltersWithAHostInTheNameKeepsTheGitLabSource(_ filter: String) throws {
    let gitlab = IssueSource(
      name: "acme/ledger", label: filter == "label" ? "bug" : nil, person: filter == "person" ? "bug" : nil,
      host: "gitlab.com")
    try withIssueService(sources: [gitlab]) { service in
      service.queue.sync { service.issueCache.issues = [issue(7, host: "gitlab.com", source: gitlab)] }

      #expect(throws: APIError.self) {
        try service.queue.sync {
          try service.issuesRequest("issues-source-rm", ["source": "gitlab.com:acme/ledger", filter: "bug"])
        }
      }

      #expect(service.queue.sync { service.issueSettings.sources } == [gitlab])
      #expect(service.queue.sync { service.issueCache.issues.map(\.id) } == ["gitlab.com/acme/ledger#7"])
    }
  }

  /// Start looks the checkout up on github.com, so it refuses a GitLab issue before it makes a worktree.
  @Test func startingAGitLabIssueIsRefused() throws {
    let gitlab = IssueSource(name: "acme/ledger", host: "gitlab.com")
    try withIssueService(sources: [gitlab]) { service in
      service.queue.sync { service.issueCache.issues = [issue(7, host: "gitlab.com", source: gitlab)] }

      // issueWorkRequest runs off the state queue and takes it itself.
      let error = #expect(throws: APIError.self) {
        try service.issueWorkRequest("issues-start", ["issue": "https://gitlab.com/acme/ledger/-/issues/7"])
      }

      #expect(error?.description == Issues.gitlabStartRefusal)
    }
  }

  @Test func anIssueMissingFromTheCacheIsNamedAsTheUserWroteIt() throws {
    try withIssueService(sources: []) { service in
      let url = "https://gitlab.com/acme/billing/ledger/-/issues/7"
      let error = #expect(throws: APIError.self) {
        try service.queue.sync { try service.issuesRequest("issues-dismiss", ["issue": .string(url)]) }
      }
      #expect(error?.description == "\(url) isn't among the open issues from the sources. sb poll --all reads them")
    }
  }
}
