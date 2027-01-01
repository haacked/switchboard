import Testing

@testable import SwitchboardCore

private let command = "swift test --filter Charge"
private let describedInput: [String: JSON] = [
  "command": .string(command), "description": "Run the charge retry tests",
]

/// The card that a request to run `tool` opens.
private func permission(_ input: [String: JSON], tool name: String = "Bash") -> Card {
  facts(promptTurn(tool(name, input, id: "b1"), tool(name, input))).cards[0]
}

/// A session whose item comes from the last of `cards`.
private func summary(_ cards: [Card], woke: String? = nil) throws -> SessionSummary {
  var s = SessionSummary(
    id: "s1", name: "t", cwd: "/tmp", repo: nil, branch: nil, claudeSessionId: "uuid", state: .needsYou,
    reason: "the reason", since: 0, lastActivity: 0, live: true, claudePid: nil, attached: false, lastReply: nil,
    waits: [], notes: [])
  s.cards = cards
  s.triage = Triage.cardItem(try #require(cards.last))
  s.pauseWake = woke
  return s
}

/// A session that breaks one condition of the description's use.
enum OrdinaryTitle: String, CaseIterable, CustomTestStringConvertible {
  case anotherTool, questionCard, sendCard, itemOfARule, itemOfASession, refOfNoCard, emptyRef, noCards, noItem

  var testDescription: String { rawValue }

  func session() throws -> SessionSummary {
    var card = permission(describedInput, tool: self == .anotherTool ? "mcp__runner__run" : "Bash")
    if self == .questionCard { card.kind = .question }
    if self == .sendCard { card.kind = .send }
    var s = try summary([card])
    switch self {
    case .anotherTool, .questionCard, .sendCard: break
    case .itemOfARule: s.triage?.source = .rule
    case .itemOfASession: s.triage?.source = .session
    case .refOfNoCard: s.triage?.ref = "card:99"
    case .emptyRef: s.triage?.ref = ""
    case .noCards: s.cards = []
    case .noItem: s.triage = nil
    }
    return s
  }
}

@Suite struct RowTitleTests {
  @Test func aDescribedCommandShowsItsDescription() throws {
    #expect(try summary([permission(describedInput)]).rowTitle == "Allow a command: Run the charge retry tests")
  }

  @Test(
    arguments: [
      Named("missing", nil), Named("null", .null), Named("empty", ""), Named("blank", " \n "),
    ] as [Named<JSON?>])
  func aCommandWithoutADescriptionShowsTheCommand(_ description: Named<JSON?>) throws {
    var input = describedInput
    input["description"] = description.value

    #expect(try summary([permission(input)]).rowTitle == "Allow a command: \(command)")
  }

  @Test func aDescriptionOfSeveralLinesShowsOnOneLine() throws {
    var input = describedInput
    input["description"] = "Run the charge tests\nand the retry tests"

    let title = try summary([permission(input)]).rowTitle

    #expect(title == "Allow a command: Run the charge tests and the retry tests")
  }

  @Test(arguments: [(100, false), (101, true), (400, true)])
  func aDescriptionHasAtMost100Characters(_ length: Int, isCut: Bool) throws {
    let long = String(repeating: "x", count: length)
    var input = describedInput
    input["description"] = .string(long)

    let title = try summary([permission(input)]).rowTitle

    let prefix = "Allow a command: "
    try #require(title.hasPrefix(prefix))
    let shown = title.dropFirst(prefix.count)
    #expect(shown.count <= 100)
    #expect((shown != long) == isCut)
  }

  @Test(arguments: [30, 400])
  func theNoteOfAPauseThatWokeFollowsTheDescription(_ length: Int) throws {
    var input = describedInput
    input["description"] = .string(String(repeating: "x", count: length))

    let title = try summary([permission(input)], woke: "CI failed").rowTitle

    #expect(title.hasPrefix("Allow a command: xxx"))
    #expect(title.hasSuffix(" (paused, woke: CI failed)"))
  }

  @Test func theItemsOwnCardGivesTheDescription() throws {
    var other = permission(["command": "ls", "description": "List the files"])
    other.id = 99

    let title = try summary([other, permission(describedInput)]).rowTitle

    #expect(title == "Allow a command: Run the charge retry tests")
  }

  /// The description is Claude's own claim, so the card, the menu bar, and notifications show the command.
  @Test func theInboxTitleKeepsTheCommand() throws {
    let title = try summary([permission(describedInput)]).inboxTitle

    #expect(title.contains(command))
    #expect(!title.contains("Run the charge retry tests"))
  }

  @Test(arguments: OrdinaryTitle.allCases, [nil, "CI failed"])
  func anyOtherItemKeepsTheInboxTitle(_ c: OrdinaryTitle, woke: String?) throws {
    var s = try c.session()
    s.pauseWake = woke

    #expect(s.rowTitle == s.inboxTitle)
  }
}
