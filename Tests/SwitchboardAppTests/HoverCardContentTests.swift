import Foundation
import SwiftUI
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

private let now: Int64 = 1_800_000_000_000
private let second: Int64 = 1000
private let minute: Int64 = 60 * second
private let hour: Int64 = 60 * minute
private let day: Int64 = 24 * hour

private let posthog = "PostHog/posthog"
private let personalFolder = NSHomeDirectory() + "/.claude-personal"

/// A work session with no repo, branch, PR, issues, group, reply, or account, that did something 42 s ago.
private func bare(
  name: String = "fix-flag-cache-race", state: AttentionState = .working, reason: String = ""
) -> SessionSummary {
  SessionSummary(
    id: "s1", name: name, cwd: "/worktrees/posthog/fix", repo: nil, branch: nil, claudeSessionId: "c", state: state,
    reason: reason, since: now - hour, lastActivity: now - 42 * second, live: true, claudePid: nil, attached: false,
    lastReply: nil, waits: [], notes: [])
}

private func pr(
  number: Int = 130488, repo: String = posthog, title: String = "", state: PRState = .open,
  status: PRStatus = .reviewRequired, checks: String? = nil, queue: TrunkQueueState? = nil
) -> PRSummary {
  var pr = PRSummary(
    PullRequest(id: "PR_\(number)", number: number, url: "https://github.com/\(repo)/pull/\(number)", repo: repo))
  pr.title = title
  pr.state = state
  pr.status = status
  pr.checks = checks
  pr.queue = queue
  return pr
}

private func summary(_ text: String) -> TriageItem {
  TriageItem(title: "Pick one", kind: .decision, summary: text, source: .summary)
}

private func content(_ s: SessionSummary, activeAccount: String = ClaudeAccount.defaultFolder) -> HoverCardContent {
  HoverCardContent(s, activeAccount: activeAccount, now: now)
}

/// Every string the card shows.
private func texts(_ c: HoverCardContent) -> [String] {
  [c.title] + c.details + c.notes + [c.pr, c.summary].compactMap { $0 }
}

/// A session with every fact the card can show.
private func everything() -> SessionSummary {
  var s = bare(state: .needsYou, reason: "answer: should I also update the docs?")
  s.checkout = "/repos/posthog"
  s.branch = "haacked/fix-flag-cache-race"
  s.pr = pr(title: "Fix race in flag cache refresh", checks: "PENDING")
  s.issues = [bodyIssue(174), bodyIssue(9, "PostHog/charts")]
  s.triage = summary("Fixed the retry loop and added a test.\nThe tests pass, and the branch is ready to push.")
  s.lastReply = "A longer reply that the summary replaces."
  s.group = "g1"
  s.groupName = "Flags cache rewrite"
  s.account = "~/.claude-personal"
  s.lastActivity = now - 12 * minute
  return s
}

/// How much room a card that is taller than its room gets.
enum CardRoom: String, CaseIterable, CustomTestStringConvertible {
  case onePointLess, twentyPointsLess, fourHundredPoints, twoHundredFiftyPoints

  var testDescription: String { rawValue }

  func height(whole: CGFloat) -> CGFloat {
    switch self {
    case .onePointLess: whole - 1
    case .twentyPointsLess: whole - 20
    case .fourHundredPoints: 400
    case .twoHundredFiftyPoints: 250
    }
  }
}

/// What a card shows after its notes.
enum CardTail: String, CaseIterable, CustomTestStringConvertible {
  case prLine, problems, summary

  var testDescription: String { rawValue }
}

/// The card that a `HoverCardPanel` shows for a session.
enum OpenCard: String, CaseIterable, CustomTestStringConvertible {
  case session, sessionLink

  var testDescription: String { rawValue }
}

/// The model publishes nothing while the board stays the same, so an open card has to read the clock itself.
@MainActor
@Suite struct HoverCardClockTests {
  @Test(arguments: OpenCard.allCases)
  func anOpenCardShowsANewAgeWhileTheModelStaysTheSame(_ card: OpenCard) async throws {
    HostedView.accessibilityOn
    var s = bare()
    s.lastActivity = nowMs() - 5 * second
    let model = appliedModel([s])
    let (window, anchor) = anchoredWindow()
    let presenter = HoverCardPanel<String>(clickable: false) { id in
      let view =
        switch card {
        case .session: AnyView(HoverCardView(model: model, id: id))
        case .sessionLink: AnyView(SessionLinkCardView(model: model, target: .id(id)))
        }
      return AnyView(view.environment(\.hoverCardRefresh, 0.1))
    }
    presenter.show(s.id, below: HoverAnchor(view: anchor))
    defer { presenter.hide() }
    let content = try #require(presenter.panel?.contentView)
    func age() -> String? {
      content.layoutSubtreeIfNeeded()
      return HostedView.elements(under: content).lazy
        .compactMap { $0.object.value(forKey: "accessibilityValue") as? String }
        .first { $0.hasPrefix("active ") }
    }
    let opened = try #require(age())

    await settle { age() != opened }

    let later = try #require(age())
    #expect(later != opened)
    withExtendedLifetime(window) {}
  }
}

@Suite struct HoverCardContentTests {
  @Test func sessionWithOnlyANameGivesTheNameAndActivity() {
    let c = content(bare())

    #expect(c.title == "fix-flag-cache-race")
    #expect(c.details == ["active 42s ago"])
    #expect(c.pr == nil)
    #expect(c.summary == nil)
  }

  @Test func sessionWithEveryFactGivesEachPartInOrder() {
    let c = content(everything())

    #expect(c.title == "fix-flag-cache-race")
    #expect(
      c.details == [
        "PostHog/posthog · haacked/fix-flag-cache-race",
        "Issues #174, PostHog/charts#9",
        "Flags cache rewrite · personal account · active 12m ago",
      ])
    #expect(
      c.pr == "#130488 Review required, checks pending")
    #expect(c.summary == "Fixed the retry loop and added a test. The tests pass, and the branch is ready to push.")
  }

  @Test func theCardLeavesOutThePRTitle() {
    #expect(!texts(content(everything())).contains { $0.contains("Fix race in flag cache refresh") })
  }

  @Test func theCardLeavesOutTheStateTitle() {
    #expect(!texts(content(everything())).contains { $0.contains("Needs you") })
  }

  @Test func theCardLeavesOutTheOldLinePrefixes() {
    let shown = texts(content(everything()))

    for prefix in ["Summary:", "Last reply:", "Group:", "Project:", "Account:", "Last activity"] {
      #expect(!shown.contains { $0.contains(prefix) }, "\(prefix)")
    }
  }

  @Suite struct Accessibility {
    @Test func everyPartJoinsInOrder() {
      #expect(
        content(everything()).accessibilityText
          == "fix-flag-cache-race. PostHog/posthog · haacked/fix-flag-cache-race. Issues #174, PostHog/charts#9. "
          + "Flags cache rewrite · personal account · active 12m ago. #130488 Review required, checks pending. "
          + "Fixed the retry loop and added a test. The tests pass, and the branch is ready to push.")
    }

    @Test func missingPartsLeaveNoEmptySentences() {
      #expect(content(bare()).accessibilityText == "fix-flag-cache-race. active 42s ago")
    }

    @Test func chipAndSummaryFollowTheDetails() {
      var s = bare(reason: "waits on CI")
      s.pr = pr()
      s.lastActivity = 0

      #expect(
        content(s).accessibilityText == "fix-flag-cache-race. PostHog/posthog. #130488 Review required. Waits on CI")
    }
  }

  @Suite struct Place {
    @Test func prRepoAndBranchShareALine() {
      var s = bare()
      s.pr = pr()
      s.branch = "haacked/fix"

      #expect(content(s).details.first == "PostHog/posthog · haacked/fix")
    }

    @Test func prRepoWinsOverTheFolder() {
      var s = bare()
      s.pr = pr()
      s.checkout = "/repos/other-checkout"
      s.repo = "/repos/other-repo"
      s.branch = "haacked/fix"

      #expect(content(s).details.first == "PostHog/posthog · haacked/fix")
    }

    @Test func folderNameStandsInForTheRepoWithoutAPR() {
      var s = bare()
      s.repo = "/repos/posthog"
      s.branch = "haacked/fix"

      #expect(content(s).details.first == "posthog · haacked/fix")
    }

    @Test func checkoutStandsInForTheRepoWithoutAPR() {
      var s = bare()
      s.checkout = "/Users/me/dev/switchboard"
      s.branch = "haacked/fix"

      #expect(content(s).details.first == "switchboard · haacked/fix")
    }

    @Test func checkoutWinsOverTheRepoFolder() {
      var s = bare()
      s.checkout = "/Users/me/dev/switchboard"
      s.repo = "/repos/posthog"

      #expect(content(s).details.first == "switchboard")
    }

    @Test func folderNameAloneHasNoSeparator() {
      var s = bare()
      s.repo = "/repos/posthog"

      #expect(content(s).details == ["posthog", "active 42s ago"])
    }

    @Test func branchAloneHasNoSeparator() {
      var s = bare()
      s.branch = "haacked/fix"

      #expect(content(s).details == ["haacked/fix", "active 42s ago"])
    }

    @Test func emptyBranchCountsAsNoBranch() {
      var s = bare()
      s.repo = "/repos/posthog"
      s.branch = ""

      #expect(content(s).details.first == "posthog")
    }

    @Test func branchThatEqualsTheNameIsLeftOutBesideTheRepo() {
      var s = bare(name: "haacked/fix")
      s.repo = "/repos/posthog"
      s.branch = "haacked/fix"

      #expect(content(s).details == ["posthog", "active 42s ago"])
    }

    @Test func branchThatEqualsTheNameWithNoRepoLeavesThePlaceOut() {
      var s = bare(name: "haacked/fix")
      s.branch = "haacked/fix"

      #expect(content(s).details == ["active 42s ago"])
    }

    @Test func branchThatOnlyEndsWithTheNameStillShows() {
      var s = bare(name: "fix")
      s.repo = "/repos/posthog"
      s.branch = "haacked/fix"

      #expect(content(s).details.first == "posthog · haacked/fix")
    }
  }

  @Suite struct PRChipText {
    @Test func noPRGivesNoChip() {
      var s = bare()
      s.repo = "/repos/posthog"
      s.branch = "haacked/fix"

      #expect(content(s).pr == nil)
    }

    @Test(arguments: PRStatus.allCases)
    func chipCarriesTheNumberAndTheStatus(_ status: PRStatus) {
      var s = bare()
      s.pr = pr(status: status)

      #expect(content(s).pr == "#130488 \(status.rawValue)")
    }

    @Test func checksFollowTheStatusInLowerCase() {
      var s = bare()
      s.pr = pr(checks: "PENDING")

      #expect(content(s).pr == "#130488 Review required, checks pending")
    }

    @Test func mergedPRShowsMerged() {
      var s = bare(state: .done)
      s.pr = pr(state: .merged, status: .merged, checks: "SUCCESS")

      #expect(content(s).pr == "#130488 Merged, checks success")
    }

    @Test func closedPRShowsClosed() {
      var s = bare(state: .done)
      s.pr = pr(state: .closed, status: .closed)

      #expect(content(s).pr == "#130488 Closed")
    }

    @Test func prInTheTrunkQueueShowsItsQueueState() {
      var s = bare()
      s.pr = pr(status: .approved, checks: "SUCCESS", queue: .testing)

      #expect(content(s).pr == "#130488 Approved, checks success, Trunk testing")
    }

    @Test func prInGitHubsMergeQueueShowsIt() {
      var s = bare()
      s.pr = pr(status: .approved)
      s.pr?.inMergeQueue = true

      #expect(content(s).pr == "#130488 Approved, in the merge queue")
    }

    @Test func trunkLoginNeededComesLast() {
      var s = bare()
      s.pr = pr(status: .approved, checks: "SUCCESS", queue: .testing)
      s.pr?.trunkLoginNeeded = true

      #expect(content(s).pr == "#130488 Approved, checks success, Trunk testing; trunk login needed")
    }

    @Test(arguments: [Bool?.none, false])
    func noTrunkLoginNeededLeavesItOut(_ needed: Bool?) {
      var s = bare()
      s.pr = pr(status: .approved)
      s.pr?.trunkLoginNeeded = needed

      #expect(content(s).pr == "#130488 Approved")
    }
  }

  @Suite struct RowFacts {
    private func failing() -> SessionSummary {
      var s = bare()
      s.pr = pr(checks: "FAILURE")
      s.pr?.mergeable = .conflicting
      return s
    }

    @Test func theCardMarksTheWorstProblemAndNamesEveryProblem() {
      let c = content(failing())

      #expect(c.problem?.kind == .checks)
      #expect(c.problems.map(\.title) == ["Checks failed", "Conflict"])
      #expect(c.accessibilityText.contains("Checks failed. Conflict"))
    }

    /// The card has no cloud, so it marks the disconnected host, which a row's mark leaves out.
    @Test func aDisconnectedHostIsMarked() {
      var s = bare()
      s.host = "devbox"
      s.link = .unreachable

      #expect(content(s).problem?.kind == .host)
      #expect(content(s).problems.map(\.title) == ["devbox unreachable"])
    }

    @Test func aHealthySessionNamesNoProblem() {
      var s = bare()
      s.pr = pr(checks: "SUCCESS")

      #expect(content(s).problem == nil)
      #expect(content(s).problems.isEmpty)
    }

    @Test func theCodeOwnersAndTheBlockedCleanupAreNotes() {
      var s = bare()
      s.pr = pr()
      s.pr?.codeOwners = CodeOwnerStatus(
        satisfied: false, groups: [CodeOwnerGroup(owners: ["@acme/billing"], approved: false)])
      s.cleanup = CleanupStatus(state: .blocked, reason: "uncommitted files")

      let c = content(s)
      #expect(c.details == ["PostHog/posthog", "active 42s ago"])
      #expect(c.notes == ["Code owner review required: @acme/billing", "Cleanup blocked: uncommitted files"])
      #expect(c.accessibilityText.contains("Cleanup blocked: uncommitted files"))
    }

    @Test func aBlockedCleanupNamesTheOtherSessionInTheFolder() {
      var s = bare()
      s.cleanup = CleanupStatus(state: .blocked, reason: "\(mentionedID) also runs in /worktrees/posthog/fix.")

      #expect(named(s).notes == ["Cleanup blocked: \(mentionedName) also runs in /worktrees/posthog/fix."])
    }

    /// The card has no tooltip, so a note that it shortens can't be read there.
    @MainActor
    @Test func aLongNoteWraps() {
      func height(_ reason: String) -> CGFloat {
        var s = bare()
        s.cleanup = CleanupStatus(state: .blocked, reason: reason)
        return fittedSize(of: HoverCardBody(content: content(s)), offered: HoverCardBody.width).height
      }
      let long = "/Users/me/dev/worktrees/posthog/fix has uncommitted files (2 changed). Commit or discard them first."

      #expect(height(long) > height("short") + 10)
    }

    /// The faults in the order that the card lists their problems.
    private static func troubled(_ count: Int) -> SessionSummary {
      var s = bare()
      var request = pr(checks: count > 0 ? "FAILURE" : "SUCCESS", queue: count > 2 ? .removed : nil)
      if count > 1 { request.mergeable = .conflicting }
      s.pr = request
      if count > 3 {
        s.waits = [Wait(id: "w1", kind: .manual, note: "ask Alex", created: 0, recheck: now - 12 * minute)]
      }
      if count > 4 {
        s.host = "hosted-apple-silicon-build-node"
        s.link = .unreachable
      }
      return s
    }

    @MainActor private static func height(_ content: HoverCardContent) -> CGFloat {
      fittedSize(of: HoverCardBody(content: content), offered: HoverCardBody.width).height
    }

    /// The height of a caption outside a card, at the width inside the card's padding. An expected height that comes
    /// from a card would shrink together with the card's own text.
    @MainActor private static func captionHeight(_ text: String) -> CGFloat {
      fittedSize(of: Text(verbatim: text).captionFont(), offered: HoverCardBody.width - 24).height
    }

    /// One text of every title would cut the last ones.
    @MainActor
    @Test(arguments: 1...5)
    func eachProblemAddsALine(_ count: Int) {
      let (fewer, all) = (content(Self.troubled(count - 1)), content(Self.troubled(count)))

      #expect(all.problems.count == count)
      #expect(Self.height(all) > Self.height(fewer) + 8)
    }

    /// The queue's state ends the line, and the sidebar row no longer shows it.
    @MainActor
    @Test(arguments: [
      "#130488 Review required, checks success except required-design-approval and required-platform-approval, "
        + "Trunk not ready",
      "#130488 Review required, checks success except required-design-approval, in the merge queue; trunk login needed",
    ])
    func aLongPRLineWraps(_ line: String) throws {
      var card = content(bare())
      card.pr = line
      try #require(Self.captionHeight(line) > Self.captionHeight("#130488") + 8)

      let shown = try #require(HostedView(HoverCardBody(content: card)).frame(showing: line))

      #expect(abs(shown.height - Self.captionHeight(line)) <= 1)
    }

    /// The card has no tooltip for a shortened text.
    @MainActor
    @Test func aTwoLineTitleProblemAndSummaryShowWhole() throws {
      var card = content(Self.troubled(1))
      card.title = "Move the invoices of every region to the new ledger"
      card.problems[0].title = "macOS integration tests (arm64, release, hardened runtime) failed"
      card.summary = "waits on the platform team to approve the new runner image"
      let hosted = HostedView(HoverCardBody(content: card))
      let inside = HoverCardBody.width - 24

      for (text, font) in [
        (card.title, TypeScale.heading.font), (card.problems[0].title, TypeScale.secondary.font),
        (try #require(card.summary), TypeScale.secondary.font),
      ] {
        let line = fittedSize(of: Text(verbatim: text).font(font), offered: .greatestFiniteMagnitude)
        try #require(line.width > inside)
        #expect((hosted.frame(showing: text)?.height ?? 0) > line.height * 1.8, "\(text)")
      }
    }

    /// The card is the only place that lists the groups, so a cut would hide who still has to approve.
    @MainActor
    @Test(arguments: [4, 6, 8, 10, 14])
    func eachCodeOwnerGroupShows(_ count: Int) {
      func card(_ groups: Int) -> HoverCardContent {
        var s = bare()
        s.pr = pr()
        s.pr?.codeOwners = CodeOwnerStatus(
          satisfied: false,
          groups: (1...groups).map { CodeOwnerGroup(owners: ["@acme/payments-platform-\($0)"], approved: false) })
        return content(s)
      }

      #expect(Self.height(card(count)) > Self.height(card(count - 2)) + 8)
    }

    /// A card with 80 code owner groups, which is taller than any room beside a row.
    private static func crowded(_ tail: CardTail) -> HoverCardContent {
      var s = bare(reason: tail == .summary ? "waits on the platform team" : "")
      var request = pr(checks: tail == .prLine ? "SUCCESS" : "FAILURE")
      if tail != .prLine { request.mergeable = .conflicting }
      request.codeOwners = CodeOwnerStatus(
        satisfied: false,
        groups: (1...80).map { CodeOwnerGroup(owners: ["@acme/payments-platform-\($0)"], approved: false) })
      s.pr = request
      s.cleanup = CleanupStatus(
        state: .blocked, reason: Array(repeating: "the folder has uncommitted files", count: 8).joined(separator: ", "))
      var card = content(s)
      card.pr =
        "#130488 Review required, checks success except required-design-approval and required-platform-approval, "
        + "Trunk not ready"
      return card
    }

    /// The session's panel takes no pointer, so it can't scroll. Its room is the screen above or below the row.
    @MainActor
    @Test(arguments: CardRoom.allCases, CardTail.allCases)
    func aCardTallerThanItsRoomShortensItsNotes(_ room: CardRoom, _ tail: CardTail) throws {
      let card = Self.crowded(tail)
      let whole = Self.height(card)
      let height = room.height(whole: whole)
      try #require(height < whole)
      let last = try #require(card.summary ?? card.problems.last?.title ?? card.pr)
      let hosted = HostedView(HoverCardRoom(height: height) { HoverCardBody(content: card) })
      let roomy = HostedView(HoverCardBody(content: card))

      let title = try #require(hosted.frame(showing: card.title))
      let end = try #require(hosted.frame(showing: last))
      let shown = title.union(end).height
      // The card pads its text by 12 points on each side.
      #expect(shown <= height - 24)
      // Each of the two notes can leave less than a line of the room empty.
      #expect(shown > height - 24 - 2 * Self.captionHeight("x"))
      try #require(card.notes.count == 2)
      for note in card.notes {
        #expect((hosted.frame(showing: note)?.height ?? 0) > 8, "\(note.prefix(40))")
      }
      for line in [card.title] + [card.pr, card.summary].compactMap({ $0 }) + card.problems.map(\.title) {
        let whole = try #require(roomy.frame(showing: line), "\(line)")
        #expect(abs((hosted.frame(showing: line)?.height ?? 0) - whole.height) <= 1, "\(line)")
      }
    }

    /// A card that fits its room keeps every group.
    @MainActor
    @Test(arguments: [4, 14, 80])
    func aCardThatFitsItsRoomKeepsItsNotesWhole(_ groups: Int) throws {
      var s = bare()
      s.pr = pr()
      s.pr?.codeOwners = CodeOwnerStatus(
        satisfied: false,
        groups: (1...groups).map { CodeOwnerGroup(owners: ["@acme/payments-platform-\($0)"], approved: false) })
      let card = content(s)
      let note = try #require(card.notes.first)
      let room = HoverCardRoom(height: Self.height(card)) { HoverCardBody(content: card) }

      let shown = try #require(HostedView(room).frame(showing: note))

      #expect(note.contains("@acme/payments-platform-\(groups)"))
      #expect(abs(shown.height - Self.captionHeight(note)) <= 1)
    }

    @Test func aFolderOffItsBranchSaysSo() {
      var s = bare()
      s.branch = "other"
      s.startBranch = "fix"

      #expect(content(s).notes == ["Switched from fix to other. Start follow-up work in a new session."])
    }

    /// A paused session's row has no reason.
    @Test func aPausedSessionsReasonIsTheSummary() {
      let s = bare(reason: "paused by you: wait for the deploy")

      #expect(content(s).summary == "Paused by you: wait for the deploy")
    }
  }

  @Suite struct IssuesLine {
    private func issuesLine(_ s: SessionSummary) -> String? {
      content(s).details.first { $0.hasPrefix("Issues") }
    }

    @Test(arguments: [[SessionIssue]?.none, []])
    func noIssuesGiveNoIssuesLine(_ issues: [SessionIssue]?) {
      var s = bare()
      s.pr = pr()
      s.issues = issues

      #expect(issuesLine(s) == nil)
    }

    /// A sidebar row shows no issue.
    @Test func oneIssueShowsItsNumber() {
      var s = bare()
      s.pr = pr()
      s.issues = [bodyIssue(174)]

      #expect(content(s).details == ["PostHog/posthog", "Issue #174", "active 42s ago"])
    }

    @Test func twoIssuesInThePRsRepoShowTheirNumbers() {
      var s = bare()
      s.pr = pr()
      s.issues = [bodyIssue(174), bodyIssue(9)]

      #expect(issuesLine(s) == "Issues #174, #9")
    }

    @Test func issueInAnotherRepoShowsItsRepo() {
      var s = bare()
      s.pr = pr()
      s.issues = [bodyIssue(174), bodyIssue(9, "PostHog/charts")]

      #expect(issuesLine(s) == "Issues #174, PostHog/charts#9")
    }

    @Test func branchIssueWithNoRepoShowsItsNumber() {
      var s = bare()
      s.pr = pr()
      s.issues = [branchIssue, bodyIssue(174)]

      #expect(issuesLine(s) == "Issues #123, #174")
    }

    @Test func withoutAPRAnIssueWithARepoShowsItsRepo() {
      var s = bare()
      s.issues = [branchIssue, bodyIssue(174)]

      #expect(issuesLine(s) == "Issues #123, PostHog/posthog#174")
    }

    @Test func issuesLineSitsBetweenThePlaceAndTheActivity() {
      var s = bare()
      s.pr = pr()
      s.issues = [bodyIssue(174), bodyIssue(9)]

      #expect(content(s).details == ["PostHog/posthog", "Issues #174, #9", "active 42s ago"])
    }
  }

  @Suite struct GroupAccountAndActivity {
    /// The last detail line, which holds the group, the account, and the activity.
    private func meta(_ s: SessionSummary, activeAccount: String = ClaudeAccount.defaultFolder) -> String? {
      content(s, activeAccount: activeAccount).details.last
    }

    private func withAccount(_ account: String?) -> SessionSummary {
      var s = bare()
      s.account = account
      return s
    }

    @Test func groupNameJoinsTheActivity() {
      var s = bare()
      s.group = "g1"
      s.groupName = "Flags cache rewrite"

      #expect(content(s).details == ["Flags cache rewrite · active 42s ago"])
    }

    @Test func emptyGroupNameLeavesTheGroupOut() {
      var s = bare()
      s.group = "g1"
      s.groupName = ""

      #expect(content(s).details == ["active 42s ago"])
    }

    @Test func groupAndAccountWithoutActivityHaveNoTrailingSeparator() {
      var s = bare(state: .notStarted)
      s.followup = Followup(prompt: "p")
      s.groupName = "Flags cache rewrite"
      s.account = personalFolder

      #expect(content(s).details == ["Flags cache rewrite · personal account"])
    }

    @Test func noAccountWithTheDefaultActiveLeavesTheAccountOut() {
      #expect(meta(withAccount(nil)) == "active 42s ago")
    }

    @Test func noAccountWithAnotherActiveLeavesTheAccountOut() {
      #expect(meta(withAccount(nil), activeAccount: personalFolder) == "active 42s ago")
    }

    @Test(arguments: [personalFolder, ClaudeAccount.defaultFolder])
    func theActiveAccountLeavesTheAccountOut(_ folder: String) {
      #expect(meta(withAccount(folder), activeAccount: folder) == "active 42s ago")
    }

    @Test func anotherAccountShowsItsShortName() {
      #expect(meta(withAccount(personalFolder)) == "personal account · active 42s ago")
    }

    @Test func theDefaultAccountUnderAnotherActiveShowsDefault() {
      #expect(
        meta(withAccount(ClaudeAccount.defaultFolder), activeAccount: personalFolder)
          == "default account · active 42s ago")
    }

    @Test func folderWithoutTheClaudePrefixShowsItsFolderName() {
      #expect(meta(withAccount("/opt/accounts/work")) == "work account · active 42s ago")
    }

    @Test(arguments: [
      ("~/.claude-personal", personalFolder),
      ("~/.claude-personal/", personalFolder),
      (personalFolder + "/", personalFolder),
      (personalFolder, "~/.claude-personal"),
      (personalFolder, personalFolder + "/"),
      (personalFolder + "/./", "~/.claude-personal"),
    ])
    func sameFolderWrittenAnotherWayLeavesTheAccountOut(_ account: String, _ active: String) {
      #expect(meta(withAccount(account), activeAccount: active) == "active 42s ago")
    }

    @Test(arguments: ["~/.claude", "~/.claude/", NSHomeDirectory() + "/.claude/"])
    func noAccountWithTheDefaultWrittenAnotherWayLeavesTheAccountOut(_ active: String) {
      #expect(meta(withAccount(nil), activeAccount: active) == "active 42s ago")
    }

    @Test(arguments: ["~/.claude", "~/.claude/", NSHomeDirectory() + "/.claude"])
    func defaultAccountWrittenAnotherWayWithTheDefaultActiveLeavesTheAccountOut(_ account: String) {
      #expect(meta(withAccount(account)) == "active 42s ago")
    }

    @Test func otherAccountWrittenWithATildeStillShows() {
      #expect(meta(withAccount("~/.claude-personal/")) == "personal account · active 42s ago")
    }

    @Test(arguments: [
      (42 * second, "42s"), (5 * minute, "5m"), (3 * hour, "3h"), (2 * day, "2d"),
    ])
    func activityShowsHowLongAgo(_ elapsed: Int64, _ text: String) {
      var s = bare()
      s.lastActivity = now - elapsed

      #expect(meta(s) == "active \(text) ago")
    }

    @Test func unstartedFollowupLeavesTheActivityOut() {
      var s = bare(state: .notStarted)
      s.followup = Followup(prompt: "p")
      s.lastActivity = now - 5 * minute

      #expect(content(s).details == [])
    }

    @Test func startedFollowupShowsTheActivity() {
      var s = bare()
      s.followup = Followup(prompt: "p")
      s.followup?.started = now - hour
      s.lastActivity = now - 5 * minute

      #expect(content(s).details == ["active 5m ago"])
    }

    @Test(arguments: [Int64(0), -1])
    func activityTimeAtOrBelowZeroLeavesTheActivityOut(_ lastActivity: Int64) {
      var s = bare()
      s.lastActivity = lastActivity

      #expect(content(s).details == [])
    }

    @Test func usesTheGivenNowAndNotTheClock() {
      var s = bare()
      s.lastActivity = 1000

      let c = HoverCardContent(s, activeAccount: ClaudeAccount.defaultFolder, now: 1000 + 3 * hour)

      #expect(c.details == ["active 3h ago"])
    }

    @Test func defaultNowReadsTheClock() {
      var s = bare()
      s.lastActivity = nowMs() - 2 * hour - 30 * minute

      #expect(HoverCardContent(s, activeAccount: ClaudeAccount.defaultFolder).details == ["active 2h ago"])
    }
  }

  @Suite struct SummaryLine {
    @Test func triageSummaryWinsOverTheReasonAndTheReply() {
      var s = bare(reason: "waits on CI")
      s.triage = summary("Fixed the retry loop.")
      s.lastReply = "A reply."

      #expect(content(s).summary == "Fixed the retry loop.")
    }

    @Test func reasonWinsOverTheReply() {
      var s = bare(reason: "waits on CI")
      s.lastReply = "A reply."

      #expect(content(s).summary == "Waits on CI")
    }

    @Test(arguments: ["", " \n\t\n "])
    func blankTriageSummaryFallsBackToTheReason(_ text: String) {
      var s = bare(reason: "waits on CI")
      s.triage = summary(text)

      #expect(content(s).summary == "Waits on CI")
    }

    @Test(arguments: ["", " \n\t\n "])
    func blankTriageSummaryAndNoReasonFallBackToTheReply(_ text: String) {
      var s = bare()
      s.triage = summary(text)
      s.lastReply = "A reply."

      #expect(content(s).summary == "A reply.")
    }

    @Test(arguments: [
      Named("noTriageItemAndNoReasonFallBackToTheReply", ("A reply.", "A reply.")),
      Named("replyAfterLongLeadingWhitespaceStillShows", (String(repeating: "\n", count: 500) + "Done.", "Done.")),
      Named(
        "multiLineReplyIsJoinedIntoOneLine",
        ("First line\n\n  Second line  \nThird line\n", "First line Second line Third line")),
      Named(
        "replyOver160CharactersIsCutTo160WithAnEllipsis",
        (String(repeating: "A", count: 200), String(repeating: "A", count: 159) + "…")),
      Named("replyThatStartsWithAMarkdownHeadingKeepsIt", ("## Result\nAll green", "## Result All green")),
    ])
    func theReplyGivesTheSummary(_ reply: Named<(String, String)>) {
      let (lastReply, expected) = reply.value
      var s = bare()
      s.lastReply = lastReply

      #expect(content(s).summary == expected)
    }

    @Test(arguments: ["", "  \n\n\t "])
    func noReplyLeavesTheSummaryOut(_ reply: String) {
      var s = bare()
      s.lastReply = reply

      #expect(content(s).summary == nil)
    }

    @Test func multiLineSummaryIsJoinedIntoOneLine() {
      var s = bare()
      s.triage = summary("Fixed it.\nTests pass.")

      #expect(content(s).summary == "Fixed it. Tests pass.")
    }

    @Test func multiLineReasonIsJoinedIntoOneLine() {
      let s = bare(reason: "Waits on CI\n\nand on review")

      #expect(content(s).summary == "Waits on CI and on review")
    }

    @Test func replyOfSeveralKBWithNoEarlyLineBreakIsCutTo160() throws {
      var s = bare()
      s.lastReply = String(repeating: "Word ", count: 2000) + "\nlast line"

      let text = try #require(content(s).summary)

      #expect(text.count == 160)
      #expect(text.hasSuffix("…"))
      #expect(text.hasPrefix("Word Word "))
    }

    @Test func summaryOver160CharactersIsCutTo160WithAnEllipsis() {
      var s = bare()
      s.triage = summary(String(repeating: "B", count: 300))

      #expect(content(s).summary == String(repeating: "B", count: 159) + "…")
    }

    @Test func reasonOver160CharactersIsCutTo160WithAnEllipsis() {
      let s = bare(state: .waiting, reason: String(repeating: "C", count: 300))

      #expect(content(s).summary == String(repeating: "C", count: 159) + "…")
    }

    @Test(arguments: AttentionState.allCases)
    func reasonHasNoStateTitlePrefix(_ state: AttentionState) {
      #expect(content(bare(state: state, reason: "Waits on CI")).summary == "Waits on CI")
    }

    @Test(arguments: AttentionState.allCases)
    func noReasonAndNoReplyGiveNoSummaryInAnyState(_ state: AttentionState) {
      #expect(content(bare(state: state)).summary == nil)
    }
  }

  @Suite struct Capitalization {
    enum Source: String, CaseIterable, Sendable { case triageSummary, reason, reply }

    private func session(_ text: String, from source: Source) -> SessionSummary {
      var s = bare()
      switch source {
      case .triageSummary: s.triage = summary(text)
      case .reason: s.reason = text
      case .reply: s.lastReply = text
      }
      return s
    }

    @Test(arguments: Source.allCases)
    func firstLetterIsCapitalized(_ source: Source) {
      let s = session("answer: should I also update the docs?", from: source)

      #expect(content(s).summary == "Answer: should I also update the docs?")
    }

    @Test(arguments: Source.allCases)
    func restOfTheTextKeepsItsCase(_ source: Source) {
      let s = session("merge PostHog/posthog#130488 after CI", from: source)

      #expect(content(s).summary == "Merge PostHog/posthog#130488 after CI")
    }
  }

  @Suite struct ShellCommandInTheReason {
    private func summaryOf(_ reason: String) -> String? {
      content(bare(state: .working, reason: reason)).summary
    }

    @Test func commandAtTheStartReadsAsRunningAShellCommand() {
      #expect(
        summaryOf("`SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk swift build` (<1 min)")
          == "Running a shell command (<1 min)")
    }

    @Test func commandAloneReadsAsRunningAShellCommand() {
      #expect(summaryOf(Attention.toolSummary("Bash", ["command": "swift build"])) == "Running a shell command")
    }

    @Test func commandAfterAWordReadsAsAShellCommand() {
      let command = Attention.toolSummary("Bash", ["command": "git push"])
      #expect(summaryOf("approve \(command)") == "Approve a shell command")
    }

    @Test func codeSpanInAQuestionStays() {
      #expect(
        summaryOf("answer: should I update `config.yml` too?") == "Answer: should I update `config.yml` too?")
    }

    @Test func unclosedBacktickStays() {
      #expect(summaryOf("`swift build (<1 min)") == "`swift build (<1 min)")
    }

    @Test(arguments: [
      "`bin/test` passes on CI, then run `gh pr merge`",
      "`swift build` green; `deploy` reaches prod",
      "`swift build`",
    ])
    func waitNoteThatStartsWithACodeSpanStays(_ note: String) {
      #expect(content(bare(state: .waiting, reason: note)).summary == Triage.capitalized(note))
    }

    @Test func commandLongerThanTheCutReadsAsAShellCommand() {
      #expect(summaryOf("`" + String(repeating: "x", count: 300) + "` (<1 min)") == "Running a shell command (<1 min)")
    }

    /// Reasons that carry a command, and the command.
    static let commands: [(String, String)] = [
      ("`SDKROOT=/Library/Developer/… swift build` (<1 min)", "SDKROOT"),
      ("`swift build`", "swift build"),
      ("approve `git push`", "git push"),
      ("`git commit -m \"Fix `foo` bar\"` (<1 min)", "foo"),
      ("approve `echo `whoami``", "whoami"),
      ("`" + String(repeating: "secret ", count: 50) + "` (<1 min)", "secret"),
    ]

    @Test(arguments: commands)
    func theCommandNeverShows(_ reason: String, _ command: String) throws {
      let text = try #require(summaryOf(reason))

      #expect(!text.contains("`"))
      #expect(!text.contains(command))
    }

    @Test(arguments: commands)
    func theCommandNeverReachesVoiceOver(_ reason: String, _ command: String) {
      let text = content(bare(reason: reason)).accessibilityText

      #expect(!text.contains("`"))
      #expect(!text.contains(command))
    }

    @Test func aCommandInTheTriageSummaryIsNotTheReasonsToReplace() {
      var s = bare(reason: "approve `git push`")
      s.triage = summary("Pushed the branch.")

      #expect(content(s).summary == "Pushed the branch.")
    }
  }

  @Suite struct SessionKinds {
    private static func manager() -> SessionSummary {
      var s = bare(name: "Manager", state: .canContinue)
      s.manager = true
      s.kind = .manager
      s.cwd = NSHomeDirectory()
      s.lastReply = "Started two sessions."
      s.lastActivity = now - 5 * minute
      return s
    }

    private static func groupChat() -> SessionSummary {
      var s = bare(name: "Flags cache rewrite chat", state: .waiting)
      s.kind = .chat
      s.chat = "g1"
      s.group = "g1"
      s.groupName = "Flags cache rewrite"
      return s
    }

    private static func docketRow() -> SessionSummary {
      var s = bare(name: "Review PostHog/posthog#1", state: .needsYou, reason: "review requested")
      s.cwd = ""
      s.live = false
      return s
    }

    private static func unstartedFollowup() -> SessionSummary {
      var s = bare(name: "update-docs", state: .notStarted, reason: "manual")
      s.cwd = ""
      s.live = false
      s.followup = Followup(prompt: "Update the docs", repository: posthog)
      s.lastActivity = now - day
      return s
    }

    @Test func managerGivesTheNameActivityAndReply() {
      let c = content(Self.manager())

      #expect(c.title == "Manager")
      #expect(c.details == ["active 5m ago"])
      #expect(c.summary == "Started two sessions.")
    }

    @Test func groupChatGivesTheNameGroupAndActivity() {
      let c = content(Self.groupChat())

      #expect(c.title == "Flags cache rewrite chat")
      #expect(c.details == ["Flags cache rewrite · active 42s ago"])
      #expect(c.summary == nil)
    }

    @Test func docketRowGivesTheNameActivityAndReason() {
      let c = content(Self.docketRow())

      #expect(c.title == "Review PostHog/posthog#1")
      #expect(c.details == ["active 42s ago"])
      #expect(c.summary == "Review requested")
    }

    @Test func unstartedFollowupGivesTheNameAndReason() {
      let c = content(Self.unstartedFollowup())

      #expect(c.title == "update-docs")
      #expect(c.details == [])
      #expect(c.summary == "Manual")
    }
  }
}

// MARK: - Session names

private let mentionedID = "seb4ec"
private let mentionedName = "zsh-startup-for-switchboard"
private let removedID = "sgcctv"
private let removedName = "old-flag-cleanup"
private let names = SessionNames(live: [mentionedID: mentionedName], removed: [removedID: removedName])

private func named(_ s: SessionSummary, _ names: SessionNames = names) -> HoverCardContent {
  HoverCardContent(s, activeAccount: ClaudeAccount.defaultFolder, names: names, now: now)
}

extension HoverCardContentTests {
  @Suite struct Names {
    @Test(arguments: [
      Named(
        "aSummaryThatNamesASessionIdShowsTheSessionsName",
        ("Waiting on \(mentionedID) to merge its PR.", "Waiting on \(mentionedName) to merge its PR.")),
      Named(
        "aSummaryThatNamesARemovedSessionShowsItsName",
        ("Waiting on \(removedID) to merge its PR.", "Waiting on \(removedName) to merge its PR.")),
      Named(
        "anUnknownIdInTheSummaryStaysAsWritten",
        ("Waiting on sgxxxx to merge its PR.", "Waiting on sgxxxx to merge its PR.")),
    ])
    func aSummaryShowsTheNameOfEachKnownId(_ text: Named<(String, String)>) {
      let (written, expected) = text.value
      var s = bare(state: .needsYou)
      s.triage = summary(written)

      let c = named(s)

      #expect(c.summary == expected)
    }

    @Test func aReasonThatNamesASessionIdShowsTheSessionsName() {
      let c = named(bare(state: .needsYou, reason: "answer: should \(mentionedID) rebase first?"))

      #expect(c.summary?.contains(mentionedName) == true)
      #expect(c.summary?.contains(mentionedID) == false)
    }

    /// The summary capitalizes its first letter. An id that is capitalized
    /// first no longer matches, because the matcher is case-sensitive.
    @Test func aSummaryThatStartsWithASessionIdShowsTheSessionsName() throws {
      var s = bare(state: .needsYou)
      s.triage = summary("\(mentionedID) finished the migration.")

      let text = try #require(named(s).summary)

      #expect(text.lowercased().hasPrefix("\(mentionedName) finished"))
    }

    @Test func accessibilityTextNamesTheSessionNotItsId() {
      var s = bare(state: .needsYou)
      s.triage = summary("Waiting on \(mentionedID) to merge its PR.")

      let c = named(s)

      #expect(c.accessibilityText.contains(mentionedName))
      #expect(!c.accessibilityText.contains(mentionedID))
    }

    @Test func anEmptyDirectoryLeavesTheSummaryAsWritten() {
      var s = bare(state: .needsYou)
      s.triage = summary("Waiting on \(mentionedID) to merge its PR.")

      let c = named(s, SessionNames(live: [:], removed: [:]))

      #expect(c.summary == "Waiting on \(mentionedID) to merge its PR.")
    }
  }
}

extension HoverCardContentTests {
  @Suite struct Artifacts {
    static func session(_ artifacts: [SessionArtifact]?) -> SessionSummary {
      var s = bare()
      s.artifacts = artifacts
      return s
    }

    static func lines(_ artifacts: [SessionArtifact]?) -> [String] {
      content(session(artifacts)).details.filter { $0.contains("rtifact") }
    }

    @Test func aSessionWithoutArtifactsHasNoArtifactLine() {
      #expect(content(Self.session(nil)).details == ["active 42s ago"])
    }

    @Test func aSessionWhoseArtifactsAreAllRemovedHasNoArtifactLine() {
      let artifacts = [
        artifactFixture("a", title: "Delta Rates", updated: now - hour, removed: now - minute),
        artifactFixture("b", title: "Flag plan", updated: now - hour, removed: now - minute),
      ]

      #expect(content(Self.session(artifacts)).details == ["active 42s ago"])
    }

    @Test func oneArtifactNamesItsTitle() {
      #expect(Self.lines([artifactFixture("a", title: "Delta Rates")]) == ["Artifact: Delta Rates"])
    }

    @Test func aRemovedArtifactDoesNotCountBesideALiveOne() {
      let artifacts = [
        artifactFixture("a", title: "Delta Rates", updated: now - hour),
        artifactFixture("b", title: "Old draft", updated: now - minute, removed: now - minute),
      ]

      #expect(Self.lines(artifacts) == ["Artifact: Delta Rates"])
    }

    /// sbd lists artifacts in first-publish order, so the newest is not the last entry. A removed entry
    /// with a later update is not the newest live artifact.
    @Test func severalArtifactsGiveTheCountAndTheNewestLiveTitle() {
      let artifacts = [
        artifactFixture("a", title: "Flag plan", published: now - day, updated: now - minute),
        artifactFixture("b", title: "Delta Rates", published: now - hour, updated: now - hour),
        artifactFixture("c", title: "Old draft", published: now - hour, updated: now - second, removed: now - second),
      ]

      #expect(Self.lines(artifacts) == ["2 artifacts, newest Flag plan"])
    }

    @Test func aLongTitleIsCutToSixtyCharacters() {
      let title = String(repeating: "x", count: 100)

      #expect(
        Self.lines([artifactFixture("a", title: title)]) == ["Artifact: " + String(repeating: "x", count: 59) + "…"])
    }

    @Test func accessibilityTextIncludesTheArtifactLine() {
      let text = content(Self.session([artifactFixture("a", title: "Delta Rates")])).accessibilityText

      #expect(text.contains("Artifact: Delta Rates"))
    }

    @Test func accessibilityTextOfSeveralArtifactsIncludesTheCount() {
      let artifacts = [
        artifactFixture("a", title: "Flag plan", updated: now - minute),
        artifactFixture("b", title: "Delta Rates", updated: now - hour),
      ]

      #expect(content(Self.session(artifacts)).accessibilityText.contains("2 artifacts, newest Flag plan"))
    }
  }
}

extension HoverCardContentTests {
  @Suite struct Links {
    static func link(_ id: String) -> ExternalLink {
      ExternalLink(id: id, title: "Link \(id)", url: "https://example.com/\(id)", by: .you, t: now - minute)
    }

    static func session(_ links: [ExternalLink]?, artifacts: [SessionArtifact]? = nil) -> SessionSummary {
      var s = bare()
      s.links = links
      s.artifacts = artifacts
      return s
    }

    @Test(arguments: [nil, []] as [[ExternalLink]?])
    func aSessionWithoutLinksHasNoLinksLine(_ links: [ExternalLink]?) {
      #expect(content(Self.session(links)).details == ["active 42s ago"])
    }

    @Test func oneLinkSaysOneLink() {
      #expect(content(Self.session([Self.link("l1")])).details == ["active 42s ago", "1 link"])
    }

    @Test func twoLinksSayTwoLinks() {
      #expect(content(Self.session([Self.link("l1"), Self.link("l2")])).details == ["active 42s ago", "2 links"])
    }

    @Test func theLinksLineComesAfterTheArtifactsLine() {
      let s = Self.session([Self.link("l1"), Self.link("l2")], artifacts: [artifactFixture("a", title: "Delta Rates")])

      #expect(content(s).details == ["active 42s ago", "Artifact: Delta Rates", "2 links"])
    }

    @Test func accessibilityTextIncludesTheLinksLine() {
      #expect(content(Self.session([Self.link("l1")])).accessibilityText.contains("1 link"))
    }
  }
}

// MARK: - Link cards

/// The card that a session link in text opens. It adds the state and the id, which no tile shows beside the text.
private func linkCard(_ s: SessionSummary, activeAccount: String = ClaudeAccount.defaultFolder) -> HoverCardContent {
  HoverCardContent.link(s, activeAccount: activeAccount, now: now)
}

extension HoverCardContentTests {
  @Suite struct LinkCard {
    @Test func aLinkCardHasTheSessionsState() {
      #expect(linkCard(everything()).state == .needsYou)
    }

    @Test func aLinkCardHasTheSessionsId() {
      #expect(linkCard(everything()).id == "s1")
    }

    @Test(arguments: AttentionState.allCases)
    func aLinkCardHasEachState(_ state: AttentionState) {
      #expect(linkCard(bare(state: state)).state == state)
    }

    /// The link card adds facts. It keeps every fact the tile card shows.
    @Test func aLinkCardKeepsTheTileCardsFacts() {
      let tile = content(everything())
      let link = linkCard(everything())

      #expect(link.title == tile.title)
      #expect(link.details == tile.details)
      #expect(link.notes == tile.notes)
      #expect(link.pr == tile.pr)
      #expect(link.summary == tile.summary)
    }

    @Test func aTileCardHasNoState() {
      #expect(content(everything()).state == nil)
    }

    @Test func aTileCardHasNoId() {
      #expect(content(everything()).id == nil)
    }

    /// The tile already shows the state, so the tile card still leaves it out of its text.
    @Test func aTileCardStillLeavesOutTheStateTitle() {
      #expect(!texts(content(everything())).contains { $0.contains(AttentionState.needsYou.title) })
    }
  }
}

extension HoverCardContentTests {
  /// A Codex session's card names its agent. A Claude session's card stays as it was before Codex sessions.
  @Suite struct CodexAgent {
    @Test func aCodexSessionsHoverCardNamesCodex() {
      var s = bare()
      s.agent = .codex

      #expect(texts(content(s)).contains { $0.contains("Codex") })
    }

    /// Account names such as `codex-work` are lowercase, so the agent shows apart from the account.
    @Test func aCodexSessionOnANamedAccountHoverCardNamesCodex() {
      var s = everything()
      s.agent = .codex
      s.account = "/Users/me/.codex-work"

      #expect(texts(content(s)).contains { $0.contains("Codex") })
    }

    /// The card marks the line that names the agent, which `bin/test-gui` finds on screen.
    @Test func aCodexSessionsAgentLineHoldsCodex() throws {
      for base in [bare(), everything()] {
        var s = base
        s.agent = .codex
        let c = content(s)

        let line = try #require(c.agentLine)
        #expect(c.details[line].contains("Codex"), "\(base.name)")
      }
      #expect(content(bare()).agentLine == nil)
    }

    @Test func aCodexSessionsHoverCardReadsCodexToVoiceOver() {
      var s = bare()
      s.agent = .codex

      #expect(content(s).accessibilityText.contains("Codex"))
    }

    @Test func aCodexSessionsLinkHoverCardNamesCodex() {
      var s = everything()
      s.agent = .codex

      #expect(
        texts(HoverCardContent.link(s, activeAccount: ClaudeAccount.defaultFolder, now: now)).contains {
          $0.contains("Codex")
        })
    }

    /// An sbd that predates Codex sessions sends no agent for a Claude session.
    @Test func aClaudeSessionsHoverCardMatchesTheCardOfASessionWithoutAnAgent() {
      for base in [bare(), everything()] {
        var claude = base
        claude.agent = .claude
        var unnamed = base
        unnamed.agent = nil

        #expect(content(claude) == content(unnamed), "\(base.name)")
      }
    }
  }
}
