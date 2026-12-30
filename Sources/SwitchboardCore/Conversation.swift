import Foundation

/// A session's conversation file on the machine that holds it, and the reads that sbd makes of it. Each agent
/// writes its conversations in its own format. `ClaudeTranscript` reads Claude Code's transcripts.
public protocol Conversation: Sendable {
  var path: String { get }
  var machine: any Machine { get }

  init(path: String, machine: any Machine)

  /// The file of the conversation `id` in the account folder `account` on `machine`. `cwd` is the folder that the
  /// conversation started in. `folders` gets a folder of the account and returns the names of the folders in it
  /// that the search may look in.
  static func find(
    _ id: String, account: String, cwd: String, on machine: any Machine, folders: (String) -> [String]
  ) -> Self?
  /// Whether the file at `path` is the file of the conversation `id`.
  static func isFile(_ path: String, of id: String) -> Bool
  /// Whether the agent can resume the conversation `id` from a file that `find` skips because the readers can't
  /// read it. `named` is the file that the conversation's last SessionStart named.
  static func hasArchive(_ id: String, named: String?, account: String, on machine: any Machine) -> Bool

  func tail() -> TranscriptTail
  func messages(limit: Int, mark: SentMark?) -> [ChatMessage]
  /// Whether a user message that holds `text` starts at byte `offset` or later. A Codex rollout's message must equal
  /// `text`.
  func hasUserMessage(holding text: String, from offset: UInt64) -> Bool

  /// Whether the file holds a prompt or a message to the main conversation from `since` on, in ms since the epoch. With
  /// `beforeReplyAt`, the prompt must have a time and come before the reply with that time. Without it, a prompt that
  /// has no time counts too. A command that only ends the agent and an interrupt are no prompts. It throws when it
  /// can't read the lines up to where it finds the answer, or the whole file when it finds no prompt.
  func hasPrompt(since: Int64, beforeReplyAt: Int64?) throws -> Bool
  /// Whether a prompt comes after the last reply in the file, so the file does not have the reply to that prompt.
  func hasPromptAfterReply() -> Bool
  func context(anchor: TranscriptAnchor, steps: Int) -> (steps: [TranscriptStep], anchored: Bool, more: Bool)
  func contextTokens() -> Int?
  /// What one line of the file adds to a `TranscriptText` copy, or nothing for a line that the copy leaves out.
  static func entries(_ line: Data) -> [TranscriptText.Entry]
  /// Folds the conversation's skill listings into `state`, as `SkillListing.read` does. It returns false when a read
  /// of the machine failed.
  func skillListing(from offset: UInt64?, into state: inout SkillListing.State) -> Bool
}

extension Conversation {
  public static func find(_ id: String, account: String, cwd: String, on machine: any Machine) -> Self? {
    find(id, account: account, cwd: cwd, on: machine, folders: machine.list)
  }

  public func isFile(of id: String) -> Bool { Self.isFile(path, of: id) }

  public func hasPromptAfterReply() -> Bool { false }

  public var exists: Bool { machine.exists(path) }

  public static func hasArchive(_ id: String, named: String?, account: String, on machine: any Machine) -> Bool {
    false
  }

  public var size: UInt64? { machine.size(path) }
}

extension Conversation {
  public func hasPrompt(since: Int64) throws -> Bool { try hasPrompt(since: since, beforeReplyAt: nil) }
}
