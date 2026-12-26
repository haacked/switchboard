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

/// Records each command instead of running it. A command with an argument in `failing` exits 1.
private final class RecordingMachine: InertMachine, @unchecked Sendable {
  private let lock = NSLock()
  private let failing: Set<String>
  private let inCopyMode: Bool
  private let screen: String?
  private let display: String?
  private var recorded: [(executable: String, args: [String], env: [String: String]?, input: Data?)] = []

  init(failing: Set<String> = ["failing"], inCopyMode: Bool = false, screen: String? = nil, display: String? = nil) {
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
    if !failing.isDisjoint(with: args) {
      return CommandResult(status: 1, stdout: "", stderr: "no such command\n")
    }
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
  private static let deleteBuffer = TmuxCommand(["delete-buffer", "-b", "sb-a"])
  private static let enter = TmuxCommand(["send-keys", "-t", "=a:", "Enter"])

  private static func loadBuffer(_ text: String) -> TmuxCommand {
    TmuxCommand(["load-buffer", "-b", "sb-a", "-"], input: text)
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

  private static let modes = "cursor 1 2 1 1 paste1 %3"

  @Test func readsTheScreenAndTheCursorInOneCall() throws {
    let machine = RecordingMachine(screen: "\(Self.modes)\none\n\n❯\n\n\(Self.modes)\n")

    let capture = try host(machine).screenAndCursor("a")

    #expect(capture.text == "one\n\n❯\n")
    #expect(capture.cursorRow == 2)
    #expect(capture.paneId == "%3")
    let cursor = [
      "display-message", "-p", "-t", "=a:",
      "cursor #{cursor_flag} #{cursor_y} #{session_windows} #{window_panes} paste#{bracket_paste_flag} #{pane_id}",
    ]
    #expect(
      commands(machine) == [TmuxCommand(cursor + [";", "capture-pane", "-p", "-e", "-t", "=a:", ";"] + cursor)])
  }

  @Test func aHiddenCursorHasNoRow() throws {
    let machine = RecordingMachine(screen: "cursor 0 2 1 1 paste1 %3\none\ncursor 0 2 1 1 paste1 %3\n")

    #expect(try host(machine).screenAndCursor("a").cursorRow == nil)
  }

  /// The windows of the tmux session, the panes of its window, and what tmux prints for the pane's bracketed paste.
  /// A tmux before 3.7 prints nothing for it. `type-held` types only into a sole pane, and types a text of several
  /// lines only with bracketed paste.
  @Test(arguments: [
    ("1 1 paste1", true, true), ("2 1 paste1", false, true), ("1 2 paste1", false, true), ("2 2 paste1", false, true),
    ("1 1 paste0", true, false), ("1 1 paste", true, false), ("2 1 paste0", false, false),
  ])
  func readsWhetherThePaneIsAloneAndHasBracketedPaste(_ modes: String, solePane: Bool, bracketedPaste: Bool) throws {
    let machine = RecordingMachine(screen: "cursor 1 2 \(modes) %3\none\ncursor 1 2 \(modes) %3\n")

    let capture = try host(machine).screenAndCursor("a")

    #expect(capture.solePane == solePane)
    #expect(capture.bracketedPaste == bracketedPaste)
  }

  /// A cut screen can lack the dialog below the prompt box.
  @Test(arguments: [
    "", "\n", "one\ntwo\n", "\(modes)\n", "\(modes)\none\n", "\(modes)\none\ncursor 1",
    "\(modes)\n\(modes)\n",
    "\(modes)\none\n\(modes)", "\(modes)\none\ncursor 1 3 1 1 paste1 %3\n", "cursor  \none\ncursor  \n",
    "cursor 1 2\none\ncursor 1 2\n", "cursor 1 2 1 1\none\ncursor 1 2 1 1\n",
    "cursor 1 2 1 1 paste1\none\ncursor 1 2 1 1 paste1\n", "cursor 1 2 1 1 paste1 3\none\ncursor 1 2 1 1 paste1 3\n",
  ])
  func aCutScreenIsAnError(_ output: String) {
    #expect(throws: APIError.self) { try host(RecordingMachine(screen: output)).screenAndCursor("a") }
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

  @Test func pasteDeletesTheBufferWhenPasteBufferFails() {
    let machine = RecordingMachine(failing: ["paste-buffer"])

    #expect(throws: APIError.self) { try host(machine).paste("a", "hello", attachments: "/tmp/a.png") }

    #expect(commands(machine) == [Self.readMode, Self.loadBuffer("hello"), Self.pasteBuffer, Self.deleteBuffer])
  }

  // MARK: insert

  @Test func insertPastesWithoutPressingAKey() throws {
    let machine = RecordingMachine()

    #expect(try host(machine).insert("a", "hello"))

    #expect(commands(machine) == [Self.readMode, Self.loadBuffer("hello"), Self.pasteBuffer])
  }

  /// The deadline of held text can pass while tmux on a host loads the buffer.
  @Test func insertPastesNothingAndDeletesTheBufferWhenTheTextIsNoLongerWanted() throws {
    let machine = RecordingMachine()

    let typed = try host(machine).insert("a", "hello", while: { false })

    #expect(!typed)
    #expect(commands(machine) == [Self.readMode, Self.loadBuffer("hello"), Self.deleteBuffer])
  }

  @Test func insertAsksWhetherTheTextIsStillWantedRightBeforeThePaste() throws {
    let machine = RecordingMachine()
    var before: [TmuxCommand] = []

    let typed = try host(machine).insert("a", "hello") {
      before = commands(machine)
      return true
    }

    #expect(typed)
    #expect(before == [Self.readMode, Self.loadBuffer("hello")])
    #expect(commands(machine).last == Self.pasteBuffer)
  }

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

  /// Another client can make a second pane the active one after sbd read the first. The text must stay in the pane
  /// that was read.
  @Test(arguments: [false, true])
  func insertIntoAPaneIdNamesOnlyThatPane(inCopyMode: Bool) throws {
    let machine = RecordingMachine(inCopyMode: inCopyMode)

    #expect(try host(machine).insert("a", "hello", paneId: "%3"))

    let cancel = inCopyMode ? [TmuxCommand(["send-keys", "-t", "=a:.%3", "-X", "cancel"])] : []
    #expect(
      commands(machine) == [TmuxCommand(["display-message", "-p", "-t", "=a:.%3", "#{pane_in_mode}"])] + cancel + [
        Self.loadBuffer("hello"), TmuxCommand(["paste-buffer", "-p", "-d", "-b", "sb-a", "-t", "=a:.%3"]),
      ])
  }

  @Test func insertLeavesCopyModeFirst() throws {
    let machine = RecordingMachine(inCopyMode: true)

    _ = try host(machine).insert("a", "hello")

    #expect(commands(machine) == [Self.readMode, Self.cancelMode, Self.loadBuffer("hello"), Self.pasteBuffer])
  }

  /// tmux strips a trailing semicolon from an argument, and other programs can read a process's arguments.
  @Test(arguments: ["secret;", "secret\nsecond line\n", "-secret", "secret café"])
  func insertSendsTheTextOnlyOnStdin(text: String) throws {
    let machine = RecordingMachine()

    _ = try host(machine).insert("a", text)

    #expect(machine.commands.compactMap { $0.input } == [Data(text.utf8)])
    #expect(!machine.commands.contains { $0.args.contains { $0.contains("cret") } })
  }

  @Test func insertWaitsForClaudeToReadThePaste() throws {
    let host = host(RecordingMachine())

    let elapsed = try ContinuousClock().measure { _ = try host.insert("a", "hello") }

    #expect(elapsed >= .milliseconds(300))
  }

  /// `paste-buffer -d` deletes the buffer only when the paste succeeds. The error stays that of the paste, even
  /// when the deletion fails too.
  @Test(arguments: [["paste-buffer"], ["paste-buffer", "delete-buffer"]] as [Set<String>])
  func insertDeletesTheBufferAndThrowsThePasteErrorWhenPasteBufferFails(failing: Set<String>) {
    let machine = RecordingMachine(failing: failing)

    let error = #expect(throws: APIError.self) { try host(machine).insert("a", "hello") }

    #expect(error?.description == "tmux paste-buffer: no such command")
    #expect(commands(machine) == [Self.readMode, Self.loadBuffer("hello"), Self.pasteBuffer, Self.deleteBuffer])
  }
}
