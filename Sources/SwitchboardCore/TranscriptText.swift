import Foundation

/// A plain text copy of a conversation that a model can search. The file itself is JSON whose lines can hold
/// megabytes, which Grep and Read cut or skip.
public enum TranscriptText {
  /// One block of the copy: its heading and its text.
  public struct Entry: Equatable, Sendable {
    public var heading: String
    public var text: String

    static func message(_ role: ChatMessage.Role, _ text: String) -> Entry {
      Entry(heading: "\(role.rawValue) text", text: text)
    }

    /// Text of a user line that Claude Code wrote, such as the summary of a compacted conversation.
    static func addedByClaudeCode(_ text: String) -> Entry { Entry(heading: "added by Claude Code", text: text) }

    static func toolCall(_ name: String, input: String) -> Entry {
      Entry(heading: "tool call", text: "\(name) \(truncated(input, max: maxInput))")
    }

    static func toolResult(_ text: String) -> Entry {
      Entry(heading: "tool result", text: truncated(text, max: maxResult))
    }
  }

  static let maxInput = 1_500
  static let maxResult = 12_000
  /// The longest line of the copy. Read cuts a line past this length.
  static let maxLine = 2_000

  /// Writes the copy to a new file at `path` that only the user can read. It throws when the conversation can't be
  /// read, when a file is already at `path`, and when `cancelled` returns true.
  public static func write(_ conversation: any Conversation, to path: String, cancelled: () -> Bool) throws {
    let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw APIError("can't create \(path): \(UnixSocket.errnoText())") }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    try Transcript.eachLine(conversation.path, on: conversation.machine, cancelled: cancelled) { line in
      let text = type(of: conversation).entries(line).map(block).joined()
      if !text.isEmpty { try file.write(contentsOf: Data(text.utf8)) }
    }
  }

  private static func block(_ entry: Entry) -> String {
    let lines = entry.text.replacingOccurrences(of: "\r\n", with: "\n")
      .split(separator: "\n", omittingEmptySubsequences: false).flatMap(wrapped)
    return "\n[\(entry.heading)]\n\(lines.joined(separator: "\n"))\n"
  }

  private static func wrapped(_ line: Substring) -> [Substring] {
    var pieces: [Substring] = []
    var rest = line
    while rest.utf8.count > maxLine,
      let cut = rest.index(rest.startIndex, offsetBy: maxLine, limitedBy: rest.endIndex), cut < rest.endIndex
    {
      pieces.append(rest[..<cut])
      rest = rest[cut...]
    }
    return pieces + [rest]
  }
}
