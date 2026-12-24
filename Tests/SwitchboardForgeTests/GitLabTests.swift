import Foundation
import Testing

@testable import SwitchboardCore

/// Every `detailed_merge_status` that GitLab documents, `blocked_status` from older servers, and one GitLab may add.
private let gitlabMergeStatuses: [(String, Mergeable)] = [
  ("mergeable", .mergeable), ("draft_status", .mergeable), ("not_approved", .mergeable),
  ("ci_must_pass", .mergeable), ("ci_still_running", .mergeable),
  ("conflict", .conflicting), ("need_rebase", .conflicting),
  ("unchecked", .unknown), ("checking", .unknown), ("preparing", .unknown), ("approvals_syncing", .unknown),
  ("not_open", .unknown), ("a_status_gitlab_adds_later", .unknown),
  ("discussions_not_resolved", .blocked), ("blocked_status", .blocked), ("merge_request_blocked", .blocked),
  ("requested_changes", .blocked), ("status_checks_must_pass", .blocked), ("security_policy_violations", .blocked),
  ("security_policy_pipeline_check", .blocked), ("jira_association_missing", .blocked), ("locked_paths", .blocked),
  ("locked_lfs_files", .blocked), ("title_regex", .blocked), ("merge_time", .blocked), ("commits_status", .blocked),
]

@Suite struct GitLabRemotes {
  @Test(arguments: [
    "git@gitlab.com:acme/widgets.git",
    "git@gitlab.com:acme/widgets",
    "https://gitlab.com/acme/widgets.git",
    "https://gitlab.com/acme/widgets/",
    "https://user@gitlab.com/acme/widgets.git",
    "ssh://git@gitlab.com/acme/widgets.git",
    "ssh://git@gitlab.com:22/acme/widgets.git",
    "https://GitLab.com/acme/widgets.git",
    "ssh://git@altssh.gitlab.com:443/acme/widgets.git",
  ])
  func gitlabRemoteGivesTheProject(_ url: String) {
    #expect(GitLab.remote(remoteURL: url)?.project == "acme/widgets")
    #expect(GitLab.remote(remoteURL: url)?.host == "gitlab.com")
  }

  @Test func subgroupKeepsEveryPathPart() {
    #expect(GitLab.project(remoteURL: "git@gitlab.com:acme/team/widgets.git") == "acme/team/widgets")
  }

  @Test func aHostWhoseNameContainsGitlabCounts() {
    #expect(GitLab.project(remoteURL: "https://gitlab.example.com/acme/widgets.git") == "acme/widgets")
  }

  @Test func anExtraHostCountsWhenItIsListed() {
    let url = "git@git.example.com:acme/widgets.git"
    #expect(GitLab.project(remoteURL: url) == nil)
    #expect(GitLab.project(remoteURL: url, extraHosts: ["git.example.com"]) == "acme/widgets")
  }

  @Test(arguments: [
    "https://github.com/acme/widgets.git",
    "https://git.example.com/acme/widgets.git",
    "/local/path/repo",
    "https://gitlab.com/acme",
    "https://gitlab.com/acme/../widgets.git",
  ])
  func otherRemoteGivesNil(_ url: String) {
    #expect(GitLab.project(remoteURL: url) == nil)
  }

  @Test func branchOnGitLabNamesTheMergeRequest() {
    let config = ["remote.origin.url": "git@gitlab.com:acme/widgets.git"]
    #expect(
      GitHub.branchKey(branch: "haacked/x", config: config) { _ in nil }
        == .gitlabBranch(host: "gitlab.com", project: "acme/widgets", branch: "haacked/x", source: "acme/widgets"))
  }

  @Test func aForkIsLookedUpOnTheUpstreamProject() {
    let config = [
      "remote.origin.url": "git@gitlab.com:haacked/widgets.git",
      "remote.upstream.url": "https://gitlab.com/acme/team/widgets.git",
    ]
    #expect(
      GitHub.branchKey(branch: "haacked/x", config: config) { _ in nil }
        == .gitlabBranch(
          host: "gitlab.com", project: "acme/team/widgets", branch: "haacked/x", source: "haacked/widgets"))
  }

  @Test func theRemotesDefaultBranchHasNoMergeRequest() {
    let config = ["remote.origin.url": "git@gitlab.com:acme/widgets.git"]
    #expect(GitHub.branchKey(branch: "main", config: config) { _ in "main" } == nil)
  }
}

@Suite struct GitLabMergeRequest {
  @Test func aPageRoundTrips() {
    let url = "https://gitlab.com/acme/team/widgets/-/merge_requests/12"
    #expect(GitLab.ref(url) == GitLab.Ref(host: "gitlab.com", project: "acme/team/widgets", number: 12))
    #expect(GitLab.isMR(url))
    #expect(GitLab.page(host: "gitlab.com", project: "acme/team/widgets", number: 12) == url)
  }

  @Test func anIssuePageIsNotAMergeRequestAndRoundTrips() {
    let url = "https://gitlab.com/acme/team/widgets/-/issues/12"
    #expect(GitLab.issue(url) == GitLab.Ref(host: "gitlab.com", project: "acme/team/widgets", number: 12))
    #expect(GitLab.ref(url) == nil)
    #expect(!GitLab.isMR(url))
    #expect(GitLab.issuePage(host: "gitlab.com", project: "acme/team/widgets", number: 12) == url)
  }

  /// GitLab redirects an issue's page to `/-/work_items/N`, which is the URL the browser shows.
  @Test func aWorkItemPageIsTheIssueOfTheSameNumber() {
    let url = "https://gitlab.com/acme/team/widgets/-/work_items/12"
    #expect(GitLab.issue(url) == GitLab.Ref(host: "gitlab.com", project: "acme/team/widgets", number: 12))
    #expect(GitLab.ref(url) == nil)
  }

  /// `groups` is the routing prefix of a group's pages. A group's epic is a work item under it. A GitLab installed
  /// under a relative URL root puts that root before `groups`.
  @Test(arguments: [
    "https://gitlab.com/groups/gitlab-org/-/work_items/16344",
    "https://gitlab.com/groups/gitlab-org/plan/-/work_items/5",
    "https://gitlab.com/Groups/gitlab-org/-/issues/7",
    "https://gitlab.example/gitlab/groups/acme/-/work_items/7",
    "https://gitlab.example/gitlab/groups/acme/plan/-/work_items/7",
    "https://gitlab.example/apps/gitlab/Groups/acme/-/issues/7",
  ])
  func aGroupPageIsNotAProjectIssue(_ url: String) {
    #expect(GitLab.issue(url) == nil)
    #expect(IssueRef(parsing: url) == nil)
  }

  @Test func aProjectNamedGroupsIsAProject() {
    let url = "https://gitlab.com/acme/groups/-/issues/3"
    #expect(GitLab.issue(url) == GitLab.Ref(host: "gitlab.com", project: "acme/groups", number: 3))
  }

  @Test func aPageKeepsTheServersPort() {
    let url = "https://gitlab.example.com:8443/acme/widgets/-/merge_requests/4"
    let ref = GitLab.ref(url)
    #expect(ref == GitLab.Ref(host: "gitlab.example.com:8443", project: "acme/widgets", number: 4))
    #expect(GitLab.page(host: "gitlab.example.com:8443", project: "acme/widgets", number: 4) == url)
  }

  @Test(arguments: ["https://gitlab.example.com:8443", "gitlab.example.com:8443", "GitLab.Example.com:8443/"])
  func aHostEntryWithAPortMatchesAPageOnThatPort(_ entry: String) {
    #expect(GitLab.hostKey(entry) == "gitlab.example.com:8443")
  }

  @Test func theDefaultHTTPSPortIsNotPartOfAHost() {
    #expect(GitLab.hostKey("https://gitlab.example.com:443") == "gitlab.example.com")
    #expect(GitLab.ref("https://gitlab.example.com:443/acme/widgets/-/merge_requests/4")?.host == "gitlab.example.com")
  }

  @Test func aPageMayEndInDiffs() {
    let ref = GitLab.ref("https://GitLab.Example.com/acme/widgets/-/merge_requests/3/diffs?q=1")
    #expect(ref == GitLab.Ref(host: "gitlab.example.com", project: "acme/widgets", number: 3))
  }

  @Test func aWaitReadsAMergeRequestURL() {
    #expect(
      Wait.PullRequest(parsing: "pr:https://gitlab.com/acme/widgets/-/merge_requests/12")
        == Wait.PullRequest(repository: "acme/widgets", number: 12, host: "gitlab.com"))
  }

  @Test func aGitHubNodeIdIsNotAMergeRequest() {
    #expect(!GitLab.isMR("PR_kwDOAbc"))
  }

  @Test func aHostEntryMayBeAURLOrCarryAPort() {
    #expect(GitLab.hostName("https://git.example.com") == "git.example.com")
    #expect(GitLab.hostName("https://git.example.com:443/group") == "git.example.com")
    #expect(GitLab.hostName("Git.Example.com:443") == "git.example.com")
    var settings = GitLabSettings()
    settings.hosts = ["https://git.example.com", "git.example.com:443"]
    #expect(settings.hostSet == Set(["git.example.com"]))
  }

  @Test func pathIDEncodesSlashes() {
    #expect(GitLab.pathID("acme/team/widgets") == "acme%2Fteam%2Fwidgets")
    #expect(
      GitLab.apiPath(project: "acme/team/widgets", number: 4) == "projects/acme%2Fteam%2Fwidgets/merge_requests/4")
  }

  @Test func anOpenMergeRequestWinsOverANewerClosedOneFromAnotherFork() {
    let open = mr(iid: 4, state: "opened", source: 9)
    let closed = mr(iid: 8, state: "merged", source: 9)
    let other = mr(iid: 9, state: "opened", source: 3)
    #expect(GitLab.choose([other, closed, open], sourceProjectID: 9)?["iid"]?.int == 4)
    #expect(GitLab.choose([closed], sourceProjectID: 9)?["iid"]?.int == 8)
    #expect(GitLab.choose([other], sourceProjectID: 9) == nil)
  }

  @Test func anOpenMergeRequestBecomesAPullRequest() {
    let pr = GitLab.pullRequest(
      mr: mr(iid: 12, state: "opened", source: 1, pipeline: "running", detailed: "mergeable", draft: true),
      approvals: ["approvals_required": 1, "approved": false, "approved_by": []], host: "gitlab.com",
      project: "acme/widgets")
    #expect(pr?.id == "https://gitlab.com/acme/widgets/-/merge_requests/12")
    #expect(pr?.number == 12)
    #expect(pr?.repo == "acme/widgets")
    #expect(pr?.state == .open)
    #expect(pr?.draft == true)
    #expect(pr?.head == "haacked/x")
    #expect(pr?.headSha == "abc")
    #expect(pr?.base == "main")
    #expect(pr?.checks == "PENDING")
    #expect(pr?.mergeable == .mergeable)
    #expect(pr?.defaultBranch == nil)
    #expect(pr?.reviewDecision == .reviewRequired)
    #expect(pr?.reviewDecisionRead == true)
    #expect(pr?.author == "ada")
    #expect(pr?.labels == ["bug"])
  }

  @Test func oneApprovalOfTwoStillNeedsReview() {
    let pr = GitLab.pullRequest(
      mr: mr(iid: 3, state: "opened", source: 1, pipeline: "success", detailed: "mergeable"),
      approvals: [
        "approvals_required": 2, "approvals_left": 1, "approved": false,
        "approved_by": [["user": ["username": "ada"]]],
      ], host: "gitlab.com", project: "acme/widgets")
    #expect(pr?.reviewDecision == .reviewRequired)
    #expect(pr?.verdicts == [Review(author: "ada", state: "APPROVED")])
  }

  @Test(arguments: gitlabMergeStatuses)
  func eachDetailedMergeStatusMaps(_ status: String, _ expected: Mergeable) {
    #expect(GitLab.mergeable(of: ["detailed_merge_status": .string(status)]) == expected)
    #expect((GitLab.blockReason(status) != nil) == (expected == .blocked))
  }

  @Test(arguments: [
    ("can_be_merged", Mergeable.mergeable), ("cannot_be_merged", .conflicting), ("unchecked", .unknown),
  ])
  func anOlderServerFallsBackToMergeStatus(_ status: String, _ expected: Mergeable) {
    #expect(GitLab.mergeable(of: ["merge_status": .string(status)]) == expected)
  }

  @Test func aBlockedMergeRequestSaysWhatBlocksIt() throws {
    let pr = try #require(
      GitLab.pullRequest(
        mr: mr(iid: 4, state: "opened", source: 1, pipeline: "success", detailed: "discussions_not_resolved"),
        approvals: ["approved_by": [["user": ["username": "ada"]]]], host: "gitlab.com", project: "acme/widgets",
        defaultBranch: "main"))
    #expect(pr.mergeStatus == "discussions_not_resolved")

    let v = Attention.evaluate(session(), try prFacts(pr), now: 10)

    #expect(v.reason == "GitLab is blocking #4 on unresolved discussions; approved by ada")
  }

  @Test func anUnapprovedBlockedMergeRequestNeedsYouAndIsNotApproved() throws {
    let pr = try #require(
      GitLab.pullRequest(
        mr: mr(iid: 4, state: "opened", source: 1, pipeline: "success", detailed: "discussions_not_resolved"),
        approvals: ["approvals_required": 0, "approved": true, "approved_by": []], host: "gitlab.com",
        project: "acme/widgets", defaultBranch: "main"))
    #expect(!pr.isApproved)

    let v = Attention.evaluate(session(), try prFacts(pr), now: 10)

    #expect(v.state == .needsYou)
    #expect(v.reason == "GitLab is blocking #4 on unresolved discussions")
    #expect(BoardColumn.prColumn(pr) != .approved)
  }

  @Test func aMergeRequestGitLabIsStillCheckingNamesGitLab() throws {
    let pr = try #require(
      GitLab.pullRequest(
        mr: mr(iid: 4, state: "opened", source: 1, pipeline: "success", detailed: "checking"),
        approvals: ["approved_by": [["user": ["username": "ada"]]]], host: "gitlab.com", project: "acme/widgets",
        defaultBranch: "main"))

    let v = Attention.evaluate(session(), try prFacts(pr), now: 10)

    #expect(v.reason.hasPrefix("GitLab is still checking whether #4 can merge"))
  }

  @Test(arguments: [("ci_must_pass", "FAILURE"), ("mergeable", "SUCCESS")])
  func aSkippedPipelineCountsAsPassedOnlyWhenGitLabAcceptsIt(_ detailed: String, _ checks: String) {
    let skipped = mr(iid: 4, state: "opened", source: 1, pipeline: "skipped", detailed: detailed)
    #expect(GitLab.checks(of: skipped) == checks)
  }

  @Test func aManualJobIsNotChecksRunning() throws {
    let pr = GitLab.pullRequest(
      mr: mr(iid: 6, state: "opened", source: 1, pipeline: "manual", detailed: "mergeable"),
      approvals: ["approvals_required": 0, "approved": true], host: "gitlab.com", project: "acme/widgets",
      defaultBranch: "main")
    let read = try #require(pr)
    #expect(read.checks == "MANUAL")
    #expect(Attention.mergeBlocker(read, SessionFacts()) == .unrecognizedChecks("MANUAL"))
  }

  @Test func theProjectsDefaultBranchBlocksAStackedMergeRequest() {
    let pr = GitLab.pullRequest(
      mr: mr(iid: 5, state: "opened", source: 1, pipeline: "success", detailed: "mergeable", target: "feature"),
      approvals: ["approvals_required": 0, "approved": true], host: "gitlab.com", project: "acme/widgets",
      defaultBranch: "main")
    #expect(pr?.base == "feature")
    #expect(pr?.defaultBranch == "main")
  }

  @Test func anApprovalAndAFailedPipelineShowOnThePullRequest() {
    let pr = GitLab.pullRequest(
      mr: mr(iid: 2, state: "opened", source: 1, pipeline: "failed", detailed: "conflict"),
      approvals: ["approved": true, "approved_by": [["user": ["username": "ada"]]]], host: "gitlab.com",
      project: "acme/widgets")
    #expect(pr?.checks == "FAILURE")
    #expect(pr?.mergeable == .conflicting)
    #expect(pr?.reviewDecision == .approved)
    #expect(pr?.verdicts == [Review(author: "ada", state: "APPROVED")])
    #expect(pr?.status == .approved)
  }

  @Test func aProjectWithNoApprovalRulesOffersAPlainMerge() throws {
    let pr = try #require(
      GitLab.pullRequest(
        mr: mr(iid: 4, state: "opened", source: 1, pipeline: "success", detailed: "mergeable"),
        approvals: ["approvals_required": 0, "approved": true, "approved_by": []], host: "gitlab.com",
        project: "acme/widgets", defaultBranch: "main"))
    #expect(pr.reviewDecision == nil)
    #expect(pr.reviewDecisionRead == true)

    let v = Attention.evaluate(session(), try prFacts(pr), now: 10)

    #expect(v.options.map(\.label) == ["Merge #4", "Acknowledge"])
    #expect(v.options.first?.recommended == true)
  }

  @Test func noRequiredApprovalLeavesTheDecisionUnreadOfARequirement() {
    let pr = GitLab.pullRequest(
      mr: mr(iid: 2, state: "merged", source: 1, pipeline: "success", detailed: "not_open"),
      approvals: ["approvals_required": 0, "approved": false], host: "gitlab.com", project: "acme/widgets")
    #expect(pr?.state == .merged)
    #expect(pr?.checks == "SUCCESS")
    #expect(pr?.reviewDecision == nil)
    #expect(pr?.reviewDecisionRead == true)
    #expect(pr?.needsReview == false)
    #expect(pr?.mergeCommit == "def")
  }

  @Test func aMissingApprovalsReadLeavesTheDecisionUnread() {
    let pr = GitLab.pullRequest(
      mr: mr(iid: 2, state: "opened", source: 1, pipeline: "skipped"), approvals: nil, host: "gitlab.com",
      project: "acme/widgets")
    #expect(pr?.checks == "SUCCESS")
    #expect(pr?.reviewDecisionRead == nil)
    #expect(pr?.awaitsReview == true)
  }

  /// Only a merge request whose source and target are the same project has its head in that project.
  @Test func readsWhetherTheSourceIsAnotherProject() {
    func crossRepo(target: JSON?) -> Bool? {
      var object = mr(iid: 2, state: "merged", source: 1).object ?? [:]
      object["target_project_id"] = target
      return GitLab.pullRequest(mr: .object(object), approvals: nil, host: "gitlab.com", project: "acme/widgets")?
        .crossRepo
    }
    #expect(crossRepo(target: 1) == false)
    #expect(crossRepo(target: 7) == true)
    #expect(crossRepo(target: nil) == nil)
  }

  @Test(arguments: [
    ("git@gitlab.com:Acme/widgets.git", true, false),
    ("https://gitlab.example.com/acme/widgets.git", false, false),
    ("git@gitlab.com:acme/other.git", false, false),
    ("git@github.com:acme/widgets.git", false, true),
    ("https://token@git.example.com/acme/widgets.git", false, false),
  ])
  func matchesARemoteToTheRepoOfThePR(_ url: String, isMergeRequests: Bool, isPullRequests: Bool) throws {
    let mergeRequest = try #require(
      GitLab.pullRequest(
        mr: mr(iid: 2, state: "merged", source: 1), approvals: nil, host: "gitlab.com", project: "acme/widgets"))
    var pullRequest = mergeRequest
    pullRequest.url = "https://github.com/acme/widgets/pull/2"
    pullRequest.id = "PR_2"
    let found = ForgeRepo(remoteURL: url, gitlabHosts: [])
    #expect((found?.isRepo(of: mergeRequest) ?? false) == isMergeRequests)
    #expect((found?.isRepo(of: pullRequest) ?? false) == isPullRequests)
  }

  /// The repo that each remote URL names, as `ForgeRepo.description` prints it, or nil for a URL that names none.
  @Test(
    arguments: [
      ("https://github.com/acme/widgets.git", "acme/widgets"),
      ("git@github.com:acme/widgets.git", "acme/widgets"),
      ("ssh://git@github.com/acme/widgets", "acme/widgets"),
      ("ssh://git@ssh.github.com:443/acme/widgets.git", "acme/widgets"),
      ("https://github.com:443/acme/widgets", "acme/widgets"),
      ("https://github.com:8443/acme/widgets", nil),
      ("file://github.com/acme/widgets.git", nil),
      ("git://github.com/acme/widgets.git", nil),
      ("ext::https://github.com/acme/widgets", nil),
      ("HTTPS://github.com/acme/widgets", nil),
      ("https://github.com/contributor/widgets.git?access_token=SECRET", "contributor/widgets"),
      ("https://github.com/acme/widgets#SECRET", "acme/widgets"),
      ("git@github.com:acme/widgets.git?access_token=SECRET", nil),
      ("ssh://git@github.com/acme/widgets?access_token=SECRET", nil),
      ("https://github.com/acme/%77idgets", nil),
      ("https://gitlab.example.com/acme/widgets.git", "gitlab.example.com/acme/widgets"),
      ("https://gitlab.example.com:443/acme/widgets.git", "gitlab.example.com/acme/widgets"),
      ("https://gitlab.example.com:8443/acme/widgets.git", "gitlab.example.com:8443/acme/widgets"),
      ("http://gitlab.example.com:8080/acme/widgets", "gitlab.example.com:8080/acme/widgets"),
      ("https://gitlab.example.com:/acme/widgets", nil),
      ("ssh://git@gitlab.example.com:2222/acme/sub/widgets.git", "gitlab.example.com/acme/sub/widgets"),
      ("https://oauth2:s3cr3t@gitlab.com/acme/widgets.git", "gitlab.com/acme/widgets"),
      ("https://gitlab.com/acme/widgets.git?private_token=SECRET", "gitlab.com/acme/widgets"),
      ("file://gitlab.com/acme/widgets.git", nil),
      ("/srv/git/acme/widgets.git", nil),
      ("https://token@git.example.com/acme/widgets.git", nil),
    ] as [(String, String?)])
  func namesTheRepoOfARemoteURL(_ url: String, names: String?) {
    #expect(ForgeRepo(remoteURL: url, gitlabHosts: [])?.description == names)
  }

  /// The remote's URLs as the config holds them, the URL that git reads, the URLs that git pushes to, and the first
  /// one that is not the PR's repo. The config's URL passes through `insteadOf` and `pushInsteadOf` to the last two.
  @Test(
    arguments: [
      ([prHTTPS], prHTTPS, [prHTTPS], nil),
      ([prSSH], prSSH, [prSSH], nil),
      ([prHTTPS], prHTTPS, [prSSH], nil),
      ([prHTTPS], prOnDisk, [prOnDisk], nil),
      ([prHTTPS, prSSH], prOnDisk, [prSSH], nil),
      ([prHTTPS], nil, [prHTTPS], nil),
      ([prHTTPS], prHTTPS, [forkHTTPS], forkHTTPS),
      ([prHTTPS], prHTTPS, [forkOnDisk], forkOnDisk),
      ([prHTTPS], prOnDisk, [forkOnDisk], forkOnDisk),
      ([prHTTPS], prOnDisk, [prOnDisk, forkOnDisk], forkOnDisk),
      ([prHTTPS], nil, [prOnDisk], prOnDisk),
      ([prHTTPS], forkHTTPS, [forkHTTPS], forkHTTPS),
      ([prHTTPS], forkHTTPS, [prHTTPS], forkHTTPS),
      ([prHTTPS, forkHTTPS], prHTTPS, [forkHTTPS], forkHTTPS),
      ([forkHTTPS], forkHTTPS, [forkHTTPS], forkHTTPS),
      ([prOnDisk], prOnDisk, [prOnDisk], prOnDisk),
      ([prHTTPS], prHTTPS, ["file://github.com/acme/widgets.git"], "file://github.com/acme/widgets.git"),
    ] as [([String], String?, [String], String?)])
  func findsTheURLOfARemoteThatIsNotThePRsRepo(
    configured: [String], read: String?, pushed: [String], other: String?
  ) {
    let pr = samplePR(state: .merged)
    #expect(
      ForgeRepo.firstURL(offRepoOf: pr, configured: configured, read: read, pushed: pushed, gitlabHosts: []) == other)
  }

  /// The push URLs that a read of `read` says nothing about.
  @Test(
    arguments: [
      (prHTTPS, [prHTTPS], []),
      (prHTTPS, [prSSH], []),
      (prOnDisk, [prOnDisk], []),
      (prHTTPS, [forkHTTPS], [forkHTTPS]),
      (prOnDisk, [forkOnDisk], [forkOnDisk]),
      (prOnDisk, [prHTTPS], [prHTTPS]),
      (prHTTPS, [prHTTPS, forkHTTPS, forkOnDisk], [forkHTTPS, forkOnDisk]),
      (nil, [prHTTPS], [prHTTPS]),
    ] as [(String?, [String], [String])])
  func namesThePushURLsThatMayBeAnotherRepoThanTheOneRead(read: String?, pushed: [String], elsewhere: [String]) {
    #expect(ForgeRepo.pushedElsewhere(pushed, read: read, gitlabHosts: []) == elsewhere)
  }

  /// What `git config -z --get-regexp` prints for the entries, in order.
  private static func listing(_ entries: [(String, String)]) -> String {
    entries.map { "\($0.0)\n\($0.1)\0" }.joined()
  }

  /// The config names a remote by the text between `remote.` and the last dot of the key. A branch can track a value
  /// that the config doesn't name.
  @Test(
    arguments: [
      ("origin", [prHTTPS, forkHTTPS]),
      ("upstream", [prSSH]),
      ("origin2", [forkOnDisk]),
      ("team.mirror", [prOnDisk]),
      ("emptyPush", [prHTTPS]),
      ("empty", []),
      (tokenURL, [prHTTPS]),
      ("Origin", []),
      ("orig", []),
      (prHTTPS, []),
      (".", []),
      ("../widgets", []),
    ] as [(String, [String])])
  func readsTheURLsOfARemoteThatTheConfigNames(name: String, urls: [String]) {
    let config = RemoteConfig(
      listing: Self.listing([
        ("remote.origin.pushurl", forkHTTPS), ("remote.origin.url", prHTTPS), ("remote.upstream.url", prSSH),
        ("remote.origin2.url", forkOnDisk), ("remote.team.mirror.url", prOnDisk), ("remote.\(tokenURL).url", prHTTPS),
        ("remote.emptyPush.url", prHTTPS), ("remote.emptyPush.pushurl", ""), ("remote.empty.url", ""),
        ("url.\(forkOnDisk).insteadof", "origin"), ("remote.upstream.fetch", "+refs/heads/*:refs/remotes/upstream/*"),
      ]))
    #expect(config.urls(of: name) == urls)
  }

  /// git rewrites a tracked value that the config doesn't name as it rewrites a remote's URL: the longest `insteadOf`
  /// that starts it for a read, and the longest `pushInsteadOf` for a push, else the read's URL.
  @Test(
    arguments: [
      ([], prHTTPS, prHTTPS, prHTTPS),
      ([("url.\(prOnDisk).insteadof", prHTTPS)], prHTTPS, prOnDisk, prOnDisk),
      ([("url.\(forkOnDisk).pushinsteadof", prHTTPS)], prHTTPS, prHTTPS, forkOnDisk),
      (
        [("url.\(prOnDisk).insteadof", prHTTPS), ("url.\(forkOnDisk).pushinsteadof", prHTTPS)], prHTTPS, prOnDisk,
        forkOnDisk
      ),
      (
        [("url.git@github.com:.pushinsteadof", "https://github.com/")], prHTTPS, prHTTPS,
        "git@github.com:acme/widgets.git"
      ),
      (
        [
          ("url.git@github.com:.pushinsteadof", "https://github.com/"),
          ("url.\(forkOnDisk).pushinsteadof", "https://github.com/acme/"),
        ], prHTTPS, prHTTPS, "\(forkOnDisk)widgets.git"
      ),
      (
        [("url./first/.insteadof", "https://github.com/"), ("url./second/.insteadof", "https://github.com/")],
        prHTTPS, "/first/acme/widgets.git", "/first/acme/widgets.git"
      ),
      ([("url.\(forkOnDisk).pushinsteadof", forkHTTPS)], prHTTPS, prHTTPS, prHTTPS),
      ([("url.\(forkOnDisk).pushinsteadof", "HTTPS://github.com/")], prHTTPS, prHTTPS, prHTTPS),
      ([("url.\(forkOnDisk).pushinsteadof", prSSH)], prSSH, prSSH, forkOnDisk),
      ([("url.\(forkOnDisk)/.pushinsteadof", "../")], "../widgets", "../widgets", "\(forkOnDisk)/widgets"),
      ([("url.a.insteadof.pushinsteadof", prHTTPS)], prHTTPS, prHTTPS, "a.insteadof"),
      ([("remote.\(prHTTPS).pushinsteadof", prHTTPS), ("url.x.insteadof", "")], prHTTPS, "x\(prHTTPS)", "x\(prHTTPS)"),
    ] as [([(String, String)], String, String, String)])
  func rewritesATrackedValueThatTheConfigDoesNotName(
    rules: [(String, String)], tracked: String, read: String, pushed: String
  ) {
    let config = RemoteConfig(listing: Self.listing(rules))
    #expect(config.contacted(tracked, push: false) == read)
    #expect(config.contacted(tracked, push: true) == pushed)
  }

  /// A self-hosted GitLab on another port is another instance than the one on the same hostname.
  @Test(arguments: [
    ("https://gitlab.example.com/acme/widgets.git", "gitlab.example.com", true),
    ("git@gitlab.example.com:acme/widgets.git", "gitlab.example.com", true),
    ("https://gitlab.example.com:8443/acme/widgets.git", "gitlab.example.com", false),
    ("https://gitlab.example.com:8443/acme/widgets.git", "gitlab.example.com:8443", true),
    ("https://gitlab.example.com/acme/widgets.git", "gitlab.example.com:8443", false),
    ("git@gitlab.example.com:acme/widgets.git", "gitlab.example.com:8443", false),
  ])
  func matchesARemoteToTheHostAndPortOfTheMergeRequest(_ url: String, host: String, matches: Bool) throws {
    var mergeRequest = try #require(
      GitLab.pullRequest(
        mr: mr(iid: 2, state: "merged", source: 1), approvals: nil, host: host, project: "acme/widgets"))
    mergeRequest.url = GitLab.page(host: host, project: "acme/widgets", number: 2)
    #expect(mergeRequest.gitlabHost == host)
    #expect((ForgeRepo(remoteURL: url, gitlabHosts: [])?.isRepo(of: mergeRequest) ?? false) == matches)
  }

  private func mr(
    iid: Int, state: String, source: Int, pipeline: String? = nil, detailed: String? = nil, draft: Bool = false,
    target: String = "main"
  ) -> JSON {
    var object: [String: JSON] = [
      "iid": .number(Double(iid)), "state": .string(state), "title": "Fix it", "draft": .bool(draft),
      "source_branch": "haacked/x", "target_branch": .string(target), "sha": "abc",
      "source_project_id": .number(Double(source)),
      "web_url": .string("https://gitlab.com/acme/widgets/-/merge_requests/\(iid)"),
      "author": ["username": "ada"], "labels": [["name": "bug"]], "merged_at": "2026-01-02T00:00:00Z",
      "merge_commit_sha": "def",
    ]
    if let pipeline { object["head_pipeline"] = ["status": .string(pipeline)] }
    if let detailed { object["detailed_merge_status"] = .string(detailed) }
    return .object(object)
  }
}

/// A note as the notes endpoint lists it. A nil `author` or `at` leaves that field out.
private func gitlabNote(
  _ body: String, by author: String? = "ada", at: String? = "2030-06-15T12:00:01.000Z", system: Bool = true,
  type: String? = nil
) -> JSON {
  var object: [String: JSON] = ["body": .string(body), "system": .bool(system), "type": type.map(JSON.string) ?? .null]
  if let author { object["author"] = ["username": .string(author)] }
  if let at { object["created_at"] = .string(at) }
  return .object(object)
}

/// Notes that are not reviews. Each is a system note GitLab writes for something else, a comment on the
/// conversation, a note that only looks like a review, or a review note that lacks its author or its time.
private let notesThatAreNotReviews: [JSON] = [
  gitlabNote("unapproved this merge request"),
  gitlabNote("requested review from @bo"),
  gitlabNote("added 1 commit"),
  gitlabNote("resolved all threads"),
  gitlabNote("changed this line in version 2 of the diff", type: "DiffNote"),
  gitlabNote("Approved this merge request"),
  gitlabNote("approved this merge request "),
  gitlabNote("approved this merge request", system: false),
  gitlabNote("left review comments", system: false, type: "DiscussionNote"),
  gitlabNote("Looks good to me", system: false),
  gitlabNote("Looks good to me", system: false, type: "DiscussionNote"),
  gitlabNote("approved this merge request", by: nil),
  gitlabNote("approved this merge request", by: ""),
  gitlabNote("nit: rename this", by: nil, system: false, type: "DiffNote"),
  gitlabNote("approved this merge request", at: nil),
  gitlabNote("approved this merge request", at: "yesterday"),
  gitlabNote("nit: rename this", at: nil, system: false, type: "DiffNote"),
  .object([
    "body": "approved this merge request", "system": true, "author": .null, "created_at": "2030-06-15T12:00:01Z",
  ]),
]

/// Times around the wait, which `PRWaitTests.set` sets at 2030-06-15T12:00:00Z.
private let beforeWait = "2030-06-15T11:59:59.000Z"
private let afterWait = "2030-06-15T12:00:01.000Z"
private let later = "2030-06-15T12:05:00.000Z"
private let latest = "2030-06-15T12:10:00.000Z"

/// `GitLab.reviews(of:)` and the review waits that a merge request built with notes settles.
extension GitLabMergeRequest {
  @Test(arguments: [
    ("approved this merge request", "APPROVED"), ("requested changes", "CHANGES_REQUESTED"),
    ("left review comments", "COMMENTED"),
  ])
  func aReviewSystemNoteBecomesAReviewAtItsTime(_ body: String, _ state: String) {
    let reviews = GitLab.reviews(of: [gitlabNote(body, at: "2030-06-15T12:00:01.505Z")])

    #expect(reviews == [Review(author: "ada", state: state, submittedAt: "2030-06-15T12:00:01.505Z")])
  }

  @Test func anInlineCommentOnTheDiffIsACommentedReview() {
    let reviews = GitLab.reviews(of: [gitlabNote("nit: rename this", system: false, type: "DiffNote")])

    #expect(reviews == [Review(author: "ada", state: "COMMENTED", submittedAt: afterWait)])
  }

  @Test(arguments: notesThatAreNotReviews)
  func aNoteThatIsNotAReviewIsSkipped(_ note: JSON) {
    #expect(GitLab.reviews(of: [note]).isEmpty)
  }

  @Test(
    arguments: [nil, .null, ["body": "approved this merge request"], "approved this merge request", .number(3)]
      as [JSON?])
  func notesThatAreNotAListGiveNoReviews(_ notes: JSON?) {
    #expect(GitLab.reviews(of: notes).isEmpty)
  }

  /// The poller asks for the newest notes first. A sort on the text of `created_at` puts `12:00:00.500Z` before
  /// `12:00:00Z` and an earlier time in another zone after both.
  @Test func reviewsComeOldestFirstByTimeWhateverTheNotesOrder() {
    let notes: JSON = [
      gitlabNote("left review comments", by: "cy", at: "2030-06-15T12:00:00.500Z"),
      gitlabNote("unapproved this merge request", by: "bo", at: "2030-06-15T12:00:00.250Z"),
      gitlabNote("approved this merge request", by: "bo", at: "2030-06-15T12:00:00Z"),
      gitlabNote("nit", by: "di", at: "2030-06-15T13:30:00.000+02:00", system: false, type: "DiffNote"),
      gitlabNote("requested changes", by: "ada", at: "2030-06-15T13:00:00.000+02:00"),
    ]

    let reviews = GitLab.reviews(of: notes)

    #expect(reviews.map(\.author) == ["ada", "di", "bo", "cy"])
  }

  @Test func aMergeRequestReadWithoutNotesHasNoReviews() throws {
    let pr = try #require(gitlabPR(notes: nil))

    #expect(pr.reviews.isEmpty)
  }

  /// Notes add the timed reviews and leave every other field as the approvals endpoint and the merge request set it.
  @Test func notesChangeOnlyTheReviews() throws {
    let without = try #require(gitlabPR(notes: nil))
    var withNotes = try #require(gitlabPR(notes: [gitlabNote("approved this merge request", by: "bo")]))
    #expect(withNotes.reviews == [Review(author: "bo", state: "APPROVED", submittedAt: afterWait)])

    withNotes.reviews = []

    #expect(withNotes == without)
  }

  @Test func anApprovalAfterTheWaitResolvesAReviewWait() throws {
    let pr = try #require(gitlabPR(notes: [gitlabNote("approved this merge request", at: afterWait)]))

    let settlement = reviewWait().settlement(of: pr)

    #expect(settlement?.outcome == "ada approved")
    #expect(settlement?.changedAt == Transcript.milliseconds(afterWait))
    #expect(settlement?.met == true)
  }

  @Test func anApprovalBeforeTheWaitDoesNotResolveIt() throws {
    let pr = try #require(gitlabPR(notes: [gitlabNote("approved this merge request", at: beforeWait)]))

    #expect(reviewWait().resolution(of: pr) == nil)
  }

  @Test func anUnapprovalAfterTheWaitDoesNotResolveIt() throws {
    let pr = try #require(
      gitlabPR(notes: [
        gitlabNote("unapproved this merge request", at: later),
        gitlabNote("approved this merge request", at: beforeWait),
      ]))

    #expect(reviewWait().resolution(of: pr) == nil)
  }

  @Test func aReapprovalAfterAnUnapprovalResolvesTheWait() throws {
    let pr = try #require(
      gitlabPR(notes: [
        gitlabNote("approved this merge request", at: latest),
        gitlabNote("unapproved this merge request", at: later),
        gitlabNote("approved this merge request", at: beforeWait),
      ]))

    let settlement = reviewWait().settlement(of: pr)

    #expect(settlement?.outcome == "ada approved")
    #expect(settlement?.changedAt == Transcript.milliseconds(latest))
  }

  /// The notes come newest first, as the poller reads them, so the newest review wins only after the sort.
  @Test(arguments: [
    (
      [gitlabNote("approved this merge request", at: later), gitlabNote("left review comments", at: afterWait)],
      "ada approved"
    ),
    (
      [gitlabNote("left review comments", at: later), gitlabNote("approved this merge request", at: afterWait)],
      "ada reviewed"
    ),
    (
      [
        gitlabNote("requested changes", at: latest),
        gitlabNote("nit", at: later, system: false, type: "DiffNote"),
        gitlabNote("approved this merge request", at: afterWait),
      ], "ada requested changes"
    ),
    (
      [gitlabNote("nit", at: latest, system: false, type: "DiffNote"), gitlabNote("requested changes", at: afterWait)],
      "ada reviewed"
    ),
  ])
  func theNewestReviewAfterTheWaitNamesTheOutcome(_ notes: [JSON], _ outcome: String) throws {
    let pr = try #require(gitlabPR(notes: .array(notes)))

    #expect(reviewWait().resolution(of: pr) == outcome)
  }

  @Test func aConversationCommentAfterTheWaitDoesNotResolveIt() throws {
    let pr = try #require(
      gitlabPR(notes: [gitlabNote("Looks good to me", at: later, system: false, type: "DiscussionNote")]))

    #expect(reviewWait().resolution(of: pr) == nil)
  }

  @Test func aReviewByAnotherPersonDoesNotResolveIt() throws {
    let pr = try #require(gitlabPR(notes: [gitlabNote("approved this merge request", by: "bo", at: later)]))

    #expect(reviewWait(who: "ada").resolution(of: pr) == nil)
  }

  @Test func aReviewBetweenSinceAndTheWaitResolvesIt() throws {
    let pr = try #require(gitlabPR(notes: [gitlabNote("approved this merge request", at: "2030-06-15T11:30:00.000Z")]))
    var wait = reviewWait()
    wait.since = PRWaitTests.since

    #expect(wait.resolution(of: pr) == "ada approved")
  }

  @Test func aBotReviewWaitThatNamesTheBotResolvesOnItsInlineComment() throws {
    let bot = "project_7_bot_3f2a9c"
    let pr = try #require(gitlabPR(notes: [gitlabNote("nit", by: bot, at: later, system: false, type: "DiffNote")]))

    #expect(reviewWait(.botReview, who: bot).resolution(of: pr) == "\(bot) reviewed")
  }

  /// GitLab's note author has no bot flag, so the wait ends unmet and asks for the bot's name. `sb wait` refuses
  /// this wait when it can see that the target is a merge request.
  @Test func aBotReviewWaitWithoutWhoEndsUnmetOnAMergeRequest() throws {
    let bot = "project_7_bot_3f2a9c"
    let pr = try #require(
      gitlabPR(notes: [
        gitlabNote("left review comments", by: bot, at: later),
        gitlabNote("nit", by: bot, at: later, system: false, type: "DiffNote"),
      ]))

    let settlement = try #require(reviewWait(.botReview, who: nil).settlement(of: pr))
    #expect(settlement.met == false)
    #expect(settlement.outcome.contains("needs who"), "\(settlement.outcome)")
  }

  /// GitLab writes a submitted review's verdict and its diff comments as separate notes, in either order.
  @Test(arguments: [
    (
      [
        gitlabNote("nit", at: "2030-06-15T12:05:00.500Z", system: false, type: "DiffNote"),
        gitlabNote("requested changes", at: "2030-06-15T12:05:00.000Z"),
      ], "ada requested changes"
    ),
    (
      [
        gitlabNote("approved this merge request", at: later),
        gitlabNote("nit", at: later, system: false, type: "DiffNote"),
      ], "ada approved"
    ),
    (
      [
        gitlabNote("requested changes", at: "2030-06-15T12:05:30.000Z"),
        gitlabNote("nit", at: later, system: false, type: "DiffNote"),
      ], "ada requested changes"
    ),
  ])
  func aDiffCommentInTheSameSubmissionDoesNotHideItsVerdict(_ notes: [JSON], _ outcome: String) throws {
    let pr = try #require(gitlabPR(notes: .array(notes)))

    #expect(reviewWait().resolution(of: pr) == outcome)
  }

  /// A standalone diff comment soon after a verdict from before the wait still settles the wait.
  @Test func aCommentJustAfterAnEarlierVerdictStillResolvesTheWait() throws {
    let pr = try #require(
      gitlabPR(notes: [
        gitlabNote("nit", at: "2030-06-15T12:00:30.000Z", system: false, type: "DiffNote"),
        gitlabNote("approved this merge request", at: beforeWait),
      ]))

    let settlement = try #require(reviewWait().settlement(of: pr))
    #expect(settlement.met)
    #expect(settlement.changedAt == Transcript.milliseconds("2030-06-15T12:00:30.000Z"))
  }

  @Test func anotherReviewersCommentNearAVerdictStillCounts() {
    let reviews = GitLab.reviews(of: [
      gitlabNote("nit", by: "bo", at: later, system: false, type: "DiffNote"),
      gitlabNote("approved this merge request", at: later),
    ])

    #expect(reviews.map(\.author).sorted() == ["ada", "bo"])
  }

  @Test func aNoteAfterTheMergeIsNotAReview() throws {
    var json = mr(iid: 4, state: "merged", source: 1, pipeline: "success")
    if case .object(var object) = json {
      object["merged_at"] = .string("2030-06-15T12:01:00Z")
      json = .object(object)
    }
    let pr = try #require(
      GitLab.pullRequest(
        mr: json, approvals: nil,
        notes: [gitlabNote("thanks", at: later, system: false, type: "DiffNote")],
        host: "gitlab.com", project: "acme/widgets"))

    #expect(pr.reviews.isEmpty)
    #expect(reviewWait().resolution(of: pr) == "the PR merged first")
  }

  private func gitlabPR(notes: JSON?) -> PullRequest? {
    GitLab.pullRequest(
      mr: mr(iid: 4, state: "opened", source: 1, pipeline: "success", detailed: "not_approved"),
      approvals: [
        "approvals_required": 1, "approvals_left": 0, "approved": true,
        "approved_by": [["user": ["username": "ada"]]],
      ], notes: notes, host: "gitlab.com", project: "acme/widgets", defaultBranch: "main")
  }

  private func reviewWait(_ kind: Wait.Kind = .review, who: String? = "ada") -> Wait {
    var wait = waitOn(kind, who: who)
    wait.created = PRWaitTests.set
    return wait
  }
}

private let prHTTPS = "https://github.com/acme/widgets.git"
private let prSSH = "git@github.com:acme/widgets.git"
private let forkHTTPS = "https://github.com/contributor/widgets.git"
private let prOnDisk = "/srv/git/widgets.git"
private let forkOnDisk = "/srv/git/fork.git"
private let tokenURL = "https://oauth2:s3cr3t@github.com/acme/widgets.git"
