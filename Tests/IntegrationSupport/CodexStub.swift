import CryptoKit
import Foundation
import SwitchboardCore
import TestHomes
import Testing

@testable import SwitchboardService

/// A command hook that sbd passes to codex with `-c`. Codex runs a hook
/// from the command line only when the config also holds the hook's trusted
/// hash under its key (codex-rs/hooks/src/engine/discovery.rs).
struct CodexHook {
  /// The event as codex's config names it, such as SessionStart.
  var event: String
  var command: String
  var timeout: Int?

  /// The event as codex's trust keys and hashes name it, such as session_start.
  var label: String {
    event.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1_$2", options: .regularExpression).lowercased()
  }

  /// The timeout that codex gives the hook. Codex clamps SessionEnd and
  /// Interrupt hooks to 1 to 3 s with a default of 1 s. Every other hook
  /// defaults to 600 s.
  var effectiveTimeout: Int {
    Self.shortEvents.contains(event) ? min(max(timeout ?? 1, 1), 3) : max(timeout ?? 600, 1)
  }

  /// Every event that codex sends a hook.
  static let events = [
    "SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse", "PreCompact",
    "PostCompact", "SubagentStart", "SubagentStop", "Stop", "Interrupt",
  ]
  /// The events whose hook timeout codex clamps to 3 s.
  static let shortEvents: Set = ["SessionEnd", "Interrupt"]

  /// A hook for each event with the timeouts that sbd will give them: the
  /// card's hold for PermissionRequest, the clamp's 3 s for the short events,
  /// and 30 s for the rest.
  static func switchboard(command: (String) -> String, permissionTimeout: Int) -> [CodexHook] {
    events.map {
      CodexHook(
        event: $0, command: command($0),
        timeout: $0 == "PermissionRequest" ? permissionTimeout : shortEvents.contains($0) ? 3 : 30)
    }
  }

  /// Codex hashes the hook's normalized identity: SHA-256 over compact JSON
  /// with sorted keys, the same bytes that `JSON.text` writes.
  var trustedHash: String {
    let identity: JSON = [
      "event_name": .string(label),
      "hooks": [
        ["type": "command", "command": .string(command), "timeout": .number(Double(effectiveTimeout)), "async": false]
      ],
    ]
    return "sha256:" + SHA256.hash(data: Data(identity.text.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  /// The trust key of the hook when it is the only handler of the event's
  /// only group in the config file `source`. Hooks from `-c` belong to a
  /// file that doesn't exist, named `/<session-flags>/config.toml`.
  func key(source: String = "/<session-flags>/config.toml") -> String { "\(source):\(label):0:0" }
}

/// The `-c` arguments that sbd passes to codex.
enum CodexFlags {
  /// The hooks, at most one per event, and then their trust unless
  /// `trusted` is false. Codex merges `hooks.state` into the user's own
  /// table, so the user's trust for their own hooks stays.
  static func hooks(_ hooks: [CodexHook], trusted: Bool = true) -> [String] {
    precondition(Set(hooks.map(\.event)).count == hooks.count, "one hook per event")
    var args: [String] = []
    for hook in hooks {
      let timeout = hook.timeout.map { ",timeout=\($0)" } ?? ""
      args += ["-c", "hooks.\(hook.event)=[{hooks=[{type=\"command\",command=\(toml(hook.command))\(timeout)}]}]"]
    }
    if trusted {
      let state = hooks.map { "\(toml($0.key()))={trusted_hash=\(toml($0.trustedHash))}" }
      args += ["-c", "hooks.state={\(state.joined(separator: ","))}"]
    }
    return args
  }

  /// Trusts the folder as a project, which also loads the folder's own
  /// `.codex` hooks as untrusted ones. Codex ignores the dotted form
  /// `projects."<path>".trust_level`, because the dots in the path break the
  /// key path, so this passes an inline table.
  static func trustProject(_ path: String) -> [String] {
    ["-c", "projects={\(toml(path))={trust_level=\"trusted\"}}"]
  }

  /// A TOML basic string. JSON writes one, because `JSON.text` escapes no slash.
  static func toml(_ text: String) -> String { JSON.string(text).text }
}

/// Makes a git repo at the path.
func makeCodexRepo(_ path: String) throws {
  try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
  let git = try runCommand("/usr/bin/git", ["init", "-q", path])
  if git.status != 0 { throw TestError(description: "git init failed: \(git.problem)") }
}

func waitForCodex(_ what: String, timeout: Double, _ condition: () throws -> Bool) throws {
  let deadline = Date().addingTimeInterval(timeout * Instance.timeoutScale)
  while Date() < deadline {
    if try condition() { return }
    usleep(50_000)
  }
  throw TestError(description: "timed out waiting for \(what)")
}

/// A Unix socket at sbd's path in SB_HOME that keeps what one client sends.
struct CodexListener {
  let path: String
  let process: Process
  let output: String

  func received() -> String { (try? String(contentsOfFile: output, encoding: .utf8)) ?? "" }

  func stop() { if process.isRunning { process.terminate() } }

  static func start(in base: String) throws -> CodexListener {
    let listener = CodexListener(path: "\(base)/sbd.sock", process: Process(), output: "\(base)/received")
    FileManager.default.createFile(atPath: listener.output, contents: nil)
    listener.process.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
    listener.process.arguments = ["-lU", listener.path]
    listener.process.standardOutput = try FileHandle(forWritingTo: URL(fileURLWithPath: listener.output))
    try listener.process.run()
    do {
      try waitForCodex("nc to listen", timeout: 5) { FileManager.default.fileExists(atPath: listener.path) }
    } catch {
      listener.stop()
      throw error
    }
    return listener
  }
}

/// The codex stub in a private tmux server, run the way sbd runs codex, with the CodexPane hooks and a CODEX_HOME
/// of its own. Each hook runs hook.sh, which appends its payload to hooks.jsonl. A PermissionRequest hook waits for
/// `answer(_:)`. The folder is short, because a Unix socket path can't pass 104 bytes.
final class StubPane {
  /// The folder that `TestHome` made. `base` is its path without symlinks.
  private let root: String
  let base: String
  let home: String
  let repo: String
  private let host: TerminalHost
  private var hooksFile: String { "\(base)/hooks.jsonl" }

  init() throws {
    Blocking.requireSlot()
    root = try TestHome.make()
    base = real(root)
    home = "\(base)/home"
    repo = "\(base)/repo"
    try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    try makeCodexRepo(repo)
    host = try TerminalHost(home: Home(path: base), config: Config(), machine: LocalMachine())
    try """
    #!/bin/sh
    dir=$(dirname "$0")
    payload=$(cat)
    printf '%s\\n' "$payload" >>"$dir/hooks.jsonl"
    if [ "$1" = PermissionRequest ]; then
      while [ -d "$dir" ] && [ ! -f "$dir/answer.json" ]; do sleep 0.1; done
      cat "$dir/answer.json" 2>/dev/null
      rm -f "$dir/answer.json"
    fi
    exit 0

    """.write(toFile: "\(base)/hook.sh", atomically: true, encoding: .utf8)
    chmod("\(base)/hook.sh", 0o755)
  }

  deinit {
    _ = try? TestHome.reap(root)
  }

  var hooks: [CodexHook] { CodexHook.switchboard(command: { "\(self.base)/hook.sh \($0)" }, permissionTimeout: 600) }

  /// The socket-only permission profile, which lets the model's shell reach only $SB_HOME/sbd.sock.
  var socketProfile: [String] {
    [
      "-c", "features.network_proxy=true", "-c", #"default_permissions="sb""#, "-c",
      #"permissions={sb={extends=":workspace",network={enabled=true,unix_sockets={"\#(base)/sbd.sock"="allow"}}}}"#,
    ]
  }

  /// Starts the stub in the repo, or in `cwd`, as a new thread or a resume of `thread`.
  func start(
    flags: [String] = [], hookFlags: [String]? = nil, resume thread: String? = nil, trustRepo: Bool = true,
    cwd: String? = nil, waitForPrompt: Bool = true, keepPaneAfterExit: Bool = false
  ) throws {
    var args = [Instance.codexStub] + (thread.map { ["resume", $0] } ?? []) + ["--no-daemon"]
    args += hookFlags ?? CodexFlags.hooks(hooks)
    args += (trustRepo ? CodexFlags.trustProject(repo) : []) + flags
    let command = args.map(shellQuote).joined(separator: " ")
    // tmux closes a pane whose program exits, so a test that reads codex's last words keeps the shell.
    try (keepPaneAfterExit ? "\(command)\nsleep 600\n" : "exec \(command)\n")
      .write(toFile: "\(base)/launch.sh", atomically: true, encoding: .utf8)
    try host.create(
      "codex", cwd: cwd ?? repo, env: ["CODEX_HOME": home, "SB_SESSION_ID": "codex-test", "SB_HOME": base],
      command: "sh \(base)/launch.sh")
    guard waitForPrompt else { return }
    do {
      try waitFor("codex to draw its prompt", timeout: 15) { try screen().contains("for shortcuts") }
    } catch let error as TestError {
      throw TestError(description: "\(error.description). Screen:\n\((try? screen()) ?? "")")
    }
  }

  func screen() throws -> String { try host.screen("codex") }

  func title() throws -> String { try format("#{pane_title}") }

  func pid() throws -> pid_t? { pid_t(try format("#{pane_pid}")) }

  private func format(_ format: String) throws -> String {
    try host.run(["display-message", "-p", "-t", "=codex:", format]).trimmingCharacters(in: .newlines)
  }

  func press(_ key: String) throws { try host.press("codex", [key]) }

  func paste(_ text: String) throws { try host.paste("codex", text) }

  /// Sends SIGTERM to the stub and returns how long it took to exit.
  @discardableResult
  func stop() throws -> Duration {
    let pid = try #require(try pid())
    let start = ContinuousClock.now
    kill(pid, SIGTERM)
    try waitFor("codex to exit", timeout: 10) { kill(pid, 0) != 0 }
    return ContinuousClock.now - start
  }

  /// Every rollout under the CODEX_HOME.
  func rollouts() -> [String] {
    let paths = FileManager.default.enumerator(atPath: "\(home)/sessions")?.compactMap { $0 as? String } ?? []
    return paths.filter { $0.hasSuffix(".jsonl") }.map { "\(home)/sessions/\($0)" }
  }

  /// A Unix socket at $SB_HOME/sbd.sock that accepts one client.
  func listen() throws -> CodexListener {
    try CodexListener.start(in: base)
  }

  func payloads() -> [JSON] {
    let text = (try? String(contentsOfFile: hooksFile, encoding: .utf8)) ?? ""
    return text.split(separator: "\n").dropLast(text.hasSuffix("\n") ? 0 : 1).compactMap { JSON.parse(String($0)) }
  }

  @discardableResult
  func waitForHook(_ event: String, after: Int = 0, timeout: Double = 15) throws -> (index: Int, payload: JSON) {
    var found: (Int, JSON)?
    do {
      try waitFor("\(event) after payload \(after)", timeout: timeout) {
        found = payloads().enumerated().dropFirst(after).first { $0.element["hook_event_name"]?.string == event }
          .map { ($0.offset, $0.element) }
        return found != nil
      }
    } catch let error as TestError {
      let events = payloads().compactMap { $0["hook_event_name"]?.string }.joined(separator: ", ")
      throw TestError(description: "\(error.description)\nhooks: \(events)\nscreen:\n\((try? screen()) ?? "")")
    }
    return found!
  }

  /// Answers the held PermissionRequest with the decision. nil answers with no output.
  func answer(_ decision: JSON?) throws {
    let text = decision.map { decision -> String in
      let output: JSON = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]]
      return output.text
    }
    try (text ?? "").write(toFile: "\(base)/answer.json", atomically: true, encoding: .utf8)
  }

  func waitFor(_ what: String, timeout: Double, _ condition: () throws -> Bool) throws {
    try waitForCodex(what, timeout: timeout, condition)
  }
}
