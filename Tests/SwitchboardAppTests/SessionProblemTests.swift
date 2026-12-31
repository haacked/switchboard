import SwiftUI
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

private let now: Int64 = 1_800_000_000_000

private func problems(_ s: SessionSummary) -> [SessionProblem.Kind] {
  SessionInfo(session: s).problems(now: now).map(\.kind)
}

/// A session whose summary has the PR as sbd makes it from its last read.
private func withPR(_ change: (inout PullRequest) -> Void) -> SessionSummary {
  var pr = PullRequest(id: "PR_7", number: 7, url: "https://github.com/o/r/pull/7", repo: "o/r", checks: "SUCCESS")
  change(&pr)
  var s = needsItem("a")
  s.pr = PRSummary(pr)
  return s
}

private func breakPR(_ pr: inout PullRequest) {
  pr.checks = "FAILURE"
  pr.mergeable = .conflicting
  pr.queue = .removed
}

private func withWait(recheck: Int64?, done: Bool = false) -> SessionSummary {
  var s = needsItem("a", state: done ? .done : .waiting)
  s.waits = [Wait(id: "w1", kind: .manual, note: "ask Alex", created: 0, recheck: recheck)]
  s.markedDone = done
  return s
}

private func onHost(
  _ link: LinkState?, preparing: Bool? = nil, live: Bool = true, state: AttentionState = .needsYou
) -> SessionSummary {
  var s = needsItem("a", state: state)
  s.live = live
  s.host = "devbox"
  s.link = link
  s.preparing = preparing
  return s
}

@Suite struct SessionProblemTests {
  @Test(arguments: [
    Named("failed checks", (withPR { $0.checks = "FAILURE" }, SessionProblem.Kind.checks)),
    Named("checks in error", (withPR { $0.checks = "ERROR" }, SessionProblem.Kind.checks)),
    Named("conflict", (withPR { $0.mergeable = .conflicting }, SessionProblem.Kind.conflict)),
    Named("removed from the queue", (withPR { $0.queue = .removed }, SessionProblem.Kind.queue)),
    Named("wait at its recheck time", (withWait(recheck: now), SessionProblem.Kind.wait)),
    Named("failing in the queue", (withPR { $0.queue = .failing }, SessionProblem.Kind.queue)),
    Named("host without a link", (onHost(nil), SessionProblem.Kind.host)),
    Named("disconnected host", (onHost(.disconnected), SessionProblem.Kind.host)),
    Named("unreachable host", (onHost(.unreachable), SessionProblem.Kind.host)),
    Named("unreachable host of a stopped agent", (onHost(.unreachable, live: false), SessionProblem.Kind.host)),
  ])
  func eachProblemShowsAlone(_ row: Named<(SessionSummary, SessionProblem.Kind)>) {
    #expect(problems(row.value.0) == [row.value.1])
  }

  @Test func everyProblemShowsOnceWithItsOwnText() {
    var s = withPR(breakPR)
    s.waits = withWait(recheck: now).waits
    s.host = "devbox"
    s.link = .disconnected

    let all: [SessionProblem.Kind] = [.checks, .conflict, .queue, .wait, .host]
    #expect(problems(s) == all)
    let texts = SessionInfo(session: s).problems(now: now).map(\.title)
    #expect(Set(texts).count == all.count && !texts.contains(""), "\(texts)")
  }

  @Test(arguments: [
    Named("healthy PR", withPR { _ in }),
    Named("running checks", withPR { $0.checks = "PENDING" }),
    Named("mergeability not computed", withPR { $0.mergeable = .unknown }),
    Named(
      "approval check that waits",
      withPR {
        $0.checks = "FAILURE"
        $0.failedChecks = Box(
          FailedChecks(
            failed: [], onlyCancelled: false, approval: ApprovalGap(checks: ["Team sign-off"], others: "SUCCESS")))
      }),
    Named(
      "queue removal that the user asked for",
      withPR {
        $0.queue = .removed
        $0.queueLabel = "Cancelled"
        $0.queueCancelledByUser = true
      }),
    Named(
      "draft that Trunk removed from its queue",
      withPR {
        $0.draft = true
        $0.queue = .removed
      }),
    Named("wait before its recheck time", withWait(recheck: now + 1)),
    Named("wait without a recheck time", withWait(recheck: nil)),
    Named("overdue wait of a session marked Done", withWait(recheck: now, done: true)),
    Named("host that sbd prepares", onHost(.disconnected, preparing: true)),
    Named("connecting host", onHost(.connecting)),
    Named("idle host whose link sbd closed", onHost(.disconnected, live: false)),
    Named("disconnected host of a Done session", onHost(.disconnected, state: .done)),
    Named("connected host", onHost(.connected)),
  ])
  func aStateThatNeedsNobodyIsNoProblem(_ row: Named<SessionSummary>) {
    #expect(problems(row.value).isEmpty)
  }

  @Test(arguments: [TrunkQueueState.submitted, .pending, .testing, .passed, .queued])
  func aHealthyQueueIsNoProblem(_ queue: TrunkQueueState) {
    #expect(problems(withPR { $0.queue = queue }).isEmpty)
  }

  @Test(arguments: [PRState.merged, .closed])
  func aFinishedPRHasNoProblems(_ state: PRState) {
    let s = withPR {
      breakPR(&$0)
      $0.state = state
    }

    #expect(problems(s).isEmpty)
  }

  private static func failed(_ names: [String], cancelled: Bool = false) -> SessionSummary {
    withPR {
      $0.checks = "FAILURE"
      let checks = names.map { FailedCheck(name: $0, conclusion: "FAILURE", required: true) }
      $0.failedChecks = Box(FailedChecks(failed: checks, onlyCancelled: cancelled))
    }
  }

  private static func depot(_ failed: [String], queue: TrunkQueueState? = nil) -> SessionSummary {
    withPR {
      $0.checks = "PENDING"
      $0.headSha = "abc"
      $0.queue = queue
      $0.depot = DepotRun(id: "r1", headSha: "abc", status: "failed", failed: failed.map { .init(name: $0) })
    }
  }

  @Test(arguments: [
    Named("one", (failed(["lint"]), ["lint failed"])),
    Named("several", (failed(["lint", "unit", "e2e"]), ["3 checks failed"])),
    Named("names not read", (failed([]), ["Checks failed"])),
    Named(
      "a long name",
      (failed(["swift-test (1, macos-26, debug, IntegrationTests)"]), ["swift-test (1, …tegrationTests) failed"])),
    Named("only cancelled", (failed([], cancelled: true), ["Checks cancelled"])),
    Named("a Depot job", (depot(["Django tests"]), ["Django tests failed"])),
    Named("a Depot workflow that did not start", (depot([]), ["Depot CI failed"])),
    Named("a Depot job of a PR that Trunk queued", (depot(["Django tests"], queue: .testing), [])),
  ])
  func theChipSaysWhichChecksFailed(_ row: Named<(SessionSummary, [String])>) {
    #expect(SessionInfo(session: row.value.0).problems(now: now).map(\.title) == row.value.1)
  }

  @Test func aJobThatFailedOnGitHubAndDepotCountsOnce() {
    var s = Self.failed(["lint", "Django tests"])
    s.pr?.depot = Self.depot(["Django tests", "e2e"]).pr?.depot

    #expect(SessionInfo(session: s).problems(now: now).first?.names == ["lint", "Django tests", "e2e"])
  }

  @Test func failedChecksOfAMergeRequestLinkToIt() {
    let url = "https://gitlab.com/acme/app/-/merge_requests/7"
    let s = withPR {
      $0.url = url
      $0.checks = "FAILURE"
    }
    let link = SessionInfo(session: s).problems(now: now).first?.link

    #expect(link?.title == "Open MR")
    #expect(link?.url == URL(string: url))
  }

  @Test func aFailedRequiredCheckBlocksASubmittedPR() throws {
    var s = Self.failed(["lint"])
    s.pr?.failedChecks?.failed.append(FailedCheck(name: "optional", conclusion: "FAILURE", required: false))
    s.pr?.queue = .submitted
    let queue = try #require(SessionInfo(session: s).problems(now: now).last)

    #expect(queue.title == "Merge queue blocked")
    #expect(queue.names == ["lint"])
  }

  /// The header redraws once a minute, so the text never counts seconds.
  @Test(arguments: [(0, "1m"), (3_600_000, "1h")] as [(Int64, String)])
  func anOverdueWaitSaysForHowLong(_ late: Int64, _ text: String) {
    let problems = SessionInfo(session: withWait(recheck: now - late)).problems(now: now)

    #expect(problems.map(\.title) == ["Wait overdue by \(text)"])
  }

  @Test func severalOverdueWaitsShareAChip() {
    var s = withWait(recheck: now - 1)
    s.waits.append(Wait(id: "w2", kind: .manual, note: "ask Sam", created: 0, recheck: now - 1))
    let problems = SessionInfo(session: s).problems(now: now)

    #expect(problems.map(\.title) == ["2 waits overdue"])
    #expect(problems.first?.waits == ["w1", "w2"])
  }

  /// sbd reads no required flag for a cancelled run, so the popover can't say that the PR is blocked.
  @Test(arguments: [nil, TrunkQueueState.passed, .submitted])
  func cancelledChecksClaimNothingAboutTheMerge(_ queue: TrunkQueueState?) throws {
    var s = Self.failed([], cancelled: true)
    s.pr?.queue = queue
    let checks = try #require(SessionInfo(session: s).problems(now: now).first { $0.kind == .checks })

    #expect(checks.detail == "Checks on #7 were cancelled.")
  }

  @Test func aDocketRowShowsNoProblemOfThePRThatItIgnores() {
    var s = docketRow(url: "https://github.com/o/r/pull/1")
    s.pr = withPR(breakPR).pr

    #expect(problems(s).isEmpty)
  }
}

/// A session and the Operator, for a wait that the Operator holds for the session.
enum HeldWaitCase: String, CaseIterable, CustomTestStringConvertible {
  case held, operatorNotListed, itemNotHeld, noItem, operatorDroppedTheWait, ownAndHeld, heldOfADoneSession
  /// No session owns the wait, so sbd leaves its item on the Operator.
  case theOperatorsOwnItem

  var testDescription: String { rawValue }

  @MainActor var sessions: [SessionSummary] {
    var owner = needsItem("k1")
    owner.triage = DecisionCardWaitsHolder.overdueItem(ref: self == .itemNotHeld ? "rule:w1" : "held:w1")
    var holder = DecisionCardWaitsHolder.theOperator()
    switch self {
    case .held, .itemNotHeld: break
    case .operatorNotListed: return [owner]
    case .noItem: owner.triage = nil
    case .operatorDroppedTheWait: holder.waits = []
    case .ownAndHeld:
      owner.waits = [Wait(id: "w0", kind: .manual, note: "ask Alex", created: 0, recheck: 1)]
    case .heldOfADoneSession: owner.markedDone = true
    case .theOperatorsOwnItem:
      holder.triage = owner.triage
      return [holder, holder]
    }
    return [owner, holder]
  }

  var own: [String] {
    switch self {
    case .ownAndHeld: ["w0"]
    case .theOperatorsOwnItem: ["w1"]
    default: []
    }
  }

  var held: [String] {
    switch self {
    case .held, .ownAndHeld: ["w1"]
    case .operatorNotListed, .itemNotHeld, .noItem, .operatorDroppedTheWait, .heldOfADoneSession, .theOperatorsOwnItem:
      []
    }
  }
}

@MainActor
@Suite struct HeldWaitProblemTests {
  @Test(arguments: HeldWaitCase.allCases)
  func theChipCoversTheWaitsThatTheOperatorHoldsForTheSession(_ c: HeldWaitCase) throws {
    let sessions = c.sessions
    let problems = SessionInfo(session: sessions[0]).problems(
      now: DecisionCardWaitsHolder.now, holder: sessions.dropFirst().first)

    #expect(problems.map(\.kind) == ((c.own + c.held).isEmpty ? [] : [.wait]))
    #expect(problems.first?.waits ?? [] == c.own)
    #expect(problems.first?.heldWaits ?? [] == c.held)
    if c == .ownAndHeld { #expect(problems.first?.title == "2 waits overdue") }
  }

  @Test(arguments: [HeldWaitCase.held, .ownAndHeld])
  func thePopoverOffersToClearEachWait(_ c: HeldWaitCase) throws {
    let sessions = c.sessions
    let problem = try #require(
      SessionInfo(session: sessions[0]).problems(now: DecisionCardWaitsHolder.now, holder: sessions.dropFirst().first)
        .first)
    let popover = HostedView(
      ProblemPopover(session: sessions[0], problem: problem).environmentObject(appliedModel(sessions)))

    let buttons = popover.elements.filter { $0.role == "AXButton" && $0.label.hasPrefix("Clear wait") }
    #expect(buttons.count == (c.own + c.held).count)
  }

  @Test func theHeaderShowsAChipForAWaitThatTheOperatorHolds() {
    let sessions = HeldWaitCase.held.sessions
    let header = HostedView(SessionHeader(session: sessions[0]).environmentObject(appliedModel(sessions)))

    #expect(!header.elements(showing: "Wait overdue by").isEmpty)
  }
}

@MainActor
@Suite struct ProblemPopoverTests {
  private func shown(_ session: SessionSummary) throws -> HostedView {
    let problem = try #require(SessionInfo(session: session).problems(now: now).first)
    return HostedView(ProblemPopover(session: session, problem: problem).environmentObject(offlineModel()))
  }

  /// The popover scrolls the waits that its height has no room for.
  @Test(arguments: [1, 3, 20])
  func theWaitPopoverIsNoTallerThanAScreen(_ count: Int) throws {
    var session = withWait(recheck: now - 1)
    session.waits = (1...count).map {
      Wait(id: "w\($0)", kind: .manual, note: "ask reviewer \($0)", created: 0, recheck: now - 1)
    }
    let problem = try #require(SessionInfo(session: session).problems(now: now).first)
    let popover = ProblemPopover(session: session, problem: problem).environmentObject(offlineModel())
    let height = NSHostingView(rootView: popover).fittingSize.height

    #expect(height <= ProblemPopover.waitsMaxHeight + 40, "\(height) pt")
    let elements = HostedView(popover).elements
    #expect(elements.contains { $0.role == "AXScrollArea" }, "\(Set(elements.map(\.role)))")
    #expect(elements.count { $0.role == "AXButton" && $0.label.hasPrefix("Clear wait") } == count)
  }

  @Test func theChecksPopoverListsEachFailedCheck() throws {
    let session = withPR {
      $0.checks = "FAILURE"
      let checks = ["lint", "unit"].map { FailedCheck(name: $0, conclusion: "FAILURE", required: true) }
      $0.failedChecks = Box(FailedChecks(failed: checks, onlyCancelled: false))
    }
    let popover = try shown(session)

    for text in ["Failed on #7:", "lint", "unit"] {
      #expect(popover.staticTexts(text).count == 1, "\(text)")
    }
    let link = SessionInfo(session: session).problems(now: now).first?.link
    #expect(link?.url == URL(string: "https://github.com/o/r/pull/7/checks"))
  }

  @Test func theWaitPopoverOffersToClearTheWait() throws {
    let popover = try shown(withWait(recheck: now - 1))

    #expect(popover.elements.contains { $0.role == "AXButton" && $0.label == "Clear wait: ask Alex" })
  }
}
