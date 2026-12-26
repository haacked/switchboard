import Foundation
import Testing

@testable import SwitchboardCore

/// `ClaudeScreen.promptReading`, which decides whether sbd may type held text. `.empty` lets it type, and `.holdsText`
/// lets it add to text of the same hold.
@Suite struct PromptReadingTests {
  /// The reading of a screen whose cursor is in its last prompt box, where only the screen can stop the text.
  static func reading(_ screen: String) -> ClaudeScreen.PromptReading {
    ClaudeScreen.promptReading(screen, cursorRow: boxRow(screen) ?? 0)
  }

  /// The first row of the screen's last prompt box.
  static func boxRow(_ screen: String) -> Int? {
    ClaudeScreen.styledLines(screen).map { String($0.map(\.char)) }.lastIndex {
      $0.hasPrefix("❯\u{A0}") || $0.hasPrefix("!\u{A0}")
    }
  }

  // MARK: The cursor

  @Test(arguments: ["prompt-empty", "prompt-typed", "bash-empty", "bash-typed"])
  func aHiddenCursorIsUnknown(_ fixture: String) throws {
    #expect(ClaudeScreen.promptReading(try screenFixture(fixture), cursorRow: nil) == .unknown)
  }

  /// The rules above and below the box are not part of it.
  @Test(arguments: ["prompt-empty", "prompt-typed", "bash-empty", "bash-typed"])
  func aCursorOutsideTheBoxIsUnknown(_ fixture: String) throws {
    let screen = try screenFixture(fixture)
    let row = try #require(Self.boxRow(screen))

    for outside in [0, row - 1, row + 1, 1_000] {
      #expect(ClaudeScreen.promptReading(screen, cursorRow: outside) == .unknown, "row \(outside)")
    }
  }

  @Test func aCursorOnALaterRowOfADraftIsInTheBox() throws {
    let screen = try screenFixture("prompt-multiline")
    let row = try #require(Self.boxRow(screen))

    #expect(ClaudeScreen.promptReading(screen, cursorRow: row + 1) == .holdsText)
  }

  /// Nothing in this dialog's text marks it as one, so only the cursor can stop the text.
  @Test func anUnmarkedDialogWithTheCursorUnderAnEmptyBoxIsUnknown() throws {
    let screen = try Self.underAnEmptyBox(["  Try the new renderer?", "  › Yes", "    Later"])
    try #require(Self.reading(screen) == .empty)

    #expect(ClaudeScreen.promptReading(screen, cursorRow: screen.components(separatedBy: "\n").count - 2) == .unknown)
    #expect(ClaudeScreen.promptReading(screen, cursorRow: nil) == .unknown)
  }

  /// A screen can't tell a draft of spaces from an empty box. Held text then follows the spaces in the box, unsent.
  @Test func aDraftOfSpacesReadsAsAnEmptyBox() throws {
    let screen = try screenFixture("prompt-empty")
    let row = try #require(Self.boxRow(screen))
    var lines = screen.components(separatedBy: "\n")
    lines[row] = "❯\u{A0}   "

    #expect(ClaudeScreen.promptReading(lines.joined(separator: "\n"), cursorRow: row) == .empty)
  }

  // MARK: Captured screens

  /// Every captured screen that isn't a dialog. The rest must read as a dialog.
  static let otherThanDialogs: [String: ClaudeScreen.PromptReading] = [
    "prompt-empty": .empty, "prompt-placeholder": .empty, "prompt-suggestion": .empty, "prompt-branched": .empty,
    "perm-after-yes": .empty, "perm-after-esc": .empty, "q-after-esc": .empty, "edit-after-esc": .empty,
    "write-restart-after-esc": .empty,
    "prompt-typed": .holdsText, "prompt-multiline": .holdsText,
    // A typed `!` starts bash mode, whose box shows a placeholder until more text follows.
    "bash-empty": .holdsText, "bash-typed": .holdsText,
    "trust-dead": .unknown,
  ]

  static func fixtures() throws -> [String] {
    let folder = coreFixtures.appendingPathComponent("screens").path
    return try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0.hasSuffix(".txt") }
      .map { String($0.dropLast(4)) }.sorted()
  }

  @Test func everyCapturedScreenHasItsReading() throws {
    let fixtures = try Self.fixtures()
    try #require(Set(Self.otherThanDialogs.keys).isSubset(of: fixtures))

    for fixture in fixtures {
      let reading = Self.reading(try screenFixture(fixture))

      #expect(reading == Self.otherThanDialogs[fixture] ?? .dialog, "\(fixture) reads \(reading)")
    }
  }

  // MARK: Something under an empty box

  /// The captured empty box and its status lines, with `rows` below them.
  static func underAnEmptyBox(_ rows: [String], box: String = "prompt-empty") throws -> String {
    let screen = try screenFixture(box)
    return screen + (screen.hasSuffix("\n") ? "" : "\n") + rows.joined(separator: "\n")
  }

  @Test func theWholeAccountDialogUnderAnEmptyBoxIsADialog() throws {
    for fixture in ["account-open", "account-open-color"] {
      let screen = try ClaudeScreenAccount.dialogUnderAPromptBox(fixture: fixture)
      try #require(ClaudeScreen.promptIsEmpty(screen))

      #expect(Self.reading(screen) == .dialog, "\(fixture)")
    }
  }

  @Test func twoPartsOfTheAccountDialogUnderAnEmptyBoxAreADialog() throws {
    let screen = try Self.underAnEmptyBox([accountStartedLine, accountLoggedInLine])
    try #require(ClaudeScreen.promptIsEmpty(screen))

    #expect(Self.reading(screen) == .dialog)
  }

  /// None of these lines is a rule, a menu item, or a footer, so only the count of the account dialog's parts can
  /// stop the text.
  @Test(arguments: [accountTitleLine, accountStartedLine, accountLoggedInLine])
  func onePartOfTheAccountDialogUnderAnEmptyBoxIsUnknown(_ line: String) throws {
    let screen = try Self.underAnEmptyBox([line])
    try #require(ClaudeScreen.promptIsEmpty(screen) && ClaudeScreen.showsLoneAccountDialogPart(screen))

    #expect(Self.reading(screen) == .unknown)
  }

  @Test(arguments: [
    "❯ 1. Yes", "❯ Yes", "  ❯ Yes", "    ❯ 2. Not now", "❯", "❯\u{A0}Yes", "  \u{1B}[36m❯\u{1B}[39m Yes",
  ])
  func aMenuItemUnderAnEmptyBoxIsUnknown(_ item: String) throws {
    let screen = try Self.underAnEmptyBox(["  Try the new renderer?", item, "    Later"])
    // A line that starts as a prompt box does also holds a message.
    try #require(ClaudeScreen.promptIsEmpty(screen) != item.hasPrefix("❯\u{A0}"))

    #expect(Self.reading(screen) == .unknown)
  }

  static let rules: [String] = ["─", "╌"].flatMap { mark -> [String] in
    let rule = String(repeating: mark, count: 60)
    return [rule, "  \(rule)", "\u{1B}[2m\(rule)\u{1B}[0m"]
  }

  @Test(arguments: rules)
  func aRuleUnderAnEmptyBoxIsUnknown(_ rule: String) throws {
    let screen = try Self.underAnEmptyBox([rule, "  Try the new renderer?"])
    try #require(ClaudeScreen.promptIsEmpty(screen))

    #expect(Self.reading(screen) == .unknown)
  }

  /// A rule of ▔ tops the account dialog, so either refusal is right.
  @Test(arguments: ["", "  "])
  func anAccountDialogRuleUnderAnEmptyBoxStopsTheText(_ indent: String) throws {
    let screen = try Self.underAnEmptyBox([indent + String(repeating: "▔", count: 60), "  Try the new renderer?"])
    try #require(ClaudeScreen.promptIsEmpty(screen))

    #expect([.dialog, .unknown].contains(Self.reading(screen)))
  }

  /// `ClaudeScreen.dialog` reads only a footer on the last line, so a line follows each footer here.
  @Test(arguments: [
    "Enter to confirm", "  enter to confirm · tab to preview", "  ENTER TO CONFIRM", "  Press Enter to select",
    "  Enter to cancel", "  Enter to exit", "  Esc to cancel", "  esc to cancel · tab to amend", "  Esc to exit",
    "  Esc to confirm", "  Esc to select", "  ↑/↓ to navigate · enter to select",
    "  \u{1B}[2mEnter\u{1B}[0m to confirm", "  ←/→ to switch · esc to close",
  ])
  func aFooterUnderAnEmptyBoxIsUnknown(_ footer: String) throws {
    let screen = try Self.underAnEmptyBox([footer, "  Version 3"])
    try #require(ClaudeScreen.promptIsEmpty(screen))

    #expect(Self.reading(screen) == .unknown)
  }

  @Test func aCancelFooterOnTheLastLineUnderAnEmptyBoxIsADialog() throws {
    let screen = try Self.underAnEmptyBox(["  Esc to cancel"])

    #expect(Self.reading(screen) == .dialog)
  }

  /// Claude Code's own status lines must not stop the text.
  @Test(arguments: ["  ? for shortcuts", "  ⏸ manual mode on · ← 2 agents", "  main | ctx:95%", "  ── x", ""])
  func aStatusLineUnderAnEmptyBoxLeavesItEmpty(_ line: String) throws {
    #expect(Self.reading(try Self.underAnEmptyBox([line])) == .empty)
  }

  // MARK: A quote above the box

  /// The conversation can quote a dialog. `accountDialog` returns lines for such a quote, although `accountChoice`
  /// reads no dialog in them.
  @Test(arguments: [
    "account-open", "account-open-color", "perm-open", "q-open", "trust-open", "355-question", "servers-358-three",
    "servers-358-one",
  ])
  func aDialogQuotedAboveAnEmptyBoxLeavesItEmpty(_ quoted: String) throws {
    let screen = try screenFixture(quoted) + "\n" + (try screenFixture("prompt-empty"))

    #expect(Self.reading(screen) == .empty)
  }

  @Test func aMenuAndAFooterQuotedAboveAnEmptyBoxLeaveItEmpty() throws {
    let quote = ["⏺ The dialog reads:", "  ❯ 1. Yes", "  Enter to confirm", String(repeating: "╌", count: 60)]
    let screen = quote.joined(separator: "\n") + "\n" + (try screenFixture("prompt-empty"))

    #expect(Self.reading(screen) == .empty)
  }

  /// A quote must not hide a real dialog under the box.
  @Test func aDialogUnderTheBoxCountsWhateverTheConversationQuotes() throws {
    let screen = try screenFixture("account-open") + "\n" + (try ClaudeScreenAccount.dialogUnderAPromptBox())

    #expect(Self.reading(screen) == .dialog)
  }

  // MARK: The order

  @Test func anUnknownMenuUnderADraftIsUnknown() throws {
    let screen = try Self.underAnEmptyBox(["  ❯ Yes"], box: "prompt-typed")

    #expect(Self.reading(screen) == .unknown)
  }

  @Test func aDialogUnderADraftIsADialog() throws {
    let screen = try Self.underAnEmptyBox(["  ❯ Yes", "  Esc to cancel"], box: "prompt-typed")

    #expect(Self.reading(screen) == .dialog)
  }

  /// The bash mode's box gets the rest of held text, so the same marks of a dialog stop it there.
  @Test(arguments: ["bash-empty", "bash-typed"], ["  ❯ Yes", String(repeating: "─", count: 60), "  Esc to close"])
  func anUnknownDialogUnderABashBoxIsUnknown(_ box: String, _ mark: String) throws {
    try #require(Self.reading(try screenFixture(box)) == .holdsText)

    #expect(Self.reading(try Self.underAnEmptyBox([mark, "  Version 3"], box: box)) == .unknown)
  }

  @Test(arguments: ["bash-empty", "bash-typed"])
  func aDialogUnderABashBoxIsADialog(_ box: String) throws {
    #expect(Self.reading(try Self.underAnEmptyBox(["  ❯ Yes", "  Esc to cancel"], box: box)) == .dialog)
  }

  // MARK: A quote above a bash box

  /// The conversation can quote a dialog above the bash mode's box, as above the ordinary one.
  @Test(
    arguments: ["bash-empty", "bash-typed"],
    [
      "account-open", "account-open-color", "perm-open", "q-open", "trust-open", "355-question", "servers-358-three",
      "servers-358-one",
    ])
  func aDialogQuotedAboveABashBoxLeavesItsText(_ box: String, _ quoted: String) throws {
    let screen = try screenFixture(quoted) + "\n" + (try screenFixture(box))

    #expect(Self.reading(screen) == .holdsText)
  }

  @Test(arguments: ["bash-empty", "bash-typed"])
  func accountRowsQuotedAboveABashBoxLeaveItsText(_ box: String) throws {
    let screen = [accountStartedLine, accountLoggedInLine].joined(separator: "\n") + "\n" + (try screenFixture(box))

    #expect(Self.reading(screen) == .holdsText)
  }

  /// The quoted box is empty, and the box with the cursor is the bash mode's.
  @Test(arguments: ["bash-empty", "bash-typed"])
  func anEmptyBoxQuotedAboveABashBoxLeavesItsText(_ box: String) throws {
    let screen = try screenFixture("prompt-empty") + "\n" + (try screenFixture(box))

    #expect(Self.reading(screen) == .holdsText)
  }

  @Test(arguments: ["bash-empty", "bash-typed"])
  func aBashBoxQuotedAboveAnEmptyBoxLeavesItEmpty(_ quoted: String) throws {
    let screen = try screenFixture(quoted) + "\n" + (try screenFixture("prompt-empty"))

    #expect(Self.reading(screen) == .empty)
  }

  /// A quote must not hide a real dialog under the bash mode's box.
  @Test(arguments: ["bash-empty", "bash-typed"], ["", "account-open", "prompt-empty"])
  func theAccountDialogUnderABashBoxIsADialogWhateverTheConversationQuotes(_ box: String, _ quoted: String) throws {
    let under = try Self.underAnEmptyBox([accountStartedLine, accountLoggedInLine], box: box)
    let screen = quoted.isEmpty ? under : try screenFixture(quoted) + "\n" + under

    #expect(Self.reading(screen) == .dialog)
  }

  @Test(arguments: ["bash-empty", "bash-typed"], [accountTitleLine, accountStartedLine, accountLoggedInLine])
  func onePartOfTheAccountDialogUnderABashBoxIsUnknown(_ box: String, _ line: String) throws {
    #expect(Self.reading(try Self.underAnEmptyBox([line], box: box)) == .unknown)
  }

  /// The cursor is in an ordinary box that an earlier frame left above the bash mode's box.
  @Test func aCursorInABoxAboveTheBashBoxIsUnknown() throws {
    let above = try screenFixture("prompt-empty")
    let screen = above + "\n" + (try screenFixture("bash-typed"))
    let row = try #require(Self.boxRow(above))

    #expect(ClaudeScreen.promptReading(screen, cursorRow: row) == .unknown)
  }

  // MARK: No box

  static let noBox: [Named<String>] = {
    let rule = String(repeating: "─", count: 60)
    return [
      Named("nothing", ""), Named("blank lines", "\n\n\n"), Named("spaces", "     \n     "),
      Named("a login shell", "Last login: Fri Dec 25 09:00:00 on ttys001\nsomeone@mac ~ % "),
      Named("a shell with a ❯ prompt", "~/work\n❯ "),
      Named("a box without its bottom rule", "\(rule)\n❯\u{A0}"),
      Named("a box without its top rule", "❯\u{A0}\n\(rule)"),
      Named("two rules", "\(rule)\n\(rule)"),
      Named("an unknown dialog", "\(rule)\n Try the new renderer?\n ❯ Try it\n   Not now\n ? for details"),
    ]
  }()

  @Test(arguments: noBox)
  func aScreenWithoutAPromptBoxIsUnknown(_ screen: Named<String>) {
    #expect(Self.reading(screen.value) == .unknown)
  }
}
