import Foundation
import SwitchboardCore
import Testing

/// Helpers for the tests of Codex sessions, which run Fixtures/codex-stub as codex. They read the keys that only a
/// Codex session has, such as `agent`, as raw JSON, and the launch as the words that the stub received.
extension Instance {
  /// The name and folder of the Codex account that `codexInstance` makes.
  static let codexName = "codex-work"

  /// A sbd with the Claude account A active and the Codex account `.codex-work`. `autoMode` sets config.json's
  /// `autoMode`, which a Codex session maps to `--approve-for-me`.
  static func codexInstance(autoMode: Bool = false, config: [String: JSON] = [:]) throws -> Instance {
    var settings = config
    settings["autoMode"] = .bool(autoMode)
    let sbd = try Instance(accounts: ["A"], codexAccounts: [".codex-work"], inheriting: .unset, config: settings)
    try sbd.sb("account", "use", "A")
    return sbd
  }

  /// A `codexInstance` with acme/widgets in its repo roots.
  static func codexInstance(_ repos: Repos) throws -> Instance {
    try repos.make("acme/widgets")
    return try codexInstance(config: ["repoRoots": [.string(repos.root)]])
  }

  /// The Codex account's folder, which is the CODEX_HOME of its sessions.
  var codexHome: String { account(".codex-work") }

  /// A project that runs its sessions under the Codex account.
  func codexProject() throws -> GroupSummary {
    let group = try decode(GroupSummary.self, sb("group", "add", "--json", "Flags"))
    try sb("group", "account", "Flags", Instance.codexName)
    return group
  }

  /// Waits until `r`'s error or an event of the session after `seen` contains `text`, and returns what they say.
  @discardableResult
  func waitForRefusal(_ r: CommandResult, of id: String, after seen: Int64, containing text: String) throws -> String {
    try waitFor(
      "the refusal", timeout: 15,
      fetch: { () -> String? in
        advanceClockQuietly()
        let said = r.stderr + (try events(id, after: seen).map(\.data.text).joined(separator: "\n"))
        return said.contains(text) ? said : nil
      }
    ) { _ in true }
  }

  /// Makes the codex stub behave as `$CODEX_HOME/stub-<name>` says, such as `nohooks` or `no-rollout`.
  func setCodexStub(_ name: String) {
    FileManager.default.createFile(atPath: "\(codexHome)/stub-\(name)", contents: nil)
  }

  /// `sb new --json` on the Codex account in the folder, with the flags and the prompt. It requires that sb succeeded.
  func newCodex(
    _ folder: String, prompt: String? = nil, name: String = "cx", account: String = Instance.codexName,
    _ flags: [String] = []
  ) throws -> SessionSummary {
    let r = try run(
      ["new", "--json", "--name", name, "--account", account] + flags
        + (prompt.map { ["--prompt", $0] } ?? []) + [folder])
    try #require(r.status == 0, "sb new on the Codex account failed: \(r.stderr)")
    return try decode(r.stdout)
  }

  /// A Codex session in the folder whose first turn, for "hello", ended.
  func idleCodex(_ folder: String, _ flags: [String] = []) throws -> SessionSummary {
    let s = try newCodex(folder, prompt: "hello", flags)
    return try waitFor(s.id, "the Codex session's first reply", timeout: 30) { $0.lastReply == "Done: hello" }
  }

  /// Each run of the codex stub's TUI, oldest first, with its arguments as codex received them.
  func codexLaunches() -> [[String]] { countedRecords("codex-argv.log") }

  /// The variables that sbd sets or must never set, as each run of the codex stub's TUI had them, oldest first.
  func codexEnvironments() -> [[String: String]] {
    countedRecords("codex-env.log").map { pairs in
      Dictionary(
        pairs.compactMap { pair in
          pair.firstIndex(of: "=").map { (String(pair[..<$0]), String(pair[pair.index(after: $0)...])) }
        }
      ) { $1 }
    }
  }

  /// Each thread that the codex stub started or resumed: its pid, the thread id, and the folder.
  func codexThreads() -> [(pid: String, thread: String, cwd: String)] {
    let text = (try? String(contentsOfFile: "\(home.path)/codex-threads.log", encoding: .utf8)) ?? ""
    return text.split(separator: "\0", omittingEmptySubsequences: false).dropLast().compactMap { record in
      let fields = record.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
      return fields.count == 3 ? (fields[0], fields[1], fields[2]) : nil
    }
  }

  /// The id of the newest thread that the codex stub started in the folder.
  func codexThread(in folder: String) throws -> String {
    let cwd = real(folder)
    return try #require(codexThreads().last { $0.cwd == cwd }?.thread, "no Codex thread in \(cwd)")
  }

  /// How many lines that the codex stub's TUI read hold the text.
  func codexInputCount(_ text: String) -> Int {
    let log = (try? String(contentsOfFile: "\(home.path)/codex-input.log", encoding: .utf8)) ?? ""
    return log.split(separator: "\n").filter { $0.contains(text) }.count
  }

  /// Whether a rollout under the Codex account holds the text.
  func codexRolloutsContain(_ text: String) -> Bool {
    let root = "\(codexHome)/sessions"
    let paths = FileManager.default.enumerator(atPath: root)?.compactMap { $0 as? String } ?? []
    return paths.contains { path in
      path.hasSuffix(".jsonl")
        && ((try? String(contentsOfFile: "\(root)/\(path)", encoding: .utf8))?.contains(text) ?? false)
    }
  }

  /// Records of a log in SB_HOME whose fields each end with a NUL and whose first field counts the rest.
  private func countedRecords(_ name: String) -> [[String]] {
    let text = (try? String(contentsOfFile: "\(home.path)/\(name)", encoding: .utf8)) ?? ""
    let fields = text.split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
    var records: [[String]] = []
    var i = 0
    while i < fields.count, let n = Int(fields[i]), i + n < fields.count {
      records.append(Array(fields[(i + 1)...(i + n)]))
      i += n + 1
    }
    return records
  }
}

/// The words of a Codex launch.
struct CodexWords {
  let words: [String]

  /// The value of each -c, in order.
  var configs: [String] {
    words.indices.dropLast().filter { ["-c", "--config"].contains(words[$0]) }.map { words[$0 + 1] }
  }

  /// The value of the last -c for the key.
  func config(_ key: String) -> String? {
    configs.last { $0.hasPrefix("\(key)=") }.map { String($0.dropFirst(key.count + 1)) }
  }

  /// The value after the flag, or nil without the flag.
  func value(after flags: String...) -> String? {
    words.indices.dropLast().first { flags.contains(words[$0]) }.map { words[$0 + 1] }
  }

  /// The hook that each `-c hooks.<Event>=…` passes, with the command and the timeout that it gives the hook.
  var hooks: [CodexHook] {
    configs.compactMap { config -> CodexHook? in
      guard config.hasPrefix("hooks."), !config.hasPrefix("hooks.state="), let eq = config.firstIndex(of: "=") else {
        return nil
      }
      let event = String(config[config.index(config.startIndex, offsetBy: "hooks.".count)..<eq])
      let table = String(config[config.index(after: eq)...])
      guard let command = Self.string(table, "command") else { return nil }
      return CodexHook(event: event, command: command, timeout: Self.integer(table, "timeout"))
    }
  }

  /// The trusted hash that `-c hooks.state={…}` gives each key.
  var trustedHashes: [String: String] {
    guard let table = config("hooks.state") else { return [:] }
    let pattern = #""((?:[^"\\]|\\.)*)"\s*=\s*\{\s*trusted_hash\s*=\s*"([^"]*)"\s*\}"#
    return Dictionary(Self.matches(pattern, in: table).map { ($0[0], $0[1]) }) { $1 }
  }

  /// The TOML text without the spaces and tabs between its tokens. No path in these tests holds a space.
  static func compact(_ toml: String) -> String { toml.filter { $0 != " " && $0 != "\t" } }

  /// The TOML basic string after `name=` in the text, decoded.
  static func string(_ table: String, _ name: String) -> String? {
    matches(#"\b\#(name)\s*=\s*("(?:[^"\\]|\\.)*")"#, in: table).first.flatMap { JSON.parse($0[0])?.string }
  }

  static func integer(_ table: String, _ name: String) -> Int? {
    matches(#"\b\#(name)\s*=\s*(\d+)"#, in: table).first.flatMap { Int($0[0]) }
  }

  /// The capture groups of each match of the pattern.
  static func matches(_ pattern: String, in text: String) -> [[String]] {
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
    let range = NSRange(text.startIndex..., in: text)
    return regex.matches(in: text, range: range).map { match in
      (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
    }
  }
}

/// A rollout that a test writes into a Codex account, as another codex run would.
struct HandRollout {
  var id = UUID().uuidString.lowercased()
  var cwd: String
  var started = Date()
  var originator = "codex-tui"
  var source: JSON = "cli"
  /// The thread that a subagent's rollout belongs to. Codex writes it as `parent_thread_id` and as `session_id`.
  var parent: String?
  /// The turn's user message. sbd adopts only a thread whose rollout holds a prompt that it sent, and
  /// `CodexThreadScanTests.silentSession` sends "hello".
  var prompt = "hello"

  /// Writes the rollout under the home's `sessions/YYYY/MM/DD`, named after the local start time, with a
  /// `session_meta` line and one turn, and returns its path.
  @discardableResult
  func write(in home: String) throws -> String {
    let local = DateFormatter()
    local.locale = Locale(identifier: "en_US_POSIX")
    local.dateFormat = "yyyy/MM/dd"
    let day = "\(home)/sessions/\(local.string(from: started))"
    local.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
    let path = "\(day)/rollout-\(local.string(from: started))-\(id).jsonl"
    let utc = ISO8601DateFormatter()
    utc.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let time = utc.string(from: started)
    var payload: [String: JSON] = [
      "session_id": .string(parent ?? id), "id": .string(id), "timestamp": .string(time), "cwd": .string(cwd),
      "runtime_workspace_roots": [.string(cwd)], "originator": .string(originator), "cli_version": "0.172.0",
      "source": source, "thread_source": .string(parent == nil ? "user" : "guardian_review"),
      "model_provider": "openai",
      "history_mode": "paginated",
    ]
    if let parent { payload["parent_thread_id"] = .string(parent) }
    let meta: JSON = ["timestamp": .string(time), "ordinal": 0, "type": "session_meta", "payload": .object(payload)]
    let turn = try String(contentsOfFile: "\(Recording.codexFolder)/rollout-turn.jsonl", encoding: .utf8)
      .replacingOccurrences(of: "{{session_id}}", with: id)
      .replacingOccurrences(of: "{{timestamp}}", with: time)
      .replacingOccurrences(
        of: "Reply with {{nonce}} and nothing else.", with: String(JSON.string(prompt).text.dropFirst().dropLast())
      )
      .replacingOccurrences(of: "{{nonce}}", with: "hand")
      .replacingOccurrences(of: "{{reply}}", with: "hand")
    try FileManager.default.createDirectory(atPath: day, withIntermediateDirectories: true)
    try (meta.text + "\n" + turn).write(toFile: path, atomically: true, encoding: .utf8)
    return path
  }
}
