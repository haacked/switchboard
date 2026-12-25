import Foundation
import Testing

@testable import SwitchboardCore

/// Whether a transcript holds a prompt from a time on. sbd reads it to find a prompt whose hook it didn't get.
@Suite struct PromptSinceTests {
  private static let mark = Transcript.milliseconds("2026-12-23T12:00:00.500Z")!
  private static let before = "2026-12-23T12:00:00.499Z"
  private static let after = "2026-12-23T12:00:00.500Z"

  private func hasPrompt<C: Conversation>(_ kind: C.Type, _ lines: [String], ending: String = "\n") throws -> Bool {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    try (lines.joined(separator: "\n") + ending).write(toFile: path, atomically: true, encoding: .utf8)
    return try C(path: path, machine: LocalMachine()).hasPrompt(since: Self.mark)
  }

  private func user(_ content: String, at time: String? = Self.after, extra: String = "") -> String {
    let stamp = time.map { #","timestamp":"\#($0)""# } ?? ""
    return #"{"type":"user","message":{"role":"user","content":\#(content)}\#(extra)\#(stamp)}"#
  }

  private static let reply =
    #"{"type":"assistant","message":{"role":"assistant","content":[]},"timestamp":"2026-12-23T12:00:09Z"}"#

  @Test func aPromptCountsFromTheTimeOn() throws {
    #expect(try hasPrompt(ClaudeTranscript.self, [user(#""go on""#), Self.reply]))
    #expect(try !hasPrompt(ClaudeTranscript.self, [user(#""go on""#, at: Self.before), Self.reply]))
  }

  @Test(arguments: [
    #"[{"type":"image","source":{}}]"#, #"[{"type":"tool_result","content":"x"},{"type":"text","text":"and this"}]"#,
    #""<command-name>/simplify</command-name>""#, #""tell me what <command-name>/exit</command-name> does""#,
    #""<command-name>/fix</command-name>\n<command-args>why does <command-name>/exit</command-name> hang</command-args>""#,
  ])
  func eachFormOfAPromptCounts(_ content: String) throws {
    #expect(try hasPrompt(ClaudeTranscript.self, [user(content)]))
  }

  @Test func aPromptWithoutATimeCounts() throws {
    #expect(try hasPrompt(ClaudeTranscript.self, [user(#""go on""#, at: nil)]))
  }

  @Test func aPromptQueuedDuringATurnCounts() throws {
    let line = { (mode: String) in
      #"{"type":"attachment","attachment":{"type":"queued_command","prompt":"go on","commandMode":"\#(mode)"},"timestamp":"\#(Self.after)"}"#
    }
    #expect(try hasPrompt(ClaudeTranscript.self, [line("prompt")]))
    #expect(try !hasPrompt(ClaudeTranscript.self, [line("task-notification")]))
  }

  @Test(arguments: [
    #"[{"type":"tool_result","content":"x"}]"#,
    #""<command-name>/exit</command-name>\n<command-message>exit</command-message>""#,
    #""<local-command-stdout>Bye!</local-command-stdout>""#,
    #"[{"type":"text","text":"[Request interrupted by user]"}]"#,
  ])
  func aLineThatIsNoPromptDoesNotCount(_ content: String) throws {
    #expect(try !hasPrompt(ClaudeTranscript.self, [user(content)]))
  }

  @Test(arguments: [#","isSidechain":true"#, #","isMeta":true"#, #","isCompactSummary":true"#])
  func aLineOutsideTheMainConversationDoesNotCount(_ extra: String) throws {
    #expect(try !hasPrompt(ClaudeTranscript.self, [user(#""go on""#, extra: extra)]))
  }

  @Test(arguments: [#"{"type":"user","mess"#, #"{"par"#, #"{"type":"user",,}"#])
  func aLineThatCannotBeReadThrows(_ line: String) {
    #expect(throws: APIError.self) { try hasPrompt(ClaudeTranscript.self, [Self.reply, line], ending: "") }
  }

  @Test func aMissingFileThrows() {
    #expect(throws: APIError.self) {
      try ClaudeTranscript(path: "/nowhere/t.jsonl", machine: LocalMachine()).hasPrompt(since: 0)
    }
  }

  @Test func aCodexPromptCountsFromTheTimeOn() throws {
    let old = #"{"timestamp":"\#(Self.before)","type":"event_msg","payload":{"type":"user_message","message":"go on"}}"#
    let new = #"{"timestamp":"\#(Self.after)","type":"event_msg","payload":{"type":"user_message","message":"go on"}}"#
    let item =
      #"{"timestamp":"\#(Self.after)","type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"image"}]}}}"#
    let reply =
      #"{"timestamp":"\#(Self.after)","type":"event_msg","payload":{"type":"agent_message","message":"done"}}"#
    #expect(try !hasPrompt(CodexRollout.self, [old, reply]))
    #expect(try hasPrompt(CodexRollout.self, [old, new, reply]))
    #expect(try hasPrompt(CodexRollout.self, [item]))
    #expect(throws: APIError.self) {
      try hasPrompt(CodexRollout.self, [#"{"type":"event_msg","payload":user_message}"#])
    }
  }
}
