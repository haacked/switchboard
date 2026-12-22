import Foundation
import Testing

@testable import SwitchboardCore

/// A screen that `TerminalHost.screen` captured from Claude Code 2.1.317.
/// The `prompt-*` screens come from 2.1.322 with their colors. Their files
/// store each ESC as ␛, because `gh pr diff` refuses a diff that holds raw
/// escape sequences. The `355-*` and `trust-355-*` screens come from 2.1.355,
/// and the `trust-351-*` screens come from 2.1.351.
func screenFixture(_ name: String) throws -> String {
  let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/screens")
  return try String(contentsOf: dir.appendingPathComponent("\(name).txt"), encoding: .utf8)
    .replacingOccurrences(of: "␛", with: "\u{1B}")
}

/// The data of a hook event that Claude Code sent, with the user's name
/// written as "someone".
func eventFixture(_ name: String) throws -> JSON {
  let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/events")
  let text = try String(contentsOf: dir.appendingPathComponent("\(name).json"), encoding: .utf8)
  return try JSONCoding.decode(JSON.self, from: text)
}

/// The command that the captured permission dialogs ask about.
let capturedCommand = "touch SB800284.txt"

func bashCard(_ command: String) -> Card {
  let input: [String: JSON] = ["command": .string(command)]
  return facts(promptTurn(tool("Bash", input, id: "b1"), tool("Bash", input))).cards[0]
}

func fruitCard() -> Card { facts(questionTurn()).cards[0] }

/// The captured open permission dialog, redrawn for another command. The
/// conversation above it still shows the captured command.
func otherCommandsScreen(_ lines: String = " rm other.txt") throws -> String {
  let screen = try screenFixture("perm-open")
  let line = "\n \(capturedCommand)\n"
  #expect(screen.components(separatedBy: line).count == 2)
  return screen.replacingOccurrences(of: line, with: "\n\(lines)\n")
}

func dialog(_ fixture: String) throws -> [String] {
  try #require(ClaudeScreen.dialog(screenFixture(fixture)))
}

/// The cwd of the session whose Edit, Write, and Read dialogs Claude Code
/// 2.1.322 drew in the captured screens.
let capturedCwd = "/private/tmp/sbt.Cap173/work"
let capturedNotes = "\(capturedCwd)/notes.txt"

/// A card for a file tool. The cwd goes in the PermissionRequest, as Claude
/// Code sends it.
func fileCard(_ name: String, _ input: [String: JSON], cwd: String? = capturedCwd) -> Card {
  var request = tool(name, input)
  if let cwd { request["cwd"] = .string(cwd) }
  return facts(promptTurn(tool(name, input, id: "e1"), request)).cards[0]
}

/// By default the edit of edit-open.txt: "beta" becomes "BETA" in notes.txt,
/// which holds alpha, beta, and gamma.
func editCard(
  _ path: String = capturedNotes, old: String = "beta", new: String = "BETA", replaceAll: Bool? = nil,
  cwd: String? = capturedCwd
) -> Card {
  var input: [String: JSON] = ["file_path": .string(path), "old_string": .string(old), "new_string": .string(new)]
  if let replaceAll { input["replace_all"] = .bool(replaceAll) }
  return fileCard("Edit", input, cwd: cwd)
}

/// The edit of edit-multi.txt. The prompt asked for 60 words, but the model
/// wrote 75, and the screen shows 75.
func multiEditCard(words: Int = 75) -> Card {
  let line = Array(repeating: "word", count: words).joined(separator: " ")
  return editCard(old: "alpha\nbeta", new: "first line\n\(line)\nlast line")
}

func writeCard(_ path: String, _ content: String, cwd: String? = capturedCwd) -> Card {
  fileCard("Write", ["file_path": .string(path), "content": .string(content)], cwd: cwd)
}

/// The write of write-open.txt.
func createCard() -> Card { writeCard("\(capturedCwd)/sub/new.txt", "one\ntwo") }

/// The write of write-overwrite.txt.
func overwriteCard() -> Card { writeCard(capturedNotes, "alpha\nBETA\ngamma\ndelta") }

/// The 80-line write of write-long.txt, from `first` to line 80.
func longWriteCard(from first: Int = 1) -> Card {
  writeCard("\(capturedCwd)/long.txt", (first...80).map { "line \($0)" }.joined(separator: "\n"))
}

func readCard(_ path: String = "/etc/hosts", _ extra: [String: JSON] = [:], cwd: String? = capturedCwd) -> Card {
  fileCard("Read", extra.merging(["file_path": .string(path)]) { a, _ in a }, cwd: cwd)
}

/// The dialog of a captured screen with some lines drawn differently. Each
/// line is named by its text without trailing spaces, and the name must
/// match exactly one line of the screen. That line becomes the given rows.
func redrawnDialog(_ fixture: String, _ rows: [(String, [String])]) throws -> [String] {
  var lines = try screenFixture(fixture).components(separatedBy: "\n")
  for (line, drawn) in rows {
    let hits = lines.indices.filter {
      lines[$0].replacingOccurrences(of: " +$", with: "", options: .regularExpression) == line
    }
    try #require(hits.count == 1, "\"\(line)\" is on \(hits.count) lines of \(fixture)")
    lines.replaceSubrange(hits[0]...hits[0], with: drawn)
  }
  return try #require(ClaudeScreen.dialog(lines.joined(separator: "\n")))
}

func redrawnDialog(_ fixture: String, _ line: String, _ rows: [String]) throws -> [String] {
  try redrawnDialog(fixture, [(line, rows)])
}

@Suite struct ClaudeScreenDialog {
  @Test(arguments: [
    "perm-open", "perm-down", "q-open", "edit-open", "edit-down", "edit-multi", "write-open", "write-overwrite",
    "write-long", "read-open", "write-memory", "write-cut-path", "write-symlink", "write-overwrite-symlink",
    "edit-symlink", "read-symlink", "write-restart", "write-restart-tall", "write-restart-cut-path",
    "write-restart-narrow",
  ])
  func anOpenDialogEndsAtItsFooter(_ fixture: String) throws {
    #expect(try dialog(fixture).last?.contains("Esc to cancel") == true)
  }

  /// Claude Code 2.1.351 and later draw the footer in lowercase.
  @Test(arguments: trustScreens.map(\.fixture) + toolScreens.map(\.fixture))
  func anOpenDialogEndsAtItsLowercaseFooter(_ fixture: String) throws {
    #expect(try dialog(fixture).last?.contains("esc to cancel") == true)
  }

  @Test(arguments: ["perm-after-yes", "perm-after-esc", "q-after-esc", "edit-after-esc", "write-restart-after-esc"])
  func aScreenWithThePromptBoxShowsNoDialog(_ fixture: String) throws {
    #expect(ClaudeScreen.dialog(try screenFixture(fixture)) == nil)
  }

  @Test func aPermissionDialogHoldsItsCommandAndNotTheConversation() throws {
    let lines = try dialog("perm-open")
    #expect(lines.contains(" Bash command"))
    #expect(lines.contains(" \(capturedCommand)"))
    #expect(!lines.contains { $0.contains("⎿") || $0.contains("Run exactly this command") })
  }

  @Test func anEditDialogHoldsItsTitleAndNotTheToolCall() throws {
    let lines = try dialog("edit-open")
    #expect(lines.contains(" Edit file"))
    #expect(!lines.contains("⏺ Update(notes.txt)"))
  }

  @Test func anOverwriteDialogLeavesOutTheRejectedEditAboveIt() throws {
    let lines = try dialog("write-overwrite").map {
      $0.replacingOccurrences(of: " +$", with: "", options: .regularExpression)
    }
    #expect(lines.first?.hasPrefix("─") == true)
    #expect(!lines.contains("      2 +BETA"))
  }

  @Test func aQuestionDialogStartsBelowThePastPrompt() throws {
    let lines = try dialog("q-open")
    #expect(lines.contains("←  ☐ Fruit  ☐ Colors  ✔ Submit  →"))
    #expect(lines.contains("Which fruit?"))
    #expect(!lines.contains { $0.hasPrefix("❯ Use the AskUserQuestion tool") })
  }

  @Test func aQuestionDialogKeepsTheLinesBelowItsSecondRule() throws {
    #expect(try dialog("q-open").contains("  4. Chat about this"))
  }

  @Test func aDialogWithoutARuleStartsBelowTheConversation() {
    let screen = """
      ❯ touch x

      ⏺ Bash(touch x)
       Do you want to proceed?
       ❯ 1. Yes
         2. No
       Esc to cancel


      """
    #expect(
      ClaudeScreen.dialog(screen) == [" Do you want to proceed?", " ❯ 1. Yes", "   2. No", " Esc to cancel"])
  }

  @Test(arguments: ["Esc to cancel", "esc to cancel"])
  func aFooterAboveThePromptBoxIsNoDialog(_ footer: String) {
    let screen = """
      ❯ print the footer

      ⏺ Bash(echo "\(footer)")
        ⎿  \(footer)

      ──────────────────────────────
      ❯
      ──────────────────────────────
        /tmp/work | Haiku 5.5
      """
    #expect(ClaudeScreen.dialog(screen) == nil)
  }

  @Test(arguments: ["", "\n\n\n"])
  func aBlankScreenShowsNoDialog(_ screen: String) {
    #expect(ClaudeScreen.dialog(screen) == nil)
  }
}

/// The cwd of the session whose tool dialogs Claude Code 2.1.355 drew.
private let toolCwd = "\(capturedScratch)/mock/work"

private let solidRule = String(repeating: "─", count: 12)

private func questionCard(_ question: String, header: String) -> Card {
  let input: JSON = ["questions": [["question": .string(question), "header": .string(header), "options": []]]]
  return facts(promptTurn(ask(input), ask(input, id: nil))).cards[0]
}

/// A 2.1.355 tool dialog, the card it belongs to, and cards of the same tool that it doesn't.
struct ToolScreen: Sendable {
  var fixture: String
  var card: Card
  var others: [Card]
}

private let toolScreens: [ToolScreen] = [
  ToolScreen(
    fixture: "355-perm", card: bashCard("touch /tmp/sb-perm-test.txt && ls -la /tmp/sb-perm-test.txt"),
    others: [bashCard("touch /tmp/sb-perm-test.txt"), bashCard("rm other.txt")]),
  ToolScreen(
    fixture: "355-question", card: questionCard("Which fruit?", header: "Fruit"),
    others: [questionCard("Which snack?", header: "Snack")]),
  ToolScreen(
    fixture: "355-write", card: writeCard("\(toolCwd)/new.txt", "hello\nworld\n", cwd: toolCwd),
    others: [
      writeCard("\(toolCwd)/new.txt", "hello\nthere\n", cwd: toolCwd),
      writeCard("\(toolCwd)/other.txt", "hello\nworld\n", cwd: toolCwd),
    ]),
  ToolScreen(
    fixture: "355-edit", card: editCard("\(toolCwd)/notes.txt", new: "delta", cwd: toolCwd),
    others: [
      editCard("\(toolCwd)/notes.txt", new: "BETA", cwd: toolCwd),
      editCard("\(toolCwd)/other.txt", new: "delta", cwd: toolCwd),
    ]),
  ToolScreen(
    fixture: "355-read", card: readCard("/private/etc/hosts", cwd: toolCwd),
    others: [readCard("/private/etc/passwd", cwd: toolCwd)]),
]

@Suite struct ClaudeScreenShows {
  @Test(arguments: toolScreens)
  func aDialogWithALowercaseFooterShowsItsCard(_ screen: ToolScreen) throws {
    let lines = try dialog(screen.fixture)

    #expect(ClaudeScreen.shows(screen.card, lines))
    #expect(ClaudeScreen.mayShow(screen.card, lines))
  }

  @Test(arguments: toolScreens)
  func aDialogWithALowercaseFooterShowsNoOtherCard(_ screen: ToolScreen) throws {
    let lines = try dialog(screen.fixture)

    for other in screen.others {
      #expect(!ClaudeScreen.shows(other, lines), "\(other.summary)")
      #expect(!ClaudeScreen.mayShow(other, lines), "\(other.summary)")
    }
  }

  @Test func thePermissionDialogShowsItsCard() throws {
    #expect(ClaudeScreen.shows(bashCard(capturedCommand), try dialog("perm-open")))
  }

  /// Claude Code 2.1.322 adds these suffixes to the title of a command that
  /// bypasses the sandbox or runs on another machine.
  @Test(arguments: [" Bash command (unsandboxed)", " Bash command (runs on build-box)"])
  func aPermissionDialogWithASuffixedTitleShowsItsCard(_ title: String) throws {
    let lines = try redrawnDialog("perm-open", " Bash command", [title])
    #expect(ClaudeScreen.shows(bashCard(capturedCommand), lines))
    #expect(ClaudeScreen.mayShow(bashCard(capturedCommand), lines))
  }

  @Test(arguments: [" Bash commander", " Edit file"])
  func aPermissionDialogWithAnotherTitleIsNotShown(_ title: String) throws {
    let lines = try redrawnDialog("perm-open", " Bash command", [title])
    #expect(!ClaudeScreen.shows(bashCard(capturedCommand), lines))
    #expect(!ClaudeScreen.mayShow(bashCard(capturedCommand), lines))
  }

  @Test func theQuestionDialogShowsItsCard() throws {
    #expect(ClaudeScreen.shows(fruitCard(), try dialog("q-open")))
  }

  @Test func aCommandThatShowsOnlyAboveAnotherCommandsDialogIsNotShown() throws {
    let lines = try #require(ClaudeScreen.dialog(try otherCommandsScreen()))
    #expect(!ClaudeScreen.shows(bashCard(capturedCommand), lines))
  }

  @Test(arguments: ["touch SB800284.txt.bak", "touch SB800284.txt && rm -rf ~", "touch"])
  func aDialogForACommandThatOnlySharesTheCardsTextIsNotShown(_ shown: String) throws {
    let lines = try #require(ClaudeScreen.dialog(try otherCommandsScreen(" \(shown)")))
    #expect(!ClaudeScreen.shows(bashCard(capturedCommand), lines))
  }

  @Test func aWrappedCommandShowsItsCard() throws {
    let lines = try #require(ClaudeScreen.dialog(try otherCommandsScreen(" git commit -m \"one\n two\"")))
    #expect(ClaudeScreen.shows(bashCard("git commit -m \"one two\""), lines))
    #expect(ClaudeScreen.shows(bashCard("git commit -m \"one\ntwo\""), lines))
  }

  @Test func aCommandBrokenInsideAWordIsNotShown() throws {
    let lines = try #require(ClaudeScreen.dialog(try otherCommandsScreen(" touch SB8002\n84.txt")))
    #expect(!ClaudeScreen.shows(bashCard(capturedCommand), lines))
  }

  @Test func aCommandBrokenInsideAWordMayShowItsCard() throws {
    let lines = try #require(ClaudeScreen.dialog(try otherCommandsScreen(" touch SB8002\n84.txt")))
    #expect(ClaudeScreen.mayShow(bashCard(capturedCommand), lines))
  }

  @Test func anotherCommandsDialogMayNotShowTheCard() throws {
    let lines = try #require(ClaudeScreen.dialog(try otherCommandsScreen()))
    #expect(!ClaudeScreen.mayShow(bashCard(capturedCommand), lines))
  }

  @Test func theOtherCommandsDialogShowsItsOwnCard() throws {
    let lines = try #require(ClaudeScreen.dialog(try otherCommandsScreen()))
    #expect(ClaudeScreen.shows(bashCard("rm other.txt"), lines))
  }

  @Test func questionsThatShowOnlyInThePromptAboveAnotherQuestionAreNotShown() throws {
    let screen = try screenFixture("q-open")
      .replacingOccurrences(of: "←  ☐ Fruit  ☐ Colors  ✔ Submit  →", with: "←  ☐ Snack  ✔ Submit  →")
      .replacingOccurrences(of: "\nWhich fruit?\n", with: "\nWhich snack?\n")
    let lines = try #require(ClaudeScreen.dialog(screen))
    #expect(!ClaudeScreen.shows(fruitCard(), lines))
  }

  @Test func aQuestionCardIsNotShownByAPermissionDialog() throws {
    #expect(!ClaudeScreen.shows(fruitCard(), try dialog("perm-open")))
  }

  @Test func anUnfindableCardIsNeverShown() throws {
    let fetch = facts(promptTurn(touchCall, tool("WebFetch", ["url": "https://example.com"]))).cards[0]
    #expect(!ClaudeScreen.shows(fetch, try dialog("perm-open")))
  }
}

@Suite struct ClaudeScreenHighlighted {
  @Test(arguments: [
    ("perm-open", "1. Yes"), ("perm-down", "2. No"), ("q-open", "1. apple"), ("edit-open", "1. Yes"),
    ("edit-multi", "1. Yes"), ("read-open", "1. Yes"), ("355-perm", "1. Yes"), ("355-question", "1. Apple"),
    (
      "edit-down",
      "2. Yes, and switch to accept edits (auto-approve file edits and common file commands) for this session (shift+tab)"
    ),
  ])
  func theHighlightedItemIsTheCursorsLine(_ fixture: String, _ item: String) throws {
    #expect(ClaudeScreen.highlighted(try dialog(fixture)) == item)
  }

  @Test func theHighlightedItemIsOnTheLastCursorLine() {
    let lines = [
      "────", " Bash command", " ❯ echo hi", " Do you want to proceed?", "   1. Yes", " ❯ 2. No", " Esc to cancel",
    ]
    #expect(ClaudeScreen.highlighted(lines) == "2. No")
  }

  @Test func aDialogWithoutACursorHighlightsNothing() {
    #expect(ClaudeScreen.highlighted([" Do you want to proceed?", " Esc to cancel"]) == nil)
  }

  @Test(arguments: [
    ("1. Yes", true), ("Yes", true), ("2. Yes, and don't ask again for touch commands in /tmp", false),
    ("2. No", false),
  ])
  func onlyThePlainYesIsYes(_ item: String, _ yes: Bool) {
    #expect(ClaudeScreen.isYes(item) == yes)
  }
}

@Suite struct CardMarks {
  @Test(arguments: ["touch x", "  make test  \n  && echo done"])
  func aBashCardIsFindable(_ command: String) {
    #expect(bashCard(command).findable)
  }

  @Test func aQuestionCardIsFindable() {
    #expect(fruitCard().findable)
  }

  @Test(arguments: ["", "   ", "\n  "])
  func aBashCardWithABlankCommandIsNotFindable(_ command: String) {
    #expect(!bashCard(command).findable)
  }

  @Test func aQuestionCardsMarksAreItsQuestionsAndHeaders() {
    #expect(Set(fruitCard().marks) == ["Which fruit?", "Fruit", "Which colors?", "Colors"])
  }

  @Test func aQuestionsMarkIsCutToFortyCharacters() {
    let text = "Which of these fruits should go into the salad tonight?"
    let card = facts(promptTurn(ask(), ask(["questions": [["question": .string(text), "options": []]]], id: nil)))
      .cards[0]
    #expect(card.marks == [String(text.prefix(40))])
  }

  @Test func aBlankHeaderIsNoMark() {
    let input: JSON = ["questions": [["question": "Which fruit?", "header": "", "options": []]]]
    #expect(facts(promptTurn(ask(), ask(input, id: nil))).cards[0].marks == ["Which fruit?"])
  }

  @Test(arguments: [
    tool("WebFetch", ["url": "https://example.com"]), tool("Edit", ["file_path": "/tmp/a", "old_string": "a"]),
    tool("mcp__github__create_issue", ["title": "a"]),
  ])
  func otherToolsAreNotFindable(_ request: [String: JSON]) {
    #expect(!facts(promptTurn(touchCall, request)).cards[0].findable)
  }
}

@Suite struct DialogWatchChecks {
  func results(_ watch: inout DialogWatch, _ open: [Card], _ screens: [String]) -> [[Int64]] {
    screens.map { watch.check(open, screen: $0) }
  }

  func shown() throws -> String { try screenFixture("perm-open") }
  func gone() throws -> String { try screenFixture("perm-after-yes") }

  @Test func aCardWhoseDialogIsNotDrawnYetStays() throws {
    var watch = DialogWatch()
    #expect(results(&watch, [bashCard(capturedCommand)], [try gone(), try gone(), try gone()]) == [[], [], []])
  }

  @Test func anUnmatchedDialogIsNoSighting() throws {
    var watch = DialogWatch()
    let screens = [try screen("perm-open-other"), try gone(), try gone()]
    #expect(results(&watch, [bashCard(capturedCommand)], screens) == [[], [], []])
  }

  @Test func aDialogThatWasSeenHasLeftAfterTwoMisses() throws {
    var watch = DialogWatch()
    let card = bashCard(capturedCommand)
    #expect(results(&watch, [card], [try shown(), try gone(), try gone()]) == [[], [], [card.id]])
  }

  @Test func oneMissBetweenSightingsIsARedraw() throws {
    var watch = DialogWatch()
    let screens = [try shown(), try gone(), try shown(), try gone()]
    #expect(results(&watch, [bashCard(capturedCommand)], screens) == [[], [], [], []])
  }

  @Test func aClosedHooksDialogHasLeftAfterTwoMissesThoughNoCheckSawIt() throws {
    var watch = DialogWatch()
    var card = bashCard(capturedCommand)
    card.hookClosed = true
    #expect(results(&watch, [card], [try gone(), try gone()]) == [[], [card.id]])
  }

  @Test func aClosedHooksCardStaysWhileItsDialogShows() throws {
    var watch = DialogWatch()
    var card = bashCard(capturedCommand)
    card.hookClosed = true
    #expect(results(&watch, [card], [try shown(), try shown(), try shown()]) == [[], [], []])
  }

  @Test func aCardThatIsNoLongerOpenIsNotReported() throws {
    var watch = DialogWatch()
    let card = bashCard(capturedCommand)
    #expect(watch.check([card], screen: try shown()).isEmpty)
    #expect(watch.check([card], screen: try gone()).isEmpty)
    #expect(watch.check([], screen: try gone()).isEmpty)
    #expect(watch.check([card], screen: try gone()).isEmpty)
  }

  @Test func aSeenDialogThatANarrowerPaneBreaksInsideAWordStays() throws {
    var watch = DialogWatch()
    let card = bashCard(capturedCommand)
    let narrow = try otherCommandsScreen(" touch SB8002\n84.txt")
    #expect(results(&watch, [card], [try shown(), narrow, narrow]) == [[], [], []])
  }

  @Test func eachCardIsJudgedByItsOwnDialog() throws {
    var watch = DialogWatch()
    let shownCard = bashCard(capturedCommand)
    var other = bashCard("rm other.txt")
    other.id = 5
    other.hookClosed = true
    #expect(results(&watch, [shownCard, other], [try shown(), try shown()]) == [[], [5]])
  }

  @Test func anUnfindableCardIsNeverReported() throws {
    var watch = DialogWatch()
    var fetch = facts(promptTurn(touchCall, tool("WebFetch", ["url": "https://example.com"]))).cards[0]
    fetch.hookClosed = true
    #expect(results(&watch, [fetch], [try gone(), try gone(), try gone()]) == [[], [], []])
  }

  @Test func anEditDialogThatWasSeenHasLeftAfterTwoMisses() throws {
    var watch = DialogWatch()
    let card = editCard()
    let screens = try ["edit-open", "edit-after-esc", "edit-after-esc"].map(screenFixture)
    #expect(results(&watch, [card], screens) == [[], [], [card.id]])
  }

  @Test func anEditDialogWhoseCursorMovedStays() throws {
    var watch = DialogWatch()
    let screens = try ["edit-open", "edit-down", "edit-down"].map(screenFixture)
    #expect(results(&watch, [editCard()], screens) == [[], [], []])
  }

  @Test func aClosedHooksEditCardHasLeftAfterTwoMissesThoughNoCheckSawIt() throws {
    var watch = DialogWatch()
    var card = editCard()
    card.hookClosed = true
    let screens = try ["edit-after-esc", "edit-after-esc"].map(screenFixture)
    #expect(results(&watch, [card], screens) == [[], [card.id]])
  }

  /// edit-open with every line through the dialog's first dashed rule
  /// scrolled off the pane, so the title and path no longer show.
  func editWithItsTopScrolledOff() throws -> String {
    let lines = try screenFixture("edit-open").components(separatedBy: "\n")
    let open = try #require(lines.firstIndex(where: ClaudeScreen.isDashedRule))
    return lines[(open + 1)...].joined(separator: "\n")
  }

  @Test func aSeenEditDialogWhoseTopScrolledOffStaysWhileItsHookIsOpen() throws {
    var watch = DialogWatch()
    let screens = [try screenFixture("edit-open"), try editWithItsTopScrolledOff(), try editWithItsTopScrolledOff()]
    #expect(results(&watch, [editCard()], screens) == [[], [], []])
  }

  @Test func aReadCardStaysWhileItsDialogShows() throws {
    var watch = DialogWatch()
    var card = readCard()
    card.hookClosed = true
    let screens = try ["read-open", "read-open", "read-open"].map(screenFixture)
    #expect(results(&watch, [card], screens) == [[], [], []])
  }

  @Test func aDeferredCardIsNeverReported() throws {
    var watch = DialogWatch()
    var card = fruitCard()
    card.deferred = true
    let screens = [try screenFixture("q-open"), try screenFixture("q-after-esc"), try screenFixture("q-after-esc")]
    #expect(results(&watch, [card], screens) == [[], [], []])
  }

  @Test(arguments: [false, true])
  func anUnmatchedDialogResetsTheRunOfMisses(_ hookClosed: Bool) throws {
    var watch = DialogWatch()
    var card = editCard()
    card.hookClosed = hookClosed
    let gone = try screenFixture("edit-after-esc")
    let screens = [try screenFixture("edit-open"), gone, try editWithItsTopScrolledOff(), gone, gone]
    #expect(results(&watch, [card], screens) == [[], [], [], [], [card.id]])
  }

  @Test(arguments: [("perm-open", "perm-after-yes"), ("edit-open", "edit-after-esc")], [false, true])
  func aDialogThatTwoCardsMatchIsASightingForBoth(_ fixtures: (String, String), _ hookClosed: Bool) throws {
    var watch = DialogWatch()
    var first = fixtures.0 == "perm-open" ? bashCard(capturedCommand) : editCard()
    first.hookClosed = hookClosed
    let second = DialogWatchChecks.withId(first, 5)
    let shown = try screenFixture(fixtures.0)
    let gone = try screenFixture(fixtures.1)
    #expect(results(&watch, [first, second], [shown, shown, gone, gone]) == [[], [], [], [first.id, 5]])
  }

  /// Whether the card's hook closed, and whether a check saw its dialog first.
  static let hookAndSeen: [(Bool, Bool)] = [(false, false), (false, true), (true, false), (true, true)]

  /// A captured screen, or one that this suite redraws from a capture.
  func screen(_ name: String) throws -> String {
    switch name {
    case "perm-open-other": return try otherCommandsScreen()
    case "edit-open-top-scrolled-off": return try editWithItsTopScrolledOff()
    default: return try screenFixture(name)
    }
  }

  /// The card's own dialog when `seen` holds, then `rest`.
  func run(_ shown: String, seen: Bool, _ rest: [String]) throws -> [String] {
    try ((seen ? [shown] : []) + rest).map(screen)
  }

  /// Expects the card to leave after two checks of `miss` when its hook
  /// closed or a check saw its dialog, and to stay otherwise. `others` are
  /// open beside it.
  func expectLeavesAfterTwoMisses(
    _ card: Card, _ own: String, _ miss: String, _ state: (Bool, Bool), others: [Card] = [],
    sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    var watch = DialogWatch()
    var card = card
    card.hookClosed = state.0
    let screens = try run(own, seen: state.1, [miss, miss])
    let leaves = state.0 || state.1
    let expected: [[Int64]] = (state.1 ? [[]] : []) + [[], leaves ? [card.id] : []]
    #expect(results(&watch, [card] + others, screens) == expected, sourceLocation: sourceLocation)
  }

  /// Expects the card to stay through three checks of `dialog`. `others` are
  /// open beside it.
  func expectStays(
    _ card: Card, _ own: String, _ dialog: String, _ state: (Bool, Bool), others: [Card] = [],
    sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    var watch = DialogWatch()
    var card = card
    card.hookClosed = state.0
    let screens = try run(own, seen: state.1, Array(repeating: dialog, count: 3))
    #expect(
      results(&watch, [card] + others, screens) == Array(repeating: [], count: screens.count),
      sourceLocation: sourceLocation)
  }

  /// A lone card, its own dialog, and a dialog that no open card may show.
  static let unmatchedDialogs: [(Card, String, String)] = [
    (bashCard(capturedCommand), "perm-open", "perm-open-other"), (bashCard(capturedCommand), "perm-open", "edit-open"),
    (bashCard(capturedCommand), "perm-open", "q-open"), (bashCard(capturedCommand), "perm-open", "trust-open"),
    (editCard(), "edit-open", "edit-open-top-scrolled-off"), (editCard(), "edit-open", "edit-multi"),
    (editCard(), "edit-open", "read-open"), (editCard(), "edit-open", "perm-open-other"),
  ]

  @Test(arguments: unmatchedDialogs, hookAndSeen)
  func noUnmatchedDialogIsAMiss(_ shape: (Card, String, String), _ state: (Bool, Bool)) throws {
    try expectStays(shape.0, shape.1, shape.2, state)
  }

  /// A card, its own dialog, and a screen without a dialog.
  static let screensWithoutADialog: [(Card, String, String)] = [
    (bashCard(capturedCommand), "perm-open", "perm-after-yes"),
    (bashCard(capturedCommand), "perm-open", "perm-after-esc"),
    (bashCard(capturedCommand), "perm-open", "prompt-empty"), (editCard(), "edit-open", "edit-after-esc"),
    (editCard(), "edit-open", "prompt-typed"),
  ]

  @Test(arguments: screensWithoutADialog, hookAndSeen)
  func aScreenWithoutADialogIsAMiss(_ shape: (Card, String, String), _ state: (Bool, Bool)) throws {
    try expectLeavesAfterTwoMisses(shape.0, shape.1, shape.2, state)
  }

  static func withId(_ card: Card, _ id: Int64) -> Card {
    var card = card
    card.id = id
    return card
  }

  /// A card, its own dialog, another open card with id 5, and that card's dialog.
  static let otherCardsDialogs: [(Card, String, Card, String)] = [
    (bashCard(capturedCommand), "perm-open", withId(bashCard("rm other.txt"), 5), "perm-open-other"),
    (editCard(), "edit-open", withId(multiEditCard(), 5), "edit-multi"),
    (editCard(), "edit-open", withId(bashCard(capturedCommand), 5), "perm-open"),
    (bashCard(capturedCommand), "perm-open", withId(editCard(), 5), "edit-open"),
  ]

  @Test(arguments: otherCardsDialogs, hookAndSeen)
  func anotherOpenCardsDialogIsAMiss(_ shape: (Card, String, Card, String), _ state: (Bool, Bool)) throws {
    try expectLeavesAfterTwoMisses(shape.0, shape.1, shape.3, state, others: [shape.2])
  }

  /// A card, its own dialog, and another open card with id 5 whose dialog
  /// sbd doesn't watch, with that dialog.
  static let unwatchedCardsDialogs: [(Card, String, Card, String)] = [
    (bashCard(capturedCommand), "perm-open", deferred(withId(fruitCard(), 5)), "q-open"),
    (bashCard(capturedCommand), "perm-open", deferred(withId(bashCard("rm other.txt"), 5)), "perm-open-other"),
  ]

  static func deferred(_ card: Card) -> Card {
    var card = card
    card.deferred = true
    return card
  }

  @Test(arguments: unwatchedCardsDialogs, hookAndSeen)
  func aDialogThatOnlyAnUnwatchedCardMayShowIsNotAMiss(
    _ shape: (Card, String, Card, String), _ state: (Bool, Bool)
  ) throws {
    try expectStays(shape.0, shape.1, shape.3, state, others: [shape.2])
  }

  @Test(arguments: [false, true])
  func aCardsOwnDialogIsNeverAMiss(_ hookClosed: Bool) throws {
    var watch = DialogWatch()
    var card = editCard()
    card.hookClosed = hookClosed
    let screens = try ["edit-open", "edit-down", "edit-open", "edit-down"].map(screenFixture)
    #expect(results(&watch, [card], screens) == [[], [], [], []])
  }

  /// A question whose header is a word of the file that the Edit dialog shows.
  static func gammaQuestion() -> Card {
    let questions: JSON = [
      "questions": [["question": "Which letter?", "header": "gamma", "options": [["label": "a"], ["label": "b"]]]]
    ]
    return withId(facts(promptTurn(ask(questions), ask(questions, id: nil))).cards[0], 5)
  }

  @Test(arguments: [false, true])
  func aQuestionDoesNotClaimAPermissionDialogWhoseTopScrolledOff(_ hookClosed: Bool) throws {
    var watch = DialogWatch()
    var card = editCard()
    card.hookClosed = hookClosed
    let question = DialogWatchChecks.gammaQuestion()
    let scrolled = try editWithItsTopScrolledOff()
    #expect(scrolled.contains("gamma"))
    let screens = [try screenFixture("edit-open"), scrolled, scrolled, scrolled]
    #expect(results(&watch, [card, question], screens) == [[], [], [], []])
  }

  /// sbd types into no such dialog, but it still sees that the dialog shows and then leaves.
  @Test(arguments: [false, true])
  func aQuestionCardStaysUntilItsDialogWithoutATopLeaves(_ hookClosed: Bool) throws {
    var watch = DialogWatch()
    var card = questionCard("Which fruit?", header: "Fruit")
    card.hookClosed = hookClosed
    let clipped = Array(try dialog("355-question").dropFirst())
    let screens = Array(repeating: clipped.joined(separator: "\n"), count: 3) + ["", ""]

    #expect(!ClaudeScreen.shows(card, clipped))
    #expect(results(&watch, [card], screens) == [[], [], [], [], [card.id]])
  }

  @Test func aQuestionsDialogWithoutATopIsAMissForACardWhoseDialogLeft() throws {
    var watch = DialogWatch()
    var card = bashCard(capturedCommand)
    card.hookClosed = true
    let question = DialogWatchChecks.withId(questionCard("Which fruit?", header: "Fruit"), 5)
    let clipped = try dialog("355-question").dropFirst().joined(separator: "\n")
    #expect(results(&watch, [card, question], [clipped, clipped]) == [[], [card.id]])
  }

  @Test func aQuestionsOwnDialogIsAMissForAnOpenPermissionCard() throws {
    var watch = DialogWatch()
    let card = bashCard(capturedCommand)
    let question = DialogWatchChecks.withId(fruitCard(), 5)
    let screens = try ["perm-open", "q-open", "q-open"].map(screenFixture)
    #expect(results(&watch, [card, question], screens) == [[], [], [card.id]])
  }
}

/// The Write prompt of session shtw8y, whose card left the Inbox after sbd
/// restarted while the pane was too short for the dialog. Claude Code 2.1.322
/// drew the `write-restart` screens for it.
func writeRestartCard(restarted: Bool = true) throws -> Card {
  let request = Event(id: 3, session: "s1", t: 2, kind: "PermissionRequest", data: try eventFixture("write-restart"))
  var replay = SessionReplay.replaying([request], session: session())
  if restarted { replay.restarted() }
  return try #require(replay.facts.cards.first)
}

@Suite struct WriteRestartDialog {
  /// The dialog with its title scrolled off, with its path cut by the
  /// pane's width, and with both.
  static let cutDialogs = ["write-restart-tall", "write-restart-cut-path", "write-restart-narrow"]

  func results(_ watch: inout DialogWatch, _ card: Card, _ fixtures: [String]) throws -> [[Int64]] {
    try fixtures.map { watch.check([card], screen: try screenFixture($0)) }
  }

  @Test func theRestartClosesTheCardsHook() throws {
    #expect(try writeRestartCard().hookClosed)
  }

  @Test func theFullDialogShowsTheCard() throws {
    #expect(ClaudeScreen.shows(try writeRestartCard(), try dialog("write-restart")))
  }

  @Test(arguments: cutDialogs)
  func eachCutDialogIsStillADialog(_ fixture: String) throws {
    let lines = ClaudeScreen.dialog(try screenFixture(fixture))
    #expect(lines != nil)
    #expect(!ClaudeScreen.mayShow(try writeRestartCard(), lines ?? []))
  }

  @Test(arguments: cutDialogs)
  func aRestartedCardStaysThroughCutDialogs(_ fixture: String) throws {
    var watch = DialogWatch()
    let card = try writeRestartCard()
    let left = try results(&watch, card, Array(repeating: fixture, count: 4))
    #expect(left == [[], [], [], []])
    #expect(ClaudeScreen.shows(card, try dialog("write-restart")))
  }

  @Test func aRestartedCardStaysThroughEachCutDialogInTurn() throws {
    var watch = DialogWatch()
    let fixtures = WriteRestartDialog.cutDialogs + WriteRestartDialog.cutDialogs
    let left = try results(&watch, try writeRestartCard(), fixtures)
    #expect(left == Array(repeating: [], count: fixtures.count))
  }

  @Test func aRestartedCardLeavesAfterEscape() throws {
    var watch = DialogWatch()
    let fixtures = ["write-restart-after-esc", "write-restart-after-esc"]
    let left = try results(&watch, try writeRestartCard(), fixtures)
    #expect(left == [[], [3]])
  }

  @Test(arguments: cutDialogs)
  func aRestartedCardLeavesAfterEscapeThatFollowsACutDialog(_ fixture: String) throws {
    var watch = DialogWatch()
    let fixtures = [fixture, fixture, "write-restart-after-esc", "write-restart-after-esc"]
    let left = try results(&watch, try writeRestartCard(), fixtures)
    #expect(left == [[], [], [], [3]])
  }

  @Test func aSeenCardWithAnOpenHookStaysWhenThePaneNarrows() throws {
    var watch = DialogWatch()
    let card = try writeRestartCard(restarted: false)
    let fixtures = ["write-restart", "write-restart-cut-path", "write-restart-cut-path", "write-restart-narrow"]
    #expect(!card.hookClosed)
    let left = try results(&watch, card, fixtures)
    #expect(left == [[], [], [], []])
  }
}

@Suite struct TypingRefusal {
  /// A question whose question text is the command that perm-open shows.
  static func touchQuestion() -> Card {
    let questions: JSON = [
      "questions": [["question": .string(capturedCommand), "options": [["label": "a"], ["label": "b"]]]]
    ]
    return facts(promptTurn(ask(questions), ask(questions, id: nil))).cards[0]
  }

  /// A question card, a permission dialog that shows one of its marks, and that mark.
  static func questionMarksInPermissionDialogs() throws -> [(Card, [String], String)] {
    let scrolled = try #require(ClaudeScreen.dialog(try DialogWatchChecks().editWithItsTopScrolledOff()))
    return [
      (DialogWatchChecks.gammaQuestion(), try dialog("edit-open"), "gamma"),
      (DialogWatchChecks.gammaQuestion(), scrolled, "gamma"),
      (touchQuestion(), try dialog("perm-open"), capturedCommand),
    ]
  }

  @Test func aQuestionCardIsNotShownByAPermissionDialogThatHoldsItsMark() throws {
    for (card, lines, mark) in try TypingRefusal.questionMarksInPermissionDialogs() {
      try #require(card.marks.contains(mark))
      try #require(lines.contains { $0.contains(mark) })
      #expect(!ClaudeScreen.shows(card, lines))
    }
  }

  @Test func aQuestionCardIsStillShownByItsOwnDialog() throws {
    #expect(ClaudeScreen.shows(fruitCard(), try dialog("q-open")))
  }

  static func doesNotShow(_ id: Int64) -> String {
    "the terminal doesn't show card \(id)'s dialog. Answer it in the terminal"
  }

  static func scrolledOff(_ id: Int64) -> String {
    "the top of card \(id)'s dialog scrolled off the terminal, so sbd can't check which call it answers. "
      + "Make the terminal taller, or answer it there"
  }

  static func cantMatch(_ id: Int64) -> String {
    "the terminal shows a dialog that sbd can't match to card \(id), such as one whose path the pane cuts. "
      + "Widen the terminal, or answer it there"
  }

  /// Why `typingDialog` refuses the card's dialog on the screen, or nil when it returns the dialog.
  private func typingRefusal(_ card: Card, screen: String?) -> String? {
    do {
      _ = try ClaudeScreen.typingDialog(card, screen: screen)
      return nil
    } catch {
      return "\(error)"
    }
  }

  @Test func theWholeDialogIsNotRefused() throws {
    #expect(typingRefusal(try writeRestartCard(), screen: try screenFixture("write-restart")) == nil)
  }

  @Test(arguments: ["write-restart-tall", "write-restart-narrow"])
  func aDialogWhoseTopScrolledOffIsRefusedAsScrolledOff(_ fixture: String) throws {
    let card = try writeRestartCard()

    let refusal = typingRefusal(card, screen: try screenFixture(fixture))

    #expect(refusal == TypingRefusal.scrolledOff(card.id))
  }

  @Test func aDialogWhosePathThePaneCutsIsRefusedAsUnmatched() throws {
    let card = try writeRestartCard()

    let refusal = typingRefusal(card, screen: try screenFixture("write-restart-cut-path"))

    #expect(refusal == TypingRefusal.cantMatch(card.id))
  }

  @Test(arguments: ["write-restart-after-esc", nil] as [String?])
  func aScreenWithoutTheDialogIsRefusedAsNotShown(_ fixture: String?) throws {
    let card = try writeRestartCard()

    let refusal = typingRefusal(card, screen: try fixture.map(screenFixture))

    #expect(refusal == TypingRefusal.doesNotShow(card.id))
  }

  @Test func eachCauseGetsItsOwnRefusal() throws {
    let card = try writeRestartCard()
    let fixtures = ["write-restart-after-esc", "write-restart-tall", "write-restart-cut-path"]

    let refusals = try fixtures.map { try #require(typingRefusal(card, screen: try screenFixture($0))) }

    #expect(Set(refusals).count == fixtures.count)
  }

  @Test func anEditDialogWhoseTopScrolledOffIsRefusedAsScrolledOff() throws {
    let card = editCard()

    let refusal = typingRefusal(card, screen: try DialogWatchChecks().editWithItsTopScrolledOff())

    #expect(refusal == TypingRefusal.scrolledOff(card.id))
  }

  /// Each cut leaves the question's text on the screen.
  @Test(arguments: 1...3)
  func aQuestionDialogWhoseTopScrolledOffIsRefusedAsScrolledOff(_ cut: Int) throws {
    let card = questionCard("Which fruit?", header: "Fruit")
    let lines = try dialog("355-question").dropFirst(cut)
    try #require(lines.contains { $0.contains("Which fruit?") })

    let refusal = typingRefusal(card, screen: lines.joined(separator: "\n"))

    #expect(refusal == TypingRefusal.scrolledOff(card.id))
  }

  @Test(arguments: [" rm other.txt", " touch SB8002\n84.txt"])
  func anotherCommandsWholeDialogIsRefusedAsUnmatched(_ lines: String) throws {
    let card = bashCard(capturedCommand)

    let refusal = typingRefusal(card, screen: try otherCommandsScreen(lines))

    #expect(refusal == TypingRefusal.cantMatch(card.id))
  }

  @Test func aQuestionCardIsRefusedOnAPermissionDialogThatHoldsItsMark() throws {
    let card = DialogWatchChecks.gammaQuestion()

    let refusal = typingRefusal(card, screen: try screenFixture("edit-open"))

    #expect(refusal == TypingRefusal.cantMatch(card.id))
  }

  /// A card and a screen, captured or redrawn by `DialogWatchChecks.screen`.
  static let shapes: [(Card, String)] = [
    (bashCard(capturedCommand), "perm-open"), (bashCard(capturedCommand), "perm-open-other"),
    (bashCard(capturedCommand), "edit-open"), (bashCard(capturedCommand), "perm-after-yes"),
    (bashCard("rm other.txt"), "perm-open-other"), (editCard(), "edit-open"), (editCard(), "edit-down"),
    (editCard(), "edit-open-top-scrolled-off"), (editCard(), "edit-multi"), (editCard(), "edit-after-esc"),
    (createCard(), "write-open"), (readCard(), "read-open"), (fruitCard(), "q-open"), (fruitCard(), "perm-open"),
    (DialogWatchChecks.gammaQuestion(), "edit-open"), (DialogWatchChecks.gammaQuestion(), "edit-open-top-scrolled-off"),
    (TypingRefusal.touchQuestion(), "perm-open"),
  ]

  /// sbd types only when `typingDialog` returns a dialog, and `shows` is the typing guard.
  @Test(arguments: shapes)
  func theRefusalIsNilExactlyWhenTheDialogShowsTheCard(_ shape: (Card, String)) throws {
    let screen = try DialogWatchChecks().screen(shape.1)
    let shown = ClaudeScreen.dialog(screen).map { ClaudeScreen.shows(shape.0, $0) } ?? false

    let refusal = typingRefusal(shape.0, screen: screen)

    #expect((refusal == nil) == shown)
  }
}

@Suite struct FileCardCwd {
  @Test(arguments: [capturedCwd, nil] as [String?])
  func aCardKeepsItsRequestsCwd(_ cwd: String?) {
    #expect(editCard(cwd: cwd).cwd == cwd)
  }
}

/// Edit, Write, and Read dialogs from Claude Code 2.1.322.
@Suite struct FileDialogShows {
  @Test(arguments: [
    (editCard(), "edit-open"), (editCard(replaceAll: true), "edit-open"), (editCard(replaceAll: false), "edit-open"),
    (editCard(), "edit-down"), (multiEditCard(), "edit-multi"), (createCard(), "write-open"),
    (writeCard("\(capturedCwd)/sub/new.txt", "one\ntwo\n"), "write-open"), (overwriteCard(), "write-overwrite"),
    (writeCard(capturedNotes, "alpha\nBETA\ngamma\ndelta\n"), "write-overwrite"), (readCard(), "read-open"),
  ])
  func aFileDialogShowsItsCard(_ card: Card, _ fixture: String) throws {
    #expect(ClaudeScreen.shows(card, try dialog(fixture)))
  }

  @Test(arguments: [
    "\(capturedCwd)/other.txt", "\(capturedCwd)/notes.txt.bak", "\(capturedCwd)/sub/notes.txt",
    "/private/tmp/sbt.Cap173/notes.txt", "/tmp/notes.txt",
  ])
  func anEditOfAnotherFileIsNotShown(_ path: String) throws {
    #expect(!ClaudeScreen.shows(editCard(path), try dialog("edit-open")))
  }

  @Test(arguments: [" other.txt", " notes.txt.bak", " sub/notes.txt", " /tmp/notes.txt"])
  func aDialogThatNamesAnotherFileIsNotShown(_ path: String) throws {
    #expect(!ClaudeScreen.shows(editCard(), try redrawnDialog("edit-open", " notes.txt", [path])))
  }

  @Test(arguments: [capturedCwd, nil] as [String?])
  func anAbsolutePathOnTheScreenIsComparedAsIs(_ cwd: String?) throws {
    let lines = try redrawnDialog("edit-open", " notes.txt", [" \(capturedNotes)"])
    #expect(ClaudeScreen.shows(editCard(cwd: cwd), lines))
  }

  @Test func aRelativePathWithoutACwdIsNotShown() throws {
    #expect(!ClaudeScreen.shows(editCard(cwd: nil), try dialog("edit-open")))
  }

  @Test func aRelativePathResolvesAgainstTheCardsCwd() throws {
    #expect(!ClaudeScreen.shows(editCard(cwd: "/private/tmp/sbt.Cap173/other"), try dialog("edit-open")))
  }

  @Test(arguments: [
    ("/a/b/../c", "/a/c"), ("/a/./b/", "/a/b"), ("/a/../../../b", "/b"), ("//a//b", "/a/b"), ("/..", "/"),
  ])
  func aPathResolvesItsDotsAsPOSIXDoes(_ path: String, _ resolved: String) {
    #expect(FileCall.normalized(path) == resolved)
  }

  /// More `..` steps than the cwd has folders stop at the root.
  @Test func aRelativePathThatClimbsPastTheRootStopsThere() throws {
    let outside = "/Users/someone/sbcap173.txt"
    #expect(
      ClaudeScreen.shows(editCard(outside, old: "TWO", new: "2", cwd: "/private/tmp"), try dialog("edit-outside")))
  }

  /// A path wider than the pane wraps onto a second row.
  @Test func aWrappedPathShowsItsCard() {
    let dialog = [
      "────────────", " Edit file", " sub/a-long-folder-na", " me/notes.txt", "╌╌╌╌╌╌╌╌╌╌╌╌", " 1  alpha", " 2 -beta",
      " 2 +BETA",
      "╌╌╌╌╌╌╌╌╌╌╌╌", " Do you want to make this edit to notes.txt?", " ❯ 1. Yes", "   3. No", " Esc to cancel",
    ]
    #expect(ClaudeScreen.shows(editCard("\(capturedCwd)/sub/a-long-folder-name/notes.txt"), dialog))
    #expect(!ClaudeScreen.shows(editCard("\(capturedCwd)/sub/a-long-folder-na/notes.txt"), dialog))
  }

  /// Claude Code shows a file outside the cwd as a path that climbs out of it.
  @Test func anEditOutsideTheCwdShowsItsCard() throws {
    let outside = "/Users/someone/sbcap173.txt"
    #expect(ClaudeScreen.shows(editCard(outside, old: "TWO", new: "2"), try dialog("edit-outside")))
    #expect(
      !ClaudeScreen.shows(
        editCard(outside, old: "TWO", new: "2", cwd: "/private/tmp/sbt.Cap173/work/sub"),
        try dialog("edit-outside")))
    #expect(
      !ClaudeScreen.shows(editCard("/Users/other/sbcap173.txt", old: "TWO", new: "2"), try dialog("edit-outside")))
  }

  @Test(arguments: ["Beta", "BETAX", "BET"])
  func anotherEditOfTheSameFileIsNotShown(_ new: String) throws {
    #expect(!ClaudeScreen.shows(editCard(new: new), try dialog("edit-open")))
  }

  @Test func theReversedEditIsNotShown() throws {
    #expect(!ClaudeScreen.shows(editCard(old: "BETA", new: "beta"), try dialog("edit-open")))
  }

  /// Each string is on the dialog's screen, but not as the change.
  @Test(arguments: [("alpha", "ALPHA"), ("gamma", "GAMMA"), ("gamma", "BETA"), ("alpha", "BETA")])
  func anEditWhoseOldStringIsOnlyInTheContextIsNotShown(_ old: String, _ new: String) throws {
    #expect(!ClaudeScreen.shows(editCard(old: old, new: new), try dialog("edit-open")))
  }

  /// notes.txt holds beta, beta, and gamma, and the second beta becomes BETA.
  @Test func anEditOfALaterOccurrenceShowsItsCard() throws {
    #expect(ClaudeScreen.shows(editCard(), try redrawnDialog("edit-open", " 1  alpha", [" 1  beta"])))
  }

  /// A file's name can be a row of the characters that draw the dialog's top rule.
  @Test func anEditOfAFileNamedLikeARuleShowsItsCard() throws {
    let name = String(repeating: "─", count: 10)
    let lines = try redrawnDialog("edit-open", " notes.txt", [" \(name)"])

    #expect(ClaudeScreen.shows(editCard("\(capturedCwd)/\(name)"), lines))
    #expect(!ClaudeScreen.shows(editCard(), lines))
  }

  @Test(arguments: [
    ([solidRule, " Edit file", " notes.txt"], ["Edit file", "notes.txt"]),
    (["", solidRule, "", " Read file", ""], ["Read file"]),
    ([solidRule, solidRule, " Edit file", "", " notes.txt"], ["Edit file", "notes.txt"]),
    ([solidRule, " Edit file", " \(solidRule)"], ["Edit file", solidRule]),
    ([solidRule, " Edit file", "", solidRule, " notes.txt"], ["Edit file", solidRule, "notes.txt"]),
  ])
  func aDashedBlocksHeadDropsOnlyTheLeadingRuleAndBlankRows(_ above: [String], _ head: [String]) {
    let dashes = String(repeating: "╌", count: 12)

    #expect(ClaudeScreen.dashedBlock(above + [dashes, " 1  alpha", dashes])?.head == head)
  }

  /// The capture ends a blank line's row at its line number.
  @Test(arguments: [" 1  alpha", " 3  gamma"])
  func aBlankFileLineShowsTheCard(_ line: String) throws {
    let blank = String(line.prefix(2))
    #expect(ClaudeScreen.shows(editCard(), try redrawnDialog("edit-open", line, [blank])))
  }

  @Test(arguments: [60, 74, 76])
  func aWrappedRowMustHoldTheWholeNewString(_ words: Int) throws {
    #expect(!ClaudeScreen.shows(multiEditCard(words: words), try dialog("edit-multi")))
  }

  /// notes.txt holds beta, alpha, and beta, and both betas become BETA.
  func replaceAllDialog() throws -> [String] {
    try redrawnDialog(
      "edit-open",
      [
        (" 1  alpha", [" 1 -beta", " 1 +BETA", " 2  alpha"]), (" 2 -beta", [" 3 -beta"]), (" 2 +BETA", [" 3 +BETA"]),
        (" 3  gamma", []),
      ])
  }

  @Test func aReplaceAllEditShowsItsCard() throws {
    #expect(ClaudeScreen.shows(editCard(replaceAll: true), try replaceAllDialog()))
  }

  @Test(arguments: [nil, false] as [Bool?])
  func anEditOfOneOccurrenceIsNotShownByAReplaceAllDialog(_ replaceAll: Bool?) throws {
    #expect(!ClaudeScreen.shows(editCard(replaceAll: replaceAll), try replaceAllDialog()))
  }

  @Test func aReplaceAllEditThatChangesMoreThanTheDialogShowsIsNotShown() throws {
    #expect(!ClaudeScreen.shows(editCard(old: "a", new: "A", replaceAll: true), try dialog("edit-open")))
  }

  @Test(arguments: ["one\ntwo\nthree", "one", "two\none"])
  func aWriteOfOtherContentIsNotShown(_ content: String) throws {
    #expect(!ClaudeScreen.shows(writeCard("\(capturedCwd)/sub/new.txt", content), try dialog("write-open")))
  }

  /// The question line names only new.txt, and the path line names sub/new.txt.
  @Test(arguments: ["\(capturedCwd)/new.txt", "\(capturedCwd)/sub/other.txt", "/tmp/sub/new.txt"])
  func aWriteOfAnotherFileIsNotShown(_ path: String) throws {
    #expect(!ClaudeScreen.shows(writeCard(path, "one\ntwo"), try dialog("write-open")))
  }

  @Test(arguments: ["alpha\nbeta\ngamma", "alpha\nBETA\ngamma", "alpha\nBETA\ngamma\ndelta\nepsilon"])
  func anOverwriteWithOtherContentIsNotShown(_ content: String) throws {
    #expect(!ClaudeScreen.shows(writeCard(capturedNotes, content), try dialog("write-overwrite")))
  }

  /// The dialog's title and path scrolled off the screen.
  @Test(arguments: [1, 38])
  func aDialogTallerThanThePaneIsNotShown(_ first: Int) throws {
    #expect(!ClaudeScreen.shows(longWriteCard(from: first), try dialog("write-long")))
  }

  @Test func aReadWithoutACwdOfAnAbsolutePathIsShown() throws {
    #expect(ClaudeScreen.shows(readCard(cwd: nil), try dialog("read-open")))
  }

  @Test(arguments: ["/etc/hosts.bak", "/etc/host", "/etc", "hosts"])
  func aReadOfAnotherFileIsNotShown(_ path: String) throws {
    #expect(!ClaudeScreen.shows(readCard(path), try dialog("read-open")))
  }

  @Test func aReadDialogThatNamesASecondFileIsNotShown() throws {
    let lines = try redrawnDialog("read-open", " Read(/etc/hosts)", [" Read(/etc/hosts)", " Read(/etc/passwd)"])
    #expect(!ClaudeScreen.shows(readCard(), lines))
  }

  @Test(arguments: [["offset": 10], ["limit": 5], ["offset": 1, "limit": 5]] as [[String: JSON]])
  func aReadOfPartOfAFileIsNotShown(_ part: [String: JSON]) throws {
    #expect(!ClaudeScreen.shows(readCard("/etc/hosts", part), try dialog("read-open")))
  }

  /// Each card's content would match the dialog's rows, so only the title
  /// tells the tools apart. A Bash card's command equals the words between
  /// the dashed rules.
  @Test(arguments: [
    (writeCard(capturedNotes, "alpha\nBETA\ngamma"), "edit-open"),
    (editCard(old: "beta\ngamma", new: "BETA\ngamma\ndelta"), "write-overwrite"),
    (readCard(capturedNotes), "edit-open"), (editCard(), "perm-open"), (createCard(), "perm-open"),
    (readCard(), "perm-open"), (bashCard("1 alpha 2 -beta 2 +BETA 3 gamma"), "edit-open"),
    (bashCard("1 one 2 two"), "write-open"), (bashCard("Read(/etc/hosts)"), "read-open"),
  ])
  func aCardIsNotShownByAnotherToolsDialog(_ card: Card, _ fixture: String) throws {
    #expect(!ClaudeScreen.shows(card, try dialog(fixture)))
  }

  @Test(arguments: [
    (bashCard("1 alpha 2 -beta 2 +BETA 3 gamma"), "edit-open"), (bashCard("1 one 2 two"), "write-open"),
    (bashCard("Read(/etc/hosts)"), "read-open"),
  ])
  func aBashCardMayNotShowAFileDialog(_ card: Card, _ fixture: String) throws {
    #expect(!ClaudeScreen.mayShow(card, try dialog(fixture)))
  }

  @Test func aFileCardIsNotShownByAQuestionDialog() throws {
    #expect(!ClaudeScreen.shows(editCard(), try dialog("q-open")))
  }

  /// Rows that hold the captured content once white space is removed, but
  /// don't fit the gutter shape.
  static let misdrawnRows: [(String, String, [String], Card)] = [
    ("edit-open", " 2 +BETA", [" 2 +BE", "TA"], editCard()), ("edit-open", " 3  gamma", ["gamma"], editCard()),
    ("edit-open", " 3  gamma", [" 3 gamma"], editCard()), ("write-open", "  2 two", ["two"], createCard()),
    ("write-overwrite", "  4 +delta", ["delta"], overwriteCard()),
  ]

  @Test(arguments: misdrawnRows)
  func aRowOutsideTheGutterShapeIsNotShown(_ fixture: String, _ line: String, _ rows: [String], _ card: Card) throws {
    #expect(!ClaudeScreen.shows(card, try redrawnDialog(fixture, line, rows)))
  }

  /// The redraw keeps the rows, so the screen still shows the card.
  @Test(arguments: [
    ("edit-open", " 3  gamma", editCard()), ("write-open", "  2 two", createCard()),
    ("write-overwrite", "  4 +delta", overwriteCard()),
  ])
  func aRedrawThatKeepsTheRowShowsTheCard(_ fixture: String, _ line: String, _ card: Card) throws {
    #expect(ClaudeScreen.shows(card, try redrawnDialog(fixture, line, [line])))
  }

  static let parityCards: [Card] = [
    editCard(), editCard(replaceAll: true), editCard(new: "Beta"), editCard(old: "gamma", new: "BETA"),
    editCard(cwd: nil), multiEditCard(), multiEditCard(words: 60), createCard(), writeCard(capturedNotes, "one\ntwo"),
    overwriteCard(), longWriteCard(), readCard(), readCard(cwd: nil), readCard("/etc/hosts.bak"),
  ]

  @Test(
    arguments: try parityCards + [writeRestartCard()],
    [
      "edit-open", "edit-down", "edit-multi", "write-open", "write-overwrite", "write-long", "read-open", "perm-open",
      "write-restart", "write-restart-tall", "write-restart-cut-path", "write-restart-narrow",
    ])
  func aFileCardMayShowExactlyTheDialogsThatShowIt(_ card: Card, _ fixture: String) throws {
    let lines = try dialog(fixture)
    #expect(ClaudeScreen.mayShow(card, lines) == ClaudeScreen.shows(card, lines))
  }

  @Test(arguments: misdrawnRows)
  func aFileCardMayNotShowARowOutsideTheGutterShape(
    _ fixture: String, _ line: String, _ rows: [String], _ card: Card
  ) throws {
    #expect(!ClaudeScreen.mayShow(card, try redrawnDialog(fixture, line, rows)))
  }
}

@Suite struct FileCardMarks {
  @Test(arguments: [
    tool("Edit", ["file_path": "/tmp/a", "old_string": "a", "new_string": "b"]),
    tool("Edit", ["file_path": "/tmp/a", "old_string": "a", "new_string": "b", "replace_all": true]),
    tool("Write", ["file_path": "/tmp/a", "content": "a"]), tool("Read", ["file_path": "/etc/hosts"]),
  ])
  func aFileToolCardIsFindable(_ request: [String: JSON]) {
    #expect(facts(promptTurn(touchCall, request)).cards[0].findable)
  }

  @Test(arguments: [
    tool("Edit", ["old_string": "a", "new_string": "b"]), tool("Edit", ["file_path": "/tmp/a", "new_string": "b"]),
    tool("Edit", ["file_path": "/tmp/a", "old_string": "a", "new_string": 1]),
    tool("Write", ["file_path": "/tmp/a"]), tool("Write", ["content": "a"]), tool("Read", [:]),
    tool("Read", ["file_path": "/etc/hosts", "offset": 10]), tool("Read", ["file_path": "/etc/hosts", "limit": 5]),
  ])
  func aFileToolCardWithoutWhatTheMatchNeedsIsNotFindable(_ request: [String: JSON]) {
    #expect(!facts(promptTurn(touchCall, request)).cards[0].findable)
  }

  @Test(arguments: [("beta", "beta "), ("a b", "a  b"), ("x", "x"), ("a\nb", "a b"), ("a\tb", "ab")])
  func anEditWhoseStringsDifferOnlyInWhiteSpaceIsNotFindable(_ old: String, _ new: String) {
    #expect(!editCard(old: old, new: new).findable)
  }
}

/// The folder that the trust dialog in trust-open.txt names. Claude Code
/// 2.1.322 drew it for a chat folder, and the fixture writes the user's home
/// as /Users/me.
let capturedTrustFolder = "/Users/me/.sb/chats/g4rvrf"

/// The path line of the captured trust dialog, as `redrawnDialog` names it.
let capturedTrustLine = " \(capturedTrustFolder)"

/// The folder that held the sessions of the 2.1.351 and 2.1.355 captures.
let capturedScratch = "/private/tmp/claude-501/s/786357863488/scratchpad"
private let capturedPlain = "\(capturedScratch)/cap/plain"
private let capturedWorktree = "\(capturedScratch)/cap/wt"
private let capturedRepo = "\(capturedScratch)/cap/repo"

private let trustFolderLabel = "Yes, I trust this folder"
private let trustBothLabel = "Yes, I trust this folder and its repository"
private let trustRepositoryLabel = "Yes, I trust this repository"
private let trustHomeLabel = "Yes, I trust this repository and my home folder"

/// A captured trust dialog, what it names, and its Yes item.
struct TrustScreen: Sendable {
  var fixture: String
  var folder: String
  var repository: String?
  var yes: String
  /// Whether the pane wraps a path. sbd reads no wrapped path.
  var wrapped = false

  var dialog: TrustDialog {
    if wrapped { return unreadTrust }
    return TrustDialog(
      folder: folder, repository: repository.map(TrustDialog.Repository.named) ?? TrustDialog.Repository.none)
  }
}

/// What sbd reads from a trust dialog whose folder it can't read.
private let unreadTrust = TrustDialog(folder: nil, repository: .unnamed)

private let trustScreens: [TrustScreen] = [
  TrustScreen(
    fixture: "trust-351-worktree", folder: capturedWorktree, repository: capturedRepo, yes: trustBothLabel),
  TrustScreen(
    fixture: "trust-351-worktree-50", folder: capturedWorktree, repository: capturedRepo, yes: trustBothLabel,
    wrapped: true),
  TrustScreen(
    fixture: "trust-351-worktree-narrow", folder: capturedWorktree, repository: capturedRepo, yes: trustFolderLabel,
    wrapped: true),
  TrustScreen(fixture: "trust-351-plain", folder: capturedPlain, yes: trustFolderLabel),
  TrustScreen(fixture: "trust-355-plain", folder: capturedPlain, yes: trustFolderLabel),
  TrustScreen(
    fixture: "trust-355-worktree", folder: capturedWorktree, repository: capturedRepo, yes: trustRepositoryLabel),
  TrustScreen(
    fixture: "trust-355-worktree-narrow", folder: capturedWorktree, repository: capturedRepo,
    yes: trustRepositoryLabel, wrapped: true),
  TrustScreen(
    fixture: "trust-355-subfolder", folder: capturedRepo, repository: capturedRepo, yes: trustRepositoryLabel),
]

private let olderTrustScreen = TrustScreen(
  fixture: "trust-open", folder: capturedTrustFolder, yes: trustFolderLabel)

/// A captured trust dialog with one line redrawn, so that it mentions a repository that sbd can't read. The folder
/// is nil when sbd can't read it either.
struct UnnamedRepository: Sendable {
  var fixture: String
  var folder: String?
  var line: String
  var rows: [String]

  func dialog() throws -> [String] { try redrawnDialog(fixture, line, rows) }
}

private let unreadPaths: [UnnamedRepository] = [
  [""], [" ~/dev/repo"], [" cap/repo"], [" the folder above it"], [" │ \(capturedRepo)"],
  [" │ /private/tmp/sbrev/cap/My Projects/a/long/big", " │ repo"], [" /private/tmp/sbrev/cap/My", " Projects"],
  [" \(capturedRepo)", " Saying no"],
].map {
  UnnamedRepository(fixture: "trust-351-worktree", folder: capturedWorktree, line: " \(capturedRepo)", rows: $0)
}

private let rewordedParagraphs: [UnnamedRepository] = [
  UnnamedRepository(
    fixture: "trust-351-worktree", folder: capturedWorktree,
    line: " Saying yes trusts that whole repository, including anything added there later, and its settings can run "
      + "commands.",
    rows: [" Yes covers that whole repository, including anything added there later."]),
  UnnamedRepository(
    fixture: "trust-355-plain", folder: nil, line: " Files here can run code without asking. Learn more",
    rows: [" Saying yes also trusts the repository that holds this folder."]),
]

private let mentionsOnlyInYes: [UnnamedRepository] = [
  UnnamedRepository(
    fixture: "trust-351-plain", folder: capturedPlain, line: "   \(trustFolderLabel)", rows: ["   \(trustBothLabel)"]),
  UnnamedRepository(
    fixture: "trust-355-plain", folder: capturedPlain, line: "   \(trustFolderLabel)",
    rows: ["   \(trustRepositoryLabel)"]),
  UnnamedRepository(
    fixture: "trust-open", folder: capturedTrustFolder, line: "   \(trustFolderLabel)",
    rows: ["   \(trustBothLabel)"]),
]

/// Rows under the title "Trust this repository?" that are not one whole path, or one and "Opened from" with one. sbd
/// then reads no folder either. A wrapped path can hide a space at the end of a row, and its next row can start
/// with "Opened from".
private let unreadRepositoryRows: [UnnamedRepository] = [
  [" ~/dev/repo"], [" ~/dev/repo", " Opened from \(capturedWorktree)"],
  [" \(capturedRepo)", " Opened from ~/dev/tree"], [" \(capturedRepo)", " Opened from"],
  [" \(capturedRepo)", " Opened from archive"], [" \(capturedRepo)", " Opened from/archive"],
  [" \(capturedRepo)", " \(capturedWorktree)"], [" \(capturedRepo)", " Opened from \(capturedWorktree)", " /w/more"],
  [" │ \(capturedRepo)"], [" │ \(capturedRepo)", " │ Opened from \(capturedWorktree)"],
  [" │ \(capturedRepo)", " │ Opened from", " │ \(capturedWorktree)"],
  [" │ /private/tmp/sbrev/cap/My Projects/a/long/big", " │ repo"],
  [" │ /private/tmp/sbrev/cap/M\u{FD} Projects/a/long/big", " │ repo"],
  [" │ /private/tmp/sbrev/cap/My Projects/a/long/big", " │ Opened from archive"],
  [" │ /Users/me/", " │ Opened from/repo"],
].map { UnnamedRepository(fixture: "trust-355-subfolder", folder: nil, line: " \(capturedRepo)", rows: $0) }

/// The title that 2.1.355 draws when the repository is the home folder, on one row and wrapped.
private let homeRepositories: [UnnamedRepository] = [
  [" Trust this repository and your home folder?"], [" Trust this repository and your home", " folder?"],
].map {
  UnnamedRepository(
    fixture: "trust-355-worktree", folder: capturedWorktree, line: " Trust this repository?", rows: $0)
}

private let unnamedRepositories =
  unreadPaths + rewordedParagraphs + mentionsOnlyInYes + unreadRepositoryRows + homeRepositories

/// One row of a captured trust dialog that holds a whole path, and what the dialog names.
struct PathRow: Sendable {
  enum Names: Sendable { case folder, repository, both }

  var fixture: String
  var line: String
  var folder: String
  var repository: String?
  var names: Names
  /// Whether the row is the repository of 2.1.351's later paragraph, which leaves the folder readable.
  var later = false

  /// The dialog with `end` drawn after the row's path.
  func dialog(_ end: String) throws -> [String] { try redrawnDialog(fixture, line, [line + end]) }

  /// The folder and the repository when the row's path ends in `end`.
  func named(_ end: String) -> (folder: String, repository: String?) {
    (names == .repository ? folder : folder + end, names == .folder ? repository : repository.map { $0 + end })
  }
}

private let pathRows: [PathRow] = [
  PathRow(fixture: "trust-open", line: capturedTrustLine, folder: capturedTrustFolder, names: .folder),
  PathRow(fixture: "trust-351-plain", line: " \(capturedPlain)", folder: capturedPlain, names: .folder),
  PathRow(fixture: "trust-355-plain", line: " \(capturedPlain)", folder: capturedPlain, names: .folder),
  PathRow(
    fixture: "trust-351-worktree", line: " \(capturedWorktree)", folder: capturedWorktree, repository: capturedRepo,
    names: .folder),
  PathRow(
    fixture: "trust-351-worktree", line: " \(capturedRepo)", folder: capturedWorktree, repository: capturedRepo,
    names: .repository, later: true),
  PathRow(
    fixture: "trust-355-worktree", line: " \(capturedRepo)", folder: capturedWorktree, repository: capturedRepo,
    names: .repository),
  PathRow(
    fixture: "trust-355-worktree", line: " Opened from \(capturedWorktree)", folder: capturedWorktree,
    repository: capturedRepo, names: .folder),
  PathRow(
    fixture: "trust-355-subfolder", line: " \(capturedRepo)", folder: capturedRepo, repository: capturedRepo,
    names: .both),
]

/// A way to cut a trust dialog's top rows off, as a short pane does.
enum TrustCut: CaseIterable, Sendable {
  case rule, title, aboveTheMenu, aboveYes, aboveTheFooter

  func rows(_ dialog: [String]) throws -> [String] {
    let start: Int? =
      switch self {
      case .rule: 1
      case .title: 2
      case .aboveTheMenu: dialog.firstIndex { $0.contains("No, exit") }
      case .aboveYes: dialog.firstIndex { $0.contains("Yes, I trust") }
      case .aboveTheFooter: dialog.count - 1
      }
    return Array(dialog.dropFirst(try #require(start)))
  }
}

/// A captured dialog without its blank rows, as claude draws it in a short pane.
private func shortDialog(_ fixture: String, _ rows: [(String, [String])] = []) throws -> [String] {
  try redrawnDialog(fixture, rows).filter { !$0.allSatisfy(\.isWhitespace) }
}

@Suite struct ClaudeScreenTrust {
  @Test(arguments: trustScreens + [olderTrustScreen])
  func readsTheFolderAndTheRepository(_ screen: TrustScreen) throws {
    #expect(ClaudeScreen.trustDialog(try dialog(screen.fixture)) == screen.dialog)
  }

  @Test(arguments: trustScreens + [olderTrustScreen])
  func showsTheCardWithTheSameFolderAndRepositoryUnlessAPathWraps(_ screen: TrustScreen) throws {
    let lines = try dialog(screen.fixture)
    let card = trustCard(screen.folder, repository: screen.repository)

    #expect(ClaudeScreen.shows(card, lines) == !screen.wrapped)
    #expect(ClaudeScreen.mayShow(card, lines) == !screen.wrapped)
  }

  /// Yes would trust something that the card does not say.
  @Test(arguments: trustScreens + [olderTrustScreen])
  func showsNoCardWithAnotherFolderOrRepository(_ screen: TrustScreen) throws {
    let lines = try dialog(screen.fixture)
    let repositories = [nil, "", capturedRepo, "\(capturedRepo)/", "\(capturedScratch)/cap", "/w/other"]
    let others =
      repositories.filter { $0 != screen.repository }.map { trustCard(screen.folder, repository: $0) }
      + [trustCard("/w/other", repository: screen.repository)]

    for card in others {
      #expect(!ClaudeScreen.shows(card, lines), "\(card.summary) \(card.input)")
      #expect(!ClaudeScreen.mayShow(card, lines), "\(card.summary) \(card.input)")
    }
  }

  @Test(arguments: unnamedRepositories)
  func aRepositoryThatCannotBeReadIsUnnamed(_ screen: UnnamedRepository) throws {
    let expected = TrustDialog(folder: screen.folder, repository: .unnamed)

    #expect(ClaudeScreen.trustDialog(try screen.dialog()) == expected)
  }

  /// A card for an unnamed repository does not match either, because two unread repositories can differ. The card
  /// of a dialog without a readable folder names the session's folder.
  @Test(arguments: unnamedRepositories, [nil, "", capturedRepo, "~/dev/repo"])
  func anUnnamedRepositoryShowsNoCard(_ screen: UnnamedRepository, _ repository: String?) throws {
    let lines = try screen.dialog()
    let card = trustCard(screen.folder ?? capturedWorktree, repository: repository)

    #expect(!ClaudeScreen.shows(card, lines))
    #expect(!ClaudeScreen.mayShow(card, lines))
  }

  @Test(arguments: [TrustDialog.Repository.none, .named(capturedRepo), .unnamed])
  func aDialogWithoutAFolderNamesNoRepository(_ repository: TrustDialog.Repository) {
    #expect(TrustDialog(folder: nil, repository: repository) == unreadTrust)
  }

  @Test(arguments: [
    ("trust-351-plain", capturedPlain), ("trust-355-plain", capturedPlain), ("trust-open", capturedTrustFolder),
  ])
  func aFolderNamedRepositoryIsNoMentionOfOne(_ fixture: String, _ captured: String) throws {
    let folder = "/Users/me/dev/repository"
    let lines = try redrawnDialog(fixture, " \(captured)", [" \(folder)"])

    #expect(ClaudeScreen.trustDialog(lines) == TrustDialog(folder: folder, repository: .none))
    #expect(ClaudeScreen.shows(trustCard(folder), lines))
  }

  /// The login shell's lines above the dialog are not conversation lines, so
  /// the dialog starts at its own rule.
  @Test func theTrustDialogStartsAtItsRuleBelowTheShellsLines() throws {
    let lines = try dialog("trust-open")

    #expect(lines.first.map(ClaudeScreen.isRule) == true)
    #expect(lines.dropFirst().first == " Accessing workspace:")
    #expect(!lines.contains { $0.contains("Mencken") || $0.contains("(oo)") })
  }

  /// A wrapped path can hide a space at the end of a row, so sbd reads a folder only from one whole row. The last
  /// two rows wrap at a space before words that also start the text below the folder.
  @Test(arguments: [
    [" /Users/me/.sb/cha", " ts/g4rvrf"], [" /Users/me/", " .sb/chats/", " g4rvrf"],
    [" /Users/me/.sb/chats/g4rvr", "f"],
    [" │ /Users/me/.sb/cha", " │ ts/g4rvrf"], [" │ \(capturedTrustFolder)"],
    [" \(capturedTrustFolder)", " Quick safety check: mine"], [" \(capturedTrustFolder)", " Files here can run code"],
    [" \(capturedTrustFolder)", " Files here can run code", " Quick safety check: mine"],
  ])
  func aFolderThatIsNotOneWholeRowIsUnread(_ rows: [String]) throws {
    for lines in [
      try redrawnDialog("trust-open", capturedTrustLine, rows),
      try shortDialog("trust-open", [(capturedTrustLine, rows)]),
    ] {
      #expect(ClaudeScreen.trustDialog(lines) == unreadTrust)
      #expect(!ClaudeScreen.shows(trustCard(capturedTrustFolder), lines))
    }
  }

  /// In a short pane, 2.1.351 names the repository that holds the home folder without the word "repository", and a
  /// narrow pane shortens Yes to the folder's label.
  @Test func theCompactLabelOfARepositoryIsUnnamed() throws {
    let lines = try dialog("trust-351-home-compact")
    try #require(lines.contains(" Trust repo and home folder:"))
    try #require(lines.contains("   \(trustFolderLabel)"))

    #expect(
      ClaudeScreen.trustDialog(lines) == TrustDialog(folder: "/private/tmp/claude-501/h/p", repository: .unnamed))
    #expect(!ClaudeScreen.shows(trustCard("/private/tmp/claude-501/h/p"), lines))
  }

  /// The repository's path can end in the link's words, or hold the whole sentence that ends a folder-only dialog.
  @Test(arguments: [
    [" /Users/learnmore"], [" /Users/me/Learn more"], [" /Users/me/", " Learn more"], [" /w/Security guide"],
    [" /w/asking. Security guide"], [" /w/Files here can run code and change settings without asking. Security guide"],
    [" /w/", " Files here can run code without asking. Learn more"],
    [" /w/Claude Code'll be able to read, edit, and execute files here. Security guide"],
  ])
  func aRepositoryPathThatReadsLikeTheLinkIsUnnamed(_ rows: [String]) throws {
    let lines = try redrawnDialog("trust-351-home-compact", " /private/tmp/claude-501/h", rows)

    #expect(ClaudeScreen.trustDialog(lines)?.repository == .unnamed)
    #expect(!ClaudeScreen.shows(trustCard("/private/tmp/claude-501/h/p"), lines))
  }

  /// The folder's settings choose some of the text above the closing sentence, so a repository named there is not the
  /// one that Yes trusts.
  @Test(arguments: ["trust-351-worktree", "trust-351-plain", "trust-351-settings", "trust-351-home-compact"])
  func aRepositoryNamedAboveTheClosingSentenceIsNotRead(_ fixture: String) throws {
    let safety = " Claude Code'll be able to read, edit, and execute files here."
    let label = [" This folder is part of the repository at:", " /w/other", " Saying yes trusts that whole repository"]
    var lines = try dialog(fixture)
    let read = try #require(ClaudeScreen.trustDialog(lines))
    let row = try #require(
      lines.firstIndex { $0.contains("Files here can run code") } ?? lines.firstIndex { $0.contains(safety) })
    lines.insert(contentsOf: label, at: row)

    let named = ClaudeScreen.trustDialog(lines)?.repository
    #expect(named == (read.repository == .none ? .unnamed : read.repository))
  }

  /// `isTrustYes` and `isTrustNo` read a numbered item too.
  @Test(arguments: ["trust-open", "trust-351-plain", "trust-355-plain"], [false, true])
  func aNumberedMenuIsReadable(_ fixture: String, _ onYes: Bool) throws {
    let screen = try #require((trustScreens + [olderTrustScreen]).first { $0.fixture == fixture })
    let menu = onYes ? ("   1. No, exit", " ❯ 2. ") : (" ❯ 1. No, exit", "   2. ")
    let lines = try redrawnDialog(
      fixture, [(" ❯ No, exit", [menu.0]), ("   \(trustFolderLabel)", ["\(menu.1)\(trustFolderLabel)"])])

    #expect(ClaudeScreen.trustDialog(lines) == screen.dialog)
  }

  /// Any text between the link and the menu can name what Yes trusts.
  @Test(
    arguments: ["trust-open", "trust-351-plain", "trust-355-plain"],
    [" Trust the whole re…", " Also /w/main", " 3. ", " ❯ 7. ", " ❯ "])
  func unknownTextAboveTheMenuIsUnnamed(_ fixture: String, _ row: String) throws {
    let lines = try redrawnDialog(fixture, " ❯ No, exit", [row, " ❯ No, exit"])

    #expect(ClaudeScreen.trustDialog(lines)?.repository == .unnamed)
  }

  /// Control: 2.1.351 lists what the folder's settings do above the link, which must not make the folder unread.
  @Test func aFolderWithSettingsIsReadable() throws {
    let folder = "\(capturedScratch)/v3/f/allow"
    let lines = try dialog("trust-351-settings")

    #expect(ClaudeScreen.trustDialog(lines) == TrustDialog(folder: folder, repository: .none))
    #expect(ClaudeScreen.shows(trustCard(folder), lines))
  }

  /// A short pane of 2.1.355 cuts the middle out of the worktree's path.
  @Test func aPathThatClaudeCutIsUnread() throws {
    let lines = try dialog("trust-355-cut-folder")
    try #require(lines.contains { $0.contains("Opened from /") && $0.contains("…") })

    #expect(ClaudeScreen.trustDialog(lines) == unreadTrust)
  }

  /// A short pane drops the blank rows, so the safety text and the repository's label are one paragraph.
  @Test(arguments: trustScreens + [olderTrustScreen])
  func readsTheDialogInAShortPane(_ screen: TrustScreen) throws {
    #expect(ClaudeScreen.trustDialog(try shortDialog(screen.fixture)) == screen.dialog)
  }

  /// The folder's rows then take in the paragraph that names the repository. The Yes item doesn't mention one.
  @Test func unknownTextAboveABlankRowIsUnnamed() throws {
    let safety = " Quick safety check: Is this a"
    let lines = try redrawnDialog("trust-351-worktree-narrow", safety, [" Some new text: Is this a"])
    let menu = try #require(lines.firstIndex { $0.contains("No, exit") })
    let short = lines.enumerated().filter { $0.offset == menu - 1 || !$0.element.allSatisfy(\.isWhitespace) }
      .map { $0.element.replacingOccurrences(of: "Files here can run", with: "Code here can run") }

    #expect(ClaudeScreen.trustDialog(short)?.repository == .unnamed)
  }

  /// The folder's rows then take in the menu, so nothing shows what Yes trusts.
  @Test func unknownTextInAShortPaneIsUnnamed() throws {
    let lines = try shortDialog(
      "trust-355-plain", [(" Files here can run code without asking. Learn more", [" Some new text."])])

    #expect(ClaudeScreen.trustDialog(lines)?.repository == .unnamed)
  }

  @Test func findsNoDialogOnADeadPane() throws {
    #expect(ClaudeScreen.dialog(try screenFixture("trust-dead")) == nil)
  }

  @Test(
    arguments: ["perm-open", "perm-down", "q-open", "edit-open", "write-open", "read-open"]
      + toolScreens.map(\.fixture))
  func aPermissionDialogIsNoTrustDialog(_ fixture: String) throws {
    #expect(ClaudeScreen.trustDialog(try dialog(fixture)) == nil)
  }

  @Test(arguments: ["trust-dead", "prompt-empty", "prompt-typed", "perm-after-yes"])
  func aScreenWithoutADialogHasNoTrustFolder(_ fixture: String) throws {
    #expect(ClaudeScreen.dialog(try screenFixture(fixture)).flatMap(ClaudeScreen.trustDialog) == nil)
  }

  /// The title must be the line right below the dialog's top rule.
  @Test(arguments: [
    [" Bash command", " Accessing workspace:"], ["", " Accessing workspace:"], [" ❯ 1. Yes", " Accessing workspace:"],
  ])
  func aTitleThatIsNotRightBelowTheRuleIsNoTrustDialog(_ rows: [String]) throws {
    let lines = try redrawnDialog("trust-open", " Accessing workspace:", rows)

    #expect(ClaudeScreen.trustDialog(lines) == nil)
  }

  @Test(arguments: [
    " Accessing workspace", " Accessing workspaces:", " Accessing workspace: now", " Accessing:",
    " accessing workspace:",
  ])
  func anotherTitleIsNoTrustDialog(_ title: String) throws {
    let lines = try redrawnDialog("trust-open", " Accessing workspace:", [title])

    #expect(ClaudeScreen.trustDialog(lines) == nil)
  }

  @Test(arguments: [
    ("trust-355-plain", " Trust this folder?", " Trust this folder"),
    ("trust-355-plain", " Trust this folder?", " Trust this workspace?"),
    ("trust-355-worktree", " Trust this repository?", " Trust this repository"),
    ("trust-355-worktree", " Trust this repository?", " Trust this repository? Yes"),
  ])
  func anotherTitleThanThe355OnesIsNoTrustDialog(_ fixture: String, _ line: String, _ title: String) throws {
    let lines = try redrawnDialog(fixture, line, [title])

    #expect(ClaudeScreen.trustDialog(lines) == nil)
  }

  /// A dialog with a trust title always opens a card, also when the line below the title is not a path.
  @Test(arguments: [[""], [" Review this folder"], [" ~/dev/repo"], [" dev/repo"]])
  func aTrustDialogWithoutAFolderLineIsUnread(_ rows: [String]) throws {
    let lines = try redrawnDialog("trust-open", capturedTrustLine, rows)

    #expect(ClaudeScreen.trustDialog(lines) == unreadTrust)
  }

  @Test(arguments: trustScreens + [olderTrustScreen])
  func highlightsNoExitFirst(_ screen: TrustScreen) throws {
    let item = try #require(ClaudeScreen.highlighted(try dialog(screen.fixture)))

    #expect(item == "No, exit")
    #expect(ClaudeScreen.isTrustNo(item))
    #expect(!ClaudeScreen.isTrustYes(item))
  }

  /// The highlight on Yes, as Down draws it, built from the capture so that
  /// nobody presses keys in a live session.
  @Test(arguments: trustScreens + [olderTrustScreen])
  func aHighlightMovedToYesIsTrustYes(_ screen: TrustScreen) throws {
    let lines = try redrawnDialog(
      screen.fixture, [(" ❯ No, exit", ["   No, exit"]), ("   \(screen.yes)", [" ❯ \(screen.yes)"])])
    let item = try #require(ClaudeScreen.highlighted(lines))

    #expect(item == screen.yes)
    #expect(ClaudeScreen.isTrustYes(item))
    #expect(!ClaudeScreen.isTrustNo(item))
    #expect(ClaudeScreen.trustDialog(lines) == screen.dialog)
  }

  @Test(arguments: [
    "/Users/me/.sb/chats/other", "/Users/me/.sb/chats/g4rv", "/Users/me/.sb/chats/g4rvrf/",
    "/Users/me/.sb/chats/g4rvrf/sub", "/Users/me/.sb/chats", "/private/Users/me/.sb/chats/g4rvrf", "",
  ])
  func showsATrustCardOnlyForItsFolder(_ folder: String) throws {
    let lines = try dialog("trust-open")

    #expect(!ClaudeScreen.shows(trustCard(folder), lines))
    #expect(!ClaudeScreen.mayShow(trustCard(folder), lines))
  }

  @Test(arguments: ["perm-open", "q-open", "edit-open"] + toolScreens.map(\.fixture))
  func anotherDialogShowsNoTrustCard(_ fixture: String) throws {
    let lines = try dialog(fixture)

    #expect(!ClaudeScreen.shows(trustCard(capturedTrustFolder), lines))
    #expect(!ClaudeScreen.mayShow(trustCard(capturedTrustFolder), lines))
  }

  /// A dialog that names another folder, as when the screen changed after
  /// the card opened, never takes the card's answer.
  @Test func anotherFoldersTrustDialogShowsNoTrustCard() throws {
    let lines = try redrawnDialog("trust-open", capturedTrustLine, [" /Users/me/dev/other"])

    #expect(!ClaudeScreen.shows(trustCard(capturedTrustFolder), lines))
  }

  /// Keys for a permission or question card must never land on the trust dialog. Every trust dialog holds the
  /// question's header.
  @Test(arguments: trustScreens.map(\.fixture) + [olderTrustScreen.fixture])
  func theTrustDialogShowsNoPermissionOrQuestionCard(_ fixture: String) throws {
    let lines = try dialog(fixture)

    for card in [bashCard(capturedCommand), readCard(), questionCard("Which fruit?", header: "No, exit")] {
      #expect(!ClaudeScreen.shows(card, lines), "\(card.tool)")
      #expect(!ClaudeScreen.mayShow(card, lines), "\(card.tool)")
    }
  }

  @Test(arguments: unnamedRepositories)
  func aTrustDialogThatSbdCannotReadShowsNoQuestionCard(_ screen: UnnamedRepository) throws {
    #expect(!ClaudeScreen.shows(questionCard("Which fruit?", header: "No, exit"), try screen.dialog()))
  }

  /// A trust dialog whose top rows scrolled off still takes keys, so sbd types into none for a question card. The card's
  /// question is in every footer, and its header is the No item.
  @Test(arguments: trustScreens.map(\.fixture) + [olderTrustScreen.fixture], TrustCut.allCases)
  func aTrustDialogWithItsTopCutOffShowsNoQuestionCard(_ fixture: String, _ cut: TrustCut) throws {
    let card = questionCard("to confirm", header: "No, exit")
    let yes = try #require((trustScreens + [olderTrustScreen]).first { $0.fixture == fixture }?.yes)
    let onYes = try redrawnDialog(fixture, [(" ❯ No, exit", ["   No, exit"]), ("   \(yes)", [" ❯ \(yes)"])])

    for lines in [try cut.rows(try dialog(fixture)), try cut.rows(onYes)] {
      try #require(ClaudeScreen.trustDialog(lines) == nil)
      try #require(lines.contains { $0.contains("to confirm") })
      #expect(!ClaudeScreen.shows(card, lines))
      #expect(throws: APIError.self) { try ClaudeScreen.typingDialog(card, screen: lines.joined(separator: "\n")) }
    }
  }

  /// Control: a trust dialog under a title that sbd doesn't know starts with its rule, and its No item keeps a question card
  /// off it. The card's question is in the footer, and its header is the No item.
  @Test(
    arguments: [
      ("trust-open", " Accessing workspace:", " Accessing workspaces:"),
      ("trust-355-plain", " Trust this folder?", " Trust this workspace?"),
      ("trust-355-worktree", " Trust this repository?", " Trust everything here?"),
    ], [" ❯ No, exit", "   No, exit"])
  func aTrustDialogWithAnUnknownTitleShowsNoQuestionCard(_ title: (String, String, String), _ no: String) throws {
    let card = questionCard("to confirm", header: "No, exit")
    let lines = try redrawnDialog(title.0, [(title.1, [title.2]), (" ❯ No, exit", [no])])
    try #require(ClaudeScreen.trustDialog(lines) == nil)
    try #require(lines.first.map(ClaudeScreen.isRule) == true)

    #expect(!ClaudeScreen.shows(card, lines))
    #expect(!ClaudeScreen.mayShow(card, lines))
    #expect(throws: APIError.self) { try ClaudeScreen.typingDialog(card, screen: lines.joined(separator: "\n")) }
  }

  /// Control: sbd can't tell such a question's dialog from a trust dialog under a title that it doesn't know, so the terminal
  /// answers it.
  @Test(arguments: ["    2. No, exit", "  ❯ 2. No, exit", "    No, exit", "  ❯ No, exit   "])
  func aQuestionDialogWithTheTrustDialogsNoItemShowsNoCard(_ row: String) throws {
    let lines = try redrawnDialog("355-question", "    2. Pear", [row])

    #expect(!ClaudeScreen.shows(questionCard("Which fruit?", header: "Fruit"), lines))
  }

  /// Control: a question's own dialog shows its card when an option is a trust dialog's Yes, or only holds a trust
  /// item's words.
  @Test(arguments: [
    trustFolderLabel, trustBothLabel, trustRepositoryLabel, trustHomeLabel, "No, exit the loop",
    "Yes, I trust this folder now", "Say No, exit",
  ])
  func aQuestionDialogWithAnotherOptionStillShowsItsCard(_ label: String) throws {
    let lines = try redrawnDialog("355-question", "    2. Pear", ["    2. \(label)"])

    #expect(ClaudeScreen.shows(questionCard("Which fruit?", header: "Fruit"), lines))
  }

  /// A folder's name can end in a Unicode space, and another folder can have the name without it.
  @Test(arguments: pathRows, ["\u{A0}", "\u{3000}", "\u{2009}", "\t", "\u{A0} \u{A0}"])
  func aPathKeepsTheUnicodeSpaceThatEndsItsRow(_ row: PathRow, _ end: String) throws {
    let lines = try row.dialog(end)
    let named = row.named(end)

    let repository = named.repository.map(TrustDialog.Repository.named) ?? TrustDialog.Repository.none

    #expect(ClaudeScreen.trustDialog(lines) == TrustDialog(folder: named.folder, repository: repository))
    #expect(ClaudeScreen.shows(trustCard(named.folder, repository: named.repository), lines))
    #expect(!ClaudeScreen.shows(trustCard(row.folder, repository: row.repository), lines))
  }

  /// The capture keeps a row's trailing spaces, which the path or padding can hold, so sbd reads no such path.
  /// U+0600 joins the space after it into one character.
  @Test(arguments: pathRows, [" ", "   ", "\u{A0} ", "\u{600} ", "e\u{301}\u{600} "])
  func aPathRowThatEndsInASpaceIsUnread(_ row: PathRow, _ end: String) throws {
    let lines = try row.dialog(end)
    let unread = row.later ? TrustDialog(folder: row.folder, repository: .unnamed) : unreadTrust

    #expect(ClaudeScreen.trustDialog(lines) == unread)
    for card in [
      trustCard(row.folder, repository: row.repository),
      trustCard(row.named(end).folder, repository: row.named(end).repository),
    ] {
      #expect(!ClaudeScreen.shows(card, lines))
    }
  }

  /// Control: spaces that end a row without a path, or that pad a blank row, leave the paths readable.
  @Test(arguments: trustScreens.filter { !$0.wrapped } + [olderTrustScreen])
  func spacesThatEndTheOtherRowsLeaveThePathsReadable(_ screen: TrustScreen) throws {
    let lines = try dialog(screen.fixture).map { $0.hasPrefix(" /") || $0.hasPrefix(" Opened") ? $0 : $0 + "   " }

    #expect(ClaudeScreen.trustDialog(lines) == screen.dialog)
  }

  /// A combining mark joins the slash before it into one character, and the path still starts with a slash.
  @Test(arguments: pathRows)
  func aPathThatStartsWithASlashAndACombiningMarkIsRead(_ row: PathRow) throws {
    let path = "/\u{301}" + (row.names == .repository ? row.repository ?? "" : row.folder).dropFirst()
    let lines = try redrawnDialog(row.fixture, row.line, [row.line.replacingOccurrences(of: " /", with: " /\u{301}")])
    try #require(!path.hasPrefix("/"))
    let read = try #require(ClaudeScreen.trustDialog(lines))

    #expect(row.names == .repository ? read.repository == .named(path) : read.folder == path)
  }

  /// A Linux filesystem keeps two spellings of one character as two folders.
  @Test(arguments: [
    ("caf\u{E9}", "caf\u{E9}", true), ("cafe\u{301}", "cafe\u{301}", true), ("caf\u{E9}", "cafe\u{301}", false),
    ("cafe\u{301}", "caf\u{E9}", false),
  ])
  func showsATrustCardOnlyForPathsWithTheSameBytes(_ card: String, _ shown: String, _ same: Bool) throws {
    let lines = try redrawnDialog(
      "trust-355-worktree",
      [
        (" \(capturedRepo)", [" /w/\(shown)"]),
        (" Opened from \(capturedWorktree)", [" Opened from /w/\(shown)/tree"]),
      ])

    #expect(ClaudeScreen.shows(trustCard("/w/\(shown)/tree", repository: "/w/\(card)"), lines) == same)
    #expect(ClaudeScreen.shows(trustCard("/w/\(card)/tree", repository: "/w/\(shown)"), lines) == same)
  }

  @Test(arguments: [
    ("Yes, I trust this folder", true, false), ("2. Yes, I trust this folder", true, false),
    ("No, exit", false, true), ("1. No, exit", false, true), ("Yes", false, false), ("1. Yes", false, false),
    ("Yes, I trust this folder and its parents", false, false), ("Yes, I trust this", false, false),
    ("No", false, false), ("2. No", false, false), ("No, exit now", false, false), ("No, exit.", false, false),
    ("❯ Yes, I trust this folder", false, false), (trustBothLabel, true, false), ("2. \(trustBothLabel)", true, false),
    (trustHomeLabel, false, false), ("2. \(trustHomeLabel)", false, false), (trustRepositoryLabel, true, false),
    ("2. \(trustRepositoryLabel)", true, false),
    ("Yes, I trust this folder and its repositories", false, false), ("\(trustBothLabel) forever", false, false),
    ("\(trustRepositoryLabel) and its parents", false, false), ("Yes, I trust this repo", false, false),
  ])
  func isTrustYesAndIsTrustNo(_ item: String, _ yes: Bool, _ no: Bool) {
    #expect(ClaudeScreen.isTrustYes(item) == yes)
    #expect(ClaudeScreen.isTrustNo(item) == no)
  }

  /// No card names what the home folder's Yes trusts, so sbd never presses Enter on it, whatever the title says.
  @Test(arguments: [
    ("trust-open", " Accessing workspace:"), ("trust-355-plain", " Trust this folder?"),
    ("trust-355-worktree", " Trust this repository?"),
    ("trust-355-worktree", " Trust this repository and your home folder?"),
  ])
  func theHomeFoldersYesHighlightedIsNotTrustYes(_ fixture: String, _ title: String) throws {
    let yes = try #require((trustScreens + [olderTrustScreen]).first { $0.fixture == fixture }?.yes)
    let lines = try redrawnDialog(fixture, [(" ❯ No, exit", ["   No, exit"]), ("   \(yes)", [" ❯ \(trustHomeLabel)"])])
      .map { $0 == " Trust this repository?" ? title : $0 }
    try #require(lines.contains(title))
    let item = try #require(ClaudeScreen.highlighted(lines))

    #expect(item == trustHomeLabel)
    #expect(!ClaudeScreen.isTrustYes(item))
    #expect(!ClaudeScreen.isTrustNo(item))
  }

  /// A permission card's typed Yes must not pick the trust dialog's Yes.
  @Test(arguments: [trustFolderLabel, trustBothLabel, trustRepositoryLabel, trustHomeLabel])
  func theTrustDialogsYesIsNotAPermissionsYes(_ label: String) {
    #expect(!ClaudeScreen.isYes(label))
  }
}

/// The login that the account dialog in account-open.txt shows. Claude Code 2.1.345 drew it for a session that
/// sbd moved to another account, and the fixture writes the login as user@example.com.
let capturedAccountLogin = "user@example.com"

/// The menu of the captured account dialog, without the ❯ marker.
let capturedAccountItems = ["Exit Claude Code", "Change login", "Copy to \(capturedAccountLogin) and continue"]

/// Lines of the captured account dialog, as `redrawnAccountScreen` names them.
let accountTitleLine = "  This session belongs to another account"
let accountStartedLine = "  Started as    another account"
let accountLoggedInLine = "  Logged in as  \(capturedAccountLogin)"
let accountExitLine = "    Exit Claude Code"
let accountChangeLine = "    Change login"
let accountCopyLine = "  ❯ Copy to \(capturedAccountLogin) and continue"
let accountFooterLine = "  enter to confirm · esc to exit"

/// The full-width ▔ rule above the captured account dialog.
func accountRuleLine() throws -> String {
  try #require(
    try screenFixture("account-open").components(separatedBy: "\n").first {
      !$0.isEmpty && $0.allSatisfy { $0 == "▔" }
    })
}

/// The captured account dialog's screen with some lines drawn differently. Each line is named by its text without
/// trailing spaces, and the name must match exactly one line of the screen. That line becomes the given rows. It
/// returns the screen, not the dialog, because `ClaudeScreen.dialog` finds no dialog on it and a test may expect
/// `accountDialog` to find none either.
func redrawnAccountScreen(_ rows: [(String, [String])], fixture: String = "account-open") throws -> String {
  var lines = try screenFixture(fixture).components(separatedBy: "\n")
  for (line, drawn) in rows {
    let hits = lines.indices.filter {
      lines[$0].replacingOccurrences(of: " +$", with: "", options: .regularExpression) == line
    }
    try #require(hits.count == 1, "\"\(line)\" is on \(hits.count) lines of \(fixture)")
    lines.replaceSubrange(hits[0]...hits[0], with: drawn)
  }
  return lines.joined(separator: "\n")
}

func redrawnAccountScreen(_ line: String, _ rows: [String]) throws -> String {
  try redrawnAccountScreen([(line, rows)])
}

func accountDialogLines(_ fixture: String = "account-open") throws -> [String] {
  try #require(ClaudeScreen.accountDialog(try screenFixture(fixture)))
}

func readAccountChoiceWithHighlight(_ screen: String) -> ClaudeScreen.AccountChoice? {
  ClaudeScreen.accountDialog(screen).flatMap(ClaudeScreen.accountChoice)
}

/// What `accountChoice` reads from the screen's account dialog, or nil when either reader finds none.
func readAccountChoice(_ screen: String) -> (startedAs: String, loggedInAs: String, items: [String])? {
  ClaudeScreen.accountDialog(screen).flatMap(ClaudeScreen.accountChoice).map {
    ($0.startedAs, $0.loggedInAs, $0.items)
  }
}

@Suite struct ClaudeScreenAccount {
  // MARK: The captured dialog

  @Test func theReaderReturnsTheRuleThroughTheFooter() throws {
    let lines = try accountDialogLines()
    let rule = try accountRuleLine()

    #expect(lines.first == rule)
    #expect(lines.dropFirst().first == accountTitleLine)
    #expect(lines.last?.trimmingCharacters(in: .whitespaces) == "enter to confirm · esc to exit")
  }

  @Test func theReaderLeavesOutTheConversationLines() throws {
    let lines = try accountDialogLines()

    #expect(!lines.contains { $0.hasPrefix("⏺") || $0.contains("⎿") || $0.contains("weekly limit") })
  }

  @Test func accountChoiceReadsTheStartedAsRow() throws {
    #expect(try #require(readAccountChoice(try screenFixture("account-open"))).startedAs == "another account")
  }

  @Test func accountChoiceReadsTheLoggedInAsRow() throws {
    #expect(try #require(readAccountChoice(try screenFixture("account-open"))).loggedInAs == capturedAccountLogin)
  }

  @Test func accountChoiceReadsTheThreeItemsWithoutTheMarker() throws {
    #expect(try #require(readAccountChoice(try screenFixture("account-open"))).items == capturedAccountItems)
  }

  @Test func theHighlightedItemIsCopy() throws {
    let item = ClaudeScreen.accountHighlighted(try accountDialogLines())

    #expect(item == ClaudeScreen.accountCopyItem(capturedAccountLogin))
  }

  /// The highlight on Exit, as Up twice draws it, built from the capture so that nobody presses keys in a live
  /// session.
  @Test func aHighlightMovedToExitIsTheExitItem() throws {
    let screen = try redrawnAccountScreen([
      (accountExitLine, ["  ❯ Exit Claude Code"]),
      (accountCopyLine, ["    Copy to \(capturedAccountLogin) and continue"]),
    ])

    #expect(ClaudeScreen.accountDialog(screen).flatMap(ClaudeScreen.accountHighlighted) == ClaudeScreen.accountExitItem)
    #expect(readAccountChoice(screen)?.items == capturedAccountItems)
  }

  @Test func theCopyItemNamesTheLogin() {
    #expect(ClaudeScreen.accountCopyItem("a@b.example") == "Copy to a@b.example and continue")
  }

  /// `dialog` feeds `DialogWatch` and the permission paths, which must never see this dialog.
  @Test func thePermissionDialogReaderFindsNoDialog() throws {
    #expect(ClaudeScreen.dialog(try screenFixture("account-open")) == nil)
  }

  /// `Service.paste` ends with Enter, and Enter on this dialog picks Copy. A paste waits while the prompt box is
  /// not empty, so the box must not read empty while the dialog shows.
  @Test func thePromptBoxDoesNotReadEmptyWhileTheDialogShows() throws {
    #expect(!ClaudeScreen.promptIsEmpty(try screenFixture("account-open-color")))
  }

  // MARK: A part of the dialog anywhere on the screen

  static let boxRule = String(repeating: "─", count: 120)

  /// The captured dialog under an old empty prompt box, with some of the dialog's lines drawn differently.
  static func dialogUnderAPromptBox(_ rows: [(String, [String])] = [], fixture: String = "account-open") throws
    -> String
  {
    let screen = try redrawnAccountScreen(rows, fixture: fixture)
    return ([boxRule, "❯\u{A0}", boxRule] + screen.components(separatedBy: "\n")).joined(separator: "\n")
  }

  /// Each screen keeps one part of the dialog and loses the others to a short or narrow pane.
  static func partScreens() throws -> [String] {
    let rule = try accountRuleLine()
    let all = [rule, accountTitleLine, accountStartedLine, accountLoggedInLine, accountFooterLine]
    func only(_ kept: String, as drawn: [String]? = nil) throws -> String {
      try dialogUnderAPromptBox(all.map { ($0, $0 == kept ? drawn ?? [$0] : []) })
    }
    return [
      try only(rule), try only(rule, as: [rule + "    "]), try only(rule, as: ["  " + String(rule.prefix(30))]),
      try only(accountTitleLine), try only(accountStartedLine), try only(accountLoggedInLine),
      try only(accountStartedLine, as: ["  Started as    long.office.account.name@", "  example.com"]),
      try only(accountLoggedInLine, as: ["  Logged in as  long.office.account.name@", "  example.com"]),
      try only(accountFooterLine), try only(accountFooterLine, as: ["  enter to confirm · esc to…"]),
      try only(accountFooterLine, as: ["  enter to confirm ·", "  esc to exit"]),
      try only(accountFooterLine, as: ["  enter to confirm"]), try only(accountFooterLine, as: ["  esc to exit"]),
    ]
  }

  @Test func theCapturedDialogShowsWithAndWithoutColors() throws {
    #expect(ClaudeScreen.showsAccountDialog(try screenFixture("account-open")))
    #expect(ClaudeScreen.showsAccountDialog(try screenFixture("account-open-color")))
  }

  /// One frame of a redraw can show one part. `AccountDialogPassed` waits it out before sbd starts a paste.
  @Test func oneLonePartOfTheDialogUnderAPromptBoxIsNotPastTheDialog() throws {
    for screen in try Self.partScreens() {
      try #require(ClaudeScreen.promptIsEmpty(screen))

      #expect(ClaudeScreen.showsAccountDialog(screen), "\(screen.suffix(300))")
      #expect(ClaudeScreen.showsLoneAccountDialogPart(screen))
      #expect(!ClaudeScreen.isPastAccountDialog(screen))
    }
  }

  /// Enter picks the dialog's highlighted item. Every screen here keeps two parts of the dialog.
  @Test func twoPartsOfTheDialogUnderAnOldPromptBoxHoldAPaste() throws {
    let lines = [try accountRuleLine(), accountTitleLine, accountStartedLine, accountLoggedInLine, accountFooterLine]
    for (i, first) in lines.enumerated() {
      for second in lines[(i + 1)...] {
        let screen = try Self.dialogUnderAPromptBox(lines.filter { $0 != first && $0 != second }.map { ($0, []) })
        try #require(ClaudeScreen.promptIsEmpty(screen))

        #expect(!ClaudeScreen.takesPaste(screen, launchFollowsMove: true), "\(first) \(second)")
        #expect(!ClaudeScreen.showsLoneAccountDialogPart(screen))
      }
    }
  }

  /// A pane of eight rows cuts the dialog's rule and title. The menu and the footer still show.
  @Test func aDialogCutAboveItsMenuStillShows() throws {
    let screen = try screenFixture("account-open").components(separatedBy: "\n").suffix(8).joined(separator: "\n")
    try #require(screen.contains("Exit Claude Code") && !screen.contains("▔"))

    #expect(ClaudeScreen.showsAccountDialog(screen))
  }

  @Test(arguments: [
    (accountTitleLine, ["  This session belongs to another", "  account"]),
    (accountFooterLine, ["  enter to confirm ·", "  esc to exit"]),
    (accountFooterLine, ["  enter to confirm · esc to…"]),
  ])
  func aDialogWithAWrappedOrCutLineStillShows(_ line: String, _ rows: [String]) throws {
    let screen = try redrawnAccountScreen(line, rows)

    #expect(readAccountChoice(screen) == nil)
    #expect(ClaudeScreen.showsAccountDialog(screen))
    #expect(!ClaudeScreen.isPastAccountDialog(screen))
  }

  /// A resize pads the rule and Claude Code cuts the footer short, under an old prompt box.
  @Test func aPaddedRuleAndACutFooterUnderAnOldPromptBoxHoldAPaste() throws {
    let rule = try accountRuleLine()
    let screen = try Self.dialogUnderAPromptBox([
      (rule, [rule + "    "]), (accountFooterLine, ["  enter to confirm · esc to…"]),
    ])
    try #require(ClaudeScreen.promptIsEmpty(screen))

    #expect(!ClaudeScreen.takesPaste(screen, launchFollowsMove: true))
    #expect(!ClaudeScreen.isPastAccountDialog(screen))
  }

  @Test func theColoredDialogUnderAnOldPromptBoxHoldsAPaste() throws {
    let screen = try Self.dialogUnderAPromptBox(fixture: "account-open-color")
    try #require(ClaudeScreen.promptIsEmpty(screen))

    #expect(!ClaudeScreen.takesPaste(screen, launchFollowsMove: true))
  }

  /// A session that never moved keeps the paste rule that it had before the account dialog's card.
  @Test func aLaunchThatFollowsNoMoveTakesAPasteWhateverElseTheScreenShows() throws {
    for screen in try Self.partScreens() {
      #expect(ClaudeScreen.takesPaste(screen, launchFollowsMove: false))
    }
  }

  /// A status line can end in the footer's text. Only a line that starts with it is the dialog's.
  @Test(arguments: [
    "  Hint: enter to confirm · esc to exit", "  press enter to confirm", "  Enter to confirm · Esc to cancel",
    "  enter to confirm · esc to cancel",
    "  Esc to exit", "  This session belongs to another account, so nothing was sent.", "  Started as a draft",
    "  Logged in as user@example.com", "  ▔▔▔ x",
  ])
  func aLineThatOnlyResemblesAPartOfTheDialogIsNoPart(_ line: String) throws {
    let screen = PromptBoxStyledText.plain(try screenFixture("prompt-empty")) + "\n" + line

    #expect(!ClaudeScreen.showsAccountDialog(screen))
    #expect(ClaudeScreen.isPastAccountDialog(screen))
    #expect(ClaudeScreen.takesPaste(try screenFixture("prompt-empty") + "\n" + line, launchFollowsMove: true))
  }

  /// The conversation above claude's prompt box can quote the dialog, whole or in part.
  @Test func dialogTextInTheConversationAboveThePromptBoxIsNoPart() throws {
    let quotes =
      [try screenFixture("account-open"), "  esc to exit", "  enter to confirm · esc to exit"]
      + [accountTitleLine, accountStartedLine, accountLoggedInLine, try accountRuleLine()]
    for quote in quotes {
      let screen = quote + "\n" + (try screenFixture("prompt-empty"))

      #expect(!ClaudeScreen.showsAccountDialog(screen), "\(quote.suffix(80))")
      #expect(ClaudeScreen.isPastAccountDialog(screen))
      #expect(ClaudeScreen.takesPaste(screen, launchFollowsMove: true))
    }
  }

  @Test func theDialogUnderAPromptBoxShowsWhateverTheConversationAboveQuotes() throws {
    for part in try Self.partScreens() {
      let screen = "  esc to exit\n" + part

      #expect(ClaudeScreen.showsAccountDialog(screen))
      #expect(!ClaudeScreen.isPastAccountDialog(screen))
    }
  }

  /// Every captured screen of another dialog or of the prompt box.
  static let otherFixtures = [
    "355-edit", "355-perm", "355-question", "355-read", "355-write",
    "trust-351-home-compact", "trust-351-plain", "trust-351-settings", "trust-351-worktree-50",
    "trust-351-worktree-narrow", "trust-351-worktree", "trust-355-cut-folder", "trust-355-plain",
    "trust-355-subfolder", "trust-355-worktree-narrow", "trust-355-worktree",
    "edit-after-esc", "edit-down", "edit-multi", "edit-open", "edit-outside", "edit-symlink", "perm-after-esc",
    "perm-after-yes", "perm-down", "perm-open", "prompt-branched", "prompt-empty", "prompt-multiline",
    "prompt-placeholder", "prompt-suggestion", "prompt-typed", "q-after-esc", "q-open", "read-open", "read-symlink",
    "trust-dead", "trust-open", "write-cut-path", "write-long", "write-memory", "write-open",
    "write-overwrite-symlink", "write-overwrite", "write-restart-after-esc", "write-restart-cut-path",
    "write-restart-narrow", "write-restart-tall", "write-restart", "write-symlink",
  ]

  @Test(arguments: otherFixtures)
  func noOtherCapturedScreenShowsAPartOfTheDialog(_ fixture: String) throws {
    #expect(!ClaudeScreen.showsAccountDialog(try screenFixture(fixture)))
  }

  @Test(arguments: ["prompt-empty", "prompt-placeholder", "prompt-suggestion", "prompt-branched"])
  func anEmptyPromptBoxTakesAPasteInALaunchThatFollowsAMove(_ fixture: String) throws {
    #expect(ClaudeScreen.takesPaste(try screenFixture(fixture), launchFollowsMove: true))
  }

  @Test func theDialogTakesNoPaste() throws {
    #expect(!ClaudeScreen.takesPaste(try screenFixture("account-open-color"), launchFollowsMove: true))
    #expect(!ClaudeScreen.takesPaste(try screenFixture("account-open-color"), launchFollowsMove: false))
  }

  // MARK: Past the dialog

  @Test(arguments: ["prompt-empty", "prompt-typed", "prompt-placeholder", "prompt-branched"])
  func aPromptBoxShowsClaudePastTheDialog(_ fixture: String) throws {
    #expect(ClaudeScreen.isPastAccountDialog(PromptBoxStyledText.plain(try screenFixture(fixture))))
    #expect(ClaudeScreen.isPastAccountDialog(try screenFixture(fixture)))
  }

  @Test(arguments: ["account-open", "trust-open", "perm-open", "q-open", "trust-dead"])
  func aScreenWithoutAPromptBoxIsNotPastTheDialog(_ fixture: String) throws {
    #expect(!ClaudeScreen.isPastAccountDialog(PromptBoxStyledText.plain(try screenFixture(fixture))))
  }

  @Test func aBlankScreenIsNotPastTheDialogAndShowsNoPartOfIt() {
    #expect(!ClaudeScreen.isPastAccountDialog("\n\n"))
    #expect(!ClaudeScreen.showsAccountDialog("\n\n"))
  }

  // MARK: Header rows that a narrow pane wraps

  /// A narrow pane wraps a long login onto the next row, where it reads as a menu item.
  @Test(arguments: [
    ["  Logged in as  long.office.account.name@", "  example.com"],
    ["  Logged in as  long.office.account.name@", "                example.com"],
  ])
  func aDialogWithAWrappedLoginIsNoDialogAndStillShows(_ rows: [String]) throws {
    let screen = try redrawnAccountScreen(accountLoggedInLine, rows)

    #expect(readAccountChoice(screen) == nil)
    #expect(ClaudeScreen.showsAccountDialog(screen))
  }

  @Test func aDialogWithAWrappedStartedAsRowIsNoDialog() throws {
    let screen = try redrawnAccountScreen(
      accountStartedLine, ["  Started as    long.office.account.name@", "  example.com"])

    #expect(readAccountChoice(screen) == nil)
  }

  // MARK: The menu that sbd may pick in

  @Test func theCapturedDialogsHighlightedItemIsCopy() throws {
    #expect(
      ClaudeScreen.accountHighlighted(try accountDialogLines()) == ClaudeScreen.accountCopyItem(capturedAccountLogin))
  }

  /// Menus that are not exactly Exit, Change login, and Copy for the login, each on one line, with one ❯.
  static let otherMenus: [[(String, [String])]] = [
    // A narrow pane wraps an item.
    [(accountCopyLine, ["  ❯ Copy to \(capturedAccountLogin) and", "    continue"])],
    [(accountCopyLine, ["  ❯ Copy to \(capturedAccountLogin)", "    and continue"])],
    [(accountExitLine, ["    Exit Claude", "    Code"])],
    // A line follows an item, and it may be the rest of a longer item.
    [(accountCopyLine, ["  ❯ Copy to \(capturedAccountLogin) and continue", "    now"])],
    [(accountCopyLine, ["  ❯ Copy to \(capturedAccountLogin) and continue", "    Sign out everywhere"])],
    [(accountCopyLine, ["  ❯ Copy to \(capturedAccountLogin) and continue", "    Change login"])],
    [(accountCopyLine, ["  ❯ Copy to \(capturedAccountLogin) and continue", "    Continue without asking again"])],
    [
      (accountExitLine, ["  ❯ Exit Claude Code", "    and delete the session"]),
      (accountCopyLine, ["    Copy to \(capturedAccountLogin) and continue"]),
    ],
    // Another item, a missing item, or another order.
    [(accountCopyLine, ["  ❯ Copy to other@example.com and continue"])],
    [(accountCopyLine, ["  ❯ Copy to \(capturedAccountLogin) and continue now"])],
    [(accountCopyLine, ["  ❯ Continue, and don't ask again for \(capturedAccountLogin)"])],
    [(accountCopyLine, ["  ❯ Continue this session as \(capturedAccountLogin)"])],
    [(accountChangeLine, [])],
    [(accountExitLine, []), (accountChangeLine, []), (accountCopyLine, [])],
    [(accountExitLine, []), (accountChangeLine, ["    Change login", "    Exit Claude Code"])],
    [(accountExitLine, ["    1. Exit Claude Code"])],
    // A redraw leaves a second ❯, a ❯ on a line of its own, or no ❯.
    [(accountExitLine, ["  ❯ Exit Claude Code"])],
    [(accountChangeLine, ["  ❯ Change login"])],
    [
      (accountExitLine, ["  ❯ Exit Claude Code"]),
      (accountCopyLine, ["  ❯", "    Copy to \(capturedAccountLogin) and continue"]),
    ],
    [(accountCopyLine, ["  ❯", "    Copy to \(capturedAccountLogin) and continue"])],
    [(accountCopyLine, ["    Copy to \(capturedAccountLogin) and continue"])],
    [(accountCopyLine, ["  ❯Copy to \(capturedAccountLogin) and continue"])],
  ]

  /// sbd presses Enter only on the highlighted item of a menu that it reads, and the card offers Copy and Exit
  /// only for such a menu. The dialog itself still reads, so the card opens and stays.
  @Test(arguments: otherMenus)
  func anotherMenuReadsNoItemsAndNoHighlight(_ rows: [(String, [String])]) throws {
    let screen = try redrawnAccountScreen(rows)
    let dialog = try #require(ClaudeScreen.accountDialog(screen))

    let choice = try #require(ClaudeScreen.accountChoice(dialog))

    #expect(choice.loggedInAs == capturedAccountLogin)
    #expect(choice.items.isEmpty)
    #expect(choice.highlighted == nil)
    #expect(ClaudeScreen.accountHighlighted(dialog) == nil)
    #expect(accountCard(loggedInAs: choice.loggedInAs, items: choice.items).accountDialog?.canPick == false)
    #expect(ClaudeScreen.showsAccountDialog(screen))
  }

  @Test(arguments: [0, 1, 2])
  func theMenuReadsWithTheMarkerOnAnyOneItem(_ marked: Int) throws {
    let lines = [accountExitLine, accountChangeLine, accountCopyLine]
    let rows = lines.indices.map { i -> (String, [String]) in
      let item = String(lines[i].dropFirst(4))
      return (lines[i], [(i == marked ? "  ❯ " : "    ") + item])
    }

    let choice = try #require(readAccountChoiceWithHighlight(try redrawnAccountScreen(rows)))

    #expect(choice.items == capturedAccountItems)
    #expect(choice.highlighted == capturedAccountItems[marked])
  }

  @Test func aCapitalizedFooterStillReads() throws {
    let screen = try redrawnAccountScreen(accountFooterLine, ["  Enter to confirm · Esc to exit"])

    #expect(readAccountChoice(screen)?.loggedInAs == capturedAccountLogin)
  }

  /// tmux pads a row to the pane's width.
  @Test func aLoggedInAsRowWithTrailingSpacesReadsTheLogin() throws {
    let screen = try redrawnAccountScreen(accountLoggedInLine, ["  Logged in as  \(capturedAccountLogin)        "])

    #expect(readAccountChoice(screen)?.loggedInAs == capturedAccountLogin)
  }

  // MARK: Shapes that are not the dialog

  /// The title must be the line right below the dialog's top rule.
  @Test(arguments: [
    ["", accountTitleLine], ["  Bash command", accountTitleLine], ["  ❯ 1. Yes", accountTitleLine],
  ])
  func aTitleThatIsNotRightBelowTheRuleIsNoDialog(_ rows: [String]) throws {
    #expect(readAccountChoice(try redrawnAccountScreen(accountTitleLine, rows)) == nil)
  }

  @Test(arguments: [
    "  This session belongs to another account.", "  This session belongs to an account",
    "  this session belongs to another account", "  This session belongs to another account now",
    "  This session belongs to", "",
  ])
  func anotherTitleIsNoDialog(_ title: String) throws {
    #expect(readAccountChoice(try redrawnAccountScreen(accountTitleLine, [title])) == nil)
  }

  @Test(arguments: [String(repeating: "─", count: 120), String(repeating: "▔", count: 9), "  ▔▔▔▔▔▔▔▔▔▔▔▔ x"])
  func aDialogWithoutAFullWidthUpperRuleIsNoDialog(_ rule: String) throws {
    let screen = try redrawnAccountScreen(try accountRuleLine(), [rule])

    #expect(ClaudeScreen.accountDialog(screen) == nil)
  }

  /// tmux pads a row to the pane's width.
  @Test func aRuleWithTrailingSpacesStillTopsTheDialog() throws {
    let rule = try accountRuleLine()

    #expect(readAccountChoice(try redrawnAccountScreen(rule, [rule + "    "]))?.loggedInAs == capturedAccountLogin)
  }

  @Test func aDialogWithoutAFooterIsNoDialog() throws {
    #expect(readAccountChoice(try redrawnAccountScreen(accountFooterLine, [])) == nil)
  }

  @Test(arguments: [
    "  Enter to confirm · Esc to cancel", "  enter to confirm", "  esc to exit", "  enter to confirm · esc to exit now",
    "  Esc to cancel",
  ])
  func anotherFooterIsNoDialog(_ footer: String) throws {
    #expect(readAccountChoice(try redrawnAccountScreen(accountFooterLine, [footer])) == nil)
  }

  /// Claude Code's strings suggest a "Using" row in place of "Logged in as" for an API-key login. That variant
  /// opens no card.
  @Test(arguments: [[], ["  Using         \(capturedAccountLogin)"], ["  Logged in as"], ["  Logged in as  "]])
  func aDialogWithoutALoggedInAsRowIsNoDialog(_ rows: [String]) throws {
    #expect(readAccountChoice(try redrawnAccountScreen(accountLoggedInLine, rows)) == nil)
  }

  /// A single space after the label is not the dialog's two-column layout.
  @Test func aLoggedInAsRowWithOneSpaceIsNoDialog() throws {
    let screen = try redrawnAccountScreen(accountLoggedInLine, ["  Logged in as \(capturedAccountLogin)"])

    #expect(readAccountChoice(screen) == nil)
  }

  @Test(arguments: [
    [accountLoggedInLine, "  Logged in as  other@example.com"], [accountLoggedInLine, accountLoggedInLine],
  ])
  func twoLoggedInAsRowsAreNoDialog(_ rows: [String]) throws {
    #expect(readAccountChoice(try redrawnAccountScreen(accountLoggedInLine, rows)) == nil)
  }

  @Test(arguments: [[], [accountStartedLine, "  Started as    work"], ["  Started as"]])
  func aDialogWithoutExactlyOneStartedAsRowIsNoDialog(_ rows: [String]) throws {
    #expect(readAccountChoice(try redrawnAccountScreen(accountStartedLine, rows)) == nil)
  }

  /// The dialog's own rule scrolled off a short pane, and an older ▔ line in the conversation stays above it. The
  /// dialog would start at that line, whose next line is not the title.
  @Test func aDialogWhoseRuleScrolledOffBelowAnOlderRuleIsNoDialog() throws {
    let rule = try accountRuleLine()
    let screen = try redrawnAccountScreen([(rule, []), ("  Ran 1 shell command", [rule])])

    #expect(readAccountChoice(screen) == nil)
  }

  /// A conversation that quotes the dialog ends above the prompt box, so the footer is not the screen's last line.
  @Test func aQuotedDialogAboveThePromptBoxIsNoDialog() throws {
    let rule = String(repeating: "─", count: 120)
    let screen = try redrawnAccountScreen(
      accountFooterLine, [accountFooterLine, "", rule, "❯ ", rule, "  ? for shortcuts"])

    #expect(readAccountChoice(screen) == nil)
  }

  @Test(arguments: [
    "trust-open", "trust-dead", "perm-open", "perm-down", "q-open", "edit-open", "write-open", "read-open",
    "prompt-empty", "prompt-typed", "perm-after-yes",
  ])
  func anotherScreenShowsNoAccountDialog(_ fixture: String) throws {
    #expect(ClaudeScreen.accountDialog(try screenFixture(fixture)) == nil)
  }

  @Test(arguments: ["", "\n\n\n"])
  func aBlankScreenShowsNoAccountDialog(_ screen: String) {
    #expect(ClaudeScreen.accountDialog(screen) == nil)
  }

  @Test func theCapturedDialogsCardCanPick() throws {
    let choice = try #require(readAccountChoice(try screenFixture("account-open")))

    #expect(accountCard(loggedInAs: choice.loggedInAs, items: choice.items).accountDialog?.canPick == true)
  }

  /// The trust dialog's No also exits claude, but it is another dialog's item.
  @Test func theTrustDialogsExitIsNotTheAccountExit() {
    #expect(!ClaudeScreen.isTrustNo(ClaudeScreen.accountExitItem))
  }

  // MARK: Which card the dialog shows

  @Test func showsTheAccountCardForItsLogin() throws {
    #expect(ClaudeScreen.shows(accountCard(), try accountDialogLines()))
  }

  @Test(arguments: ["other@example.com", "USER@example.com", "user@example.co", "", "another account"])
  func showsNoAccountCardForAnotherLogin(_ login: String) throws {
    #expect(!ClaudeScreen.shows(accountCard(loggedInAs: login), try accountDialogLines()))
  }

  /// The card's login stays, and the screen changed to another login after the card opened.
  @Test func aDialogForAnotherLoginShowsNoAccountCard() throws {
    let screen = try redrawnAccountScreen(accountLoggedInLine, ["  Logged in as  other@example.com"])
    let lines = try #require(ClaudeScreen.accountDialog(screen))

    #expect(!ClaudeScreen.shows(accountCard(), lines))
  }

  @Test func theAccountDialogShowsNoTrustPermissionOrQuestionCard() throws {
    let lines = try accountDialogLines()

    #expect(!ClaudeScreen.shows(trustCard(), lines))
    #expect(!ClaudeScreen.shows(bashCard(capturedCommand), lines))
    #expect(!ClaudeScreen.shows(fruitCard(), lines))
  }

  @Test(arguments: ["trust-open", "perm-open", "q-open", "edit-open"])
  func anotherDialogShowsNoAccountCard(_ fixture: String) throws {
    #expect(!ClaudeScreen.shows(accountCard(), try dialog(fixture)))
  }

  // MARK: Typing

  /// Why `typingDialog` refuses the card's dialog on the screen, or nil when it returns the dialog.
  private func typingRefusal(_ card: Card, screen: String?) -> String? {
    do {
      _ = try ClaudeScreen.typingDialog(card, screen: screen)
      return nil
    } catch {
      return "\(error)"
    }
  }

  @Test func typingDialogReturnsTheAccountDialog() throws {
    let screen = try screenFixture("account-open")

    #expect(try ClaudeScreen.typingDialog(accountCard(), screen: screen) == ClaudeScreen.accountDialog(screen))
  }

  @Test func typingDialogRefusesWithoutAScreen() {
    let card = accountCard()

    #expect(typingRefusal(card, screen: nil) == TypingRefusal.doesNotShow(card.id))
  }

  @Test(arguments: ["trust-open", "perm-open", "q-open", "trust-dead", "prompt-empty"])
  func typingDialogRefusesAnotherScreen(_ fixture: String) throws {
    let card = accountCard()

    #expect(typingRefusal(card, screen: try screenFixture(fixture)) == TypingRefusal.doesNotShow(card.id))
  }

  @Test func typingDialogRefusesTheDialogOfAnotherLogin() throws {
    let card = accountCard(loggedInAs: "other@example.com")

    #expect(typingRefusal(card, screen: try screenFixture("account-open")) == TypingRefusal.doesNotShow(card.id))
  }

  @Test func typingDialogRefusesADialogItCannotRead() throws {
    let card = accountCard()
    let screen = try redrawnAccountScreen(accountTitleLine, ["  This session belongs to an account"])

    #expect(typingRefusal(card, screen: screen) == TypingRefusal.doesNotShow(card.id))
  }

  /// Keys for a trust card must never land on the account dialog.
  @Test func typingDialogRefusesTheAccountDialogForATrustCard() throws {
    #expect(typingRefusal(trustCard(), screen: try screenFixture("account-open")) != nil)
  }
}
