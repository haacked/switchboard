import CryptoKit
import Foundation

/// The words of a Codex launch after the codex command:
/// `[resume <thread>] --no-daemon -c … [--approve-for-me] [-m <model>] [-- <prompt>]`.
///
/// `--no-daemon` runs the thread in the pane's own process, so the pane's environment reaches the hooks and the
/// model's shell, and SIGTERM ends the thread. Each hook comes with `-c hooks.<Event>`, and `-c hooks.state`
/// trusts exactly those hooks by the hash that Codex computes, so no hook of the account or the repo runs
/// without the user's own trust. The repo is trusted with an inline table, because Codex ignores the dotted form
/// `projects."<path>".trust_level`. The `sb` permission profile lets the model's shell reach only sbd's
/// socket. sbd never passes `--dangerously-bypass-hook-trust`, `--yolo`, `-s`, or network access.
///
/// Process passes its arguments in decomposed Unicode, which changes the bytes that Codex hashes. So the words go
/// into the pane's launcher script, never into a Process's arguments.
public struct CodexLaunch: Equatable, Sendable {
  /// The thread that a resume opens, or nil for a new thread.
  public var thread: String?
  /// The command of every hook, such as `'/path/to/sb' hook`.
  public var hookCommand: String
  /// The main checkout of the session's repo, with links resolved, or the folder outside a repo.
  public var project: String
  /// sbd's socket, which the permission profile opens to the model's shell.
  public var socket: String
  /// True in auto mode, where Codex's reviewer decides each permission request.
  public var reviewer: Bool
  /// Switchboard's instructions, which Codex's `developer_instructions` carries. They replace any that the
  /// account's config.toml sets.
  public var instructions: String?
  public var model: String?
  public var prompt: String?

  public init(
    thread: String?, hookCommand: String, project: String, socket: String, reviewer: Bool, instructions: String?,
    model: String?, prompt: String?
  ) {
    self.thread = thread
    self.hookCommand = hookCommand
    self.project = project
    self.socket = socket
    self.reviewer = reviewer
    self.instructions = instructions
    self.model = model
    self.prompt = prompt
  }

  public var words: [String] {
    // A thread id that is not a UUID could be read as a codex option, so it never reaches the command line.
    var words = (thread.flatMap { CodexRollout.isThreadId($0) ? ["resume", $0] : nil } ?? []) + ["--no-daemon"]
    let hooks = CodexHook.switchboard(command: hookCommand)
    for hook in hooks { words += ["-c", "hooks.\(hook.event)=\(hook.table)"] }
    let state = hooks.map { "\(Self.toml($0.key))={trusted_hash=\(Self.toml($0.trustedHash))}" }
    words += ["-c", "hooks.state={\(state.joined(separator: ","))}"]
    words += ["-c", "projects={\(Self.toml(project))={trust_level=\"trusted\"}}"]
    words += [
      "-c", "features.network_proxy=true", "-c", #"default_permissions="sb""#,
      "-c",
      #"permissions={sb={extends=":workspace",network={enabled=true,unix_sockets={"# + Self.toml(socket)
        + #"="allow"}}}}"#,
    ]
    if let instructions, !instructions.isEmpty { words += ["-c", "developer_instructions=\(Self.toml(instructions))"] }
    if reviewer { words.append("--approve-for-me") }
    if let model, !model.isEmpty { words += ["-m", model] }
    // `--` keeps a prompt that starts with a dash from reading as an option.
    if let prompt, !prompt.isEmpty { words += ["--", prompt] }
    return words
  }

  /// A TOML basic string. JSON writes one, because `JSON.text` escapes no slash, once DEL is escaped, which TOML
  /// requires and JSON does not.
  static func toml(_ text: String) -> String {
    JSON.string(text).text.replacingOccurrences(of: "\u{7F}", with: "\\u007F")
  }
}

/// A command hook that sbd passes to Codex with `-c`. Codex runs a hook from the command line only when the config
/// also holds the hook's trusted hash under its key.
struct CodexHook: Equatable, Sendable {
  /// The event as Codex's config names it, such as SessionStart.
  var event: String
  var command: String
  var timeout: Int

  /// The events whose hooks sbd passes: the ones that `SessionFacts` folds, and Interrupt, which ends a turn
  /// that Escape stopped. Codex sends no Stop then.
  static let events = [
    "SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse", "Stop",
    "SubagentStart", "SubagentStop", "Interrupt",
  ]
  /// Codex clamps the timeout of these events' hooks to 1 to 3 s and warns at start about a longer one.
  static let shortEvents: Set = ["SessionEnd", "Interrupt"]

  /// sbd's hook for each event. A PermissionRequest hook waits as long as a card holds it.
  static func switchboard(command: String) -> [CodexHook] {
    events.map {
      CodexHook(
        event: $0, command: command,
        timeout: $0 == "PermissionRequest" ? Card.holdSeconds : shortEvents.contains($0) ? 3 : 30)
    }
  }

  /// The event as Codex's trust keys and hashes name it, such as session_start.
  var label: String {
    event.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1_$2", options: .regularExpression).lowercased()
  }

  /// The hook's config, one group with one command handler.
  var table: String {
    "[{hooks=[{type=\"command\",command=\(CodexLaunch.toml(command)),timeout=\(timeout)}]}]"
  }

  /// The trust key of the only handler of the event's only group in the config that `-c` makes.
  var key: String { "/<session-flags>/config.toml:\(label):0:0" }

  /// Codex's hash of the hook's normalized identity: SHA-256 over compact JSON with sorted keys, which
  /// `JSON.text` writes.
  var trustedHash: String {
    let identity: JSON = [
      "event_name": .string(label),
      "hooks": [["type": "command", "command": .string(command), "timeout": .number(Double(timeout)), "async": false]],
    ]
    return "sha256:" + SHA256.hash(data: Data(identity.text.utf8)).map { String(format: "%02x", $0) }.joined()
  }
}

/// Reads an account's Codex `config.toml`.
public enum CodexConfig {
  /// What an account's config sets under the keys that a Codex launch overrides with `-c`.
  public struct Reading: Equatable, Sendable {
    /// The project paths, as written, whose `trust_level` is anything but the string `trusted`.
    public var untrustedProjects: [String]
    /// Whether the config defines anything under `permissions.sb`. Codex merges the launch's `sb` profile into it.
    public var definesProfile: Bool
    /// Every key path that the config sets, table headers included.
    public var keyPaths: [[String]]
    /// The `project_root_markers` list, or nil when the config doesn't set one. Codex refuses to load a config whose
    /// value is not a list of strings, so such a value reads as nil.
    public var projectRootMarkers: [String]?
  }

  /// Why the scanner can't read a config. Each valid TOML document reads, so a config that doesn't is invalid or
  /// uses a form that the scanner lacks.
  public struct Unreadable: Error, CustomStringConvertible {
    public var line: Int
    public var description: String { "can't read line \(line)" }
  }

  /// Reads every key of the config: table headers, dotted keys, and inline tables, with all four kinds of string.
  public static func read(_ toml: String) throws(Unreadable) -> Reading {
    var scanner = Scanner(toml)
    let keys: [(path: [String], value: Value)]
    do { keys = try scanner.document() } catch { throw Unreadable(line: scanner.line) }
    return Reading(
      untrustedProjects: keys.compactMap { key in
        let path = key.path
        guard path.count == 3, path[0] == "projects", path[2] == "trust_level", key.value != .string("trusted")
        else { return nil }
        return path[1]
      },
      definesProfile: keys.contains { $0.path.starts(with: ["permissions", "sb"]) },
      keyPaths: keys.map(\.path),
      projectRootMarkers: keys.last { $0.path == ["project_root_markers"] }.flatMap {
        if case .strings(let markers) = $0.value { return markers }
        return nil
      })
  }

  enum Value: Equatable {
    case string(String)
    case table
    /// An array whose items are all strings.
    case strings([String])
    /// A number, a boolean, a date, or another array.
    case other
  }

  struct Malformed: Error {}

  /// Reads TOML 1.0, and the newlines and trailing comma that TOML 1.1 allows in an inline table.
  struct Scanner {
    var chars: [Unicode.Scalar]
    var i = 0
    var keys: [(path: [String], value: Value)] = []

    init(_ text: String) {
      chars = Array(text.unicodeScalars)
      if chars.first == "\u{FEFF}" { i = 1 }
    }

    var line: Int { chars[..<min(i, chars.count)].filter { $0 == "\n" }.count + 1 }
    var atEnd: Bool { i >= chars.count }
    var peek: Unicode.Scalar? { atEnd ? nil : chars[i] }

    func starts(with text: String) -> Bool {
      let scalars = Array(text.unicodeScalars)
      return i + scalars.count <= chars.count && Array(chars[i..<(i + scalars.count)]) == scalars
    }

    mutating func document() throws(Malformed) -> [(path: [String], value: Value)] {
      var table: [String] = []
      while true {
        skipBlank(newlines: true)
        guard !atEnd else { return keys }
        if peek == "[" {
          i += 1
          let array = peek == "["
          if array { i += 1 }
          table = try keyPath()
          try expect("]")
          if array { try expect("]") }
          keys.append((table, .table))
        } else {
          let key = try keyPath()
          try expect("=")
          try value(at: table + key)
        }
        skipBlank(newlines: false)
        guard atEnd || newline() else { throw Malformed() }
      }
    }

    mutating func skipSpaces() { while peek == " " || peek == "\t" { i += 1 } }

    /// Skips spaces, comments, and with `newlines`, line ends.
    mutating func skipBlank(newlines: Bool) {
      while true {
        skipSpaces()
        if peek == "#" {
          while let c = peek, c != "\n", c != "\r" { i += 1 }
        }
        guard newlines, newline() else { return }
      }
    }

    mutating func newline() -> Bool {
      if peek == "\n" {
        i += 1
        return true
      }
      if starts(with: "\r\n") {
        i += 2
        return true
      }
      return false
    }

    mutating func expect(_ c: Unicode.Scalar) throws(Malformed) {
      skipSpaces()
      guard peek == c else { throw Malformed() }
      i += 1
    }

    mutating func keyPath() throws(Malformed) -> [String] {
      var parts: [String] = []
      repeat {
        skipSpaces()
        parts.append(try key())
        skipSpaces()
      } while take(".")
      return parts
    }

    mutating func take(_ c: Unicode.Scalar) -> Bool {
      guard peek == c else { return false }
      i += 1
      return true
    }

    mutating func key() throws(Malformed) -> String {
      if peek == "\"" || peek == "'" { return try string() }
      let start = i
      while let c = peek,
        ("a"..."z").contains(c) || ("A"..."Z").contains(c) || ("0"..."9").contains(c) || c == "_"
          || c == "-"
      {
        i += 1
      }
      guard i > start else { throw Malformed() }
      return String(String.UnicodeScalarView(chars[start..<i]))
    }

    /// Records the value at `path`, with the keys of an inline table under it. `path` nil records nothing, as for an
    /// array's items.
    mutating func value(at path: [String]?) throws(Malformed) {
      skipSpaces()
      switch peek {
      case "\"", "'":
        let text = try string()
        if let path { keys.append((path, .string(text))) }
      case "{":
        i += 1
        if let path { keys.append((path, .table)) }
        skipBlank(newlines: true)
        while !take("}") {
          let key = try keyPath()
          try expect("=")
          try value(at: path.map { $0 + key })
          skipBlank(newlines: true)
          if take(",") {
            skipBlank(newlines: true)
          } else if peek != "}" {
            throw Malformed()
          }
        }
      case "[":
        i += 1
        var strings: [String]? = []
        skipBlank(newlines: true)
        while !take("]") {
          if peek == "\"" || peek == "'" {
            let text = try string()
            strings?.append(text)
          } else {
            strings = nil
            try value(at: nil)
          }
          skipBlank(newlines: true)
          if take(",") {
            skipBlank(newlines: true)
          } else if peek != "]" {
            throw Malformed()
          }
        }
        if let path { keys.append((path, strings.map(Value.strings) ?? .other)) }
      default:
        // A number, a boolean, or a date, which may hold a space between its date and its time.
        let start = i
        while let c = peek, !",]}#\n\r".unicodeScalars.contains(c) { i += 1 }
        guard chars[start..<i].contains(where: { $0 != " " && $0 != "\t" }) else { throw Malformed() }
        if let path { keys.append((path, .other)) }
      }
    }

    /// A basic or literal string, on one line or several.
    mutating func string() throws(Malformed) -> String {
      guard let quote = peek else { throw Malformed() }
      let multiLine = starts(with: String(repeating: Character(quote), count: 3))
      i += multiLine ? 3 : 1
      // A newline right after the opening quotes is not part of the string.
      if multiLine { _ = newline() }
      var text = String.UnicodeScalarView()
      while true {
        guard let c = peek else { throw Malformed() }
        if c == quote {
          guard multiLine else {
            i += 1
            return String(text)
          }
          var run = 0
          while i + run < chars.count, chars[i + run] == quote { run += 1 }
          if run >= 3 {
            // Up to two quotes can end the string's text before its closing quotes.
            guard run <= 5 else { throw Malformed() }
            text.append(contentsOf: repeatElement(quote, count: run - 3))
            i += run
            return String(text)
          }
          text.append(contentsOf: repeatElement(quote, count: run))
          i += run
        } else if c == "\\" && quote == "\"" {
          i += 1
          if multiLine, lineEndingBackslash() { continue }
          text.append(try escape())
        } else if c == "\n" || c == "\r" {
          guard multiLine, newline() else { throw Malformed() }
          text.append("\n")
        } else {
          text.append(c)
          i += 1
        }
      }
    }

    /// After a backslash in a multi-line basic string: skips the spaces, line ends, and spaces after it when only
    /// spaces stand between it and its line end.
    mutating func lineEndingBackslash() -> Bool {
      let start = i
      skipSpaces()
      guard newline() else {
        i = start
        return false
      }
      repeat { skipSpaces() } while newline()
      return true
    }

    mutating func escape() throws(Malformed) -> Unicode.Scalar {
      guard let c = peek else { throw Malformed() }
      i += 1
      switch c {
      case "b": return "\u{08}"
      case "t": return "\t"
      case "n": return "\n"
      case "f": return "\u{0C}"
      case "r": return "\r"
      case "e": return "\u{1B}"
      case "\"": return "\""
      case "\\": return "\\"
      case "x": return try hex(2)
      case "u": return try hex(4)
      case "U": return try hex(8)
      default: throw Malformed()
      }
    }

    mutating func hex(_ count: Int) throws(Malformed) -> Unicode.Scalar {
      guard i + count <= chars.count, chars[i..<(i + count)].allSatisfy(\.properties.isASCIIHexDigit),
        let value = UInt32(String(String.UnicodeScalarView(chars[i..<(i + count)])), radix: 16),
        let scalar = Unicode.Scalar(value)
      else { throw Malformed() }
      i += count
      return scalar
    }
  }
}
