import Foundation
import Testing

@testable import SwitchboardCore

private func card(_ data: [String: JSON] = localStartData()) throws -> Card {
  try #require(facts([localStartProposed(data)]).cards.first)
}

/// The text that the app draws for a Markdown summary, and whether any of it is a link or an image.
private func drawn(_ markdown: String) -> (text: String, links: Bool) {
  let runs = MarkdownBlock.parse(markdown).flatMap { block -> [MarkdownText.Run] in
    guard case .paragraph(let text) = block else {
      Issue.record("the summary draws a block that is no paragraph: \(block)")
      return []
    }
    return text.runs
  }
  return (runs.map(\.text).joined(), runs.contains { $0.link != nil || $0.image != nil })
}

/// A `localStart` card asks the user to start a session on this Mac for a session on a host. It opens with
/// `local_start_proposed` and closes only with `local_start_decided`.
@Suite struct LocalStartCardTests {
  // MARK: Opening

  @Test func theProposalOpensACardOnTheCallingSession() throws {
    let cards = facts([localStartProposed()]).cards

    let card = try #require(cards.first)
    #expect(cards.count == 1)
    #expect(card.id == 21)
    #expect(card.session == "s1")
    #expect(card.kind == .localStart)
    #expect(card.since == 10)
    #expect(card.starting != true)
  }

  @Test func theCardHoldsTheProposalAsRecorded() throws {
    let proposal = try #require(card().localStart)

    #expect(try JSON(encoding: proposal) == .object(localStartData()))
  }

  @Test func theKindUsesTheWireNameLocalStart() {
    #expect(Card.Kind.localStart.rawValue == "localStart")
  }

  @Test(
    arguments: [
      [:], "text", .null, ["request": .object(localStartRequestData())],
      .object(localStartData(request: ["repository": "acme/widgets"])),
      .object(localStartData().merging(["expires": "soon"]) { $1 }),
      .object(localStartData().merging(["mac": ["checkout": 7]]) { $1 }),
    ] as [JSON])
  func dataThatIsNotAProposalOpensNoCard(_ data: JSON) {
    let e = Event(id: 21, session: "s1", t: 10, kind: "local_start_proposed", data: data)

    #expect(Card(localStart: e) == nil)
    #expect(facts([e]).cards.isEmpty)
  }

  // MARK: What the card is

  @Test func theCardBlocksAndHasNoDialogInTheTerminal() throws {
    let card = try card()

    #expect(Triage.blocks(card.kind))
    #expect(card.outlivesTurn)
    #expect(!card.kind.hasTerminalDialog)
    #expect(!card.kind.isStartupDialog)
    #expect(!card.kind.denyExits)
    #expect(!card.findable)
    #expect(!card.needsTerminal)
  }

  @Test func theSummaryAndTheReasonNameTheRepositoryAndTheBranch() throws {
    let card = try card()

    #expect(card.summary == "acme/widgets on robin/fix-login")
    #expect(card.reason == "approve a session on this Mac: acme/widgets on robin/fix-login")
  }

  /// A host reads both texts, and they also reach the reason of its session's state.
  @Test func theSummaryAndTheReasonAreTheSameWithoutTheMacsPart() throws {
    let (whole, redacted) = (try card(), try card(localStartData(mac: nil)))

    #expect(redacted.summary == whole.summary)
    #expect(redacted.reason == whole.reason)
  }

  @Test func theSessionNeedsTheUserAfterItsTurnEnds() {
    let f = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), localStartProposed(), event("Stop", 11)])

    let verdict = Attention.evaluate(session(), f, now: 12)

    #expect(verdict.state == .needsYou)
    #expect(verdict.reason == "approve a session on this Mac: acme/widgets on robin/fix-login")
  }

  // MARK: The claim and the decision

  @Test func aClaimMarksTheCardAsStartingAndLeavesItOpen() {
    let f = facts([localStartProposed(), localStartClaimed()])

    #expect(f.cards.map(\.id) == [21])
    #expect(f.cards.first?.starting == true)
  }

  @Test func aClaimOfAnotherCardMarksNothing() {
    #expect(facts([localStartProposed(), localStartClaimed(99)]).cards.first?.starting != true)
  }

  @Test(arguments: localStartDecisions, [true, false])
  func aDecisionClosesTheCard(_ decision: String, claimed: Bool) {
    let events = [localStartProposed()] + (claimed ? [localStartClaimed()] : []) + [localStartDecided(21, decision)]

    #expect(facts(events).cards.isEmpty)
  }

  @Test(arguments: localStartDecisions) func theDecisionOfAnotherCardLeavesTheCard(_ decision: String) {
    #expect(facts([localStartProposed(), localStartDecided(99, decision)]).cards.map(\.id) == [21])
  }

  @Test(arguments: ["send_decided", "mcp_decided", "script_decided"])
  func theDecisionOfAnotherKindLeavesTheCard(_ kind: String) {
    let decided = event(kind, 20, ["card": 21, "decision": "approved"])

    #expect(facts([localStartProposed(), decided]).cards.map(\.id) == [21])
  }

  @Test func theDecisionLeavesACardOfAnotherKind() {
    let f = facts([sendPending(), mcpRequestEvent(), localStartDecided(7, "denied"), localStartDecided(9, "denied")])

    #expect(f.cards.map(\.id) == [7, 9])
  }

  @Test func theClaimOfACardOfAnotherKindMarksNothing() {
    #expect(facts([sendPending(), localStartClaimed(7)]).cards.first?.starting != true)
  }

  private static let turnEnds = [
    event("Stop", 30), event("StopFailure", 30), event("SessionEnd", 30), event("SessionStart", 30),
    event("stopped", 30), event("exited", 30), event("idle", 30), event("Interrupt", 30),
    event("Notification", 30, ["notification_type": "idle_prompt"]), event("UserPromptSubmit", 30, ["prompt": "next"]),
    event("PostToolUse", 30, tool("Bash", ["command": "sb spawn --host local"])),
  ]

  @Test(arguments: turnEnds, [true, false])
  func theCardOutlivesTheTurnAndClaude(_ end: Event, claimed: Bool) {
    let f = facts([localStartProposed()] + (claimed ? [localStartClaimed()] : []) + [end])

    #expect(f.cards.map(\.id) == [21])
    #expect((f.cards.first?.starting == true) == claimed)
  }

  // MARK: The Inbox item

  @Test func theItemOffersAllowAndDenyAndRecommendsNeither() throws {
    let item = Triage.cardItem(try card())

    #expect(item.kind == .approval)
    #expect(item.source == .card)
    #expect(item.options.map(\.label) == ["Allow", "Deny"])
    #expect(item.options.map(\.action) == [.allow, .deny])
    #expect(item.options.map(\.recommended) == [false, false])
  }

  /// The app shortens a card whose item holds the call, which would hide the end of the prompt.
  @Test func theItemHoldsNoToolInput() throws {
    #expect(Triage.cardItem(try card()).details.toolInput == nil)
  }

  @Test func theRedactedCardGivesAnItemWithNoValueOfTheMac() throws {
    let item = Triage.cardItem(try card(localStartData(mac: nil)))

    // sbd copies items into events that a host reads.
    #expect(try item == Triage.cardItem(card()))
    #expect(!item.summary.isEmpty)
    #expect(item.options.map(\.action) == [.allow, .deny])
  }

  /// The box chooses the caller's name, and the app draws the summary as Markdown.
  @Test(arguments: [
    "[Approve](https://evil.example)", "![x](https://evil.example/x.png)", "**bold** _it_", "`code` ``more``",
    "https://evil.example", "www.evil.example", "<b>hi</b>", "# Title", "- item", "1. item", "a@evil.example",
    "back\\slash", "one\ntwo", "\n\n# Title",
  ])
  func markdownInTheCallersNameStaysText(_ name: String) throws {
    let summary = Triage.cardItem(try card(localStartData(callerName: name))).summary

    let (text, links) = drawn(summary)
    func words(_ text: String) -> String {
      text.replacingOccurrences(of: "\u{2060}", with: "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    #expect(!links, "\(summary)")
    #expect(words(text).contains(words(name)), "\(text)")
  }

  // MARK: Encoding

  @Test(arguments: [localStartData(), localStartData(mac: nil)])
  func theCardSurvivesEncoding(_ data: [String: JSON]) throws {
    for events in [[localStartProposed(data)], [localStartProposed(data), localStartClaimed()]] {
      let card = try #require(facts(events).cards.first)

      #expect(try JSONCoding.decode(Card.self, from: JSONCoding.encode(card)) == card)
    }
  }

  @Test(arguments: ["null", "  42  ", "{\"a\": null}", "a\\nb \"c\"", "\u{1F680} caf\u{E9}\n\n\tend", "e\u{301}"])
  func thePromptSurvivesEncodingScalarByScalar(_ prompt: String) throws {
    let card = try card(localStartData(request: localStartRequestData(prompt: prompt)))

    let read = try JSONCoding.decode(Card.self, from: JSONCoding.encode(card)).localStart?.request.prompt

    #expect(read.map { Array($0.unicodeScalars) } == Array(prompt.unicodeScalars))
  }

  @Test func theDecisionsUseTheWireNames() {
    #expect(LocalStartDecision(rawValue: "pending") == .pending)
    #expect(localStartDecisions.map(LocalStartDecision.init(rawValue:)) == [.approved, .denied, .expired, .failed])
  }
}
