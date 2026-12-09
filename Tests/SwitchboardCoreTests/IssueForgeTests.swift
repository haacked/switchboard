import Foundation
import Testing

@testable import SwitchboardCore

/// An open issue in `repo`, on GitLab's `host` or, with no host, on GitHub.
private func issue(
  _ repo: String, _ number: Int, host: String? = nil, assignees: [String] = [], author: String? = nil
) -> InboxIssue {
  InboxIssue(
    repo: repo, number: number, title: "Invoice PDF currency",
    url: Issues.url(repo: repo, number: number, host: host) ?? "", assignees: assignees, author: author,
    createdAt: "2026-11-01T10:00:00Z", updatedAt: "2026-11-10T10:00:00Z", host: host)
}

/// A work session that lists `issues`, in a checkout of `repository` and optionally `gitlabProject`.
private func session(
  _ id: String, repository: String?, gitlabProject: String? = nil, issues: [SessionIssue],
  pr: PRSummary? = nil
) -> SessionSummary {
  var s = SessionSummary(
    id: id, name: id, cwd: "/tmp/\(id)", repo: nil, branch: nil, claudeSessionId: id, state: .working, reason: "",
    since: 0, lastActivity: 0, live: true, claudePid: nil, attached: false, lastReply: nil, waits: [], notes: [],
    pr: pr)
  s.repository = repository
  s.gitlabProject = gitlabProject
  s.repositoryRead = true
  s.issues = issues
  return s
}

/// A GitHub issue keeps the id, ref, URL, and source key it had before GitLab issues, and a GitLab issue with the
/// same path and number never shares them.
@Suite struct IssueForgeTests {
  @Test func aGitHubIssueKeepsItsIdRefAndURL() {
    let github = issue("acme/ledger", 7)

    #expect(github.id == "acme/ledger#7")
    #expect(github.ref == "acme/ledger#7")
    #expect(github.url == "https://github.com/acme/ledger/issues/7")
    #expect(github.issueRef == IssueRef(repo: "acme/ledger", number: 7))
  }

  @Test func aGitLabIssueIsNamedByItsHostAndPage() {
    let gitlab = issue("acme/billing/ledger", 7, host: "gitlab.com")

    #expect(gitlab.id == "gitlab.com/acme/billing/ledger#7")
    #expect(gitlab.ref == "https://gitlab.com/acme/billing/ledger/-/issues/7")
    #expect(gitlab.issueRef == IssueRef(repo: "acme/billing/ledger", number: 7, host: "gitlab.com"))
  }

  @Test func theSamePathOnBothForgesIsTwoIssues() {
    let github = issue("acme/ledger", 7)
    let gitlab = issue("acme/ledger", 7, host: "gitlab.com")
    var cache = IssueCache()

    cache.merge([github, gitlab], source: "both", full: true)

    #expect(github.id != gitlab.id)
    #expect(cache.issues.count == 2)
  }

  @Test func aGitHubSourceKeepsItsKeyAndAGitLabSourceJoinsItsHostWithAColon() {
    #expect(IssueSource(name: "Acme/Ledger", label: "bug").key == "acme/ledger label:bug")
    #expect(
      IssueSource(name: "Acme/Ledger", label: "bug", host: "GitLab.com").key == "gitlab.com:acme/ledger label:bug")
    #expect(IssueSource(name: "acme", host: "gitlab").key != IssueSource(name: "gitlab/acme").key)
  }

  @Test func checkedSourcesLeavesOutAGitLabSourceWithoutCallingItInvalid() {
    var settings = IssueSettings()
    settings.sources = [
      IssueSource(name: "acme/billing/ledger", host: "gitlab.com"),
      IssueSource(name: "acme/ledger", host: "gitlab.com"),
      IssueSource(name: "acme"),
      IssueSource(name: "acme/ledger"),
    ]

    let checked = settings.checkedSources

    #expect(checked.valid.map(\.name) == ["acme/ledger"])
    #expect(checked.invalid.keys.sorted() == ["acme"])
    #expect(checked.invalid["gitlab.com:acme/billing/ledger"] == nil)
    #expect(checked.invalid["gitlab.com:acme/ledger"] == nil)
  }

  @Test(arguments: [
    ("acme/ledger", "gitlab.example.com:8443", "https://gitlab.example.com:8443/acme/ledger/-/issues/3"),
    ("acme/billing/ledger", "gitlab.com", "https://gitlab.com/acme/billing/ledger/-/issues/3"),
  ])
  func aGitLabIssueURLIsItsProjectsIssuePage(_ repo: String, _ host: String, _ url: String) {
    #expect(Issues.url(repo: repo, number: 3, host: host) == url)
  }

  @Test(arguments: [
    ("acme", "gitlab.com"), ("acme/../x", "gitlab.com"), ("acme/ledger", "gitlab.com/x"), ("acme/ledger", ""),
    ("acme/ledger", "gitlab.com@evil.com"), ("acme/ledger", "gitlab.example.com:abc"), ("acme/ledger", "gitlab.com:"),
    ("acme/ledger", "gitlab.com:1:2"), ("acme/ledger", ":8443"), ("acme/ledger", "gitlab.example:99999"),
    ("acme/ledger", "gitlab.example:0"), ("acme/ledger", "gitlab.example:+443"),
  ])
  func aGitLabURLNeedsAProjectPathAndAHost(_ repo: String, _ host: String) {
    #expect(Issues.url(repo: repo, number: 3, host: host) == nil)
  }

  @Test func anIssueSetOnAGitLabHostLinksToGitLab() {
    let set = IssueRef(repo: "acme/billing/ledger", number: 9, host: "gitlab.com")

    let shown = Issues.shown(set: set, pr: nil, branch: nil)

    #expect(shown?.first?.url == "https://gitlab.com/acme/billing/ledger/-/issues/9")
    #expect(shown?.first?.host == "gitlab.com")
  }

  @Test func aPRsGitLabClosingRefLinksToGitLab() {
    let pr = PullRequest(
      id: "PR_1", number: 1, url: "https://github.com/acme/ledger/pull/1", repo: "acme/ledger", state: .open,
      closesIssues: [IssueRef(repo: "acme/ledger", number: 7, host: "gitlab.com")])

    let shown = Issues.shown(set: nil, pr: pr, branch: nil)

    #expect(
      shown == [
        SessionIssue(
          repo: "acme/ledger", number: 7, via: .body, url: "https://gitlab.com/acme/ledger/-/issues/7",
          host: "gitlab.com")
      ])
  }

  /// A host differs from the one a page URL names only by case or the default port, and still names the same issue,
  /// source, and login.
  @Test func aHostIsNormalizedInIdsKeysAndLogins() {
    var cached = issue("acme/ledger", 7, host: "GitLab.Example.com:443")
    cached.assignees = ["rkim"]
    let inbox = IssueInbox(viewer: nil, gitlabViewers: ["gitlab.example.com": "rkim"], team: IssueTeam())

    #expect(cached.id == "gitlab.example.com/acme/ledger#7")
    #expect(IssueRef(parsing: cached.ref).map { InboxIssue.id($0.repo ?? "", $0.number, host: $0.host) } == cached.id)
    #expect(
      IssueSource(name: "acme/ledger", host: "GitLab.Example.com:443").key
        == IssueSource(name: "acme/ledger", host: "gitlab.example.com").key)
    #expect(inbox.bucket(of: cached) == .mine)
    let fromDisk = IssueInbox(viewer: nil, gitlabViewers: ["GitLab.Example.com:443": "rkim"], team: IssueTeam())
    #expect(fromDisk.bucket(of: cached) == .mine)
  }

  @Test func aGitLabIssueSetByNumberAloneDoesNotTakeAGitHubPRsRepo() {
    let pr = PullRequest(
      id: "PR_1", number: 1, url: "https://github.com/acme/ledger/pull/1", repo: "acme/ledger", state: .open)
    let set = IssueRef(number: 5, host: "gitlab.com")

    let shown = Issues.shown(set: set, pr: pr, branch: nil)

    #expect(shown == [SessionIssue(repo: nil, number: 5, via: .set, host: "gitlab.com")])
  }

  @Test func eachForgeAssignsToItsOwnLogin() {
    let inbox = IssueInbox(viewer: "robin-k", gitlabViewers: ["gitlab.com": "rkim"], team: IssueTeam())

    #expect(inbox.bucket(of: issue("acme/ledger", 1, assignees: ["robin-k"])) == .mine)
    #expect(inbox.bucket(of: issue("acme/ledger", 2, host: "gitlab.com", assignees: ["rkim"])) == .mine)
    #expect(inbox.bucket(of: issue("acme/ledger", 3, host: "gitlab.com", assignees: ["robin-k"])) == .other)
    #expect(inbox.bucket(of: issue("acme/ledger", 4, host: "gitlab.example.com", assignees: ["rkim"])) == .other)
    #expect(inbox.bucket(of: issue("acme/ledger", 5, assignees: ["rkim"])) == .other)
  }

  @Test func aGitLabIssueTrustsTheUsersGitLabLogin() {
    let inbox = IssueInbox(viewer: "robin-k", gitlabViewers: ["gitlab.com": "rkim"], team: IssueTeam())

    #expect(inbox.trusts(issue("acme/ledger", 1, host: "gitlab.com", author: "rkim")))
    #expect(!inbox.trusts(issue("acme/ledger", 2, host: "gitlab.com", author: "robin-k")))
    #expect(!inbox.trusts(issue("acme/ledger", 3, author: "rkim")))
    #expect(!inbox.trusts(issue("acme/ledger", 4, host: "gitlab.example.com", author: "rkim")))
  }

  @Test func theCachesInboxTrustsTheUsersGitLabLogin() {
    var cache = IssueCache(viewer: "robin-k")
    cache.gitlabViewers = ["gitlab.com": "rkim"]

    let inbox = cache.inbox(team: IssueTeam())

    #expect(inbox.trusts(issue("acme/ledger", 1, host: "gitlab.com", author: "rkim")))
    #expect(inbox.bucket(of: issue("acme/ledger", 2, host: "gitlab.com", assignees: ["rkim"])) == .mine)
  }

  @Test func aGitLabAuthorIsNotTrustedJustBecauseTheTeamListsTheSameGitHubLogin() {
    let inbox = IssueInbox(
      viewer: "robin-k", gitlabViewers: ["gitlab.com": "rkim"], team: IssueTeam(people: ["ana-m"]))

    #expect(inbox.trusts(issue("acme/ledger", 1, author: "ana-m")))
    #expect(!inbox.trusts(issue("acme/ledger", 2, host: "gitlab.com", author: "ana-m")))
  }

  @Test func aGitLabAssigneeIsNotTeamJustBecauseTheTeamListsTheSameGitHubLogin() {
    let inbox = IssueInbox(
      viewer: "robin-k", gitlabViewers: ["gitlab.com": "rkim"], team: IssueTeam(people: ["ana-m"]))

    #expect(inbox.bucket(of: issue("acme/ledger", 1, assignees: ["ana-m"])) == .teamAssigned)
    #expect(inbox.bucket(of: issue("acme/ledger", 2, host: "gitlab.com", assignees: ["ana-m"])) == .other)
  }

  @Test func aGitLabIssueRefParsesBackToTheSameIssue() {
    let gitlab = issue("acme/billing/ledger", 7, host: "gitlab.com")

    #expect(IssueRef(parsing: gitlab.ref) == gitlab.issueRef)
  }

  /// The ref comes from the issue's fields, so a url in another form still names the issue.
  @Test(arguments: ["https://gitlab.com/acme/billing/ledger/-/work_items/7", "", "https://other.example/x"])
  func aGitLabIssueRefParsesBackWhateverItsURL(_ url: String) {
    var gitlab = issue("acme/billing/ledger", 7, host: "gitlab.com")
    gitlab.url = url

    #expect(IssueRef(parsing: gitlab.ref) == gitlab.issueRef)
  }

  @Test func theSessionNamerNamesAGitLabIssueByItsPage() {
    #expect(SessionNamer.issue(IssueRef(number: 7), repository: "acme/ledger") == "acme/ledger#7")
    #expect(
      SessionNamer.issue(
        IssueRef(repo: "acme/billing/ledger", number: 7, host: "gitlab.com"), repository: "acme/ledger")
        == "https://gitlab.com/acme/billing/ledger/-/issues/7")
    #expect(SessionNamer.issue(IssueRef(number: 7, host: "gitlab.com"), repository: "acme/ledger") == nil)
    #expect(SessionNamer.issue(nil, repository: "acme/ledger") == nil)
  }

  @Test func aSessionOnAGitLabIssueWorksOnTheGitLabIssueOnly() {
    let github = issue("acme/ledger", 7)
    let gitlab = issue("acme/ledger", 7, host: "gitlab.com")
    let worker = session(
      "s1", repository: "acme/ledger", gitlabProject: "acme/ledger",
      issues: [SessionIssue(repo: nil, number: 7, via: .set, host: "gitlab.com")])

    let listed = IssueInbox(viewer: nil, team: IssueTeam()).list([github, gitlab], sessions: [worker])

    #expect(listed.first { $0.issue.id == gitlab.id }?.bucket == .workedOn)
    #expect(listed.first { $0.issue.id == github.id }?.bucket == .other)
  }

  @Test func aGitLabIssueWithNoRepoDoesNotFallBackToTheGitHubRepository() {
    let gitlab = issue("acme/ledger", 7, host: "gitlab.com")
    let worker = session(
      "s1", repository: "acme/ledger",
      issues: [SessionIssue(repo: nil, number: 7, via: .set, host: "gitlab.com")])

    let listed = IssueInbox(viewer: nil, team: IssueTeam()).list([gitlab], sessions: [worker])

    #expect(listed.map(\.bucket) == [.other])
  }

  @Test func aCacheFromBeforeGitLabSourcesReads() throws {
    let text = """
      {"viewer":"robin-k","issues":[{"repo":"acme/ledger","number":7,"title":"Invoice",\
      "url":"https://github.com/acme/ledger/issues/7","body":"","state":"OPEN","labels":[],"assignees":[],\
      "createdAt":"2026-11-01T10:00:00Z","updatedAt":"2026-11-10T10:00:00Z","sources":["acme/ledger"]}],\
      "polls":{},"marks":[{"repo":"acme/ledger","number":8,"pr":3}],"dismissed":{},"sourceErrors":{}}
      """

    let cache = try JSONCoding.decode(IssueCache.self, from: text)

    #expect(cache.viewer == "robin-k")
    #expect(cache.gitlabViewers == nil)
    #expect(cache.issues.map(\.host) == [nil])
    #expect(cache.marks.map(\.host) == [nil])
    #expect(cache.issues[0].id == "acme/ledger#7")
    #expect(cache.marks[0].id == "acme/ledger#8")
  }

  @Test func aPollKeepsTheGitLabLoginsItDidNotRead() {
    var cache = IssueCache()
    var first = IssuePoll(started: 1, ended: 2, since: "2026-11-01T00:00:00Z")
    first.gitlabViewers = ["gitlab.com": "rkim"]
    var second = IssuePoll(started: 3, ended: 4, since: "2026-11-01T00:00:00Z")
    second.gitlabViewers = ["gitlab.example.com": "robin"]

    cache.apply(first, sources: [])
    cache.apply(second, sources: [])

    #expect(cache.gitlabViewers == ["gitlab.com": "rkim", "gitlab.example.com": "robin"])
  }

  @Test func aPollLowercasesTheGitLabHostOfALogin() {
    var cache = IssueCache()
    var poll = IssuePoll(started: 1, ended: 2, since: "2026-11-01T00:00:00Z")
    poll.gitlabViewers = ["GitLab.Example.com": "robin"]

    cache.apply(poll, sources: [])

    #expect(cache.gitlabViewers == ["gitlab.example.com": "robin"])
    #expect(
      IssueInbox(viewer: nil, gitlabViewers: cache.gitlabViewers ?? [:], team: IssueTeam())
        .viewer(for: issue("acme/ledger", 1, host: "gitlab.example.com")) == "robin")
  }

  /// A cache read from disk can hold a host that `GitLab.hostKey` would write differently. The poll's login
  /// replaces it.
  @Test func aPollReplacesTheLoginStoredUnderAnotherSpellingOfTheHost() {
    var cache = IssueCache()
    cache.gitlabViewers = ["GitLab.Example:443": "former", "gitlab.com": "rkim"]
    var poll = IssuePoll(started: 1, ended: 2, since: "2026-11-01T00:00:00Z")
    poll.gitlabViewers = ["gitlab.example": "current"]

    cache.apply(poll, sources: [])

    #expect(cache.gitlabViewers == ["gitlab.example": "current", "gitlab.com": "rkim"])
  }

  @Test func aMarkOnAGitLabIssueHidesOnlyThatIssue() {
    let github = issue("acme/ledger", 7)
    let gitlab = issue("acme/ledger", 7, host: "gitlab.com")
    let mark = IssueMark(repo: "acme/ledger", number: 7, pr: 3, host: "gitlab.com")

    let listed = IssueInbox(viewer: nil, team: IssueTeam()).list([github, gitlab], sessions: [], marks: [mark])

    #expect(listed.map(\.issue.id) == [github.id])
  }

  @Test func removingAMergedGitLabSessionMarksTheGitLabIssue() {
    let gitlab = issue("acme/ledger", 7, host: "gitlab.com")
    let github = issue("acme/ledger", 7)
    let pr = PRSummary(
      PullRequest(
        id: "https://gitlab.com/acme/ledger/-/merge_requests/3", number: 3,
        url: "https://gitlab.com/acme/ledger/-/merge_requests/3", repo: "acme/ledger", state: .merged))
    let removed = session(
      "s1", repository: "acme/ledger", gitlabProject: "acme/ledger",
      issues: [SessionIssue(repo: "acme/ledger", number: 7, via: .set, host: "gitlab.com")], pr: pr)

    let marks = IssueMark.marks(removing: removed, open: [github, gitlab])

    #expect(marks == [IssueMark(repo: "acme/ledger", number: 7, pr: 3, host: "gitlab.com")])
  }
}
