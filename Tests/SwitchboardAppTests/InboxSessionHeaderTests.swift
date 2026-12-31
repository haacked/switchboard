import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

private let repo = "PostHog/posthog"
private let name = "Session header"
private let reason = "Waiting for a choice of layout"
private let mode = "auto"

/// The Inbox detail's width in a 1024 pt window, its width there after the user shows the sidebar, and its minimum.
enum DetailWidth {
  private typealias Split = ListDetailSplit<EmptyView, EmptyView>
  static let regular = 1024 - Split.listIdealWidth - Split.dividerWidth
  static let compact: CGFloat = 443
  static let minimum = Split.detailMinWidth
  static let all = [regular, compact, minimum]
}

/// What each fact of `factSession()` shows.
private let factTexts = [
  "repo": repo, "branch": "haacked/872-inbox-header", "commits": "↑2 ↓3", "PR": "#4812",
  "PR's branch": "from haacked/pr-head", "stack": "2 of 4", "issue": "#872", "work item": "SEC-12",
]

/// Makes the PR's status line wider than the widest pane that the tests use.
private let longChecks = Array(repeating: "FAILURE EXCEPT CODEQL AND THE SECURITY REVIEW", count: 4).joined(
  separator: ", ")

/// A session on a decision card, with every fact that the header can show.
private func factSession() throws -> SessionSummary {
  var s = named(needsItem("facts"), name)
  s.reason = reason
  s.permissionMode = "auto"
  s.repo = "/Users/me/dev/posthog"
  s.repository = repo
  s.branch = factTexts["branch"]
  s.divergence = BranchDivergence(base: "origin/main", ahead: 2, behind: 3)
  s.pr = PRSummary(
    PullRequest(
      id: "PR_4812", number: 4812, url: "https://github.com/\(repo)/pull/4812", repo: repo,
      title: "Show the header", head: "haacked/pr-head"))
  s.issues = [SessionIssue(repo: repo, number: 872, via: .body, url: "https://github.com/\(repo)/issues/872")]
  s.item = Box(WorkItemRef(source: "fixture", id: "SEC-12", title: "Rotate the key", url: "https://example.com/SEC-12"))
  s.stack = try prStack(4812, stackChain(4811...4814, repo: repo))
  return s
}

/// A `TriageDetail` with its Terminal toggle off, and the frames of what it shows.
@MainActor
private struct HostedDetail {
  let hosted: HostedView

  init(_ session: SessionSummary, width: CGFloat, accounts: [AccountInfo] = []) {
    let model = offlineModel()
    model.accounts = accounts
    hosted = HostedView(
      TriageDetail(session: session)
        .environmentObject(model)
        .frame(width: width, height: 600)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("pane"))
  }

  /// The hosting window is narrower than the pane, so the pane's own frame is the bound to check.
  func pane(width: CGFloat) throws -> CGRect {
    let frame = try #require(hosted.elements.first { $0.label == "pane" }?.frame)
    try #require(abs(frame.width - width) < 1, "The pane is \(frame.width) pt wide")
    return frame
  }

  func elements(showing text: String) -> [HostedElement] { hosted.elements(showing: text) }

  func frame(showing text: String) -> CGRect? { hosted.frame(showing: text) }

  func controls(_ label: String) -> [HostedElement] {
    hosted.elements.filter { $0.label == label && $0.role != "AXStaticText" }
  }

  /// The frames of `elements` that are on the line of the session's name.
  func onLineOne(_ elements: [HostedElement]) throws -> [CGRect] {
    let line = try #require(frame(showing: name))
    return elements.compactMap(\.frame).filter { $0.minY < line.maxY && $0.maxY > line.minY }
  }
}

@MainActor
@Suite struct InboxSessionHeaderFacts {
  /// The branch and the PR's branch can shorten, but not below 120 pt.
  @Test(arguments: DetailWidth.all)
  func everyFactIsReadableInsideThePane(width: CGFloat) throws {
    let detail = HostedDetail(try factSession(), width: width)
    let pane = try detail.pane(width: width)

    for (fact, text) in factTexts {
      guard let frame = detail.frame(showing: text) else {
        Issue.record("The \(fact) does not show")
        continue
      }
      #expect(pane.insetBy(dx: -0.5, dy: -0.5).contains(frame), "The \(fact) is at \(frame) in \(pane)")
      let readable = min(idealWidth(Text(verbatim: text).font(TypeScale.secondary.font)), 120)
      #expect(frame.width >= readable - 1, "The \(fact) is \(frame.width) pt wide")
    }
  }

  @Test func aBranchWiderThanThePaneStaysInsideIt() throws {
    var session = try factSession()
    let branch = "haacked/" + String(repeating: "long-branch-", count: 8)
    session.branch = branch
    let detail = HostedDetail(session, width: DetailWidth.minimum)
    let pane = try detail.pane(width: DetailWidth.minimum)
    try #require(idealWidth(Text(verbatim: branch).font(TypeScale.secondary.font)) > pane.width)

    let frame = try #require(detail.frame(showing: branch))
    #expect(pane.insetBy(dx: -0.5, dy: -0.5).contains(frame), "The branch is at \(frame) in \(pane)")
  }

  /// The link has only its tooltip, also in this pane, which has no side panel.
  @Test(arguments: DetailWidth.all)
  func thePRsLinkHasItsTooltipAndNoHoverCard(width: CGFloat) throws {
    let detail = HostedDetail(try factSession(), width: width)
    let link = try #require(detail.hosted.prLinks.first)

    #expect(link.help == "\(repo): Show the header")
    #expect(detail.hosted.window.contentView?.firstDescendant(HoverCardAnchorView.self) == nil)
  }

  @Test(arguments: DetailWidth.all, ["SUCCESS", longChecks])
  func thePRsStatusLineShowsWhole(width: CGFloat, checks: String) throws {
    var session = try factSession()
    session.pr?.checks = checks
    let line = try #require(session.pr?.line)
    let detail = HostedDetail(session, width: width)

    let link = try #require(detail.hosted.prLinks.first?.frame)
    // The header has 12 pt of padding on each side, 3 pt between the PR's icon and its link, and 8 pt
    // after a fact.
    let icon = idealWidth(Image(systemName: "arrow.triangle.pull").font(TypeScale.secondary.font))
    let whole = fittedSize(of: Text(verbatim: line).font(TypeScale.secondary.font), offered: width - 35 - icon)
    #expect(link.height >= whole.height - 1, "\(link.height) pt of \(whole.height)")
    #expect(link.width >= whole.width - 1, "\(link.width) pt of \(whole.width)")
  }

  @Test(arguments: DetailWidth.all)
  func noTwoFactsOverlap(width: CGFloat) throws {
    let detail = HostedDetail(try factSession(), width: width)
    let frames = factTexts.compactMap { fact, text in detail.frame(showing: text).map { (fact: fact, frame: $0) } }
    try #require(frames.count == factTexts.count)

    for (i, a) in frames.enumerated() {
      // Equal frames are one element that shows both facts, as a PR link that names its branch does.
      for b in frames[(i + 1)...] where a.frame != b.frame {
        let overlap = a.frame.insetBy(dx: 0.5, dy: 0.5).intersection(b.frame.insetBy(dx: 0.5, dy: 0.5))
        #expect(overlap.isEmpty, "The \(a.fact) and the \(b.fact) overlap by \(overlap.size)")
      }
    }
  }
}

/// The header above the terminals adds the reason, below the repo and the branch.
@MainActor
@Suite struct InboxTerminalHeaderFacts {
  @Test(arguments: [DetailWidth.regular, 620, 619, DetailWidth.compact, DetailWidth.minimum])
  func theReasonAndThePlaceShow(width: CGFloat) throws {
    var session = try factSession()
    session.reason = String(repeating: "long reason ", count: 12)
    let hosted = HostedView(
      SessionHeader(session: session, placement: .inboxTerminal).environmentObject(offlineModel()).frame(width: width))

    let branch = try #require(session.branch)
    for text in [repo, branch, "↑2 ↓3", session.reason] {
      let frame = try #require(hosted.staticTexts(text).first?.frame, "\(text) does not show")
      let readable = min(idealWidth(Text(verbatim: text).font(TypeScale.secondary.font)), 100)
      #expect(frame.width >= readable - 1, "\(text) is \(frame.width) pt wide")
    }
    let reasonFrame = try #require(hosted.staticTexts(session.reason).first?.frame)
    let repoFrame = try #require(hosted.staticTexts(repo).first?.frame)
    // The accessibility frames are in screen coordinates, where a lower line has a smaller y.
    #expect(reasonFrame.maxY <= repoFrame.minY)
    // The header has 12 pt of padding on each side.
    #expect(reasonFrame.width <= width - 24 + 0.5)
  }
}

@MainActor
@Suite struct InboxSessionHeaderLineOne {
  @Test(arguments: DetailWidth.all)
  func theStateShowsAtEachWidth(width: CGFloat) throws {
    let session = try factSession()
    let detail = HostedDetail(session, width: width)

    #expect(try !detail.onLineOne(detail.elements(showing: session.state.title)).isEmpty)
  }

  @Test func theModeOpenAndTerminalShowInA1024PointWindow() throws {
    let detail = HostedDetail(try factSession(), width: DetailWidth.regular)

    #expect(try !detail.onLineOne(detail.elements(showing: mode)).isEmpty)
    #expect(try detail.onLineOne(detail.controls("Open")).count == 1)
    #expect(try detail.onLineOne(detail.controls("Terminal")).count == 1)
  }

  @Test(arguments: [DetailWidth.compact, DetailWidth.minimum])
  func theModeMovesToLineTwoInANarrowPane(width: CGFloat) throws {
    let detail = HostedDetail(try factSession(), width: width)
    let modeFrame = try #require(detail.frame(showing: mode))
    let repoFrame = try #require(detail.frame(showing: repo))

    #expect(try detail.onLineOne(detail.elements(showing: mode)).isEmpty)
    #expect(modeFrame.minX < repoFrame.minX || modeFrame.minY >= repoFrame.maxY)
  }

  @Test(arguments: [400, 399] as [CGFloat])
  func openAndTerminalMoveIntoAMenuUnder400Points(width: CGFloat) throws {
    let detail = HostedDetail(try factSession(), width: width)

    #expect(detail.controls("Open").isEmpty == (width < 400))
    #expect(detail.controls("Terminal").isEmpty == (width < 400))
  }

  /// The account's menu shows only with two accounts, and it never shortens.
  @Test(
    arguments: [DetailWidth.regular, 700, 660, 620, 619],
    [
      (state: .canContinue, mode: "acceptEdits"),
      (state: .readyToMerge, mode: "bypassPermissions"),
    ] as [(state: AttentionState, mode: String)])
  func aLongStateAndModeLeaveTheNameReadable(width: CGFloat, badge: (state: AttentionState, mode: String)) throws {
    let longName = "Typo-tolerant search with fuzzy matching across every field"
    var session = named(try factSession(), longName)
    session.state = badge.state
    session.permissionMode = badge.mode
    session.account = "/a"
    let detail = HostedDetail(
      session, width: width,
      accounts: [
        AccountInfo(name: "personal", folder: "/a", active: true, sessions: 1),
        AccountInfo(name: "work", folder: "/b", active: false, sessions: 0),
      ])
    let pane = try detail.pane(width: width)

    let nameFrame = try #require(detail.hosted.staticTexts(longName).first?.frame)
    #expect(nameFrame.width >= 80, "\(nameFrame.width) pt")
    let terminal = try #require(detail.controls("Terminal").first?.frame)
    #expect(terminal.maxX <= pane.maxX - 12 + 0.5)
  }

  @Test func aMenuShowsOnLineOneAtTheMinimumWidth() throws {
    let detail = HostedDetail(try factSession(), width: DetailWidth.minimum)

    let menus = detail.hosted.elements.filter { ["AXMenuButton", "AXPopUpButton"].contains($0.role) }
    #expect(try !detail.onLineOne(menus).isEmpty)
  }

  /// The card states what the session waits for.
  @Test(arguments: DetailWidth.all)
  func theReasonDoesNotShowWithTheCard(width: CGFloat) throws {
    #expect(HostedDetail(try factSession(), width: width).elements(showing: reason).isEmpty)
  }

  /// A failed delete's pane has no card, so it shows the reason above Keep and Retry.
  @Test func aFailedDeleteShowsItsReason() {
    let session = removalSession("failed", .failed)

    #expect(!HostedDetail(session, width: DetailWidth.regular).elements(showing: session.reason).isEmpty)
  }
}

@MainActor
@Suite struct InboxSessionHeaderSpecialRows {
  @Test(arguments: DetailWidth.all)
  func aDocketRowShowsDocketsPRAndNotItsOwn(width: CGFloat) throws {
    let row = docketRow(url: "https://github.com/o/r/pull/1")
    let own = try #require(row.pr).numberLabel
    let detail = HostedDetail(row, width: width)

    #expect(detail.hosted.elements.contains { $0.role == "AXLink" && $0.label.contains("#1") })
    #expect(detail.elements(showing: own).isEmpty)
  }

  private func unstartedFollowup() -> SessionSummary {
    var s = named(SwitchboardAppTests.unstartedFollowup("followup", repo), name)
    s.live = false
    s.triage = nil
    return s
  }

  @Test(arguments: DetailWidth.all)
  func anUnstartedFollowupSaysNothingAboutClaude(width: CGFloat) {
    let detail = HostedDetail(unstartedFollowup(), width: width)

    #expect(!detail.elements(showing: name).isEmpty)
    #expect(detail.elements(showing: "claude stopped").isEmpty)
  }

  @Test(arguments: DetailWidth.all)
  func anUnstartedFollowupShowsItsAccount(width: CGFloat) {
    var session = unstartedFollowup()
    session.account = "/a"

    #expect(!HostedDetail(session, width: width).elements(showing: "Account: a").isEmpty)
  }

  @Test func anUnstartedFollowupHasNoFolderFact() {
    #expect(!SessionInfo(session: unstartedFollowup()).facts.contains { $0.kind == .folder })
  }
}
