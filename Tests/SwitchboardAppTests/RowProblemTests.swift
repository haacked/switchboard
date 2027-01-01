import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

private let now: Int64 = 1_800_000_000_000

/// What is wrong with a session.
private enum Fault {
  case failedChecks, cancelledChecks, conflict, removedFromQueue, overdueWait, unreachableHost
}

private func session(_ faults: [Fault]) -> SessionSummary {
  var pr = PullRequest(id: "PR_7", number: 7, url: "https://github.com/o/r/pull/7", repo: "o/r", checks: "SUCCESS")
  var s = needsItem("a")
  for fault in faults {
    switch fault {
    case .failedChecks: pr.checks = "FAILURE"
    case .cancelledChecks:
      pr.checks = "FAILURE"
      pr.failedChecks = Box(FailedChecks(failed: [], onlyCancelled: true))
    case .conflict: pr.mergeable = .conflicting
    case .removedFromQueue: pr.queue = .removed
    case .overdueWait: s.waits = [Wait(id: "w1", kind: .manual, note: "ask Alex", created: 0, recheck: 1)]
    case .unreachableHost:
      s.host = "devbox"
      s.link = .unreachable
    }
  }
  s.pr = PRSummary(pr)
  return s
}

@Suite struct RowProblemTests {
  @Test(
    arguments: [
      Named("nothing wrong", (session([]), nil)),
      Named("one failure", (session([.failedChecks]), .checks)),
      Named("one warning", (session([.conflict]), .conflict)),
      Named("the first of two failures", (session([.failedChecks, .removedFromQueue]), .checks)),
      Named("the first of two warnings", (session([.cancelledChecks, .conflict]), .checks)),
      Named("a conflict before an overdue wait", (session([.conflict, .overdueWait]), .conflict)),
      Named("a failure before a warning", (session([.failedChecks, .conflict]), .checks)),
      Named("a failure after a warning", (session([.conflict, .removedFromQueue]), .queue)),
      Named(
        "a failure after two warnings",
        (session([.cancelledChecks, .conflict, .removedFromQueue, .overdueWait]), .queue)),
      Named("only the host", (session([.unreachableHost]), nil)),
      Named("a warning and the host", (session([.overdueWait, .unreachableHost]), .wait)),
      Named("a failure and the host", (session([.removedFromQueue, .unreachableHost]), .queue)),
    ] as [Named<(SessionSummary, SessionProblem.Kind?)>])
  func aRowShowsTheFirstFailureOrElseTheFirstWarning(_ row: Named<(SessionSummary, SessionProblem.Kind?)>) {
    let (session, kind) = row.value

    #expect(SessionInfo(session: session).rowProblem(now: now, holder: nil)?.kind == kind)
  }

  @MainActor
  @Test(arguments: [HeldWaitCase.held, .operatorNotListed])
  func aRowShowsAWaitThatTheOperatorHolds(_ c: HeldWaitCase) {
    let sessions = c.sessions
    let problem = SessionInfo(session: sessions[0]).rowProblem(
      now: DecisionCardWaitsHolder.now, holder: sessions.dropFirst().first)

    #expect(problem?.heldWaits ?? [] == c.held)
  }
}

/// The search panel under the Operator that the main window gives its views, which follows the model.
private struct SearchPanel: View {
  @ObservedObject var model: BoardModel

  var body: some View { SessionSearchView().environmentObject(model).inlineLinks(model) }
}

@MainActor
@Suite struct RowProblemMarkTests {
  private func row(_ session: SessionSummary) -> HostedView {
    HostedView(
      SessionRow(session: session, activeAccount: ClaudeAccount.defaultFolder).environmentObject(offlineModel()))
  }

  /// Neither problem lists names, so its detail is the whole help.
  @Test(arguments: [Named("failure", session([.failedChecks])), Named("warning", session([.conflict]))])
  func theMarkIsLabeledWithTheProblemAndExplainsIt(_ s: Named<SessionSummary>) throws {
    let problem = try #require(SessionInfo(session: s.value).problems(now: now).first)
    let hosted = HostedView(ProblemMark(session: s.value))

    let mark = try #require(hosted.elements.first { $0.label == problem.title }, "\(hosted.elements.map(\.label))")

    #expect(mark.help == problem.detail)
  }

  /// The mark reads the Operator from the environment, which `inlineLinks` sets.
  @Test func theMarkShowsAWaitThatTheOperatorHolds() {
    let sessions = HeldWaitCase.held.sessions
    let mark = HostedView(ProblemMark(session: sessions[0]).inlineLinks(appliedModel(sessions)))

    #expect(!mark.elements(showing: "Wait overdue by").isEmpty)
  }

  @Test func aBoardCardMarksTheProblem() {
    let card = HostedView(BoardCard(session: session([.failedChecks])).environmentObject(offlineModel()))

    #expect(!card.elements(showing: "Checks failed").isEmpty)
  }

  @Test func aSearchResultMarksTheProblem() throws {
    let result = try #require(SessionSearch.rank([session([.failedChecks])], query: "").first)
    let row = HostedView(SearchResultRow(result: result, highlighted: false, asOf: now))

    #expect(!row.elements(showing: "Checks failed").isEmpty)
  }

  /// The panel keeps the sessions as it opened. A wait that came due since then may be resolved by now.
  @Test(
    arguments: [
      Named("no wait", (due: nil, marked: false)),
      Named("due before the panel opened", (due: -20, marked: true)),
      Named("due after the panel opened and before now", (due: -5, marked: false)),
      Named("due after now", (due: 10, marked: false)),
    ] as [Named<(due: Int64?, marked: Bool)>])
  func aSearchResultMarksAWaitThatWasOverdueWhenThePanelOpened(_ row: Named<(due: Int64?, marked: Bool)>) throws {
    let minute: Int64 = 60_000
    let current = nowMs()
    var s = session([])
    if let due = row.value.due {
      s.waits = [Wait(id: "w1", kind: .manual, note: "ask Alex", created: 0, recheck: current + due * minute)]
    }
    let result = try #require(SessionSearch.rank([s], query: "").first)
    let hosted = HostedView(SearchResultRow(result: result, highlighted: false, asOf: current - 10 * minute))

    #expect(!hosted.elements(showing: "Wait overdue").isEmpty == row.value.marked)
  }

  /// The panel keeps the Operator as it opened too. A held item names waits that the Operator may have lost since.
  @Test(
    arguments: [
      Named("held then and now", (HeldWaitCase.held, HeldWaitCase.held)),
      Named("held then, cleared since", (.held, .operatorDroppedTheWait)),
      Named("held then, the Operator gone since", (.held, .operatorNotListed)),
      Named("not held then, held since", (.operatorDroppedTheWait, .held)),
      Named("no Operator then, held since", (.operatorNotListed, .held)),
    ] as [Named<(HeldWaitCase, HeldWaitCase)>])
  func aSearchResultMarksAWaitThatTheOperatorHeldWhenThePanelOpened(_ row: Named<(HeldWaitCase, HeldWaitCase)>) async {
    let (then, since) = row.value
    let model = appliedModel(then.sessions)
    let hosted = HostedView(SearchPanel(model: model))
    /// The row of `k1`, whose text VoiceOver reads as one element. Nil until the panel lists it.
    func marked() -> Bool? {
      hosted.currentElements().first { $0.shows("k1, ") }.map { $0.shows("Wait overdue by") }
    }
    await settle { marked() == (then == .held) }
    let opened = marked()

    model.apply(.success(since.sessions), followups: nil)
    // The rows draw again after the model publishes.
    for _ in 0..<20 {
      _ = hosted.currentElements()
      try? await Task.sleep(for: .milliseconds(10))
    }

    #expect(opened == (then == .held))
    #expect(marked() == opened)
  }

  /// A row of a list that the model keeps current reads the clock.
  @Test(
    arguments: [Named("due before now", (due: -5, marked: true)), Named("due after now", (due: 10, marked: false))]
      as [Named<(due: Int64, marked: Bool)>])
  func aMarkWithoutATimeReadsTheClock(_ row: Named<(due: Int64, marked: Bool)>) {
    var s = session([])
    s.waits = [Wait(id: "w1", kind: .manual, note: "ask Alex", created: 0, recheck: nowMs() + row.value.due * 60_000)]

    #expect(!HostedView(PRMark(session: s)).elements(showing: "Wait overdue").isEmpty == row.value.marked)
  }

  @Test func aRowMarksOnlyItsWorstProblem() throws {
    let s = session([.conflict, .removedFromQueue])
    let labels = row(s).elements.map(\.label)

    for problem in SessionInfo(session: s).problems(now: now) {
      #expect(labels.contains(problem.title) == (problem.kind == .queue), "\(labels)")
    }
  }
}
