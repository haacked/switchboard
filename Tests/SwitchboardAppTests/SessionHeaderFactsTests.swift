import Combine
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

private let widths: [CGFloat] = [692, 443, 340]
private let placements: [SessionHeader.Placement] = [.session, .inboxCard, .inboxTerminal]
private let account = "/Users/me/.claude-acme"
private let mode = "auto"

private let menuRoles = ["AXMenuButton", "AXPopUpButton"]

/// A name in a placement, because a test takes two lists of arguments.
struct Placed: CustomTestStringConvertible {
  let placement: SessionHeader.Placement
  let name: String

  var testDescription: String { "\(placement), \(name.prefix(12))" }
}

private func placed(_ names: [String], in placements: [SessionHeader.Placement]) -> [Placed] {
  placements.flatMap { placement in names.map { Placed(placement: placement, name: $0) } }
}

/// Sets the Bash call that sbd reports beside the reason.
private func setRunningCommand(_ s: inout SessionSummary, description: String?, command: String) {
  s.runningCommand = RunningCommand(command: command, description: description)
}

/// The text of each of the session's problem chips.
private func chipTexts(_ s: SessionSummary) -> [String] {
  SessionInfo(session: s).problems(now: nowMs()).map(\.title)
}

/// A session with every fact and, while its host is disconnected, every problem that the header can show.
private func busySession(_ link: LinkState = .disconnected) throws -> SessionSummary {
  let repo = "PostHog/posthog"
  var s = named(needsItem("busy"), "Retry charges")
  s.reason = "Waiting for a choice of layout"
  s.permissionMode = mode
  s.account = account
  s.group = "g1"
  s.groupName = "Payments"
  s.repo = "/Users/me/dev/posthog"
  s.repository = repo
  s.host = "devbox"
  s.link = link
  s.branch = "haacked/872-inbox-header"
  s.divergence = BranchDivergence(base: "origin/main", ahead: 2, behind: 3)
  var pr = PullRequest(
    id: "PR_4812", number: 4812, url: "https://github.com/\(repo)/pull/4812", repo: repo, title: "Show the header",
    head: "haacked/pr-head", mergeable: .conflicting, checks: "FAILURE")
  pr.queue = .removed
  s.pr = PRSummary(pr)
  s.pr?.codeOwners = CodeOwnerStatus(satisfied: false, groups: [])
  s.stack = try prStack(4812, stackChain(4811...4814, repo: repo))
  s.issues = [SessionIssue(repo: repo, number: 872, via: .body, url: "https://github.com/\(repo)/issues/872")]
  s.item = Box(WorkItemRef(source: "fixture", id: "SEC-12", title: "Rotate the key", url: "https://example.com/SEC-12"))
  s.waits = [Wait(id: "w1", kind: .manual, note: "ask Alex", created: 0, recheck: 1)]
  return s
}

/// Each fact of `busySession()` and what it shows, in the header's order.
private func facts(_ s: SessionSummary) throws -> [(fact: String, text: String)] {
  let owners = try #require(s.pr?.codeOwners)
  return [
    ("name", s.name), ("state", s.state.title), ("mode", mode), ("account", "acme"), ("project", "Payments"),
    ("repo", "PostHog/posthog"), ("host", "Runs in the cloud on devbox"), ("branch", "haacked/872-inbox-header"),
    ("commits", "↑2 ↓3"), ("PR", "#4812"), ("PR's branch", "from haacked/pr-head"), ("stack", "2 of 4"),
    ("code owners", CodeOwnerShield.label(for: owners)), ("issue", "#872"), ("work item", "SEC-12"),
  ]
}

@MainActor
private struct HostedHeader {
  let hosted: HostedView
  let width: CGFloat

  init(_ session: SessionSummary, _ placement: SessionHeader.Placement, width: CGFloat, account: String? = account) {
    self.width = width
    let model = offlineModel()
    // The account's menu, which is wider than its plain text, needs two accounts.
    model.accounts = [
      AccountInfo(name: "acme", folder: account ?? "", active: true, sessions: 1),
      AccountInfo(name: "other", folder: "/Users/me/.claude-other", active: false, sessions: 0),
    ]
    hosted = HostedView(
      SessionHeader(session: session, placement: placement)
        .environmentObject(model)
        .frame(width: width)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("pane"))
  }

  /// The hosting window is narrower than some headers, so the header's own frame is the bound to check.
  func pane() throws -> CGRect {
    let frame = try #require(hosted.elements.first { $0.label == "pane" }?.frame)
    try #require(abs(frame.width - width) < 1, "The header is \(frame.width) pt wide")
    return frame
  }

  func elements(showing text: String) -> [HostedElement] { hosted.elements(showing: text) }

  func frame(showing text: String) -> CGRect? { hosted.frame(showing: text) }
}

@MainActor
@Suite struct SessionHeaderFactsTests {
  /// A long text can shorten, but not below 120 pt.
  @Test(arguments: widths, placements)
  func everyFactAndChipIsReadableInsideTheHeader(width: CGFloat, placement: SessionHeader.Placement) throws {
    let session = try busySession()
    let header = HostedHeader(session, placement, width: width)
    let pane = try header.pane().insetBy(dx: -0.5, dy: -0.5)
    let chips = chipTexts(session)
    try #require(chips.count == 5, "\(chips)")

    for (fact, text) in try facts(session) + chips.map({ (fact: "chip", text: $0) }) {
      guard let frame = header.frame(showing: text) else {
        Issue.record("The \(fact) \(text) does not show")
        continue
      }
      #expect(pane.contains(frame), "The \(fact) \(text) is at \(frame) in \(pane)")
      // The code owners are an icon.
      guard fact != "code owners" else { continue }
      // The host's element shows only its short name.
      let shown = fact == "host" ? "devbox" : text
      let readable = min(idealWidth(Text(verbatim: shown).font(TypeScale.secondary.font)), 120)
      #expect(frame.width >= readable - 1, "The \(fact) \(text) is \(frame.width) pt wide")
    }
  }

  @Test(arguments: widths, placements)
  func theFactsKeepTheirOrderAndDoNotOverlap(width: CGFloat, placement: SessionHeader.Placement) throws {
    let session = try busySession(.connected)
    let header = HostedHeader(session, placement, width: width)
    let frames = try facts(session).map { fact, text in
      (fact: fact, frame: try #require(header.frame(showing: text), "The \(fact) does not show"))
    }

    // Equal frames are one element that shows both facts.
    for (a, b) in zip(frames, frames.dropFirst()) where a.frame != b.frame {
      // The accessibility frames are in screen coordinates, where a lower line has a smaller y.
      let follows = b.frame.minX >= a.frame.maxX - 1 || b.frame.maxY <= a.frame.minY + 1
      #expect(follows, "The \(b.fact) at \(b.frame) does not follow the \(a.fact) at \(a.frame)")
    }
  }

  /// A chip hides nothing: no other chip, and no fact.
  @Test(arguments: widths, placements)
  func noChipOverlapsAnotherChipOrAFact(width: CGFloat, placement: SessionHeader.Placement) throws {
    let session = try busySession()
    let header = HostedHeader(session, placement, width: width)
    let chips = try chipTexts(session).map { text in
      (text: text, frame: try #require(header.frame(showing: text), "The chip \(text) does not show"))
    }
    try #require(chips.count == 5)
    var others = try facts(session).compactMap { fact, text in
      header.frame(showing: text).map { (text: fact, frame: $0) }
    }
    if placement != .inboxCard {
      others.append((text: "status", frame: try #require(header.frame(showing: session.reason))))
    }

    for (i, chip) in chips.enumerated() {
      for other in chips[(i + 1)...] + others {
        let overlap = chip.frame.insetBy(dx: 1, dy: 1).intersects(other.frame.insetBy(dx: 1, dy: 1))
        #expect(!overlap, "\(chip.text) at \(chip.frame) overlaps \(other.text) at \(other.frame)")
      }
    }
  }

  /// A session on this Mac with a second account shows the account as a menu, which a host session never does.
  @Test(arguments: widths, placed(["acme", String(repeating: "W", count: 100)], in: placements))
  func theAccountMenuStaysInsideTheHeader(width: CGFloat, account: Placed) throws {
    let (placement, name) = (account.placement, account.name)
    var session = try busySession()
    session.host = nil
    session.link = nil
    session.cwd = "/Users/me/dev/posthog"
    session.account = "/Users/me/.claude-\(name)"
    try #require(SessionAccountMenu.canMove(session))
    let header = HostedHeader(session, placement, width: width, account: session.account)
    let pane = try header.pane().insetBy(dx: -0.5, dy: -0.5)

    // The menu's element has no label. The other menu of the header is Open and Terminal's.
    let menus = header.hosted.elements.filter { menuRoles.contains($0.role) }.compactMap(\.frame)
    try #require(!menus.isEmpty)
    for frame in menus { #expect(pane.contains(frame), "A menu is at \(frame) in \(pane)") }
    // The menu shortens the name.
    #expect(header.hosted.elements.contains { $0.help?.hasPrefix(name + "\n") == true })
  }

  @Test func theAccountOfAHostSessionHasItsNameInTheTooltip() throws {
    let header = HostedHeader(try busySession(), .session, width: 692)

    #expect(header.hosted.elements.contains { $0.help?.hasPrefix("acme\n") == true })
  }

  @Test(arguments: [1400] + widths, placements)
  func theModeLeavesLineOneBeforeTheNameHasLessThan160Points(
    width: CGFloat, placement: SessionHeader.Placement
  ) throws {
    let name = "Typo-tolerant search with fuzzy matching across every field"
    let header = HostedHeader(named(try busySession(), name), placement, width: width)
    let nameFrame = try #require(header.frame(showing: name))
    let modeFrame = try #require(header.frame(showing: mode))
    let onLineOne = modeFrame.minY < nameFrame.maxY && modeFrame.maxY > nameFrame.minY

    if onLineOne { #expect(nameFrame.width >= 160 - 1, "The name is \(nameFrame.width) pt wide") }
    if width == 1400 { #expect(onLineOne) }
    if width == 340 { #expect(!onLineOne) }
  }

  @Test(arguments: widths, placements)
  func theStateIsNotAButton(width: CGFloat, placement: SessionHeader.Placement) throws {
    let session = try busySession()
    let header = HostedHeader(session, placement, width: width)

    #expect(!header.elements(showing: session.state.title).contains { $0.role == "AXButton" })
  }
}

@MainActor
@Suite struct SessionHeaderLayoutTests {
  /// A list of MCP servers has no length limit.
  @Test(arguments: widths, [SessionHeader.Placement.session, .inboxTerminal])
  func aLongServerListLeavesRoomForTheNameAndTheState(width: CGFloat, placement: SessionHeader.Placement) throws {
    var session = try busySession()
    session.kind = .manager
    session.mcp = (1...20).map { "server-\($0)" }
    let header = HostedHeader(session, placement, width: width)

    let name = try #require(header.hosted.frame(showing: session.name))
    let state = try #require(header.hosted.frame(showing: session.state.title))
    let notes = try #require(header.hosted.frame(showing: "Add a note"))
    // The New Task button never shortens, so the narrowest header leaves less for the name.
    #expect(name.width >= (width < 400 ? 10 : 60))
    #expect(name.maxX <= state.minX)
    #expect(state.maxX <= notes.minX)
  }

  @Test func theLastRunFactIsAsFarFromTheNextFactAsTheOthers() throws {
    let header = HostedHeader(try busySession(), .session, width: 340)

    func gap(_ a: String, _ b: String) throws -> CGFloat {
      let first = try #require(header.hosted.frame(showing: a))
      let second = try #require(header.hosted.frame(showing: b))
      try #require(abs(first.midY - second.midY) < 4)
      return second.minX - first.maxX
    }
    #expect(try gap("Payments", "PostHog/posthog") >= 13)
  }
}

private final class PaneWidth: ObservableObject {
  @Published var width: CGFloat = 1400
}

private struct ResizedHeader: View {
  @ObservedObject var pane: PaneWidth
  let session: SessionSummary

  var body: some View { SessionHeader(session: session, placement: .inboxTerminal).frame(width: pane.width) }
}

@MainActor
@Suite struct SessionHeaderResizeTests {
  /// The Notes popover keeps typed text in its button's state, which SwiftUI drops with a new button.
  @Test(arguments: widths)
  func theNotesButtonStaysWhenTheFactsMove(width: CGFloat) async throws {
    let pane = PaneWidth()
    let hosted = HostedView(ResizedHeader(pane: pane, session: try busySession()).environmentObject(offlineModel()))
    func notes() -> NSObject? { hosted.currentElements().first { $0.label == "Add a note" }?.object }
    func modeHeight() -> CGFloat? { hosted.currentElements().first { $0.shows(mode) }?.frame?.minY }
    let button = try #require(notes())
    let height = try #require(modeHeight())

    pane.width = width
    try await Task.sleep(for: .milliseconds(100))

    #expect(modeHeight() != height, "The mode did not move")
    #expect(notes() === button)
  }
}

@Suite struct SessionHeaderModeFactTests {
  private func modeFact(agent: Agent?, live: Bool) throws -> SessionInfo.Fact {
    var s = needsItem("a")
    s.agent = agent
    s.live = live
    s.permissionMode = mode
    return try #require(SessionInfo(session: s).runFacts.first { $0.kind == .agent })
  }

  @Test func aRunningClaudeShowsOnlyItsMode() throws {
    let fact = try modeFact(agent: nil, live: true)

    #expect(fact.text == mode)
    #expect(fact.help == "claude running · auto mode")
  }

  @Test(arguments: [
    (Agent.claude, false, "claude stopped · auto mode"), (.codex, true, "codex running · auto mode"),
    (.codex, false, "codex stopped · auto mode"),
  ])
  func aStoppedAgentOrCodexIsNamed(_ agent: Agent, _ live: Bool, _ help: String) throws {
    let fact = try modeFact(agent: agent, live: live)

    #expect(fact.text.localizedCaseInsensitiveContains(agent.rawValue))
    #expect(fact.help == help)
  }
}

/// A Working session for the status sentence, and the texts that the sentence must and must not show.
enum SentenceCase: String, CaseIterable, CustomTestStringConvertible {
  case described, undescribed, notReported, otherReason

  private static let command = "make charge-tests"

  var session: SessionSummary {
    var s = named(needsItem("sentence", state: .working), "Retry charges")
    s.reason = self == .otherReason ? "Edit ChargeRetry.swift (3 min)" : "`\(Self.command)` (3 min)"
    switch self {
    case .described: setRunningCommand(&s, description: "Run the charge retry tests", command: Self.command)
    case .undescribed: setRunningCommand(&s, description: nil, command: Self.command)
    case .notReported, .otherReason: break
    }
    return s
  }

  var shows: [String] {
    switch self {
    case .described: ["Run the charge retry tests", "3 min"]
    case .undescribed, .notReported: ["Running a shell command", "3 min"]
    case .otherReason: ["Edit ChargeRetry.swift (3 min)"]
    }
  }

  var hides: [String] { self == .described ? [Self.command, "Running a shell command"] : [Self.command] }
}

@MainActor
@Suite struct SessionHeaderSentenceTests {
  @Test(arguments: SentenceCase.allCases, [SessionHeader.Placement.session, .inboxTerminal])
  func theSentenceSaysWhatRunsWithoutTheRawCommand(
    _ sentence: SentenceCase, _ placement: SessionHeader.Placement
  ) {
    let header = HostedHeader(sentence.session, placement, width: 692)

    for text in sentence.shows { #expect(!header.elements(showing: text).isEmpty, "\(text) does not show") }
    for text in sentence.hides { #expect(header.elements(showing: text).isEmpty, "\(text) shows") }
    let isButton = header.elements(showing: sentence.shows[0]).contains { $0.role == "AXButton" }
    #expect(isButton == (sentence.session.runningCommand != nil))
  }

  @Test(arguments: SentenceCase.allCases)
  func aHeaderAboveACardHasNoSentence(_ sentence: SentenceCase) {
    let header = HostedHeader(sentence.session, .inboxCard, width: 692)

    for text in sentence.shows + sentence.hides {
      #expect(header.elements(showing: text).isEmpty, "\(text) shows")
    }
  }
}

@MainActor
@Suite struct InboxCardStatusTests {
  /// The header above a card has no status, so the card's own line opens the command.
  @Test(arguments: SentenceCase.allCases)
  func theCardsStatusOpensTheRunningCommand(_ sentence: SentenceCase) {
    var session = sentence.session
    session.triage = nil
    let card = HostedView(
      TriageDetail(session: session).environmentObject(offlineModel()).frame(width: 700, height: 600))

    let status = card.elements(showing: "Working: \(sentence.shows[0])")
    #expect(!status.isEmpty, "The status does not show")
    for text in sentence.hides { #expect(card.elements(showing: text).isEmpty, "\(text) shows") }
    #expect(status.contains { $0.role == "AXButton" } == (session.runningCommand != nil))
  }
}

@MainActor
@Suite struct InboxHeaderButtonTests {
  /// A short name leaves room for the buttons at every width.
  @Test(
    arguments: [692, 400, 399, 340] as [CGFloat],
    placed(["x", "Typo-tolerant search with fuzzy matching across every field"], in: [.inboxCard, .inboxTerminal]))
  func openAndTerminalAreButtonsOnlyFrom400Points(width: CGFloat, name: Placed) {
    let placement = name.placement
    var session = named(needsItem("a", state: .working), name.name)
    session.permissionMode = nil
    session.account = nil
    let header = HostedHeader(session, placement, width: width)
    func controls(_ label: String) -> [HostedElement] {
      header.hosted.elements.filter { $0.label == label && $0.role != "AXStaticText" }
    }

    #expect(controls("Open").isEmpty == (width < 400))
    #expect(controls("Terminal").isEmpty == (width < 400))
    let roles = header.hosted.elements.map { "\($0.role) \($0.label.prefix(20))" }
    #expect(header.hosted.elements.contains { menuRoles.contains($0.role) } == (width < 400), "\(roles)")
  }
}
