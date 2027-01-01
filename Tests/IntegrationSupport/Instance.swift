import Foundation
import SwitchboardCore
import TestHomes
import Testing

struct TestError: Error, CustomStringConvertible {
  let description: String
}

/// The path with every symlink resolved, as `pwd -P` prints it. /tmp is a link to /private/tmp.
func real(_ path: String) -> String {
  guard let resolved = realpath(path, nil) else { return path }
  defer { free(resolved) }
  return String(cString: resolved)
}

/// A command's exit status and both streams, for a failure message.
func text(_ r: CommandResult) -> String { "exit \(r.status), stdout: \(r.stdout), stderr: \(r.stderr)" }

/// Makes a write to a closed socket or pipe fail with EPIPE. By default it ends the test process, and the tests that
/// have not run yet never run. macOS refuses SO_NOSIGPIPE on a socket whose peer has already closed.
let ignoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()

/// A private sbd for one test, with its own SB_HOME, tmux server, and stub
/// claude (Fixtures/claude-stub). Fixtures/reap ends the processes that the
/// home started: deinit runs it, and so does a watcher process after this
/// test process exits, as when it crashes or is killed.
final class Instance {
  static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()
  /// The folder that holds sb and sbd. SwiftPM builds them next to the test
  /// bundle, so `swift test -c release` uses the release builds. `SB_BIN_DIR`
  /// overrides the folder.
  static let bin = binDir(
    testBundle: testBundle, override: ProcessInfo.processInfo.environment["SB_BIN_DIR"])

  #if os(Linux)
    // The bundle on Linux is a program, and Bundle(for:) gives the folder that holds it.
    static let testBundle = ownExecutable().path
  #else
    static let testBundle = Bundle(for: Instance.self).bundlePath
  #endif

  static func binDir(testBundle: String, override: String?) -> String {
    override ?? URL(fileURLWithPath: testBundle).deletingLastPathComponent().path
  }
  static let stub = root.appendingPathComponent("Tests/IntegrationTests/Fixtures/claude-stub").path
  static let codexStub = root.appendingPathComponent("Tests/IntegrationTests/Fixtures/codex-stub").path
  static let slowShell = root.appendingPathComponent("Tests/IntegrationTests/Fixtures/slow-shell").path

  private static let offlineGit = root.appendingPathComponent("Tests/IntegrationTests/Fixtures/offline-git").path

  /// git's own folder of helper programs, or nil when git doesn't say.
  private static let gitCore: String? = {
    guard let r = try? runCommand("/usr/bin/git", ["--exec-path"]), r.status == 0 else { return nil }
    return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
  }()

  /// Makes the folder where the git of sbd and of its sessions finds its helper programs: links to git's own, with
  /// Fixtures/offline-git in place of the https helper. Many fixture repos have an origin on github.com, and sbd asks
  /// origin for the branch of a new worktree. No URL is rewritten, because sbd reads origin's URL to find the repo.
  private func makeOfflineGit() throws -> String {
    let core = try #require(Instance.gitCore)
    let folder = "\(home.path)/git-core"
    let files = FileManager.default
    guard !files.fileExists(atPath: folder) else { return folder }
    try files.createDirectory(atPath: folder, withIntermediateDirectories: true)
    let https = "git-remote-https"
    for name in try files.contentsOfDirectory(atPath: core) where name != https {
      try files.createSymbolicLink(atPath: "\(folder)/\(name)", withDestinationPath: "\(core)/\(name)")
    }
    try files.createSymbolicLink(
      atPath: "\(folder)/\(https)",
      withDestinationPath: "\(Instance.offlineGit)/\(https)")
    return folder
  }

  /// Lets the pane shells of `slowShell` start. Until then they wait, so the claude in a pane has not started.
  func startSlowShells() throws {
    FileManager.default.createFile(atPath: "\(home.path)/shell-go", contents: nil)
  }

  /// Makes the pane shells of `slowShell` that start from now on wait for `startSlowShells`.
  func holdSlowShells() throws {
    try? FileManager.default.removeItem(atPath: "\(home.path)/shell-go")
  }

  let home: Home
  let idleStopSeconds: Int
  /// The test process's client. Without `besideApp`, it connects through `sb test-proxy`, so sbd sees each of its
  /// requests come from the app, as the user's. With `besideApp`, it connects directly, as a terminal's process does.
  let client: Client
  /// The `sb test-proxy` that `client` connects through, or nil with `besideApp`.
  private var appProxy: Process?
  /// The CLAUDE_CONFIG_DIR that sbd inherits, or nil for Claude's default
  /// account.
  let inheritedAccount: String?

  /// The account that sbd inherits.
  enum Inherited {
    /// An empty folder in the home, which only the stub's transcripts use.
    case scratch
    /// None, so sbd runs under Claude's default account.
    case unset
    /// The test runner's, which the real claude is logged in to.
    case runner
  }
  private var process: Process?

  /// The stop rule runs every 0.2 s, so idle stops come quickly. The
  /// panes run /bin/sh by default, because a login shell with the user's
  /// setup can take 1.5 s to start, and the tests start dozens of panes at once.
  /// Each account is a Claude config folder that this creates in the home.
  /// Each Codex account is an empty folder that this creates in the home.
  /// The config lists only those, so a test never reads the user's accounts.
  /// The config names the codex stub as `codex`, so a test never runs the
  /// user's codex.
  /// The GitHub poller and the usage reader run only when a test asks, and the
  /// Depot poller is off.
  init(
    idleStopSeconds: Int = 600, testClock: Bool = true, shell: String = "/bin/sh", accounts: [String] = [],
    codexAccounts: [String] = [], inheriting: Inherited = .scratch, config extra: [String: JSON] = [:],
    startingSbd: Bool = true, besideApp: Bool = false
  ) throws {
    Blocking.requireSlot()
    _ = ignoreSIGPIPE
    self.idleStopSeconds = idleStopSeconds
    let path = try TestHome.make()
    home = Home(path: path)
    switch inheriting {
    case .scratch: inheritedAccount = "\(path)/inherited-account"
    case .unset: inheritedAccount = nil
    case .runner: inheritedAccount = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
    }
    sbdAgent = "\(path)/sbd-agent.sock"
    let folders = accounts.map { "\(path)/\($0)" }
    for folder in folders {
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      FileManager.default.createFile(atPath: "\(folder)/.claude.json", contents: Data("{}".utf8))
    }
    let codexFolders = codexAccounts.map { "\(path)/\($0)" }
    for folder in codexFolders {
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }
    let config: [String: JSON] = [
      "claude": .string(Instance.stub), "idleStopSeconds": .number(Double(idleStopSeconds)),
      "tickSeconds": .number(Instance.tickSeconds),
      "worktreeRoot": .string("\(home.path)/worktrees"), "testClock": .bool(testClock), "shell": .string(shell),
      "claudeConfigDirs": .array(folders.map(JSON.string)), "github": ["pollSeconds": 0],
      "codexHomes": .array(codexFolders.map(JSON.string)), "codex": .string(Instance.codexStub),
      // No test reads the real /etc/codex. CodexRepoTrustTests write configs here.
      "codexSystemFolder": .string("\(path)/etc-codex"),
      // No test reaches the real Depot API. DepotTests point sbd at a FakeDepot.
      "depot": ["enabled": false],
      // No test polls Slack threads by accident. SlackThreadPollTests turn the poll on.
      "slack": ["pollSeconds": 0],
      "usage": ["pollSeconds": 0, "keychain": false],
      // No test runs the real trunk. A test that needs one writes a fake here.
      "trunk": ["path": .string("\(path)/trunk")],
      // Tests that read the stub's arguments don't expect the nudge in them.
      "triage": ["systemPrompt": ""],
      // Nor do they expect --permission-mode auto. AutoModeTests turn it on.
      "autoMode": false,
      // An unnamed session keeps its fallback name and makes no naming call. SessionNameTests turn it on.
      "sessionNames": ["enabled": false],
      // Tests that start many sessions don't expect sbd to stop the idle ones.
      "liveCap": 50,
      // The removal job starts a queued session at once, so a test that waits for a removal does not wait out the
      // undo window. A test that checks the undo window sets it.
      "removalDelaySeconds": 0,
      // A session that a test marks done keeps its worktree. The DoneWorktree suites turn the setting on.
      "doneWorktrees": ["remove": false],
      // The stub draws its prompt box once, right after SessionStart, and never redraws it. So a message that waits
      // for claude's SessionStart does not wait out 1.5 s.
      "pasteSettleSeconds": .number(Instance.pasteSettleSeconds),
      // No test runs the real coder or hogli. The stubs refuse to run without the folder that this init creates.
      "coder": .string(Instance.coderStub), "hogli": .string(Instance.hogliStub),
    ]
    try FileManager.default.createDirectory(atPath: "\(path)/coder-stub", withIntermediateDirectories: true)
    try JSON.object(config.merging(extra) { $1 }).text.write(toFile: home.config, atomically: true, encoding: .utf8)
    FileManager.default.createFile(atPath: home.log, contents: nil)
    if besideApp {
      client = Client(home: Home(path: path))
    } else {
      let proxy = Home(path: "\(path)/app")
      try FileManager.default.createDirectory(atPath: proxy.path, withIntermediateDirectories: true)
      appProxy = try SbAsApp.startProxy(at: proxy.socket, home: Home(path: path))
      client = Client(home: proxy)
    }
    try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
    sbdFolder = try besideApp ? AppBeside.folder() : SbAsApp.folder()
    if startingSbd { try startSbd() }
  }

  deinit {
    appProxy?.terminate()
    _ = try? TestHome.reap(home.path)
  }

  var work: String { "\(home.path)/work" }

  /// The SSH_AUTH_SOCK that sbd runs with. A test changes it before it starts
  /// sbd again.
  var sbdAgent: String

  /// Extra environment for the sbd that `startSbd` starts.
  var sbdEnvironment: [String: String] = [:]

  /// The folder of the sbd that `startSbd` starts. sbd trusts the `Switchboard` in this folder as the app. It is
  /// `SbAsApp`'s folder, so each `sb` that the test runs outside the sessions sends as the app. With `besideApp`, it
  /// is `AppBeside`'s folder, so only `appCall` sends as the app, and `sb` sends as a terminal does.
  var sbdFolder = Instance.bin

  func startSbd() throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "\(sbdFolder)/sbd")
    // reap finds sbd by the home in its arguments.
    p.arguments = ["--home", home.path]
    var env = ProcessInfo.processInfo.environment
    env["SB_HOME"] = home.path
    // sbd inherits an account, as it does from a user who exports one. A test
    // can then tell the account that sbd sets from the one it inherited.
    env["CLAUDE_CONFIG_DIR"] = inheritedAccount
    // A runner's own CODEX_HOME must never reach sbd or a stub.
    env["CODEX_HOME"] = nil
    // A fixed agent lets a test tell sbd's own SSH agent from a terminal's.
    env["SSH_AUTH_SOCK"] = sbdAgent
    // A runner that exports its own window would otherwise reach every stub claude.
    env["CLAUDE_CODE_AUTO_COMPACT_WINDOW"] = nil
    env["GIT_EXEC_PATH"] = try makeOfflineGit()
    env["GIT_SSH_COMMAND"] = "'\(Instance.offlineGit)/ssh'"
    env.merge(sbdEnvironment) { $1 }
    p.environment = env
    let log = FileHandle(forWritingAtPath: home.log)!
    log.seekToEndOfFile()
    p.standardOutput = log
    p.standardError = log
    try p.run()
    process = p
    try waitFor("sbd answers", timeout: 10) { (try? client.call("ping", timeout: 1)) != nil }
  }

  /// The pid of the sbd that `startSbd` started.
  var sbdPid: Int { Int(process?.processIdentifier ?? 0) }

  func stopSbd() {
    guard let p = process else { return }
    p.terminate()
    p.waitUntilExit()
    process = nil
  }

  /// Ends sbd with SIGKILL, as a crash or a forced quit does. sbd runs no
  /// handler, so it records nothing more and leaves its socket file behind.
  func killSbd() {
    guard let p = process else { return }
    kill(p.processIdentifier, SIGKILL)
    p.waitUntilExit()
    process = nil
  }

  /// A gate file in the home. While `hold-paste` exists, sbd holds each paste
  /// on the paste queue after it accepted the message and before it records
  /// `pasting`. sbd holds each paste that starts while `hold-delivered`
  /// exists after `host.paste` returned, Enter included, and before it records
  /// `delivered`. A paste that started before the gate passes it. The gate
  /// therefore can't stop an earlier paste and block the later pastes behind
  /// it on the paste queue.
  /// `type-held` waits at `hold-paste` after its first check of the session. It waits at `hold-insert` after its last
  /// check of its own and before tmux compares the pane and types. It waits at `hold-typed` after tmux typed and
  /// before it looks for the text in the prompt box.
  /// No gate here blocks the state queue.
  func gate(_ name: String) -> String { "\(home.path)/\(name)" }

  func hold(_ gate: String) {
    FileManager.default.createFile(atPath: self.gate(gate), contents: nil)
  }

  func release(_ gate: String) throws {
    try FileManager.default.removeItem(atPath: self.gate(gate))
  }

  /// The lines that the stub read from its terminal, oldest first, with the paste markers.
  func stubInput() -> [String] {
    let text = (try? String(contentsOfFile: "\(home.path)/stub-input.log", encoding: .utf8)) ?? ""
    return text.split(separator: "\n").map(String.init)
  }

  /// How many lines that the stub read contain the text.
  func stubInputCount(_ text: String) -> Int { stubInput().filter { $0.contains(text) }.count }

  /// How many pastes reached the stub with their Enter. The stub reads the
  /// line that holds a paste's end marker only once Enter's new line arrives.
  func completePastes() -> Int { stubInputCount("\u{1B}[201~") }

  /// The session's transcripts, which the stub writes in the projects folder of the account that claude ran in. A
  /// session that never got a prompt has none.
  func transcriptPaths(_ s: SessionSummary) -> [String] { transcripts(of: s.claudeSessionId, in: home.path) }

  private func transcripts(of claudeSessionId: String, in root: String) -> [String] {
    let files = FileManager.default.enumerator(atPath: root)?.compactMap { $0 as? String } ?? []
    return files.filter { $0.hasSuffix("/\(claudeSessionId).jsonl") }.map { "\(root)/\($0)" }
  }

  /// Whether the session's transcript holds a line with the text.
  func transcriptContains(_ s: SessionSummary, _ text: String) -> Bool {
    transcriptPaths(s).contains { (try? String(contentsOfFile: $0, encoding: .utf8))?.contains(text) == true }
  }

  /// Runs sb and returns its output. It throws when sb fails.
  @discardableResult
  func sb(_ args: String..., env extra: [String: String] = [:]) throws -> String {
    try sb(args, env: extra)
  }

  @discardableResult
  func sb(_ args: [String], env extra: [String: String] = [:]) throws -> String {
    let r = try run(args, env: extra)
    guard r.status == 0 else { throw TestError(description: "sb \(args.joined(separator: " ")) failed: \(r.stderr)") }
    return r.stdout
  }

  /// The environment of an sb command with this instance's SB_HOME.
  /// CLAUDECODE, CODEX_THREAD_ID, and SB_SESSION_ID mark a command that an agent runs in a
  /// session, so they come only from `extra`.
  func environment(_ extra: [String: String] = [:]) -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    env["SB_HOME"] = home.path
    env["CLAUDECODE"] = nil
    env["CODEX_THREAD_ID"] = nil
    env["SB_SESSION_ID"] = nil
    env["CODEX_HOME"] = nil
    env.merge(extra) { $1 }
    return env
  }

  /// Runs sb with this instance's SB_HOME, whatever its exit status.
  func run(_ args: String...) throws -> CommandResult { try run(args) }

  func run(_ args: [String], env extra: [String: String] = [:], input: Data? = nil, timeout: Double? = nil)
    throws -> CommandResult
  {
    try runCommand(
      "\(Instance.bin)/sb", args, env: environment(extra), input: input,
      timeout: timeout.map { $0 * Instance.timeoutScale })
  }

  /// The settings in config.json.
  func config() throws -> [String: JSON] {
    try #require(JSON.parse(try String(contentsOfFile: home.config, encoding: .utf8))?.object)
  }

  /// Sets one key of config.json. sbd reads the config only when it starts.
  func set(_ key: String, to value: JSON) throws {
    var config = try config()
    config[key] = value
    try JSON.object(config).text.write(toFile: home.config, atomically: true, encoding: .utf8)
  }

  /// Sets one key of config.json and restarts sbd, which reads the config when it starts.
  func restart(setting key: String, to value: JSON) throws {
    try set(key, to: value)
    stopSbd()
    try startSbd()
  }

  /// The full path of an account that `init` created.
  func account(_ name: String) -> String { "\(home.path)/\(name)" }

  /// The folder that sbd reads as Codex's system config folder, which no test makes unless it writes a config there.
  var codexSystemFolder: String { "\(home.path)/etc-codex" }

  /// The rows that the stub prints for `claude agents --json` in the account.
  func writeAgents(_ account: String, _ rows: [JSON]) throws {
    try JSON.array(rows).text.write(toFile: "\(self.account(account))/agents.json", atomically: true, encoding: .utf8)
  }

  func writeTranscript(_ account: String, _ sessionId: String, _ lines: [JSON]) throws {
    let dir = "\(self.account(account))/projects/-test"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try lines.map { $0.text + "\n" }.joined().write(
      toFile: "\(dir)/\(sessionId).jsonl", atomically: true, encoding: .utf8)
  }

  /// A git repo in the home, on branch main with one empty commit.
  func makeRepo(_ name: String = "repo", origin: String? = nil) throws -> String {
    try Repos.create("\(home.path)/\(name)", origin: origin)
  }

  /// A linked worktree of the repo on a new branch, in <home>/trees/<repo>/<branch>.
  func addWorktree(_ repo: String, _ branch: String) throws -> String {
    let dir = "\(home.path)/trees/\((repo as NSString).lastPathComponent)/\(branch)"
    try git(repo, "worktree", "add", "-b", branch, dir)
    return dir
  }

  @discardableResult
  func git(_ dir: String, _ args: String...) throws -> String {
    try Repos.git(dir, args)
  }

  /// Runs `sql` with sqlite3 on sbd's database. `options` go before the database path.
  /// sqlite3 sets no busy timeout of its own. Without one, a statement that meets sbd's write lock fails at once with
  /// SQLITE_BUSY.
  func sqlite(_ sql: String, _ options: String...) throws -> CommandResult {
    try runCommand("/usr/bin/sqlite3", ["-cmd", ".timeout 5000"] + options + [home.database, sql])
  }

  /// Stops sbd, replaces project `id`'s stored JSON with the SQL `expression`, and starts sbd again. `expression`
  /// reads the stored JSON as `json`.
  func rewriteProject(_ id: String, json expression: String) throws {
    stopSbd()
    let r = try sqlite("UPDATE projects SET json = \(expression) WHERE json_extract(json, '$.id') = '\(id)'")
    guard r.status == 0 else { throw TestError(description: "sqlite3 UPDATE projects failed: \(r.stderr)") }
    try startSbd()
  }

  func new(prompt: String? = nil, name: String = "t") throws -> SessionSummary {
    var args: [String: JSON] = ["path": .string(work), "name": .string(name)]
    if let prompt { args["prompt"] = .string(prompt) }
    return try client.call("new", args, as: SessionSummary.self)
  }

  /// A session whose first turn has ended.
  func idleSession(name: String = "t") throws -> SessionSummary {
    let s = try new(prompt: "hello", name: name)
    try waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }
    return s
  }

  /// Waits for the reply to the prompt that the session launched with.
  /// A session launched with a prompt shows Needs you before claude takes the prompt.
  /// The state alone can therefore match before the reply.
  @discardableResult
  func waitForReply(_ s: SessionSummary) throws -> SessionSummary {
    try waitFor(s.id, "\(s.name)'s reply") { $0.lastReply != nil && $0.state == .needsYou }
  }

  func get(_ id: String) throws -> SessionSummary { try client.session(id) }

  /// Stops the session's claude with `sb stop` and waits until sbd shows it stopped. sbd refuses to stop a claude
  /// that has not started. This waits for the claude's pid before the stop.
  func stop(_ id: String) throws {
    try waitFor(id, "the claude to start before the stop", timeout: 30) { $0.claudePid != nil }
    try sb("stop", id)
    try waitFor(id, "the claude to stop", timeout: 30) { $0.claudePid == nil && !$0.live }
  }

  /// Attaches a control-mode tmux client to the session's Claude pane, which
  /// counts as a terminal that shows the session. It returns a function that
  /// detaches the client.
  func attach(_ id: String) throws -> () -> Void {
    let terminals = try client.terminals(id)
    let attached = Process()
    attached.executableURL = URL(fileURLWithPath: terminals.tmux)
    attached.arguments = ["-S", terminals.socket, "-C", "attach-session", "-t", "=\(terminals.claude)"]
    let input = Pipe()
    attached.standardInput = input
    attached.standardOutput = FileHandle.nullDevice
    try attached.run()
    return { input.fileHandleForWriting.write(Data("detach-client\n".utf8)) }
  }

  /// sbd runs a tick at the new time before it replies. The tick resolves
  /// due waits only when no shared MCP server is starting.
  func advanceClock(_ ms: Int64) throws {
    _ = try client.call("clock", ["advance": .number(Double(ms))])
  }

  /// Moves the clock `ms` at a time until the condition holds, so a step that waits after a failure gets its turn. The
  /// first such wait is 30 s.
  func advance(until what: String, by ms: Int64 = 31_000, _ condition: () throws -> Bool) throws {
    try waitFor(what, timeout: 60) {
      if try condition() { return true }
      try advanceClock(ms)
      if try condition() { return true }
      Thread.sleep(forTimeInterval: 0.3)
      return try condition()
    }
  }

  /// Moves the clock until the tick records `running` for a claude that has
  /// not sent SessionStart. Each clock request runs a tick. A tick that sees
  /// the claude as still starting restarts its 10 s, so one step can miss.
  /// The steps stay under the 60 s that a launch's prompt counts as on its way.
  func passUnreportedFallback(_ id: String, after mark: Int64) throws {
    for _ in 0..<4 {
      try advanceClock(11_000)
      if try events(id, after: mark).contains(where: { $0.kind == "running" }) { return }
    }
    throw TestError(description: "the tick never recorded running for \(id)")
  }

  /// Moves the clock past `idleStopSeconds` and waits until the session's claude stops.
  func passIdleStop(_ id: String) throws {
    try advanceClock(Int64(idleStopSeconds + 1) * 1000)
    try waitFor(id, "the idle stop", timeout: 10) { !$0.live }
  }

  /// Passes the idle stop and waits for the stopped claude's SessionEnd. The stop's `stopped` event ends `live`
  /// before that hook arrives. The hook moves `lastActivity`. A test that moves the clock past the stale time
  /// calls this first. One move past the stale time also passes the idle stop. The SessionEnd that arrives after
  /// that tick then ends the Stale state.
  func passIdleStopToSessionEnd(_ id: String) throws {
    let mark = try lastEventId(id)
    try passIdleStop(id)
    try waitFor("the SessionEnd after the idle stop of \(id)", timeout: 10) {
      try events(id, after: mark).contains { $0.kind == "SessionEnd" }
    }
  }

  /// sbd's clock, in ms since the epoch.
  func now() throws -> Int64 {
    Int64(try #require(try client.call("clock")["now"]?.int))
  }

  /// Waits until the stub reports the session to `claude agents` with the status.
  func waitForStubStatus(_ s: SessionSummary, _ status: String) throws {
    try waitFor("the stub to report \(status)") {
      let files = FileManager.default.enumerator(atPath: home.path)?.compactMap { $0 as? String } ?? []
      return files.contains {
        $0.hasSuffix("/status/\(s.claudeSessionId)")
          && (try? String(contentsOfFile: "\(home.path)/\($0)", encoding: .utf8))?.contains("\"\(status)\"") == true
      }
    }
  }

  /// The session's Claude pane as sbd reads it, with wrapped lines joined.
  func screen(_ id: String, colors: Bool = false) throws -> String {
    try client.call("screen", ["session": .string(id), "colors": .bool(colors)]).string ?? ""
  }

  /// Presses one key in the session's Claude pane, by its tmux key name,
  /// such as Down or Escape.
  func press(_ id: String, _ key: String) throws { try sendKeys(id, [key]) }

  /// Types the text into the session's Claude pane without Enter, so it stays in the prompt box.
  func typeDraft(_ id: String, _ text: String) throws { try sendKeys(id, ["-l", text]) }

  /// Sets the height of the session's Claude pane. tmux moves the top rows
  /// into the history when the pane shrinks, and brings them back when it grows.
  func resize(_ id: String, rows: Int) throws {
    let t = try client.terminals(id)
    let r = try runCommand(t.tmux, ["-S", t.socket, "resize-window", "-t", "=\(t.claude):", "-y", String(rows)])
    guard r.status == 0 else { throw TestError(description: "tmux resize-window -y \(rows): \(r.stderr)") }
  }

  private func sendKeys(_ id: String, _ keys: [String]) throws {
    let t = try client.terminals(id)
    let r = try runCommand(t.tmux, ["-S", t.socket, "send-keys", "-t", "=\(t.claude):"] + keys)
    guard r.status == 0 else { throw TestError(description: "tmux send-keys \(keys): \(r.stderr)") }
  }

  /// Whether the session's prompt box shows no typed text, read from the
  /// colored screen that sbd checks before a paste.
  func promptIsEmpty(_ id: String) throws -> Bool {
    ClaudeScreen.promptIsEmpty(try screen(id, colors: true))
  }

  /// The pid that the stub wrote to the file in SB_HOME, or nil before it wrote one.
  func stubPid(_ file: String) -> pid_t? {
    guard let text = try? String(contentsOfFile: "\(home.path)/\(file)", encoding: .utf8) else { return nil }
    return pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  /// Waits for the session to match, and returns it.
  @discardableResult
  func waitFor(_ id: String, _ what: String, timeout: Double = 15, _ match: (SessionSummary) -> Bool) throws
    -> SessionSummary
  {
    do {
      return try waitFor(what, timeout: timeout, fetch: { try get(id) }, until: match)
    } catch let error as TestError {
      let events = ((try? self.events(id)) ?? []).map { "\($0.t) \($0.kind)" }.joined(separator: "\n")
      throw TestError(description: "\(error.description)\nevents:\n\(events)")
    }
  }

  /// Waits until a fetched value matches, and returns it. A fetch that
  /// throws or returns nil counts as no match.
  func waitFor<T>(_ what: String, timeout: Double = 15, fetch: () throws -> T?, until match: (T) -> Bool) throws -> T {
    var last: T?
    do {
      try waitFor(what, timeout: timeout) {
        last = try? fetch()
        return last.map(match) ?? false
      }
    } catch let error as TestError {
      throw TestError(description: "\(error.description)\nlast value: \(String(describing: last))")
    }
    return last!
  }

  /// How long after SessionStart the sbd of a test waits before it pastes a message.
  static let pasteSettleSeconds = 0.2

  /// sbd's production wait between SessionStart and a paste.
  static let productionPasteSettleMs = Int64(Config().pasteSettleSeconds * 1000)

  /// The config.json key that restores sbd's production wait between SessionStart and a paste.
  static let productionPasteSettle: [String: JSON] = ["pasteSettleSeconds": .number(Config().pasteSettleSeconds)]

  /// How often the sbd of a test ticks.
  static let tickSeconds = 0.2

  /// The config.json key that makes a stop wait 2 s, in place of 5 s, for claude to exit and then for the session's
  /// processes. A test that waits out the stop for processes other than claude sets it.
  static let shortStopWait: [String: JSON] = ["stopWaitSeconds": 2]

  /// The config.json key that makes a stop wait 4 s for claude to exit. A test whose stub claude lingers 6 s to
  /// outlast the first wait, and to exit within a retry's wait, sets it. `timeoutScale` does not stretch the wait
  /// on CI, so each side keeps a margin of about 2 s.
  static let lingerStopWait: [String: JSON] = ["stopWaitSeconds": 4]

  /// A CI runner has 3 CPUs, and it starts sbd, tmux, and a stub claude several times slower than a laptop does.
  /// A wait that succeeds returns at once, so only a failing wait takes longer.
  static let timeoutScale: Double = ProcessInfo.processInfo.environment["CI"] == nil ? 1 : 3

  /// How long `waitFor` polls every 10 ms before it polls every 100 ms. Most waits end within it, such as the start
  /// of sbd. A CI runner is short on CPU, so it polls every 100 ms from the start.
  static let fastPollSeconds: Double = ProcessInfo.processInfo.environment["CI"] == nil ? 0.5 : 0

  func waitFor(_ what: String, timeout: Double = 15, _ condition: () throws -> Bool) throws {
    let start = Date()
    let deadline = start.addingTimeInterval(timeout * Instance.timeoutScale)
    while Date() < deadline {
      if try condition() { return }
      usleep(Date().timeIntervalSince(start) < Instance.fastPollSeconds ? 10_000 : 100_000)
    }
    let log = (try? String(contentsOfFile: home.log, encoding: .utf8)) ?? ""
    throw TestError(description: "timed out waiting for \(what). sbd log:\n\(log)")
  }

  func stubArgs() -> [String] { stubCalls().map(\.args) }

  /// One run of the stub claude, as `stub-calls.log` records it.
  typealias StubCall = (account: String, agent: String, compactWindow: String, args: String)

  /// Each run of the stub claude, oldest first: its CLAUDE_CONFIG_DIR, its
  /// SSH_AUTH_SOCK, its CLAUDE_CODE_AUTO_COMPACT_WINDOW, and its arguments. A
  /// variable that was unset reads as empty.
  func stubCalls() -> [StubCall] {
    stubCalls(in: home.path)
  }

  /// The runs that the stub logged in the folder, which was its SB_HOME.
  func stubCalls(in folder: String) -> [StubCall] {
    let text = (try? String(contentsOfFile: "\(folder)/stub-calls.log", encoding: .utf8)) ?? ""
    // The text after the last NUL is empty, or a record that the stub is writing.
    return text.split(separator: "\0", omittingEmptySubsequences: false).dropLast().map { record in
      let fields = record.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
      return (account: fields[0], agent: fields[1], compactWindow: fields[2], args: fields[3])
    }
  }

  /// What the stub's hooks printed for the conversation, oldest first.
  func hookOutputs(_ claudeSessionId: String) -> [JSON] { stubLog("hook-output.log", claudeSessionId) }

  /// The decisions that the conversation's PermissionRequest hooks answered
  /// with, oldest first.
  func permissionAnswers(_ claudeSessionId: String) -> [JSON] {
    stubLog("permission-answers.log", claudeSessionId)
  }

  /// The JSON records of the conversation in one of the stub's logs. Each
  /// record is the conversation's id, a tab, and the JSON, with a NUL after it.
  private func stubLog(_ name: String, _ claudeSessionId: String) -> [JSON] {
    let text = (try? String(contentsOfFile: "\(home.path)/\(name)", encoding: .utf8)) ?? ""
    return text.split(separator: "\0", omittingEmptySubsequences: false).dropLast().compactMap { record in
      let fields = record.split(separator: "\t", maxSplits: 1).map(String.init)
      guard fields.count == 2, fields[0] == claudeSessionId else { return nil }
      return try? JSONCoding.decoder.decode(JSON.self, from: Data(fields[1].utf8))
    }
  }

  func events(_ id: String, after: Int64 = 0) throws -> [Event] {
    try client.call(
      "events", ["session": .string(id), "since": .number(Double(after)), "limit": 10_000, "full": true],
      as: [Event].self)
  }
}

/// Remote hosts, which reach Fixtures/ssh-stub in place of ssh.
extension Instance {
  static let sshStub = root.appendingPathComponent("Tests/IntegrationTests/Fixtures/ssh-stub").path

  /// A config.json `hosts` entry for an ssh host.
  static func sshHost(_ destination: String) -> JSON { ["kind": "ssh", "destination": .string(destination)] }

  /// The config.json keys that give sbd these hosts and the stub as its ssh.
  static func hostsConfig(_ hosts: [String: JSON]) -> [String: JSON] {
    ["ssh": .string(sshStub), "hosts": .object(hosts)]
  }

  /// Where the stub keeps its files, and where a test writes `refuse` and `hang`.
  var sshStubFolder: String { "\(home.path)/ssh-stub" }

  func setSSHStub(_ file: String, _ text: String = "") throws {
    try FileManager.default.createDirectory(atPath: sshStubFolder, withIntermediateDirectories: true)
    try text.write(toFile: "\(sshStubFolder)/\(file)", atomically: true, encoding: .utf8)
  }

  func clearSSHStub(_ file: String) throws {
    try FileManager.default.removeItem(atPath: "\(sshStubFolder)/\(file)")
  }

  var sshStubLog: String { (try? String(contentsOfFile: "\(sshStubFolder)/log", encoding: .utf8)) ?? "" }

  /// The arguments of each run of the stub as a master, oldest first.
  func sshStubMasters() -> [[String]] {
    sshStubLog.split(separator: "\n").compactMap { line in
      guard let argv = JSON.parse(String(line))?["argv"]?.array?.compactMap(\.string), argv.contains("-M") else {
        return nil
      }
      return argv
    }
  }

  /// The pid of the master that last started for the destination, or nil before one did. The
  /// stub names its pid file after the control socket.
  func sshStubPid(_ destination: String) throws -> pid_t? {
    let r = try runCommand(Instance.sshStub, ["-G", "-o", "ControlPath=\(home.path)/ssh/%C", "--", destination])
    let line = try #require(r.stdout.split(separator: "\n").first { $0.hasPrefix("controlpath ") })
    let socket = (String(line.dropFirst("controlpath ".count)) as NSString).lastPathComponent
    return stubPid("ssh-stub/\(socket).pid")
  }

  func hosts() throws -> [HostStatus] { try client.call("hosts", as: [HostStatus].self) }

  /// Waits for the host to match, and returns it.
  @discardableResult
  func waitForHost(_ name: String, _ what: String, timeout: Double = 15, _ match: (HostStatus) -> Bool) throws
    -> HostStatus
  {
    try waitFor(what, timeout: timeout, fetch: { try hosts().first { $0.name == name } }, until: match)
  }

  @discardableResult
  func waitForLink(_ name: String, _ state: LinkState) throws -> HostStatus {
    try waitForHost(name, "\(name)'s link to be \(state.rawValue)") { $0.link == state }
  }

  /// Drops the host's connection by killing the stub's master, which leaves its socket file
  /// behind as a killed ssh does. It returns the pid that it killed.
  @discardableResult
  func dropLink(_ name: String) throws -> pid_t {
    let host = try #require(try hosts().first { $0.name == name })
    let destination = try #require(host.destination)
    let pid = try #require(try sshStubPid(destination))
    kill(pid, SIGKILL)
    return pid
  }
}

/// Hogli hosts, whose box sbd reads with Fixtures/coder-stub and starts with Fixtures/hogli-stub. Both stubs keep
/// their state in `$SB_HOME/coder-stub/state.json`, and Fixtures/ssh-stub reads it for a `coder.<workspace>`
/// destination.
extension Instance {
  static let coderStub = root.appendingPathComponent("Tests/IntegrationTests/Fixtures/coder-stub").path
  static let hogliStub = root.appendingPathComponent("Tests/IntegrationTests/Fixtures/hogli-stub").path

  /// The Coder user that the stubs answer for when a test sets no other.
  static let coderUser = "tester"

  /// The host name that `remoteHogli` gives its shared hogli host.
  static let hogliHostName = "devbox"

  /// The workspace of the shared hogli host's box when a test names no other.
  static let hogliWorkspace = "devbox-\(coderUser)"

  static let minute: Int64 = 60_000

  /// What hogli prints when Coder has no capacity. hogli prints its error last, in red, and leaves the workspace
  /// failed with no agent.
  static let capacityOutput =
    "Waiting for the build...\n\u{1B}[31mVcpuLimitExceeded: no c7i.4xlarge capacity in us-east-1\u{1B}[0m\n"
  static let capacityLine = "VcpuLimitExceeded: no c7i.4xlarge capacity in us-east-1"

  /// The minutes from each failed start or creation to the next one, per the plan's D5, before sbd gives up.
  static let retryMinutes: [Int64] = [5, 10, 20, 20, 20]

  /// Where the stubs keep their state, logs, and fault files.
  var coderStubFolder: String { "\(home.path)/coder-stub" }

  /// A workspace of the stubs' state. A running workspace has one agent and any other has none, unless `agents`
  /// says otherwise. The transition is stop for stopped and stopping, delete for deleting and deleted, and start
  /// otherwise.
  static func coderWorkspace(
    _ status: String, build: Int = 1, agents: Int? = nil, transition: String? = nil, id: String? = nil,
    owner: String? = nil
  ) -> JSON {
    let defaultTransition =
      switch status {
      case "stopped", "stopping": "stop"
      case "deleting", "deleted": "delete"
      default: "start"
      }
    var workspace: [String: JSON] = [
      "id": .string(id ?? UUID().uuidString.lowercased()), "status": .string(status),
      "transition": .string(transition ?? defaultTransition), "build_number": .number(Double(build)),
      "agents": .number(Double(agents ?? (status == "running" ? 1 : 0))),
    ]
    if let owner { workspace["owner"] = .string(owner) }
    return .object(workspace)
  }

  /// The stubs' state with these workspaces, by name.
  static func coderStateListing(_ workspaces: [String: JSON], user: String = coderUser) -> JSON {
    ["user": .string(user), "workspaces": .object(workspaces)]
  }

  func setCoderState(_ state: JSON) throws {
    try FileManager.default.createDirectory(atPath: coderStubFolder, withIntermediateDirectories: true)
    try state.text.write(toFile: "\(coderStubFolder)/state.json", atomically: true, encoding: .utf8)
  }

  /// The stubs' state, or the empty state for the default user before a test or a stub wrote one.
  func coderState() -> JSON {
    (try? String(contentsOfFile: "\(coderStubFolder)/state.json", encoding: .utf8)).flatMap(JSON.parse)
      ?? Instance.coderStateListing([:])
  }

  /// Sets one workspace of the stubs' state. nil removes it, so `coder list` no longer lists it.
  func setCoderWorkspace(_ name: String, _ workspace: JSON?) throws {
    var state = coderState().object ?? [:]
    var workspaces = state["workspaces"]?.object ?? [:]
    workspaces[name] = workspace
    state["workspaces"] = .object(workspaces)
    try setCoderState(.object(state))
  }

  /// The status of the workspace in the stubs' state, or nil when the state does not list it.
  func coderStatus(_ name: String) -> String? { coderState()["workspaces"]?[name]?["status"]?.string }

  /// The arguments of each run of coder-stub, oldest first.
  func coderLog() -> [[String]] { argvLines("\(coderStubFolder)/log") }

  /// The arguments of each run of hogli-stub, oldest first.
  func hogliLog() -> [[String]] { argvLines("\(coderStubFolder)/hogli.log") }

  private func argvLines(_ path: String) -> [[String]] {
    let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    return text.split(separator: "\n").map { JSON.parse(String($0))?.array?.compactMap(\.string) ?? [] }
  }

  /// Writes a fault file of the stubs, such as `list.error` or `start.error`.
  func setBoxTool(_ file: String, _ text: String = "") throws {
    try text.write(toFile: "\(coderStubFolder)/\(file)", atomically: true, encoding: .utf8)
  }

  func clearBoxTool(_ file: String) throws {
    try FileManager.default.removeItem(atPath: "\(coderStubFolder)/\(file)")
  }

  /// Makes each run of hogli-stub wait at the FIFO of `begin` or `start` until `openBoxGate`. hogli-stub marks the
  /// workspace starting before it waits at `start`.
  func holdBoxTool(_ command: String) throws {
    guard mkfifo("\(coderStubFolder)/\(command).gate", 0o600) == 0 else {
      throw TestError(description: "mkfifo failed")
    }
  }

  /// Lets one held run go on. Opening the FIFO blocks until a stub opens it, so a test calls this only once the
  /// stub's log shows the run.
  func openBoxGate(_ command: String) throws {
    let writer = try #require(FileHandle(forWritingAtPath: "\(coderStubFolder)/\(command).gate"))
    writer.write(Data("go\n".utf8))
    try writer.close()
  }

  /// Lets one held run go on when a run waits at the gate, and does nothing when no run holds the FIFO open, so it
  /// never blocks. A test calls it when the run may have ended with the sbd that started it.
  func releaseBoxGateIfHeld(_ command: String) throws {
    let fd = open("\(coderStubFolder)/\(command).gate", O_WRONLY | O_NONBLOCK)
    guard fd >= 0 else {
      if errno == ENXIO { return }
      throw TestError(description: "open \(command).gate: errno \(errno)")
    }
    defer { close(fd) }
    _ = "go\n".withCString { write(fd, $0, 3) }
  }

  /// A config.json `hosts` entry for a shared hogli host whose claude is the claude stub and whose panes run
  /// /bin/sh.
  static func hogliHost(_ workspace: String = "devbox-\(coderUser)", _ extra: [String: JSON] = [:]) -> JSON {
    let host: [String: JSON] = [
      "kind": "hogli", "workspace": .string(workspace), "claude": .string(stub), "shell": "/bin/sh",
    ]
    return .object(host.merging(extra) { $1 })
  }

  /// A sbd with the shared hogli host `devbox` on `workspace`, the stubs as its ssh, coder, and hogli, and the
  /// Mac's machine log on. The stubs' state lists `workspace` as `box`, or leaves it out when `box` is nil. With
  /// `boxBin`, the box's shell finds the programs of `boxBin` before any other, as `remote` gives them.
  static func remoteHogli(
    workspace: String = "devbox-\(coderUser)", box: JSON? = coderWorkspace("running"),
    host extra: [String: JSON] = [:], hosts more: [String: JSON] = [:], config settings: [String: JSON] = [:],
    accounts: [String] = [], codexAccounts: [String] = [], boxBin: Bool = false, startingSbd: Bool = true
  ) throws -> Instance {
    let sbd = try unstartedRemote(
      config: settings, accounts: accounts, codexAccounts: codexAccounts, boxBin: boxBin)
    try sbd.set("hosts", to: .object([hogliHostName: hogliHost(workspace, extra)].merging(more) { $1 }))
    try sbd.setCoderState(coderStateListing(box.map { [workspace: $0] } ?? [:]))
    if startingSbd { try sbd.startSbd() }
    return sbd
  }

  func waitForHogliRuns(_ count: Int) throws {
    try waitFor("hogli's run \(count)", timeout: 30) { self.hogliLog().count >= count }
  }

  /// Waits for the session's `box` event with the state, the `count`th of that state, and returns it.
  @discardableResult
  func waitForBoxEvent(_ id: String, _ state: String, _ count: Int = 1) throws -> Event {
    try waitFor(
      "box event \(count) with state \(state) for \(id)", timeout: 30,
      fetch: { () -> Event? in
        let events = try self.events(id, kind: "box").filter { $0.data["state"]?.string == state }
        return events.count >= count ? events[count - 1] : nil
      }, until: { _ in true })
  }

  /// The lines that ssh-stub logs when a master would have started a stopped box.
  func autostarts() -> [String] {
    sshStubLog.split(separator: "\n").map(String.init).filter { $0.hasPrefix("autostart ") }
  }

  /// A session on the host whose claude answered its first prompt and then stopped.
  func stoppedSession(_ folder: String = "sb-box-repo", host: String = Instance.hogliHostName) throws -> (
    id: String, claudeSessionId: String
  ) {
    let s = try startOnHost(folder, host: host, prompt: "hello")
    try waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }
    try stop(s.id)
    return (s.id, s.claudeSessionId)
  }

  /// Closes the shared hogli host's link and leaves its box in the status, as Coder's autostop does once nothing
  /// uses the box. The clock then moves past the 30 s that sbd keeps a read of `coder list`.
  func stopTheBox(_ status: String = "stopped") throws {
    try sb("host", "disconnect", Instance.hogliHostName)
    try waitForLink(Instance.hogliHostName, .disconnected)
    try setCoderWorkspace(
      Instance.hogliWorkspace, status == "absent" ? nil : Instance.coderWorkspace(status, build: 2))
    try advanceClock(31_000)
  }

  /// The state of the host's link, as `sb host ls` shows it.
  func hostLink(_ name: String = Instance.hogliHostName) throws -> LinkState? {
    try hosts().first { $0.name == name }?.link
  }
}

/// A hogli host with the perSession layout, which gives each session its own box. hogli-stub creates each box with
/// its own home under `ssh-stub/homes`, and ssh-stub runs `coder.<workspace>`'s commands there. Each new box's
/// `~/posthog` is a clone of `posthogOrigin`.
extension Instance {
  /// The host name that `remoteBoxes` gives its perSession host.
  static let boxesHostName = "boxes"

  /// The folder that the host's `repos` lists for PostHog/posthog, as typed.
  static let posthogFolder = "~/posthog"

  /// A branch that `posthogOrigin` holds, one commit past main.
  static let existingBranch = "tester/existing"

  /// A config.json `hosts` entry for a perSession hogli host whose claude is the claude stub, whose panes run
  /// /bin/sh, and whose `repos` lists PostHog/posthog at `posthogFolder`.
  static func perSessionHost(_ extra: [String: JSON] = [:]) -> JSON {
    let host: [String: JSON] = [
      "kind": "hogli", "layout": "perSession", "repos": ["PostHog/posthog": .string(posthogFolder)],
      "claude": .string(stub), "shell": "/bin/sh",
    ]
    return .object(host.merging(extra) { $1 })
  }

  /// A sbd with the perSession host `boxes` and the stubs as its ssh, coder, and hogli. The stubs' state lists no
  /// workspace. With `boxBin`, each box's shell finds the programs of `boxBin` before any other, as the box's shell
  /// of `remote` does.
  static func remoteBoxes(
    host extra: [String: JSON] = [:], config settings: [String: JSON] = [:], boxBin: Bool = false,
    startingSbd: Bool = true
  ) throws -> Instance {
    let sbd = try unstartedRemote(config: settings, boxBin: boxBin)
    try sbd.set("hosts", to: [boxesHostName: perSessionHost(extra)])
    try sbd.setCoderState(coderStateListing([:]))
    try sbd.makePosthogOrigin()
    if startingSbd { try sbd.startSbd() }
    return sbd
  }

  /// The bare repo that hogli-stub clones into each new box's `~/posthog`.
  var posthogOrigin: String { "\(home.path)/posthog-origin.git" }

  /// Makes `posthogOrigin` with main and `existingBranch`, and names it in the stubs' `posthog-origin` file.
  func makePosthogOrigin() throws {
    let seed = try Repos.create("\(home.path)/posthog-seed")
    try git(home.path, "init", "-q", "--bare", "-b", "main", posthogOrigin)
    try git(seed, "push", "-q", posthogOrigin, "main")
    try Repos.commit(seed, "existing")
    try git(seed, "push", "-q", posthogOrigin, "HEAD:refs/heads/\(Instance.existingBranch)")
    try posthogOrigin.write(toFile: "\(coderStubFolder)/posthog-origin", atomically: true, encoding: .utf8)
  }

  /// The home of the box `workspace`, which hogli-stub makes when it creates the workspace.
  func perSessionHome(_ workspace: String) -> String { "\(sshStubFolder)/homes/\(workspace)" }

  /// The `~/.sb` of the box `workspace`.
  func perSessionSB(_ workspace: String) -> String { "\(perSessionHome(workspace))/.sb" }

  /// The box's `~/posthog`.
  func perSessionCheckout(_ workspace: String) -> String { "\(perSessionHome(workspace))/posthog" }

  /// The socket on this Mac of the box of session `id` on `host`.
  func boxSocket(host: String = Instance.boxesHostName, session id: String) -> String {
    "\(home.path)/hosts/\(host)/\(id)/sbd.sock"
  }

  /// Runs the box's `~/.sb/bin/sb` in that box's home, whatever its exit status, as `boxSb` does for the shared box.
  func perSessionSb(_ workspace: String, _ args: [String], env extra: [String: String] = [:]) throws -> CommandResult {
    let home = perSessionHome(workspace)
    let env = ["HOME": home, "SB_HOME": "\(home)/.sb", "PATH": "/usr/local/bin:/usr/bin:/bin"].merging(extra) { $1 }
    return try runCommand("\(home)/.sb/bin/sb", args, env: env, timeout: 60, cwd: home)
  }

  /// The branch of a session on its own box when a test names no other.
  static let boxBranch = "tester/feat-x"

  /// The workspace that hogli-stub creates for `boxBranch`.
  static let boxWorkspace = "devbox-tester-feat-x"

  /// hogli's argv that creates `boxWorkspace`.
  static let createArgv = ["devbox:start", "feat-x", "--no-start-app", "--region", "us-east-1"]

  /// Starts a session on its own box, and returns its id once `sb new` returned.
  func newBoxSession(_ branch: String = Instance.boxBranch, prompt: String = "hello") throws -> String {
    let r = try newOnBoxes(branch, ["--prompt", prompt])
    try #require(r.status == 0, "\(text(r))")
    return try id(of: try #require(JSON.parse(r.stdout), "\(r.stdout)"))
  }

  /// A session whose box was created and whose claude answered the prompt.
  func readyBoxSession(_ branch: String = Instance.boxBranch, prompt: String = "hello") throws -> String {
    let id = try newBoxSession(branch, prompt: prompt)
    try waitFor(id, "the first reply on the new box", timeout: 60) {
      $0.lastReply == "Done: \(prompt)" && $0.claudePid != nil
    }
    return id
  }

  /// Runs `sb new <folder> --host <host> --branch <branch> --json` with the extra arguments, whatever its exit status.
  func newOnBoxes(
    _ branch: String?, folder: String = Instance.posthogFolder, host: String = Instance.boxesHostName,
    _ more: [String] = []
  ) throws -> CommandResult {
    try run(
      ["new", folder, "--host", host] + (branch.map { ["--branch", $0] } ?? []) + ["--json"] + more, timeout: 30)
  }

  /// The session's row in the store's `sessions` table.
  func storedSession(_ id: String) throws -> JSON {
    let r = try sqlite("SELECT json FROM sessions WHERE id = '\(id)'", "-readonly")
    try #require(r.status == 0, "\(r.stderr)")
    return try #require(JSON.parse(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)), "\(r.stdout)")
  }

  /// The id that the stubs' state gives the workspace, or nil when it lists none.
  func coderId(_ name: String) -> String? { coderState()["workspaces"]?[name]?["id"]?.string }

  /// The workspaces that each `coder delete` named, oldest first.
  func coderDeletes() -> [String] {
    coderLog().filter { $0.first == "delete" }.compactMap { $0.dropFirst().first { $0 != "--yes" } }
  }
}

/// The calls on this Mac's machine and site, which sbd writes to a file when `machineLog` is on.
extension Instance {
  /// The config.json key that turns the log on.
  static let machineLogConfig: [String: JSON] = ["machineLog": true]

  /// One line of the log.
  struct MachineCall: CustomStringConvertible {
    var json: JSON
    /// Every key, string, and whole number of the line at any depth, which hold the member's name and its arguments.
    var words: [String]
    var description: String { json.text }

    init(_ json: JSON) {
      self.json = json
      words = MachineCall.words(json)
    }

    private static func words(_ value: JSON) -> [String] {
      switch value {
      case .string(let text): [text]
      case .number: value.int.map { [String($0)] } ?? []
      case .array(let items): items.flatMap(words)
      case .object(let fields): fields.flatMap { [$0.key] + words($0.value) }
      case .null, .bool: []
      }
    }

    func has(_ word: String) -> Bool { words.contains(word) }

    /// Whether the call ran the program, whatever folder holds it.
    func runs(_ program: String) -> Bool {
      has("run") && words.contains { ($0 as NSString).lastPathComponent == program }
    }
  }

  var machineLog: String { "\(home.path)/mac-machine.log" }

  /// The log's whole lines, oldest first. It throws for a line that is not one JSON object. It leaves out the text
  /// after the last newline, which sbd may still be writing.
  func machineCalls() throws -> [MachineCall] {
    guard let text = try? String(contentsOfFile: machineLog, encoding: .utf8) else { return [] }
    return try text.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map { line in
      guard let json = JSON.parse(String(line)), json.object != nil else {
        throw TestError(description: "\(machineLog) holds a line that is not a JSON object: \(line)")
      }
      return MachineCall(json)
    }
  }

  /// Waits for a logged call that matches, and returns it.
  func waitForMachineCall(_ what: String, _ match: (MachineCall) -> Bool) throws -> MachineCall {
    try waitFor(what, fetch: { try machineCalls().first(where: match) }, until: { _ in true })
  }
}

/// The box of a remote host. Fixtures/ssh-stub runs every remote command on this Mac with HOME set to a folder in
/// the test's home, so that folder stands in for the host's home.
extension Instance {
  static let boxDestination = "haacked@mini.local"

  /// The HOME of every command that the stub runs.
  var boxHome: String { "\(sshStubFolder)/home" }

  /// The folder that Switchboard keeps on the host, which is the SB_HOME of a remote pane.
  var boxSB: String { "\(boxHome)/.sb" }

  /// A config.json `hosts` entry for an ssh host whose claude is the claude stub and whose panes run /bin/sh.
  static func remoteHost(_ destination: String = boxDestination, _ extra: [String: JSON] = [:]) -> JSON {
    let host: [String: JSON] = [
      "kind": "ssh", "destination": .string(destination), "claude": .string(stub), "shell": "/bin/sh",
    ]
    return .object(host.merging(extra) { $1 })
  }

  /// A sbd with the host `mini`, the stub as its ssh, and the Mac's machine log on. `mini` takes the extra host
  /// keys, and config.json takes the extra settings. With `boxBin`, the box's shell finds the programs of
  /// `boxBin` before any other, because the stub's remote shell inherits sbd's PATH.
  static func remote(
    host extra: [String: JSON] = [:], hosts more: [String: JSON] = [:], config settings: [String: JSON] = [:],
    accounts: [String] = [], codexAccounts: [String] = [], boxBin: Bool = false, startingSbd: Bool = true
  ) throws -> Instance {
    let sbd = try unstartedRemote(
      host: extra, hosts: more, config: settings, accounts: accounts, codexAccounts: codexAccounts, boxBin: boxBin)
    if startingSbd { try sbd.startSbd() }
    return sbd
  }

  /// The instance that `remote` returns, before sbd starts. A builder that changes the config or the box's
  /// programs here does not have to start sbd again.
  private static func unstartedRemote(
    host extra: [String: JSON] = [:], hosts more: [String: JSON] = [:], config settings: [String: JSON] = [:],
    accounts: [String] = [], codexAccounts: [String] = [], boxBin: Bool = false
  ) throws -> Instance {
    let hosts = ["mini": remoteHost(boxDestination, extra)].merging(more) { $1 }
    let sbd = try Instance(
      accounts: accounts, codexAccounts: codexAccounts,
      config: hostsConfig(hosts).merging(machineLogConfig) { $1 }.merging(settings) { $1 },
      startingSbd: false)
    try sbd.prepareBox()
    let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
    var folders: [String] = []
    if boxBin {
      try FileManager.default.createDirectory(atPath: sbd.boxBin, withIntermediateDirectories: true)
      folders.append(sbd.boxBin)
    }
    if let python = Instance.python {
      let folder = "\(sbd.home.path)/python-bin"
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      try FileManager.default.createSymbolicLink(atPath: "\(folder)/python3", withDestinationPath: python)
      folders.append(folder)
    }
    let searched = (folders + [path]).joined(separator: ":")
    sbd.sbdEnvironment["PATH"] = searched
    if boxBin { sbd.sbdEnvironment["SB_SSH_STUB_PATH"] = searched }
    return sbd
  }

  /// The interpreter that `python3` on the PATH runs. The ssh stub and the hooks on the box start python3 many
  /// times in each test. A version manager's shim, such as pyenv's, adds about 0.4 s to each start, so a remote
  /// sbd finds this interpreter first on its PATH.
  static let python: String? = {
    guard let found = findExecutable("python3"),
      let r = try? runCommand(found, ["-c", "import sys; print(sys.executable)"]), r.status == 0
    else { return nil }
    let path = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    return path.hasPrefix("/") ? path : nil
  }()

  /// Creates the box's home. The claude stub keeps its transcripts in `$SB_HOME/claude` when CLAUDE_CONFIG_DIR is
  /// unset, which is `<box home>/.sb/claude` for a remote pane. sbd looks for a remote transcript under
  /// `<box home>/.claude`, so that name links to the stub's folder.
  func prepareBox() throws {
    try FileManager.default.createDirectory(atPath: boxHome, withIntermediateDirectories: true)
    if (try? FileManager.default.destinationOfSymbolicLink(atPath: "\(boxHome)/.claude")) == nil {
      try FileManager.default.createSymbolicLink(atPath: "\(boxHome)/.claude", withDestinationPath: ".sb/claude")
    }
  }

  /// A folder under the box's home, which a test names as `~/<name>` in `sb new --host`.
  @discardableResult
  func makeBoxFolder(_ name: String = "sb-box-repo") throws -> String {
    let path = "\(boxHome)/\(name)"
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return path
  }

  /// The target of a start on the shared hogli host.
  static let onDevbox: [String: JSON] = ["host": .string(hogliHostName)]

  /// The box's checkout that a tracker's items start from.
  var boxCheckout: String { "\(boxHome)/sb-box-repo" }

  /// The folder of a worktree of `boxCheckout`.
  func boxWorktree(_ branch: String) -> String { "\(boxHome)/worktrees/sb-box-repo/\(branch)" }

  /// Gives a start of the box that a request asked for time to run hogli, which runs after sbd answered.
  func passBoxTicks() throws {
    for _ in 0..<3 { try advanceClock(31_000) }
    Thread.sleep(forTimeInterval: Self.timeoutScale)
  }

  /// A git repo that exists only under the box's home, on branch main with one empty commit.
  @discardableResult
  func makeBoxRepo(_ name: String = "sb-box-repo") throws -> String { try Repos.create("\(boxHome)/\(name)") }

  /// Runs `sb new <folder> --host <host> --json` and returns what it printed as JSON. sb gets the folder as typed.
  func newOnHost(_ folder: String = "~/sb-box-repo", host: String = "mini", _ more: String...) throws -> JSON {
    try #require(JSON.parse(try sb(["new", folder, "--host", host, "--json"] + more)))
  }

  /// The id of the session in a summary that `newOnHost` returned.
  func id(of summary: JSON) throws -> String { try #require(summary["id"]?.string) }

  /// The session's summary as JSON, which holds the keys that `SessionSummary` may not decode yet.
  func summaryJSON(_ id: String) throws -> JSON { try #require(JSON.parse(try sb("get", id, "--json"))) }

  /// Runs tmux against the box's tmux server, whatever its exit status.
  func boxTmux(_ args: String...) throws -> CommandResult {
    let tmux = try #require(findExecutable("tmux"))
    return try runCommand(tmux, ["-S", "\(boxSB)/tmux.sock"] + args)
  }

  /// The names of the tmux sessions on the box's tmux server, or none when no server runs there.
  func boxTmuxSessions() throws -> [String] {
    let r = try boxTmux("list-sessions", "-F", "#{session_name}")
    return r.status == 0 ? r.stdout.split(separator: "\n").map(String.init).sorted() : []
  }

  /// Each run of the stub claude on the box, oldest first. A remote pane's SB_HOME is the box's `.sb`.
  func boxStubCalls() -> [StubCall] {
    stubCalls(in: boxSB)
  }

  /// The arguments of each run of the stub claude in a pane on the box, without its `agents` runs.
  func boxStubArgs() -> [String] { boxStubCalls().map(\.args).filter { !$0.hasPrefix("agents") } }

  /// The session's transcript files under the box's home.
  func boxTranscripts(_ claudeSessionId: String) -> [String] { transcripts(of: claudeSessionId, in: boxSB) }

  /// The lines of the Mac's machine log that hold any of the texts, at any depth and inside any word.
  func macCalls(holding texts: [String]) throws -> [MachineCall] {
    try machineCalls().filter { call in texts.contains { !$0.isEmpty && call.json.text.contains($0) } }
  }

  /// The texts that name a remote session: its id, its pane names, its folder, and the box's home, each as typed
  /// and with its symlinks resolved.
  func namesOfRemoteSession(_ id: String, cwd: String) -> [String] {
    Array(Set([id, "\(id)-claude", "\(id)-shell", cwd, real(cwd), boxHome, real(boxHome)]))
  }

  // MARK: The box's programs

  /// A folder of programs that the box's shell finds first. Only a sbd from `remote(boxBin: true)` uses it.
  var boxBin: String { "\(home.path)/box-bin" }

  /// Writes an executable script into the box's bin.
  func writeBoxProgram(_ name: String, _ script: String) throws {
    try script.write(toFile: "\(boxBin)/\(name)", atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(boxBin)/\(name)")
  }

  /// Puts a tmux on the box that fails the start of a Claude pane while a gate is held. With `lose-claude`, it gives no
  /// answer once and drops the gate. With `refuse-claude`, it answers with an error.
  func installBoxTmuxGates() throws {
    guard let tmux = findExecutable("tmux") else { throw APIError("can't find tmux") }
    try writeBoxProgram(
      "tmux",
      """
      #!/bin/sh
      case " $* " in
      *" new-session "*"-claude "*)
        if [ -e '\(gate("lose-claude"))' ]; then /bin/rm '\(gate("lose-claude"))'; exit 143; fi
        if [ -e '\(gate("refuse-claude"))' ]; then echo 'create session failed' >&2; exit 1; fi
        ;;
      esac
      exec '\(tmux)' "$@"

      """)
  }

  /// Puts a `ps` on the box that waits before it lists every process. While the home's `ps-gate` exists, a `ps -A`
  /// creates `ps-waiting` and waits for `ps-gate` to go. Every other `ps` runs at once.
  func installBoxPsGate() throws {
    let script = """
      #!/bin/sh
      case " $* " in
      *" -A "*)
        if [ -e '\(gate("ps-gate"))' ]; then
          : >'\(gate("ps-waiting"))'
          while [ -e '\(gate("ps-gate"))' ]; do sleep 0.05; done
        fi
        ;;
      esac
      exec /bin/ps "$@"

      """
    try writeBoxProgram("ps", script)
  }

  // MARK: The link

  /// Drops the host's link and keeps it down: the stub refuses every new master with the text.
  func dropLinkAndRefuse(_ refusal: String, host name: String = "mini") throws {
    try setSSHStub("refuse", refusal + "\n")
    try dropLink(name)
    try waitForHost(name, "\(name)'s link to be unreachable with the refusal") {
      $0.link == .unreachable && $0.error == refusal
    }
  }

  /// Lets the stub connect again and waits for the link.
  func restoreLink(_ name: String = "mini") throws {
    try clearSSHStub("refuse")
    try connectHost(name)
  }

  /// The config.json key that makes a request that needs a host wait 2 s for the host's link, in place of 15 s.
  /// A test that drops the link and expects a request to fail sets it.
  static let shortHostWait: [String: JSON] = ["hostWaitSeconds": 2]

  /// The config.json key that makes a request that needs a host wait 5 s for the host's link, in place of 15 s.
  /// A test that needs an ssh attempt to fail inside the wait sets it. `timeoutScale` does not stretch the wait on
  /// CI, where 2 s can end before the first attempt does.
  static let attemptHostWait: [String: JSON] = ["hostWaitSeconds": 5]

  /// Connects the host's link and waits for it. A sbd with `shortHostWait` connects first, so its first request
  /// that needs the host does not have to connect within the short wait.
  func connectHost(_ name: String = "mini") throws {
    try sb("host", "connect", name)
    try waitForLink(name, .connected)
  }

  /// Whether the process runs. A process that its parent has not waited for yet does not count.
  func runs(_ pid: Int) -> Bool {
    guard kill(pid_t(pid), 0) == 0 else { return false }
    let state = (try? runCommand("/bin/ps", ["-o", "stat=", "-p", String(pid)]).stdout) ?? ""
    return !state.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("Z")
  }
}

/// The hooks of a remote host. A remote claude's hooks reach sbd through the socket that sbd listens on for the
/// host, `$SB_HOME/hosts/<host>/sbd.sock`. A test sends raw lines to that socket, as a program on the host can.
extension Instance {
  /// The socket that sbd listens on for the host's requests.
  func hostSocket(_ host: String = "mini") -> String { "\(home.path)/hosts/\(host)/sbd.sock" }

  /// The far end of the forward, which the shim on the box connects to.
  var boxSocket: String { "\(boxSB)/sbd.sock" }

  var boxSpool: String { "\(boxSB)/spool.jsonl" }

  /// The file that takes the spool lines of sessions that sbd doesn't know.
  var boxUnknownSpool: String { "\(boxSB)/spool-unknown.jsonl" }

  var boxShim: String { "\(boxSB)/bin/sb-shim" }

  var boxSettings: String { "\(boxSB)/claude-settings.json" }

  /// A hook event id as the shim makes it: the clock in ns as 20 digits, a pid, and 4 hex digits.
  static func eventId(ns: UInt64, pid: Int = Int(getpid()), suffix: String? = nil) -> String {
    let digits = String(ns)
    let clock = String(repeating: "0", count: max(0, 20 - digits.count)) + digits
    return "\(clock)-\(pid)-\(suffix ?? String(format: "%04x", UInt32.random(in: 0...0xffff)))"
  }

  /// This Mac's clock in ns, which is also the box's clock, because the stub runs the box here.
  static func clockNs() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1_000_000_000) }

  /// A payload that sbd records and that changes no turn: a Notification that names the marker in `probe`.
  static func probePayload(_ marker: String, kind: String = "Notification", claudeSessionId: String = "probe") -> JSON {
    var payload: [String: JSON] = [
      "hook_event_name": .string(kind), "session_id": .string(claudeSessionId), "permission_mode": "default",
      "probe": .string(marker),
    ]
    switch kind {
    case "Notification": payload["notification_type"] = "sb_test"
    case "PermissionRequest", "PreToolUse", "PostToolUse":
      payload["tool_name"] = "Bash"
      payload["tool_input"] = ["command": .string("touch \(marker)")]
    default: break
    }
    return .object(payload)
  }

  /// The line of a `hook` request, as the shim sends it. Nil leaves the key out.
  static func hookLine(session: JSON?, payload: JSON?, id: String?, extra: [String: JSON] = [:]) -> String {
    var args = extra
    if let session { args["session"] = session }
    if let payload { args["payload"] = payload }
    if let id { args["id"] = .string(id) }
    return JSON.object(["op": "hook", "args": .object(args)]).text
  }

  static func requestLine(_ op: String, _ args: [String: JSON] = [:]) -> String {
    JSON.object(["op": .string(op), "args": .object(args)]).text
  }

  /// Sends each line on one connection and returns the answer to each. An answer is nil when sbd closed the
  /// connection or sent a line that is not JSON. It throws when sbd sends nothing within the timeout.
  func sendLines(_ lines: [Data], to socket: String, timeout: TimeInterval = 5) throws -> [JSON?] {
    let fd = try UnixSocket.connect(path: socket, timeout: timeout)
    defer { close(fd) }
    var reader = UnixSocket.LineReader(fd: fd)
    var answers: [JSON?] = []
    for line in lines {
      guard (try? UnixSocket.write(fd, line + Data("\n".utf8))) != nil else {
        answers.append(nil)
        continue
      }
      let reply = try reader.next()
      answers.append(reply.flatMap { String(data: $0, encoding: .utf8) }.flatMap(JSON.parse))
    }
    return answers
  }

  func sendLine(_ line: String, to socket: String, timeout: TimeInterval = 5) throws -> JSON? {
    try sendLines([Data(line.utf8)], to: socket, timeout: timeout)[0]
  }

  /// Sends a probe hook for the session to the host's socket and returns sbd's answer.
  @discardableResult
  func sendProbe(
    _ marker: String, session: String, id: String = Instance.eventId(ns: Instance.clockNs()), host: String = "mini",
    kind: String = "Notification"
  ) throws -> JSON? {
    try sendLine(
      Instance.hookLine(session: .string(session), payload: Instance.probePayload(marker, kind: kind), id: id),
      to: hostSocket(host))
  }

  /// Every event in the log, of every session, oldest first.
  func allEvents() throws -> [Event] {
    try client.call("events", ["since": 0, "limit": 1_000_000, "full": true], as: [Event].self)
  }

  /// The events whose payload names the marker, oldest first. sbd keeps the payload of a late hook in `hook`.
  func probes(_ marker: String) throws -> [Event] {
    try allEvents().filter { ($0.data["hook"] ?? $0.data)["probe"] == .string(marker) }
  }

  /// Waits until the log has held the same events for a second, and returns them. A hook that sbd holds for its
  /// order window, and a hook that a starting claude still sends, are then in the log.
  func settledEvents() throws -> [Event] {
    var last = try allEvents()
    var since = Date()
    try waitFor("the event log to stop growing", timeout: 30) {
      let now = try allEvents()
      if now != last {
        last = now
        since = Date()
      }
      return Date().timeIntervalSince(since) >= 1
    }
    return last
  }

  /// The lines that the stub claude on the box read from its terminal, oldest first.
  func boxStubInput() -> [String] {
    let text = (try? String(contentsOfFile: "\(boxSB)/stub-input.log", encoding: .utf8)) ?? ""
    return text.split(separator: "\n").map(String.init)
  }

  /// The whole lines of the box's spool as JSON, oldest first. A line that is not JSON reads as null.
  func boxSpoolLines() -> [JSON] {
    let text = (try? String(contentsOfFile: boxSpool, encoding: .utf8)) ?? ""
    return text.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map {
      JSON.parse(String($0)) ?? .null
    }
  }

  /// The arguments of each `-O forward` run of the ssh stub, oldest first.
  func sshStubForwards() -> [[String]] {
    sshStubLog.split(separator: "\n").compactMap { line in
      guard let argv = JSON.parse(String(line))?["argv"]?.array?.compactMap(\.string),
        let at = argv.firstIndex(of: "-O"), argv.indices.contains(at + 1), argv[at + 1] == "forward"
      else { return nil }
      return argv
    }
  }

  /// Whether the PermissionRequest hook that the stub claude on the box ran last still runs.
  func boxHeldHookRuns() -> Bool {
    guard let pid = stubPid("ssh-stub/home/.sb/held-hook.pid") else { return false }
    return runs(Int(pid))
  }

  /// A session on the host whose claude reported its SessionStart through the forward. With a prompt, it does not
  /// wait for the turn. It connects the host first. `sb new` waits only `hostWaitSeconds` for the link, and a slow
  /// runner can take longer than that to connect.
  func startOnHost(_ folder: String = "sb-box-repo", host: String = "mini", prompt: String? = nil) throws -> (
    id: String, claudeSessionId: String, cwd: String, pid: Int
  ) {
    try makeBoxFolder(folder)
    try connectHost(host)
    let summary = try #require(
      JSON.parse(try sb(["new", "~/\(folder)", "--host", host, "--json"] + (prompt.map { ["--prompt", $0] } ?? []))))
    let id = try self.id(of: summary)
    let live = try waitFor(id, "the SessionStart of the claude on the box") { $0.live && $0.claudePid != nil }
    return (
      id, try #require(summary["claudeSessionId"]?.string), try #require(summary["cwd"]?.string),
      try #require(live.claudePid)
    )
  }
}

/// A request that a test sends on a thread of its own, because sbd holds its answer.
final class HeldLine: @unchecked Sendable {
  private let lock = NSLock()
  private var fd: Int32 = -1
  private var answer: JSON??
  private let done = DispatchSemaphore(value: 0)

  /// Connects and sends the line. The answer arrives on another thread.
  init(_ line: String, to socket: String, timeout: TimeInterval = 120) throws {
    let fd = try UnixSocket.connect(path: socket, timeout: timeout)
    self.fd = fd
    try UnixSocket.write(fd, Data((line + "\n").utf8))
    Thread.detachNewThread { [self] in
      var reader = UnixSocket.LineReader(fd: fd)
      let reply = (try? reader.next()).flatMap { $0 }
      lock.lock()
      answer = .some(reply.flatMap { String(data: $0, encoding: .utf8) }.flatMap(JSON.parse))
      lock.unlock()
      done.signal()
    }
  }

  deinit { close() }

  /// The answer, or nil when none arrived within the seconds or sbd closed the connection.
  func wait(_ seconds: Double) -> JSON? {
    guard done.wait(timeout: .now() + seconds * Instance.timeoutScale) == .success else { return nil }
    done.signal()
    lock.lock()
    defer { lock.unlock() }
    return answer ?? nil
  }

  /// Whether sbd has answered or closed the connection.
  var answered: Bool {
    lock.lock()
    defer { lock.unlock() }
    return answer != nil
  }

  /// Closes the connection, as a hook that Claude Code ended does.
  func close() {
    lock.lock()
    defer { lock.unlock() }
    if fd >= 0 {
      Foundation.shutdown(fd, SHUT_RDWR)
      Foundation.close(fd)
      fd = -1
    }
  }
}

/// The reconcile that sbd runs on each reconnect of a host, and what a test does on the box while the link is down.
extension Instance {
  /// A step of the reconcile that a test can hold on the box.
  enum BoxGate: String, CaseIterable, Sendable {
    /// The read of `~/.sb/spool.jsonl`.
    case spoolRead = "spool-read"
    /// `claude agents --json`.
    case agents
    /// The read of a session's transcript.
    case transcript
    /// `sb-shim spool-drop`, the spool cut.
    case spoolDrop = "spool-drop"
  }

  /// The programs that a file read on the box can run, and `python3`, which runs the shim.
  private static let gatedPrograms = [
    "tail": "/usr/bin/tail", "head": "/usr/bin/head", "cat": "/bin/cat", "dd": "/bin/dd", "wc": "/usr/bin/wc",
    "stat": "/usr/bin/stat",
  ]

  private func boxGateFile(_ gate: BoxGate, _ suffix: String) -> String {
    "\(home.path)/box-gate-\(gate.rawValue).\(suffix)"
  }

  /// A sbd with the host `mini` whose box runs its file reads, its python3, and its claude through wrappers that
  /// a test can hold with `holdBoxGate`. The box's claude is the claude stub behind a wrapper that gives it the
  /// box's `.sb` as SB_HOME when it has none, as a pane does, so `claude agents` there reads the stub's status
  /// files.
  static func remoteWithGates(config settings: [String: JSON] = [:]) throws -> Instance {
    let sbd = try unstartedRemote(config: settings, boxBin: true)
    try sbd.installBoxGates()
    try sbd.set("hosts", to: ["mini": remoteHost(boxDestination, ["claude": .string("\(sbd.boxBin)/claude-stub")])])
    try sbd.startSbd()
    return sbd
  }

  /// Writes the wrappers into `boxBin`. A wrapper waits while a gate is held and its run matches the gate: one of
  /// its arguments holds the gate's word, or its stdin is the gate's file. It then runs the real program.
  func installBoxGates() throws {
    var programs = Instance.gatedPrograms
    let python = try #require(Instance.python, "python3 is not installed")
    programs["python3"] = python
    // GNU stat names the format and stdin in its own way.
    #if os(Linux)
      let (fileId, stdin) = ("-c %d:%i", " -")
    #else
      let (fileId, stdin) = ("-f %d:%i", "")
    #endif
    for (name, path) in programs {
      try writeBoxProgram(
        name,
        """
        #!/bin/sh
        for on in '\(home.path)'/box-gate-*.on; do
          [ -e "$on" ] || continue
          gate=${on%.on}
          hit=
          if [ -s "$gate.word" ]; then
            word=$(/bin/cat "$gate.word")
            case " $* " in *"$word"*) hit=1 ;; esac
          fi
          if [ -z "$hit" ] && [ -s "$gate.file" ]; then
            want=$(/usr/bin/stat -L \(fileId) "$(/bin/cat "$gate.file")" 2>/dev/null)
            have=$(/usr/bin/stat \(fileId)\(stdin) 2>/dev/null)
            [ -n "$want" ] && [ "$want" = "$have" ] && hit=1
          fi
          if [ -n "$hit" ]; then
            : >"$gate.waiting"
            while [ -e "$on" ]; do /bin/sleep 0.05; done
          fi
        done
        exec '\(path)' "$@"

        """)
    }
    let agents = boxGateFile(.agents, "on")
    // sbd finds a pane's claude by the last word of the host's claude command, so the wrapper has the stub's name.
    try writeBoxProgram(
      "claude-stub",
      """
      #!/bin/sh
      : "${SB_HOME:=$HOME/.sb}"
      export SB_HOME
      if [ "${1-}" = agents ] && [ -e '\(agents)' ]; then
        : >'\(boxGateFile(.agents, "waiting"))'
        while [ -e '\(agents)' ]; do /bin/sleep 0.05; done
      fi
      if [ "${1-}" = agents ] && [ -e '\(boxAgentsFail)' ]; then
        echo 'claude agents failed on the box' >&2
        exit 1
      fi
      exec '\(Instance.stub)' "$@"

      """)
  }

  /// While this file exists, `claude agents` on the box exits 1.
  var boxAgentsFail: String { "\(home.path)/box-agents-fail" }

  /// Holds the step from now on. The transcript gate needs the session's conversation, whose transcript it holds.
  func holdBoxGate(_ gate: BoxGate, claudeSessionId: String? = nil) throws {
    try? FileManager.default.removeItem(atPath: boxGateFile(gate, "waiting"))
    var word: String?
    var file: String?
    switch gate {
    case .spoolRead:
      word = "spool.jsonl"
      file = boxSpool
    case .spoolDrop: word = "spool-drop"
    case .transcript:
      let id = try #require(claudeSessionId, "the transcript gate needs a conversation")
      word = "\(id).jsonl"
      let transcript = try #require(boxTranscripts(id).first, "no transcript of \(id) on the box")
      file = transcript
    case .agents: break
    }
    if let word { try word.write(toFile: boxGateFile(gate, "word"), atomically: true, encoding: .utf8) }
    if let file { try file.write(toFile: boxGateFile(gate, "file"), atomically: true, encoding: .utf8) }
    FileManager.default.createFile(atPath: boxGateFile(gate, "on"), contents: nil)
  }

  /// Whether a run on the box waits at the gate, or waited there since it was last held.
  func boxGateReached(_ gate: BoxGate) -> Bool { FileManager.default.fileExists(atPath: boxGateFile(gate, "waiting")) }

  func releaseBoxGate(_ gate: BoxGate) throws {
    try FileManager.default.removeItem(atPath: boxGateFile(gate, "on"))
  }

  /// Types a line into the session's Claude pane on the box with the box's own tmux, as a person at the box does.
  /// It works while the link is down.
  func typeOnBox(_ id: String, _ line: String) throws {
    for keys in [["-l", line], ["Enter"]] {
      let tmux = try #require(findExecutable("tmux"))
      let r = try runCommand(tmux, ["-S", "\(boxSB)/tmux.sock", "send-keys", "-t", "=\(id)-claude:"] + keys)
      guard r.status == 0 else { throw TestError(description: "tmux send-keys \(keys) on the box: \(r.stderr)") }
    }
  }

  /// Runs the shim that sbd wrote on the box with the payload, as a hook of the session's claude does. It appends
  /// the event to the box's spool, and sends it to sbd when the forward is up.
  @discardableResult
  func runBoxShim(session: String, payload: JSON) throws -> CommandResult {
    try runCommand(
      Instance.python ?? "/usr/bin/python3", [boxShim, "hook"],
      env: ["HOME": boxHome, "SB_HOME": boxSB, "SB_SESSION_ID": session, "PATH": "/usr/local/bin:/usr/bin:/bin"],
      input: Data(payload.text.utf8), timeout: 15)
  }

  /// Runs the box's `~/.sb/bin/sb` in the box's home, as claude on the box runs `sb`, whatever its exit status. The
  /// box's environment holds HOME and SB_HOME. A test adds SB_SESSION_ID and CLAUDECODE as a claude has them.
  func boxSb(_ args: [String], env extra: [String: String] = [:], stdin: Data? = nil) throws -> CommandResult {
    let env = ["HOME": boxHome, "SB_HOME": boxSB, "PATH": "/usr/local/bin:/usr/bin:/bin"].merging(extra) { $1 }
    return try runCommand("\(boxSB)/bin/sb", args, env: env, input: stdin, timeout: 60, cwd: boxHome)
  }

  /// Runs the box's `~/.sb/bin/sb` in a new pane of the session's Claude tmux session on the box, so it runs below
  /// that session's panes as a command of its claude does, and returns its exit status and both streams. The pane
  /// gets the environment of `boxSb` and no other.
  func boxSbInPane(_ id: String, _ args: [String], env extra: [String: String] = [:]) throws -> CommandResult {
    let out = "\(boxHome)/pane-\(UUID().uuidString)"
    let env = ["HOME": boxHome, "SB_HOME": boxSB, "PATH": "/usr/local/bin:/usr/bin:/bin"].merging(extra) { $1 }
    let command =
      (["/usr/bin/env", "-i"] + env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
      + ["\(boxSB)/bin/sb"] + args).map(shellQuote).joined(separator: " ")
    let script =
      "cd \(shellQuote(boxHome)) && \(command) >\(shellQuote(out + ".out")) 2>\(shellQuote(out + ".err")); "
      + "echo $? >\(shellQuote(out + ".tmp")) && mv \(shellQuote(out + ".tmp")) \(shellQuote(out + ".status"))"
    let split = try boxTmux("split-window", "-d", "-P", "-F", "#{pane_id}", "-t", "=\(id)-claude:", script)
    guard split.status == 0 else { throw TestError(description: "tmux split-window on the box: \(split.stderr)") }
    defer { _ = try? boxTmux("kill-pane", "-t", split.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) }
    try waitFor("sb in a pane of \(id) on the box", timeout: 60) {
      FileManager.default.fileExists(atPath: out + ".status")
    }
    let read = { (suffix: String) in (try? String(contentsOfFile: out + suffix, encoding: .utf8)) ?? "" }
    let status = try #require(Int32(read(".status").trimmingCharacters(in: .whitespacesAndNewlines)))
    return CommandResult(status: status, stdout: read(".out"), stderr: read(".err"))
  }

  /// Spools a probe for the session through the box's shim.
  func spoolProbe(_ marker: String, session: String) throws {
    let r = try runBoxShim(session: session, payload: Instance.probePayload(marker))
    guard r.status == 0 else { throw TestError(description: "the box's shim exited \(r.status): \(r.stderr)") }
  }

  /// The bytes of the box's spool, or none when the file is missing.
  var boxSpoolData: Data { FileManager.default.contents(atPath: boxSpool) ?? Data() }

  /// The whole lines of the box's spool that name the marker in their payload's `probe`.
  func boxSpoolProbes(_ marker: String) -> [JSON] {
    boxSpoolLines().filter { $0["payload"]?["probe"]?.string == marker }
  }

  /// The session's events of the kind, oldest first.
  func events(_ id: String, kind: String) throws -> [Event] { try events(id).filter { $0.kind == kind } }

  /// The session's newest event.
  func lastEvent(_ id: String) throws -> Event? {
    try client.call("events", ["session": .string(id), "limit": 1, "full": true], as: [Event].self).last
  }

  /// The id of the newest event, which marks where a step starts.
  func lastEventId(_ id: String) throws -> Int64 { try lastEvent(id)?.id ?? 0 }

  /// The `links` of `sb get --json`, or nil when the key is missing.
  func sessionLinks(_ id: String) throws -> [JSON]? { try summaryJSON(id)["links"]?.array }
}

/// Removal on a host: a box repo whose pushes reach a bare repo on the box, a box git that a test can hold or end,
/// and what a removal can change on the box, in the store, and in sbd.
extension Instance {
  /// The GitHub repo of the recorded PRs.
  static let posthogURL = "https://github.com/PostHog/posthog.git"
  /// The head branch of the recorded PR 122953 in PostHog/posthog.
  static let mergedBranch = "haacked/cdp-dlq-breaker-counts-lookups"

  /// The config.json keys that point sbd's poller at the fake. The poller runs only when a test polls.
  static func gitHubConfig(_ github: FakeGitHub) -> [String: JSON] {
    [
      "github": ["gh": .string("\(FakeGitHub.fixtures)/gh-stub"), "url": .string(github.url), "pollSeconds": 0],
      "tickSeconds": 1,
    ]
  }

  /// Host keys that list PostHog/posthog in the host's `repos`, so the poller reads that repo's PRs for the host's
  /// sessions.
  static let listsPostHog: [String: JSON] = ["repos": ["PostHog/posthog": "~/sb-box-repo"]]

  /// A sbd with the host `mini` whose box runs git through `installBoxGit`. The box's git must be in place before
  /// the first session on the host, because setup finds it once per connection.
  static func remoteForRemoval(host extra: [String: JSON] = [:], config settings: [String: JSON] = [:]) throws
    -> Instance
  {
    let sbd = try unstartedRemote(host: extra, config: settings, boxBin: true)
    try sbd.installBoxGit()
    try sbd.startSbd()
    return sbd
  }

  /// A repo under the box's home whose origin is `url`. git sends its pushes and fetches to a bare repo under the
  /// box's home, which holds main. The poller reads `url` from the config, so it looks up GitHub's PRs for it.
  @discardableResult
  func makeBoxRepoWithOrigin(_ name: String = "sb-box-repo", url: String = Instance.posthogURL) throws -> (
    repo: String, origin: String
  ) {
    let repo = try Repos.create("\(boxHome)/\(name)", origin: url)
    let origin = "\(boxHome)/\(name)-origin.git"
    try git(boxHome, "init", "-q", "--bare", origin)
    try git(repo, "config", "url.\(origin).insteadOf", url)
    try git(repo, "push", "-q", "origin", "main")
    return (repo, origin)
  }

  /// A remote session in a worktree that sbd made on the box.
  struct BoxSession {
    var id: String
    var claudeSessionId: String
    var cwd: String
    /// The claude of its first launch.
    var pid: Int
    /// The repo that the worktree belongs to.
    var repo: String
  }

  /// Starts a session on mini in a new worktree of `~/<folder>` on `branch`, and waits for the first reply, which
  /// reaches sbd through the box's hooks.
  func startBoxWorktree(
    _ folder: String = "sb-box-repo", branch: String = "haacked/remote", prompt: String = "hello"
  ) throws -> BoxSession {
    let summary = try newOnHost("~/\(folder)", "--branch", branch, "--prompt", prompt)
    let id = try self.id(of: summary)
    let s = try waitFor(id, "the first reply on the box", timeout: 30) {
      $0.lastReply == "Done: \(prompt)" && $0.claudePid != nil
    }
    return BoxSession(
      id: id, claudeSessionId: s.claudeSessionId, cwd: s.cwd, pid: try #require(s.claudePid),
      repo: "\(boxHome)/\(folder)")
  }

  /// The sessions of `host` that the store lists in `removed_host_sessions`.
  func removedHostSessions(_ host: String = "mini") throws -> [String] {
    let r = try sqlite("SELECT id FROM removed_host_sessions WHERE host = '\(host)' ORDER BY id", "-readonly")
    guard r.status == 0 else { throw TestError(description: "sqlite3 read removed_host_sessions: \(r.stderr)") }
    return r.stdout.split(separator: "\n").map(String.init)
  }

  /// The session's launcher folder on the box.
  func boxSessionFolder(_ id: String) -> String { "\(boxSB)/sessions/\(id)" }

  /// The calls on this Mac's machine that name the remote session, its folder, the box, or its claude's pid in a
  /// signal or a process check.
  func macCalls(for s: BoxSession) throws -> [MachineCall] {
    try macCalls(id: s.id, cwd: s.cwd, claudeSessionId: s.claudeSessionId, pid: s.pid)
  }

  /// The calls on this Mac's machine that name the remote session, its folder, the box, its conversation, or any
  /// text in `also`, and the calls that name its claude's pid in a signal or a process check.
  func macCalls(id: String, cwd: String, claudeSessionId: String, pid: Int, also: [String] = []) throws
    -> [MachineCall]
  {
    let named = try macCalls(holding: namesOfRemoteSession(id, cwd: cwd) + [claudeSessionId] + also)
    let signalled = try machineCalls().filter {
      ($0.has("signal") || $0.has("stopClaude") || $0.has("alive") || $0.has("folderUsers")) && $0.has(String(pid))
    }
    return named + signalled
  }

  // MARK: What a removal changes

  /// What a removal of a remote session can change: sbd's sessions, the box's panes and claude, the session's
  /// `stopped` events, the worktree's files, the repo's worktrees and branches, the origin's branches, the
  /// session's launcher folder on the box, and the store's removed host sessions.
  struct RemovalState: Equatable, CustomStringConvertible {
    var sessions: [String]
    var boxPanes: [String]
    var claudeRuns: Bool
    /// nil once sbd no longer holds the session.
    var stopped: Int?
    /// nil when the folder is gone.
    var worktreeFiles: [String]?
    var worktrees: String
    var branches: String
    var originBranches: String
    var sessionFolder: Bool
    var removed: [String]

    var description: String {
      """
      sessions \(sessions), panes \(boxPanes), claude runs \(claudeRuns), stopped \(String(describing: stopped)), \
      files \(String(describing: worktreeFiles)), worktrees \(worktrees), branches \(branches), \
      origin \(originBranches), launcher folder \(sessionFolder), removed \(removed)
      """
    }

    /// The same state without what stopping claude changes, for a refusal that comes after the stop.
    var withoutClaude: RemovalState {
      var s = self
      s.claudeRuns = false
      s.stopped = nil
      s.boxPanes = s.boxPanes.filter { !$0.hasSuffix("-claude") && !$0.hasSuffix("-shell") }
      return s
    }
  }

  func removalState(_ s: BoxSession, origin: String? = nil) throws -> RemovalState {
    let git = { (dir: String, args: [String]) -> String in
      (try? runCommand("/usr/bin/git", ["-C", dir] + args).stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        ?? "?"
    }
    return RemovalState(
      sessions: try client.sessions().map(\.id).sorted(), boxPanes: try boxTmuxSessions(), claudeRuns: runs(s.pid),
      stopped: (try? events(s.id, kind: "stopped"))?.count,
      worktreeFiles: (try? FileManager.default.contentsOfDirectory(atPath: s.cwd))?.sorted(),
      worktrees: git(s.repo, ["worktree", "list", "--porcelain"]), branches: git(s.repo, ["branch", "--list", "-v"]),
      originBranches: origin.map { git($0, ["branch", "--list", "-v"]) } ?? "",
      sessionFolder: FileManager.default.fileExists(atPath: boxSessionFolder(s.id)), removed: try removedHostSessions())
  }

  // MARK: The box's git

  private func boxGitFile(_ gate: String, _ suffix: String) -> String { "\(home.path)/box-git-\(gate).\(suffix)" }

  /// Writes a `git` into `boxBin` that runs `/usr/bin/git` unless a test holds or ends it.
  ///
  /// While `holdBoxGit` is on, a run whose arguments hold its text passes the first `skipping` such runs. Each run
  /// after them marks that it waits and waits until `releaseBoxGit`. While `endBoxGit` is on, a run whose arguments
  /// hold its text prints nothing and exits 143, as a command that its timeout ended does. With `whenMissing`, it
  /// does that only when git would answer that the ref does not exist. After a `worktree remove` that succeeds, it
  /// runs the snippet of `afterBoxWorktreeRemoval`.
  func installBoxGit() throws {
    try FileManager.default.createDirectory(atPath: boxBin, withIntermediateDirectories: true)
    let hold = { (suffix: String) in shellQuote(self.boxGitFile("hold", suffix)) }
    let end = { (suffix: String) in shellQuote(self.boxGitFile("end", suffix)) }
    let script = """
      #!/bin/sh
      args=" $* "
      if [ -e \(hold("on")) ]; then
        word=$(/bin/cat \(hold("word")))
        case $args in
        *"$word"*)
          n=$(/bin/cat \(hold("count")) 2>/dev/null || echo 0)
          n=$((n + 1))
          echo "$n" >\(hold("count"))
          skip=$(/bin/cat \(hold("skip")) 2>/dev/null || echo 0)
          if [ "$n" -gt "$skip" ]; then
            : >\(hold("waiting"))
            while [ -e \(hold("on")) ]; do /bin/sleep 0.05; done
          fi
          ;;
        esac
      fi
      if [ -e \(end("on")) ]; then
        word=$(/bin/cat \(end("word")))
        case $args in
        *"$word"*)
          if [ -e \(end("missing")) ] && /usr/bin/git "$@" >/dev/null 2>&1; then exec /usr/bin/git "$@"; fi
          : >\(end("ended"))
          exit 143
          ;;
        esac
      fi
      after=\(shellQuote(boxGitFile("after-remove", "sh")))
      case $args in
      *" worktree remove "*)
        if [ -f "$after" ]; then
          /usr/bin/git "$@" || exit $?
          /bin/sh "$after"
          exit 0
        fi
        ;;
      esac
      exec /usr/bin/git "$@"

      """
    try writeBoxProgram("git", script)
  }

  /// Holds each run of the box's git whose arguments hold `word`, after the first `skipping` of them.
  func holdBoxGit(_ word: String, skipping: Int = 0) throws {
    for suffix in ["count", "waiting"] { try? FileManager.default.removeItem(atPath: boxGitFile("hold", suffix)) }
    try word.write(toFile: boxGitFile("hold", "word"), atomically: true, encoding: .utf8)
    try String(skipping).write(toFile: boxGitFile("hold", "skip"), atomically: true, encoding: .utf8)
    FileManager.default.createFile(atPath: boxGitFile("hold", "on"), contents: nil)
  }

  /// Whether a run of the box's git waits at the hold, or waited there since `holdBoxGit`.
  var boxGitHeld: Bool { FileManager.default.fileExists(atPath: boxGitFile("hold", "waiting")) }

  func releaseBoxGit() throws { try FileManager.default.removeItem(atPath: boxGitFile("hold", "on")) }

  /// Ends each run of the box's git whose arguments hold `word` with status 143 and no output.
  func endBoxGit(_ word: String, whenMissing: Bool = false) throws {
    try? FileManager.default.removeItem(atPath: boxGitFile("end", "ended"))
    try word.write(toFile: boxGitFile("end", "word"), atomically: true, encoding: .utf8)
    if whenMissing { FileManager.default.createFile(atPath: boxGitFile("end", "missing"), contents: nil) }
    FileManager.default.createFile(atPath: boxGitFile("end", "on"), contents: nil)
  }

  /// Whether the box's git ended a run since `endBoxGit`.
  var boxGitEnded: Bool { FileManager.default.fileExists(atPath: boxGitFile("end", "ended")) }

  func stopEndingBoxGit() throws {
    try? FileManager.default.removeItem(atPath: boxGitFile("end", "missing"))
    try FileManager.default.removeItem(atPath: boxGitFile("end", "on"))
  }

  /// Runs the shell snippet on the box after each `git worktree remove` that succeeds, as a commit or a checkout
  /// that lands right after the removal does.
  func afterBoxWorktreeRemoval(_ snippet: String) throws {
    try snippet.write(toFile: boxGitFile("after-remove", "sh"), atomically: true, encoding: .utf8)
  }

  // MARK: Processes on the box

  /// Starts `sleep` with its working folder in `folder`, as a program that the user left running on the box does.
  /// The box is this Mac, so it is a process here.
  func startProcess(in folder: String, seconds: Int = 60) throws -> Process {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sleep")
    p.arguments = [String(seconds)]
    p.currentDirectoryURL = URL(fileURLWithPath: folder)
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try p.run()
    return p
  }
}

/// Commands in a session's panes.
extension Instance {
  /// Waits for the session's claude to run, and returns its pid.
  func waitForClaudePid(_ id: String) throws -> Int {
    try #require(try waitFor(id, "claude to run") { $0.claudePid != nil }.claudePid)
  }

  /// Types the text into the session's shell pane and presses Enter.
  func typeInShell(_ t: Terminals, _ text: String) throws { try typeLine(t, pane: t.shell, text) }

  /// Types the text into the pane and presses Enter.
  func typeLine(_ t: Terminals, pane: String, _ text: String) throws {
    for keys in [["-l", text], ["Enter"]] {
      let r = try runCommand(t.tmux, ["-S", t.socket, "send-keys", "-t", "=\(pane):"] + keys)
      guard r.status == 0 else { throw TestError(description: "tmux send-keys: \(r.stderr)") }
    }
  }

  /// Writes `$SB_HOME/<name>.sh`, which runs sb with the arguments.
  func writeSbScript(_ name: String, _ args: [String]) throws {
    try writeScript(name, ([shellQuote("\(Instance.bin)/sb")] + args.map(shellQuote)).joined(separator: " "))
  }

  /// Writes `$SB_HOME/<name>.sh`, which runs the command and writes its stdout, stderr, and exit status to
  /// `<name>.out`, `<name>.err`, and `<name>.status` in SB_HOME. A pane runs it with the stub's `run <name>` or with
  /// `sh` in the shell, so that the command descends from that pane.
  func writeScript(_ name: String, _ command: String) throws {
    let script =
      "\(command) >\"$SB_HOME/\(name).out\" 2>\"$SB_HOME/\(name).err\"\necho $? >\"$SB_HOME/\(name).status\"\n"
    try script.write(toFile: "\(home.path)/\(name).sh", atomically: true, encoding: .utf8)
  }

  /// Waits until the script that `writeScript` wrote has recorded its command's exit status, and returns the
  /// command's result.
  func scriptResult(_ name: String, timeout: Double = 30) throws -> CommandResult {
    let file = { (suffix: String) in "\(self.home.path)/\(name).\(suffix)" }
    let status = try waitFor(
      "\(name).sh to record its exit status", timeout: timeout,
      fetch: { () -> Int32? in
        guard let text = try? String(contentsOfFile: file("status"), encoding: .utf8) else { return nil }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
      }, until: { _ in true })
    return CommandResult(
      status: status, stdout: (try? String(contentsOfFile: file("out"), encoding: .utf8)) ?? "",
      stderr: (try? String(contentsOfFile: file("err"), encoding: .utf8)) ?? "")
  }
}

/// The refusal that sbd sends when the process that sent `command` descends from one of the session's panes. It
/// names the session first.
func insideRefusal(_ command: String, _ s: SessionSummary) -> String {
  "`\(command)` runs inside \(s.name) (\(s.id)), so it would stop itself. Run it from a terminal outside the session."
}

/// A line of the main conversation. `role` is user or assistant.
func transcriptLine(_ role: String, _ text: String, at ms: Int64) -> JSON {
  let content: JSON = role == "assistant" ? [["type": "text", "text": .string(text)]] : .string(text)
  let time = ISO8601DateFormatter()
  time.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
  return [
    "type": .string(role), "isSidechain": false,
    "timestamp": .string(time.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))),
    "message": ["role": .string(role), "content": content],
  ]
}
