import Foundation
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

  @Test func aDocketRowShowsNoProblemOfThePRThatItIgnores() {
    var s = docketRow(url: "https://github.com/o/r/pull/1")
    s.pr = withPR(breakPR).pr

    #expect(problems(s).isEmpty)
  }
}

@MainActor
@Suite struct ProblemPopoverTests {
  private func shown(_ session: SessionSummary) throws -> HostedView {
    let problem = try #require(SessionInfo(session: session).problems(now: now).first)
    return HostedView(ProblemPopover(session: session, problem: problem).environmentObject(offlineModel()))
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
