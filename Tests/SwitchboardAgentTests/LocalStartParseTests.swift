import Foundation
import Testing

@testable import SwitchboardCore

/// A request with a value for every key that a host may send.
private let full: [String: JSON] = [
  "repository": "acme/widgets", "branch": "robin/fix-login", "base": "origin/release", "prompt": "Fix the login page.",
  "name": "fix login", "model": "opus", "autoMode": false, "planMode": false, "caller": "m1",
]

private let required: [String: JSON] = [
  "repository": "acme/widgets", "branch": "robin/fix-login", "prompt": "Fix the login page.",
]

private func parse(_ changes: [String: JSON], of args: [String: JSON] = full) throws -> LocalStartRequest {
  try LocalStartRequest(.object(args.merging(changes) { $1 }))
}

private func expectRefused(
  _ changes: [String: JSON], of args: [String: JSON] = full, sourceLocation: SourceLocation = #_sourceLocation
) {
  #expect(throws: APIError.self, sourceLocation: sourceLocation) { try parse(changes, of: args) }
}

/// A string value that the host can put on the card.
private enum Field: String, CaseIterable, CustomTestStringConvertible {
  case repository, branch, base, prompt, name, model

  var testDescription: String { rawValue }
  static let oneLine = allCases.filter { $0 != .prompt }

  /// A value that the field takes, with `text` in its middle.
  func value(around text: String) -> [String: JSON] {
    [rawValue: .string(self == .repository ? "acme/wid\(text)gets" : "ab\(text)cd")]
  }
}

private struct Hidden: CustomTestStringConvertible, Sendable {
  var testDescription: String
  var scalar: Unicode.Scalar
  init(_ name: String, _ scalar: Unicode.Scalar) {
    testDescription = name
    self.scalar = scalar
  }

  static let all = [
    Hidden("NUL", "\0"), Hidden("escape", "\u{1B}"), Hidden("carriage return", "\r"), Hidden("backspace", "\u{8}"),
    Hidden("vertical tab", "\u{B}"), Hidden("delete", "\u{7F}"), Hidden("next line", "\u{85}"),
    Hidden("C1 control sequence", "\u{9B}"),
    Hidden("right-to-left override", "\u{202E}"), Hidden("first strong isolate", "\u{2068}"),
    Hidden("zero-width space", "\u{200B}"), Hidden("zero-width joiner", "\u{200D}"),
    Hidden("byte order mark", "\u{FEFF}"), Hidden("soft hyphen", "\u{AD}"), Hidden("tag letter", "\u{E0041}"),
    Hidden("line separator", "\u{2028}"), Hidden("paragraph separator", "\u{2029}"),
    // Only `isDefaultIgnorableCodePoint` finds these. Their categories are letters, marks, and unassigned.
    Hidden("combining grapheme joiner", "\u{34F}"), Hidden("Hangul filler", "\u{3164}"),
    Hidden("Hangul choseong filler", "\u{115F}"), Hidden("halfwidth Hangul filler", "\u{FFA0}"),
    Hidden("Mongolian variation selector", "\u{180B}"), Hidden("variation selector 16", "\u{FE0F}"),
    Hidden("variation selector 17", "\u{E0100}"), Hidden("unassigned ignorable", "\u{2065}"),
  ]
}

/// The text of a host's request to start a session on this Mac. The user's card shows what this admits, so it admits
/// nothing that the card can't show.
@Suite struct LocalStartParseTests {
  // MARK: The keys

  @Test func theRequestHoldsEachValueAsSent() throws {
    let request = try parse([:])

    #expect(request.repository == "acme/widgets")
    #expect(request.branch == "robin/fix-login")
    #expect(request.base == "origin/release")
    #expect(request.prompt == "Fix the login page.")
    #expect(request.name == "fix login")
    #expect(request.model == "opus")
  }

  @Test func theOptionalValuesAreNilWhenTheHostSendsNone() throws {
    let request = try parse([:], of: required)

    #expect(request.base == nil)
    #expect(request.model == nil)
    #expect(request.mode == nil)
  }

  @Test func theNameIsTheBranchWhenTheHostSendsNone() throws {
    #expect(try parse([:], of: required).name == "robin/fix-login")
  }

  @Test(arguments: ["repository", "branch", "prompt"]) func aRequiredKeyThatIsMissingIsRefused(_ key: String) {
    var args = full
    args[key] = nil

    expectRefused([:], of: args)
  }

  /// `attributed` adds these to each request of a host's session after `HostScope.authorize` checked its keys.
  @Test func theFieldsThatSbdAddsAreTaken() throws {
    let request = try parse(["by": "claude", "insideClaude": true, "caller": "m1"])

    #expect(try request == parse([:]))
  }

  @Test(
    arguments: [
      ("account", "/Users/robin/.claude-work"), ("group", "g1"), ("issue", "12"), ("wait", true), ("followup", "f1"),
      ("after", "2h"), ("path", "/tmp"), ("worktree", true), ("parent", "m1"), ("requestId", "r1"),
      ("manualMode", true),
      ("host", "local"), ("item", ["source": "fixture", "id": "SEC-12"]), ("mac", .object(localStartMacData)),
      ("claudeArgs", ["--x"]), ("Prompt", "x"), ("prompt ", "x"),
    ] as [(String, JSON)])
  func aKeyThatTheCardDoesNotShowIsRefused(_ key: String, _ value: JSON) {
    expectRefused([key: value])
  }

  @Test(
    arguments: ["repository", "branch", "base", "prompt", "name", "model"],
    [JSON.number(7), .bool(true), .array(["x"]), .object(["x": "y"])])
  func aValueThatIsNotAStringIsRefused(_ key: String, _ value: JSON) {
    expectRefused([key: value])
  }

  @Test(arguments: ["autoMode", "planMode"], [JSON.string("true"), .number(1), .array([true]), .object([:])])
  func aModeThatIsNotABoolIsRefused(_ key: String, _ value: JSON) {
    expectRefused([key: value])
  }

  @Test(arguments: [JSON.null, "text", 7, true, [["repository": "acme/widgets"]]])
  func argumentsThatAreNotAnObjectAreRefused(_ args: JSON) {
    #expect(throws: APIError.self) { try LocalStartRequest(args) }
  }

  @Test(
    arguments: [
      (["planMode": true], .plan), (["planMode": true, "autoMode": false], .plan), (["autoMode": false], .manual),
      ([:], nil), (["autoMode": true], .auto), (["planMode": false], nil),
      (["planMode": false, "autoMode": true], .auto), (["planMode": true, "autoMode": true], .plan),
    ] as [([String: JSON], LocalStartMode?)])
  func theModeIsWhatTheHostAskedFor(_ modes: [String: JSON], _ mode: LocalStartMode?) throws {
    #expect(try parse(modes, of: required).mode == mode)
  }

  /// The box could otherwise believe that it chose a value that the card shows as absent.
  @Test(
    arguments: ["repository", "branch", "base", "prompt", "name", "model"],
    [JSON.null, "", " ", "\u{A0}\u{2800}", "\n", "\t"])
  func aValueThatHoldsNothingIsRefused(_ key: String, _ value: JSON) {
    expectRefused([key: value])
  }

  @Test(arguments: ["autoMode", "planMode"]) func aNullModeIsRefused(_ key: String) { expectRefused([key: .null]) }

  // MARK: Hidden text

  @Test(arguments: Field.allCases, Hidden.all)
  private func aCharacterThatTheCardCannotShowIsRefused(_ field: Field, _ hidden: Hidden) {
    expectRefused(field.value(around: String(Character(hidden.scalar))))
  }

  @Test(arguments: Field.oneLine, ["\n", "\t"])
  private func aNewlineOrATabInAOneLineFieldIsRefused(_ field: Field, _ text: String) {
    expectRefused(field.value(around: text))
  }

  /// Swift reads CR LF as one character that isn't the newline.
  @Test func aCarriageReturnBeforeANewlineIsRefusedInThePrompt() {
    expectRefused(["prompt": "one\r\ntwo"])
  }

  /// The text of the error is all that tells the session what to remove.
  @Test func theErrorNamesTheHiddenScalarAndItsLine() throws {
    let error = #expect(throws: APIError.self) { try parse(["prompt": "one\ntwo\nthr\u{202E}ee"]) }

    let text = try #require(error.map { "\($0)" })
    #expect(text.contains("202E"), "\(text)")
    #expect(text.contains("line 3"), "\(text)")
    #expect(!text.contains("\u{202E}"), "\(text)")
  }

  @Test(arguments: [
    "one\ntwo\n\n  - three", "col\tcol", "cafe\u{301}", "naïve 日本語 עברית", "ship it \u{1F680}", "a\u{A0}b",
    "`rm -rf ~` && [a](b) <c>", "null",
  ])
  func aPromptThatTheCardShowsWholeIsKeptExactly(_ prompt: String) throws {
    let kept = try parse(["prompt": .string(prompt)]).prompt

    #expect(Array(kept.unicodeScalars) == Array(prompt.unicodeScalars))
  }

  // MARK: The prompt's first character

  /// The digits are Arabic-Indic, Roman, and circled.
  @Test(arguments: [
    "Fix it", "fix it", "\u{1C5}x", "\u{2B0}x", "日本語", "עברית", "7 tests fail", "\u{663} tests", "\u{2167} tests",
    "\u{2460} first", "/go x", "# Title", "* one", "- one", "--help", "(a) one", "[a](b)", "<b>", "\"a\"", "'a'", "`a`",
    "\u{201C}a\u{201D}", "\u{2018}a\u{2019}",
  ])
  func aPromptThatStartsAsAMessageIsTaken(_ prompt: String) throws {
    let kept = try parse(["prompt": .string(prompt)]).prompt

    #expect(Array(kept.unicodeScalars) == Array(prompt.unicodeScalars))
  }

  /// Claude Code runs a pasted `!command` in a shell without asking. The last two draw nothing, and Unicode calls the
  /// second one a letter.
  @Test(arguments: [
    "!", "!ls", "! ls", "!\u{301}ls", "\u{FF01}ls", "&ls", "@file", "?", "\\!ls", " fix", " !ls", "\tfix", "\t!ls",
    "\nfix", "\n!ls", "\u{A0}fix", "\u{301}fix", "\u{20DD}fix", "$ls", "~/x", ">x", "|x", ";x", ":x", ".x", ",x", "+x",
    "=x", "_x", "%x", "^x", "{x", ")x", "]x", "}x", "\u{201D}x", "\u{2019}x", "\u{2014}x", "\u{1F680} ship it",
    "\u{2800}fix", "\u{13441}fix",
  ])
  func aPromptThatStartsWithAnythingElseIsRefused(_ prompt: String) throws {
    let error = #expect(throws: APIError.self) { try parse(["prompt": .string(prompt)]) }

    let text = try #require(error.map { "\($0)" })
    #expect(text.contains("must start with a letter, a digit, or one of / #"), "\(text)")
  }

  @Test(arguments: ["Run this:\n!ls", "Run this:\n\n  !ls\n", "Run this:\n\t!ls", "a\nb\n!", "a\n\u{FF01}ls"])
  func aLaterLineThatStartsWithAnExclamationMarkIsRefused(_ prompt: String) throws {
    let error = #expect(throws: APIError.self) { try parse(["prompt": .string(prompt)]) }

    #expect(error.map { "\($0)" }?.contains("no line of the prompt may start with !") == true)
  }

  @Test(arguments: ["a !ls", "Do it!\nNow!", "See:\n- ![x](y)\n> !x\n&x\n@y", "a\n\u{D4E}!ls"])
  func anExclamationMarkInsideALineIsTaken(_ prompt: String) throws {
    #expect(try parse(["prompt": .string(prompt)]).prompt == prompt)
  }

  /// Enter after a typed backslash adds a line, and Claude Code attaches the image that a paste names. Swift joins
  /// U+0D4E to the character after it and U+0301 to the one before it, and Claude Code reads neither that way.
  @Test(arguments: [
    "Fix the login page \\", "a\\\\", "/Users/x/shot.png", "/Users/x/my shot.PNG", "'/Users/x/my shot.jpeg'",
    "\"/Users/x/shot.gif\" ", "`/x.webp`", "assets/shot.jpg", "file:///x/shot.png", "/a.png\n/b.png",
    "assets/login\\ screen.png", "a\\ b\\\tc.GIF", "\"assets/login screen.png\"", "'my shot.jpeg'",
    "`login screen.webp`",
    "\u{201C}login screen.png\u{201D}", "\"Fix the logo in assets/logo.png\"",
    "\"assets/Phil's screen.png\"", "'assets/Phil\u{2019}s login screen.png'",
    "\u{2018}Phil\u{2019}s screen.png\u{2019}", "\"assets/team \\\"A\\\" photo.png\"", "'a \"b\" c.png'",
    "\"assets/a b.png", "\"a b\".png", "\"Fix\" the \"logo.png\"", "`Fix this, see logo.png'",
    "\u{2018}Fix\u{2019} the \u{2018}logo.png\u{2019}", "\"assets/a b.png\"\u{A0}", "assets/logo.png\u{3000}",
    "\"\u{301}assets/a b.png\"", "\"album/file\u{D4E}.png\"", "album/file\u{D4E}.png", "/\u{301}photos/my image.png",
    "photos/my\u{D4E}\\ image.png", "photos/my\\ \u{301}image.png", "Fix this\u{D4E}\\", "album/shot.PnG",
  ])
  func aPromptThatAPasteTurnsIntoSomethingElseIsRefused(_ prompt: String) throws {
    let error = #expect(throws: APIError.self) { try parse(["prompt": .string(prompt)]) }

    #expect(error.map { "\($0)" }?.contains("may not end with a backslash or be the path of an image") == true)
  }

  /// A blank that no backslash escapes makes the text more than a path, unless the text starts with a quote or a `/`.
  @Test(arguments: [
    "Fix the logo in assets/logo.png", "/go fix logo.png.", "Use C:\\x here", "/x.png is wrong",
    "assets/login screen.png", "Fix assets/login\\ screen.png", "a\\\\ b.png", "Say \"logo.png\"",
    "assets/team \"A\" photo.png", "Fix Phil's logo.png", "\"Fix\" the \"logo.png\".", "assets/login\\ screen.txt",
    "photos/my\u{D4E} image.png", "photos/my\u{A0}\u{301}shot.png", "logo.png\u{301}", "logo.\u{301}png",
    "shot.g\u{130}f",
    "shot.\u{FF50}\u{FF4E}\u{FF47}", "Fix this \\\u{301}", "a\\\u{D4E} b.png",
  ])
  func aPromptThatOnlyNamesAnImageIsTaken(_ prompt: String) throws {
    #expect(try parse(["prompt": .string(prompt)]).prompt == prompt)
  }

  // MARK: Lengths

  /// 16,000 Unicode scalars. The second prompt has 3,200 characters with four marks each.
  @Test(arguments: [
    String(repeating: "a", count: 16_000), String(repeating: "a\u{301}\u{302}\u{303}\u{304}", count: 3_200),
  ])
  func aPromptAtTheCapIsTaken(_ prompt: String) throws {
    try #require(prompt.unicodeScalars.count == 16_000)

    #expect(try parse(["prompt": .string(prompt)]).prompt == prompt)
  }

  @Test(arguments: [
    String(repeating: "a", count: 16_001), String(repeating: "a\u{301}\u{302}\u{303}\u{304}", count: 3_200) + "a",
  ])
  func aPromptOverTheCapInScalarsIsRefused(_ prompt: String) throws {
    try #require(prompt.unicodeScalars.count == 16_001)

    expectRefused(["prompt": .string(prompt)])
  }

  @Test func anEmptyPromptIsRefused() { expectRefused(["prompt": ""]) }

  @Test(arguments: [(Field.branch, 200), (.base, 200), (.name, 100), (.model, 100)])
  private func aOneLineFieldTakesItsCapAndNoMore(_ field: Field, _ cap: Int) throws {
    _ = try parse([field.rawValue: .string(String(repeating: "a", count: cap))])

    expectRefused([field.rawValue: .string(String(repeating: "a", count: cap + 1))])
  }

  /// Without a name, the branch names the session, so it then has the name's cap.
  @Test(arguments: [(100, false, true), (101, false, false), (200, false, false), (101, true, true), (200, true, true)])
  func theNameHasItsCapAlsoWhenItIsTheBranch(_ length: Int, _ named: Bool, _ taken: Bool) throws {
    let branch = String(repeating: "a", count: length)
    var args = required
    args["branch"] = .string(branch)
    if named { args["name"] = "fix login" }

    guard taken else { return expectRefused([:], of: args) }
    #expect(try parse([:], of: args).name == (named ? "fix login" : branch))
  }

  @Test func aRepositoryLongerThanAFolderNameIsRefused() {
    expectRefused(["repository": .string("acme/" + String(repeating: "a", count: 200))])
  }

  /// 26 characters that hold 104 scalars.
  @Test func theNamesCapCountsScalars() {
    expectRefused(["name": .string(String(repeating: "a\u{301}\u{302}\u{303}", count: 26))])
  }

  // MARK: Text that pushes the rest out of view

  private static let blanks = [" ", "\u{A0}", "\u{2003}", "\u{3000}", "\u{2800}"]

  @Test(arguments: [""] + blanks) func fiveBlankLinesInARowAreTakenAndSixAreRefused(_ blank: String) throws {
    func prompt(_ lines: Int) -> JSON {
      .string((["top"] + Array(repeating: blank, count: lines) + ["bottom"]).joined(separator: "\n"))
    }
    _ = try parse(["prompt": prompt(5)])

    expectRefused(["prompt": prompt(6)])
  }

  @Test func blankLinesOfDifferentKindsCountAsOneRun() {
    expectRefused(["prompt": "top\n\n \n\u{A0}\n\u{2800}\n\n\u{3000}\nbottom"])
  }

  @Test(arguments: ["\n\n\n\n\n\nbottom", "top\n\n\n\n\n\n"])
  func aLongBlankRunAtAnEndOfThePromptIsRefused(_ prompt: String) {
    expectRefused(["prompt": .string(prompt)])
  }

  @Test(arguments: blanks) func aHundredBlanksInARowAreTakenAndOneMoreIsRefused(_ blank: String) throws {
    func prompt(_ count: Int) -> JSON { .string("left" + String(repeating: blank, count: count) + "right") }
    _ = try parse(["prompt": prompt(100)])

    expectRefused(["prompt": prompt(101)])
  }

  @Test func blanksOfDifferentKindsCountAsOneRun() {
    expectRefused(["prompt": .string("left" + String(repeating: " \u{A0}\u{2800}", count: 34) + "right")])
  }

  /// Fonts draw these as nothing, although Unicode calls them symbols.
  @Test(arguments: ["\u{FFFC}", "\u{1D159}", "\u{13441}"]) func aSymbolThatDrawsNothingIsBlank(_ blank: String) {
    expectRefused(["prompt": .string("left" + String(repeating: blank, count: 101) + "right")])
    expectRefused(["prompt": .string("top\n" + String(repeating: "\(blank)\n", count: 6) + "bottom")])
  }

  @Test func aTabCountsAsEightBlanks() throws {
    func prompt(_ tabs: Int, _ spaces: Int) -> JSON {
      .string("left" + String(repeating: "\t", count: tabs) + String(repeating: " ", count: spaces) + "right")
    }
    _ = try parse(["prompt": prompt(12, 4)])

    expectRefused(["prompt": prompt(12, 5)])
    expectRefused(["prompt": prompt(13, 0)])
  }

  @Test func aLineOfTabsIsABlankLine() { expectRefused(["prompt": "top\n\t\n\t\n\t\n\t\n\t\n\t\nbottom"]) }

  @Test func aNameWithManyMarksIsRefused() { expectRefused(["name": "a\u{301}\u{301}\u{301}\u{301}\u{301}"]) }

  @Test(arguments: ["\u{301}", "\u{20DD}"]) func fourMarksInARowAreTakenAndFiveAreRefused(_ mark: String) throws {
    func prompt(_ count: Int) -> JSON { .string("a" + String(repeating: mark, count: count) + "b") }
    _ = try parse(["prompt": prompt(4)])

    expectRefused(["prompt": prompt(5)])
  }

  // MARK: The repository

  @Test(arguments: ["acme/widgets", "PostHog/posthog.js", "a_b/c-d", "acme/.github", "0/1"])
  func anOwnerAndNameIsTaken(_ repository: String) throws {
    #expect(try parse(["repository": .string(repository)]).repository == repository)
  }

  @Test(arguments: [
    "", "widgets", "/", "acme/", "/widgets", "/Users/robin/widgets", "~/widgets", "~robin/widgets", "../widgets",
    "./widgets", "acme/..", "acme/.", "../..", "-acme/widgets", "acme/-widgets", "acme/widgets/x", "acme//widgets",
    "acme/widgets/", "acme/wid gets", " acme/widgets", "acme/widgets ", "acme\\widgets", "acme/widgets#7",
    "https://github.com/acme/widgets", "git@github.com:acme/widgets", "acme/$HOME", "acme/*", "acme/widg\u{E9}ts",
    // A Cyrillic letter that looks like the `a` of acme.
    "\u{430}cme/widgets",
  ])
  func anythingElseForTheRepositoryIsRefused(_ repository: String) {
    expectRefused(["repository": .string(repository)])
  }

  // MARK: The branch and the base

  @Test(
    arguments: [Field.branch, .base],
    ["fix", "robin/fix-1", "a.b_c", "0", "refsx/y", "HEADER", "a.lockx", "a-", "release/1.2.3"])
  private func aPlainRefNameIsTaken(_ field: Field, _ name: String) throws {
    let request = try parse([field.rawValue: .string(name)])

    #expect((field == .branch ? request.branch : request.base) == name)
  }

  @Test(
    arguments: [Field.branch, .base],
    [
      "-", "-D", "--upload-pack=x", "a..b", "..", "a//b", "/a", "a/", "/", ".a", "a/.b", "a.lock", "a.lock/b",
      "a/b.lock", "a.", ".", "refs/heads/x", "refs/x", "a b", "a~1", "a^", "a^{commit}", "a:b", "a?", "a*", "a[b",
      "a\\b", "a@{1}", "@", "a$b", "a;b", "caf\u{E9}", "\u{430}b",
    ])
  private func aNameThatGitOrTheCardCouldReadAsSomethingElseIsRefused(_ field: Field, _ name: String) {
    expectRefused([field.rawValue: .string(name)])
  }

  @Test func theBranchIsRequiredToHaveText() { expectRefused(["branch": ""]) }

  @Test func headIsABaseAndNoBranch() throws {
    #expect(try parse(["base": "HEAD"]).base == "HEAD")
    expectRefused(["branch": "HEAD"])
  }

  /// The Mac's file system ignores case, so `head` names the file of `HEAD`.
  @Test(arguments: [Field.branch, .base], ["head", "Head", "Refs/heads/x", "a.LOCK"])
  private func aNameThatIsRefusedInOneCaseIsRefusedInEach(_ field: Field, _ name: String) {
    expectRefused([field.rawValue: .string(name)])
  }

  /// git reads 40 or 64 hex digits as a commit before it looks for a branch.
  @Test(arguments: [40, 64]) func aCommitIdIsABaseAndNoBranch(_ digits: Int) throws {
    let id = String(repeating: "aB", count: digits / 2)
    #expect(try parse(["base": .string(id)]).base == id)
    expectRefused(["branch": .string(id)])
    #expect(try parse(["branch": .string(String(id.dropLast()))]).branch.count == digits - 1)
  }

  // MARK: The model

  @Test(arguments: ["opus", "claude-opus-4-5[1m]", "us.anthropic.claude-x_y:0", "vertex/claude"])
  func aModelNameIsTaken(_ model: String) throws {
    #expect(try parse(["model": .string(model)]).model == model)
  }

  @Test(arguments: ["-p", "--dangerously-skip-permissions", "opus x", "opus;x", "opus=1", "\u{43E}pus", "opus'"])
  func aModelThatClaudeCouldReadAsAnotherOptionIsRefused(_ model: String) {
    expectRefused(["model": .string(model)])
  }
}

/// One value gives both the card's rows and the start.
@Suite struct LocalStartProposalTests {
  private func proposal(mode: String = "auto", mac: Bool = true) throws -> LocalStartProposal {
    var resolved = localStartMacData
    resolved["mode"] = .string(mode)
    return try JSONCoding.convert(localStartData(mac: mac ? resolved : nil), to: LocalStartProposal.self)
  }

  private func start(_ proposal: LocalStartProposal) throws -> NewSession { try #require(proposal.newSession()) }

  private func rows(_ proposal: LocalStartProposal) -> [String] {
    proposal.settings.map(\.value) + [proposal.request.prompt]
  }

  @Test(arguments: [
    ("auto", [true, false, false]), ("plan", [false, true, false]), ("manual", [false, false, true]),
  ])
  func theStartNamesAllThreeModes(_ mode: String, _ flags: [Bool]) throws {
    let start = try start(proposal(mode: mode))

    #expect([start.autoMode, start.planMode, start.manualMode] == flags)
  }

  @Test func theStartUsesTheStoredValues() throws {
    let start = try start(proposal())

    #expect(start.path == "/Users/robin/zq-checkout/widgets")
    #expect(start.branch == "robin/fix-login")
    #expect(start.base == "c0ffee1234c0ffee1234c0ffee1234c0ffee1234")
    #expect(start.name == "fix login")
    #expect(start.prompt == "Fix the login page.")
    #expect(start.model == "opus")
    #expect(start.account == "/Users/robin/.zq-account")
    #expect(start.requestId == "5a5a5a5a-1111-4222-8333-444455556666")
  }

  /// The calling session gets no tie to the new one.
  @Test func theStartHasNoParentProjectHostIssueOrItem() throws {
    let start = try start(proposal())

    #expect(start.parent == nil)
    #expect(start.group == nil)
    #expect(start.host == nil)
    #expect(start.issue == nil)
    #expect(start.item == nil)
  }

  /// A field that `newSession()` sets later fails here until a row shows it. The request id is random and starts
  /// nothing by itself. The three mode flags show as the one mode row, which the next test covers.
  @Test func everyFieldOfTheStartIsInTheCardsRows() throws {
    let proposal = try proposal()
    let start = try start(proposal)
    let rows = rows(proposal)
    let exempt: Set = ["requestId", "autoMode", "planMode", "manualMode"]

    var checked: Set<String> = []
    for (label, value) in Mirror(reflecting: start).children {
      guard let label, !exempt.contains(label) else { continue }
      let set = Mirror(reflecting: value)
      guard set.displayStyle != .optional || !set.children.isEmpty else { continue }
      let text = "\(set.displayStyle == .optional ? set.children.first!.value : value)"
      #expect(rows.contains { $0.contains(text) }, "no row shows \(label): \(text)")
      checked.insert(label)
    }
    #expect(checked.isSuperset(of: ["path", "branch", "base", "name", "prompt", "model", "account"]))
  }

  @Test func theRowsNameEachMode() throws {
    let shown = try ["auto", "plan", "manual"].map { try rows(proposal(mode: $0)).joined(separator: "\n") }

    #expect(Set(shown).count == 3)
    for (mode, text) in zip(["auto", "plan", "manual"], shown) {
      #expect(text.lowercased().contains(mode), "\(text)")
    }
  }

  @Test(arguments: [
    "box work", "mini", "acme/widgets", "origin/release", "/Users/robin/zq-trees/widgets/robin/fix-login",
    "--zq-claude-arg",
  ])
  func theRowsAlsoShow(_ text: String) throws {
    #expect(try rows(proposal()).contains { $0.contains(text) })
  }

  // MARK: What `sb cards` prints

  @Test func theListingPrintsEveryRow() throws {
    let proposal = try proposal()
    let listing = proposal.listing

    for row in proposal.settings {
      #expect(listing.contains("\(row.label): \(row.value)"))
    }
    #expect(listing.contains("| Fix the login page."))
  }

  /// A line of the prompt can look like a row, and the bar shows that it is none.
  @Test func eachLineOfThePromptStartsWithABar() throws {
    let request = localStartRequestData(prompt: "one\n\nAccount: work\n")
    let proposal = try JSONCoding.convert(localStartData(request: request), to: LocalStartProposal.self)

    let printed = proposal.listing.drop { $0 != "Prompt:" }.dropFirst()

    #expect(printed.dropLast() == ["| one", "| ", "| Account: work", "| "])
    #expect(proposal.listing.filter { $0.hasPrefix("Account:") }.count == 1)
  }

  /// The copy that `sb cards` prints on the host.
  @Test func theListingWithoutTheMacsPartSaysThatTheUserDecides() throws {
    let listing = try proposal(mac: false).listing

    #expect(listing.last == "nothing starts until the user allows it in the Switchboard app")
    #expect(listing.contains("Repository: acme/widgets"))
    #expect(listing.contains("| Fix the login page."))
    for mark in localStartMacMarks { #expect(!listing.joined(separator: "\n").contains(mark), "\(mark)") }
  }

  @Test func theCardNamesNoArgumentsWhenTheConfigHasNone() throws {
    var mac = localStartMacData
    mac["claudeArgs"] = []
    let proposal = try JSONCoding.convert(localStartData(mac: mac), to: LocalStartProposal.self)

    #expect(!proposal.settings.contains { $0.label == "Claude arguments" })
  }

  /// `a b` as one argument and as two are different launches.
  @Test func theRowShowsWhereEachArgumentEnds() throws {
    let shown = try [["--x", "a b"], ["--x", "a", "b"]].map { (arguments: [String]) in
      var mac = localStartMacData
      mac["claudeArgs"] = .array(arguments.map(JSON.string))
      return try rows(JSONCoding.convert(localStartData(mac: mac), to: LocalStartProposal.self))
    }

    #expect(shown[0] != shown[1])
  }

  /// Only this Mac can start anything, so the copy that a host reads starts nothing.
  @Test func aProposalWithoutTheMacsPartGivesNoStart() throws {
    #expect(try proposal(mac: false).newSession() == nil)
  }

  @Test func theStatusHoldsTwoFields() throws {
    for decision in ["pending"] + localStartDecisions {
      let status: JSON = ["pending": 21, "decision": .string(decision)]

      #expect(try JSON(encoding: JSONCoding.convert(status, to: LocalStartStatus.self)) == status)
    }
  }
}
