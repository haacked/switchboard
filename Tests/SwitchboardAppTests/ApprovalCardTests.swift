import AppKit
import SwiftUI
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

// MARK: - Names on the card

private enum ApprovalNames {
  static func describes(_ description: String) -> String { "\(describesPrefix)\(description)”." }
  static let describesPrefix = "Claude describes it as “"
  static let denyMessage = "Message for Claude (optional)"
  static let typedAnswer = "Type another answer"
}

// MARK: - The hosted card, which StepCardTests and ReplyPanelTests use too

extension HostedElement {
  /// The element's accessibility value when it is text. Not every element answers the key.
  var shownValue: String? {
    guard object.responds(to: NSSelectorFromString("accessibilityValue")) else { return nil }
    return object.value(forKey: "accessibilityValue") as? String
  }

  /// SwiftUI gives a text with the header trait this role in place of AXStaticText.
  var isHeading: Bool { role == "AXHeading" }

  var isSelected: Bool {
    guard object.responds(to: NSSelectorFromString("isAccessibilitySelected")) else { return false }
    return object.value(forKey: "accessibilitySelected") as? Bool == true
  }

  /// Whether the text is taller than it would be at the size of `TypeScale.name`, which is the next size under a
  /// question's. The comparison wraps the text at the element's width, so a text of several lines also fits it.
  var isLargerThanAName: Bool {
    guard role == "AXStaticText" || isHeading, let frame else { return false }
    let text = [shownValue, label].compactMap(\.self).first { !$0.isEmpty } ?? ""
    guard !text.isEmpty else { return false }
    let heights = [TypeScale.name.font, .system(size: 13).monospaced()].map {
      fittedSize(of: Text(verbatim: text).font($0), offered: frame.width + 1).height
    }
    return frame.height > heights.max()! + 1
  }
}

@MainActor
extension [HostedElement] {
  /// The elements whose whole label or value is `text`. The role doesn't matter, because a heading's differs.
  func reading(_ text: String) -> [HostedElement] { filter { $0.label == text || $0.shownValue == text } }

  /// The buttons labeled `label`, the topmost first. Accessibility frames are in screen coordinates, where a lower
  /// view has a smaller y.
  func buttons(_ label: String) -> [HostedElement] {
    filter { ["AXButton", "AXLink"].contains($0.role) && $0.label == label }.sorted {
      ($0.frame?.maxY ?? 0) > ($1.frame?.maxY ?? 0)
    }
  }
}

/// The Inbox's detail pane for one session of `model`, in a window that is never shown. It draws the session as the
/// model lists it, so a refresh redraws it.
@MainActor
final class InboxCard {
  let model: BoardModel
  let hosted: HostedView

  private struct Pane: View {
    @EnvironmentObject var model: BoardModel
    /// Nil for the Inbox's current item.
    let id: String?

    var body: some View {
      let id = id ?? model.currentInboxItem
      if let session = model.allSessions.first(where: { $0.id == id }) {
        TriageDetail(session: session).id(id)
      } else {
        Text("The session is gone")
      }
    }
  }

  /// The pane of session `id`, or without one the pane of the Inbox's current item, which follows the Inbox's focus.
  init(_ model: BoardModel, id: String? = nil, width: CGFloat = 700) {
    self.model = model
    hosted = HostedView(
      Pane(id: id).environmentObject(model).inlineLinks(model)
        .frame(width: width, height: 2_400)
        .accessibilityElement(children: .contain).accessibilityLabel("pane"))
  }

  convenience init(_ session: SessionSummary, width: CGFloat = 700) {
    self.init(appliedModel([session]), id: session.id, width: width)
  }

  var elements: [HostedElement] { hosted.currentElements() }

  func reading(_ text: String) -> [HostedElement] { elements.reading(text) }

  func shows(_ text: String) -> Bool { !reading(text).isEmpty }

  func frame(of text: String) throws -> CGRect {
    try #require(reading(text).compactMap(\.frame).first, "\(text) does not show")
  }

  func paneFrame() throws -> CGRect { try frame(of: "pane") }

  /// Presses the topmost button labeled `label` once it is on, as a click does.
  func press(_ label: String) async throws {
    func button() -> HostedElement? { elements.buttons(label).first }
    await settle { button()?.isEnabled == true }
    #expect(try #require(button(), "no button \(label)").press())
  }

  func field(_ placeholder: String) -> NSTextField? {
    hosted.window.contentView?.layoutSubtreeIfNeeded()
    return hosted.window.contentView?.firstDescendant(
      NSTextField.self, where: { $0.isEditable && $0.placeholderString == placeholder })
  }

  /// The field's frame in the coordinates of `HostedElement.frame`.
  func fieldFrame(_ placeholder: String) throws -> CGRect {
    let field = try #require(self.field(placeholder), "no field \(placeholder)")
    return hosted.window.convertToScreen(field.convert(field.bounds, to: nil))
  }

  /// Types `text` into the field, as the keyboard does.
  func type(_ text: String, into placeholder: String) throws {
    let field = try #require(self.field(placeholder), "no field \(placeholder)")
    try #require(hosted.window.makeFirstResponder(field))
    try #require(field.currentEditor() as? NSTextView).insertText(
      text, replacementRange: NSRange(location: NSNotFound, length: 0))
  }
}

// MARK: - Fixtures

/// A tool call's card as sbd builds it from the PermissionRequest.
private func callCard(_ tool: String, _ input: [String: JSON], mode: String? = nil) -> Card {
  var card = fileCard(tool, input, cwd: nil)
  card.permissionMode = mode
  return card
}

private let planText = "# Move the cache\n\nFirst, copy it.\n\nThen drop the old one."

private func scriptCard() throws -> Card {
  let proposal = ScriptProposal(
    target: "s1", targetName: "s1", folder: "/work/shop", every: 3_600_000, command: "bin/sync --all --prune",
    timeout: nil, reason: "The drafts go stale overnight.", schedule: "r1",
    before: .init(command: "bin/sync --all", timeout: nil, every: 3_600_000), expires: nowMs() + 3_600_000)
  return try #require(
    Card(
      scriptProposal: Event(id: 11, session: "s1", t: 10, kind: "script_proposed", data: try JSON(encoding: proposal)))
  )
}

private func sendCard(_ text: String = "Rebase on main.", id: Int64 = 7, session: String = "s1") -> Card {
  var card = facts([sendPending(text: text)]).cards[0]
  card.id = id
  card.session = session
  return card
}

private func questionCard(_ count: Int = 1, multiSelect: Bool = false) -> Card {
  let questions: [JSON] = (1...count).map {
    [
      "question": .string("Which fruit \($0)?"), "header": .string("Fruit \($0)"), "multiSelect": .bool(multiSelect),
      "options": [["label": .string("apple \($0)")], ["label": .string("cherry \($0)")]],
    ]
  }
  let input: JSON = ["questions": .array(questions)]
  return facts(promptTurn(ask(input), ask(input, id: nil))).cards[0]
}

/// Session `card.session`, which waits on `cards` and whose item sbd built from the first one.
private func held(_ cards: Card...) -> SessionSummary {
  var s = needsItem(cards[0].session)
  s.cards = cards
  s.openPrompt = cards[0].kind == .permission || cards[0].kind == .question
  s.triage = Triage.cardItem(cards[0])
  return s
}

/// Where a held question shows: as the item's own card, under the item's own card, and above the terminals.
enum QuestionPlace: CaseIterable, Sendable {
  case inboxOwn, inboxOther, terminals
}

/// One card of each kind, and each kind of permission prompt.
enum HeldCard: String, CaseIterable, CustomTestStringConvertible, Sendable {
  case bash, otherTool, plan, planFile, question, trust, account, servers, mcp, script, send

  func card() throws -> Card {
    switch self {
    case .bash: return callCard("Bash", ["command": "touch x"])
    case .otherTool: return callCard("WebFetch", ["url": "https://example.com"])
    case .plan: return callCard("ExitPlanMode", ["plan": .string(planText)], mode: "plan")
    case .planFile: return callCard("Write", ["file_path": "/p/plan.md", "content": .string(planText)], mode: "plan")
    case .question: return questionCard()
    case .trust:
      var card = try cardFixture(4, session: "s1", kind: .trust)
      card.summary = "/work/shop"
      return card
    case .account:
      return Card(
        accountDialog: event(
          "account_dialog", 10,
          [
            "loggedInAs": "me@example.com", "startedAs": "you@example.com",
            "items": .array(ClaudeScreen.accountMenu("me@example.com").map(JSON.string)),
          ], id: 5))
    case .servers:
      return Card(serversDialog: event("servers_dialog", 10, ["count": 2, "servers": ["alpha", "beta"]], id: 6))
    case .mcp: return mcpCard()
    case .script: return try scriptCard()
    case .send: return sendCard()
    }
  }

  func heading() throws -> String {
    switch self {
    case .bash: "Allow this command?"
    case .otherTool: "Allow Claude to use WebFetch?"
    case .plan: "Approve the plan"
    case .planFile: "Approve the plan in plan.md"
    case .question: "Which fruit 1?"
    case .trust: "Claude Code asks whether you trust this folder"
    case .account: "Claude Code asks which account continues this session"
    case .servers: "Claude Code found 2 new MCP servers in this project"
    case .mcp: Triage.capitalized(try card().summary)
    case .script: "s1 wants to change schedule r1 to run a script"
    case .send: "s1 wants to send a message to 2 sessions in Flags"
    }
  }

  /// The summary of a permission prompt that isn't a plan and of a question only repeats the card.
  var keepsSummary: Bool { ![.bash, .otherTool, .question].contains(self) }
}

// MARK: - Risk 1: the whole call shows above its button

/// A text that the user approves.
struct ApprovedText: Sendable {
  let text: String
  /// Whether the card draws it at the command box's size, which gives its whole height.
  var monospaced = true
  /// What VoiceOver can read in place of the text.
  var spoken: String?

  /// The frames of the elements that show the text in full and not cut short.
  @MainActor func wholeFrames(in elements: [HostedElement]) -> [CGRect] {
    [text, spoken].compactMap(\.self).flatMap { elements.reading($0) }.compactMap(\.frame).filter { frame in
      guard monospaced else { return frame.height > 0 }
      let font = Font.system(size: 13).monospaced()
      return frame.height >= fittedSize(of: Text(verbatim: text).font(font), offered: frame.width + 1).height - 1
    }
  }
}

/// A call's input, and the fields that the card's box leaves out, or nil when the box shows them all.
struct CallInput: Sendable, CustomTestStringConvertible {
  let testDescription: String
  let tool: String
  let input: [String: JSON]
  var mode: String?
  let other: [String: JSON]?

  @MainActor var card: Card { callCard(tool, input, mode: mode) }

  /// Whether the card's box draws a plan.
  var hasPlan: Bool { input[tool == "Write" ? "content" : "plan"] == .string(planText) }

  private static let prompts: JSON = [["tool": "Bash", "prompt": "run tests"]]

  static let all = [
    CallInput(
      testDescription: "command and description", tool: "Bash",
      input: ["command": "make all", "description": "Builds"], other: nil),
    CallInput(
      testDescription: "command beside a flag", tool: "Bash",
      input: ["command": "make all", "description": "Builds", "dangerouslyDisableSandbox": true],
      other: ["dangerouslyDisableSandbox": true]),
    CallInput(
      testDescription: "Write outside plan mode", tool: "Write", input: ["file_path": "/r/b.swift", "content": "b"],
      other: nil),
    CallInput(testDescription: "another tool", tool: "WebFetch", input: ["url": "https://example.com"], other: nil),
    CallInput(
      testDescription: "plan alone", tool: "ExitPlanMode", input: ["plan": .string(planText)], mode: "plan", other: nil),
    CallInput(
      testDescription: "plan beside allowed prompts", tool: "ExitPlanMode",
      input: ["plan": .string(planText), "allowedPrompts": prompts], mode: "plan", other: ["allowedPrompts": prompts]),
    CallInput(
      testDescription: "plan file", tool: "Write", input: ["file_path": "/p/plan.md", "content": .string(planText)],
      mode: "plan", other: ["file_path": "/p/plan.md"]),
    CallInput(
      testDescription: "plan beside a command", tool: "ExitPlanMode",
      input: ["plan": .string(planText), "command": "make check"], mode: "plan", other: ["command": "make check"]),
    CallInput(
      testDescription: "plan beside a description", tool: "ExitPlanMode",
      input: ["plan": .string(planText), "description": "Moves it"], mode: "plan", other: nil),
    // A blank description has no line of its own.
    CallInput(
      testDescription: "plan beside a blank description", tool: "ExitPlanMode",
      input: ["plan": .string(planText), "description": "   "], mode: "plan", other: ["description": "   "]),
    CallInput(
      testDescription: "command beside an empty description", tool: "Bash",
      input: ["command": "make all", "description": ""], other: ["description": ""]),
    // The box shows the whole input of a plan call without plan text.
    CallInput(
      testDescription: "plan without text", tool: "ExitPlanMode", input: ["plan": "", "allowedPrompts": prompts],
      mode: "plan", other: nil),
  ]
}

/// The input shapes that Risk 1 of the plan lists.
enum ApprovalShape: String, CaseIterable, CustomTestStringConvertible, Sendable {
  case oneLineCommand, commandOver200Characters, commandWithLineBreaks, write, plan, planFile, planWithoutMarkdown
  case mcpRequest, scriptThatReplaces, projectMessage, secondCardOfTheSession, cardWithoutMatchingItem
  case itemFromAnOlderSbd, anotherSessionsCard

  private static let long = "psql -c '" + (1...40).map { "select \($0) from t\($0);" }.joined(separator: " ") + "'"
  private static let multiline = (1...30).map { "echo step-\($0) >> build.log" }.joined(separator: "\n")

  /// The listed sessions. The pane shows the first one.
  func sessions() throws -> [SessionSummary] {
    switch self {
    case .oneLineCommand: return [held(callCard("Bash", ["command": "make all"]))]
    case .commandOver200Characters: return [held(callCard("Bash", ["command": .string(Self.long)]))]
    case .commandWithLineBreaks: return [held(callCard("Bash", ["command": .string(Self.multiline)]))]
    case .write:
      return [held(callCard("Write", ["file_path": "/r/b.swift", "content": .string(Self.multiline)]))]
    case .plan: return [held(try HeldCard.plan.card())]
    case .planFile: return [held(try HeldCard.planFile.card())]
    case .planWithoutMarkdown: return [held(callCard("ExitPlanMode", ["plan": "", "steps": 3], mode: "plan"))]
    case .mcpRequest: return [held(try HeldCard.mcp.card())]
    case .scriptThatReplaces: return [held(try scriptCard())]
    case .projectMessage: return [held(sendCard())]
    case .secondCardOfTheSession:
      var second = callCard("Bash", ["command": "make two"])
      second.id = 30
      return [held(callCard("Bash", ["command": "make one"]), second)]
    case .cardWithoutMatchingItem:
      var s = held(callCard("Bash", ["command": "make all"]))
      s.triage?.ref = "card:99"
      s.triage?.details = TriageDetails()
      return [s]
    case .itemFromAnOlderSbd:
      var s = held(callCard("Write", ["file_path": "/r/b.swift", "content": "let b = 1"]))
      s.triage?.details = TriageDetails()
      return [s]
    case .anotherSessionsCard:
      return [held(sendCard("Own text.")), held(sendCard("Other text.", id: 8, session: "s2"))]
    }
  }

  /// What each card shows, in the order of the cards in the pane.
  func calls() throws -> [[ApprovedText]] {
    func whole(_ texts: String...) -> [ApprovedText] { texts.map { ApprovedText(text: $0) } }
    let targets = ["alpha", "bravo"].map { ApprovedText(text: $0, monospaced: false) }
    switch self {
    case .oneLineCommand, .cardWithoutMatchingItem: return [whole("make all")]
    case .commandOver200Characters: return [whole(Self.long)]
    case .commandWithLineBreaks: return [whole(Self.multiline)]
    case .write, .itemFromAnOlderSbd, .planWithoutMarkdown: return [whole(try sessions()[0].cards[0].details)]
    case .plan, .planFile:
      return [["First, copy it.", "Then drop the old one."].map { ApprovedText(text: $0, monospaced: false) }]
    case .mcpRequest: return [whole("Read the deploy dashboards.")]
    case .scriptThatReplaces:
      return [
        [
          ApprovedText(text: "bin/sync --all --prune", spoken: "Command: bin/sync --all --prune"),
          ApprovedText(text: "bin/sync --all", spoken: "Replaces: bin/sync --all"),
          ApprovedText(text: "The drafts go stale overnight."),
        ]
      ]
    case .projectMessage: return [whole("Rebase on main.") + targets]
    case .secondCardOfTheSession: return [whole("make one"), whole("make two")]
    case .anotherSessionsCard: return [whole("Own text.") + targets, whole("Other text.") + targets]
    }
  }

  /// A button of the row that answers each card. The message field has its own Send button, so a project message is
  /// found by Cancel.
  var answer: String {
    switch self {
    case .projectMessage, .anotherSessionsCard: "Cancel"
    default: "Allow"
    }
  }
}

@MainActor
@Suite struct ApprovalCardCall {
  /// The property holds for each card in the pane: its texts are above its own buttons and under the card before it.
  private func expectWholeCalls(_ calls: [[ApprovedText]], above answer: String, in card: InboxCard) throws {
    let elements = card.elements
    let rows = elements.buttons(answer).compactMap(\.frame)
    try #require(rows.count == calls.count)
    for (i, call) in calls.enumerated() {
      for piece in call {
        let shown = piece.wholeFrames(in: elements).contains { frame in
          frame.minY >= rows[i].maxY - 1 && (i == 0 || frame.maxY <= rows[i - 1].minY + 1)
        }
        #expect(shown, "card \(i + 1) does not show all of \(piece.text) above \(answer)")
      }
    }
  }

  @Test(arguments: ApprovalShape.allCases, [340, 700] as [CGFloat])
  func theWholeCallShowsAboveItsButtonsWithoutAClick(_ shape: ApprovalShape, _ width: CGFloat) throws {
    let card = InboxCard(appliedModel(try shape.sessions()), id: "s1", width: width)

    try expectWholeCalls(try shape.calls(), above: shape.answer, in: card)
  }

  @Test(arguments: CallInput.all)
  func otherInputHoldsEveryFieldThatTheBoxLeavesOut(_ call: CallInput) {
    #expect(call.card.otherInput == call.other.map { JSON.object($0).prettyText })
  }

  @Test(arguments: CallInput.all.filter { $0.other != nil })
  func theInputBesideTheBoxShowsAboveTheButtons(_ call: CallInput) throws {
    let card = InboxCard(held(call.card))
    let other = ApprovedText(text: try #require(call.card.otherInput))

    try expectWholeCalls([[other]], above: "Allow", in: card)
  }

  /// The box and Other input hold every field in the raw view too.
  @Test(arguments: CallInput.all.filter(\.hasPlan))
  func aPlansRawViewIsItsWholeInput(_ call: CallInput) async throws {
    let whole = JSON.object(call.input).prettyText
    let card = InboxCard(held(call.card))

    try await card.press("Show raw input")
    await settle { card.shows(whole) }

    #expect(call.card.details == whole)
    try expectWholeCalls([[ApprovedText(text: whole)]], above: "Allow", in: card)
  }

  /// The plan's raw input is the whole JSON, and it also shows above the buttons.
  @Test(arguments: [HeldCard.plan, .planFile])
  func thePlansRawInputShowsWholeAndGoesBack(_ plan: HeldCard) async throws {
    let s = held(try plan.card())
    let card = InboxCard(s)

    try await card.press("Show raw input")
    await settle { card.shows(s.cards[0].details) }
    try expectWholeCalls([[ApprovedText(text: s.cards[0].details)]], above: "Allow", in: card)

    try await card.press("Show formatted")
    await settle { card.shows("First, copy it.") }
    #expect(card.shows("First, copy it."))
  }

  /// `session.cards` lacks the item's own card. Another card of the session can still show.
  @Test(arguments: [HeldCard.bash, .plan, .send], [false, true])
  func anItemWithoutItsCardShowsItsTitleSummaryAndCall(_ kind: HeldCard, besideAnotherCard: Bool) throws {
    var s = held(try kind.card())
    s.triage?.summary = "Only the summary says this."
    var other = callCard("Bash", ["command": "make other"])
    other.id = 30
    s.cards = besideAnotherCard ? [other] : []
    let card = InboxCard(s)
    let item = try #require(s.triage)

    #expect(card.shows(item.title))
    #expect(card.shows("Only the summary says this."))
    #expect(card.shows("make other") == besideAnotherCard)
    switch kind {
    case .send:
      #expect(card.shows("Rebase on main."))
      for target in item.details.targets { #expect(card.shows(target), "\(target)") }
    case .plan: #expect(card.shows("Then drop the old one."))
    default: #expect(card.shows("touch x"))
    }
  }
}

// MARK: - Headings

@MainActor
@Suite struct ApprovalCardHeading {
  @Test(arguments: HeldCard.allCases)
  func theHeadingShowsOnceAsTheLargestText(_ kind: HeldCard) throws {
    let card = InboxCard(held(try kind.card()))
    let heading = try kind.heading()
    let shown = card.reading(heading)

    #expect(shown.count == 1)
    #expect(shown.first?.isHeading == true)
    #expect(shown.first?.isLargerThanAName == true)
    let others = card.elements.filter {
      // The element of a script's command covers its box's padding too, so its height is not the text's. macOS 26 gives
      // the command only in the label.
      $0.label != heading && $0.shownValue != heading && !$0.label.contains("bin/sync")
        && $0.shownValue?.contains("bin/sync") != true
    }
    #expect(others.filter(\.isLargerThanAName).map { $0.shownValue ?? $0.label } == [])
  }

  @Test(arguments: HeldCard.allCases)
  func onlyASummaryThatAddsSomethingShows(_ kind: HeldCard) throws {
    var s = held(try kind.card())
    s.triage?.summary = "Only the summary says this."

    #expect(InboxCard(s).shows("Only the summary says this.") == kind.keepsSummary)
  }

  /// sbd adds a callout to a card's item when its text names one of the PR's two branches.
  @Test(arguments: HeldCard.allCases)
  func theItemsCalloutsShowOnItsCard(_ kind: HeldCard) throws {
    var s = held(try kind.card())
    s.triage?.callouts = [Callout(kind: .info, title: "#7 uses haacked/x", body: "This folder is on haacked/x-v2.")]

    #expect(InboxCard(s).elements.contains { $0.shows("#7 uses haacked/x") })
  }

  /// The card's heading takes the place of the item's title. A plan's heading is that title.
  @Test(arguments: HeldCard.allCases.filter { $0 != .plan && $0 != .planFile && $0 != .mcp })
  func theItemsTitleDoesNotShowBesideItsCard(_ kind: HeldCard) throws {
    let s = held(try kind.card())
    let title = try #require(s.triage?.title)
    try #require(title != (try kind.heading()))

    #expect(!InboxCard(s).shows(title))
  }

  @Test func aPlanWithoutItsItemHasAHeading() throws {
    var plan = try HeldCard.planFile.card()
    plan.id = 30
    let card = InboxCard(held(try HeldCard.bash.card(), plan))

    #expect(card.reading("Approve the plan in plan.md").first?.isHeading == true)
  }

  /// One question needs no label, and several keep theirs to tell them apart.
  @Test(arguments: [1, 3])
  func onlySeveralQuestionsShowTheirHeaders(_ count: Int) throws {
    let card = InboxCard(held(questionCard(count)))

    for n in 1...count {
      #expect(card.reading("Which fruit \(n)?").first?.isLargerThanAName == true)
      #expect(card.shows("Fruit \(n)") == (count > 1))
    }
  }

  /// A session's own view keeps the card's wording and size.
  @Test func theListAboveTheTerminalsKeepsItsHeading() throws {
    let s = held(callCard("Bash", ["command": "touch x", "description": "Makes x"]))
    let hosted = HostedView(CardList(cards: s.cards).environmentObject(appliedModel([s])).frame(width: 700))

    #expect(hosted.elements.reading("Claude wants to use Bash").count == 1)
    #expect(hosted.elements.reading("Makes x").count == 1)
    #expect(hosted.elements.reading("touch x").count == 1)
    #expect(hosted.elements.reading("Allow this command?").isEmpty)
  }
}

// MARK: - Claude's description

@MainActor
@Suite struct ApprovalCardDescription {
  private func card(_ description: JSON?) -> InboxCard {
    var input: [String: JSON] = ["command": "touch x"]
    input["description"] = description
    return InboxCard(held(callCard("Bash", input)))
  }

  @Test(arguments: [nil, "", " \n\t"] as [String?])
  func aMissingOrBlankDescriptionShowsNoLine(_ description: String?) {
    let shown = card(description.map(JSON.string))

    #expect(!shown.elements.contains { $0.shows(ApprovalNames.describesPrefix) })
    #expect(shown.shows("touch x"))
  }

  /// The text is Claude's, so its Markdown and quotes show as Claude wrote them.
  @Test(arguments: [
    "Makes x", String(repeating: "Makes the file x. ", count: 12) + "Done",
    "Makes **x** and `y` in [z](https://a.example)",
    "Makes \"x\" and “y”",
  ])
  func theDescriptionShowsInFullAsClaudesClaim(_ description: String) {
    #expect(card(.string(description)).reading(ApprovalNames.describes(description)).count == 1)
  }

  /// The plan doesn't say how a new line is drawn, so this checks only that no part is lost.
  @Test func aDescriptionWithANewLineKeepsBothLines() throws {
    let shown = card("Makes x\nDeletes y").elements
    let line = try #require(shown.first { $0.shows(ApprovalNames.describesPrefix) })

    #expect(line.shows("Makes x"))
    #expect(line.shows("Deletes y"))
  }

  @Test func theHeadingTheDescriptionTheCommandTheButtonsAndTheMessageFieldGoDownInThatOrder() throws {
    let shown = card("Makes x")
    let frames = [
      try shown.frame(of: "Allow this command?"), try shown.frame(of: ApprovalNames.describes("Makes x")),
      try shown.frame(of: "touch x"), try #require(shown.elements.buttons("Allow").first?.frame),
      try shown.fieldFrame(ApprovalNames.denyMessage),
    ]

    for (upper, lower) in zip(frames, frames.dropFirst()) { #expect(upper.minY >= lower.maxY - 1) }
  }
}

// MARK: - Every control

/// A control of a held card and what it adds to the `answer` request.
struct HeldControl: Sendable, CustomTestStringConvertible {
  let kind: HeldCard
  let button: String
  let args: [String: JSON]
  /// What the user typed in the message field first.
  var message = ""

  var testDescription: String { "\(kind) \(button) \(message)" }
}

private let allow: [String: JSON] = ["behavior": "allow"]
private let deny: [String: JSON] = ["behavior": "deny"]

@MainActor
@Suite struct ApprovalCardControls {
  @Test(arguments: [
    HeldControl(kind: .bash, button: "Allow", args: allow),
    HeldControl(kind: .bash, button: "Allow", args: allow, message: "Use y"),
    HeldControl(
      kind: .bash, button: PermissionMode.approveLabel, args: ["behavior": "allow", "autoMode": true]),
    HeldControl(kind: .bash, button: "Deny", args: deny),
    HeldControl(kind: .bash, button: "Deny", args: ["behavior": "deny", "message": "Use y"], message: " Use y\n"),
    HeldControl(kind: .plan, button: "Allow", args: allow),
    HeldControl(kind: .plan, button: "Deny", args: deny),
    HeldControl(kind: .trust, button: "Trust", args: allow), HeldControl(kind: .trust, button: "Exit", args: deny),
    HeldControl(kind: .account, button: "Copy and continue", args: allow),
    HeldControl(kind: .account, button: "Exit", args: deny),
    HeldControl(kind: .servers, button: "Enable selected", args: allow),
    HeldControl(kind: .servers, button: "Reject all", args: deny),
    HeldControl(kind: .mcp, button: "Allow", args: allow), HeldControl(kind: .mcp, button: "Deny", args: deny),
    HeldControl(kind: .script, button: "Allow", args: allow), HeldControl(kind: .script, button: "Deny", args: deny),
    HeldControl(kind: .send, button: "Send", args: allow), HeldControl(kind: .send, button: "Cancel", args: deny),
    HeldControl(kind: .question, button: "cherry 1", args: ["answers": ["cherry 1"]]),
  ])
  func aClickSendsTheSameAnswerAsBefore(_ control: HeldControl) async throws {
    var s = held(try control.kind.card())
    if control.kind == .bash { s.cards[0].permissionMode = "default" }
    let (model, sent) = recordingModel([s])
    if !control.message.isEmpty { model.draft(for: s.cards[0]).message = control.message }
    let card = InboxCard(model, id: "s1")

    try await card.press(control.button)
    await sent.wait(for: "answer")

    let base: [String: JSON] = ["session": "s1", "card": .number(Double(s.cards[0].id))]
    #expect(sent.value.filter { $0.op == "answer" }.map(\.args) == [base.merging(control.args) { $1 }])
  }

  @Test(arguments: [("Send All", "allow"), ("Cancel All", "deny")])
  func severalProjectMessagesAreAnsweredAtOnce(_ button: String, _ behavior: String) async throws {
    let (model, sent) = recordingModel([held(sendCard()), held(sendCard("Other text.", id: 8, session: "s2"))])

    try await InboxCard(model, id: "s1").press(button)
    await settle { sent.ops.filter { $0 == "answer" }.count == 2 }

    let answers = sent.value.filter { $0.op == "answer" }.map(\.args)
    #expect(answers.map { $0["card"] } == [7, 8])
    #expect(answers.allSatisfy { $0["behavior"] == .string(behavior) })
  }

  /// Send All sends every message in the pane, so each message and its recipients are above it.
  @Test(arguments: [false, true])
  func sendAllComesAfterEveryMessageThatItSends(ownCardIsACommand: Bool) throws {
    let own = sendCard("Own text.")
    let first = ownCardIsACommand ? held(callCard("Bash", ["command": "make all"]), own) : held(own)
    let card = InboxCard(appliedModel([first, held(sendCard("Other text.", id: 8, session: "s2"))]), id: "s1")
    let sendAll = try #require(card.elements.buttons("Send All").first?.frame)

    for text in ["Own text.", "Other text."] {
      #expect(try card.frame(of: text).minY >= sendAll.maxY - 1, "\(text) is not above Send All")
    }
    let targets = ["alpha", "bravo"].flatMap { card.reading($0) }.compactMap(\.frame)
    #expect(targets.count == 4)
    #expect(targets.allSatisfy { $0.minY >= sendAll.maxY - 1 })
  }

  @Test func oneProjectMessageHasNoSendAll() {
    #expect(InboxCard(held(sendCard())).elements.buttons("Send All").isEmpty)
  }

  /// The options that a held question marks are the ones that Submit sends. Typed text is the answer in their place.
  @Test(
    arguments: [
      ([], "", [], ""), (["apple 1"], "", ["apple 1"], "apple 1"), (["apple 1"], "  ", ["apple 1"], "apple 1"),
      (["apple 1"], "a pear", [], "a pear"), ([], " a pear ", [], "a pear"),
      (["apple 1", "cherry 1"], "", ["apple 1", "cherry 1"], "apple 1, cherry 1"),
      (["apple 1", "cherry 1"], "a pear", [], "a pear"),
    ] as [(Set<String>, String, Set<String>, String)])
  func theMarkedOptionsAreTheOnesThatSubmitSends(
    picks: Set<String>, typed: String, marked: Set<String>, answer: String
  ) {
    let question = questionCard().questions[0]

    #expect(CardView.shownPicks(picks, typed: typed) == marked)
    #expect(CardView.answer(to: question, picks: picks, typed: typed) == answer)
  }

  /// The pick shows again once the text is gone, because Submit would send it again.
  @Test func typedTextTakesTheMarkFromThePickedOption() async throws {
    let s = held(questionCard(2))
    let model = appliedModel([s])
    let draft = model.draft(for: s.cards[0])
    let card = InboxCard(model, id: "s1")
    func picked() -> Bool { card.elements.buttons("apple 1").first?.isSelected == true }

    try await card.press("apple 1")
    await settle { picked() }
    #expect(picked())

    draft.typed[0].text = "a pear"
    await settle { !picked() }
    #expect(!picked())

    draft.typed[0].text = ""
    await settle { picked() }
    #expect(picked())
  }

  /// The typed row has the mark in every place that shows the question, so typed text never leaves a question
  /// without a marked answer.
  @Test(arguments: QuestionPlace.allCases, [false, true])
  func theTypedRowIsMarkedWhileItsTextIsTheAnswer(_ place: QuestionPlace, multiSelect: Bool) async throws {
    var question = questionCard(multiSelect ? 1 : 2, multiSelect: multiSelect)
    question.id = 30
    let s = place == .inboxOwn ? held(question) : held(callCard("Bash", ["command": "make all"]), question)
    let model = appliedModel([s])
    let draft = model.draft(for: question)
    let hosted =
      place == .terminals
      ? HostedView(CardList(cards: [question]).environmentObject(model).frame(width: 700))
      : InboxCard(model, id: "s1").hosted
    func markedFields() -> Int {
      hosted.currentElements().filter { ["AXTextField", "AXTextArea"].contains($0.role) && $0.isSelected }.count
    }
    func apple() -> HostedElement? { hosted.currentElements().buttons("apple 1").first }

    #expect(try #require(apple()).press())
    await settle { apple()?.isSelected == true }
    #expect(markedFields() == 0)

    draft.typed[0].text = "a pear"
    await settle { markedFields() == 1 }
    #expect(markedFields() == 1)
    #expect(apple()?.isSelected == false)
    if place != .inboxOwn {
      // The mark is drawn before the field, which starts at the options' edge without it.
      let field = try #require(
        hosted.window.contentView?.firstDescendant(
          NSTextField.self, where: { $0.isEditable && $0.placeholderString == "Or type an answer" }))
      let edge = try #require(apple()?.frame).minX
      #expect(hosted.window.convertToScreen(field.convert(field.bounds, to: nil)).minX >= edge + 12)
    }

    draft.typed[0].text = ""
    await settle { markedFields() == 0 }
    #expect(markedFields() == 0)
    #expect(apple()?.isSelected == true)
  }

  /// The row's border and its selected trait read `isOn`, so an empty mark can't be on a selected row.
  @Test func onlyAFilledMarkIsOn() {
    for on in [true, false] {
      let marks: [OptionCardLabel.Mark] = [
        .radio(on), .checkbox(on), .number(1, on: on, checkbox: false), .number(1, on: on, checkbox: true),
      ]
      #expect(marks.map(\.isOn) == [on, on, on, on])
    }
    #expect([OptionCardLabel.Mark.go, .none].map(\.isOn) == [false, false])
  }

  /// A question that answers on a click marks no row, so its typed row has no mark either.
  @Test(arguments: QuestionPlace.allCases)
  func aQuestionThatAnswersOnAClickMarksNoTypedRow(_ place: QuestionPlace) async throws {
    var question = questionCard()
    question.id = 30
    let s = place == .inboxOwn ? held(question) : held(callCard("Bash", ["command": "make all"]), question)
    let model = appliedModel([s])
    let hosted =
      place == .terminals
      ? HostedView(CardList(cards: [question]).environmentObject(model).frame(width: 700))
      : InboxCard(model, id: "s1").hosted

    model.draft(for: question).typed[0].text = "a pear"
    await settle { hosted.currentElements().contains { $0.shownValue == "a pear" } }

    #expect(hosted.currentElements().contains { $0.shownValue == "a pear" })
    #expect(!hosted.currentElements().contains { ["AXTextField", "AXTextArea"].contains($0.role) && $0.isSelected })
  }

  /// The typed text hides the marks of the earlier picks, so a click starts from no mark.
  @Test(arguments: ["apple 1", "cherry 1"])
  func aClickAfterTypedTextPicksOnlyThatOption(_ clicked: String) async throws {
    let s = held(questionCard(multiSelect: true))
    let model = appliedModel([s])
    let draft = model.draft(for: s.cards[0])
    let card = InboxCard(model, id: "s1")
    try await card.press("apple 1")
    await settle { draft.picks[0] == ["apple 1"] }
    draft.typed[0].text = "a pear"

    try await card.press(clicked)
    await settle { draft.typed[0].text.isEmpty }

    #expect(draft.typed[0].text == "")
    #expect(draft.picks[0] == [clicked])
  }

  /// A question with one choice sends the typed text with its Send button, and the row comes after the options.
  @Test func theTypedAnswerIsTheLastOptionAndSends() async throws {
    let s = held(questionCard())
    let (model, sent) = recordingModel([s])
    let card = InboxCard(model, id: "s1")
    let last = try #require(card.elements.buttons("cherry 1").first?.frame)
    #expect(try card.fieldFrame(ApprovalNames.typedAnswer).maxY <= last.minY + 1)

    try card.type("a plum", into: ApprovalNames.typedAnswer)
    try await card.press("Send")
    await sent.wait(for: "answer")

    #expect(sent.value.first { $0.op == "answer" }?.args["answers"] == ["a plum"])
  }

  /// Typed text wins over a pick, and a click on an option clears that question's text only.
  @Test func severalQuestionsWaitForSubmit() async throws {
    let s = held(questionCard(2))
    let (model, sent) = recordingModel([s])
    let draft = model.draft(for: s.cards[0])
    draft.typed[0].text = "a plum"
    draft.typed[1].text = "a pear"
    let card = InboxCard(model, id: "s1")

    try await card.press("cherry 2")
    await settle { draft.typed[1].text.isEmpty }
    #expect(draft.typed.map(\.text) == ["a plum", ""])
    #expect(!sent.ops.contains("answer"))

    let submit = try #require(card.elements.first { $0.role == "AXButton" && $0.label.hasPrefix("Submit") })
    #expect(submit.press())
    await sent.wait(for: "answer")
    #expect(sent.value.first { $0.op == "answer" }?.args["answers"] == ["a plum", "cherry 2"])
  }

  /// The typed answer is the last option, so Acknowledge comes after it.
  @Test func acknowledgeComesAfterTheTypedAnswer() async throws {
    let (model, sent) = recordingModel([held(questionCard())])
    let card = InboxCard(model, id: "s1")
    let acknowledge = try #require(card.elements.buttons("Acknowledge").first?.frame)
    #expect(try card.fieldFrame(ApprovalNames.typedAnswer).minY >= acknowledge.maxY - 1)

    try await card.press("Acknowledge")
    await sent.wait(for: "ack")

    #expect(sent.value.first { $0.op == "ack" }?.args == ["session": "s1"])
  }

  @Test func aCardWhoseHookClosedOffersTheTerminal() async throws {
    var s = held(try HeldCard.bash.card())
    s.cards[0].hookClosed = true
    // The press shows the session's terminals. With a worktree, the pane would ask the user's running sbd to open them.
    s.cleanup = CleanupStatus(state: .removed)
    let (model, _) = recordingModel([s])

    try await InboxCard(model, id: "s1").press("Open Terminal")

    #expect(model.showingTerminal)
  }
}
