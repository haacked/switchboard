import Foundation
import SwitchboardCore
import Testing
import os

@testable import SwitchboardService

/// GitLab reads go through the GitLab client's replaceable transport and a `glab` script, so a merge that
/// drops the head sha, or a 500 treated as a missing merge request, fails here.
@Suite struct GitHubPollerGitLabTests {
  private let page = "https://gitlab.com/acme/widgets/-/merge_requests/4"

  @Test func mergeSendsTheHeadShaAndIgnoresTheEnvironmentToken() throws {
    let h = try PollerHarness(glabBody: strip)
    h.poller.gitlabClient.environment = { ["GITLAB_TOKEN": "secret"] }
    var header: String?
    var body: String?
    var method: String?
    var path: String?
    h.poller.gitlabClient.transport = { req in
      header = req.value(forHTTPHeaderField: "Authorization")
      body = String(decoding: req.httpBody ?? Data(), as: UTF8.self)
      method = req.httpMethod
      path = req.url?.path(percentEncoded: true)
      return (200, [:], Data(#"{"state":"merged"}"#.utf8))
    }
    try h.poller.mergeGitLab(mr())
    #expect(header == "Bearer good-token")
    #expect(body?.contains("\"sha\":\"abc123\"") == true)
    #expect(method == "PUT")
    #expect(path?.hasSuffix("/projects/acme%2Fwidgets/merge_requests/4/merge") == true)
  }

  @Test func aFailedGlabFallsBackToConfigEnv() throws {
    let h = try PollerHarness(glabBody: "echo no >&2\nexit 1\n", env: ["GITLAB_TOKEN": "from-config"])
    var header: String?
    h.poller.gitlabClient.transport = { req in
      header = req.value(forHTTPHeaderField: "Authorization")
      return (200, [:], Data(#"{"state":"merged"}"#.utf8))
    }
    try h.poller.mergeGitLab(mr())
    #expect(header == "Bearer from-config")
  }

  @Test func aServerErrorIsNotAMissingMergeRequest() throws {
    let h = try signedIn()
    let id = page
    h.poller.store(stored(id), comments: [], polled: 1)
    var calls = 0
    h.poller.gitlabClient.transport = { _ in
      calls += 1
      return (500, [:], Data(#"{"message":"no"}"#.utf8))
    }
    #expect(h.poller.readGitLab([id], now: 2).isEmpty)
    #expect(calls == 1)
    #expect(h.poller.prs[id]?.pr.headSha == "head1")
  }

  @Test func aMissingMergeRequestIsReportedGone() throws {
    let h = try signedIn()
    h.poller.gitlabClient.transport = { _ in (404, [:], Data()) }
    #expect(h.poller.readGitLab([page], now: 2) == [page])
  }

  @Test func anUnreachableHostIsSkippedUntilThePauseEnds() throws {
    let h = try signedIn()
    let calls = OSAllocatedUnfairLock(initialState: 0)
    h.poller.gitlabClient.transport = { _ in
      calls.withLock { $0 += 1 }
      throw URLError(.cannotConnectToHost)
    }
    _ = h.poller.readGitLab([page], now: 1)
    _ = h.poller.readGitLab([page], now: 2)
    #expect(calls.withLock { $0 } == 1)
  }

  /// A GitHub lookup that throws skips the GitHub status reads, as it does with no merge request, and still looks up
  /// and reads the merge request.
  @Test func aGitHubFailureStillReadsTheMergeRequest() throws {
    let h = try signedIn()
    let gitlab = "\(h.home.path)/gitlab"
    let github = "\(h.home.path)/github"
    try gitRepo(gitlab, origin: "https://gitlab.com/acme/widgets.git")
    try gitRepo(github, origin: "https://github.com/acme/widgets.git")
    h.service.queue.sync {
      h.service.entries["gl"] = Service.Entry(session: session("gl", cwd: gitlab))
      var gh = Service.Entry(session: session("gh", cwd: github))
      let pr = cachePR()
      gh.facts.pr = pr
      h.service.entries["gh"] = gh
      h.poller.store(pr, comments: [], polled: 1)
    }
    var statusReads = 0
    var leaked = false
    let transport: (URLRequest) throws -> (Int, [String: String], Data) = { req in
      let url = try #require(req.url)
      if url.host == "127.0.0.1" {
        let body = String(decoding: req.httpBody ?? Data(), as: UTF8.self)
        if body.contains("query Status") {
          statusReads += 1
          leaked = leaked || body.contains(page)
        }
        throw APIError("github down")
      }
      return try gitlabReply(url)
    }
    h.poller.client.transport = transport
    h.poller.gitlabClient.transport = transport

    let result = h.poller.poll(all: true)

    #expect(statusReads == 0)
    #expect(!leaked)
    #expect(result["error"]?.string?.contains("github down") == true)
    let pr = try #require(h.poller.prs[page]?.pr)
    #expect(pr.number == 4)
    #expect(pr.defaultBranch == "main")
    #expect(pr.headSha == "abc")
  }

  @Test func anOpenMergeRequestFromAnotherForkDoesNotHideOurs() throws {
    let h = try signedIn()
    h.poller.gitlabClient.transport = { req in try forkHidesOurs(try #require(req.url)) }
    let key = PRKey.gitlabBranch(
      host: "gitlab.com", project: "acme/widgets", branch: "feature", source: "acme/widgets")

    let found = h.poller.lookUpGitLab([key])

    #expect(found[key] == page)
  }

  @Test func aSameNamedBranchOnManyForksDoesNotHideOursOnALaterPage() throws {
    let h = try signedIn()
    let fork = #"{"iid":5,"state":"opened","source_project_id":99,"source_branch":"feature"}"#
    let ours = #"{"iid":4,"state":"opened","source_project_id":7,"source_branch":"feature"}"#
    let pages = OSAllocatorPagesProbe()
    h.poller.gitlabClient.transport = { req in
      let url = try #require(req.url)
      let path = url.path(percentEncoded: true)
      if path.hasSuffix("/projects/acme%2Fwidgets") {
        return (200, [:], Data(#"{"id":7,"default_branch":"main"}"#.utf8))
      }
      let query = url.query ?? ""
      pages.record(query)
      if query.contains("&page=1&") {
        return (200, [:], Data("[\(Array(repeating: fork, count: 100).joined(separator: ","))]".utf8))
      }
      return (200, [:], Data("[\(ours)]".utf8))
    }
    let key = PRKey.gitlabBranch(
      host: "gitlab.com", project: "acme/widgets", branch: "feature", source: "acme/widgets")

    let found = h.poller.lookUpGitLab([key])

    #expect(found[key] == page)
    #expect(pages.queries.contains { $0.contains("&page=2&") })
  }

  @Test func aGitLabComTokenIsNotSentToAnotherHost() throws {
    let h = try PollerHarness(glabBody: "echo no >&2\nexit 1\n", env: ["GITLAB_TOKEN": "from-config"])
    var calls = 0
    h.poller.gitlabClient.transport = { _ in
      calls += 1
      return (200, [:], Data())
    }

    _ = h.poller.readGitLab(["https://gitlab.example.com/acme/widgets/-/merge_requests/4"], now: 1)

    #expect(calls == 0)
  }

  @Test func glabsRootTokenIsNotSentToAHostWithNoTokenOfItsOwn() throws {
    let h = try PollerHarness(glabBody: "echo shared-token\n", glabRoot: "shared-token")
    var calls = 0
    h.poller.gitlabClient.transport = { _ in
      calls += 1
      return (200, [:], Data())
    }

    _ = h.poller.readGitLab(["https://gitlab.example.com/acme/widgets/-/merge_requests/4"], now: 1)

    #expect(calls == 0)
  }

  @Test func aHostTokenThatDiffersFromTheRootTokenIsUsed() throws {
    let h = try PollerHarness(glabBody: "echo host-token\n", glabRoot: "root-token")
    var header: String?
    h.poller.gitlabClient.transport = { req in
      header = req.value(forHTTPHeaderField: "Authorization")
      return (200, [:], Data(#"{"state":"merged"}"#.utf8))
    }

    try h.poller.mergeGitLab(mr())

    #expect(header == "Bearer host-token")
  }

  @Test func aRejectedTokenIsRetriedOnceWithTheNextToken() throws {
    let h = try PollerHarness(glabBody: glabTokens)
    var headers: [String] = []
    h.poller.gitlabClient.transport = { req in
      let header = req.value(forHTTPHeaderField: "Authorization") ?? ""
      headers.append(header)
      if header == "Bearer first-token" { return (401, [:], Data(#"{"message":"401"}"#.utf8)) }
      return (200, [:], Data(#"{"state":"merged"}"#.utf8))
    }

    try h.poller.mergeGitLab(mr())

    #expect(headers == ["Bearer first-token", "Bearer second-token"])
  }

  @Test func aRateLimitSkipsTheNextRequestUntilThePauseEnds() throws {
    let h = try signedIn()
    let calls = OSAllocatedUnfairLock(initialState: 0)
    h.poller.gitlabClient.transport = { _ in
      calls.withLock { $0 += 1 }
      return (429, ["retry-after": "15"], Data())
    }

    _ = h.poller.readGitLab([page], now: 1)
    let pause = h.poller.gitlabClient.pausedUntil
    #expect(pause > nowMs() + 10_000)
    #expect(pause < nowMs() + 20_000)
    _ = h.poller.readGitLab([page], now: 2)

    #expect(calls.withLock { $0 } == 1)
  }

  @Test func aRemoteHostDoesNotReadAGitLabProjectItMayReadOnGitHub() throws {
    let h = try PollerHarness(
      glabBody: "echo good-token\n",
      hosts: ["mini": ["kind": "ssh", "destination": "haacked@mini.local", "repos": ["acme/widgets": "~/widgets"]]])
    var calls = 0
    h.poller.gitlabClient.transport = { _ in
      calls += 1
      return (200, [:], Data())
    }
    h.poller.queue.sync {
      var tracked = GitHubPoller.Tracked(transcript: .init(claudeSessionId: "u-m1"))
      tracked.host = "mini"
      tracked.branch.key = .gitlabBranch(
        host: "gitlab.com", project: "acme/widgets", branch: "feature", source: "acme/widgets")
      h.poller.tracked["m1"] = tracked
    }
    h.service.queue.sync {
      var s = session("m1", cwd: "/srv/repo")
      s.host = "mini"
      h.service.entries["m1"] = Service.Entry(session: s)
    }

    _ = h.poller.poll(all: true)

    #expect(calls == 0)
    #expect(h.poller.prs[page] == nil)
  }

  @Test func anMRURLAndABareNumberInAGitLabSessionResolveToGitLab() throws {
    let h = try signedIn()
    let recorded = "https://gitlab.com/acme/widgets/-/merge_requests/9"
    h.poller.queue.sync {
      var branch = GitHubPoller.Tracked(transcript: .init(claudeSessionId: "u-branch"))
      branch.branch.key = .gitlabBranch(
        host: "gitlab.com", project: "acme/widgets", branch: "feature", source: "acme/widgets")
      h.poller.tracked["branch"] = branch
      var stored = GitHubPoller.Tracked(transcript: .init(claudeSessionId: "u-stored"))
      stored.recordedPRId = recorded
      h.poller.tracked["stored"] = stored
    }
    h.service.queue.sync {
      var url = session("url", cwd: h.home.path)
      url.waits = [
        Wait(
          id: "url", kind: .merge,
          pr: Wait.PullRequest(repository: "acme/widgets", number: 4, host: "gitlab.com"), created: 1)
      ]
      var bare = session("branch", cwd: h.home.path)
      bare.waits = [Wait(id: "bare", kind: .ci, pr: Wait.PullRequest(number: 12), created: 1)]
      var missing = session("stored", cwd: h.home.path)
      missing.waits = [Wait(id: "missing", kind: .ci, pr: Wait.PullRequest(number: 8), created: 1)]
      h.service.entries["url"] = Service.Entry(session: url)
      h.service.entries["branch"] = Service.Entry(session: bare)
      h.service.entries["stored"] = Service.Entry(session: missing)
    }

    let keys = h.poller.queue.sync { h.poller.interests().keys }

    #expect(keys.contains(.gitlabNumber(host: "gitlab.com", project: "acme/widgets", number: 4)))
    #expect(keys.contains(.gitlabNumber(host: "gitlab.com", project: "acme/widgets", number: 12)))
    #expect(keys.contains(.gitlabNumber(host: "gitlab.com", project: "acme/widgets", number: 8)))
  }

  @Test func aGitHubFollowUpAndAGitLabFollowUpWithTheSamePathBothStay() throws {
    let h = try signedIn()
    h.service.queue.sync {
      h.service.entries["gh"] = Service.Entry(session: followup("gh", host: nil))
      h.service.entries["gl"] = Service.Entry(session: followup("gl", host: "gitlab.com"))
    }

    let interest = h.poller.queue.sync { h.poller.interests() }

    #expect(interest.merges.count == 2)
    #expect(interest.keys.contains(.number(repo: "acme/widgets", number: 12)))
    #expect(interest.keys.contains(.gitlabNumber(host: "gitlab.com", project: "acme/widgets", number: 12)))
  }

  @Test func aRemoteHostDoesNotReadAnMRURLItMayReadOnGitHub() throws {
    let h = try PollerHarness(
      glabBody: "echo good-token\n",
      hosts: ["mini": ["kind": "ssh", "destination": "haacked@mini.local", "repos": ["acme/widgets": "~/widgets"]]])
    var calls = 0
    h.poller.gitlabClient.transport = { _ in
      calls += 1
      return (200, [:], Data())
    }
    h.service.queue.sync {
      var s = session("m1", cwd: "/srv/repo")
      s.host = "mini"
      s.waits = [
        Wait(
          id: "url", kind: .merge,
          pr: Wait.PullRequest(repository: "acme/widgets", number: 4, host: "gitlab.com"), created: 1)
      ]
      h.service.entries["m1"] = Service.Entry(session: s)
    }

    let keys = h.poller.queue.sync { h.poller.interests().keys }
    _ = h.poller.poll(all: true)

    #expect(!keys.contains { $0.isGitLab })
    #expect(calls == 0)
  }

  @Test func aRejectedTokenThatDoesNotChangeSkipsTheNextRead() throws {
    let h = try PollerHarness(glabBody: "echo same-token\n")
    let calls = OSAllocatedUnfairLock(initialState: 0)
    h.poller.gitlabClient.transport = { _ in
      calls.withLock { $0 += 1 }
      return (401, [:], Data(#"{"message":"401"}"#.utf8))
    }

    _ = h.poller.readGitLab([page], now: 1)
    _ = h.poller.readGitLab([page], now: 2)

    #expect(calls.withLock { $0 } == 1)
  }

  @Test func aHostWithNoTokenSkipsGlabUntilThePauseEnds() throws {
    let h = try PollerHarness(glabBody: glabRuns)
    h.poller.gitlabClient.transport = { _ in (200, [:], Data()) }

    _ = h.poller.readGitLab([page], now: 1)
    _ = h.poller.readGitLab([page], now: 2)

    let runs = try String(contentsOfFile: "\(h.home.path)/runs", encoding: .utf8)
    #expect(runs.trimmingCharacters(in: .whitespacesAndNewlines) == "1")
  }

  @Test func aStackedMergeRequestDoesNotDependOnAGitHubPullRequest() throws {
    let h = try signedIn()
    let stacked = openPR(number: 8, head: "stacked", base: "feature", gitlab: true)
    let gitLabBase = openPR(number: 4, head: "feature", base: "main", gitlab: true)
    let github = openPR(number: 7, head: "feature", base: "main", gitlab: false)
    let githubStacked = openPR(number: 9, head: "stacked", base: "feature", gitlab: false)
    let site = h.service.site(for: session("s", cwd: h.home.path))
    func watch(_ id: String, _ pr: PullRequest, edges: [Dependency] = []) -> GitHubPoller.Watched {
      var facts = SessionFacts()
      facts.pr = pr
      facts.dependencies = edges
      return GitHubPoller.Watched(
        id: id, cwd: h.home.path, claudeSessionId: "u-\(id)", agent: .claude, configDir: "", site: site, branch: nil,
        kind: .work,
        facts: facts)
    }
    let owned = [("base", gitLabBase), ("gh", github)].map { (id: $0.0, pr: $0.1) }
    let stackedEdges = h.poller.dependencies(of: watch("stacked", stacked), stacked, owned: owned, recorded: [])
    let githubEdges = h.poller.dependencies(
      of: watch("above", githubStacked), githubStacked, owned: owned, recorded: [])
    let mrEdge = Dependency(via: .stack, repo: "acme/widgets", number: 6, base: "feature", state: .open)
    let holding = Dependency(via: .stack, repo: "acme/widgets", number: 7, base: "feature", state: .open)
    let keys = h.poller.dependencyKeys([
      watch("stacked", stacked, edges: [mrEdge]), watch("gh", github, edges: [holding]),
    ])

    #expect(stackedEdges.map(\.number) == [4])
    #expect(githubEdges.map(\.number) == [7])
    #expect(!keys.contains(.number(repo: "acme/widgets", number: 6)))
    #expect(keys.contains(.number(repo: "acme/widgets", number: 7)))
    #expect(!keys.contains { $0.isGitLab })
  }

  @Test func anMRURLDoesNotMatchAGitHubPullRequestWithTheSameNumber() throws {
    let h = try signedIn()
    let id = try h.service.queue.sync {
      var github = Service.Entry(session: session("gh", cwd: h.home.path))
      github.facts.pr = openPR(number: 7, head: "feature", base: "main", gitlab: false)
      var gitlab = Service.Entry(session: session("gl", cwd: h.home.path))
      gitlab.facts.pr = openPR(number: 7, head: "feature", base: "main", gitlab: true)
      h.service.entries["gh"] = github
      h.service.entries["gl"] = gitlab
      return (
        try h.service.sessionByPR(["pr": .number(7), "repository": .string("acme/widgets")]),
        try h.service.sessionByPR(
          ["pr": .number(7), "repository": .string("acme/widgets"), "host": .string("gitlab.com")])
      )
    }

    #expect(id.0 == "gh")
    #expect(id.1 == "gl")
  }

  @Test func aMergeWaitOnAGitLabMergeRequestDoesNotMerge() throws {
    let h = try PollerHarness(glabBody: "echo good-token\n", mergeRepos: ["acme/widgets"])
    var calls = 0
    h.poller.gitlabClient.transport = { _ in
      calls += 1
      return (200, [:], Data())
    }
    h.service.queue.sync {
      var entry = Service.Entry(session: session("s", cwd: h.home.path))
      entry.facts.pr = openPR(number: 4, head: "feature", base: "main", gitlab: true)
      h.service.entries["s"] = entry
    }
    let wait = Wait(id: "w", kind: .merge, session: Wait.SessionTarget(id: "s", name: "s"), created: 1)

    let outcome = try h.service.runMerge("holder", wait)

    guard case .judgment(let question, _, _) = outcome else {
      Issue.record("expected a judgment, got \(outcome)")
      return
    }
    #expect(question.contains("doesn't merge a GitLab merge request"))
    #expect(calls == 0)
    #expect(h.service.queue.sync { h.service.entries["s"]?.facts.currentMerge } == nil)
  }

  @Test func aMergeWaitOnAMergedGitLabMergeRequestFinishesWithoutARecord() throws {
    let h = try PollerHarness(glabBody: "echo good-token\n", mergeRepos: ["acme/widgets"])
    var calls = 0
    h.poller.gitlabClient.transport = { _ in
      calls += 1
      return (200, [:], Data())
    }
    h.service.queue.sync {
      var entry = Service.Entry(session: session("s", cwd: h.home.path))
      var pr = openPR(number: 4, head: "feature", base: "main", gitlab: true)
      pr.state = .merged
      entry.facts.pr = pr
      h.service.entries["s"] = entry
    }
    let wait = Wait(id: "w", kind: .merge, session: Wait.SessionTarget(id: "s", name: "s"), created: 1)

    let outcome = try h.service.runMerge("holder", wait)

    guard case .done(_, let detail, _, let merged) = outcome else {
      Issue.record("expected done, got \(outcome)")
      return
    }
    #expect(detail.hasPrefix("!4"))
    #expect(merged == nil)
    #expect(calls == 0)
  }

  @Test(arguments: ["inf", "nan", "-5", "1e30", "99999999"])
  func aRateLimitWithAnOddRetryAfterPausesForAFiniteTime(_ value: String) throws {
    let h = try signedIn()
    h.poller.gitlabClient.transport = { _ in (429, ["retry-after": value], Data()) }

    _ = h.poller.readGitLab([page], now: 1)
    let pause = h.poller.gitlabClient.pausedUntil

    #expect(pause > nowMs())
    #expect(pause <= nowMs() + 3_600_000)
  }

  @Test func failuresDuringOnePauseCountAsOneOutage() throws {
    let h = try signedIn()
    let client = h.poller.gitlabClient
    let pauses = (0..<4).map { _ in client.recordOutage("gitlab.com") }
    #expect(pauses[0] == 60_000)
    #expect(pauses.allSatisfy { $0 <= 60_000 })
    #expect(client.recordOutage("gitlab.example.com") == 60_000)
  }

  @Test func eachOutageAfterThePauseEndsDoublesTheNextUpToACapAndAnAnswerResetsIt() throws {
    let h = try signedIn()
    let client = h.poller.gitlabClient
    var now: Int64 = 1_000_000
    var pauses: [Int64] = []
    for _ in 0..<6 {
      let pause = client.recordOutage("gitlab.com", now: now)
      pauses.append(pause)
      now += pause + 1
    }
    #expect(pauses == [60_000, 120_000, 240_000, 480_000, 900_000, 900_000])
    client.recordAnswer("gitlab.com")
    #expect(client.recordOutage("gitlab.com", now: now) == 60_000)
  }

  /// The GitHub status read fails after the lookup, so its `catch` runs. The merge request's page never goes into
  /// that query, and the merge request is still read.
  @Test func aStatusReadFailureNeverSendsAMergeRequestToGitHubAndStillReadsIt() throws {
    let h = try signedIn()
    let github = cachePR()
    let mergeRequest = openPR(number: 4, head: "feature", base: "main", gitlab: true)
    h.poller.store(github, comments: [], polled: 1)
    h.poller.store(mergeRequest, comments: [], polled: 1)
    h.service.queue.sync {
      var gh = Service.Entry(session: session("gh", cwd: h.home.path))
      gh.facts.pr = github
      h.service.entries["gh"] = gh
      var gl = Service.Entry(session: session("gl", cwd: h.home.path))
      gl.facts.pr = mergeRequest
      h.service.entries["gl"] = gl
    }
    var statusReads = 0
    var leaked = false
    let transport: (URLRequest) throws -> (Int, [String: String], Data) = { req in
      let url = try #require(req.url)
      if url.host == "127.0.0.1" {
        let body = String(decoding: req.httpBody ?? Data(), as: UTF8.self)
        if body.contains("query Status") {
          statusReads += 1
          leaked = leaked || body.contains(page)
        }
        throw APIError("github down")
      }
      return try gitlabReply(url)
    }
    h.poller.client.transport = transport
    h.poller.gitlabClient.transport = transport

    let result = h.poller.poll(all: true)

    #expect(statusReads == 1)
    #expect(!leaked)
    #expect(result["error"]?.string?.contains("github down") == true)
    #expect(h.poller.prs[page]?.pr.headSha == "abc")
  }

  @Test func aDependsOnLineNeverTakesItsSessionFromAMergeRequestOfTheSamePath() throws {
    let h = try signedIn()
    var github = openPR(number: 8, head: "stacked", base: "main", gitlab: false)
    github.dependsOn = [DependencyRef(repo: "acme/widgets", number: 4)]
    let mergeRequest = openPR(number: 4, head: "feature", base: "main", gitlab: true)
    let site = h.service.site(for: session("s", cwd: h.home.path))
    var facts = SessionFacts()
    facts.pr = github
    let watch = GitHubPoller.Watched(
      id: "gh", cwd: h.home.path, claudeSessionId: "u-gh", agent: .claude, configDir: "", site: site, branch: nil,
      kind: .work,
      facts: facts)

    let edges = h.poller.dependencies(
      of: watch, github, owned: [(id: "gl", pr: mergeRequest)], recorded: [])

    #expect(edges.count == 1)
    #expect(edges.first?.session == nil)
  }

  /// A transport that holds each merge request read until a second one starts, and records how many ran at once.
  private func overlapProbe() -> (transport: (URLRequest) throws -> (Int, [String: String], Data), peak: () -> Int) {
    let state = OSAllocatedUnfairLock(initialState: (inFlight: 0, peak: 0, started: 0))
    let transport: (URLRequest) throws -> (Int, [String: String], Data) = { req in
      let path = try #require(req.url).path(percentEncoded: true)
      if path.hasSuffix("/approvals") {
        return (200, [:], Data(#"{"approvals_required":0,"approved":true}"#.utf8))
      }
      if path.hasSuffix("/projects/acme%2Fwidgets") {
        return (200, [:], Data(#"{"id":7,"default_branch":"main"}"#.utf8))
      }
      state.withLock {
        $0.inFlight += 1
        $0.peak = max($0.peak, $0.inFlight)
        $0.started += 1
      }
      let deadline = Date().addingTimeInterval(2)
      while state.withLock({ $0.started }) < 2, Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
      Thread.sleep(forTimeInterval: 0.05)
      state.withLock { $0.inFlight -= 1 }
      let iid = path.split(separator: "/").last.flatMap { Int($0) } ?? 4
      let body = #"{"iid":\#(iid),"state":"opened","sha":"abc","detailed_merge_status":"mergeable"}"#
      return (200, [:], Data(body.utf8))
    }
    return (transport, { state.withLock { $0.peak } })
  }

  @Test func mergeRequestReadsOverlapButStayUnderTheCap() throws {
    let h = try signedIn()
    let probe = overlapProbe()
    h.poller.gitlabClient.transport = probe.transport
    let pages = (4...8).map { "https://gitlab.com/acme/widgets/-/merge_requests/\($0)" }

    _ = h.poller.readGitLab(pages, now: 1)

    #expect(probe.peak() >= 2)
    #expect(probe.peak() <= 4)
  }

  @Test func landPRMergesAGitLabMergeRequest() throws {
    let h = try signedIn()
    var body = ""
    var method: String?
    var path: String?
    h.poller.gitlabClient.transport = { req in
      body = String(decoding: req.httpBody ?? Data(), as: UTF8.self)
      method = req.httpMethod
      path = req.url?.path(percentEncoded: true)
      return (200, [:], Data(#"{"state":"merged"}"#.utf8))
    }
    try doneSession(h)

    let attempt = try h.service.landPR("s", pr: mr(), method: .merge)

    #expect(attempt.result == .merged)
    #expect(body.contains("\"sha\":\"abc123\""))
    #expect(method == "PUT")
    #expect(path?.hasSuffix("/projects/acme%2Fwidgets/merge_requests/4/merge") == true)
  }

  @Test func landPRRecordsARefusedGitLabMerge() throws {
    let h = try signedIn()
    h.poller.gitlabClient.transport = { _ in
      (405, [:], Data(#"{"message":"405 Method Not Allowed"}"#.utf8))
    }
    try doneSession(h)

    #expect(throws: (any Error).self) { try h.service.landPR("s", pr: mr(), method: .merge) }

    let merge = h.service.queue.sync { h.service.entries["s"]?.facts.currentMerge }
    #expect(merge?.result == .failed)
    #expect(merge?.error?.contains("405") == true)
  }

  private func doneSession(_ h: PollerHarness) throws {
    var s = session("s", cwd: h.home.path)
    s.done = true
    h.service.queue.sync {
      var entry = Service.Entry(session: s)
      entry.facts.pr = mr()
      h.service.entries["s"] = entry
    }
  }

  @Test func aRemoteHostDoesNotReadABareNumberAsAGitHubPullRequest() throws {
    let h = try PollerHarness(
      glabBody: "echo good-token\n",
      hosts: ["mini": ["kind": "ssh", "destination": "haacked@mini.local", "repos": ["acme/widgets": "~/widgets"]]])
    h.poller.queue.sync {
      var tracked = GitHubPoller.Tracked(transcript: .init(claudeSessionId: "u-m1"))
      tracked.branch.key = .gitlabBranch(
        host: "gitlab.com", project: "acme/widgets", branch: "feature", source: "acme/widgets")
      h.poller.tracked["m1"] = tracked
    }
    h.service.queue.sync {
      var s = session("m1", cwd: "/srv/repo")
      s.host = "mini"
      s.waits = [Wait(id: "bare", kind: .ci, pr: Wait.PullRequest(number: 12), created: 1)]
      h.service.entries["m1"] = Service.Entry(session: s)
    }

    let interest = h.poller.queue.sync { h.poller.interests() }

    #expect(interest.waits.map(\.wait.id) == ["bare"])
    #expect(interest.keys.isEmpty)
  }

  @Test func aConfiguredGitLabHostIsReadAsGitLab() throws {
    let h = try PollerHarness(glabBody: "echo good-token\n", gitlabHosts: ["https://git.example.com"])
    let dir = "\(h.home.path)/repo"
    try gitRepo(dir, origin: "https://git.example.com/acme/widgets.git")
    let site = h.service.site(for: session("s", cwd: dir))
    let watch = GitHubPoller.Watched(
      id: "s", cwd: dir, claudeSessionId: "u-s", agent: .claude, configDir: "", site: site, branch: "feature",
      kind: .work,
      facts: SessionFacts())
    var shared = GitHubPoller.Shared()

    let key = h.poller.queue.sync {
      h.poller.refreshLocal(watch, all: true, now: 1, shared: &shared)
      return h.poller.tracked["s"]?.branch.key
    }

    #expect(
      key == .gitlabBranch(host: "git.example.com", project: "acme/widgets", branch: "feature", source: "acme/widgets"))
  }

  @Test func aRemoteSessionDoesNotRecordItsMergeRequest() throws {
    let h = try PollerHarness(
      glabBody: "echo good-token\n",
      hosts: ["mini": ["kind": "ssh", "destination": "haacked@mini.local", "repos": ["acme/widgets": "~/widgets"]]])
    let site = NamedGitSite()
    func recorded(_ id: String, _ pr: PullRequest) -> GitHubPoller.Tracked? {
      var facts = SessionFacts()
      facts.pr = pr
      let watch = GitHubPoller.Watched(
        id: id, cwd: h.home.path, claudeSessionId: "u-\(id)", agent: .claude, configDir: "", site: site, branch: nil,
        kind: .work,
        facts: facts)
      var shared = GitHubPoller.Shared()
      return h.poller.queue.sync {
        h.poller.refreshLocal(watch, all: false, now: 1, shared: &shared)
        return h.poller.tracked[id]
      }
    }

    let github = try #require(recorded("gh", openPR(number: 4, head: "feature", base: "main", gitlab: false)))
    let gitlab = try #require(recorded("mr", openPR(number: 4, head: "feature", base: "main", gitlab: true)))

    #expect(github.recordedPRId == "PR_7")
    #expect(gitlab.recordedPRId == nil)
  }

  @Test func aProjectWithMergeTrainsStoresTheFlag() throws {
    let h = try signedIn()
    h.poller.gitlabClient.transport = { req in
      let url = try #require(req.url)
      if url.path(percentEncoded: true).hasSuffix("/projects/acme%2Fwidgets") {
        return (200, [:], Data(#"{"id":7,"default_branch":"main","merge_trains_enabled":true}"#.utf8))
      }
      return try gitlabReply(url)
    }

    _ = h.poller.readGitLab([page], now: 1)

    #expect(h.poller.prs[page]?.pr.mergeTrain == true)
  }

  @Test func aFailedApprovalsReadLeavesTheDecisionUnread() throws {
    let h = try signedIn()
    h.poller.gitlabClient.transport = { req in
      let url = try #require(req.url)
      if url.path(percentEncoded: true).hasSuffix("/approvals") { return (500, [:], Data()) }
      return try gitlabReply(url)
    }

    _ = h.poller.readGitLab([page], now: 1)

    #expect(h.poller.prs[page]?.pr.reviewDecisionRead == nil)
  }

  @Test func noApprovalsEndpointMeansNoReviewNeeded() throws {
    let h = try signedIn()
    h.poller.gitlabClient.transport = { req in
      let url = try #require(req.url)
      if url.path(percentEncoded: true).hasSuffix("/approvals") { return (404, [:], Data()) }
      return try gitlabReply(url)
    }

    _ = h.poller.readGitLab([page], now: 1)

    #expect(h.poller.prs[page]?.pr.reviewDecisionRead == true)
    #expect(h.poller.prs[page]?.pr.reviewDecision == nil)
  }

  @Test func aNamedHostGetsTheEnvironmentToken() throws {
    let h = try PollerHarness(
      glabBody: "echo no >&2\nexit 1\n",
      env: ["GITLAB_HOST": "https://gitlab.example.com", "GITLAB_TOKEN": "from-host"])
    var header: String?
    h.poller.gitlabClient.transport = { req in
      header = req.value(forHTTPHeaderField: "Authorization")
      return (200, [:], Data(#"{"iid":4,"state":"opened","sha":"abc"}"#.utf8))
    }

    _ = h.poller.readGitLab(["https://gitlab.example.com/acme/widgets/-/merge_requests/4"], now: 1)

    #expect(header == "Bearer from-host")
  }

  @Test func aNamedHostWithAPortGetsTheEnvironmentTokenOnThatPortOnly() throws {
    let h = try PollerHarness(
      glabBody: "echo no >&2\nexit 1\n",
      env: ["GITLAB_HOST": "https://gitlab.example.com:8443", "GITLAB_TOKEN": "from-host"])
    let seen = OSAllocatorPagesProbe()
    h.poller.gitlabClient.transport = { req in
      seen.record(
        "\(req.url?.host ?? ""):\(req.url?.port ?? 0) \(req.value(forHTTPHeaderField: "Authorization") ?? "none")")
      return (200, [:], Data(#"{"iid":4,"state":"opened","sha":"abc"}"#.utf8))
    }

    _ = h.poller.readGitLab(["https://gitlab.example.com:8443/acme/widgets/-/merge_requests/4"], now: 1)
    _ = h.poller.readGitLab(["https://gitlab.example.com:9443/acme/widgets/-/merge_requests/5"], now: 1)

    #expect(seen.queries.contains("gitlab.example.com:8443 Bearer from-host"))
    #expect(!seen.queries.contains { $0.contains(":9443") })
  }

  @Test func twoMergeRequestsAreReadTogether() throws {
    let h = try signedIn()
    let other = "https://gitlab.com/acme/widgets/-/merge_requests/5"
    h.poller.gitlabClient.transport = { req in
      let path = try #require(req.url).path(percentEncoded: true)
      if path.hasSuffix("/approvals") {
        return (200, [:], Data(#"{"approvals_required":0,"approved":true}"#.utf8))
      }
      if path.hasSuffix("/projects/acme%2Fwidgets") {
        return (200, [:], Data(#"{"id":7,"default_branch":"main"}"#.utf8))
      }
      let iid = path.hasSuffix("/merge_requests/5") ? 5 : 4
      let body = #"{"iid":\#(iid),"state":"opened","sha":"abc","detailed_merge_status":"mergeable"}"#
      return (200, [:], Data(body.utf8))
    }

    _ = h.poller.readGitLab([page, other], now: 1)

    #expect(h.poller.prs[page]?.pr.number == 4)
    #expect(h.poller.prs[other]?.pr.number == 5)
  }

  @Test func aFailingMergeRequestLogsOnceWhileAnotherOnItsHostReads() throws {
    let h = try signedIn()
    let broken = "https://gitlab.com/acme/widgets/-/merge_requests/5"
    let lines = OSAllocatedUnfairLock(initialState: [String]())
    h.poller.gitlabClient.log = { line in lines.withLock { $0.append(line) } }
    h.poller.gitlabClient.transport = { req in
      let url = try #require(req.url)
      if url.path(percentEncoded: true).hasSuffix("/merge_requests/5") { return (500, [:], Data()) }
      return try gitlabReply(url)
    }

    _ = h.poller.readGitLab([page, broken], now: 1)
    _ = h.poller.readGitLab([page, broken], now: 2)

    #expect(h.poller.prs[page]?.pr.number == 4)
    #expect(lines.withLock { $0 }.count == 1, "\(lines.withLock { $0 })")
  }

  @Test func twoKeysAreLookedUpTogether() throws {
    let h = try signedIn()
    h.poller.gitlabClient.transport = { req in
      let path = try #require(req.url).path(percentEncoded: true)
      return path.hasSuffix("/merge_requests/5") ? (404, [:], Data()) : (200, [:], Data(#"{"iid":4}"#.utf8))
    }
    let four = PRKey.gitlabNumber(host: "gitlab.com", project: "acme/widgets", number: 4)
    let five = PRKey.gitlabNumber(host: "gitlab.com", project: "acme/widgets", number: 5)

    let found = h.poller.lookUpGitLab([four, five])

    #expect(found[four] == .some(page))
    #expect(found[five] == .some(nil))
  }

  @Test func aStackEdgeTakesItsStateFromItsOwnSession() throws {
    let h = try signedIn()
    let merged = openPR(number: 4, head: "feature", base: "main", gitlab: false)
    var mergedOnGitHub = merged
    mergedOnGitHub.state = .merged
    let gitLabBase = openPR(number: 4, head: "feature", base: "main", gitlab: true)
    let stacked = openPR(number: 8, head: "stacked", base: "feature", gitlab: true)
    h.poller.store(mergedOnGitHub, comments: [], polled: 1)
    h.poller.store(gitLabBase, comments: [], polled: 1)
    h.poller.queue.sync {
      var tracked = GitHubPoller.Tracked(transcript: .init(claudeSessionId: "u-base"))
      tracked.transcript.prId = gitLabBase.id
      h.poller.tracked["base"] = tracked
    }
    let site = h.service.site(for: session("s", cwd: h.home.path))
    var facts = SessionFacts()
    facts.pr = stacked
    let watch = GitHubPoller.Watched(
      id: "stacked", cwd: h.home.path, claudeSessionId: "u-stacked", agent: .claude, configDir: "", site: site,
      branch: nil,
      kind: .work, facts: facts)

    let edges = h.poller.dependencies(
      of: watch, stacked, owned: [(id: "base", pr: gitLabBase)], recorded: [])

    #expect(edges.map(\.state) == [.open])
  }

  @Test func aGitHubPullRequestDoesNotProveAGitLabBranch() throws {
    let h = try signedIn()
    let dir = "\(h.home.path)/repo"
    try gitRepo(dir, origin: "https://gitlab.com/acme/widgets.git")
    let setup = """
      git config branch.feature.remote origin &&
      git config branch.feature.merge refs/heads/feature &&
      mkdir -p .git/refs/remotes/origin &&
      echo 'ref: refs/remotes/origin/main' > .git/refs/remotes/origin/HEAD
      """
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", setup]
    p.currentDirectoryURL = URL(fileURLWithPath: dir)
    try p.run()
    p.waitUntilExit()
    try #require(p.terminationStatus == 0)
    var s = session("s", cwd: dir)
    s.branch = "feature"
    let pr = openPR(number: 4, head: "feature", base: "main", gitlab: false)

    let proven = try h.service.provenPR(pr, of: s, in: dir, at: NamedGitSite())

    #expect(proven == nil)
  }

  @Test func aMergeRequestWithoutAReviewWaitReadsNoNotes() throws {
    let h = try signedIn()
    let seen = OSAllocatorPagesProbe()
    h.poller.gitlabClient.transport = { req in
      let url = try #require(req.url)
      seen.record(url.path(percentEncoded: true))
      return try gitlabReply(url)
    }

    _ = h.poller.readGitLab([page], now: 1, reviewed: [:])

    #expect(h.poller.prs[page]?.pr.number == 4)
    #expect(!seen.queries.contains { $0.hasSuffix("/notes") }, "\(seen.queries)")
    #expect(h.poller.prs[page]?.pr.reviews.isEmpty == true)
  }

  @Test func aMergeRequestWithAReviewWaitReadsItsNewestNotes() throws {
    let h = try signedIn()
    let seen = OSAllocatorPagesProbe()
    h.poller.gitlabClient.transport = { req in
      let url = try #require(req.url)
      seen.record("\(url.path(percentEncoded: true))?\(url.query ?? "")")
      return try gitlabReply(url)
    }

    _ = h.poller.readGitLab([page], now: 1, reviewed: [page: 0])

    let notes = seen.queries.filter { $0.contains("/merge_requests/4/notes?") }
    #expect(notes.count == 1, "\(seen.queries)")
    let query = notes.first ?? ""
    #expect(query.contains("sort=desc"), "\(query)")
    #expect(query.contains("order_by=created_at"), "\(query)")
    #expect(query.contains("per_page=100"), "\(query)")
  }

  @Test func theStoredMergeRequestCarriesTheReviewsFromItsNotes() throws {
    let h = try signedIn()
    h.poller.gitlabClient.transport = { req in try gitlabReply(try #require(req.url)) }

    _ = h.poller.readGitLab([page], now: 1, reviewed: [page: 0])

    #expect(
      h.poller.prs[page]?.pr.reviews == [
        Review(author: "bo", state: "COMMENTED", submittedAt: "2026-01-01T00:00:01.000Z"),
        Review(author: "ada", state: "APPROVED", submittedAt: "2026-01-01T00:00:02.000Z"),
      ])
  }

  @Test func onlyTheMergeRequestThatAReviewWaitTargetsReadsItsNotes() throws {
    let h = try signedIn()
    let other = "https://gitlab.com/acme/widgets/-/merge_requests/5"
    let seen = OSAllocatorPagesProbe()
    h.poller.gitlabClient.transport = { req in
      let path = try #require(req.url).path(percentEncoded: true)
      seen.record(path)
      if path.hasSuffix("/notes") { return (200, [:], Data("[]".utf8)) }
      if path.hasSuffix("/approvals") {
        return (200, [:], Data(#"{"approvals_required":0,"approved":true}"#.utf8))
      }
      if path.hasSuffix("/projects/acme%2Fwidgets") {
        return (200, [:], Data(#"{"id":7,"default_branch":"main"}"#.utf8))
      }
      let iid = path.hasSuffix("/merge_requests/5") ? 5 : 4
      return (200, [:], Data(#"{"iid":\#(iid),"state":"opened","sha":"abc"}"#.utf8))
    }

    _ = h.poller.readGitLab([page, other], now: 1, reviewed: [other: 0])

    let notes = seen.queries.filter { $0.hasSuffix("/notes") }
    #expect(notes.count == 1, "\(seen.queries)")
    #expect(notes.allSatisfy { $0.hasSuffix("/merge_requests/5/notes") }, "\(notes)")
  }

  /// A merged read without its notes would settle a review wait as "the PR merged first" while the reviewer's
  /// approval sits in the notes that failed to load. The merge itself still reaches the stored read.
  @Test(arguments: [500, 403, 404])
  func aFailedNotesReadStoresTheMergeRequestAndMarksItsNotesUnread(_ status: Int) throws {
    let h = try signedIn()
    h.poller.gitlabClient.transport = { req in
      let url = try #require(req.url)
      if url.path(percentEncoded: true).hasSuffix("/notes") { return (status, [:], Data(#"{"message":"no"}"#.utf8)) }
      return try gitlabReply(url)
    }

    _ = h.poller.readGitLab([page], now: 1, reviewed: [page: 0])

    #expect(h.poller.prs[page]?.pr.number == 4)
    #expect(h.poller.gitlabNotesUnread == [page])
  }

  @Test func notesThatAreNotAListAreUnreadAndLogOnce() throws {
    let h = try signedIn()
    let lines = OSAllocatedUnfairLock(initialState: [String]())
    h.poller.gitlabClient.log = { line in lines.withLock { $0.append(line) } }
    h.poller.gitlabClient.transport = { req in
      let url = try #require(req.url)
      if url.path(percentEncoded: true).hasSuffix("/notes") { return (200, [:], Data(#"{"message":"odd"}"#.utf8)) }
      return try gitlabReply(url)
    }

    _ = h.poller.readGitLab([page], now: 1, reviewed: [page: 0])
    _ = h.poller.readGitLab([page], now: 2, reviewed: [page: 0])

    #expect(h.poller.gitlabNotesUnread == [page])
    #expect(lines.withLock { $0 }.count == 1, "\(lines.withLock { $0 })")
  }

  @Test func aReadWithoutTheNotesNeededLeavesNoNotesUnread() throws {
    let h = try signedIn()
    h.poller.gitlabNotesUnread = [page]
    h.poller.gitlabClient.transport = { req in try gitlabReply(try #require(req.url)) }

    _ = h.poller.readGitLab([page], now: 1, reviewed: [:])

    #expect(h.poller.gitlabNotesUnread.isEmpty)
  }

  @Test func aReviewWaitDoesNotResolveFromAMergeWhoseNotesAreUnread() throws {
    let h = try signedIn()
    h.poller.gitlabClient.transport = { req in
      let url = try #require(req.url)
      let path = url.path(percentEncoded: true)
      if path.hasSuffix("/notes") { return (500, [:], Data()) }
      if path.hasSuffix("/merge_requests/4") {
        return (
          200, [:],
          Data(
            #"{"iid":4,"state":"merged","source_branch":"feature","target_branch":"main","sha":"abc","merged_at":"2026-01-01T00:00:05Z"}"#
              .utf8)
        )
      }
      return try gitlabReply(url)
    }
    let wait = Wait(
      id: "w", kind: .review, pr: Wait.PullRequest(repository: "acme/widgets", number: 4, host: "gitlab.com"),
      who: "ada", created: 1, then: .notify)
    h.service.queue.sync {
      var s = session("s", cwd: h.home.path)
      s.waits = [wait]
      h.service.entries["s"] = Service.Entry(session: s)
    }

    let result = h.poller.poll(all: true)

    #expect(h.poller.prs[page]?.pr.state == .merged)
    #expect(result["resolved"]?.int == 0, "\(result)")
  }

  /// A `--since` wait can count a review older than the newest page of notes.
  @Test func theNotesReadPagesBackToTheEarliestTimeAWaitCounts() throws {
    let h = try signedIn()
    let seen = OSAllocatorPagesProbe()
    let since = Transcript.milliseconds("2026-01-01T09:00:00Z")!
    h.poller.gitlabClient.transport = { req in
      let url = try #require(req.url)
      let path = url.path(percentEncoded: true)
      guard path.hasSuffix("/notes") else { return try gitlabReply(url) }
      seen.record(url.query ?? "")
      let page = (url.query ?? "").contains("page=2") ? 2 : 1
      if page == 1 {
        let chatter = (0..<100).map { i in
          #"{"id":\#(1000 - i),"body":"hi","system":false,"author":{"username":"bo"},"created_at":"2026-01-01T11:00:00Z"}"#
        }
        return (200, [:], Data("[\(chatter.joined(separator: ","))]".utf8))
      }
      let approval =
        #"{"id":5,"body":"approved this merge request","system":true,"author":{"username":"ada"},"created_at":"2026-01-01T09:05:00Z"}"#
      return (200, [:], Data("[\(approval)]".utf8))
    }

    _ = h.poller.readGitLab([page], now: 1, reviewed: [page: since])

    #expect(seen.queries.count == 2, "\(seen.queries)")
    #expect(h.poller.prs[page]?.pr.reviews.map(\.author) == ["ada"])
  }

  @Test func theNotesReadStopsAtAPageThatReachesTheWaitsTime() throws {
    let h = try signedIn()
    let seen = OSAllocatorPagesProbe()
    let since = Transcript.milliseconds("2026-01-01T12:00:00Z")!
    h.poller.gitlabClient.transport = { req in
      let url = try #require(req.url)
      guard url.path(percentEncoded: true).hasSuffix("/notes") else { return try gitlabReply(url) }
      seen.record(url.query ?? "")
      let chatter = (0..<100).map { i in
        #"{"id":\#(1000 - i),"body":"hi","system":false,"author":{"username":"bo"},"created_at":"2026-01-01T11:00:00Z"}"#
      }
      return (200, [:], Data("[\(chatter.joined(separator: ","))]".utf8))
    }

    _ = h.poller.readGitLab([page], now: 1, reviewed: [page: since])

    #expect(seen.queries.count == 1, "\(seen.queries)")
  }

  @Test func notesThatGoBackFurtherThanThePageCapAreUnread() throws {
    let h = try signedIn()
    let seen = OSAllocatorPagesProbe()
    let since = Transcript.milliseconds("2026-01-01T09:00:00Z")!
    h.poller.gitlabClient.transport = { req in
      let url = try #require(req.url)
      guard url.path(percentEncoded: true).hasSuffix("/notes") else { return try gitlabReply(url) }
      seen.record(url.query ?? "")
      let chatter = (0..<100).map { _ in
        #"{"body":"hi","system":false,"author":{"username":"bo"},"created_at":"2026-01-01T11:00:00Z"}"#
      }
      return (200, [:], Data("[\(chatter.joined(separator: ","))]".utf8))
    }

    _ = h.poller.readGitLab([page], now: 1, reviewed: [page: since])

    #expect(seen.queries.count == GitHubPoller.gitlabBranchPages, "\(seen.queries)")
    #expect(h.poller.gitlabNotesUnread == [page])
  }

  @Test func anUndatedNoteDoesNotEndTheNotesRead() throws {
    let h = try signedIn()
    let seen = OSAllocatorPagesProbe()
    let since = Transcript.milliseconds("2026-01-01T09:00:00Z")!
    h.poller.gitlabClient.transport = { req in
      let url = try #require(req.url)
      guard url.path(percentEncoded: true).hasSuffix("/notes") else { return try gitlabReply(url) }
      seen.record(url.query ?? "")
      if (url.query ?? "").contains("page=2") {
        let approval =
          #"{"body":"approved this merge request","system":true,"author":{"username":"ada"},"created_at":"2026-01-01T09:05:00Z"}"#
        return (200, [:], Data("[\(approval)]".utf8))
      }
      let chatter = (0..<99).map { _ in
        #"{"body":"hi","system":false,"author":{"username":"bo"},"created_at":"2026-01-01T11:00:00Z"}"#
      }
      let undated = #"{"body":"hi","system":false,"author":{"username":"bo"},"created_at":null}"#
      return (200, [:], Data("[\((chatter + [undated]).joined(separator: ","))]".utf8))
    }

    _ = h.poller.readGitLab([page], now: 1, reviewed: [page: since])

    #expect(seen.queries.count == 2, "\(seen.queries)")
    #expect(h.poller.prs[page]?.pr.reviews.map(\.author) == ["ada"])
  }

  @Test func aFailedNotesReadLogsOnceUntilANotesReadSucceeds() throws {
    let h = try signedIn()
    let lines = OSAllocatedUnfairLock(initialState: [String]())
    let notesFail = OSAllocatedUnfairLock(initialState: true)
    h.poller.gitlabClient.log = { line in lines.withLock { $0.append(line) } }
    h.poller.gitlabClient.transport = { req in
      let url = try #require(req.url)
      if url.path(percentEncoded: true).hasSuffix("/notes"), notesFail.withLock({ $0 }) { return (500, [:], Data()) }
      return try gitlabReply(url)
    }

    _ = h.poller.readGitLab([page], now: 1, reviewed: [page: 0])
    _ = h.poller.readGitLab([page], now: 2, reviewed: [page: 0])
    #expect(lines.withLock { $0 }.count == 1, "\(lines.withLock { $0 })")
    notesFail.withLock { $0 = false }
    _ = h.poller.readGitLab([page], now: 3, reviewed: [page: 0])
    #expect(h.poller.prs[page]?.pr.reviews.isEmpty == false)
    notesFail.withLock { $0 = true }
    _ = h.poller.readGitLab([page], now: 4, reviewed: [page: 0])

    #expect(lines.withLock { $0 }.count == 2, "\(lines.withLock { $0 })")
    #expect(h.poller.gitlabNotesUnread == [page])
  }

  @Test(arguments: [
    (Wait.Kind.review, "ada" as String?, true), (.botReview, "project_7_bot_3f2a9c", true), (.botReview, nil, true),
    (.ci, nil, false), (.approval, nil, false), (.approval, "ada", false), (.merge, nil, false), (.queue, nil, false),
  ])
  func onlyAReviewWaitOnAMergeRequestMarksItReviewed(_ kind: Wait.Kind, _ who: String?, _ reviewed: Bool) throws {
    let h = try signedIn()
    let key = PRKey.gitlabNumber(host: "gitlab.com", project: "acme/widgets", number: 4)
    h.poller.queue.sync { h.poller.targets[key] = GitHubPoller.Target(prId: page, lookedUp: 1) }
    h.service.queue.sync {
      var s = session("s", cwd: h.home.path)
      s.waits = [
        Wait(
          id: "w", kind: kind, pr: Wait.PullRequest(repository: "acme/widgets", number: 4, host: "gitlab.com"),
          who: who, created: 1)
      ]
      h.service.entries["s"] = Service.Entry(session: s)
    }

    let waited = h.poller.queue.sync { h.poller.waitedOn(h.poller.interests()) }

    #expect((waited.reviewed[page] != nil) == reviewed)
  }

  @Test func aReviewWaitOnTheSessionsOwnMergeRequestMarksItReviewed() throws {
    let h = try signedIn()
    h.poller.queue.sync {
      var tracked = GitHubPoller.Tracked(transcript: .init(claudeSessionId: "u-s"))
      tracked.transcript.prId = page
      h.poller.tracked["s"] = tracked
    }
    h.service.queue.sync {
      var s = session("s", cwd: h.home.path)
      s.waits = [Wait(id: "w", kind: .review, who: "ada", created: 1)]
      h.service.entries["s"] = Service.Entry(session: s)
    }

    let waited = h.poller.queue.sync { h.poller.waitedOn(h.poller.interests()) }

    #expect(waited.reviewed.keys.sorted() == [page])
  }

  /// One poll looks up the merge request that the wait names, reads its notes, and stores reviews that settle the
  /// wait.
  @Test func aPollWithAReviewWaitOnAMergeRequestStoresReviewsThatSettleIt() throws {
    let h = try signedIn()
    let seen = OSAllocatorPagesProbe()
    h.poller.gitlabClient.transport = { req in
      let url = try #require(req.url)
      seen.record(url.path(percentEncoded: true))
      return try gitlabReply(url)
    }
    let wait = Wait(
      id: "w", kind: .review, pr: Wait.PullRequest(repository: "acme/widgets", number: 4, host: "gitlab.com"),
      who: "ada", created: 1, then: .notify)
    h.service.queue.sync {
      var s = session("s", cwd: h.home.path)
      s.waits = [wait]
      h.service.entries["s"] = Service.Entry(session: s)
    }

    let result = h.poller.poll(all: true)

    #expect(seen.queries.contains { $0.hasSuffix("/merge_requests/4/notes") }, "\(seen.queries)")
    let pr = try #require(h.poller.prs[page]?.pr)
    #expect(wait.settlement(of: pr)?.outcome == "ada approved")
    #expect(result["resolved"]?.int == 1, "\(result)")
  }

  @Test(arguments: [
    "https://gitlab.com/acme/widgets/-/merge_requests/4",
    "pr:https://gitlab.com/acme/widgets/-/merge_requests/4",
    "https://gitlab.com/acme/widgets/-/merge_requests/4/diffs",
    "https://GitLab.com/acme/widgets/-/merge_requests/4",
    "https://gitlab.example.com:8443/acme/team/widgets/-/merge_requests/4",
  ])
  func aBotReviewWaitWithoutWhoOnAMergeRequestURLIsRefused(_ target: String) throws {
    let h = try signedIn()
    h.service.queue.sync { h.service.entries["s"] = Service.Entry(session: session("s", cwd: h.home.path)) }

    let text = refusal {
      try h.service.queue.sync {
        _ = try h.service.waitRequest(
          "wait", ["session": "s", "kind": "bot-review", "target": .string(target), "by": "you"], caller: .inProcess)
      }
    }

    #expect(text.contains("--who"), "\(text)")
    #expect(storedWaits(h, "s").isEmpty, "\(storedWaits(h, "s"))")
  }

  /// A wait without a target, or with a bare number, means the session's own merge request.
  @Test(arguments: [nil, "#4", "4"] as [String?])
  func aBotReviewWaitWithoutWhoOnTheSessionsOwnMergeRequestIsRefused(_ target: String?) throws {
    let h = try signedIn()
    ownPR(h, openPR(number: 4, head: "feature", base: "main", gitlab: true))
    var args: [String: JSON] = ["session": "s", "kind": "bot-review", "by": "you"]
    if let target { args["target"] = .string(target) }

    let text = refusal {
      try h.service.queue.sync { _ = try h.service.waitRequest("wait", .object(args), caller: .inProcess) }
    }

    #expect(text.contains("--who"), "\(text)")
    #expect(storedWaits(h, "s").isEmpty, "\(storedWaits(h, "s"))")
  }

  @Test func aBotReviewWaitThatNamesTheBotOnAMergeRequestIsSet() throws {
    let h = try signedIn()
    ownPR(h, openPR(number: 4, head: "feature", base: "main", gitlab: true))

    try h.service.queue.sync {
      _ = try h.service.waitRequest(
        "wait",
        ["session": "s", "kind": "bot-review", "who": "project_7_bot_3f2a9c", "target": .string(page), "by": "you"],
        caller: .inProcess)
    }

    #expect(storedWaits(h, "s").map(\.kind) == [.botReview])
  }

  @Test func aReviewWaitOnAMergeRequestIsSet() throws {
    let h = try signedIn()
    ownPR(h, openPR(number: 4, head: "feature", base: "main", gitlab: true))

    try h.service.queue.sync {
      _ = try h.service.waitRequest(
        "wait", ["session": "s", "kind": "review", "who": "ada", "by": "you"], caller: .inProcess)
    }

    #expect(storedWaits(h, "s").map(\.kind) == [.review])
  }

  /// The refusal covers merge requests only. A GitHub review carries the bot flag that this wait reads.
  @Test(arguments: [nil, "https://github.com/acme/widgets/pull/7", "acme/widgets#7"] as [String?])
  func aBotReviewWaitWithoutWhoOnAGitHubPullRequestIsSet(_ target: String?) throws {
    let h = try signedIn()
    ownPR(h, openPR(number: 7, head: "feature", base: "main", gitlab: false))
    var args: [String: JSON] = ["session": "s", "kind": "bot-review", "by": "you"]
    if let target { args["target"] = .string(target) }

    try h.service.queue.sync { _ = try h.service.waitRequest("wait", .object(args), caller: .inProcess) }

    #expect(storedWaits(h, "s").map(\.kind) == [.botReview])
  }

  /// Gives the session "s" `pr` as its own PR, both in its facts and as the poller's tracked PR.
  private func ownPR(_ h: PollerHarness, _ pr: PullRequest) {
    h.poller.store(pr, comments: [], polled: 1)
    h.poller.queue.sync {
      var tracked = GitHubPoller.Tracked(transcript: .init(claudeSessionId: "u-s"))
      tracked.transcript.prId = pr.id
      h.poller.tracked["s"] = tracked
    }
    h.service.queue.sync {
      var entry = Service.Entry(session: session("s", cwd: h.home.path))
      entry.facts.pr = pr
      h.service.entries["s"] = entry
    }
  }

  private func storedWaits(_ h: PollerHarness, _ id: String) -> [Wait] {
    h.service.queue.sync { h.service.entries[id]?.session.waits ?? [] }
  }

  private func signedIn() throws -> PollerHarness {
    try PollerHarness(glabBody: "echo good-token\n")
  }

  private func mr() -> PullRequest {
    var pr = cachePR()
    pr.id = page
    pr.url = page
    pr.headSha = "abc123"
    return pr
  }

  private func stored(_ id: String) -> PullRequest {
    var pr = cachePR()
    pr.id = id
    pr.url = id
    return pr
  }

  private func session(_ id: String, cwd: String) -> Session {
    var s = Session(id: id, name: id, cwd: cwd, claudeSessionId: "uuid-\(id)", created: 0)
    s.started = true
    return s
  }

  private func openPR(number: Int, head: String, base: String, gitlab: Bool) -> PullRequest {
    var pr = cachePR()
    pr.number = number
    pr.head = head
    pr.base = base
    pr.defaultBranch = "main"
    pr.state = .open
    if gitlab {
      let id = "https://gitlab.com/acme/widgets/-/merge_requests/\(number)"
      pr.id = id
      pr.url = id
    }
    return pr
  }

  private func followup(_ id: String, host: String?) -> Session {
    var s = session(id, cwd: "/tmp/\(id)")
    s.followup = Followup(
      prompt: "go", trigger: .merge(Wait.PullRequest(repository: "acme/widgets", number: 12, host: host)))
    return s
  }
}

private let strip = """
  if [ -n "$GITLAB_TOKEN" ] || [ -n "$GITLAB_ACCESS_TOKEN" ] || [ -n "$OAUTH_TOKEN" ]; then
    echo leaked >&2
    exit 2
  fi
  echo good-token
  """

private let glabRuns = """
  dir=$(dirname "$0")
  n=$(cat "$dir/runs" 2>/dev/null || echo 0)
  echo $((n + 1)) > "$dir/runs"
  echo no >&2
  exit 1
  """

private let glabTokens = """
  dir=$(dirname "$0")
  n=$(cat "$dir/runs" 2>/dev/null || echo 0)
  n=$((n + 1))
  echo "$n" > "$dir/runs"
  if [ "$n" -eq 1 ]; then echo first-token; else echo second-token; fi
  """

/// The queries a transport saw, safe to read after the poller's threads finish.
private final class OSAllocatorPagesProbe: @unchecked Sendable {
  private let lock = OSAllocatedUnfairLock(initialState: [String]())
  func record(_ query: String) { lock.withLock { $0.append(query) } }
  var queries: [String] { lock.withLock { $0 } }
}

private func forkHidesOurs(_ url: URL) throws -> (Int, [String: String], Data) {
  let path = url.path(percentEncoded: true)
  let query = url.query ?? ""
  guard path.contains("acme%2Fwidgets") else { return (500, [:], Data()) }
  if path.hasSuffix("/merge_requests"), !query.contains("source_branch=feature") { return (500, [:], Data()) }
  if path.hasSuffix("/projects/acme%2Fwidgets") {
    return (200, [:], Data(#"{"id":7,"default_branch":"main"}"#.utf8))
  }
  let fork = #"{"iid":5,"state":"opened","source_project_id":99,"source_branch":"feature"}"#
  let ours = #"{"iid":4,"state":"merged","source_project_id":7,"source_branch":"feature"}"#
  if query.contains("state=opened") { return (200, [:], Data("[\(fork)]".utf8)) }
  if query.contains("state=all") { return (200, [:], Data("[\(fork),\(ours)]".utf8)) }
  return (500, [:], Data())
}

private func gitRepo(_ path: String, origin: String) throws {
  try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
  let script = """
    git init -q -b main . &&
    git config user.email t@example.com &&
    git config user.name t &&
    git commit -q --allow-empty -m first &&
    git checkout -q -b feature &&
    git remote add origin \(origin)
    """
  let p = Process()
  p.executableURL = URL(fileURLWithPath: "/bin/sh")
  p.arguments = ["-c", script]
  p.currentDirectoryURL = URL(fileURLWithPath: path)
  try p.run()
  p.waitUntilExit()
  if p.terminationStatus != 0 { throw APIError("git init failed in \(path)") }
}

/// The notes of merge request 4, newest first as the poller asks for them: a comment on the conversation, an
/// approval, and an inline comment on the diff.
private let gitlabNotes = """
  [{"body":"Thanks!","system":false,"type":null,"author":{"username":"ada"},"created_at":"2026-01-01T00:00:03.000Z"},\
  {"body":"approved this merge request","system":true,"type":null,"author":{"username":"ada"},\
  "created_at":"2026-01-01T00:00:02.000Z"},\
  {"body":"nit","system":false,"type":"DiffNote","author":{"username":"bo"},"created_at":"2026-01-01T00:00:01.000Z"}]
  """

/// The text of the error that the body throws, or "no error".
private func refusal(_ body: () throws -> Void) -> String {
  do {
    try body()
    return "no error"
  } catch {
    return "\(error)"
  }
}

private func gitlabReply(_ url: URL) throws -> (Int, [String: String], Data) {
  let path = url.path(percentEncoded: true)
  guard path.contains("acme%2Fwidgets") else { return (500, [:], Data()) }
  if path.hasSuffix("/merge_requests"), !(url.query ?? "").contains("source_branch=feature") {
    return (500, [:], Data())
  }
  let ours = """
    {"iid":4,"state":"opened","title":"Fix","source_branch":"feature","target_branch":"main","sha":"abc",\
    "source_project_id":7,"detailed_merge_status":"mergeable","author":{"username":"ada"}}
    """
  let fork = """
    {"iid":5,"state":"opened","title":"Other","source_branch":"feature","target_branch":"main","sha":"def",\
    "source_project_id":99,"detailed_merge_status":"mergeable"}
    """
  if path.hasSuffix("/approvals") {
    return (200, [:], Data(#"{"approvals_required":0,"approved":true}"#.utf8))
  }
  if path.hasSuffix("/merge_requests/4") { return (200, [:], Data(ours.utf8)) }
  if path.hasSuffix("/merge_requests/4/notes") { return (200, [:], Data(gitlabNotes.utf8)) }
  if path.hasSuffix("/merge_requests") { return (200, [:], Data("[\(fork),\(ours)]".utf8)) }
  if path.hasSuffix("/projects/acme%2Fwidgets") {
    return (200, [:], Data(#"{"id":7,"default_branch":"main"}"#.utf8))
  }
  return (500, [:], Data())
}

/// A remote site whose git is this Mac's, so `provenPR` can read a real repository.
private final class NamedGitSite: SessionSite {
  let hostName: String? = "mini"
  let machine: any Machine = LocalMachine()
  func terminals() throws -> TerminalHost { throw APIError("unused") }
  func requireReady() throws {}
  func sbFolder() throws -> String { throw APIError("unused") }
  func userHome() throws -> String { throw APIError("unused") }
  func git() throws -> String { "/usr/bin/git" }
  func worktreeRoot() throws -> String { throw APIError("unused") }
  func sessionFolder(_ id: String) throws -> String { throw APIError("unused") }
  func confirmed<T>(_ what: String, _ body: (any Machine) throws -> T) throws -> T { try body(machine) }
  func scoped<T>(_ what: String, _ body: (SiteScope) throws -> T) throws -> T {
    try body(SiteScope(site: self, require: {}))
  }
  func readSnapshot(programs: Set<String>) throws -> Service.Snapshot { throw APIError("unused") }
  func processes() throws -> ProcessTable { throw APIError("unused") }
  func alive(_ pids: Set<Int>) throws -> Set<Int> { throw APIError("unused") }
  func folderUsers(_ folder: String) throws -> [FolderUser] { throw APIError("unused") }
  func samePath(_ a: String, _ b: String) throws -> Bool { throw APIError("unused") }
  func realPath(_ path: String) throws -> String? { throw APIError("unused") }
  func folderGone(_ path: String) throws -> Bool { throw APIError("unused") }
  func stopClaude(_ pid: Int, below pane: Int, program: String, beforeSignal: () -> Void) throws {
    throw APIError("unused")
  }
}
