import Testing

@testable import SwitchboardCore

private let command = "swift test --filter Charge"
private let describedInput: [String: JSON] = [
  "command": .string(command), "description": "Run the charge retry tests",
]

private func spaces(_ count: Int) -> String { String(repeating: " ", count: count) }
private func xs(_ count: Int) -> String { String(repeating: "x", count: count) }

/// A line break and a combining accent. The space that replaces the line break joins the accent into one character.
private let accent = "\n\u{301}"
private func accented(_ count: Int) -> String { String(repeating: accent + "a", count: count) }
/// `count` x, then `marks` times a space with an accent and an a, on one line.
private func joined(_ count: Int, _ marks: Int) -> String {
  let line = xs(count) + String(repeating: " \u{301}a", count: marks)
  return count == 0 ? String(line.unicodeScalars.dropFirst()) : line
}
/// The first 99 characters of that line and an ellipsis.
private func cut(_ count: Int, _ marks: Int) -> String { String(joined(count, marks).prefix(99)) + "…" }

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

  /// The command's own cap comes first, so whitespace must not count toward it.
  @Test(
    arguments: [
      Named("1,000 leading spaces", (spaces(1000) + "printf ok", "printf ok")),
      Named("5,000 leading spaces and line breaks", (spaces(2500) + "\n\t" + spaces(2500) + "printf ok", "printf ok")),
      Named("a leading tab and line break", ("\t\n printf ok", "printf ok")),
      Named("2,000 spaces inside", ("printf" + spaces(2000) + "ok", "printf ok")),
      Named("line breaks inside", ("cd /tmp\n  make test\n", "cd /tmp make test")),
      Named("2,000 trailing spaces", ("printf ok" + spaces(2000), "printf ok")),
      Named("100 characters", (xs(100), xs(100))),
      Named("101 characters", (xs(101), xs(99) + "…")),
      Named("1,000 leading spaces and 101 characters", (spaces(1000) + xs(101), xs(99) + "…")),
      Named("100 characters and trailing spaces", (xs(100) + spaces(2000), xs(100))),
      Named(
        "100 characters, two of them a space with an accent", (xs(96) + accent + "a" + accent + "a", joined(96, 2))),
      Named("101 characters, two of them a space with an accent", (xs(97) + accent + "a" + accent + "a", cut(97, 2))),
      Named("100 characters, one of them a space with an accent", (xs(98) + accent + "a", joined(98, 1))),
      Named("101 characters, one of them a space with an accent", (xs(99) + accent + "a", cut(99, 1))),
      Named("100 characters, half of them a space with an accent", (accented(50), joined(0, 50))),
      Named("102 characters, half of them a space with an accent", (accented(51), cut(0, 51))),
      Named("10,000 spaces with an accent", (accented(10_000), cut(0, 10_000))),
      Named("100 characters and a space with an accent", (xs(100) + accent, xs(99) + "…")),
      Named("an accent first", (accent + xs(99), "\u{301}" + xs(99))),
    ] as [Named<(String, String)>])
  func aCommandWithoutADescriptionShowsItsStartOnOneLine(_ row: Named<(String, String)>) throws {
    let (text, shown) = row.value

    #expect(try summary([permission(["command": .string(text)])]).rowTitle == "Allow a command: \(shown)")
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
