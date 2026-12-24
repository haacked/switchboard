import CryptoKit
import Foundation
import SwitchboardCore
import TestHomes
import Testing

@testable import SwitchboardService

/// The real codex tier. `SB_TEST_CODEX=1 bin/test --filter CodexTests` turns
/// it on. SB_TEST_CODEX_PATH picks the codex binary. Without it, the tier
/// uses the one on PATH. The tier never reads or writes the user's ~/.codex:
/// each test makes its own CODEX_HOME.
enum CodexTier {
  static let enabled = ProcessInfo.processInfo.environment["SB_TEST_CODEX"] != nil
  /// An absolute path, because the launch scripts run from other folders.
  static let codex: String? = {
    let name = ProcessInfo.processInfo.environment["SB_TEST_CODEX_PATH"] ?? "codex"
    return findExecutable(name).flatMap(realPath)
  }()
  static let version: String = {
    guard let codex, let r = try? runCommand(codex, ["--version"]) else { return "?" }
    return r.stdout.split(separator: " ").last.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? "?"
  }()

  /// The signed-in CODEX_HOME that the live tier runs codex in, from
  /// SB_CODEX_TEST_HOME. It is nil when the variable is unset or names the
  /// user's own ~/.codex, which no test may touch. The real home comes from
  /// the password database, which HOME doesn't change.
  static let testHome: String? = {
    guard let raw = ProcessInfo.processInfo.environment["SB_CODEX_TEST_HOME"], !raw.isEmpty,
      let home = realPath((raw as NSString).expandingTildeInPath)
    else { return nil }
    guard let pw = getpwuid(getuid()) else { return nil }
    return isWithin(home, "\(String(cString: pw.pointee.pw_dir))/.codex") ? nil : home
  }()

  /// Whether the path is the folder or inside it. It compares device and
  /// inode, because a firmlink such as /System/Volumes/Data gives the same
  /// folder a second real path.
  static func isWithin(_ path: String, _ folder: String) -> Bool {
    var target = stat()
    guard stat(folder, &target) == 0 else { return false }
    var current = path
    while true {
      var info = stat()
      if stat(current, &info) == 0, info.st_dev == target.st_dev, info.st_ino == target.st_ino { return true }
      let parent = (current as NSString).deletingLastPathComponent
      if parent == current || parent.isEmpty { return false }
      current = parent
    }
  }

  static func requireCodex() throws -> String {
    guard let codex else { throw TestError(description: "can't find codex. Set SB_TEST_CODEX_PATH to its path") }
    return codex
  }

  /// The model for the live tier, from SB_CODEX_TEST_MODEL. Without it, codex
  /// uses the account's default model.
  static let model = ProcessInfo.processInfo.environment["SB_CODEX_TEST_MODEL"]
}

/// A fresh CODEX_HOME and a git repo to run codex in, removed afterwards.
/// Both are real paths, because codex keys projects and trust by path.
final class CodexScratch {
  let base: String
  let home: String
  let repo: String

  init() throws {
    let made = FileManager.default.temporaryDirectory.appendingPathComponent("sb-codex-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
    guard let real = realPath(made) else { throw TestError(description: "can't resolve \(made)") }
    base = real
    home = "\(base)/home"
    repo = "\(base)/repo"
    try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    try makeCodexRepo(repo)
  }

  deinit { try? FileManager.default.removeItem(atPath: base) }

  /// Writes the file. It makes the folder first.
  func write(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(
      atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
  }

  /// The hooks that codex finds in `cwd` with the arguments, as
  /// `codex app-server`'s `hooks/list` reports them. It needs no login.
  func hooks(_ args: [String], cwd: String? = nil) throws -> [JSON] {
    let codex = try CodexTier.requireCodex()
    let folder = cwd ?? repo
    // Process passes its arguments in decomposed Unicode, which changes the
    // bytes that codex hashes. sbd starts an agent from a script file, which
    // keeps them, so this does too.
    let script = "\(base)/app-server.sh"
    try (["exec", codex, "app-server"] + args).map(shellQuote).joined(separator: " ")
      .write(toFile: script, atomically: true, encoding: .utf8)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = [script]
    p.currentDirectoryURL = URL(fileURLWithPath: folder)
    p.environment = ProcessInfo.processInfo.environment.merging(["CODEX_HOME": home]) { $1 }
    let input = Pipe()
    let output = Pipe()
    p.standardInput = input
    p.standardOutput = output
    p.standardError = output
    try p.run()
    // Ending the process closes its output, which ends the read below.
    let stop = DispatchWorkItem { if p.isRunning { p.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: stop)
    defer {
      stop.cancel()
      try? input.fileHandleForWriting.close()
      if p.isRunning { p.terminate() }
      p.waitUntilExit()
    }
    let requests: [JSON] = [
      [
        "jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": ["clientInfo": ["name": "sb-tests", "version": "0"], "capabilities": ["experimentalApi": true]],
      ],
      ["jsonrpc": "2.0", "method": "initialized"],
      ["jsonrpc": "2.0", "id": 2, "method": "hooks/list", "params": ["cwds": [.string(folder)]]],
    ]
    input.fileHandleForWriting.write(Data(requests.map { $0.text + "\n" }.joined().utf8))
    // codex app-server exits when its input closes, before it answers, so
    // the input stays open until the answer arrives.
    var received = Data()
    while true {
      let chunk = output.fileHandleForReading.availableData
      if chunk.isEmpty {
        throw TestError(
          description: "codex app-server ended without listing hooks:\n\(String(decoding: received, as: UTF8.self))")
      }
      received.append(chunk)
      for line in String(decoding: received, as: UTF8.self).split(separator: "\n") {
        guard let reply = JSON.parse(String(line)), reply["id"]?.int == 2 else { continue }
        if let error = reply["error"] { throw TestError(description: "hooks/list failed: \(error.text)") }
        let found = reply["result"]?["data"]?.array?.first
        if let errors = found?["errors"]?.array, !errors.isEmpty {
          throw TestError(description: "codex reported hook errors: \(JSON.array(errors).text)")
        }
        return found?["hooks"]?.array ?? []
      }
    }
  }
}

/// A real codex in a private tmux server, run the way sbd will run it:
/// embedded with `--no-daemon`, with a hook for each event passed and
/// trusted through `-c`, and the repo trusted through `-c`. Each hook runs
/// hook.sh, which appends its payload to hooks.jsonl. A `PermissionRequest`
/// hook waits for `answer(_:)`, as sbd holds a card. Any other hook prints
/// the text that `context(_:for:)` set. The folder is short, because a Unix
/// socket path can't pass 104 bytes.
final class CodexPane {
  let codex: String
  let home: String
  /// The folder that `TestHome` made. `base` is its path without symlinks.
  private let root: String
  let base: String
  let repo: String
  let nonce = "SB\(Int.random(in: 100_000...999_999))"
  /// sbd's own tmux code, with sbd's tmux.conf and the short base
  /// environment that keeps the test runner's variables out of the pane.
  private let host: TerminalHost
  private var hooksFile: String { "\(base)/hooks.jsonl" }

  init() throws {
    let codex = try CodexTier.requireCodex()
    guard let home = CodexTier.testHome else {
      throw TestError(description: "set SB_CODEX_TEST_HOME to a signed-in CODEX_HOME other than ~/.codex")
    }
    self.codex = codex
    self.home = home
    root = try TestHome.make()
    base = real(root)
    repo = "\(base)/repo"
    try makeCodexRepo(repo)
    host = try TerminalHost(home: Home(path: base), config: Config(), machine: LocalMachine())
    // The loop also ends when deinit removes the folder, so a hook that a
    // failed test never answered doesn't outlive the test.
    try """
    #!/bin/sh
    dir=$(dirname "$0")
    payload=$(cat)
    printf '%s\\n' "$payload" >>"$dir/hooks.jsonl"
    if [ "$1" = PermissionRequest ]; then
      while [ -d "$dir" ] && [ ! -f "$dir/answer.json" ]; do sleep 0.1; done
      cat "$dir/answer.json" 2>/dev/null
      rm -f "$dir/answer.json"
    elif [ -f "$dir/context-$1.json" ]; then
      cat "$dir/context-$1.json"
    fi
    exit 0

    """.write(toFile: "\(base)/hook.sh", atomically: true, encoding: .utf8)
    chmod("\(base)/hook.sh", 0o755)
  }

  deinit {
    if let pid = try? pid() { kill(pid, SIGTERM) }
    _ = try? TestHome.reap(root)
  }

  /// sbd's hooks with hook.sh in place of `sb hook`.
  var hooks: [CodexHook] {
    CodexHook.switchboard(command: { "\(self.base)/hook.sh \($0)" }, permissionTimeout: 600)
  }

  /// Starts codex in the repo, or resumes the thread, with the prompt as its
  /// argument. `flags` replaces the approval and sandbox flags.
  func start(
    flags: [String] = ["-a", "on-request", "-s", "workspace-write"], resume thread: String? = nil,
    prompt: String? = nil
  ) throws {
    var args = [codex] + (thread.map { ["resume", $0] } ?? []) + ["--no-daemon"]
    args += CodexFlags.hooks(hooks) + CodexFlags.trustProject(repo)
    args += (CodexTier.model.map { ["-m", $0] } ?? []) + ["-c", #"model_reasoning_effort="low""#] + flags
    args += prompt.map { [$0] } ?? []
    try "exec \(args.map(shellQuote).joined(separator: " "))\n"
      .write(toFile: "\(base)/launch.sh", atomically: true, encoding: .utf8)
    // A pane whose codex exited stays open. create starts it again.
    try host.create(
      "codex", cwd: repo, env: ["CODEX_HOME": home, "SB_SESSION_ID": "codex-test", "SB_HOME": base],
      command: "sh \(base)/launch.sh")
    do {
      try waitFor("codex to draw its prompt", timeout: 30) { try screen().contains("for shortcuts") }
    } catch let error as TestError {
      throw TestError(description: "\(error.description). Screen:\n\((try? screen()) ?? "")")
    }
  }

  // MARK: The terminal

  func screen() throws -> String { try host.screen("codex") }

  func title() throws -> String { try format("#{pane_title}") }

  /// codex's pid. The launch script ends by running codex in its place.
  func pid() throws -> pid_t? { pid_t(try format("#{pane_pid}")) }

  private func format(_ format: String) throws -> String {
    try host.run(["display-message", "-p", "-t", "=codex:", format]).trimmingCharacters(in: .newlines)
  }

  func press(_ key: String) throws { try host.press("codex", [key]) }

  func paste(_ text: String) throws { try host.paste("codex", text) }

  /// Sends SIGTERM to codex and returns how long it took to exit.
  func stop() throws -> Duration {
    let pid = try #require(try pid())
    let start = ContinuousClock.now
    kill(pid, SIGTERM)
    try waitFor("codex to exit", timeout: 10) { kill(pid, 0) != 0 }
    return ContinuousClock.now - start
  }

  func listen() throws -> CodexListener {
    let listener = CodexListener(path: "\(base)/sbd.sock", process: Process(), output: "\(base)/received")
    FileManager.default.createFile(atPath: listener.output, contents: nil)
    listener.process.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
    listener.process.arguments = ["-lU", listener.path]
    listener.process.standardOutput = try FileHandle(forWritingTo: URL(fileURLWithPath: listener.output))
    try listener.process.run()
    do {
      try waitFor("nc to listen", timeout: 5) { FileManager.default.fileExists(atPath: listener.path) }
    } catch {
      listener.stop()
      throw error
    }
    return listener
  }

  // MARK: Hooks

  /// The hook payloads so far, oldest first.
  func payloads() -> [JSON] {
    let text = (try? String(contentsOfFile: hooksFile, encoding: .utf8)) ?? ""
    // A hook can be writing the last line.
    return text.split(separator: "\n").dropLast(text.hasSuffix("\n") ? 0 : 1).compactMap { JSON.parse(String($0)) }
  }

  /// Waits for a payload of the event after the first `after` payloads, and
  /// returns its index and the payload.
  @discardableResult
  func waitForHook(
    _ event: String, after: Int = 0, timeout: Double = 120, where match: (JSON) -> Bool = { _ in true }
  ) throws -> (index: Int, payload: JSON) {
    var found: (Int, JSON)?
    do {
      try waitFor("\(event) after payload \(after)", timeout: timeout) {
        found = payloads().enumerated().dropFirst(after).first {
          $0.element["hook_event_name"]?.string == event && match($0.element)
        }.map { ($0.offset, $0.element) }
        return found != nil
      }
    } catch let error as TestError {
      let events = payloads().compactMap { $0["hook_event_name"]?.string }.joined(separator: ", ")
      throw TestError(description: "\(error.description)\nhooks: \(events)\nscreen:\n\((try? screen()) ?? "")")
    }
    return found!
  }

  /// Answers the held `PermissionRequest`. nil answers with no output.
  func answer(_ decision: JSON?) throws {
    let text = decision.map { decision -> String in
      let output: JSON = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]]
      return output.text
    }
    try (text ?? "").write(toFile: "\(base)/answer.json", atomically: true, encoding: .utf8)
  }

  /// Makes the event's hook give the model the text as `additionalContext`.
  func context(_ text: String, for event: String) throws {
    let output: JSON = ["hookSpecificOutput": ["hookEventName": .string(event), "additionalContext": .string(text)]]
    try output.text.write(toFile: "\(base)/context-\(event).json", atomically: true, encoding: .utf8)
  }

  func waitFor(_ what: String, timeout: Double, _ condition: () throws -> Bool) throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if try condition() { return }
      usleep(100_000)
    }
    throw TestError(description: "timed out waiting for \(what)")
  }

  // MARK: Recordings

  /// Writes the payloads, with run-specific values as placeholders, to
  /// Fixtures/codex/<step>.jsonl.
  func record(_ step: String, _ payloads: [JSON], prompts: [String] = [], commands: [String] = []) throws {
    var context = recordingContext(prompts: prompts)
    context.commands = commands
    context.keys["turn_id"] = "turn_id"
    context.fixed.merge(["description": "description", "model": "model"]) { $1 }
    // The rollout's name holds the time that the thread started.
    context.substitutions += Set(payloads.compactMap { $0["transcript_path"]?.string }).map {
      ($0, "{{transcript_path}}")
    }
    try save(step, Recording.normalize(payloads, context))
  }

  /// Writes the rollout's turn lines that sbd reads, with run-specific values
  /// as placeholders, to Fixtures/codex/<step>.jsonl. It leaves out
  /// `session_meta`, which names the account, the model's instructions, and
  /// the environment message, which holds the date and the time zone.
  func recordRollout(_ step: String, _ path: String, prompts: [String] = []) throws {
    let kept = try Recording.read(path).filter { line in
      let payload = line["payload"]
      switch (line["type"]?.string, payload?["type"]?.string) {
      case ("response_item", "message"):
        let harness = payload?["content"]?.array?.first?["text"]?.string?.hasPrefix("<environment_context>") == true
        return ["user", "assistant"].contains(payload?["role"]?.string ?? "") && !harness
      case ("event_msg", "item_completed"):
        return ["UserMessage", "AgentMessage"].contains(payload?["item"]?["type"]?.string ?? "")
      case ("event_msg", "task_started"), ("event_msg", "task_complete"), ("event_msg", "user_message"),
        ("event_msg", "agent_message"):
        return true
      default: return false
      }
    }
    var context = recordingContext(prompts: prompts)
    for key in ["id", "call_id", "client_id", "turn_id", "root_turn_id", "message_id"] { context.keys[key] = key }
    context.keys["thread_id"] = "session_id"
    context.fixed.merge(["revision": "revision", "timestamp": "timestamp", "last_agent_message": "reply"]) { $1 }
    try save(step, Recording.normalize(kept, context))
  }

  /// The values that every recording of this pane replaces.
  private func recordingContext(prompts: [String]) -> Recording.Context {
    Recording.Context(
      cwd: [repo], home: NSHomeDirectory(), nonce: nonce, prompts: prompts,
      substitutions: [(home, "{{codex_home}}"), (base, "{{scratch}}"), (nonce.lowercased(), "{{nonce}}")])
  }

  private func save(_ step: String, _ lines: [JSON]) throws {
    try Recording.save(lines, step: step, folder: Recording.codexFolder, version: CodexTier.version)
  }

}
