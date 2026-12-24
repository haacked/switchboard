import SwiftUI
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

private let posthog = "PostHog/posthog"

private func pr(url: String = "https://github.com/PostHog/posthog/pull/7") throws -> PRSummary {
  try JSONDecoder().decode(
    PRSummary.self,
    from: Data(
      """
      {"number":7,"url":"\(url)","repo":"\(posthog)","title":"Fix the flags API","state":"MERGED","status":"Merged"}
      """.utf8))
}

/// A work session in the worktree of branch haacked/fix, in a checkout of PostHog/posthog, with a PR and an issue.
private func linkedWork() throws -> SessionSummary {
  var s = notedSession([])
  s.repository = posthog
  s.pr = try pr()
  s.issues = [bodyIssue(394)]
  return s
}

private func kinds(_ s: SessionSummary) -> [SessionInfo.Fact.Kind] {
  SessionInfo(session: s).facts.map(\.kind)
}

/// The facts about the session's PR, issue, and work item.
private func links(_ s: SessionSummary) -> [SessionInfo.Fact.Kind] { kinds(s).filter { !$0.isPlace } }

private func item(_ kind: SessionInfo.Fact.Kind, of s: SessionSummary) -> SessionInfo.Fact? {
  SessionInfo(session: s).facts.first { $0.kind == kind }
}

/// The link line under the reason: the repo, the PR, the issue, and then the branch, or the folder when the session
/// has no branch.
@Suite struct SessionInfoLinks {
  @Test func listsTheRepoPRIssueAndBranchInOrder() throws {
    let s = try linkedWork()

    #expect(kinds(s) == [.repo, .pr, .issue, .branch])
  }

  // MARK: Repo

  @Test func labelsTheRepoWithItsOwnerAndName() throws {
    let s = try linkedWork()

    #expect(item(.repo, of: s)?.text == posthog)
  }

  @Test func labelsTheRepoAsTheRepoLabelsDo() throws {
    let s = try linkedWork()

    #expect(item(.repo, of: s)?.text == RepoLabels.label(for: s))
  }

  /// The label of a long name is cut, so the help is the only place that has all of it.
  @Test(arguments: [posthog, "PostHog/posthog-cloud-infrastructure"])
  func namesTheWholeRepoInItsHelp(_ repo: String) throws {
    var s = try linkedWork()
    s.repository = repo

    #expect(item(.repo, of: s)?.help == "Repo: \(repo)")
  }

  @Test func listsNoRepoForASessionWithNoRepo() {
    #expect(!kinds(needsItem("s1")).contains(.repo))
  }

  /// `RepoLabels` gives a label only to a work session, so a conversation, a chat, or the Operator in a repo shows
  /// none.
  @Test(arguments: [SessionKind.manager, .chat, .operator])
  func listsNoRepoForASessionThatIsNotWork(_ kind: SessionKind) throws {
    var s = try linkedWork()
    s.kind = kind

    #expect(!kinds(s).contains(.repo))
  }

  // MARK: PR

  @Test func showsThePRsStatusLine() throws {
    let s = try linkedWork()

    #expect(item(.pr, of: s)?.text == s.pr?.line)
  }

  @Test func namesThePRsRepoAndTitleInItsHelp() throws {
    let s = try linkedWork()

    #expect(item(.pr, of: s)?.help == "PostHog/posthog: Fix the flags API")
  }

  @Test func listsNoPRForASessionWithNoPR() throws {
    var s = try linkedWork()
    s.pr = nil

    #expect(!kinds(s).contains(.pr))
  }

  /// Any local process can record a `pr` event, and the app opens the PR's link. A PR whose url is not https has no
  /// link, so the line leaves it out.
  @Test(arguments: [
    "http://github.com/PostHog/posthog/pull/7", "file:///tmp/x", "javascript:alert(1)", "",
  ])
  func listsNoPRWhoseURLIsNotHTTPS(_ url: String) throws {
    var s = try linkedWork()
    s.pr = try pr(url: url)

    #expect(!kinds(s).contains(.pr), "\(url)")
  }

  // MARK: Issue

  @Test func showsTheIssueAsTheIssueBadgeDoes() throws {
    let s = try linkedWork()

    #expect(item(.issue, of: s)?.text == IssueBadge.label(for: [bodyIssue(394)], prRepo: posthog))
  }

  @Test func showsTheFirstIssueAndHowManyMore() throws {
    var s = try linkedWork()
    s.issues = [bodyIssue(394), bodyIssue(9, "PostHog/charts")]

    #expect(item(.issue, of: s)?.text == "#394 +1")
  }

  @Test func namesEveryIssueInItsHelp() throws {
    var s = try linkedWork()
    s.issues = [bodyIssue(394), bodyIssue(9, "PostHog/charts")]

    #expect(item(.issue, of: s)?.help == IssueBadge.tooltip(for: s.issues ?? [], prRepo: posthog))
  }

  @Test(arguments: [[SessionIssue]?.none, []])
  func listsNoIssueForASessionWithNoIssues(_ issues: [SessionIssue]?) throws {
    var s = try linkedWork()
    s.issues = issues

    #expect(!kinds(s).contains(.issue))
  }

  @Test func listsTheIssueOfABranchWithoutAPR() throws {
    var s = try linkedWork()
    s.pr = nil
    s.issues = [branchIssue]

    #expect(item(.issue, of: s)?.text == "#123")
  }

  // MARK: Branch and folder

  @Test func showsTheBranch() throws {
    let s = try linkedWork()

    #expect(item(.branch, of: s)?.text == "haacked/fix")
  }

  /// A narrow header truncates the branch, so its tooltip has the whole name too.
  @Test func namesTheFolderInTheBranchsHelp() throws {
    let s = try linkedWork()

    #expect(item(.branch, of: s)?.help == "Branch: haacked/fix\nFolder: /worktrees/posthog/haacked/fix")
  }

  @Test func listsNoFolderWhenTheSessionHasABranch() throws {
    let s = try linkedWork()

    #expect(!kinds(s).contains(.folder))
  }

  @Test func showsTheFolderInPlaceOfAMissingBranch() throws {
    var s = try linkedWork()
    s.branch = nil

    #expect(kinds(s) == [.repo, .pr, .issue, .folder])
    #expect(item(.folder, of: s)?.text == "/worktrees/posthog/haacked/fix")
    #expect(item(.folder, of: s)?.help == "Folder: /worktrees/posthog/haacked/fix")
  }

  @Test func showsOnlyTheFolderForABareSession() {
    let links = SessionInfo(session: needsItem("s1")).facts

    #expect(links.map(\.kind) == [.folder])
    #expect(links.first?.text == "/tmp")
  }

  @Test(arguments: [SessionKind.work, .manager, .chat, .operator], [String?.none, "haacked/fix"])
  func listsExactlyOneOfTheBranchAndTheFolder(_ kind: SessionKind, _ branch: String?) throws {
    var s = try linkedWork()
    s.kind = kind
    s.branch = branch

    let shown = kinds(s).filter { $0 == .branch || $0 == .folder }

    #expect(shown == [branch == nil ? .folder : .branch], "\(kind) \(String(describing: branch))")
  }

  @Test func putsTheBranchLast() throws {
    let s = try linkedWork()

    #expect(kinds(s).last == .branch)
  }

  @Test func putsTheFolderLastWithoutABranch() throws {
    var s = try linkedWork()
    s.branch = nil

    #expect(kinds(s).last == .folder)
  }
}

/// The PR link says how sbd learns of the PR's changes, as `sb get` does. With no source running it says nothing.
@Suite struct SessionInfoPRSource {
  private func session(source: String?) throws -> SessionSummary {
    var s = try linkedWork()
    s.pr?.source = source
    return s
  }

  @Test func withoutASourceTheLinkShowsOnlyTheStatusLine() throws {
    let s = try session(source: nil)

    #expect(item(.pr, of: s)?.text == s.pr?.line)
  }

  @Test func withoutASourceTheHelpNamesOnlyTheRepoAndTitle() throws {
    let s = try session(source: nil)

    #expect(item(.pr, of: s)?.help == "PostHog/posthog: Fix the flags API")
  }

  @Test func anEventsSourceFollowsTheStatusLine() throws {
    let s = try session(source: "events")
    let line = try #require(s.pr?.line)

    #expect(item(.pr, of: s)?.text == line + " (events)")
  }

  @Test func anEventsSourceExplainsItselfInTheHelp() throws {
    let s = try session(source: "events")

    #expect(
      item(.pr, of: s)?.help
        == "PostHog/posthog: Fix the flags API\nsbd learns of this PR's changes from GitHub Event Streams.")
  }

  @Test func aPollingSourceFollowsTheStatusLine() throws {
    let s = try session(source: "polling")
    let line = try #require(s.pr?.line)

    #expect(item(.pr, of: s)?.text == line + " (polling)")
  }

  @Test func aPollingSourceExplainsItselfInTheHelp() throws {
    let s = try session(source: "polling")

    #expect(item(.pr, of: s)?.help == "PostHog/posthog: Fix the flags API\nsbd polls GitHub for this PR's changes.")
  }

  /// The source changes only the PR's item.
  @Test(arguments: ["events", "polling"])
  func theSourceLeavesTheOtherLinksAsTheyWere(_ source: String) throws {
    let plain = try session(source: nil)
    let sourced = try session(source: source)

    #expect(
      SessionInfo(session: sourced).facts.filter { $0.kind != .pr }.map(\.text)
        == SessionInfo(session: plain).facts.filter { $0.kind != .pr }.map(\.text))
  }
}

/// The commits that the branch is ahead of and behind its base follow the branch.
@Suite struct SessionInfoCommits {
  private func session(divergence: BranchDivergence?, prCommits: Int? = nil) throws -> SessionSummary {
    var s = try linkedWork()
    s.divergence = divergence
    s.pr?.state = .open
    s.pr?.commitCount = prCommits
    return s
  }

  private func counts(ahead: Int, behind: Int) -> BranchDivergence {
    BranchDivergence(base: "origin/main", ahead: ahead, behind: behind)
  }

  @Test func showsAheadAndBehindAfterTheBranch() throws {
    let s = try session(divergence: counts(ahead: 1, behind: 3))

    #expect(kinds(s) == [.repo, .pr, .issue, .branch, .commits])
    #expect(item(.commits, of: s)?.text == "↑1 ↓3")
  }

  @Test func namesTheBaseAndTheFetchInTheHelp() throws {
    let s = try session(divergence: counts(ahead: 1, behind: 3))

    #expect(
      item(.commits, of: s)?.help == "1 commit ahead of origin/main and 3 behind it, as of the folder's last fetch")
  }

  @Test func leavesOutABehindCountOfZero() throws {
    let s = try session(divergence: counts(ahead: 2, behind: 0))

    #expect(item(.commits, of: s)?.text == "↑2")
    #expect(item(.commits, of: s)?.help == "2 commits ahead of origin/main, as of the folder's last fetch")
  }

  @Test func leavesOutAnAheadCountOfZero() throws {
    let s = try session(divergence: counts(ahead: 0, behind: 1))

    #expect(item(.commits, of: s)?.text == "↓1")
    #expect(item(.commits, of: s)?.help == "1 commit behind origin/main, as of the folder's last fetch")
  }

  @Test func listsNoCountsWhenBothAreZero() throws {
    let s = try session(divergence: counts(ahead: 0, behind: 0), prCommits: 4)

    #expect(!kinds(s).contains(.commits))
  }

  /// The folder's count wins over the PR's, which can lag a commit that the folder has not pushed.
  @Test func theFoldersAheadCountWinsOverThePRs() throws {
    let s = try session(divergence: counts(ahead: 2, behind: 0), prCommits: 1)

    #expect(item(.commits, of: s)?.text == "↑2")
  }

  @Test func withoutTheFoldersCountThePRsCommitsStandForAhead() throws {
    let s = try session(divergence: nil, prCommits: 1)

    #expect(item(.commits, of: s)?.text == "↑1")
    #expect(item(.commits, of: s)?.help == "1 commit on the PR")
  }

  @Test(arguments: [PRState.merged, .closed])
  func aFinishedPRsCommitsDoNotStandForAhead(_ state: PRState) throws {
    var s = try session(divergence: nil, prCommits: 5)
    s.pr?.state = state

    #expect(!kinds(s).contains(.commits), "\(state)")
  }

  @Test func listsNoCountsWithoutTheFoldersOrThePRs() throws {
    let s = try session(divergence: nil, prCommits: nil)

    #expect(!kinds(s).contains(.commits))
  }

  /// The counts describe a branch, so a session without one shows only its folder.
  @Test func listsNoCountsWithoutABranch() throws {
    var s = try session(divergence: counts(ahead: 1, behind: 3))
    s.branch = nil

    #expect(kinds(s).last == .folder)
    #expect(!kinds(s).contains(.commits))
  }
}

/// A docket row shows the PR that docket reviews, and ignores the row's own `pr`.
@Suite struct SessionInfoDocketRow {
  private func row(url: String = "https://github.com/o/r/pull/1") throws -> SessionSummary {
    var s = docketRow(url: url)
    s.pr?.head = "haacked/x"
    s.branch = "haacked/x-v2"
    s.stack = try prStack(5, stackChain(4...5, repo: "o/r"))
    return s
  }

  @Test func showsOnlyTheReviewedPR() throws {
    let s = try row()

    #expect(links(s) == [.pr])
    let fact = try #require(item(.pr, of: s))
    #expect(fact.text == "#1")
    #expect(fact.help == "o/r#1")
    #expect(fact.url == URL(string: "https://github.com/o/r/pull/1"))
  }

  @Test func namesTheReviewsTitleInTheHelp() throws {
    var s = try row()
    var review = DocketReview(pullRequest: "o/r#1", url: "https://github.com/o/r/pull/1", state: "reviewing")
    review.title = "Fix it"
    s.docket?.review = review

    #expect(item(.pr, of: s)?.help == "o/r#1: Fix it")
  }

  @Test func keepsTheWholeDocketRefWhenItHasNoNumber() throws {
    var s = try row()
    s.docket?.pullRequest = "not a ref"

    #expect(item(.pr, of: s)?.text == "not a ref")
  }

  @Test func showsNoPRWhoseURLIsNotHTTPS() throws {
    #expect(try links(row(url: "http://github.com/o/r/pull/1")).isEmpty)
  }
}

/// The facts that follow the PR's link.
@Suite struct SessionInfoPRFollowers {
  func session(branch: String?, head: String) -> SessionSummary {
    var s = needsItem("a")
    s.branch = branch
    s.pr = PRSummary(PullRequest(id: "PR_5", number: 5, url: "https://github.com/o/r/pull/5", repo: "o/r", head: head))
    return s
  }

  @Test func namesTheHeadWhenItDiffersFromTheFoldersBranch() throws {
    let fact = try #require(item(.head, of: session(branch: "haacked/x-v2", head: "haacked/x")))

    #expect(fact.text == "from haacked/x")
    #expect(fact.help == "The PR's branch is haacked/x. This folder is on the branch haacked/x-v2.")
  }

  @Test func namesTheHeadWhenTheFolderHasNoBranch() throws {
    let fact = try #require(item(.head, of: session(branch: nil, head: "haacked/x")))

    #expect(fact.text == "from haacked/x")
    #expect(fact.help == "The PR's branch is haacked/x.")
  }

  @Test(arguments: [("haacked/x", "haacked/x"), ("haacked/x", ""), (nil, "")])
  func namesNoHeadThatIsTheFoldersBranchOrMissing(_ branch: String?, _ head: String) {
    #expect(item(.head, of: session(branch: branch, head: head)) == nil)
  }

  @Test func theCodeOwnersFollowThePR() {
    var s = needsItem("a")
    s.pr = prWithOwners()

    #expect(links(s) == [.pr, .codeOwners])
  }
}

private func shown(_ titled: SessionInfo.TitledPR) -> String {
  titled.label._resolveText(in: EnvironmentValues())
}

/// The PR as a card's Details shows it.
@Suite struct SessionInfoTitledPR {
  struct Row: CustomTestStringConvertible {
    var scheme = "https"
    var title: String
    var shown: String
    var testDescription: String { "\(scheme), \(title.isEmpty ? "no title" : title)" }
  }

  /// U+2068 and U+2069 keep a right-to-left title in one piece beside the left-to-right status line.
  @Test(arguments: [
    Row(title: "Fix the flags API", shown: "#7 Merged: Fix the flags API"),
    Row(title: "إصلاح API", shown: "#7 Merged: \u{2068}إصلاح API\u{2069}"),
    Row(title: "", shown: "#7 Merged: "),
    Row(scheme: "http", title: "Fix the flags API", shown: "#7 Merged"),
    Row(scheme: "http", title: "إصلاح API", shown: "#7 Merged"),
    Row(scheme: "http", title: "", shown: "#7 Merged"),
  ])
  func showsTheTitleOnlyBesideALink(_ row: Row) throws {
    let url = "\(row.scheme)://github.com/PostHog/posthog/pull/7"
    var s = needsItem("a")
    s.pr = try pr(url: url)
    s.pr?.title = row.title

    let titled = try #require(SessionInfo(session: s).titledPR)

    #expect(shown(titled) == row.shown)
    #expect(titled.url == (row.scheme == "https" ? URL(string: url) : nil))
  }

  @Test func aSessionWithoutAPRHasNone() {
    #expect(SessionInfo(session: needsItem("a")).titledPR == nil)
  }
}

/// A PR's text does not depend on how old sbd's read of it is, or on its host.
@Suite struct SessionInfoPRText {
  @Test func aLateReadLeavesEachTextAsItWas() throws {
    var fresh = try linkedWork()
    fresh.pr?.state = .open
    fresh.pr?.status = .reviewRequired
    fresh.pr?.checks = "PENDING"
    var late = fresh
    late.pr?.lateRead = 1

    #expect(SessionInfo(session: late).facts == SessionInfo(session: fresh).facts)
    #expect(SessionInfo(session: late).titledPR.map(shown) == SessionInfo(session: fresh).titledPR.map(shown))
  }

  @Test func aGitLabMergeRequestIsNumberedLikeAPR() throws {
    var s = needsItem("a")
    s.pr = try pr(url: "https://gitlab.com/acme/app/-/merge_requests/7")

    #expect(item(.pr, of: s)?.text == "#7 Merged")
    #expect(SessionInfo(session: s).titledPR.map(shown) == "#7 Merged: Fix the flags API")
  }
}
