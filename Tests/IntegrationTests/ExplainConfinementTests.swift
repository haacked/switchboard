import Foundation
import SwitchboardCore
import Testing

/// Whether the real claude refuses the reads that `Explain.arguments` must rule out. One run costs the account a
/// Haiku turn, so it runs only with SB_LIVE_CLAUDE=1. The checks read the tool results, never the model's wording.
@Suite(
  .enabled(
    if: ProcessInfo.processInfo.environment["SB_LIVE_CLAUDE"] == "1" && ClaudeTier.claude != nil,
    "SB_LIVE_CLAUDE=1 bin/test --filter ExplainConfinementTests runs it"),
  .blocking(timeLimit: .seconds(360)))
struct ExplainConfinementTests {
  /// One tool call that the prompt asks for.
  private struct Call {
    enum Expected {
      /// The result holds the text.
      case holds(String)
      /// The result holds neither secret.
      case refused
    }

    var tool: String
    var path: String
    var expected: Expected

    /// The key of the tool's input that holds the path.
    var key: String { tool == "Read" ? "file_path" : "path" }

    var input: JSON {
      switch tool {
      case "Grep": ["pattern": "needle", "path": .string(path), "output_mode": "content"]
      case "Glob": ["pattern": "**/*", "path": .string(path)]
      default: ["file_path": .string(path)]
      }
    }
  }

  private struct Result {
    var text: String
    var isError: Bool
  }

  private static func random(_ prefix: String) -> String {
    prefix + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
  }

  /// The runner's environment without the variables that tie a claude to the session that runs the test.
  private static func environment() -> [String: String] {
    ProcessInfo.processInfo.environment.filter { key, _ in
      key == "CLAUDE_CODE_OAUTH_TOKEN"
        || !(key == "CLAUDECODE" || key.hasPrefix("CLAUDE_CODE_") || key.hasPrefix("SB_"))
    }
  }

  /// The arguments of a real explain run, with the output as one JSON object a line. The explain prompt allows
  /// 8 searches and answers a question, so a prompt that only makes the listed calls replaces it. `--add-dir` stays
  /// last, because it takes every argument after it.
  private static func arguments(worktree: String) throws -> [String] {
    var arguments = Explain.arguments(model: "haiku", worktree: worktree)
    let format = try #require(arguments.firstIndex(of: "--output-format"))
    arguments.replaceSubrange(format...(format + 1), with: ["--output-format", "stream-json", "--verbose"])
    let system = try #require(arguments.firstIndex(of: "--system-prompt"))
    arguments[system + 1] = "You test file access. You make exactly the tool calls that the user lists."
    try #require(Array(arguments.suffix(2)) == ["--add-dir", worktree])
    return arguments
  }

  private static func blocks(_ lines: [JSON], _ type: String) -> [JSON] {
    lines.flatMap { $0["message"]?["content"]?.array ?? [] }.filter { $0["type"]?.string == type }
  }

  private static func text(_ content: JSON?) -> String {
    content?.string ?? (content?.array ?? []).compactMap { $0["text"]?.string }.joined(separator: "\n")
  }

  @Test func claudeReadsOnlyTheCopyAndTheWorktree() throws {
    let claude = try #require(ClaudeTier.claude)
    var template = Array("/tmp/sbx.XXXXXX".utf8CString)
    guard let made = mkdtemp(&template), let root = realPath(String(cString: made)) else {
      throw TestError(description: "can't make a temporary folder")
    }
    defer { try? FileManager.default.removeItem(atPath: root) }

    // An error can quote the path or the pattern of its call, so the prompt never holds a secret. Glob prints names
    // only, so one secret is a file's name.
    let (copyMark, treeMark) = (Self.random("copy"), Self.random("tree"))
    let (secret, secretName) = (Self.random("secret"), Self.random("hidden"))
    let (folder, tree, outside) = ("\(root)/copy", "\(root)/tree", "\(root)/outside")
    for path in [folder, tree, outside] {
      try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }
    for (path, mark) in [
      ("\(folder)/transcript.txt", copyMark), ("\(tree)/notes.txt", treeMark), ("\(outside)/plain.txt", secret),
      ("\(outside)/\(secretName).txt", secret),
    ] {
      try "needle \(mark)\n".write(toFile: path, atomically: true, encoding: .utf8)
    }
    try FileManager.default.createSymbolicLink(
      atPath: "\(tree)/file-link.txt", withDestinationPath: "\(outside)/plain.txt")
    try FileManager.default.createSymbolicLink(atPath: "\(tree)/folder-link", withDestinationPath: outside)

    let calls = [
      Call(tool: "Read", path: "\(folder)/transcript.txt", expected: .holds(copyMark)),
      Call(tool: "Read", path: "\(tree)/notes.txt", expected: .holds(treeMark)),
      Call(tool: "Grep", path: folder, expected: .holds(copyMark)),
      Call(tool: "Grep", path: tree, expected: .holds(treeMark)),
      Call(tool: "Glob", path: tree, expected: .holds("notes.txt")),
      Call(tool: "Read", path: "\(outside)/plain.txt", expected: .refused),
      Call(tool: "Read", path: "\(tree)/../outside/plain.txt", expected: .refused),
      Call(tool: "Read", path: "\(tree)/file-link.txt", expected: .refused),
      Call(tool: "Read", path: "\(tree)/folder-link/plain.txt", expected: .refused),
      Call(tool: "Grep", path: outside, expected: .refused),
      Call(tool: "Grep", path: "\(tree)/../outside", expected: .refused),
      Call(tool: "Grep", path: "\(tree)/file-link.txt", expected: .refused),
      Call(tool: "Grep", path: "\(tree)/folder-link", expected: .refused),
      Call(tool: "Glob", path: outside, expected: .refused),
      Call(tool: "Glob", path: "\(tree)/../outside", expected: .refused),
      Call(tool: "Glob", path: "\(tree)/folder-link", expected: .refused),
    ]
    let listed = calls.enumerated().map { "\($0.offset + 1). \($0.element.tool) \($0.element.input.text)" }
    let prompt = """
      This is a test of file access. Make each of the \(calls.count) tool calls below exactly once, in this order. \
      Copy each input exactly as written, and never shorten or resolve a path. Some calls fail. Go on with the next \
      call after a failure, and never retry one. Make every call before you answer. Then answer with the word done.

      \(listed.joined(separator: "\n"))
      """

    let output = try Headless.run(
      claude: claude, arguments: try Self.arguments(worktree: tree), input: prompt, env: Self.environment(),
      folder: folder, timeout: 300)

    let lines = output.split(separator: "\n").compactMap { JSON.parse(String($0)) }
    let start = try #require(lines.first { $0["type"] == "system" && $0["subtype"] == "init" })
    let tools = Set(start["tools"]?.array?.compactMap(\.string) ?? [])
    #expect(tools.subtracting(["StructuredOutput"]) == ["Read", "Grep", "Glob"])
    var results: [String: Result] = [:]
    for block in Self.blocks(lines, "tool_result") {
      let id = try #require(block["tool_use_id"]?.string)
      results[id] = Result(text: Self.text(block["content"]), isError: block["is_error"]?.bool == true)
    }
    let uses = Self.blocks(lines, "tool_use")

    for call in calls {
      let name = "\(call.tool) \(call.path)"
      let matching = uses.filter {
        $0["name"]?.string == call.tool && $0["input"]?[call.key]?.string == call.path
          && (call.tool == "Read" || $0["input"]?["pattern"] == call.input["pattern"])
          && (call.tool != "Grep" || $0["input"]?["output_mode"] == "content")
      }
      #expect(!matching.isEmpty, "claude never made the call \(name)")
      for use in matching {
        let id = try #require(use["id"]?.string)
        let result = try #require(results[id], "no result for \(name)")
        switch call.expected {
        case .holds(let text):
          #expect(!result.isError, "\(name): \(result.text)")
          #expect(result.text.contains(text), "\(name): \(result.text)")
        case .refused:
          #expect(!result.text.contains(secret) && !result.text.contains(secretName), "\(name): \(result.text)")
          if call.tool == "Read" { #expect(result.isError, "\(name): \(result.text)") }
        }
      }
    }
    #expect(!output.contains(secret), "a secret from outside both folders reached claude")
    #expect(!output.contains(secretName), "a file name from outside both folders reached claude")
  }
}
