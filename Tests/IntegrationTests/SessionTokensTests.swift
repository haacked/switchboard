import Foundation
import Testing

@testable import SwitchboardCore

/// `sb usage sessions` sums the tokens that each session's claude and its subagents used.
@Suite(.blocking(timeLimit: .seconds(180))) struct SessionTokensTests {
  private func line(_ id: String, output: Int) -> String {
    let line: JSON = [
      "type": "assistant", "timestamp": .string(ISO8601DateFormatter().string(from: Date())), "requestId": "r",
      "message": [
        "id": .string(id), "model": "claude-test", "role": "assistant", "content": [],
        "usage": ["input_tokens": 3, "output_tokens": .number(Double(output))],
      ],
    ]
    return line.text + "\n"
  }

  private func append(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(
      atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    let old = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    try (old + text).write(toFile: path, atomically: true, encoding: .utf8)
  }

  private func report(_ sbd: Instance) throws -> SessionTokensReport {
    try JSONCoding.decode(SessionTokensReport.self, from: try sbd.sb("usage", "sessions", "--since", "1d", "--json"))
  }

  @Test func theTotalsOfASessionAndItsSubagentsOutliveItsRemoval() throws {
    let sbd = try Instance()
    let s = try sbd.idleSession()
    let start = try sbd.sb("events", "--json", "--session", s.id).split(separator: "\n")
      .map { try JSONCoding.decode(Event.self, from: String($0)) }.last { $0.kind == "SessionStart" }
    let transcript = try #require(start?.data["transcript_path"]?.string)
    try append(line("m1", output: 10) + line("m1", output: 10), to: transcript)
    try append(
      line("m2", output: 30), to: (transcript as NSString).deletingPathExtension + "/subagents/agent-a.jsonl")

    let before = try #require(try report(sbd).sessions.first)
    #expect(before.info.session == s.id)
    #expect(before.requests == 2)
    #expect(before.rows.map(\.subagent) == [false, true])
    #expect(before.rows.map(\.usage.output) == [10, 30])
    #expect(before.info.removed == nil)

    try append(line("m3", output: 5), to: transcript)
    try sbd.sb("rm", s.id)

    let after = try #require(try report(sbd).sessions.first)
    #expect(after.info.session == s.id)
    #expect(after.info.name == s.name)
    #expect(after.info.removed != nil)
    #expect(after.usage == TokenCounts(input: 9, output: 45))
    let text = try sbd.sb("usage", "sessions")
    #expect(text.contains(s.name) && text.contains("67%") && text.contains("interventions"), "\(text)")
  }
}
