import Foundation
import SwitchboardCore
import Testing

/// Golden tests of a Codex session's launch: H8 (embedded, --no-daemon), H9 and H11 (hooks passed and trusted with
/// -c, the repo pre-trusted with an inline table, --approve-for-me in auto mode only), and the 2026-12-02 answer
/// (the socket-only permission profile, never network access). Each test reads the words of claude.sh, which sbd
/// writes to keep the bytes of every word, and checks them against the arguments that the codex stub received.
/// They pin what the plan decides and check the rest as properties, so the order of flags and the hooks' timeouts
/// stay free.
@Suite(.blocking(timeLimit: .seconds(180))) struct CodexLaunchGoldenTests {
  let conversations = ManagerConversationsTests()
  let golden = LaunchGoldenTests()

  /// Flags that would run untrusted hooks, skip the reviewer or the sandbox, or replace the permission profile.
  static let forbiddenFlags: Set = [
    "--dangerously-bypass-hook-trust", "--dangerously-bypass-approvals-and-sandbox", "--yolo", "--full-auto", "-s",
    "--sandbox",
  ]

  /// The events whose hooks sbd needs for a Codex session.
  static let neededEvents: Set = [
    "SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse", "Stop", "SubagentStart",
    "SubagentStop", "Interrupt",
  ]

  /// The permission profile that lets the model's shell reach only the socket.
  static func socketProfile(_ socket: String) -> String {
    #"{sb={extends=":workspace",network={enabled=true,unix_sockets={"\#(socket)"="allow"}}}}"#
  }

  // MARK: Helpers

  /// The words of the session's latest launch. It requires that claude.sh holds the codex stub and exactly the words
  /// that the stub received.
  func words(_ sbd: Instance, _ s: SessionSummary) throws -> CodexWords {
    let script = try conversations.scriptArgs(sbd, s.id)
    let launched = try #require(sbd.codexLaunches().last, "codex never ran")
    try #require(script == [Instance.codexStub] + launched, "claude.sh: \(script)\ncodex got: \(launched)")
    return CodexWords(words: script)
  }

  /// A Codex session in a new repo whose first turn, for "hello", ended, and the words of its launch.
  func firstLaunch(autoMode: Bool = true, _ flags: [String] = []) throws -> (
    sbd: Instance, session: SessionSummary, repo: String, words: CodexWords
  ) {
    let sbd = try Instance.codexInstance(autoMode: autoMode)
    let repo = try sbd.makeRepo("widgets")
    let s = try sbd.idleCodex(repo, flags)
    return (sbd, s, repo, try words(sbd, s))
  }

  /// Stops the idle session, sends it `text`, which resumes it, waits for the reply, and returns the new launch.
  func resume(_ sbd: Instance, _ s: SessionSummary, with text: String = "again") throws -> CodexWords {
    let before = sbd.codexLaunches().count
    try sbd.stop(s.id)
    try sbd.sb("send", s.id, text)
    _ = try sbd.waitFor("the resumed launch", timeout: 30, fetch: { sbd.codexLaunches().count }) { $0 > before }
    try sbd.waitFor(s.id, "the reply after the resume", timeout: 30) { $0.lastReply == "Done: \(text)" }
    return try words(sbd, s)
  }

  // MARK: The command

  @Test func aCodexLaunchRunsEmbeddedWithNoDaemonOnce() throws {
    let launch = try firstLaunch()

    #expect(launch.words.words.filter { $0 == "--no-daemon" }.count == 1, "\(launch.words.words)")
  }

  @Test func theFirstPromptIsTheLastWord() throws {
    let launch = try firstLaunch()

    #expect(launch.words.words.last == "hello")
  }

  /// A Claude model name would make codex fail. Without a model, codex uses the account's own default.
  @Test func aCodexLaunchWithoutAModelPassesNoClaudeModel() throws {
    let launch = try firstLaunch()

    let model = launch.words.value(after: "-m", "--model") ?? ""
    let claudeModel = ["opus", "sonnet", "haiku"].contains(model) || model.hasPrefix("claude")
    #expect(!claudeModel, "\(model)")
    #expect(!launch.words.words.contains("opus"))
  }

  @Test func aModelReachesCodex() throws {
    let launch = try firstLaunch(["--model", "gpt-5.1-codex"])

    #expect(launch.words.value(after: "-m", "--model") == "gpt-5.1-codex")
  }

  // MARK: Hooks

  @Test func sbdPassesAHookForEachEventThatItFolds() throws {
    let launch = try firstLaunch()

    let events = launch.words.hooks.map(\.event)
    #expect(Self.neededEvents.isSubset(of: Set(events)), "\(events)")
    #expect(Set(events).isSubset(of: Set(CodexHook.events)), "\(events)")
    #expect(Set(events).count == events.count, "\(events)")
  }

  /// Each hook runs the `sb hook` beside the sbd that the test started, which is this build's.
  @Test func everyHookRunsThisBuildsSbHook() throws {
    let launch = try firstLaunch()
    let sb = "\(try SbAsApp.folder())/sb"

    for hook in launch.words.hooks {
      #expect(hook.command.contains(sb), "\(hook.event): \(hook.command)")
      #expect(hook.command.split(separator: " ").contains("hook"), "\(hook.event): \(hook.command)")
    }
  }

  /// H9 (b): `hooks.state` trusts each hook under its key with the hash of the exact command and timeout that the
  /// launch passes. CodexTests checked this hash against codex's own.
  @Test func everyHookIsTrustedWithTheHashOfItsOwnCommandAndTimeout() throws {
    let launch = try firstLaunch()

    let trusted = launch.words.trustedHashes
    try #require(!launch.words.hooks.isEmpty)
    for hook in launch.words.hooks {
      #expect(trusted[hook.key()] == hook.trustedHash, "\(hook.event): \(trusted[hook.key()] ?? "no trust")")
    }
  }

  /// codex clamps SessionEnd and Interrupt hooks to 3 s and warns at start about a longer timeout.
  @Test func theShortEventsGetATimeoutThatCodexKeeps() throws {
    let launch = try firstLaunch()

    for hook in launch.words.hooks where CodexHook.shortEvents.contains(hook.event) {
      #expect(hook.timeout.map { $0 <= 3 } == true, "\(hook.event): \(hook.timeout.map(String.init) ?? "none")")
    }
  }

  // MARK: Repo trust

  /// codex ignores the dotted form `projects."<path>".trust_level`, because the path's dots break the key.
  @Test func theRepoIsPreTrustedByItsRealPathWithAnInlineTable() throws {
    let launch = try firstLaunch()

    let projects = try #require(launch.words.config("projects"), "\(launch.words.configs)")
    #expect(CodexWords.compact(projects) == #"{"\#(real(launch.repo))"={trust_level="trusted"}}"#)
    #expect(!launch.words.configs.contains { $0.hasPrefix("projects.") }, "\(launch.words.configs)")
  }

  /// codex resolves a linked worktree to its main checkout, so the trust names that checkout.
  @Test func aLinkedWorktreeIsPreTrustedAsItsMainCheckout() throws {
    let sbd = try Instance.codexInstance(autoMode: true)
    let repo = try sbd.makeRepo("widgets")
    let tree = try sbd.addWorktree(repo, "kid")

    let s = try sbd.idleCodex(tree)

    let projects = try #require(try words(sbd, s).config("projects"))
    #expect(CodexWords.compact(projects) == #"{"\#(real(repo))"={trust_level="trusted"}}"#)
  }

  // MARK: The sandbox

  @Test func theSandboxIsTheSocketOnlyPermissionProfile() throws {
    let launch = try firstLaunch()

    let w = launch.words
    #expect(w.config("features.network_proxy") == "true")
    #expect(w.config("default_permissions") == #""sb""#)
    let profile = CodexWords.compact(try #require(w.config("permissions"), "\(w.configs)"))
    let home = launch.sbd.home.path
    #expect(
      [Self.socketProfile("\(home)/sbd.sock"), Self.socketProfile("\(real(home))/sbd.sock")].contains(profile),
      "\(profile)")
  }

  /// The profile replaces -s. Network access would open the internet to the model's commands.
  @Test func theSandboxNeitherPassesAModeNorOpensTheNetwork() throws {
    let launch = try firstLaunch()

    let w = launch.words
    #expect(w.value(after: "-s", "--sandbox") == nil, "\(w.words)")
    #expect(!w.configs.contains { $0.contains("network_access") || $0.hasPrefix("sandbox_mode") }, "\(w.configs)")
  }

  // MARK: Instructions

  /// The decoded value of the launch's `-c developer_instructions=`, a TOML basic string.
  func instructions(_ w: CodexWords) throws -> String {
    let value = try #require(w.config("developer_instructions"), "\(w.configs)")
    return try #require(JSON.parse(value)?.string, "not a TOML basic string: \(value)")
  }

  /// The triage prompt reaches codex as its developer instructions, without the rules that name AskUserQuestion,
  /// a tool that Codex lacks.
  @Test func theTriagePromptIsTheDeveloperInstructionsWithoutAskUserQuestion() throws {
    let sbd = try Instance.codexInstance(
      autoMode: true, config: ["triage": ["systemPrompt": .string(TriageSettings().systemPrompt)]])

    let s = try sbd.idleCodex(try sbd.makeRepo("widgets"))

    let text = try instructions(try words(sbd, s))

    #expect(text == TriageSettings().systemPrompt(for: .codex))
    #expect(!text.contains("AskUserQuestion"))
  }

  /// The words go through claude.sh, so codex gets each byte of the prompt as config.json holds it.
  @Test func aCustomTriagePromptReachesCodexByteForByte() throws {
    let prompt = "Use é and ü, \"quotes\", a \\ backslash, a / slash,\na new line, and\ta tab."
    let sbd = try Instance.codexInstance(autoMode: true, config: ["triage": ["systemPrompt": .string(prompt)]])

    let s = try sbd.idleCodex(try sbd.makeRepo("widgets"))

    _ = try words(sbd, s)
    // The stub's log holds the bytes that codex got. Reading claude.sh back through Process would decompose them.
    let text = try instructions(CodexWords(words: try #require(sbd.codexLaunches().last)))
    #expect(Array(text.utf8) == Array(prompt.utf8))
  }

  // MARK: Permission modes

  /// Auto mode maps to the reviewer, which approves inside the sandbox.
  @Test func autoModePassesApproveForMe() throws {
    let launch = try firstLaunch(autoMode: true)

    #expect(launch.words.words.filter { $0 == "--approve-for-me" }.count == 1, "\(launch.words.words)")
  }

  enum ManualShape: String, CaseIterable, Sendable, CustomTestStringConvertible {
    /// config.json's autoMode is off.
    case configOff
    /// config.json's autoMode is on, and `sb new --no-auto` turns it off for the session.
    case noAutoFlag

    var testDescription: String { rawValue }
  }

  /// Manual mode passes no approval flag, so the account's config.toml decides.
  @Test(arguments: ManualShape.allCases) func manualModePassesNoApprovalFlag(_ shape: ManualShape) throws {
    let launch = shape == .configOff ? try firstLaunch(autoMode: false) : try firstLaunch(autoMode: true, ["--no-auto"])

    let w = launch.words
    #expect(!w.words.contains("--approve-for-me"), "\(w.words)")
    #expect(w.value(after: "-a", "--ask-for-approval") == nil, "\(w.words)")
  }

  enum LaunchShape: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case auto, manual, resume
    var testDescription: String { rawValue }
  }

  /// Risk 5: with the repo pre-trusted, a bypass of hook trust would run the repo's own .codex hooks unreviewed.
  @Test(arguments: LaunchShape.allCases) func noLaunchBypassesHookTrustTheReviewerOrTheSandbox(_ shape: LaunchShape)
    throws
  {
    let launch = try firstLaunch(autoMode: shape != .manual)
    let w = shape == .resume ? try resume(launch.sbd, launch.session) : launch.words

    #expect(Set(w.words).isDisjoint(with: Self.forbiddenFlags), "\(w.words)")
    #expect(!w.configs.contains { $0.contains("network_access") }, "\(w.configs)")
  }

  // MARK: Resume

  /// H10: the thread id that SessionStart reported is the one that `codex resume` opens, with the same flags. codex
  /// takes the flags before or after the subcommand.
  @Test func aResumeRunsCodexResumeOnTheThreadWithTheFirstLaunchsFlags() throws {
    let launch = try firstLaunch()
    let thread = try launch.sbd.codexThread(in: launch.repo)

    let resumed = try resume(launch.sbd, launch.session).words

    let at = try #require(resumed.firstIndex(of: "resume"), "\(resumed)")
    #expect(resumed.dropFirst(at + 1).first == thread, "\(resumed)")
    #expect(resumed.last == "again")
    var flags = resumed
    flags.removeSubrange(at...(at + 1))
    #expect(Array(flags.dropLast()) == Array(launch.words.words.dropLast()))
  }

  /// codex starts no thread before the first prompt, so a session stopped before one has no thread to resume.
  @Test func aStopBeforeTheFirstPromptStartsAFreshThreadOnTheNextMessage() throws {
    let sbd = try Instance.codexInstance(autoMode: true)
    let repo = try sbd.makeRepo("widgets")
    let s = try sbd.newCodex(repo)
    try sbd.stop(s.id)

    try sbd.sb("send", s.id, "hello")
    try sbd.waitFor(s.id, "the reply", timeout: 30) { $0.lastReply == "Done: hello" }

    let w = try words(sbd, s)
    #expect(!w.words.contains("resume"), "\(w.words)")
    #expect(!w.words.contains(""), "\(w.words)")
    #expect(sbd.codexThreads().count == 1)
  }

  // MARK: Environment

  /// The variables that sbd gives a Codex launch, by name, from the pane's tmux environment or what codex got.
  func expectCodexVariables(
    _ sbd: Instance, _ id: String, _ env: [String: String], sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let owned = golden.owned(env)
    #expect(owned["SB_SESSION_ID"] == id, sourceLocation: sourceLocation)
    #expect(owned["SB_HOME"] == sbd.home.path, sourceLocation: sourceLocation)
    #expect(
      [sbd.codexHome, real(sbd.codexHome)].contains(owned["CODEX_HOME"] ?? ""), "\(owned)",
      sourceLocation: sourceLocation)
    #expect(owned["CLAUDE_CONFIG_DIR"] == nil, "\(owned)", sourceLocation: sourceLocation)
    #expect(owned["CLAUDECODE"] == nil, "\(owned)", sourceLocation: sourceLocation)
  }

  @Test func theFirstLaunchsPaneSetsCodexHomeAndNoClaudeVariable() throws {
    let launch = try firstLaunch()

    expectCodexVariables(launch.sbd, launch.session.id, try golden.paneEnv(launch.sbd, launch.session.id))
  }

  /// tmux keeps a resumed pane's variables only in the new program, so this reads what the codex stub got.
  @Test func aResumedCodexGetsCodexHomeAndNoClaudeVariable() throws {
    let launch = try firstLaunch()

    _ = try resume(launch.sbd, launch.session)

    expectCodexVariables(launch.sbd, launch.session.id, try #require(launch.sbd.codexEnvironments().last))
  }
}
