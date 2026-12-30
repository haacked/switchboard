import Foundation
import Testing

@testable import SwitchboardCore

/// Whether a transcript holds a prompt from a time on. sbd reads it to find a prompt whose hook it didn't get.
@Suite struct PromptSinceTests {
  private static let mark = Transcript.milliseconds("2026-12-23T12:00:00.500Z")!
  private static let before = "2026-12-23T12:00:00.499Z"
  private static let after = "2026-12-23T12:00:00.500Z"

  private func hasPrompt<C: Conversation>(
    _ kind: C.Type, _ lines: [String], ending: String = "\n", beforeReplyAt: Int64? = nil
  ) throws -> Bool {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    try (lines.joined(separator: "\n") + ending).write(toFile: path, atomically: true, encoding: .utf8)
    return try C(path: path, machine: LocalMachine()).hasPrompt(since: Self.mark, beforeReplyAt: beforeReplyAt)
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

  /// Only a prompt that has a time, and that comes before the reply in the file too, shows that it came before the reply.
  @Test(
    arguments: [
      (Self.before, true, false), (Self.after, true, true), ("2026-12-23T12:00:01Z", true, true),
      ("2026-12-23T12:00:01Z", false, false), ("2026-12-23T12:00:01.001Z", true, false),
      ("2026-12-23T12:00:02Z", false, false), (Self.after, false, false), (nil, true, false),
    ] as [(String?, Bool, Bool)])
  func aPromptCountsOnlyBeforeTheReply(_ time: String?, _ first: Bool, _ counts: Bool) throws {
    let at = "2026-12-23T12:00:01Z"
    let stamp = time.map { #""timestamp":"\#($0)","# } ?? ""
    let claude = [
      user(#""go on""#, at: time),
      #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Which?"}]},"timestamp":"\#(at)"}"#,
    ]
    let codex = [
      #"{\#(stamp)"type":"event_msg","payload":{"type":"user_message","message":"go on"}}"#,
      #"{"timestamp":"\#(at)","type":"event_msg","payload":{"type":"agent_message","message":"Which?"}}"#,
    ]
    let reply = Transcript.milliseconds(at)

    #expect(
      try hasPrompt(ClaudeTranscript.self, first ? claude : claude.reversed(), beforeReplyAt: reply) == counts)
    #expect(try hasPrompt(CodexRollout.self, first ? codex : codex.reversed(), beforeReplyAt: reply) == counts)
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

  private static let answer =
    #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Done."}]}}"#
  private static let toolCall =
    #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"Bash","input":{}}]}}"#

  /// The lines after the last reply, and whether they start a turn.
  @Test(
    arguments: [
      ([], false),
      ([(#""go on""#, "")], true),
      ([(#""Another Claude session sent a message""#, #","isMeta":true"#)], true),
      ([(#""Stop hook feedback: go on""#, #","isMeta":true"#), (#""<bash-stdout>ok</bash-stdout>""#, "")], true),
      ([(#""go on""#, #","isSidechain":true"#)], false),
      ([(#"[{"type":"tool_result","content":"x"}]"#, "")], false),
      ([(#""This session continues.""#, #","isCompactSummary":true"#)], false),
      ([(#""<local-command-caveat>x""#, #","isMeta":true"#), (#""<command-name>/model</command-name>""#, "")], false),
      ([(#""<bash-input>ls</bash-input>""#, "")], false),
      ([(#""<system-reminder>x</system-reminder>""#, #","isMeta":true"#)], false),
    ] as [([(String, String)], Bool)])
  func aPromptAfterTheLastReplyIsFound(_ lines: [(String, String)], _ found: Bool) throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    let later = lines.map { user($0.0, extra: $0.1) }
    let transcript = ClaudeTranscript(path: path, machine: LocalMachine())
    for (all, expected) in [
      ([user(#""hi""#), Self.answer] + later, found), ([Self.answer] + later + [Self.toolCall], found),
      ([Self.answer] + later + [Self.answer], false),
    ] {
      try (all.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
      #expect(transcript.hasPromptAfterReply() == expected)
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
