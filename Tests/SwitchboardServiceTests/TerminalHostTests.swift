import Foundation
import SwitchboardCore
import TestHomes
import Testing

@testable import SwitchboardService

@Suite struct TerminalHostTests {
  @Test func readsTmuxsOwnNoServerReportsAsNoServer() {
    #expect(TerminalHost.isNoServer(APIError("tmux list-panes: no server running on /tmp/s")))
    #expect(
      TerminalHost.isNoServer(APIError("tmux list-panes: error connecting to /tmp/s (No such file or directory)")))
  }

  @Test(.enabled(if: findExecutable("tmux") != nil))
  func readsTheErrorThatARealTmuxPrintsForAMissingSocketAsNoServer() throws {
    let tmux = try #require(findExecutable("tmux"))
    let socket = "/tmp/sb-\(getpid())-none/s"
    let r = try runCommand(tmux, ["-S", socket, "list-panes", "-a"])
    #expect(r.status != 0)
    // TerminalHost.run reports a failed tmux command in this form.
    let error = APIError("tmux list-panes: \(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
    #expect(TerminalHost.isNoServer(error))
  }

  @Test func doesNotReadOtherFailuresAsNoServer() {
    #expect(!TerminalHost.isNoServer(APIError("tmux list-panes: error connecting to /tmp/s (Permission denied)")))
    // Starting tmux failed, as with a missing binary. tmux never ran, so it reported nothing about a server.
    #expect(!TerminalHost.isNoServer(APIError("tmux list-panes: /tmp/tmux.conf: No such file or directory")))
    #expect(!TerminalHost.isNoServer(CocoaError(.fileNoSuchFile)))
    #expect(!TerminalHost.isNoServer(APIError("The file doesn't exist: No such file or directory")))
  }

  @Test func readsOnlyANewSessionDuplicateAsADuplicateSession() {
    #expect(TerminalHost.isDuplicateSession(APIError("tmux new-session: duplicate session: a")))
    #expect(!TerminalHost.isDuplicateSession(APIError("tmux new-session: no server running on /tmp/s")))
    #expect(!TerminalHost.isDuplicateSession(APIError("tmux respawn-pane: duplicate session: a")))
    #expect(!TerminalHost.isDuplicateSession(CocoaError(.fileNoSuchFile)))
  }
}

@Suite struct TerminalHostCreateTests {
  private func host() throws -> TerminalHost {
    try TerminalHost(home: Home(path: try TestHome.make()), config: Config())
  }

  private func stop(_ host: TerminalHost) {
    _ = try? TestHome.reap((host.socket as NSString).deletingLastPathComponent)
  }

  private func waitUntil(_ what: String, _ ok: () -> Bool) throws {
    for _ in 0..<100 {
      if ok() { return }
      usleep(100_000)
    }
    throw APIError("timed out waiting for \(what)")
  }

  @Test(.enabled(if: findExecutable("tmux") != nil), .timeLimit(.minutes(1)))
  func createLeavesARunningPaneRunning() throws {
    let host = try host()
    defer { stop(host) }
    try host.create("a", cwd: "/tmp", env: [:], command: "sleep 60")
    let pid = try #require(try host.checkedPanes()["a"]).pid
    try host.create("a", cwd: "/tmp", env: [:], command: "sleep 60")
    #expect((try? host.checkedPanes())?["a"]?.pid == pid)
  }

  /// A tmux server that started before the hyperlinks feature existed never rereads tmux.conf, so starting sbd
  /// again adds the feature to it, once.
  @Test(.enabled(if: findExecutable("tmux") != nil), .timeLimit(.minutes(1)))
  func startingAgainAddsHyperlinksToARunningServerOnce() throws {
    let tmux = try #require(findExecutable("tmux"))
    let dir = try TestHome.make()
    let first = try TerminalHost(home: Home(path: dir), config: Config())
    defer { stop(first) }
    let old = try runCommand(tmux, ["-S", first.socket, "-f", "/dev/null", "new-session", "-d", "sleep 60"])
    #expect(old.status == 0, "\(old.stderr)")
    #expect(try !first.run(["show-options", "-s", "terminal-features"]).contains("hyperlinks"))
    _ = try TerminalHost(home: Home(path: dir), config: Config())
    let again = try TerminalHost(home: Home(path: dir), config: Config())
    let features = try again.run(["show-options", "-s", "terminal-features"])
    #expect(features.components(separatedBy: "hyperlinks").count == 2)
  }

  @Test(.enabled(if: findExecutable("tmux") != nil), .timeLimit(.minutes(1)))
  func createStartsADeadPaneAgain() throws {
    let host = try host()
    defer { stop(host) }
    try host.create("a", cwd: "/tmp", env: [:], command: "true")
    try waitUntil("the pane to exit") { (try? host.checkedPanes())?["a"]?.dead == true }
    try host.create("a", cwd: "/tmp", env: [:], command: "sleep 60")
    #expect((try? host.checkedPanes())?["a"]?.dead == false)
  }
}

/// How a host's answer to a command is lost.
enum LostAnswer: CaseIterable {
  case linkDropped, timedOut
}

/// Records each command instead of running it. A command with an argument in `failing` exits 1, and one with the
/// argument in `losing` gets no answer. The `nth` command with the argument in `refusing` is not sent. `if-shell`
/// prints `typing`.
private final class RecordingMachine: InertMachine, @unchecked Sendable {
  private let lock = NSLock()
  private let failing: Set<String>
  private let inCopyMode: Bool
  private let screen: String?
  private let display: String?
  private let typing: String
  private let losing: (arg: String, loss: LostAnswer)?
  private let refusing: (arg: String, nth: Int)?
  private var recorded: [(executable: String, args: [String], env: [String: String]?, input: Data?)] = []

  init(
    failing: Set<String> = ["failing"], inCopyMode: Bool = false, screen: String? = nil, display: String? = nil,
    typing: String = "typed\n", losing: (arg: String, loss: LostAnswer)? = nil,
    refusing: (arg: String, nth: Int)? = nil
  ) {
    self.refusing = refusing
    self.typing = typing
    self.losing = losing
    self.failing = failing
    self.inCopyMode = inCopyMode
    self.screen = screen
    self.display = display
  }

  var commands: [(executable: String, args: [String], env: [String: String]?, input: Data?)] {
    lock.withLock { recorded }
  }

  func run(
    _ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?
  ) throws -> CommandResult {
    lock.withLock { recorded.append((executable, args, env, input)) }
    if let refusing, args.contains(refusing.arg),
      commands.count(where: { $0.args.contains(refusing.arg) }) == refusing.nth
    {
      throw HostCommandNotSent(description: "the host's shell is closed")
    }
    if let losing, args.contains(losing.arg) {
      if losing.loss == .linkDropped { throw APIError("the link dropped") }
      return CommandResult(status: 143, stdout: "", stderr: "", timedOut: true)
    }
    if !failing.isDisjoint(with: args) {
      return CommandResult(status: 1, stdout: "", stderr: "no such command\n")
    }
    if args.contains("if-shell") { return CommandResult(status: 0, stdout: typing, stderr: "") }
    if let screen, args.contains("capture-pane") { return CommandResult(status: 0, stdout: screen, stderr: "") }
    if args.contains("display-message") || args.contains("list-panes") {
      return CommandResult(status: 0, stdout: display ?? (inCopyMode ? "1\n" : "0\n"), stderr: "")
    }
    return CommandResult(status: 0, stdout: "out", stderr: "")
  }
}

@Suite struct TerminalHostMachineTests {
  @Test func runsEveryTmuxCommandOnItsMachine() throws {
    var template = Array("/tmp/sbh.XXXXXX".utf8CString)
    let dir = String(cString: try #require(mkdtemp(&template)))
    defer { try? FileManager.default.removeItem(atPath: dir) }
    var config = Config()
    config.tmux = "/bin/sh"
    let machine = RecordingMachine()
    let host = try TerminalHost(home: Home(path: dir), config: config, machine: machine)
    let before = machine.commands.count

    #expect(try host.run(["load-buffer", "-"], input: Data("hi".utf8)) == "out")

    let command = try #require(machine.commands.last)
    #expect(machine.commands.count == before + 1)
    #expect(command.executable == "/bin/sh")
    #expect(command.args == ["-S", "\(dir)/tmux.sock", "-f", "\(dir)/tmux.conf", "load-buffer", "-"])
    #expect(command.env?["TERM"] == "xterm-256color")
    #expect(command.input == Data("hi".utf8))
  }

  @Test func reportsWhatTheMachinesTmuxPrintedWhenItFails() throws {
    var template = Array("/tmp/sbh.XXXXXX".utf8CString)
    let dir = String(cString: try #require(mkdtemp(&template)))
    defer { try? FileManager.default.removeItem(atPath: dir) }
    var config = Config()
    config.tmux = "/bin/sh"
    let host = try TerminalHost(home: Home(path: dir), config: config, machine: RecordingMachine())

    let error = #expect(throws: APIError.self) { try host.run(["failing"]) }
    #expect(error?.description == "tmux failing: no such command")
  }

  /// tmux drops a program's OSC 8 links unless the outer terminal has the hyperlinks feature, and a dropped link
  /// can't be clicked in the app. The config is real tmux input here, so a tmux that rejects the line fails the test.
  @Test(.enabled(if: findExecutable("tmux") != nil))
  func theConfigPassesOSC8LinksThrough() throws {
    let tmux = try #require(findExecutable("tmux"))
    let dir = try TestHome.make()
    defer { _ = try? TestHome.reap(dir) }
    try TerminalHost.configText.write(toFile: "\(dir)/c", atomically: true, encoding: .utf8)
    let socket = "\(dir)/s"
    let started = try runCommand(tmux, ["-S", socket, "-f", "\(dir)/c", "new-session", "-d", "sleep 30"])
    #expect(started.status == 0, "\(started.stderr)")
    let features = try runCommand(tmux, ["-S", socket, "show-options", "-s", "terminal-features"])
    #expect(features.stdout.contains("xterm-256color:hyperlinks"))
  }
}

@Suite struct TerminalHostPasteTests {
  private struct TmuxCommand: Equatable {
    var args: [String]
    var input: String?

    init(_ args: [String], input: String? = nil) {
      self.args = args
      self.input = input
    }
  }

  private static let readMode = TmuxCommand(["display-message", "-p", "-t", "=a:", "#{pane_in_mode}"])
  private static let cancelMode = TmuxCommand(["send-keys", "-t", "=a:", "-X", "cancel"])
  private static let pasteBuffer = TmuxCommand(["paste-buffer", "-p", "-d", "-b", "sb-a", "-t", "=a:"])
  private static let deleteHeld = TmuxCommand(["delete-buffer", "-b", "sb-held-a"])
  private static let enter = TmuxCommand(["send-keys", "-t", "=a:", "Enter"])

  private static func loadBuffer(_ text: String) -> TmuxCommand {
    TmuxCommand(["load-buffer", "-b", "sb-a", "-"], input: text)
  }

  private static func loadHeld(_ text: String) -> TmuxCommand {
    TmuxCommand(["load-buffer", "-b", "sb-held-a", "-"], input: text)
  }

  private func host(_ machine: RecordingMachine) -> TerminalHost {
    TerminalHost(
      tmux: "/bin/sh", socket: "/tmp/s", conf: "/tmp/c", shell: "/bin/sh", baseEnv: [:], timeout: nil,
      machine: machine)
  }

  /// The recorded commands without the `-S` and `-f` options that start each one.
  private func commands(_ machine: RecordingMachine) -> [TmuxCommand] {
    machine.commands.map { command in
      TmuxCommand(Array(command.args.dropFirst(4)), input: command.input.map { String(decoding: $0, as: UTF8.self) })
    }
  }

  // MARK: screenAndCursor

  private static let format =
    "cursor #{cursor_flag} #{cursor_y} #{session_windows} #{window_panes} paste#{bracket_paste_flag} #{pane_id} "
    + "pid#{pane_pid} dead#{pane_dead} mode#{pane_in_mode} off#{pane_input_off} x#{cursor_x} "
    + "own#{==:#{@sb-pane},#{session_name} #{pane_pid}}"
  private static let rest = "pid77 dead0 mode0 off0 x2 own1"
  private static let modes = "cursor 1 2 1 1 paste1 %3 \(rest)"

  private func capture(_ modes: String = modes) throws -> TerminalHost.PromptCapture {
    try host(RecordingMachine(screen: "\(modes)\none\n\(modes)\n")).screenAndCursor("a")
  }

  @Test func readsTheScreenAndTheCursorInOneCall() throws {
    let machine = RecordingMachine(screen: "\(Self.modes)\none\n\n❯\n\n\(Self.modes)\n")

    let capture = try host(machine).screenAndCursor("a")

    #expect(capture.text == "one\n\n❯\n")
    #expect(capture.cursorRow == 2)
    #expect(capture.paneId == "%3")
    #expect(capture.pid == 77)
    #expect(capture.process == "%3 77")
    #expect(capture.modes == Self.modes)
    #expect(!capture.dead)
    #expect(capture.takesKeys)
    #expect(capture.ownPane)
    let cursor = ["display-message", "-p", "-t", "=a:", Self.format]
    #expect(
      commands(machine) == [TmuxCommand(cursor + [";", "capture-pane", "-p", "-e", "-t", "=a:", ";"] + cursor)])
  }

  @Test func aHiddenCursorHasNoRow() throws {
    #expect(try capture("cursor 0 2 1 1 paste1 %3 \(Self.rest)").cursorRow == nil)
  }

  /// The windows of the tmux session, the panes of its window, and what tmux prints for the pane's bracketed paste.
  /// A tmux before 3.7 prints nothing for it. `type-held` types only into a sole pane, and types a text of several
  /// lines only with bracketed paste.
  @Test(arguments: [
    ("1 1 paste1", true, true), ("2 1 paste1", false, true), ("1 2 paste1", false, true), ("2 2 paste1", false, true),
    ("1 1 paste0", true, false), ("1 1 paste", true, false), ("2 1 paste0", false, false),
  ])
  func readsWhetherThePaneIsAloneAndHasBracketedPaste(_ modes: String, solePane: Bool, bracketedPaste: Bool) throws {
    let capture = try capture("cursor 1 2 \(modes) %3 \(Self.rest)")

    #expect(capture.solePane == solePane)
    #expect(capture.bracketedPaste == bracketedPaste)
  }

  /// tmux 3.8 prints no pid for a pane whose program exited, and -1 for a pane that got no terminal. A tmux that
  /// lacks a variable prints nothing for it.
  @Test(
    arguments: [
      ("pid77 dead0 mode0 off0", 77, false, true), ("pid77 dead1 mode0 off0", 77, true, true),
      ("pid dead1 mode0 off0", nil, true, true), ("pid dead0 mode0 off0", nil, true, true),
      ("pid-1 dead0 mode0 off0", nil, true, true), ("pid77 dead mode0 off0", 77, true, true),
      ("pid77 dead0 mode1 off0", 77, false, false), ("pid77 dead0 mode0 off1", 77, false, false),
      ("pid77 dead0 mode off0", 77, false, false), ("pid77 dead0 mode0 off", 77, false, false),
    ] as [(String, Int?, Bool, Bool)])
  func readsWhetherThePanesProgramRunsAndGetsKeys(_ modes: String, pid: Int?, dead: Bool, takesKeys: Bool) throws {
    let capture = try capture("cursor 1 2 1 1 paste1 %3 \(modes) x2 own1")

    #expect(capture.pid == pid)
    #expect(capture.process == pid.map { "%3 \($0)" })
    #expect(capture.dead == dead)
    #expect(capture.takesKeys == takesKeys)
  }

  /// A cut screen can lack the dialog below the prompt box. `typeHeld` puts the line of modes in a tmux format and in
  /// a quoted command, so a line with a character that could end either is an error too.
  @Test(
    arguments: [
      "", "\n", "one\ntwo\n", "\(modes)\n", "\(modes)\none\n", "\(modes)\none\ncursor 1",
      "\(modes)\n\(modes)\n",
      "\(modes)\none\n\(modes)", "\(modes)\none\ncursor 1 3 1 1 paste1 %3 \(rest)\n", "cursor  \none\ncursor  \n",
      "cursor 1 2\none\ncursor 1 2\n", "cursor 1 2 1 1\none\ncursor 1 2 1 1\n",
      "cursor 1 2 1 1 paste1\none\ncursor 1 2 1 1 paste1\n", "cursor 1 2 1 1 paste1 3\none\ncursor 1 2 1 1 paste1 3\n",
      "cursor 1 2 1 1 paste1 %3\none\ncursor 1 2 1 1 paste1 %3\n",
      "cursor 1 2 1 1 paste1 %3 pid77 dead0 mode0 off0\none\ncursor 1 2 1 1 paste1 %3 pid77 dead0 mode0 off0\n",
      "cursor 1 2 1 1 paste1 %3 pid77 dead0 mode0 off0 x2\none\ncursor 1 2 1 1 paste1 %3 pid77 dead0 mode0 off0 x2\n",
    ]
      + ["%3' pid77", "%3 pid7,7", "%3 pid7}7", "%3 pid7#7", "%3 pid7;7", "%3 pid7\"7", "%3x pid77", "%3 77"].map {
        let line = "cursor 1 2 1 1 paste1 \($0) dead0 mode0 off0 x2 own1"
        return "\(line)\none\n\(line)\n"
      })
  func aCutOrUnsafeScreenReadIsAnError(_ output: String) {
    #expect(throws: APIError.self) { try host(RecordingMachine(screen: output)).screenAndCursor("a") }
  }

  /// What tmux prints for a pane that names this tmux session, one that names another or none, and a tmux that
  /// can't compare.
  @Test(arguments: [("own1", true), ("own0", false), ("own", false)])
  func readsWhetherThePaneNamesItsTmuxSession(_ own: String, ownPane: Bool) throws {
    #expect(try capture("cursor 1 2 1 1 paste1 %3 pid77 dead0 mode0 off0 x2 \(own)").ownPane == ownPane)
  }

  // MARK: paste

  @Test(
    arguments: [
      ("hello", nil, ["hello"]),
      ("hello", "", ["hello"]),
      ("hello", "/tmp/a.png", ["hello", "/tmp/a.png"]),
      ("", "/tmp/a.png", ["/tmp/a.png"]),
      ("", nil, []),
    ] as [(String, String?, [String])])
  func pastesEachPartThatIsNotEmptyThenPressesEnter(text: String, attachments: String?, parts: [String]) throws {
    let machine = RecordingMachine()

    try host(machine).paste("a", text, attachments: attachments)

    let pasted = parts.flatMap { [Self.loadBuffer($0), Self.pasteBuffer] }
    #expect(commands(machine) == [Self.readMode] + pasted + [Self.enter])
  }

  @Test func pasteLeavesCopyModeOnceBeforeAllParts() throws {
    let machine = RecordingMachine(inCopyMode: true)

    try host(machine).paste("a", "hello", attachments: "/tmp/a.png")

    #expect(
      commands(machine) == [
        Self.readMode, Self.cancelMode, Self.loadBuffer("hello"), Self.pasteBuffer, Self.loadBuffer("/tmp/a.png"),
        Self.pasteBuffer, Self.enter,
      ])
  }

  @Test(arguments: ["load-buffer", "paste-buffer"])
  func pastePressesNoEnterWhenACommandFails(failing: String) {
    let machine = RecordingMachine(failing: [failing])

    let error = #expect(throws: APIError.self) {
      try host(machine).paste("a", "hello", attachments: "/tmp/a.png")
    }

    #expect(error?.description == "tmux \(failing): no such command")
    #expect(!commands(machine).contains(Self.enter))
  }

  // MARK: A paste with a mark

  private static let mark = "12-345"

  /// One tmux call presses Enter and saves the mark, so the mark is there exactly when Enter ran.
  @Test func aPasteWithAMarkSavesItInTheCommandThatPressesEnter() throws {
    let machine = RecordingMachine()

    try host(machine).paste("a", "hello", mark: Self.mark)

    let enter = TmuxCommand(Self.enter.args + [";", "set-option", "-t", "=a:", "@sb-entered", Self.mark])
    #expect(commands(machine) == [Self.readMode, Self.loadBuffer("hello"), Self.pasteBuffer, enter])
  }

  @Test(arguments: ["paste-buffer", "Enter"], LostAnswer.allCases)
  func aLostAnswerToACommandThatTypesIsAnUnansweredPaste(_ command: String, _ loss: LostAnswer) {
    let machine = RecordingMachine(losing: (command, loss))

    #expect(throws: TerminalHost.NoAnswer.self) { try host(machine).paste("a", "hello", mark: Self.mark) }

    #expect(commands(machine).last?.args.contains(command) == true, "sbd typed on after a lost answer")
  }

  /// These commands come before the first one that types.
  @Test(arguments: ["cancel", "load-buffer"], LostAnswer.allCases)
  func aLostAnswerBeforeThePasteTypesIsAnOrdinaryError(_ command: String, _ loss: LostAnswer) {
    let machine = RecordingMachine(inCopyMode: true, losing: (command, loss))

    #expect {
      try host(machine).paste("a", "hello", mark: Self.mark)
    } throws: { !($0 is TerminalHost.NoAnswer) }
  }

  /// No text is in the prompt box yet, so the message can go back to the queue at once.
  @Test(arguments: ["cancel", "load-buffer", "paste-buffer"])
  func aCommandThatWasNotSentBeforeThePasteTypedThrowsItsOwnError(_ command: String) {
    let machine = RecordingMachine(inCopyMode: true, refusing: (command, 1))

    #expect {
      try host(machine).paste("a", "hello", attachments: "/tmp/a.png", mark: Self.mark)
    } throws: { $0.sentNothingToHost }

    #expect(commands(machine).last?.args.contains(command) == true, "sbd typed on after a refused command")
  }

  /// The user can submit the text that the paste typed, so a second paste could send it twice.
  @Test(arguments: [("load-buffer", 2), ("paste-buffer", 2), ("Enter", 1)])
  func aCommandThatWasNotSentAfterThePasteTypedIsAnUnansweredPaste(_ command: String, nth: Int) {
    let machine = RecordingMachine(refusing: (command, nth))

    #expect(throws: TerminalHost.NoAnswer.self) {
      try host(machine).paste("a", "hello", attachments: "/tmp/a.png", mark: Self.mark)
    }

    #expect(commands(machine).last?.args.contains(command) == true, "sbd typed on after a refused command")
  }

  @Test(arguments: ["cancel", "load-buffer", "paste-buffer", "Enter"])
  func aCommandThatTmuxRefusesIsAnOrdinaryErrorWithAMark(_ command: String) {
    let machine = RecordingMachine(failing: [command], inCopyMode: true)

    #expect(throws: APIError.self) { try host(machine).paste("a", "hello", mark: Self.mark) }
  }

  @Test(arguments: ["paste-buffer", "Enter"], LostAnswer.allCases)
  func aLostAnswerWithoutAMarkIsAnOrdinaryError(_ command: String, _ loss: LostAnswer) {
    let machine = RecordingMachine(losing: (command, loss))

    #expect(throws: APIError.self) { try host(machine).paste("a", "hello") }
  }

  /// Whether the mark is the session's, or nil for an answer that does not say.
  @Test(
    arguments: [
      ("the same mark", 0, "sessiona entered12-345\n", "", true),
      ("another mark", 0, "sessiona entered11-300\n", "", false),
      ("a mark that starts with this one", 0, "sessiona entered12-3456\n", "", false),
      ("a mark that this one starts with", 0, "sessiona entered12-34\n", "", false),
      ("no mark", 0, "sessiona entered\n", "", false),
      ("a missing session", 0, "session entered\n", "", false),
      ("a missing pane", 1, "", "can't find pane: a", false),
      ("no server", 1, "", "no server running on /tmp/s", false),
      ("a missing socket", 1, "", "error connecting to /tmp/s (No such file or directory)", false),
      ("no output", 0, "", "", nil),
      ("a cut mark", 0, "sessiona entered12-345", "", nil),
      ("a cut name", 0, "session", "", nil),
      ("another session", 0, "sessionb entered12-345\n", "", nil),
      ("another failure", 1, "", "lost server", nil),
      ("a status that a signal gives", 143, "sessiona entered12-345\n", "", nil),
    ] as [(String, Int32, String, String, Bool?)])
  func readsWhetherEnterRan(_ what: String, status: Int32, stdout: String, stderr: String, entered: Bool?) throws {
    let machine = CannedMachine(
      result: CommandResult(status: status, stdout: stdout, stderr: stderr, timedOut: status == 143))
    let host = self.host(RecordingMachine())

    if let entered {
      #expect(try host.entered("a", mark: Self.mark, on: machine) == entered)
    } else {
      #expect(throws: (any Error).self) { try host.entered("a", mark: Self.mark, on: machine) }
    }
  }

  // MARK: Held text

  /// The pane is looked up among the session's panes, in any order, so the active pane does not matter.
  @Test(
    arguments: [
      ("%3:0\n", false), ("%3:1\n", true), ("%4:1\n%3:0\n", false), ("%3:1\n%4:0\n", true), ("%4:0\n", nil),
      ("%33:0\n", nil), ("", nil),
    ] as [(String, Bool?)])
  func onlyThePaneThatWasReadCanBeAlive(_ panes: String, _ dead: Bool?) throws {
    let machine = RecordingMachine(display: panes)

    #expect(host(machine).isDead("a", paneId: "%3") == dead)

    #expect(commands(machine).map { Array($0.args.prefix(4)) } == [["list-panes", "-s", "-t", "=a:"]])
  }

  @Test(arguments: [false, true])
  func preparingAPasteLeavesCopyModeAndLoadsTheText(inCopyMode: Bool) throws {
    let machine = RecordingMachine(inCopyMode: inCopyMode)

    try host(machine).prepareHeld("a", .paste("hello"))

    #expect(commands(machine) == [Self.readMode] + (inCopyMode ? [Self.cancelMode] : []) + [Self.loadHeld("hello")])
  }

  /// A load over ssh can report a failure after tmux took the text.
  @Test func aLoadThatFailsDeletesTheBuffer() {
    let machine = RecordingMachine(failing: ["load-buffer"])

    #expect(throws: APIError.self) { try host(machine).prepareHeld("a", .paste("hello")) }

    #expect(commands(machine) == [Self.readMode, Self.loadHeld("hello"), Self.deleteHeld])
  }

  @Test(arguments: [false, true])
  func preparingDeletesOnlyLeavesCopyMode(inCopyMode: Bool) throws {
    let machine = RecordingMachine(inCopyMode: inCopyMode)

    try host(machine).prepareHeld("a", .delete(3))

    #expect(commands(machine) == [Self.readMode] + (inCopyMode ? [Self.cancelMode] : []))
  }

  /// tmux strips a trailing semicolon from an argument, and other programs can read a process's arguments.
  @Test(arguments: ["secret;", "secret\nsecond line\n", "-secret", "secret café"])
  func heldTextGoesToTmuxOnlyOnStdin(text: String) throws {
    let machine = RecordingMachine()
    let host = host(machine)

    try host.prepareHeld("a", .paste(text))
    _ = try host.typeHeld("a", .paste(text), ifStill: try capture())
    host.forgetHeld("a", .paste(text))

    #expect(machine.commands.compactMap { $0.input } == [Data(text.utf8)])
    #expect(!machine.commands.contains { $0.args.contains { $0.contains("cret") } })
  }

  /// One tmux command compares the pane with the read and types. The target names the pane that was read, and the
  /// compared line holds its id and its process.
  @Test(arguments: [
    (TerminalHost.HeldAction.paste("hello"), "paste-buffer -p -d -b 'sb-held-a' -t '=a:.%3'"),
    (.delete(3), "send-keys -N 3 -t '=a:.%3' BSpace"),
  ])
  func typesInTheSameCommandThatComparesThePane(_ action: TerminalHost.HeldAction, _ types: String) throws {
    let machine = RecordingMachine()

    #expect(try host(machine).typeHeld("a", action, ifStill: try capture()) == .typed)

    #expect(
      commands(machine) == [
        TmuxCommand([
          "if-shell", "-F", "-t", "=a:.%3", "#{==:\(Self.format),\(Self.modes)}",
          "\(types) ; display-message -p typed", "display-message -p 'changed #{==:1,1}'",
        ])
      ])
  }

  /// What tmux prints, and what `typeHeld` returns for it, or nil when it throws. A tmux that can't compare prints no
  /// 1 after `changed`.
  @Test(
    arguments: [
      ("typed\n", .typed), ("changed 1\n", .changed), ("changed \n", .cantCompare), ("changed\n", .cantCompare),
      ("changed 0\n", .cantCompare), ("changed #{==:1,1}\n", .cantCompare), ("", nil), ("\n", nil), ("out", nil),
      ("typed changed 1\n", nil), ("typed\ntyped\n", nil), ("1\n", nil),
    ] as [(String, TerminalHost.HeldResult?)])
  func readsWhatTmuxDidFromItsOutput(_ output: String, _ result: TerminalHost.HeldResult?) throws {
    let host = host(RecordingMachine(typing: output))
    let capture = try capture()

    guard let result else {
      #expect(throws: APIError.self) { try host.typeHeld("a", .paste("zq"), ifStill: capture) }
      return
    }
    #expect(try host.typeHeld("a", .paste("zq"), ifStill: capture) == result)
  }

  @Test func aTmuxThatFailsToTypeThrowsWithoutTheText() throws {
    let host = host(RecordingMachine(failing: ["if-shell"]))
    let capture = try capture()

    let error = #expect(throws: APIError.self) { try host.typeHeld("a", .paste("zqsecret"), ifStill: capture) }

    #expect(error?.description.contains("zqsecret") == false)
  }

  @Test func typingWaitsForClaudeToReadThePaste() throws {
    let host = self.host(RecordingMachine())
    let capture = try capture()

    let elapsed = try ContinuousClock().measure { _ = try host.typeHeld("a", .paste("hello"), ifStill: capture) }

    #expect(elapsed >= .milliseconds(300))
  }

  @Test func forgettingAPasteDeletesItsBufferAndForgettingDeletesRunsNothing() {
    let machine = RecordingMachine(failing: ["delete-buffer"])

    host(machine).forgetHeld("a", .delete(2))
    #expect(commands(machine).isEmpty)

    host(machine).forgetHeld("a", .paste("hello"))
    #expect(commands(machine) == [Self.deleteHeld])
  }
}

/// `typeHeld` against a real tmux. Each row changes the pane between the read and the typing.
@Suite(.enabled(if: findExecutable("tmux") != nil), .timeLimit(.minutes(1))) struct TerminalHostTypeHeldTests {
  enum Change: String, CaseIterable, CustomTestStringConvertible {
    case nothing
    /// The pane's program starts again, as claude does on a new launch.
    case restart
    case exit
    /// Another pane becomes the active one.
    case split
    /// The pane that was read is gone, and tmux answers for the active pane.
    case splitAndClose
    case secondWindow
    case copyMode
    case inputOff
    /// The program moved the cursor, as claude does when it draws a dialog.
    case cursorMoved
    case cursorHidden

    var testDescription: String { rawValue }
  }

  private static let token = "zqheld"

  private func host() throws -> TerminalHost {
    try TerminalHost(home: Home(path: try TestHome.make()), config: Config())
  }

  private func stop(_ host: TerminalHost) {
    _ = try? TestHome.reap((host.socket as NSString).deletingLastPathComponent)
  }

  private func waitUntil(_ what: String, _ ok: () -> Bool) throws {
    for _ in 0..<100 {
      if ok() { return }
      usleep(100_000)
    }
    throw APIError("timed out waiting for \(what)")
  }

  /// The pane's terminal echoes what it gets, and `cat` keeps the pane alive.
  private static let reader = "printf ready; exec cat"

  private func apply(_ change: Change, to host: TerminalHost, pane: String) throws {
    switch change {
    case .nothing: break
    case .restart: try host.run(["respawn-pane", "-k", "-t", "=a:", Self.reader])
    case .exit: try host.run(["respawn-pane", "-k", "-t", "=a:", "true"])
    case .split: try host.run(["split-window", "-t", "=a:", Self.reader])
    case .splitAndClose:
      try host.run(["split-window", "-t", "=a:", Self.reader])
      try host.run(["kill-pane", "-t", "=a:.\(pane)"])
    case .secondWindow: try host.run(["new-window", "-d", "-t", "=a:", Self.reader])
    case .copyMode: try host.run(["copy-mode", "-t", "=a:"])
    case .inputOff: try host.run(["select-pane", "-d", "-t", "=a:"])
    case .cursorMoved: try host.run(["send-keys", "-t", "=a:", "x"])
    case .cursorHidden:
      // What a program writes to the pane's terminal reaches tmux as the program's output.
      let tty = try host.run(["display-message", "-p", "-t", "=a:", "#{pane_tty}"])
      try Data("\u{1B}[?25l".utf8).write(to: URL(fileURLWithPath: tty.trimmingCharacters(in: .whitespacesAndNewlines)))
      try waitUntil("the hidden cursor") {
        (try? host.run(["display-message", "-p", "-t", "=a:", "#{cursor_flag}"])) == "0\n"
      }
    }
    if change == .exit { try waitUntil("the pane to exit") { host.isDead("a") == true } }
    if [.restart, .split, .splitAndClose, .secondWindow, .cursorMoved].contains(change) {
      try waitUntil("the change to show") { (try? self.everyScreen(host).contains("ready")) == true }
      usleep(300_000)
    }
  }

  private func everyScreen(_ host: TerminalHost) throws -> String {
    try host.run(["list-panes", "-s", "-t", "=a:", "-F", "#{pane_id}"]).split(separator: "\n").map {
      try host.run(["capture-pane", "-p", "-t", "=a:.\($0)"])
    }.joined(separator: "\n")
  }

  @Test(arguments: Change.allCases, [TerminalHost.HeldAction.paste(token), .delete(2)])
  func typesOnlyWhileThePaneIsAsItWasRead(_ change: Change, _ action: TerminalHost.HeldAction) throws {
    let host = try host()
    defer { stop(host) }
    try host.create("a", cwd: "/tmp", env: [:], command: Self.reader)
    try waitUntil("the pane's program") { (try? host.screen("a").contains("ready")) == true }
    // The Deletes need typed characters to erase.
    try host.run(["send-keys", "-t", "=a:", "ab"])
    try waitUntil("the typed characters") { (try? host.screen("a").contains("readyab")) == true }
    try host.prepareHeld("a", action)
    let capture = try host.screenAndCursor("a")
    try #require(!capture.dead && capture.takesKeys && capture.solePane)

    try apply(change, to: host, pane: capture.paneId)
    let result = try host.typeHeld("a", action, ifStill: capture)

    #expect(result == (change == .nothing ? .typed : .changed))
    usleep(300_000)
    let screens = try everyScreen(host)
    switch action {
    case .paste: #expect(screens.contains(Self.token) == (change == .nothing), "\(screens)")
    case .delete:
      // The terminal erases a character for each Delete that the program's line takes.
      if change == .nothing { #expect(!screens.contains("readyab"), "\(screens)") }
    }
  }

  /// Each way that sbd starts a pane's program names the pane's tmux session in the pane. The name moves with the
  /// pane, and a pane that another client made has none.
  @Test func onlyAPaneThatSbdStartedInItsTmuxSessionReadsAsItsOwn() throws {
    let host = try host()
    defer { stop(host) }
    for name in ["a", "b"] { try host.create(name, cwd: "/tmp", env: [:], command: Self.reader) }
    try #require(try host.screenAndCursor("a").ownPane && host.screenAndCursor("b").ownPane)

    try host.run(["swap-pane", "-d", "-s", "=a:", "-t", "=b:"])
    #expect(try !host.screenAndCursor("a").ownPane)
    #expect(try !host.screenAndCursor("b").ownPane)

    try host.run(["kill-pane", "-t", "=a:"])
    try host.create("a", cwd: "/tmp", env: [:], command: "true")
    try waitUntil("the pane to exit") { host.isDead("a") == true }
    try host.run(["set-option", "-pu", "-t", "=a:", TerminalHost.ownerOption])
    try #require(try !host.screenAndCursor("a").ownPane)
    try host.respawn("a", cwd: "/tmp", env: [:], command: Self.reader)
    #expect(try host.screenAndCursor("a").ownPane)

    try host.run(["new-window", "-t", "=a:", Self.reader])
    #expect(try !host.screenAndCursor("a").ownPane)
  }

  /// What can happen to a pane that sbd started, and whether the pane then still reads as its own. Only sbd's own
  /// start names the pane's program, so a program that another tmux client starts in the pane is not the pane's own.
  @Test(arguments: [
    ("nothing", true), ("sbd starts it again", true), ("another client starts a program in it", false),
    ("another client starts a program in it, and sbd starts it again", true),
    ("the option names only the session", false), ("the option names another pid", false),
    ("the option has no pid", false), ("the option is gone", false),
  ])
  func aPaneIsItsOwnOnlyWhileItRunsTheProgramThatSbdStarted(_ change: String, own: Bool) throws {
    let host = try host()
    defer { stop(host) }
    try host.create("a", cwd: "/tmp", env: [:], command: Self.reader)
    try #require(try host.screenAndCursor("a").ownPane)
    let pid = try #require(host.panePid("a"))
    let set = ["set-option", "-p", "-t", "=a:", TerminalHost.ownerOption]
    let restart = { _ = try host.run(["respawn-pane", "-k", "-t", "=a:", Self.reader]) }
    // The program exits in place, so the pane keeps the option of its last start.
    let sbdRestarts = {
      kill(pid_t(try #require(host.panePid("a"))), SIGKILL)
      try waitUntil("the pane to exit") { host.isDead("a") == true }
      try #require(try host.run(["show-options", "-pv", "-t", "=a:", TerminalHost.ownerOption]) == "a \(pid)\n")
      try host.respawn("a", cwd: "/tmp", env: [:], command: Self.reader)
    }

    switch change {
    case "sbd starts it again": try sbdRestarts()
    case "another client starts a program in it": try restart()
    case "another client starts a program in it, and sbd starts it again":
      try restart()
      try sbdRestarts()
    case "the option names only the session": try host.run(set + ["a"])
    case "the option names another pid": try host.run(set + ["a \(pid + 1)"])
    case "the option has no pid": try host.run(set + ["a "])
    case "the option is gone": try host.run(["set-option", "-pu", "-t", "=a:", TerminalHost.ownerOption])
    default: break
    }

    let capture = try host.screenAndCursor("a")
    #expect(capture.ownPane == own)
    #expect(!capture.dead)
    if change.hasPrefix("another client"), !own { #expect(capture.pid != pid) }
  }

  /// A pane whose program exited never reads as a pane that takes text. tmux 3.8 prints no pid for it, so the
  /// option that a start set after the exit holds none.
  @Test func aPaneWhoseProgramExitedBeforeTheOptionWasSetTakesNoText() throws {
    let host = try host()
    defer { stop(host) }
    try host.create("a", cwd: "/tmp", env: [:], command: "true")
    try waitUntil("the pane to exit") { host.isDead("a") == true }
    try host.run(TerminalHost.ownerArgs("=a:"))

    let capture = try host.screenAndCursor("a")

    #expect(capture.dead)
  }

  /// The read for held text drops the spaces that a program wrote after a rule, and the read for a message keeps them.
  /// Both must see the draft in the lower box, because the held text's read ends the message's wait.
  @Test(arguments: ["", " ", "     "])
  func bothReadsOfThePaneSeeABashDraftUnderAnOlderEmptyBox(_ afterRule: String) throws {
    let host = try host()
    defer { stop(host) }
    let rule = String(repeating: "─", count: 40)
    let screen = [rule, "❯\u{A0}", rule, "", rule, "!\u{A0}echo draft", rule + afterRule, "  ! for shell mode"]
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("sb-box-\(UUID().uuidString)")
    try screen.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: file) }
    try host.create("a", cwd: "/tmp", env: [:], command: "cat '\(file.path)'; exec sleep 600")
    try waitUntil("the boxes") { (try? host.screen("a").contains("shell mode")) == true }

    #expect(ClaudeScreen.promptReading(try host.screenAndCursor("a").text, cursorRow: 5) == .holdsText)
    #expect(!ClaudeScreen.takesPaste(try host.screen("a", colors: true), canShowAccountDialog: false))
  }

  /// A pane that is unchanged takes several requests, each compared with its own read.
  @Test func aSecondRequestAddsToTheFirst() throws {
    let host = try host()
    defer { stop(host) }
    try host.create("a", cwd: "/tmp", env: [:], command: "exec cat")
    usleep(500_000)
    for action in [TerminalHost.HeldAction.paste("abcdef;"), .delete(3), .paste("xyz")] {
      try host.prepareHeld("a", action)
      #expect(try host.typeHeld("a", action, ifStill: try host.screenAndCursor("a")) == .typed)
    }

    #expect(try host.screen("a").contains("abcdxyz"))
    #expect(try !host.run(["list-buffers"]).contains("sb-held"))
  }
}

/// The mark of a paste on a real tmux.
@Suite(.enabled(if: findExecutable("tmux") != nil), .timeLimit(.minutes(1))) struct TerminalHostMarkTests {
  private static let reader = "printf ready; exec cat"

  private func withHost(_ body: (TerminalHost) throws -> Void) throws {
    let host = try TerminalHost(home: Home(path: try TestHome.make()), config: Config())
    defer { _ = try? TestHome.reap((host.socket as NSString).deletingLastPathComponent) }
    try host.create("a", cwd: "/tmp", env: [:], command: Self.reader)
    try body(host)
  }

  @Test func aPasteLeavesItsMarkAndTheNextOneReplacesIt() throws {
    try withHost { host in
      #expect(try !host.entered("a", mark: "1-1", on: LocalMachine()))

      try host.paste("a", "hello", mark: "1-1")
      #expect(try host.entered("a", mark: "1-1", on: LocalMachine()))
      #expect(try !host.entered("b", mark: "1-1", on: LocalMachine()))

      try host.paste("a", "hello", mark: "2-2")
      #expect(try !host.entered("a", mark: "1-1", on: LocalMachine()))
      #expect(try host.entered("a", mark: "2-2", on: LocalMachine()))
    }
  }

  @Test func anEnterThatFailsLeavesTheOldMark() throws {
    try withHost { host in
      try host.paste("a", "hello", mark: "1-1")

      // The target of `send-keys` is missing, and the one of `set-option` is not.
      #expect(throws: APIError.self) {
        try host.run(["send-keys", "-t", "=b:", "Enter", ";", "set-option", "-t", "=a:", "@sb-entered", "2-2"])
      }

      #expect(try host.entered("a", mark: "1-1", on: LocalMachine()))
    }
  }

  @Test func theMarkOutlivesThePanesProgram() throws {
    try withHost { host in
      try host.paste("a", "hello", mark: "1-1")

      try host.run(["respawn-pane", "-k", "-t", "=a:", Self.reader])
      try host.run(["split-window", "-t", "=a:", Self.reader])

      #expect(try host.entered("a", mark: "1-1", on: LocalMachine()))
    }
  }

  @Test func aServerThatIsGoneHasNoMark() throws {
    try withHost { host in
      try host.paste("a", "hello", mark: "1-1")
      try host.run(["kill-server"])

      #expect(try !host.entered("a", mark: "1-1", on: LocalMachine()))
    }
  }
}
