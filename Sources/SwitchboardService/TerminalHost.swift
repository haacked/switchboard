import Foundation
import SwitchboardCore

/// One tmux session from `list-panes`, keyed by its name. sbd starts each pane as a tmux session of its own, and a
/// program in the pane can open more windows in it. The row then covers every pane of that tmux session.
struct PaneRow {
  /// The first live pane that tmux lists, or the first pane when none is live.
  var pid: Int
  /// Every pane's program exited or never started. tmux keeps a pane with its last screen.
  var dead: Bool
  /// The number of terminals attached to the pane's tmux session.
  var clients: Int
  /// The pid of the tmux server, which is the parent of every pane's process.
  var server: Int = 0
  /// The title that the pane's program set.
  var title = ""
  /// The pids of the tmux session's live panes after `pid`.
  var others: [Int] = []

  /// The pids of the tmux session's live panes.
  var livePids: [Int] { (dead ? [] : [pid]) + others }

  /// Reads the output of `list-panes -F` with `TerminalHost.paneFormat`. A
  /// field may be empty: tmux 3.8 prints no pid for a pane whose program
  /// exited. A pane is listed whenever its line has a session name, because a
  /// pane that sbd missed would make it start the session again.
  static func parse(_ output: String) -> [String: PaneRow] {
    var rows: [String: PaneRow] = [:]
    for line in output.split(separator: "\n") {
      let f = line.split(separator: "\t", omittingEmptySubsequences: false)
      guard let name = f.first, !name.isEmpty else { continue }
      func field(_ i: Int) -> Substring { i < f.count ? f[i] : "" }
      let row = PaneRow(
        pid: Int(field(1)) ?? 0, dead: field(2) == "1", clients: Int(field(3)) ?? 0, server: Int(field(4)) ?? 0,
        title: f.count > 5 ? f[5...].joined(separator: "\t") : "")
      guard var first = rows[String(name)] else {
        rows[String(name)] = row
        continue
      }
      if first.dead, !row.dead {
        first.pid = row.pid
        first.dead = false
      } else if !row.dead {
        first.others.append(row.pid)
      }
      rows[String(name)] = first
    }
    return rows
  }
}

/// The terminal host: a private tmux server on $SB_HOME/tmux.sock, or on a remote host's ~/.sb/tmux.sock. Each
/// pane is a tmux session of its own, so two terminals can show a session's Claude pane and its shell at once.
final class TerminalHost {
  let tmux: String
  let socket: String
  let shell: String
  let conf: String
  private let baseEnv: [String: String]
  /// The timeout of each tmux command, or nil for none.
  private let timeout: Double?
  /// The machine that the tmux server and its panes run on.
  private let machine: any Machine
  private let work: any WorkScheduler

  /// A tmux server on `machine`. Every path and the base environment name things on that machine. It writes no
  /// config file and reads nothing from sbd's environment.
  init(
    tmux: String, socket: String, conf: String, shell: String, baseEnv: [String: String], timeout: Double?,
    machine: any Machine, work: any WorkScheduler = DispatchScheduler()
  ) {
    self.tmux = tmux
    self.socket = socket
    self.conf = conf
    self.shell = shell
    self.baseEnv = baseEnv
    self.timeout = timeout
    self.machine = machine
    self.work = work
  }

  /// This Mac's tmux server. The tmux program's path, tmux.conf, and the panes' base environment come from this Mac.
  convenience init(
    home: Home, config: Config, machine: any Machine, work: any WorkScheduler = DispatchScheduler()
  ) throws {
    guard let tmux = findExecutable(config.tmux ?? "tmux") else {
      throw APIError("can't find tmux. Install it with `brew install tmux`, or set \"tmux\" in \(home.config)")
    }
    let shell = config.shell ?? TerminalHost.loginShell()
    // tmux runs every pane with the server's environment. Starting it from a
    // short list keeps variables such as CLAUDECODE, which mark a child of
    // another Claude session, out of the sessions that sbd starts.
    let env = ProcessInfo.processInfo.environment
    var base = PaneEnvironment.setBySbd(shell: shell)
    for key in PaneEnvironment.inherited {
      if let value = env[key] { base[key] = value }
    }
    base["LANG"] = base["LANG"] ?? "en_US.UTF-8"
    self.init(
      tmux: tmux, socket: home.tmuxSocket, conf: home.tmuxConfig, shell: shell, baseEnv: base, timeout: nil,
      machine: machine, work: work)
    try TerminalHost.configText.write(toFile: conf, atomically: true, encoding: .utf8)
    syncServer()
  }

  /// A tmux server outlives the sbd that started it and keeps that sbd's
  /// environment. A pane gets the server's value of each variable that its
  /// session lacks. So this gives a running server this sbd's values. tmux
  /// refuses when no server runs, and the next new-session starts one with
  /// them.
  private func syncServer() {
    let commands = Set(baseEnv.keys).union(PaneEnvironment.inherited).sorted().map { key in
      ["set-environment", "-g"] + (baseEnv[key].map { [key, $0] } ?? ["-u", key])
    }
    _ = try? run(Array(commands.joined(separator: [";"])))
    enableHyperlinks()
  }

  /// tmux reads tmux.conf only when its server starts, so a server that predates the hyperlinks feature never
  /// reads it. This adds the feature to such a running server once. A client that attaches afterwards gets it.
  private func enableHyperlinks() {
    guard let features = try? run(["show-options", "-s", "terminal-features"]),
      !features.contains(Self.hyperlinksFeature)
    else { return }
    _ = try? run(["set-option", "-s", "-a", "terminal-features", ",\(Self.hyperlinksFeature)"])
  }

  static let hyperlinksFeature = "xterm-256color:hyperlinks"

  /// The server's options. The panes have no status line, because the app
  /// draws its own window chrome. There is no prefix key, so Ctrl-B reaches
  /// Claude Code, and no key splits a pane or opens copy mode. focus-events
  /// and extended-keys pass focus reports and extended keys through to Claude
  /// Code, as Ghostty does. The hyperlinks feature passes a program's OSC 8 links to the app, which opens them. A pane whose program exits keeps its last screen
  /// until sbd starts it again.
  static let configText = """
    set -g status off
    set -g prefix None
    set -g prefix2 None
    unbind-key -a -T prefix
    set -g remain-on-exit on
    set -g escape-time 0
    set -g history-limit 50000
    set -g mouse on
    set -g focus-events on
    set -s extended-keys on
    set -g default-terminal "xterm-256color"
    set -g set-clipboard on
    set -as terminal-features ",\(hyperlinksFeature)"

    """

  static func loginShell() -> String {
    if let pw = getpwuid(getuid()), let sh = pw.pointee.pw_shell { return String(cString: sh) }
    return "/bin/zsh"
  }

  /// `machine` runs tmux in place of the server's own machine, so a host's `confirmed` call checks the answer.
  @discardableResult
  func run(_ args: [String], input: Data? = nil, on machine: (any Machine)? = nil) throws -> String {
    try output(of: args, try result(of: args, input: input, on: machine))
  }

  private func result(of args: [String], input: Data? = nil, on machine: (any Machine)? = nil) throws -> CommandResult {
    try (machine ?? self.machine).run(
      tmux, ["-S", socket, "-f", conf] + args, env: baseEnv, input: input, timeout: timeout)
  }

  private func output(of args: [String], _ r: CommandResult) throws -> String {
    guard r.status == 0 else {
      throw APIError("tmux \(args.first ?? ""): \(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
    }
    return r.stdout
  }

  /// The format that `checkedPanes()` asks `list-panes` for, and `PaneRow.parse` reads.
  static let paneFormat =
    "#{session_name}\t#{pane_pid}\t\(deadFormat)\t#{session_attached}\t#{pid}\t#{pane_title}"

  /// Every pane on the server, keyed by its tmux session name. A missing
  /// server has no panes. It throws when tmux fails for any other reason,
  /// which leaves the panes unknown.
  func checkedPanes() throws -> [String: PaneRow] {
    do {
      return PaneRow.parse(try paneList())
    } catch {
      if TerminalHost.isNoServer(error) { return [:] }
      throw error
    }
  }

  private func paneList() throws -> String {
    let list = { try self.run(["list-panes", "-a", "-F", TerminalHost.paneFormat]) }
    #if os(Linux)
      // The server exits after its last pane closes. A read during the exit fails with one of these errors, and so can
      // a read of a server that crashed. A later read says whether the server is gone. macOS needs this too (#946).
      for _ in 0..<10 {
        do {
          return try list()
        } catch let error as APIError
          where ["server exited unexpectedly", "no current target"].contains(where: error.description.contains)
        {
          usleep(20_000)
        }
      }
    #endif
    return try list()
  }

  /// Whether the error is tmux's own report that no server runs: it says "no
  /// server running", or it fails to connect because the socket is missing.
  /// An error from starting tmux, such as a missing binary, and any other
  /// "No such file or directory", such as a missing config file, is not.
  static func isNoServer(_ error: Error) -> Bool {
    guard let error = error as? APIError, error.description.hasPrefix("tmux ") else { return false }
    return saysNoServer(error.description)
  }

  /// Whether tmux's error text reports that no server runs.
  static func saysNoServer(_ text: String) -> Bool {
    text.contains("no server running")
      || (text.contains("error connecting to") && text.contains("No such file or directory"))
  }

  static func isDuplicateSession(_ error: Error) -> Bool {
    guard let error = error as? APIError else { return false }
    return error.description.hasPrefix("tmux new-session: duplicate session")
  }

  /// The value of a tmux format for the pane, or nil when the pane is missing.
  /// For a missing pane, tmux prints the format with every value empty and
  /// exits 0. Every pane's `#{pane_id}` starts with `%`, so a line that
  /// doesn't start with one means the pane is missing.
  private func display(_ name: String, _ format: String, on machine: (any Machine)? = nil) -> String? {
    (try? readPane(name, format, on: machine))?.value
  }

  /// The id of the session's active pane and the value of a tmux format for it. It throws when tmux fails, and when
  /// tmux's answer names no pane.
  private func readPane(_ name: String, _ format: String, on machine: (any Machine)? = nil) throws
    -> (id: String, value: String)
  {
    let line = try run(["display-message", "-p", "-t", "=\(name):", "#{pane_id}:\(format)"], on: machine)
    guard line.hasPrefix("%"), let colon = line.firstIndex(of: ":") else {
      throw APIError("tmux display-message: can't read the pane of \(name)")
    }
    return (
      String(line[..<colon]), line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
    )
  }

  /// The pid of the pane's program, or nil when the pane is missing.
  func panePid(_ name: String) -> Int? {
    display(name, "#{pane_pid}").flatMap { Int($0) }
  }

  /// Whether the pane is free for a new program, as `deadFormat` describes, or nil when the pane is missing.
  func isDead(_ name: String) -> Bool? { try? readDead(name) }

  /// `isDead`, but it throws when the pane is missing and when tmux doesn't say.
  private func readDead(_ name: String) throws -> Bool {
    guard let dead = ["0": false, "1": true][try readPane(name, Self.deadFormat).value] else {
      throw APIError("tmux display-message: can't read the pane of \(name)")
    }
    return dead
  }

  /// Whether the pane's program exited, the command of `createIdle` too. tmux then shows the pane's dead message.
  func hasExited(_ name: String) -> Bool { display(name, "#{pane_dead}") == "1" }

  /// `isDead` for the pane with the tmux id `id`, or nil when the session has no such pane. `display-message` can't
  /// look the pane up, because it answers for another pane when its target names none of the session's.
  func isDead(_ name: String, paneId id: String) -> Bool? {
    guard let panes = try? run(["list-panes", "-s", "-t", "=\(name):", "-F", "#{pane_id}:\(Self.deadFormat)"]) else {
      return nil
    }
    return panes.split(separator: "\n").first { $0.hasPrefix("\(id):") }.map { $0.hasSuffix(":1") }
  }

  /// A pane option that holds `ownerFormat` as it read when sbd started the pane's program: the name of the tmux
  /// session and the pid of that program. It moves with the pane, so a pane that another tmux client moved into
  /// another session, as `swap-pane` does, names the session that it came from. It stays when another tmux client
  /// starts another program in the pane, as `respawn-pane` does, and then names a pid that the pane no longer has.
  /// A pane that sbd did not start, or that it started before it set the option in this form, does not match.
  static let ownerOption = "@sb-pane"

  /// What `ownerOption` holds for a pane whose program sbd started and that is still where sbd started it. tmux 3.8
  /// prints no pid for a pane whose program exited, and `screenAndCursor` reads a pane without a pid as dead.
  private static let ownerFormat = "#{session_name} #{pane_pid}"

  /// Sets `ownerOption` of the target's pane. In one tmux call it comes after the command that starts the program,
  /// so it reads that program's pid. tmux skips it when that command fails, and a pane whose program still runs
  /// keeps the option that names it.
  static func ownerArgs(_ target: String) -> [String] {
    ["set-option", "-Fp", "-t", target, ownerOption, ownerFormat]
  }

  /// A pane option that sbd sets to `startingFormat` just before `respawn-pane` and removes after it. tmux skips the
  /// call's later commands when one fails, so a pane whose `respawn-pane` failed keeps it.
  static let startingOption = "@sb-starting"

  /// Prints 1 for a pane that has no terminal, and 0 for one whose `respawn-pane` tmux refuses with "still active".
  /// A program that exits or closes its terminal leaves such a pane before tmux reports it as dead. tmux 3.8 prints
  /// no pid for it. Earlier versions print the pid, and `brokenFormat` doesn't need the option there.
  private static let startingFormat = "#{||:#{pane_dead},#{==:#{pane_pid},}}"

  /// Prints 1 for a broken pane: one whose `respawn-pane` got no terminal. `send-keys -R` on it crashes the tmux
  /// server, which ends every pane. Before tmux 3.8, a further `respawn-pane` does too, and tmux prints -1 as its pid.
  /// tmux 3.7 and 3.8 report it as running. tmux 3.8 prints no pid, as it also does for a moment while a program
  /// exits.
  static let brokenFormat =
    "#{||:#{==:#{pane_pid},-1},#{&&:#{==:#{pane_dead},0},#{&&:#{\(startingOption)},#{==:#{pane_pid},}}}}"

  /// The command of a pane that `createIdle` made. tmux runs a command of one word in the user's shell, which can
  /// start slowly, and starts one of several words itself.
  private static let idleCommand = ["/usr/bin/env", "true"]

  /// Prints 1 for a pane whose last program was `idleCommand`, also while that still runs. A respawn changes what
  /// tmux prints for the pane.
  private static let idleFormat = "#{==:#{pane_start_command},\(idleCommand.joined(separator: " "))}"

  /// Prints 1 for a pane whose program exited or never started, and for one that `createIdle` made. The idle command
  /// can still run there when sbd reads the pane, and it must not count as a claude.
  private static let deadFormat = "#{||:#{||:#{pane_dead},\(idleFormat)},\(brokenFormat)}"

  /// The session's active pane, as a target that tmux accepts only while the session holds that pane, and whether
  /// the pane is broken as `brokenFormat` describes and idle as `idleFormat` does. It throws when tmux doesn't say.
  private func checkedPane(_ name: String) throws -> (target: String, broken: Bool, idle: Bool) {
    let pane = try readPane(name, Self.brokenFormat + Self.idleFormat)
    guard pane.value.count == 2, pane.value.allSatisfy({ "01".contains($0) }) else {
      throw APIError("tmux display-message: can't read the pane of \(name)")
    }
    return ("=\(name):.\(pane.id)", pane.value.first == "1", pane.value.last == "1")
  }

  /// Whether tmux failed because macOS refused a terminal. macOS now and then gives -6 while several processes open
  /// terminals at once. It gives ENXIO, "Device not configured", when every terminal is in use.
  static func isRefusedTerminal(_ error: Error) -> Bool {
    guard let error = error as? APIError, error.description.hasPrefix("tmux ") else { return false }
    return error.description.hasSuffix("fork failed: Device not configured")
      || error.description.hasSuffix("fork failed: Unknown error: -6")
  }

  /// How many times sbd asks tmux for a terminal that macOS refuses.
  static let terminalAttempts = 5
  private static let terminalRetryMicroseconds: UInt32 = 50_000

  /// Runs `body` until macOS gives it a terminal, at most `attempts` times. Each failure of `body` must leave tmux
  /// as it was.
  private func retryingRefusedTerminal(attempts: Int = terminalAttempts, _ body: () throws -> Void) throws {
    for _ in 1..<attempts {
      do {
        return try body()
      } catch let error where Self.isRefusedTerminal(error) {
        usleep(Self.terminalRetryMicroseconds)
      }
    }
    try body()
  }

  /// How the pane's program ended, such as "status 3" or "signal kill".
  func exitText(_ name: String, on machine: (any Machine)? = nil) -> String? {
    display(name, "#{?pane_dead_signal,signal #{pane_dead_signal},status #{pane_dead_status}}", on: machine)
  }

  /// Starts a pane in its own tmux session. When the session already exists,
  /// this leaves a running pane alone and starts a dead one again. With no
  /// command, the pane runs the login shell. tmux stores `env` in the session
  /// for later respawns. tmux also copies the variables that its `update-environment` option
  /// names from each terminal that attaches. `-E` keeps it from copying them
  /// from sbd's own client. This removes those names in `env` from the
  /// session again. A value that the session holds for one of them then came
  /// from a terminal. `deadMessage` is the line that the pane shows once its
  /// command exits.
  func create(
    _ name: String, cwd: String, env: [String: String], command: String? = nil, deadMessage: String? = nil
  ) throws {
    try create(name, cwd: cwd, env: env, arguments: command.map { [$0] } ?? [], deadMessage: deadMessage)
  }

  /// Creates a pane that only shows `message`, so that a terminal can attach to it. Its command exits at once. `create`
  /// and `respawn` start a program in the pane even before that. Returns false when the pane already runs another
  /// program, which this leaves alone.
  func createIdle(_ name: String, cwd: String, env: [String: String], message: String) throws -> Bool {
    try create(name, cwd: cwd, env: env, arguments: Self.idleCommand, deadMessage: message)
  }

  /// Returns false when the pane already runs a program, which this leaves alone.
  @discardableResult
  private func create(
    _ name: String, cwd: String, env: [String: String], arguments: [String], deadMessage: String?
  ) throws -> Bool {
    do {
      // tmux writes the dead message into the pane when the command exits. A command that exits at once can
      // beat a separate call, so the same tmux call sets it.
      try retryingRefusedTerminal {
        try run(
          ["new-session", "-d", "-E", "-s", name, "-x", "200", "-y", "50", "-c", cwd] + envArgs(env)
            + arguments + (deadMessage.map { [";"] + deadMessageArgs(name, $0) } ?? []) + [";"]
            + Self.ownerArgs("=\(name):"))
      }
    } catch {
      guard TerminalHost.isDuplicateSession(error) else { throw error }
      // The pane exists, so sbd's list of panes was out of date. A running
      // pane stays as it is, and a dead one starts again. A pane that sbd
      // can't read may be dead, so a return would report a start that never ran.
      guard try readDead(name) else { return false }
      if let deadMessage { try setDeadMessage(name, deadMessage) }
      try respawn(name, cwd: cwd, env: env, arguments: arguments)
      return true
    }
    // The program runs now, so a throw would make a caller start it or send its prompt again.
    logFailure("can't remove the terminals' variables from \(name)") {
      let copied = try copiedFromTerminals()
      for key in env.keys where copied.contains(key) { try run(["set-environment", "-t", "=\(name)", "-u", key]) }
    }
    return true
  }

  /// Starts a dead pane again, with the command or the login shell. tmux
  /// refuses when the pane's program still runs, unless `createIdle` made the
  /// pane and the start has a command. This then ends the idle command. A
  /// respawn without a command runs the pane's last one again, which would be
  /// the idle command. The new program gets the
  /// variables that the pane's tmux session holds, and the server's value of
  /// each one that the session lacks. This unsets each one that `env` lacks,
  /// except a value that tmux copied from a terminal, such as a forwarded
  /// SSH_AUTH_SOCK. When macOS refuses a terminal, this replaces the pane,
  /// which loses its scrollback. This closes the pane and throws when the host
  /// ran that and it failed, or when tmux can't start the program for another reason and
  /// leaves the pane broken.
  func respawn(_ name: String, cwd: String, env: [String: String], command: String?) throws {
    try respawn(name, cwd: cwd, env: env, arguments: command.map { [$0] } ?? [])
  }

  private func respawn(_ name: String, cwd: String, env: [String: String], arguments: [String]) throws {
    let copied = try copiedFromTerminals()
    for line in try run(["show-environment", "-t", "=\(name)"]).split(separator: "\n") {
      // show-environment prints -NAME for a variable that is marked for removal.
      let key = String((line.hasPrefix("-") ? line.dropFirst() : line).prefix { $0 != "=" })
      // tmux prints a value with a newline over several lines. This skips a
      // further line that doesn't start with a variable name.
      guard key.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil, env[key] == nil,
        !copied.contains(key)
      else { continue }
      try run(["set-environment", "-t", "=\(name)", "-u", key])
    }
    for key in copied.sorted() where baseEnv[key] != nil && env[key] == nil && fallsBack(key, in: name) {
      try run(["set-environment", "-t", "=\(name)", "-u", key])
    }
    let launch = ["-c", cwd] + envArgs(env) + arguments
    let pane = try checkedPane(name)
    if pane.broken {
      return try replaceBrokenPane(pane.target, in: name, launch: launch, attempts: Self.terminalAttempts)
    }
    do {
      try run(Self.respawnArgs(pane.target, launch, replacing: pane.idle && !arguments.isEmpty))
    } catch {
      // Only a fork error leaves the pane broken.
      guard "\(error)".contains("fork failed:") else { throw error }
      guard Self.isRefusedTerminal(error) else {
        closeBrokenPane(pane.target)
        throw error
      }
      usleep(Self.terminalRetryMicroseconds)
      try replaceBrokenPane(pane.target, in: name, launch: launch, attempts: Self.terminalAttempts - 1)
    }
  }

  /// With `replacing`, tmux ends the program that still runs in the pane instead of refusing, so a fork that fails
  /// always leaves the pane without a terminal. Another tmux client can change the pane after sbd read it, so the
  /// call checks the pane itself. tmux expands the option name of `set-option -F` as a format, refuses a name that
  /// is not an option, and skips the rest of a call that fails. The name is `startingOption` only for a pane that
  /// `deadFormat` matches and `brokenFormat` doesn't.
  static func respawnArgs(_ target: String, _ launch: [String], replacing: Bool = false) -> [String] {
    let pane = ["-t", target]
    let free = "#{&&:\(deadFormat),#{==:\(brokenFormat),0}}"
    let option = replacing ? "#{?\(free),\(startingOption),the pane runs another program}" : startingOption
    return ["set-option", "-Fp"] + pane
      + [option, replacing ? "1" : startingFormat, ";", "respawn-pane"] + (replacing ? ["-k"] : [])
      + pane + launch
      + [";"] + ownerArgs(target) + [";", "set-option", "-pu"] + pane + [startingOption]
  }

  /// Starts a new window in the broken pane's tmux session, which keeps the attached terminals, and closes the
  /// broken pane. When `new-window` fails, tmux skips the rest of the call.
  private func replaceBrokenPane(_ broken: String, in name: String, launch: [String], attempts: Int) throws {
    do {
      // tmux prints a newline for an option that is set to nothing, and nothing for one that is not set.
      let format = try run(["show-options", "-pqv", "-t", broken, Self.deadMessageOption])
      // Swift reads a carriage return and the newline after it as one Character.
      let keepFormat =
        format.isEmpty
        ? [] : [";"] + deadMessageFormatArgs(name, String(decoding: format.utf8.dropLast(), as: UTF8.self))
      try retryingRefusedTerminal(attempts: attempts) {
        try run(
          ["new-window", "-t", "=\(name):"] + launch + [";"] + Self.ownerArgs("=\(name):") + keepFormat + [";"]
            + closeBrokenArgs(broken))
      }
    } catch {
      // A start that was not sent must leave the panes as the last read showed them, so the next try can use them.
      if !error.sentNothingToHost { closeBrokenPane(broken) }
      throw error
    }
  }

  private func closeBrokenPane(_ target: String) {
    _ = try? run(closeBrokenArgs(target))
  }

  /// Closes the pane when it is still broken. `if-shell` accepts a target that names another session's pane, so
  /// `kill-pane` names the target again.
  private func closeBrokenArgs(_ target: String) -> [String] {
    ["if-shell", "-F", "-t", target, Self.brokenFormat, "kill-pane -t \(target)"]
  }

  /// Whether the pane's session should drop its value of a variable that tmux
  /// copies from terminals and that sbd also has, so that the pane gets sbd's
  /// value. A terminal without the variable, as the app's, leaves a mark that
  /// removes it. A forwarded agent's socket goes away when its SSH login ends.
  /// This asks for the variable by name, because a line of the full listing
  /// can belong to another variable's multi-line value.
  private func fallsBack(_ key: String, in name: String) -> Bool {
    guard let held = try? run(["show-environment", "-t", "=\(name)", key]) else { return false }
    if held.hasPrefix("-") { return true }
    guard key == "SSH_AUTH_SOCK" else { return false }
    var path = Array(held.utf8.dropFirst(key.utf8.count + 1))
    if path.last == UInt8(ascii: "\n") { path.removeLast() }
    return !machine.exists(String(decoding: path, as: UTF8.self))
  }

  /// The variables that tmux copies from each terminal that attaches.
  private func copiedFromTerminals() throws -> Set<String> {
    Set(try run(["show-options", "-gv", "update-environment"]).split(separator: "\n").map(String.init))
  }

  private func envArgs(_ env: [String: String]) -> [String] {
    env.sorted { $0.key < $1.key }.flatMap { ["-e", "\($0.key)=\($0.value)"] }
  }

  /// The line that a dead pane shows below its last screen.
  func setDeadMessage(_ name: String, _ message: String) throws {
    try run(deadMessageArgs(name, message))
  }

  private static let deadMessageOption = "remain-on-exit-format"

  /// The option is a tmux format.
  /// tmux runs the command in `#(…)`.
  /// The code doubles each `#`, so the message shows as written.
  private func deadMessageArgs(_ name: String, _ message: String) -> [String] {
    deadMessageFormatArgs(name, message.replacingOccurrences(of: "#", with: "##"))
  }

  private func deadMessageFormatArgs(_ name: String, _ format: String) -> [String] {
    // tmux reads a semicolon at the end of an argument as the end of the command.
    let value = format.hasSuffix(";") ? "\(format.dropLast())\\;" : format
    return ["set-option", "-p", "-t", "=\(name):", Self.deadMessageOption, value]
  }

  func kill(_ name: String) {
    _ = try? run(["kill-session", "-t", "=\(name)"])
  }

  /// Closes the pane's tmux session. A session or a server that is already gone counts as closed. Any other
  /// failure throws.
  func close(_ name: String, on machine: (any Machine)? = nil) throws {
    do {
      try run(["kill-session", "-t", "=\(name)"], on: machine)
    } catch let error
      where TerminalHost.isNoServer(error) || "\(error)".hasPrefix("tmux kill-session: can't find session")
    {
    }
  }

  /// Pastes `text` with bracketed paste, then `attachments` as a paste of its
  /// own, then presses Enter. Claude Code attaches the images of a paste that
  /// holds only image paths, and leaves paths inside other text as text. It
  /// leaves copy mode first, where Enter would not reach the program.
  ///
  /// With `mark`, the tmux command that presses Enter also saves the mark, and only when Enter succeeds, so `entered`
  /// can tell later whether Enter ran. It then throws `NoAnswer` when a command that types got no answer. Once text is
  /// in the prompt box, any command that got no answer or was not sent does, because the user can submit that text.
  func paste(_ name: String, _ text: String, attachments: String? = nil, mark: String? = nil) throws {
    let target = "=\(name):"
    try leaveCopyMode(target)
    // The text goes in on stdin, because tmux strips a trailing semicolon
    // from a command argument.
    let buffer = "sb-\(name)"
    var textInBox = false
    func step(_ args: [String], input: Data? = nil, types: Bool = true) throws {
      guard mark != nil, textInBox || types else {
        try run(args, input: input)
        return
      }
      let r: CommandResult
      do { r = try result(of: args, input: input) } catch {
        if !textInBox, error.sentNothingToHost { throw error }
        throw NoAnswer(description: "\(error)")
      }
      if r.timedOut { throw NoAnswer(description: "tmux \(args[0]) did not end in time") }
      _ = try output(of: args, r)
    }
    for part in [text, attachments ?? ""] where !part.isEmpty {
      try step(["load-buffer", "-b", buffer, "-"], input: Data(part.utf8), types: false)
      try step(["paste-buffer", "-p", "-d", "-b", buffer, "-t", target])
      textInBox = true
      // Claude Code treats an Enter or a paste that arrives in the same read
      // as the paste as part of the pasted text.
      work.sleep(microseconds: 300_000)
    }
    // The option is the session's. A pane's option is lost when `replaceBrokenPane` replaces the pane.
    let save = mark.map { [";", "set-option", "-t", target, Self.enteredOption, $0] } ?? []
    try step(["send-keys", "-t", target, "Enter"] + save)
  }

  /// `paste` may have typed into the pane, and one of its commands got no answer or was not sent.
  struct NoAnswer: Error, CustomStringConvertible {
    var description: String
  }

  private static let enteredOption = "@sb-entered"

  /// Whether the last Enter that `paste` pressed with a mark had this one. It is false when the tmux session or the
  /// server is gone. It throws when tmux gave any other answer.
  func entered(_ name: String, mark: String, on machine: any Machine) throws -> Bool {
    // `show-options -q` prints the same nothing for a missing session and for an option that is not set.
    let args = [
      "display-message", "-p", "-t", "=\(name):", "session#{session_name} entered#{\(Self.enteredOption)}",
    ]
    let r = try result(of: args, on: machine)
    if r.timedOut { throw APIError("tmux display-message did not end in time") }
    if r.status != 0, Self.saysNoServer(r.stderr) || r.stderr.contains("can't find") { return false }
    switch try output(of: args, r) {
    case "session\(name) entered\(mark)\n": return true
    case let other where other.hasSuffix("\n") && other.hasPrefix("session\(name) entered"): return false
    // tmux prints an empty name for a session that is gone.
    case "session entered\n": return false
    case let other: throw APIError("tmux did not say what \(name) entered last: \(other)")
    }
  }

  /// What `type-held` types into a pane, without Enter.
  enum HeldAction: Equatable {
    /// A bracketed paste of the text.
    case paste(String)
    /// This many presses of Delete.
    case delete(Int)
  }

  enum HeldResult: Equatable {
    case typed
    /// The pane no longer reads as the capture, and nothing was typed.
    case changed
    /// This tmux can't compare the pane with the capture, and nothing was typed.
    case cantCompare
  }

  private static func heldBuffer(_ name: String) -> String { "sb-held-\(name)" }

  /// Leaves copy mode and gives tmux the text of a paste. The text goes in on stdin, so no process argument holds it.
  /// Both take a round trip to a host each, so they run before the read that `typeHeld` compares the pane with. A
  /// load that reports a failure can still have reached tmux, so the buffer is deleted then.
  func prepareHeld(_ name: String, _ action: HeldAction) throws {
    try leaveCopyMode("=\(name):")
    guard case .paste(let text) = action else { return }
    do {
      try run(["load-buffer", "-b", Self.heldBuffer(name), "-"], input: Data(text.utf8))
    } catch {
      forgetHeld(name, action)
      throw error
    }
  }

  /// Deletes the text that `prepareHeld` gave tmux. A paste that succeeds deletes it itself.
  func forgetHeld(_ name: String, _ action: HeldAction) {
    if case .paste = action { _ = try? run(["delete-buffer", "-b", Self.heldBuffer(name)]) }
  }

  /// Types into the pane that `capture` read, only while that pane still prints the capture's `modes`. tmux compares
  /// and types in one command, so no restart of the pane's program, new pane, or mode change comes between them. tmux
  /// answers for the active pane when the target names a pane that is gone, so the compared line holds the pane's id.
  /// It throws when tmux doesn't say what it did, and the text can then be in the pane.
  func typeHeld(_ name: String, _ action: HeldAction, ifStill capture: PromptCapture) throws -> HeldResult {
    let target = "=\(name):.\(capture.paneId)"
    let types: String
    switch action {
    case .paste: types = "paste-buffer -p -d -b '\(Self.heldBuffer(name))' -t '\(target)'"
    case .delete(let count): types = "send-keys -N \(count) -t '\(target)' BSpace"
    }
    let output = try run([
      "if-shell", "-F", "-t", target, "#{==:\(Self.cursorFormat),\(capture.modes)}",
      "\(types) ; display-message -p typed", "display-message -p 'changed #{==:1,1}'",
    ])
    switch output.trimmingCharacters(in: .whitespacesAndNewlines) {
    case "typed":
      // Claude Code treats a paste that arrives in the same read as this one as part of it.
      work.sleep(microseconds: 300_000)
      return .typed
    case "changed 1": return .changed
    case let other where other.hasPrefix("changed"): return .cantCompare
    default: throw APIError("tmux did not say whether it typed into \(name)")
    }
  }

  /// Presses tmux keys, such as Up or Escape, in the pane. It leaves copy
  /// mode first, where the keys would not reach the program.
  func press(_ name: String, _ keys: [String]) throws {
    let target = "=\(name):"
    try leaveCopyMode(target)
    try run(["send-keys", "-t", target] + keys)
  }

  private func leaveCopyMode(_ target: String) throws {
    if (try? run(["display-message", "-p", "-t", target, "#{pane_in_mode}"]))?.hasPrefix("1") == true {
      try run(["send-keys", "-t", target, "-X", "cancel"])
    }
  }

  /// The visible screen as text, with wrapped lines joined. `history` adds
  /// that many lines of scrollback above it. `colors` keeps the colors as
  /// SGR escape sequences, which `ClaudeScreen.promptIsEmpty` reads.
  func screen(_ name: String, history: Int = 0, colors: Bool = false) throws -> String {
    try run(Self.captureArgs(name, colors: colors, start: history > 0 ? "-\(history)" : nil))
  }

  /// What `screenAndCursor` reads of a tmux session's active pane.
  struct PromptCapture {
    /// The tmux id of the pane, such as `%3`.
    var paneId: String
    /// The pid of the pane's process, or nil when the pane has none.
    var pid: Int?
    /// The visible screen with its colors, one row of the pane per line.
    var text: String
    /// The row of the visible cursor, or nil when the program hides the cursor.
    var cursorRow: Int?
    /// Whether the tmux session has one window with one pane. Only then is the active pane the one whose process
    /// sbd checked.
    var solePane: Bool
    /// Whether the pane's program has bracketed paste on. Without it, tmux pastes each new line as a Return. It is
    /// false for a tmux before 3.7, which can't say.
    var bracketedPaste: Bool
    /// Whether the pane's program exited or never started.
    var dead: Bool
    /// Whether a key that tmux sends reaches the pane's program: the pane is in no tmux mode and its input is on.
    var takesKeys: Bool
    /// Whether the pane runs the program that sbd started in it, in this tmux session, as `ownerOption` says.
    var ownPane: Bool
    /// The line of `cursorFormat` as tmux printed it.
    var modes: String

    /// The pane and its process, as a `type-held` reply names them.
    var process: String? { pid.map { "\(paneId) \($0)" } }
  }

  /// The pane's screen, cursor, and modes. tmux reads them in one call. The modes print before and after the screen,
  /// and this throws unless both lines are there and equal, so an output that a timeout cut short never reads as a
  /// screen.
  func screenAndCursor(_ name: String, on machine: (any Machine)? = nil) throws -> PromptCapture {
    let target = "=\(name):"
    let cursor = ["display-message", "-p", "-t", target, Self.cursorFormat]
    let output = try run(
      cursor + [";"] + Self.captureArgs(name, colors: true, joined: false) + [";"] + cursor, on: machine)
    let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
    guard lines.count > 3, lines.last == "", let first = lines.first, first == lines[lines.count - 2] else {
      throw APIError("the screen read of \(name) is cut short")
    }
    let fields = first.split(separator: " ")
    // `typeHeld` puts the line in a tmux format and in a quoted command, where another character could end either.
    guard fields.count == 13, fields[0] == "cursor", let row = Int(fields[2]), fields[6].hasPrefix("%"),
      fields[6].dropFirst().allSatisfy(\.isNumber), fields[7].hasPrefix("pid"),
      first.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || " %-".contains($0)) })
    else {
      throw APIError("tmux display-message: can't read the cursor of \(name)")
    }
    let pid = Int(fields[7].dropFirst(3)).flatMap { $0 > 0 ? $0 : nil }
    return PromptCapture(
      paneId: String(fields[6]), pid: pid, text: lines[1..<(lines.count - 2)].joined(separator: "\n"),
      cursorRow: fields[1] == "1" ? row : nil,
      solePane: fields[3] == "1" && fields[4] == "1", bracketedPaste: fields[5] == "paste1",
      dead: fields[8] != "dead0" || pid == nil, takesKeys: fields[9] == "mode0" && fields[10] == "off0",
      ownPane: fields[12] == "own1", modes: String(first))
  }

  /// A tmux that lacks a variable prints nothing for it, and tmux 3.8 prints no pid for a pane whose program exited.
  /// The word before each such variable keeps the field in place.
  static let cursorFormat =
    "cursor #{cursor_flag} #{cursor_y} #{session_windows} #{window_panes} paste#{bracket_paste_flag} #{pane_id} "
    + "pid#{pane_pid} dead#{pane_dead} mode#{pane_in_mode} off#{pane_input_off} x#{cursor_x} "
    + "own#{==:#{\(ownerOption)},\(ownerFormat)}"

  /// The pane's whole scrollback and its visible screen as text, without colors. After `clearHistory` and a
  /// respawn, a dead pane's text is only the new program's output.
  func deadScreen(_ name: String) throws -> String {
    try run(Self.captureArgs(name, colors: false, start: Self.firstHistoryLine))
  }

  /// The `-S` value of the oldest line of scrollback.
  static let firstHistoryLine = "-"

  /// The `capture-pane` arguments of the pane's screen. Here `-S` is the first line of scrollback, not the socket.
  /// A nil `start` captures only the visible screen. `joined` puts the rows of a wrapped line on one line, so the
  /// lines no longer match the cursor's row.
  private static func captureArgs(
    _ name: String, colors: Bool, start: String? = nil, joined: Bool = true
  ) -> [String] {
    ["capture-pane", "-p"] + (joined ? ["-J"] : []) + (colors ? ["-e"] : []) + (start.map { ["-S", $0] } ?? []) + [
      "-t", "=\(name):",
    ]
  }

  /// Prints the exit status of the command in `$@` and its output, with a NUL after each. An `x` ends the
  /// output, so the shell keeps the newlines at the end of a screen.
  static let answeredScript = #"out=$("$@" 2>&1; s=$?; printf x; exit $s); printf '%s\0%s\0' "$?" "$out""#

  /// The visible screen, read through `machine` in a form that shows tmux answered: tmux's exit status and
  /// the screen, each ended by a NUL. `start` adds scrollback from that line, as `-S` reads it. It throws for any
  /// other output, which a capture that its timeout ended gives, and for a capture that tmux refused.
  func answeredScreen(
    _ name: String, colors: Bool = false, start: String? = nil, on machine: any Machine
  ) throws -> String {
    let capture = ["-S", socket, "-f", conf] + Self.captureArgs(name, colors: colors, start: start)
    let r = try machine.run(
      "/bin/sh", ["-c", Self.answeredScript, "sb", tmux] + capture, env: baseEnv, input: nil, timeout: timeout)
    guard r.status == 0 else { throw APIError("the screen read of \(name) exited with status \(r.status)") }
    let f = try RemoteSite.fields(Data(r.stdout.utf8), count: 2, of: "the screen read of \(name)")
    guard f[1].hasSuffix("x") else { throw APIError("the screen read of \(name) is cut short") }
    let output = String(f[1].dropLast())
    guard f[0] == "0" else {
      throw APIError("tmux capture-pane: \(output.trimmingCharacters(in: .whitespacesAndNewlines))")
    }
    return output
  }

  /// The last `count` lines that the pane's program printed, without the
  /// line that tmux adds when the program exits.
  func lastLines(_ name: String, _ count: Int) -> [String]? {
    guard let text = try? screen(name, history: 200) else { return nil }
    let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty && !$0.hasPrefix("Pane is dead (") }
    return lines.isEmpty ? nil : Array(lines.suffix(count))
  }

  /// Empties the pane's visible screen and deletes its scrollback. On a dead pane, the line that tmux shows below
  /// the last screen goes too. A broken pane's screen is already empty.
  func clearScreen(_ name: String) throws {
    let pane = try checkedPane(name)
    if !pane.broken { try run(["send-keys", "-R", "-t", pane.target]) }
    try run(["clear-history", "-t", pane.target])
  }

  /// Deletes the pane's scrollback. The visible screen stays.
  func clearHistory(_ name: String, on machine: (any Machine)? = nil) throws {
    try run(["clear-history", "-t", "=\(name):"], on: machine)
  }
}
