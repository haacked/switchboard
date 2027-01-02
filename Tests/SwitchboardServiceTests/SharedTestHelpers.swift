import Foundation
import SwitchboardCore
import Testing
import os

@testable import SwitchboardService

extension CustomTestStringConvertible where Self: RawRepresentable, Self.RawValue == String {
  var testDescription: String { rawValue }
}

/// The IPv4 address that `getsockname` or `getpeername` reads for the socket.
private func address(
  _ fd: Int32, _ read: (Int32, UnsafeMutablePointer<sockaddr>, UnsafeMutablePointer<socklen_t>) -> Int32
) -> sockaddr_in? {
  var addr = sockaddr_in()
  var length = socklen_t(MemoryLayout<sockaddr_in>.size)
  let named = withUnsafeMutablePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { read(fd, $0, &length) == 0 }
  }
  return named ? addr : nil
}

/// The address that an IPv4 socket is bound to.
func boundAddress(_ fd: Int32) -> sockaddr_in? { address(fd, getsockname) }

/// The port that an IPv4 socket is bound to.
func boundPort(_ fd: Int32) -> Int? { boundAddress(fd).map { Int(UInt16(bigEndian: $0.sin_port)) } }

/// The port of the remote end of a connected IPv4 socket.
func peerPort(_ fd: Int32) -> Int? { address(fd, getpeername).map { Int(UInt16(bigEndian: $0.sin_port)) } }

/// A connection to the port that sends nothing. The caller closes it.
func idleConnection(_ port: Int) throws -> Int32 {
  let fd = socket(AF_INET, SOCK_STREAM, 0)
  guard fd >= 0 else { throw APIError("can't open a socket: \(String(cString: strerror(errno)))") }
  var addr = sockaddr_in()
  addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  addr.sin_family = sa_family_t(AF_INET)
  addr.sin_port = in_port_t(UInt16(port)).bigEndian
  addr.sin_addr.s_addr = inet_addr("127.0.0.1")
  let connected = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
    }
  }
  guard connected else {
    close(fd)
    throw APIError("can't connect to 127.0.0.1:\(port)")
  }
  return fd
}

/// Whether a new socket can bind the port within the seconds.
func portFrees(_ port: Int, within seconds: Double) -> Bool {
  let deadline = Date().addingTimeInterval(seconds)
  repeat {
    if let fd = try? LocalPort.listen(port) {
      close(fd)
      return true
    }
    Thread.sleep(forTimeInterval: 0.02)
  } while Date() < deadline
  return false
}

/// base64url without padding, computed apart from the code under test.
func base64URL(_ data: Data) -> String {
  data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    .replacingOccurrences(of: "=", with: "")
}

/// One case of a parameterized test, described by the name of the test it stands for.
struct Named<Value: Sendable>: Sendable, CustomTestStringConvertible {
  let testDescription: String
  let value: Value

  init(_ name: String, _ value: Value) {
    testDescription = name
    self.value = value
  }
}

/// A machine with no files, no folders, and no processes. Each double gives its own `run`.
protocol InertMachine: Machine {}

extension InertMachine {
  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? { nil }
  func size(_ path: String) -> UInt64? { nil }
  func exists(_ path: String) -> Bool { false }
  func isFolder(_ path: String) -> Bool { false }
  func modified(_ path: String) -> Date? { nil }
  func list(_ folder: String) -> [String] { [] }
  func find(_ name: String, inFoldersOf parent: String) -> String? { nil }
  func createFolder(_ path: String) throws {}
  func signal(_ pid: Int, _ signal: Int32) {}
}

func session(_ id: String, _ kind: SessionKind) -> Session {
  var s = makeSession(id, name: "\(kind.rawValue) \(id)")
  switch kind {
  case .manager: s.manager = true
  case .operator:
    s.manager = true
    s.isOperator = true
  case .operatorChat:
    s.manager = true
    s.operatorChat = true
  case .chat: s.chat = "Flags"
  case .work: break
  }
  return s
}

func isUnread(_ error: any Error) -> Bool { (error as? HostUnread)?.hostName == "mini" }

func live(_ pid: Int) -> PaneRow { PaneRow(pid: pid, dead: false, clients: 0) }

extension Service {
  /// Makes sbd's last read of the session's site show a live Claude pane.
  func showLivePane(_ id: String) {
    queue.sync {
      let name = paneName(id, .claude)
      guard let site = entries[id]?.session.siteKey else {
        mac.snapshot.panes[name] = live(4242)
        return
      }
      var snapshot = siteStates[site]?.snapshot ?? Snapshot()
      snapshot.panes[name] = live(4242)
      siteStates[site, default: SiteState()].snapshot = snapshot
    }
  }
}

/// config.json's `hosts` with one ssh host, mini, which may read only the GitHub repo `repo`.
func miniHosts(listing repo: String) -> [String: JSON] {
  ["mini": ["kind": "ssh", "destination": .string(LinkBench.destination), "repos": .object([repo: "~/repo"])]]
}

/// A quota that every account has spent. `loginWorks` is its answer for every account's login.
struct NoBudget: QuotaBudget {
  var loginWorks = false
  func hasBudget(account: String) -> Bool { false }
  func loginWorks(account: String, since: Int64) -> Bool { loginWorks }
}

/// A machine that answers every command with one result.
struct CannedMachine: InertMachine {
  var result: CommandResult

  func run(
    _ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?
  ) throws -> CommandResult { result }
}

/// Writes an executable bash script to `path`, as a stand-in for claude or gh.
func writeStub(_ path: String, _ text: String) throws {
  try "#!/bin/bash\n\(text)\n".write(toFile: path, atomically: true, encoding: .utf8)
  try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
}

/// The config that keeps a `Service` off the network and away from the user's tools and Codex accounts.
let offlineConfig: [String: JSON] = [
  "codexHomes": [], "github": ["gh": "/usr/bin/false", "url": "http://127.0.0.1:9", "pollSeconds": 0],
  "gitlab": ["glab": "/usr/bin/false"], "depot": ["enabled": false], "trunk": ["path": "/usr/bin/false"],
]

/// The screen of an idle claude with the text in its prompt box.
func promptBoxScreen(_ typed: String = "", ruleWidth: Int = 60) -> String {
  let rule = String(repeating: "─", count: ruleWidth)
  return ["⏺ Done: first", rule, "❯\u{A0}\(typed)", rule, "  ? for shortcuts"].joined(separator: "\n")
}

/// The trimmed output of git in the folder. It commits as `t`.
@discardableResult
func git(_ folder: String, _ args: String...) throws -> String {
  let identity = ["-c", "user.email=t@example.com", "-c", "user.name=t", "-c", "commit.gpgsign=false"]
  let r = try runCommand("/usr/bin/git", ["-C", folder] + identity + args)
  try #require(r.status == 0, Comment(rawValue: "git \(args.joined(separator: " ")): \(r.stderr)"))
  return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Waits until the process's arguments, as `ps` shows them, start with `prefix`. A process that renames itself
/// shows its new name there. The arguments of bash before its exec contain the prefix too, but not at the start.
func waitForArgs(_ p: Process, prefix: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
  let deadline = Date().addingTimeInterval(10)
  while Date() < deadline {
    try #require(
      p.isRunning, "\(p.processIdentifier) exited before its arguments started with \(prefix)",
      sourceLocation: sourceLocation)
    let r = try runCommand("/bin/ps", ["-o", "args=", "-p", String(p.processIdentifier)])
    if r.stdout.hasPrefix(prefix) { return }
    Thread.sleep(forTimeInterval: 0.05)
  }
  Issue.record("\(p.processIdentifier)'s arguments never started with \(prefix)", sourceLocation: sourceLocation)
  throw CancellationError()
}

/// Puts this Mac's lsof on the box's PATH, which holds only `box-bin`, /usr/bin, and /bin. macOS keeps lsof in
/// /usr/sbin.
func addLsof(_ b: SiteBench) throws {
  let path = "\(b.home)/box-bin/lsof"
  try Data("#!/bin/sh\nexec /usr/sbin/lsof \"$@\"\n".utf8).write(to: URL(fileURLWithPath: path))
  chmod(path, 0o755)
}

/// A `/bin/sh -c` process in `folder`, whose git reads no global or system config and commits as `t`.
func gitShell(_ script: String, in folder: String) -> Process {
  let p = Process()
  p.executableURL = URL(fileURLWithPath: "/bin/sh")
  p.arguments = ["-c", script]
  p.currentDirectoryURL = URL(fileURLWithPath: folder)
  p.environment = [
    "PATH": "/usr/bin:/bin", "HOME": folder, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null",
    "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "t",
    "GIT_COMMITTER_EMAIL": "t@example.com",
  ]
  return p
}

extension Service {
  /// Handles `request` on a new thread with `LargeStackThread.stackSize` of stack and waits for the answer. sbd's
  /// `Server` handles each request on its connection's thread the same way. A test's own thread has 512 KB of stack.
  /// A debug build of some requests needs more, such as one that clears the Operator chat.
  func handleOnLargeStack(_ request: Request, origin: RequestOrigin = .mac, caller: Caller = .inProcess) -> Response {
    nonisolated(unsafe) let service = self
    return LargeStackThread.run { service.handle(request, origin: origin, caller: caller) }
  }

  /// Runs the tick. It keeps the panes that the service's snapshot holds, because a stub tmux lists none.
  func tickKeepingPanes() throws {
    queue.sync { mac.snapshot.taken = .max }
    try onLargeStack { self.tick() }
  }

  /// Drops what sbd keeps in memory of the session, then builds it from the store as a start does.
  func reload(_ id: String) throws {
    try queue.sync {
      var entry = Entry(session: try #require(try store.sessions().first { $0.id == id }))
      for event in try store.events(session: id, limit: 1_000) { entry.facts.apply(event) }
      entries[id] = entry
    }
  }

  /// The Inbox item that the session shows now.
  func shownItem(_ id: String) throws -> TriageItem {
    try queue.sync { try #require(summary(id).triage) }
  }

  /// Moves the time of the session's acknowledgment to `at`. The box is immutable, so a changed copy replaces it.
  func setAckTime(_ id: String, _ at: Int64) throws {
    try queue.sync {
      var ack = try #require(entries[id]?.facts.acknowledgment?.value)
      ack.at = at
      entries[id]!.facts.acknowledgment = Box(ack)
    }
  }
}

/// Runs `body` on a new thread with `LargeStackThread.stackSize` of stack and waits for it. A test wraps a direct call
/// of an op such as `spawn` in it. `body` must record no issue, because Swift Testing does not see an issue that
/// another thread records.
func onLargeStack<T: Sendable>(_ body: @escaping () throws -> T) throws -> T {
  nonisolated(unsafe) let body = body
  return try LargeStackThread.run { Result(catching: body) }.get()
}

/// Runs `body` on the service's state queue, with the stack that `onLargeStack` gives it.
func onQueue<T: Sendable>(_ service: Service, _ body: @escaping () throws -> T) throws -> T {
  nonisolated(unsafe) let body = body
  return try onLargeStack { try service.queue.sync { try body() } }
}

/// Runs `body` as if sbd recorded the spool of the host mini.
func whileRecordingSpool(_ service: Service, _ body: () throws -> Void) rethrows {
  service.queue.sync { service.siteStates[.host("mini"), default: SiteState()].recordsSpool = true }
  defer { service.queue.sync { service.siteStates[.host("mini")]?.recordsSpool = false } }
  try body()
}

/// Runs `sql` on the database of the home.
func changeSchema(_ home: Home, _ sql: String) throws {
  let r = try runCommand("/usr/bin/sqlite3", ["-cmd", ".timeout 5000", home.database, sql])
  try #require(r.status == 0, "sqlite3 failed: \(r.stderr)")
}

/// What the error of a save that `refuseSessionSaves` refused contains.
let refusedSave = "save refused by the test"

/// Makes the store refuse each save of a session for which the SQL `condition` holds, and keep every other write. The
/// condition reads the new row as `NEW`.
func refuseSessionSaves(_ home: Home, when condition: String = "1") throws {
  // `Store.save` writes with INSERT OR REPLACE.
  try changeSchema(
    home,
    "CREATE TRIGGER refuse_session BEFORE INSERT ON sessions WHEN \(condition) "
      + "BEGIN SELECT RAISE(ABORT, '\(refusedSave)'); END;")
}

/// Ends what `refuseSessionSaves` started.
func allowSessionSaves(_ home: Home) throws { try changeSchema(home, "DROP TRIGGER refuse_session;") }

/// Makes the store refuse each event of `kind` and keep every other write.
func refuseEvents(_ kind: String, _ home: Home) throws {
  try changeSchema(
    home,
    "CREATE TRIGGER refuse_event BEFORE INSERT ON events WHEN NEW.kind = '\(kind)' "
      + "BEGIN SELECT RAISE(ABORT, 'refused'); END;")
}

/// Ends what `refuseEvents` started.
func allowEvents(_ home: Home) throws { try changeSchema(home, "DROP TRIGGER refuse_event;") }

/// Makes each read and each write of the store's events fail.
func hideEvents(_ home: Home) throws { try changeSchema(home, "ALTER TABLE events RENAME TO events_away;") }

/// Ends what `hideEvents` started.
func showEvents(_ home: Home) throws { try changeSchema(home, "ALTER TABLE events_away RENAME TO events;") }

/// SplitMix64. Two generators with one seed draw one sequence, so they make an id function such as
/// `newSessionID(using:)` try the same candidate ids in the same order.
struct SeededGenerator: RandomNumberGenerator {
  var state: UInt64

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

extension Store {
  /// Every closing record of every project and of no project, newest first.
  func sessionRecords() throws -> [SessionRecord] {
    try (recordedProjects().sorted() + [nil]).flatMap { try recordRows(project: $0) }.map { try $0.record() }
      .sorted { $0.removed > $1.removed }
  }
}

/// A port on 127.0.0.1 for a test that binds it later. The OS gives no socket a port below 49152 by itself, so nothing
/// else in this process takes the port first. Each call answers another port.
func reservedPort() throws -> Int {
  for _ in 0..<1000 {
    let port = nextPort.withLock { next in
      next = next < 29_999 ? next + 1 : 10_000
      return next
    }
    if LocalPort.canBind(port) { return port }
  }
  throw CocoaError(.featureUnsupported)
}

/// It begins at a random port, because the test processes of other sessions run at the same time.
private let nextPort = OSAllocatedUnfairLock(initialState: Int.random(in: 10_000..<30_000))

/// A shell command that gives the repo in the current folder an origin that names github.com/`repository`, which sbd
/// reads from `git remote -v`. Only the push URL names it. git reads an empty local repo, so a start that asks origin
/// for a branch doesn't reach the network.
func addOfflineOrigin(_ repository: String) -> String {
  "git init -q --bare .git/origin.git && git remote add origin \"$PWD/.git/origin.git\""
    + " && git remote set-url --push origin https://github.com/\(repository).git"
}

/// Makes a checkout on branch main with one commit, whose origin is github.com/o/n.
func makeListedCheckout(_ path: String) throws {
  try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
  let p = gitShell(
    "git init -q -b main . && git commit -q --allow-empty -m first && \(addOfflineOrigin("o/n"))", in: path)
  p.standardOutput = FileHandle.nullDevice
  p.standardError = FileHandle.nullDevice
  try p.run()
  p.waitUntilExit()
  try #require(p.terminationStatus == 0, "git in \(path) exited with \(p.terminationStatus)")
}

/// Makes the folder of a Claude account with a login.
func makeClaudeAccount(_ folder: String) throws {
  try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
  try Data("{}".utf8).write(to: URL(fileURLWithPath: "\(folder)/.claude.json"))
}

/// The config of this Mac, whose sessions run no claude or tmux and use a Claude account below `root`.
func macConfig(_ root: String) throws -> [String: JSON] {
  let account = "\(root)/account"
  try makeClaudeAccount(account)
  let own: [String: JSON] = [
    "claude": "/usr/bin/true", "tmux": "/usr/bin/true", "worktreeRoot": .string("\(root)/trees"),
    "claudeConfigDirs": [.string(account)], "sessionNames": ["enabled": false],
  ]
  return offlineConfig.merging(own) { $1 }
}

/// A started session on the host mini, unless `host` names another.
func remoteSession(_ id: String, cwd: String = "/srv/repo", host: String? = "mini") -> Session {
  var s = Session(id: id, name: id, cwd: cwd, claudeSessionId: "u-\(id)", created: 5)
  s.host = host
  s.started = true
  return s
}

/// The facts of a host whose tmux, git, and python do nothing unless the caller names a python.
func stubBoxFacts(home: String, python: String = "/usr/bin/true") -> BoxFacts {
  BoxFacts(
    epoch: 1, home: home, shell: "/bin/sh", user: "", lang: "", tmux: "/usr/bin/true", git: "/usr/bin/true",
    python: python, clockOffsetMs: 0)
}

/// Records whether the terminal of session `s1` shows Claude's prompt box.
func setPromptBox(_ service: Service, shown: Bool) {
  service.queue.sync { _ = service.record("s1", SessionFacts.promptBoxEvent, ["shown": .bool(shown)]) }
}

/// Records what `deliver` and `startClaude` record for a message that resumes the claude of session `s1` with it, and
/// returns its `sent` event. The caller runs it on the state queue.
func recordResume(
  _ service: Service, with prompt: String, by: MessageAuthor = .you, from: String? = nil, extra: [String: JSON] = [:]
) throws -> Event {
  let sent = try service.recordSent("s1", prompt, .resumed, by: by, from: from, extra: extra)
  service.record(
    "s1", "resumed",
    [
      "prompt": .string(prompt), "trigger": .string(LaunchTrigger.send.rawValue), "sent": .number(Double(sent.id)),
    ])
  service.entries["s1"]?.launchSent = sent.id
  return sent
}

/// The id of a hook that ran at `ms`, and `ns` nanoseconds more, by the host's clock.
func hostEventID(at ms: Int64, ns: Int64 = 0) throws -> HostEventID {
  let digits = String(ms * 1_000_000 + ns)
  return try #require(HostEventID("\(String(repeating: "0", count: 20 - digits.count))\(digits)-77-a1b2"))
}

/// The requests that read a session's transcript within `Config.hostReadSeconds`.
let transcriptOps = ["reply", "item-context", "chat-log"]

func requestTranscript(_ op: String, _ service: Service) -> Response {
  // `chat-log` reads a work session only with this role.
  service.handleOnLargeStack(Request(op: op, args: ["session": "s1", "role": "assistant"]))
}

/// Writes a Claude transcript whose only message is the reply `text`.
func writeReply(_ text: String, to path: String) throws {
  let line: JSON = [
    "type": "assistant", "isSidechain": false,
    "message": ["role": "assistant", "content": [["type": "text", "text": .string(text)]]],
  ]
  try write(line.text + "\n", to: path)
}
