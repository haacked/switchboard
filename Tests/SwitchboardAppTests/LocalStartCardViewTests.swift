import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

private let caller = "swb_zqcaller"
private let commit = "c0ffee1234c0ffee1234c0ffee1234c0ffee1234"

/// Each value that the card must show, under a name for the failure. No value holds another one.
private let fields: KeyValuePairs = [
  "the caller's id": caller, "the caller's name": "box work", "the host": "zq-mini", "the repository": "acme/widgets",
  "the checkout": "/Users/robin/zq-checkout", "the worktree": "/Users/robin/zq-trees/t1",
  "the branch": "robin/fix-login", "the base": "origin/release", "the commit": commit, "the name": "zq new name",
  "the model": "zq-opus", "the mode": "you pick the next mode when you approve the plan",
  "the account": "/Users/robin/.zq-account", "the claude arguments": "--zq-claude-arg",
  "the prompt": "Fix the login page.",
]

/// The card 21 on the session `caller`.
private func card(
  prompt: String = "Fix the login page.", callerName: String = "box work", mac: [String: JSON] = [:],
  starting: Bool = false
) throws -> Card {
  var request = localStartRequestData(prompt: prompt, name: "zq new name")
  request["model"] = "zq-opus"
  let plan = localStartMacData.merging([
    "checkout": "/Users/robin/zq-checkout", "worktree": "/Users/robin/zq-trees/t1", "model": "zq-opus",
    "baseCommit": .string(commit),
  ]) { $1 }.merging(mac) { $1 }
  let data = localStartData(
    request: request, callerName: callerName, host: "zq-mini", mac: plan, expires: 4_102_444_800_000)
  let event = Event(id: 21, session: caller, t: 10, kind: "local_start_proposed", data: .object(data))
  var card = try #require(Card(localStart: event))
  if starting { card.starting = true }
  return card
}

/// The places where the app shows the card.
private enum Place: String, CaseIterable, CustomTestStringConvertible, Sendable {
  case whole, besideTheItemsCard, sessionList, inbox
  /// An item whose Details hold the card's call.
  case inboxWithDetails

  var testDescription: String { rawValue }

  /// The view in its place. The session and its item repeat no field of the card.
  @MainActor func view(_ card: Card, _ model: BoardModel) throws -> HostedView {
    switch self {
    case .whole, .besideTheItemsCard:
      let placement: CardPlacement = self == .whole ? .terminals : .inboxOther
      return hosted(CardView(card: card, draft: model.draft(for: card), placement: placement), model)
    case .sessionList:
      return hosted(CardList(cards: [card]), model)
    case .inbox, .inboxWithDetails:
      return InboxCard(model, id: card.session).hosted
    }
  }

  static func session(_ card: Card, details: Bool = false) -> SessionSummary {
    var s = needsItem(card.session)
    s.name = "renamed since"
    s.cards = [card]
    s.triage = TriageItem(
      title: "Approve", kind: .approval, summary: "", source: .card, ref: card.ref,
      details: TriageDetails(toolInput: details ? .init(tool: card.tool, text: "") : nil))
    return s
  }

  @MainActor private func hosted(_ view: some View, _ model: BoardModel) -> HostedView {
    HostedView(view.environmentObject(model).frame(width: 700, height: 1600))
  }
}

/// Shows the card in its place, in a model that lists its session.
@MainActor
private func show(_ card: Card, in place: Place) throws -> HostedView {
  try place.view(card, appliedModel([Place.session(card, details: place == .inboxWithDetails)]))
}

/// The card with which the user decides whether a session on a host may start one on this Mac. What starts is what the
/// card shows, so the card shows all of it.
@MainActor
@Suite struct LocalStartCardViewTests {
  // MARK: What the card shows

  @Test(arguments: Place.allCases)
  private func everyFieldShows(_ place: Place) throws {
    let hosted = try show(card(), in: place)

    let shown = hosted.elements.text
    let missing = fields.filter { !shown.contains($0.value) }.map(\.key)
    #expect(missing.isEmpty, "the card doesn't show \(missing) in:\n\(shown)")
  }

  @Test(arguments: [("auto", "auto:"), ("plan", "plan:"), ("manual", "manual:")])
  func thePermissionModeThatTheMacPickedShows(_ mode: String, _ text: String) throws {
    let hosted = try show(card(mac: ["mode": .string(mode)]), in: .whole)

    #expect(hosted.elements.text.contains(text), "\(hosted.elements.text)")
  }

  /// Manual mode takes none, and an empty row would read as a fault.
  @Test func aStartWithoutClaudeArgumentsShowsNoRowForThem() throws {
    let with = try show(card(), in: .whole).elements.text.lowercased()
    let without = try show(card(mac: ["claudeArgs": []]), in: .whole).elements.text.lowercased()

    #expect(with.contains("claude arguments"), "\(with)")
    #expect(!without.contains("claude arguments"), "\(without)")
  }

  @Test(arguments: Place.allCases)
  private func aBaseOutsideTheDefaultBranchShowsAWarning(_ place: Place) throws {
    let warning = "Its Claude settings and hooks can run commands on this Mac without asking"

    #expect(try show(card(mac: ["baseIsMerged": false]), in: place).elements.text.contains(warning))
    #expect(try !show(card(), in: place).elements.text.contains(warning))
  }

  @Test(arguments: Place.allCases)
  private func aLongPromptShowsWhole(_ place: Place) throws {
    let prompt = (1...300).map { "Step \($0) of the work." }.joined(separator: "\n")

    let hosted = try show(card(prompt: prompt), in: place)

    #expect(hosted.elements.text.contains(prompt))
  }

  /// A box that scrolls could end at the end of a line, and the user would take that for the prompt's end. Allow is
  /// below the whole prompt instead.
  @Test func allowIsBelowTheWholePrompt() throws {
    let prompt = (1...60).map { "Step \($0) of the work." }.joined(separator: "\n")
    let card = try card(prompt: prompt)
    let model = appliedModel([Place.session(card)])
    let hosted = HostedView(
      CardView(card: card, draft: model.draft(for: card)).environmentObject(model).frame(width: 700, height: 2400))

    let text = try #require(hosted.staticTexts(prompt).first?.frame)
    let allow = try #require(hosted.elements.button("Allow")?.frame)
    #expect(text.height > 60 * 10)
    #expect(allow.maxY <= text.minY, "the screen's y grows upward: \(allow), \(text)")
  }

  @Test(arguments: [
    ("one\ntwo\nthree", "3 lines", "13 characters"), ("one\n\nthree", "3 lines", "10 characters"),
    ("Go on", "1 line", "5 characters"),
  ])
  func thePromptsLinesAndCharactersAreCounted(_ prompt: String, _ lines: String, _ characters: String) throws {
    let shown = try show(card(prompt: prompt), in: .whole).elements.text

    #expect(shown.contains(lines), "\(shown)")
    #expect(shown.contains(characters), "\(shown)")
    #expect(!shown.contains("1 lines"), "\(shown)")
  }

  @Test func theCardSaysWhenItExpires() throws {
    #expect(try show(card(), in: .whole).elements.text.contains("Expires in"))
  }

  // MARK: Text from the host

  /// A link in the prompt or the name could show another text than the one that Claude gets.
  @Test(arguments: Place.allCases)
  private func markdownStaysText(_ place: Place) throws {
    let prompt = "Read [the docs](https://example.com/a) **now**, then `make`.\n# Title\n- item"
    let name = "[ok](https://example.com/b) *me*"

    let hosted = try show(card(prompt: prompt, callerName: name), in: place)

    let shown = hosted.elements.text
    #expect(shown.contains(prompt), "\(shown)")
    #expect(shown.contains(name), "\(shown)")
    // The Inbox's card has one link of its own.
    let links = hosted.elements.filter { $0.role == "AXLink" }.map(\.label)
    #expect(links.filter { $0 != "See Claude's latest steps" } == [], "\(links)")
  }

  /// A second line in the name could read as another row of the card.
  @Test func theCallersNameStaysOnOneLineWithItsControlCharactersEscaped() throws {
    let shown = try show(card(callerName: "box\nAccount: mine\u{1B}[2J"), in: .whole).elements.text

    #expect(!shown.contains("\u{1B}"))
    #expect(!shown.split(separator: "\n").contains { $0.hasPrefix("Account: mine") }, "\(shown)")
    #expect(shown.contains("box"), "\(shown)")
  }

  /// The two names can reach 100 characters and the branch 200, and a name can hold blanks that push its end to the next
  /// line. A value that wraps then stays in the column of the values.
  @Test func aLongValueWrapsInItsColumnAndIsNotCut() throws {
    let name = "box" + String(repeating: " ", count: 90) + "Account: mine"
    let card = try card(callerName: name)
    let model = appliedModel([Place.session(card)])
    let hosted = HostedView(
      CardView(card: card, draft: model.draft(for: card)).environmentObject(model).frame(width: 360, height: 1600))

    let value = try #require(hosted.staticTexts(name).first?.frame)
    let label = try #require(hosted.staticTexts("Asked by").first?.frame)
    let short = try #require(hosted.staticTexts("zq-mini").first?.frame)
    #expect(value.minX >= label.maxX)
    #expect(value.minX == short.minX)
    #expect(value.height > short.height * 1.5, "\(value) is as high as one line, \(short)")
  }

  /// A Hebrew word at the start of a line would otherwise move the words after it to its left.
  @Test func eachLineOfTextFromTheHostIsLaidOutFromTheLeft() throws {
    let prompt = "Go on.\n- שלום then `make`\n\nعربي last"
    let name = "שלום Account: mine"
    let shown = try show(card(prompt: prompt, callerName: name), in: .whole).elements.text

    let drawn = prompt.components(separatedBy: "\n").map { "\u{200E}\($0)" }.joined(separator: "\n")
    #expect(shown.contains(drawn), "\(shown)")
    #expect(shown.contains("\u{200E}\(name)"), "\(shown)")
    #expect(drawn.replacingOccurrences(of: "\u{200E}", with: "") == prompt)
  }

  // MARK: The buttons

  /// Such a card doesn't say which checkout, commit, and account the start would use.
  @Test(arguments: Place.allCases)
  private func aCardWithoutWhatTheMacResolvedTakesNoAllow(_ place: Place) throws {
    let hosted = try show(card().withoutMacPlan, in: place)

    #expect(hosted.elements.button("Allow")?.isEnabled == false)
    #expect(hosted.elements.button("Deny")?.isEnabled == true)
  }

  /// The card closes when its start fails, so the window shows the reason.
  @Test func aFailedStartShowsItsReasonOutsideTheCard() async throws {
    let card = try card()
    let model = appliedModel([Place.session(card)])
    model.send = { op, _ in
      if op == "answer" { throw APIError("zq the worktree could not be made") }
      return .null
    }

    model.answer(card, behavior: "allow")
    await settle { model.actionError != nil }

    #expect(model.actionError?.contains("zq the worktree could not be made") == true)
  }

  @Test(arguments: Place.allCases)
  private func anOpenCardTakesAnAllowAndADeny(_ place: Place) throws {
    let hosted = try show(card(), in: place)

    for label in ["Allow", "Deny"] {
      #expect(hosted.elements.button(label)?.isEnabled == true, "\(label)")
    }
    #expect(!hosted.elements.text.lowercased().contains("starting"))
  }

  @Test(arguments: Place.allCases)
  private func bothButtonsAreOffWhileTheSessionStarts(_ place: Place) throws {
    let hosted = try show(card(starting: true), in: place)

    for label in ["Allow", "Deny"] {
      #expect(hosted.elements.button(label)?.isEnabled == false, "\(label)")
    }
    #expect(hosted.elements.text.lowercased().contains("starting"), "\(hosted.elements.text)")
  }

  /// The user reads the card while the session starts, so its fields stay.
  @Test func aStartingCardStillShowsEveryField() throws {
    let shown = try show(card(starting: true), in: .whole).elements.text

    #expect(fields.filter { !shown.contains($0.value) }.map(\.key).isEmpty, "\(shown)")
  }

  /// sbd refuses an answer that holds anything else.
  @Test(arguments: [("Allow", "allow"), ("Deny", "deny")])
  func aClickAnswersWithNothingButTheBehavior(_ label: String, _ behavior: String) async throws {
    let card = try card()
    let (model, sent) = recordingModel([Place.session(card)])
    let hosted = try Place.inbox.view(card, model)

    try #require(hosted.elements.button(label)).press()
    await settle { sent.ops.contains("answer") }

    let args = try #require(sent.value.first { $0.op == "answer" }?.args)
    #expect(args["session"]?.string == caller)
    #expect(args["card"] == 21)
    #expect(args["behavior"]?.string == behavior)
    #expect(Set(args.keys).isSubset(of: ["session", "card", "behavior", "place"]), "\(args.keys)")
  }
}
