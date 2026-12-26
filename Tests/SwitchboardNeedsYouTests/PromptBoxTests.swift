import Foundation
import Testing

@testable import SwitchboardCore

/// The colored `prompt-empty` screen with its box line replaced by `rows`,
/// and `ruleEnd` appended to the rule above the box.
private func redrawnBox(_ rows: [String], ruleEnd: String = "") throws -> String {
  var lines = try screenFixture("prompt-empty").components(separatedBy: "\n")
  let box = lines.indices.filter { lines[$0].contains("❯\(nbsp)") }
  try #require(box.count == 1, "prompt-empty has \(box.count) box lines")
  try #require(ClaudeScreen.isRule(PromptBoxStyledText.plain(lines[box[0] - 1])))
  lines[box[0] - 1] += ruleEnd
  lines.replaceSubrange(box[0]...box[0], with: rows)
  return lines.joined(separator: "\n")
}

private func redrawnBox(_ row: String, ruleEnd: String = "") throws -> String {
  try redrawnBox([row], ruleEnd: ruleEnd)
}

private let esc = "\u{1B}"
private let nbsp = "\u{A0}"
private let dim = "\(esc)[2m"

/// An OSC 8 hyperlink around the text, ended by BEL or by ESC \.
private func link(_ text: String, bel: Bool) -> String {
  let end = bel ? "\u{07}" : "\(esc)\\"
  return "\(esc)]8;;https://example.com/2m\(end)\(text)\(esc)]8;;\(end)"
}

@Suite struct PromptBoxEmpty {
  @Test(arguments: ["prompt-placeholder", "prompt-empty", "prompt-suggestion", "prompt-branched"])
  func aBoxWithNoTypedTextIsEmpty(_ fixture: String) throws {
    #expect(ClaudeScreen.promptIsEmpty(try screenFixture(fixture)))
  }

  @Test(arguments: ["perm-after-yes", "perm-after-esc", "q-after-esc", "edit-after-esc"])
  func anEmptyBoxCapturedWithoutColorsIsEmpty(_ fixture: String) throws {
    #expect(ClaudeScreen.promptIsEmpty(try screenFixture(fixture)))
  }

  @Test func aGreyMarkerOverAnEmptyBoxIsEmpty() throws {
    #expect(ClaudeScreen.promptIsEmpty(try redrawnBox("\(esc)[38;5;246m❯\(esc)[39m\(nbsp)          ")))
  }

  @Test func dimSetOnTheRuleCarriesIntoTheBox() throws {
    #expect(ClaudeScreen.promptIsEmpty(try redrawnBox("\(esc)[39m❯\(nbsp)Try something", ruleEnd: dim)))
  }

  @Test func dimSetOnTheMarkerLineCarriesToTheNextBoxLine() throws {
    #expect(ClaudeScreen.promptIsEmpty(try redrawnBox(["\(esc)[39m❯\(nbsp)\(dim)Try one", "  and another"])))
  }

  @Test func dimUnderA256ColorGreyIsEmpty() throws {
    #expect(ClaudeScreen.promptIsEmpty(try redrawnBox("❯\(nbsp)\(dim)\(esc)[38;5;246mcommit this\(esc)[0m")))
  }

  @Test(arguments: [true, false])
  func aLinkAroundDimTextIsEmpty(_ bel: Bool) throws {
    #expect(ClaudeScreen.promptIsEmpty(try redrawnBox("❯\(nbsp)\(dim)\(link("Try this", bel: bel))\(esc)[0m")))
  }

  @Test func aCursorSequenceInsideDimTextIsEmpty() throws {
    #expect(ClaudeScreen.promptIsEmpty(try redrawnBox("❯\(nbsp)\(dim)Try\(esc)[3G this\(esc)[K")))
  }

  @Test(arguments: labels)
  func aBoxUnderALabeledRuleIsEmpty(_ label: String) throws {
    #expect(ClaudeScreen.promptIsEmpty(try redrawnBox("\(esc)[39m❯\(nbsp)          ", ruleEnd: label)))
  }

  @Test(arguments: [
    "── fix-cache " + String(repeating: "─", count: 60),
    "fix-cache " + String(repeating: "─", count: 60),
    String(repeating: "─", count: 60) + " fix-cache",
    "release-candidate-verification " + String(repeating: "─", count: 9),
    "release─qa " + String(repeating: "─", count: 40),
  ])
  func aBoxUnderARuleLabeledAnywhereIsEmpty(_ rule: String) throws {
    var lines = try screenFixture("prompt-empty").components(separatedBy: "\n")
    let box = try #require(lines.firstIndex { $0.contains("❯\(nbsp)") })
    lines[box - 1] = rule

    #expect(ClaudeScreen.promptIsEmpty(lines.joined(separator: "\n")))
  }
}

/// Labels at the end of the rule above the prompt box: a branched session's, and a session name.
private let labels = [" Branched session (Branch) ─", " fix-cache ─"]

@Suite struct PromptBoxHoldsADraft {
  @Test(arguments: ["prompt-typed", "prompt-multiline"])
  func aCapturedDraftIsTyped(_ fixture: String) throws {
    #expect(ClaudeScreen.promptBoxState(try screenFixture(fixture)) == .typed)
  }

  /// Each color's operands hold a 2 that is not SGR 2.
  @Test(arguments: [
    "\(esc)[38;5;2m", "\(esc)[38;2;10;2;30m", "\(esc)[38;2;2;2;2m", "\(esc)[48;5;2m", "\(esc)[48;2;2;2;2m",
    "\(esc)[58;5;2m", "\(esc)[1;38;5;2m",
  ])
  func typedTextUnderAColorWithA2OperandIsTyped(_ color: String) throws {
    #expect(ClaudeScreen.promptBoxState(try redrawnBox("❯\(nbsp)\(color)half a thought\(esc)[39m")) == .typed)
  }

  @Test(arguments: ["\(esc)[22m", "\(esc)[0m", "\(esc)[m", "\(esc)[0;38;5;246m"])
  func typedTextAfterDimEndsIsTyped(_ reset: String) throws {
    #expect(ClaudeScreen.promptBoxState(try redrawnBox("❯\(nbsp)\(dim)Try\(reset) half a thought")) == .typed)
  }

  @Test func aResetBeforeTheTextStopsDimFromTheRule() throws {
    #expect(ClaudeScreen.promptBoxState(try redrawnBox("\(esc)[0m❯\(nbsp)half a thought", ruleEnd: dim)) == .typed)
  }

  @Test func aResetOnTheMarkerLineStopsDimOnTheNextBoxLine() throws {
    #expect(ClaudeScreen.promptBoxState(try redrawnBox(["❯\(nbsp)\(dim)Try one\(esc)[0m", "  second line"])) == .typed)
  }

  @Test(arguments: [
    Named("typedTextBeforeADimSuggestionIsNotEmpty", "❯\(nbsp)half\(dim) a thought\(esc)[0m"),
    // The guard does not read a grey color as untyped text, only SGR 2.
    Named("greyTextWithoutDimIsNotEmpty", "❯\(nbsp)\(esc)[38;5;246mcommit this\(esc)[39m"),
    Named("typedTextAfterAGreyMarkerIsNotEmpty", "\(esc)[38;5;246m❯\(nbsp)half a thought"),
    // CSI 2 K erases a line. Its parameter is not SGR 2.
    Named("aNonSGRSequenceWithA2ParameterDoesNotDim", "❯\(nbsp)\(esc)[2Khalf a thought"),
  ])
  func typedTextIsTyped(_ line: Named<String>) throws {
    #expect(ClaudeScreen.promptBoxState(try redrawnBox(line.value)) == .typed)
  }

  @Test(arguments: [true, false])
  func aLinkAroundTypedTextIsTyped(_ bel: Bool) throws {
    #expect(ClaudeScreen.promptBoxState(try redrawnBox("❯\(nbsp)\(link("half a thought", bel: bel))")) == .typed)
  }

  @Test func aDraftLineOfRuleCharactersIsTyped() throws {
    #expect(
      ClaudeScreen.promptBoxState(try redrawnBox(["❯\(nbsp)", "  " + String(repeating: "─", count: 40)])) == .typed)
  }

  @Test func aDraftOnTheThirdBoxLineIsTyped() throws {
    #expect(ClaudeScreen.promptBoxState(try redrawnBox(["❯\(nbsp)", "  ", "  third line"])) == .typed)
  }

  @Test(arguments: labels)
  func aDraftUnderALabeledRuleIsTyped(_ label: String) throws {
    #expect(ClaudeScreen.promptBoxState(try redrawnBox("❯\(nbsp)half a thought", ruleEnd: label)) == .typed)
  }

  @Test func aDraftThatEndsInRuleCharactersIsTyped() throws {
    #expect(ClaudeScreen.promptBoxState(try redrawnBox("❯\(nbsp)draft " + String(repeating: "─", count: 32))) == .typed)
  }

  /// Bash mode replaces the ❯ marker with !.
  @Test(
    arguments: ["!\(nbsp)", "!\(nbsp)ls", "!\(nbsp)\(dim)ls\(esc)[0m", "\(esc)[38;5;204m!\(nbsp)\(esc)[39mls"],
    ["", labels[0]])
  func bashModeIsTyped(_ row: String, _ ruleEnd: String) throws {
    #expect(ClaudeScreen.promptBoxState(try redrawnBox(row, ruleEnd: ruleEnd)) == .typed)
  }
}

/// An earlier frame can leave a box above the one that takes the keys. Every reader reads the lowest box, so a
/// message's paste, which ends with Enter, never goes to a screen whose lowest box `promptReading` reads as text.
@Suite struct PromptBoxUnderAnOlderBox {
  static let boxes = ["prompt-empty", "prompt-typed", "bash-empty", "bash-typed"]

  /// The box above, the box below, and what the screen reads as.
  static let rows: [(String, String, ClaudeScreen.PromptBoxState)] = [
    ("prompt-empty", "prompt-empty", .empty), ("prompt-typed", "prompt-empty", .empty),
    ("bash-empty", "prompt-empty", .empty), ("bash-typed", "prompt-empty", .empty),
    ("prompt-empty", "prompt-typed", .typed), ("prompt-typed", "prompt-typed", .typed),
    ("bash-empty", "prompt-typed", .typed), ("bash-typed", "prompt-typed", .typed),
    ("prompt-empty", "bash-empty", .typed), ("prompt-typed", "bash-empty", .typed),
    ("bash-empty", "bash-empty", .typed), ("bash-typed", "bash-empty", .typed),
    ("prompt-empty", "bash-typed", .typed), ("prompt-typed", "bash-typed", .typed),
    ("bash-empty", "bash-typed", .typed), ("bash-typed", "bash-typed", .typed),
  ]

  @Test(arguments: rows)
  func theLowestBoxDecides(_ above: String, _ below: String, _ state: ClaudeScreen.PromptBoxState) throws {
    let screen = try screenFixture(above) + "\n" + (try screenFixture(below))

    #expect(ClaudeScreen.promptBoxState(screen) == state)
    #expect(ClaudeScreen.promptIsEmpty(screen) == (state == .empty))
    for followsMove in [true, false] {
      #expect(ClaudeScreen.takesPaste(screen, launchFollowsMove: followsMove) == (state == .empty))
    }
  }

  /// The read that ends the wait for held text and the read that lets a message paste are of the same box.
  @Test(arguments: boxes, boxes)
  func aMessageIsPastedOnlyWhereHeldTextWouldFindAnEmptyBox(_ above: String, _ below: String) throws {
    let screen = try screenFixture(above) + "\n" + (try screenFixture(below))
    let reading = PromptReadingTests.reading(screen)

    try #require(reading == .empty || reading == .holdsText)
    #expect(ClaudeScreen.takesPaste(screen, launchFollowsMove: false) == (reading == .empty))
  }

  /// What a joined capture can do to the rows of a box: it keeps the spaces that a program wrote after a rule, and it
  /// joins a row to the next one while tmux counts the row as wrapped.
  enum Damage: CaseIterable {
    case spaceAfterBottomRule, spacesAfterBottomRule, bottomRuleJoined, topRuleJoined, noBottomRule
    case bothRulesJoined, topRuleJoinedAfterASpace, labeledTopRuleJoined, spaceAfterLabeledTopRule

    func apply(to box: String) throws -> String {
      var lines = box.components(separatedBy: "\n")
      let row = try #require(
        lines.lastIndex { line in ["❯\(nbsp)", "!\(nbsp)"].contains { PromptBoxStyledText.plain(line).hasPrefix($0) } })
      let bottom = try #require(lines[(row + 1)...].firstIndex { ClaudeScreen.isRule(PromptBoxStyledText.plain($0)) })
      switch self {
      case .spaceAfterBottomRule: lines[bottom] += " "
      case .spacesAfterBottomRule: lines[bottom] += String(repeating: " ", count: 20)
      case .bottomRuleJoined: lines.replaceSubrange((bottom - 1)...bottom, with: [lines[bottom - 1] + lines[bottom]])
      case .topRuleJoined: lines.replaceSubrange((row - 1)...row, with: [lines[row - 1] + lines[row]])
      case .noBottomRule: lines.removeSubrange(bottom...)
      case .bothRulesJoined: lines.replaceSubrange((row - 1)...bottom, with: [lines[(row - 1)...bottom].joined()])
      case .topRuleJoinedAfterASpace:
        lines.replaceSubrange((row - 1)...row, with: [lines[row - 1] + " " + lines[row]])
      case .labeledTopRuleJoined:
        lines.replaceSubrange((row - 1)...row, with: [String(repeating: "─", count: 50) + " fix-cache" + lines[row]])
      case .spaceAfterLabeledTopRule: lines[row - 1] = "fix-cache " + String(repeating: "─", count: 50) + " "
      }
      return lines.joined(separator: "\n")
    }
  }

  /// The older empty box above says nothing about a lower box that holds a draft, also when that box can't be read.
  @Test(arguments: ["bash-empty", "bash-typed", "prompt-typed"], Damage.allCases)
  func aLowerBoxThatCannotBeReadHoldsAPaste(_ below: String, _ damage: Damage) throws {
    let screen = try screenFixture("prompt-empty") + "\n" + damage.apply(to: try screenFixture(below))

    for followsMove in [true, false] {
      #expect(!ClaudeScreen.takesPaste(screen, launchFollowsMove: followsMove))
    }
  }

  /// A status line is the user's own text under the box, so its markers don't hold a message.
  @Test(arguments: ["  main !\(nbsp)2", "  ❯\(nbsp)main", "  ~/dev ─ !\(nbsp)2 ─ ❯\(nbsp)opus"])
  func aMarkerInAStatusLineHoldsNoPaste(_ status: String) throws {
    let screen = try screenFixture("prompt-empty") + "\n" + status

    #expect(ClaudeScreen.takesPaste(screen, launchFollowsMove: false))
  }

  @Test(arguments: boxes)
  func aLoneBoxReadsAsBefore(_ box: String) throws {
    let state = ClaudeScreen.promptBoxState(try screenFixture(box))

    #expect(state == (box == "prompt-empty" ? .empty : .typed))
  }
}

/// Only a screen without a box makes a session with a held message need the user.
@Suite struct PromptBoxMissing {
  @Test(arguments: [
    "perm-open", "perm-down", "q-open", "edit-open", "edit-down", "edit-multi", "edit-outside", "write-open",
    "write-overwrite", "write-long", "read-open", "write-restart", "write-restart-tall", "write-restart-cut-path",
    "write-restart-narrow", "trust-355-plain", "servers-358-three", "account-open", "account-open-color",
  ])
  func aDialogIsMissing(_ fixture: String) throws {
    #expect(ClaudeScreen.promptBoxState(try screenFixture(fixture)) == .missing)
  }

  @Test(arguments: ["", "\n\n\n", "❯\(nbsp)\n", "!\(nbsp)ls\n"])
  func aScreenWithoutRulesIsMissing(_ screen: String) {
    #expect(ClaudeScreen.promptBoxState(screen) == .missing)
  }

  @Test func aBoxWithoutItsBottomRuleIsMissing() throws {
    var lines = try screenFixture("prompt-empty").components(separatedBy: "\n")
    let box = try #require(lines.firstIndex { $0.contains("❯\(nbsp)") })
    lines.removeSubrange((box + 1)...)

    #expect(ClaudeScreen.promptBoxState(lines.joined(separator: "\n")) == .missing)
  }

  @Test(arguments: [
    ["❯ 1. Yes", "  2. No"],
    ["❯ \(dim)1. Yes", "  2. No\(esc)[0m"],
    ["\(dim)❯ 1. Yes", "  2. No\(esc)[0m"],
    ["! 1. Yes"],
    ["Press Esc to close"],
  ])
  func otherTextBetweenRulesIsMissing(_ rows: [String]) throws {
    #expect(ClaudeScreen.promptBoxState(try redrawnBox(rows)) == .missing)
  }

  @Test(arguments: labels)
  func aMenuUnderALabeledRuleIsMissing(_ label: String) throws {
    #expect(ClaudeScreen.promptBoxState(try redrawnBox(["❯ 1. Yes", "  2. No"], ruleEnd: label)) == .missing)
  }

  @Test func aLabelWithoutARuleIsMissing() throws {
    var lines = try screenFixture("prompt-empty").components(separatedBy: "\n")
    let box = try #require(lines.firstIndex { $0.contains("❯\(nbsp)") })
    lines[box - 1] = "Branched session (Branch)"

    #expect(ClaudeScreen.promptBoxState(lines.joined(separator: "\n")) == .missing)
  }
}

/// `styledLines` must drop every escape sequence and keep every printed
/// character, as `capture-pane` without `-e` prints the screen.
@Suite struct PromptBoxStyledText {
  static func stripped(_ screen: String) -> String {
    screen.replacingOccurrences(of: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
      .replacingOccurrences(of: "\u{1B}\\][^\u{07}\u{1B}]*(\u{07}|\u{1B}\\\\)", with: "", options: .regularExpression)
  }

  static func plain(_ screen: String) -> String {
    ClaudeScreen.styledLines(screen).map { String($0.map(\.char)) }.joined(separator: "\n")
  }

  @Test(arguments: [
    "prompt-placeholder", "prompt-empty", "prompt-typed", "prompt-multiline", "prompt-suggestion", "prompt-branched",
  ])
  func aColoredFixtureReadsAsItsTextWithoutEscapes(_ fixture: String) throws {
    let screen = try screenFixture(fixture)

    #expect(Self.plain(screen) == Self.stripped(screen))
  }

  @Test(arguments: [true, false])
  func aLinkReadsAsItsText(_ bel: Bool) {
    let screen = "a \(link("b", bel: bel)) c\n\(esc)[2Kd"

    #expect(Self.plain(screen) == "a b c\nd")
  }
}
