import Foundation
import SwitchboardCore

/// Reads the words of a git command. Both the shell that a command runs in and its timeout follow from them.
enum GitWords {
  /// The global options of git whose value is the next word.
  private static let valued: Set<String> = [
    "-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env", "--attr-source", "--super-prefix",
    "--shallow-file",
  ]

  /// The words of `command` from git's subcommand on, or nil when its program is not git. Before the subcommand, a
  /// word after one of `valued` is that option's value, and each other word that starts with `-` is an option.
  static func fromSubcommand(_ command: [String]) -> ArraySlice<String>? {
    guard let program = command.first, (program as NSString).lastPathComponent == "git" else { return nil }
    var words = command.dropFirst()
    while let word = words.first, word.hasPrefix("-") { words = words.dropFirst(valued.contains(word) ? 2 : 1) }
    return words
  }

  /// Whether `command` is git's `worktree add` or `worktree remove`.
  static func changesWorktree(_ command: [String]) -> Bool {
    guard let words = fromSubcommand(command), words.first == "worktree" else { return false }
    return words.dropFirst().first.map { $0 == "add" || $0 == "remove" } == true
  }
}

/// A host that sbd reaches over one connection. Each member runs as one framed command of a `RemoteShell`.
/// Paths go to the host as given, so `~` is not expanded.
///
/// The connection's shell runs one command at a time. A command with a `channelUse` runs beside it, so the others do
/// not wait for it.
///
/// When the host is not connected, `run` and `createFolder` throw, and the other members return
/// nil, false, or none. So a nil, false, or empty result is a fact about the host only when the
/// host's link is connected at the time of the call. A caller must check the link before it
/// decides anything from such a result.
///
/// A file member also returns nil, false, or none when its script ends with a status that the script
/// does not choose: the host's timeout ended it, or the host could not run it. The machine reports
/// that call to its `AnswerCheck` as a command that got no answer. It reports a `run` that a signal
/// ended the same way, because the host's timeout ends a program with a signal. A `read` with a count
/// above 0 is an answer whatever the status when every byte it asked for came back.
///
/// It differs from `LocalMachine` in these ways. A missing program returns status 126 or 127
/// where `LocalMachine` throws. A program that its timeout ends returns 143, or 137 after
/// SIGKILL, where `LocalMachine` returns 15. Under a set `env`, the program may also see `PWD`,
/// `SHLVL`, and `_`. `read` and `size` return nil for anything but a regular file.
struct SSHMachine: Machine {
  private static let fileTimeout = sharedSeconds
  /// A local deadline this long after a command's timeout leaves the host time to answer.
  static let defaultDeadlineSlack = 15.0

  /// A command other than git with a longer timeout runs in a shell of its own.
  static let sharedSeconds = 30.0

  /// Signal numbers differ between macOS and Linux, so the host gets a name and never a number.
  private static let signalNames: [Int32: String] = [
    SIGHUP: "HUP", SIGINT: "INT", SIGQUIT: "QUIT", SIGKILL: "KILL", SIGTERM: "TERM", SIGSTOP: "STOP",
    SIGCONT: "CONT", SIGUSR1: "USR1", SIGUSR2: "USR2",
  ]

  /// The statuses that a shell gives a program that SIGKILL or SIGTERM ended.
  private static let signalStatuses: Set<Int32> = [137, 143]

  /// Runs its last argument with a shell beside the connection's shell, as `HostLink.withChannel` does. The date is
  /// when the command's time to start ends.
  typealias Channel = @Sendable (HostChannelUse, Date?, (any HostShell) throws -> RemoteResult) throws -> RemoteResult

  private let shell: @Sendable () throws -> any HostShell
  private let channel: Channel
  private let deadlineSlack: Double
  private let check: AnswerCheck?

  /// `shell` returns the host's open shell, and throws when the host is not connected. Without a `channel`, every
  /// command runs in that shell. `check` gets the error of each command that was not sent or got no answer.
  init(
    shell: @escaping @Sendable () throws -> any HostShell, channel: Channel? = nil,
    deadlineSlack: Double = SSHMachine.defaultDeadlineSlack, check: AnswerCheck? = nil
  ) {
    self.shell = shell
    self.channel = channel ?? { try $2(shell()) }
    self.deadlineSlack = deadlineSlack
    self.check = check
  }

  /// The git commands that wait for a remote or check out a whole tree.
  private static let longGit: Set<String> = ["fetch", "ls-remote", "push", "switch"]

  /// Where the command runs beside the connection's shell, or nil when it runs in that shell. The timeout decides for
  /// any program but git. sbd's git reads have a long timeout and answer at once in most repos, so the subcommand
  /// decides for git. A git read can still take long in a big repo, so it runs beside the connection's shell unless the
  /// host opens no other session.
  static func channelUse(_ command: [String], timeout: Double?) -> HostChannelUse? {
    guard let words = GitWords.fromSubcommand(command) else {
      return timeout.map { $0 > sharedSeconds } == true ? .long : nil
    }
    return words.first.map(longGit.contains) == true || GitWords.changesWorktree(command) ? .long : .git
  }

  /// The timeout of a command of a request with `limit`, and the seconds that the command may wait before it is sent.
  /// The command then ends at most `RemoteSite.commandSeconds` after the limit, however long it waited.
  static func bounded(_ timeout: Double?, by limit: HostReadLimit) -> (timeout: Double, wait: Double) {
    let remaining = limit.remaining
    let longest = max(remaining, RemoteSite.commandSeconds)
    let timeout = min(timeout ?? longest, longest)
    return (timeout, min(remaining, remaining + RemoteSite.commandSeconds - timeout))
  }

  /// Sends one command. An error means that the command was not sent, as `sentNothingToHost` says, or got no answer. A
  /// command of a request with a `HostReadLimit.request` is not sent once that limit passed.
  private func send(
    _ command: [String], env: [String: String]?, input: Data?, timeout asked: Double?
  ) throws -> RemoteResult {
    let bound = HostReadLimit.request.map { Self.bounded(asked, by: $0) }
    let timeout = bound?.timeout ?? asked
    let deadline = timeout.map { $0 + deadlineSlack }
    // The wait for a session, its handshake, and the shell's earlier command all take from this one time.
    let sendBy = deadline.map { Date().addingTimeInterval(min($0, bound?.wait ?? $0)) }
    func run(in shell: any HostShell) throws -> RemoteResult {
      try shell.run(command, env: env, input: input, timeout: timeout, deadline: deadline, sendBy: sendBy)
    }
    do {
      try HostReadLimit.request?.requireTimeToSend()
      guard let use = Self.channelUse(command, timeout: asked) else { return try run(in: shell()) }
      return try channel(use, sendBy, run)
    } catch {
      check?.missed(error)
      throw error
    }
  }

  func run(
    _ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?
  ) throws -> CommandResult {
    let r = try send([executable] + args, env: env, input: input, timeout: timeout)
    if Self.signalStatuses.contains(r.status) {
      unanswered("\(executable) ended with status \(r.status), which a signal or its timeout gives")
    }
    return CommandResult(
      status: r.status, stdout: String(decoding: r.stdout, as: UTF8.self),
      stderr: String(decoding: r.stderr, as: UTF8.self),
      timedOut: timeout != nil && Self.signalStatuses.contains(r.status))
  }

  private func unanswered(_ what: String) {
    logLine("host: \(what)")
    check?.missed(APIError(what))
  }

  private func fileCommand(_ command: [String]) throws -> RemoteResult {
    try send(command, env: nil, input: nil, timeout: Self.fileTimeout)
  }

  /// The command's stdout when it exits 0, and nil when it exits with `RemoteShellProtocol.noStatus`, which is
  /// how a file script answers no. Any other status is the script's answer only when stdout holds `complete` bytes.
  /// A `complete` of 0 doesn't count, because empty stdout doesn't show that the script ran.
  /// Otherwise the result is nil and the check gets the call, as for a host that is not connected.
  private func output(_ what: String, _ command: [String], complete: Int? = nil) -> Data? {
    do {
      let r = try fileCommand(command)
      if r.status == 0 { return r.stdout }
      if r.status == RemoteShellProtocol.noStatus { return nil }
      if let complete, complete > 0, r.stdout.count == complete { return r.stdout }
      unanswered("\(what) ended with status \(r.status)")
      return nil
    } catch {
      logLine("host: \(what) did not run: \(error)")
      return nil
    }
  }

  private func stat(_ what: String, _ command: (RemoteShellProtocol.StatFormat) -> [String]) -> (
    size: UInt64, modified: Date
  )? {
    // Before the handshake the format is unknown, and `run` then throws for every command.
    let format = (try? shell())?.ready?.stat ?? .bsd
    guard let text = output(what, command(format)) else { return nil }
    let parsed = RemoteShellProtocol.parseStat(String(decoding: text, as: UTF8.self))
    if parsed == nil { unanswered("\(what) printed no size and time") }
    return parsed
  }

  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? {
    // GNU `head -c -N` prints all but the last N bytes.
    if let count, count < 0 { return nil }
    return output("read", RemoteShellProtocol.read(path, from: offset, count: count), complete: count)
  }

  func size(_ path: String) -> UInt64? {
    stat("size") { RemoteShellProtocol.size(path, $0) }?.size
  }

  func exists(_ path: String) -> Bool {
    output("exists", RemoteShellProtocol.exists(path)) != nil
  }

  func isFolder(_ path: String) -> Bool {
    output("isFolder", RemoteShellProtocol.isFolder(path)) != nil
  }

  func modified(_ path: String) -> Date? {
    stat("modified") { RemoteShellProtocol.modified(path, $0) }?.modified
  }

  func list(_ folder: String) -> [String] {
    (output("list", RemoteShellProtocol.list(folder)) ?? Data())
      .split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
  }

  func find(_ name: String, inFoldersOf parent: String) -> String? {
    guard let path = output("find", RemoteShellProtocol.find(name, inFoldersOf: parent)) else { return nil }
    guard !path.isEmpty else {
      unanswered("find printed no path")
      return nil
    }
    // No string names a path whose bytes are not UTF-8.
    return String(bytes: path, encoding: .utf8)
  }

  func createFolder(_ path: String) throws {
    let r = try fileCommand(RemoteShellProtocol.createFolder(path))
    guard r.status == 0 else {
      let text = String(decoding: r.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      throw APIError(text.isEmpty ? "mkdir on the host exited with status \(r.status)" : text)
    }
  }

  func signal(_ pid: Int, _ signal: Int32) {
    guard Processes.isValidPid(pid) else { return }
    guard let name = Self.signalNames[signal] else {
      logLine("host: signal \(signal) has no name that a host knows, so pid \(pid) got nothing")
      return
    }
    logFailure("host: signal did not run") {
      // The shell's `kill` exits 1 when it can't signal the process, which is its answer.
      let status = try fileCommand(RemoteShellProtocol.signal(name: name, pid: pid)).status
      if status > 1 { unanswered("signal ended with status \(status)") }
    }
  }
}
