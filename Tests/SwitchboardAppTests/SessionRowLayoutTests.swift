import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

private let name = "Retry failed charges after the card network times out"
private let shortRepo = "switchboard"
private let question = "Which layout should the settings page use when it has one account?"
private let reason = "Asked about something else"
private let age = "12d"
private let number = "#1360"
private let markLabel = "Conflict"
private let sessionID = "seb4ec"
private let sessionName = "zsh-startup-for-switchboard"

private func baseSession(_ state: AttentionState = .needsYou, conflict: Bool = true) -> SessionSummary {
  dressed(needsItem("row", state: state), conflict: conflict)
}

private func dressed(_ session: SessionSummary, conflict: Bool) -> SessionSummary {
  let hour: Int64 = 3_600_000
  var s = named(session, name)
  s.triage?.title = question
  s.reason = reason
  // The extra hour keeps the age at 12 days while the test runs.
  s.since = nowMs() - (12 * 24 + 1) * hour
  s.pr = PRSummary(
    PullRequest(
      id: "PR_1360", number: 1360, url: "https://github.com/acme/app/pull/1360", repo: "acme/app",
      mergeable: conflict ? .conflicting : .mergeable, checks: "SUCCESS"))
  return s
}

/// A session that asks to run a shell command that Claude described.
private func approval() throws -> SessionSummary {
  var s = try needsItem("row", waitingOn: .permission)
  s.cards[0].input = ["command": "make charge-tests", "description": "Run the charge tests"]
  return s
}

/// A width that a row of the Sessions list can get.
enum RowWidth: String, CaseIterable, CustomTestStringConvertible {
  case oneButton, childRow, twoButtons

  /// The width of a row in the narrowest list: its width without the list's insets, a child's indent, and the
  /// buttons beside the row.
  @MainActor var points: CGFloat {
    let inList = WindowShell.listMinWidth - 32
    return switch self {
    case .oneButton: inList - 20
    case .childRow: inList - 14 - 20
    case .twoButtons: inList - 2 * 20
    }
  }
}

/// Every text of a row draws whole at this width.
private let wide: CGFloat = 1000

@MainActor
private func sidebarRow(_ session: SessionSummary, repo: String? = shortRepo) -> some View {
  SessionRow(session: session, activeAccount: ClaudeAccount.defaultFolder, repo: repo)
    .sidebarRowChrome(selected: false)
    .appSurface(Surface.list)
    .environmentObject(offlineModel())
}

@MainActor
private struct HostedRow {
  let hosted: HostedView

  init(_ session: SessionSummary, repo: String = shortRepo, width: CGFloat) {
    hosted = HostedView(
      sidebarRow(session, repo: repo)
        .frame(width: width)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("pane"))
  }

  func pane() throws -> CGRect { try #require(hosted.elements.first { $0.label == "pane" }?.frame) }

  func frame(_ text: String) throws -> CGRect {
    try #require(hosted.frame(showing: text), "\(text) does not show in \(hosted.elements.map(\.label))")
  }

  func prNumber() throws -> CGRect { try #require(hosted.prLinks.first?.frame, "The PR number does not show") }

  func mark() throws -> CGRect {
    try #require(hosted.elements.first { $0.label == markLabel }?.frame, "The problem mark does not show")
  }
}

/// Expects each frame inside the row and after the one before it. A view that takes its full width can still draw
/// outside the row or over its neighbor.
@MainActor
private func expectInOrder(_ frames: [(part: String, frame: CGRect)], in row: HostedRow) throws {
  let pane = try row.pane().insetBy(dx: -1, dy: -1)
  for (part, frame) in frames { #expect(pane.contains(frame), "The \(part) is at \(frame) in \(pane)") }
  for (a, b) in zip(frames, frames.dropFirst()) {
    #expect(a.frame.maxX <= b.frame.minX + 1, "The \(a.part) at \(a.frame) overlaps the \(b.part) at \(b.frame)")
  }
}

@MainActor
private func expectFull(_ part: String, _ frame: CGRect, _ full: CGRect) {
  #expect(frame.width >= full.width - 1, "The \(part) is \(frame.width) of \(full.width) pt wide")
}

@MainActor
@Suite struct SessionRowLayoutTests {
  @Test(arguments: RowWidth.allCases)
  func theRepoTheNumberTheMarkAndTheAgeKeepTheirFullWidth(_ width: RowWidth) throws {
    let row = HostedRow(baseSession(), width: width.points)
    // A row without a question measures the repo alone, also if the two share one text.
    let full = HostedRow(baseSession(.working), width: wide)
    let (rowRepo, rowMark, rowNumber, rowAge) = (
      try row.frame(shortRepo), try row.mark(), try row.prNumber(), try row.frame(age)
    )

    expectFull("repo", rowRepo, try full.frame(shortRepo))
    expectFull("mark", rowMark, try full.mark())
    expectFull("PR number", rowNumber, try full.prNumber())
    expectFull("age", rowAge, try full.frame(age))
    try expectInOrder([("repo", rowRepo), ("mark", rowMark), ("PR number", rowNumber)], in: row)
    try expectInOrder([("name", try row.frame(name)), ("age", rowAge)], in: row)
  }

  /// At some width the repo fits with less room to spare than an ellipsis takes.
  @Test(arguments: Array(stride(from: 100, through: 240, by: 2)))
  func aQuestionLeavesTheReposWidthAsItIs(_ width: Int) throws {
    let asking = HostedRow(baseSession(), width: CGFloat(width))
    let silent = HostedRow(baseSession(.working), width: CGFloat(width))

    #expect(abs(try asking.frame(shortRepo).width - silent.frame(shortRepo).width) < 1)
  }

  /// A folder can have the name of a session's id. Only the question names sessions.
  @Test(
    arguments: [
      Named("an id as the repo, no question", (repo: sessionID, question: nil, shown: nil)),
      Named(
        "an id as the repo and in the question",
        (repo: sessionID, question: "Ask \(sessionID) first", shown: "Ask \(sessionName) first")),
      Named(
        "an id in the question only",
        (repo: shortRepo, question: "Ask \(sessionID) first", shown: "Ask \(sessionName) first")),
      Named("no id", (repo: shortRepo, question: .some(question), shown: .some(question))),
    ] as [Named<(repo: String, question: String?, shown: String?)>])
  func theRepoDrawsAsItIsAndTheQuestionNamesItsSessions(
    _ row: Named<(repo: String, question: String?, shown: String?)>
  ) {
    let c = row.value
    var s = baseSession(c.question == nil ? .working : .needsYou)
    s.triage?.title = c.question ?? ""
    let names = SessionNames(live: [sessionID: sessionName], removed: [:])
    // A text without a label of its own has its string as its value.
    let labels = HostedView(sidebarRow(s, repo: c.repo).environment(\.sessionNames, names).frame(width: wide))
      .elements.flatMap { [$0.label, $0.object.value(forKey: "accessibilityValue") as? String ?? ""] }

    #expect(labels.contains(c.repo), "\(labels)")
    if let shown = c.shown { #expect(labels.contains(shown), "\(labels)") }
    #expect(labels.contains { $0.contains(sessionName) } == (c.shown?.contains(sessionName) ?? false), "\(labels)")
  }

  @Test(arguments: RowWidth.allCases)
  func theQuestionTruncates(_ width: RowWidth) throws {
    let row = HostedRow(baseSession(), width: width.points)
    let full = try HostedRow(baseSession(), width: wide).frame(question)

    // The narrowest row may have no room for the question at all.
    if let shown = row.hosted.frame(showing: question) {
      #expect(shown.width < full.width - 1)
      try expectInOrder([("question", shown), ("mark", try row.mark())], in: row)
    }
  }

  @Test func theNameIsOnTheFirstLineAndTheRepoOnTheSecond() throws {
    let row = HostedRow(baseSession(), width: RowWidth.oneButton.points)
    let first = [try row.frame(name), try row.frame(age)]
    let second = [try row.frame(shortRepo), try row.frame(question), try row.mark(), try row.prNumber()]

    // The accessibility frames are in screen coordinates, where a lower line has a smaller y.
    for upper in first { for lower in second { #expect(lower.midY < upper.minY, "\(lower) is beside \(upper)") } }
    for frame in second { #expect(abs(frame.midY - second[0].midY) < 4, "\(second)") }
  }

  @Test(arguments: RowWidth.allCases)
  func aLongQuestionAddsNoLine(_ width: RowWidth) {
    func height(_ state: AttentionState) -> CGFloat {
      fittedSize(of: sidebarRow(baseSession(state)), offered: width.points).height
    }

    #expect(abs(height(.needsYou) - height(.working)) < 1)
  }

  /// A label has at most 30 characters, which are wider than the room beside the number.
  @Test(arguments: RowWidth.allCases)
  func aRepoWiderThanTheRowIsShortened(_ width: RowWidth) throws {
    let long = "observability-and-analytics-ui"
    let row = HostedRow(baseSession(), repo: long, width: width.points)
    let full = HostedRow(baseSession(.working), repo: long, width: wide)

    let shown = try row.frame(long)
    let whole = try full.frame(long)
    #expect(shown.width < whole.width - 1)
    expectFull("PR number", try row.prNumber(), try full.prNumber())
    expectFull("age", try row.frame(age), try full.frame(age))
    try expectInOrder([("repo", shown), ("mark", try row.mark()), ("PR number", try row.prNumber())], in: row)
  }

  @Test(arguments: RowWidth.allCases)
  func aPauseEndGivesItsRoomToTheRepoAndTheNumber(_ width: RowWidth) throws {
    // An end in more than a week shows its date and its time.
    let end = nowMs() + 60 * 86_400_000
    let wait = Wait(id: "w1", kind: .date, until: end, created: 0)
    let session = dressed(pausedItem("row", until: wait), conflict: false)
    let row = HostedRow(session, width: width.points)
    let full = HostedRow(session, width: wide)
    let (rowRepo, rowNumber) = (try row.frame(shortRepo), try row.prNumber())

    expectFull("repo", rowRepo, try full.frame(shortRepo))
    expectFull("PR number", rowNumber, try full.prNumber())
    expectFull("age", try row.frame(age), try full.frame(age))
    let endLabel = "Paused until \(Wait.formatTime(end))"
    let pauseEnd = try row.frame(endLabel)
    // The clock alone has the same label.
    #expect(try full.frame(endLabel).width > 2 * idealWidth(Image(systemName: "clock")))
    try expectInOrder([("repo", rowRepo), ("pause's end", pauseEnd), ("PR number", rowNumber)], in: row)
  }

  @Test(arguments: [
    (AttentionState.needsYou, true), (.readyToMerge, true), (.canContinue, true), (.readyForReview, false),
    (.waiting, false), (.working, false), (.done, false),
  ])
  func onlyAStateThatTheInboxListsShowsTheQuestion(_ state: AttentionState, _ shows: Bool) {
    let row = HostedRow(baseSession(state), width: wide).hosted

    #expect(row.elements(showing: question).isEmpty == !shows)
    #expect(row.elements(showing: reason).isEmpty)
  }

  @Test func anApprovalShowsTheDescriptionOfItsCommand() throws {
    let row = HostedRow(try approval(), width: wide).hosted

    #expect(!row.elements(showing: "Allow a command: Run the charge tests").isEmpty)
  }

  @Test func theOnlyRepoStillHasALabel() {
    var s = baseSession()
    s.repo = "/Users/me/dev/\(shortRepo)"

    #expect(appliedModel([s]).repoLabels == [s.id: shortRepo])
  }
}

/// The row combines its children for VoiceOver, so these tests can measure only the whole row.
@MainActor
@Suite struct InboxListRowTests {
  static let width: CGFloat = 200

  private func row(_ session: SessionSummary, repo: String = shortRepo) -> some View {
    TriageRow(session: session, repo: repo, current: false)
      .appSurface(Surface.list)
      .environmentObject(offlineModel())
  }

  private func shows(_ text: String, _ session: SessionSummary) -> Bool {
    !HostedView(row(session).frame(width: Self.width)).elements(showing: text).isEmpty
  }

  @Test func aVoiceOverPressSelectsTheItemAndNotItsPR() throws {
    let model = offlineModel()
    let session = baseSession()
    let hosted = HostedView(TriageRow(session: session, repo: shortRepo, current: false).environmentObject(model))

    let row = try #require(hosted.elements.first { $0.label.contains(question) })

    #expect(row.press())
    #expect(model.inboxFocus == session.id)
  }

  @Test func aNarrowRowKeepsItsWidth() {
    let fitted = fittedWidth(of: row(baseSession(), repo: "observability-and-analytics-ui"), offered: Self.width)

    #expect(fitted <= Self.width + 1)
  }

  @Test func aLongNameAndRepoAddNoLine() {
    let short = fittedSize(of: row(named(baseSession(), "x"), repo: "y"), offered: Self.width)
    let long = fittedSize(of: row(baseSession(), repo: "observability-and-analytics-ui"), offered: Self.width)

    #expect(abs(short.height - long.height) < 1)
  }

  @Test(arguments: [question, shortRepo, name, markLabel, number, age])
  func aRowNamesEachOfItsParts(_ part: String) {
    #expect(shows(part, baseSession()))
  }

  @Test(arguments: [false, true])
  func theIssueShowsOnlyWithoutAPR(hasPR: Bool) {
    var s = baseSession()
    s.issues = [bodyIssue(174, "acme/app")]
    if !hasPR { s.pr = nil }

    #expect(shows("Issue acme/app#174", s) == !hasPR)
    #expect(shows(number, s) == hasPR)
  }

  @Test func theProjectDoesNotShow() {
    var s = baseSession()
    s.group = "g1"
    s.groupName = "Billing"

    #expect(!shows("Billing", s))
  }

  @Test func anApprovalShowsTheDescriptionOfItsCommand() throws {
    #expect(shows("Allow a command: Run the charge tests", try approval()))
  }
}
