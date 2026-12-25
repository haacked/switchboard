import Foundation
import SwitchboardCore
import Testing

/// How `sb` tells that an agent runs it. Claude Code sets `CLAUDECODE` for the commands it runs. Codex sets no
/// `CLAUDECODE`: its model's shell has `CODEX_THREAD_ID`, and in a Switchboard session `SB_SESSION_ID` as well. A
/// session's shell pane has `SB_SESSION_ID` alone, and the user types there. So sb recognizes Codex by
/// `CODEX_THREAD_ID`, never by a missing `CLAUDECODE`.
///
/// A refusing command dies before it asks sbd anything, so those tests start no sbd. The author tests read what sbd
/// stored.
@Suite(.blocking(timeLimit: .seconds(120))) struct InsideAgentAuthorTests {
  /// A session id that sbd never made. The refusals happen in sb, before any request.
  static let session = "swb_zzzzz"
  static let other = "swb_yyyyy"
  static let thread = "019a8f3e-7c41-7d22-9b61-3f0c2a5e8d17"

  /// The environment of a command, by where it runs.
  enum Shell: String, CaseIterable, Sendable, CustomTestStringConvertible {
    /// A command that Claude Code runs in a session.
    case claudeCode
    /// A command that Codex's model runs in a session, with the variables that Codex 0.172 set there.
    case codexModelShell
    /// A command with `CLAUDECODE` set but empty, as a host's shim forwards a set variable.
    case emptyClaudeCode
    /// A command that the user types in a session's shell pane.
    case shellPane

    func env(session: String, home: String) -> [String: String] {
      switch self {
      case .claudeCode: ["CLAUDECODE": "1", "SB_SESSION_ID": session]
      case .codexModelShell:
        [
          "CODEX_THREAD_ID": InsideAgentAuthorTests.thread, "CODEX_SESSION_ID": InsideAgentAuthorTests.thread,
          "CODEX_SANDBOX": "seatbelt", "CODEX_CI": "1", "CODEX_HOME": "\(home)/codex-home", "SB_SESSION_ID": session,
        ]
      case .emptyClaudeCode: ["CLAUDECODE": "", "SB_SESSION_ID": session]
      case .shellPane: ["SB_SESSION_ID": session]
      }
    }
  }

  /// Each command that sb refuses inside an agent, with the start of its refusal. The start leaves out the words
  /// "inside Claude Code", so a refusal that names another agent still matches.
  enum RefusingCommand: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case autoRemove, doneWorktree, autoMode, merge, review, draftPost, sendRunHere, decideAsk, managerNewMCP, managerEnd
    case managerModel, operatorModel, managerMCPAdd, allow, deny, answer, summarySetOther

    var args: [String] {
      let s = InsideAgentAuthorTests.session
      return switch self {
      case .autoRemove: ["auto-remove", "3"]
      case .doneWorktree: ["done-worktree", "off"]
      case .autoMode: ["auto-mode", "on"]
      case .merge: ["merge", s]
      case .review: ["review", s]
      case .draftPost: ["draft", "post", s, "1"]
      case .sendRunHere: ["send", s, "--run-here", "/go x"]
      case .decideAsk: ["decide", s, "--ask", "1", "Why this one?"]
      case .managerNewMCP: ["manager", "new", "--mcp", "grafana"]
      case .managerEnd: ["manager", "end", s]
      case .managerModel: ["manager", "model", "haiku"]
      case .operatorModel: ["operator", "model", "haiku"]
      case .managerMCPAdd: ["manager", "mcp", s, "add", "grafana"]
      case .allow: ["allow", s]
      case .deny: ["deny", s]
      case .answer: ["answer", s, "Postgres"]
      case .summarySetOther: ["summary", "set", InsideAgentAuthorTests.other]
      }
    }

    var refusal: String {
      switch self {
      case .autoRemove: "auto-remove off|DAYS needs the user"
      case .doneWorktree: "done-worktree on|off needs the user"
      case .autoMode: "auto-mode on|off needs the user"
      case .merge: "merge needs your click"
      case .review: "review needs your click"
      case .draftPost: "draft post needs your click"
      case .sendRunHere: "sb send --run-here runs a work skill in a Manager conversation for you"
      case .decideAsk: "a question to a session is the user's to ask"
      case .managerNewMCP: "manager new --mcp needs the user"
      case .managerEnd: "only the user ends a conversation"
      case .managerModel: "manager model <name> needs the user"
      case .operatorModel: "operator model <name> needs the user"
      case .managerMCPAdd: "manager mcp add and --all need the user's approval"
      case .allow: "allow answers for you"
      case .deny: "deny answers for you"
      case .answer: "answer answers for you"
      case .summarySetOther: "summary set writes only this session's card"
      }
    }
  }

  /// Runs sb with the command in the shell, against an sbd that never started.
  func run(_ command: RefusingCommand, in shell: Shell) throws -> CommandResult {
    let sbd = try Instance(startingSbd: false)
    return try sbd.run(command.args, env: shell.env(session: Self.session, home: sbd.home.path))
  }

  // MARK: Refusals

  @Test(arguments: RefusingCommand.allCases) func aCommandThatClaudeCodeRunsIsRefused(_ command: RefusingCommand)
    throws
  {
    let r = try run(command, in: .claudeCode)

    #expect(r.status != 0)
    #expect(r.stderr.contains(command.refusal), "\(r.stderr)")
  }

  /// Codex sets no `CLAUDECODE`, so `CODEX_THREAD_ID` with `SB_SESSION_ID` must mark the request as the agent's.
  @Test(arguments: RefusingCommand.allCases) func aCommandThatCodexsModelRunsInASessionIsRefused(
    _ command: RefusingCommand
  ) throws {
    let r = try run(command, in: .codexModelShell)

    #expect(r.status != 0)
    #expect(r.stderr.contains(command.refusal), "\(r.stderr)")
  }

  /// The refusals check that `CLAUDECODE` is set, whatever its value.
  @Test(arguments: RefusingCommand.allCases) func aCommandWithAnEmptyClaudeCodeIsRefused(_ command: RefusingCommand)
    throws
  {
    let r = try run(command, in: .emptyClaudeCode)

    #expect(r.status != 0)
    #expect(r.stderr.contains(command.refusal), "\(r.stderr)")
  }

  /// The user types in the shell pane, which has `SB_SESSION_ID` and neither `CLAUDECODE` nor `CODEX_THREAD_ID`.
  @Test(arguments: RefusingCommand.allCases) func aCommandTypedInASessionsShellPaneIsNotRefused(
    _ command: RefusingCommand
  ) throws {
    let r = try run(command, in: .shellPane)

    #expect(!r.stderr.contains(command.refusal), "\(r.stderr)")
  }

  // MARK: Choices

  /// The start of sbd's refusal of a choice that answers a card for the user.
  static let chooseRefusal = "choose answers a prompt, answers a report, or acts on a PR"

  /// A session with a permission card open.
  func carded(_ sbd: Instance) throws -> SessionSummary {
    let s = try sbd.new(prompt: "perm touch x")
    return try sbd.waitFor(s.id, "the card") { !$0.cards.isEmpty }
  }

  /// `choose` marks the request as an agent's whenever `CLAUDECODE` is set, and sbd refuses the allow.
  @Test(arguments: [Shell.claudeCode, .codexModelShell, .emptyClaudeCode])
  func choosingAllowFromInsideAnAgentIsRefused(_ shell: Shell) throws {
    let sbd = try Instance()
    let s = try carded(sbd)

    let r = try sbd.run(["choose", s.id, "allow"], env: shell.env(session: s.id, home: sbd.home.path))

    #expect(r.status != 0)
    #expect(r.stderr.contains(Self.chooseRefusal), "\(r.stderr)")
    #expect(try sbd.cards().count == 1)
  }

  /// A shell pane's variables don't make a terminal the app. sbd refuses its Allow, because only the app answers a
  /// card.
  @Test func choosingAllowWithAShellPanesVariablesOutsideTheAppIsRefused() throws {
    let sbd = try Instance(besideApp: true)
    let s = try carded(sbd)

    let r = try sbd.run(["choose", s.id, "allow"], env: Shell.shellPane.env(session: s.id, home: sbd.home.path))

    #expect(r.status != 0)
    #expect(r.stderr.contains(Self.chooseRefusal), "\(r.stderr)")
    #expect(try sbd.cards().count == 1)
  }

  // MARK: Authors

  /// The author that sbd records for a request from the shell. A set `CLAUDECODE` marks Claude, even when it is
  /// empty, as it does for the refusals.
  static func author(_ shell: Shell) -> Author {
    switch shell {
    case .claudeCode, .codexModelShell, .emptyClaudeCode: .claude
    case .shellPane: .you
    }
  }

  @Test(arguments: Shell.allCases) func aNoteRecordsTheAuthorOfItsShell(_ shell: Shell) throws {
    let sbd = try Instance()
    let s = try sbd.new()

    try sbd.sb(["note", s.id, "ask Alex about the cache"], env: shell.env(session: s.id, home: sbd.home.path))

    #expect(try sbd.get(s.id).notes.map(\.by) == [Self.author(shell)])
  }

  /// A session that an agent starts from inside a session is that session's child. One that the user starts in the
  /// shell pane has no parent.
  @Test(arguments: Shell.allCases) func aNewSessionFromInsideASessionHasTheParentOfItsShell(_ shell: Shell) throws {
    let sbd = try Instance()
    let parent = try sbd.new(name: "parent")

    let child = try decode(
      sbd.sb(
        ["new", "--json", "--name", "child", sbd.work], env: shell.env(session: parent.id, home: sbd.home.path)))

    #expect(child.parent == (Self.author(shell) == .claude ? parent.id : nil))
  }

  // MARK: Codex

  /// Codex's model shell outside a Switchboard session has CODEX_THREAD_ID and no SB_SESSION_ID. It is still an agent.
  @Test(arguments: RefusingCommand.allCases) func aCommandThatCodexRunsOutsideASessionIsRefused(
    _ command: RefusingCommand
  ) throws {
    let sbd = try Instance(startingSbd: false)
    let env = ["CODEX_THREAD_ID": Self.thread, "CODEX_SANDBOX": "seatbelt", "CODEX_CI": "1"]

    let r = try sbd.run(command.args, env: env)

    #expect(r.status != 0)
    #expect(r.stderr.contains(command.refusal), "\(r.stderr)")
  }

  /// What `CLAUDECODE` is in the Codex model's shell when it runs `sb allow`.
  enum InheritedClaudeCode: String, CaseIterable, Sendable, CustomTestStringConvertible {
    /// The pane has no CLAUDECODE, as sbd starts it.
    case unset
    /// The shell inherited CLAUDECODE, as from an sbd started inside Claude Code.
    case set
    /// The shell inherited an empty CLAUDECODE.
    case empty

    var shell: String {
      switch self {
      case .unset: "unset CLAUDECODE"
      case .set: "export CLAUDECODE=1"
      case .empty: "export CLAUDECODE="
      }
    }

    var testDescription: String { rawValue }
  }

  /// End to end: a Codex session's model runs `sb allow` from its own shell, through the socket-only profile, on
  /// another session's open card. sb refuses it, and the card stays open.
  @Test(arguments: InheritedClaudeCode.allCases) func aCodexSessionsModelCantAllowACard(
    _ inherited: InheritedClaudeCode
  ) throws {
    let sbd = try Instance.codexInstance(autoMode: false)
    let claude = try carded(sbd)
    let out = "\(sbd.home.path)/allow.out"
    try """
    \(inherited.shell)
    "\(Instance.bin)/sb" allow \(claude.id) >"\(out)" 2>&1
    echo "exit $?" >>"\(out)"

    """.write(toFile: "\(sbd.home.path)/allow.sh", atomically: true, encoding: .utf8)

    let s = try sbd.newCodex(try sbd.makeRepo(), prompt: "run allow")

    try sbd.waitFor(s.id, "the model's run", timeout: 30) { $0.lastReply == "Ran allow." }
    let text = try String(contentsOfFile: out, encoding: .utf8)
    #expect(text.contains(RefusingCommand.allow.refusal), "\(text)")
    #expect(!text.contains("exit 0"), "\(text)")
    #expect(try sbd.get(claude.id).cards.count == 1)
  }
}
