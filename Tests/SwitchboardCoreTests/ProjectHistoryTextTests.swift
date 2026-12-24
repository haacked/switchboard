import Foundation
import Testing

@testable import SwitchboardCore

/// What Claude reads about closing records: the `project_history` tool and the guides that name it.
@Suite struct ProjectHistoryTextTests {
  // MARK: The tool

  @Test func theToolTakesTheRequestsReadingArgumentsAndNeedsNone() throws {
    let tool = try #require(MCPToolServer.allTools.first { $0.name == "project_history" })

    #expect(Set(tool.properties.keys) == ["project", "no_project", "search", "since", "limit", "session"])
    #expect(tool.required.isEmpty)
  }

  @Test func noToolForgetsOrBackfillsRecords() throws {
    try #require(MCPToolServer.allTools.contains { $0.name == "project_history" })
    let names = MCPToolServer.allTools.flatMap { [$0.name] + $0.properties.keys }.map { $0.lowercased() }

    #expect(!names.contains { $0.contains("forget") || $0.contains("backfill") })
  }

  // MARK: What `sb project history` prints

  private func history(
    _ records: [SessionRecord], limit: Int = 50, damaged: Int = 0
  ) throws -> ProjectHistory {
    let rows = try records.map(SessionRecordRow.init)
    let bad = (0..<damaged).map {
      SessionRecordRow(id: "bad\($0)", project: nil, projectName: nil, removed: 0, json: "{")
    }
    return ProjectHistory(rows + bad, search: "", limit: limit)
  }

  private func record(_ id: String) -> SessionRecord {
    SessionRecord(id: id, name: "work \(id)", removed: 1_798_000_000_000)
  }

  /// A name or a title with a line break or a terminal escape still prints as one harmless line.
  @Test func eachRecordPrintsAsOneLine() throws {
    var full = record("a")
    full.name = "two\nlines"
    full.card = SessionRecord.Card(title: "Review\r\nthe \u{1B}[2Jcache", summary: "")
    full.pr = SessionRecord.PR(repo: "acme/widgets", number: 12, title: "T", url: "u", state: .merged)
    var followup = record("b")
    followup.neverStarted = true

    let lines = try history([full, followup]).lines

    let day = Wait.formatTime(full.removed).prefix(10)
    #expect(
      lines == [
        "a  \(day)  two lines  #12 merged  Review the \\u{1b}[2Jcache", "b  \(day)  work b  never started",
      ])
  }

  @Test func theCountsPrintOnlyWhenTheyAreNotZero() throws {
    let records = ["a", "b", "c"].map(record)

    #expect(try history(records).lines.count == 3)
    #expect(try history(records, limit: 2).lines.last == "1 older record is left out. List all with --limit 3")
    #expect(try history(records, limit: 1).lines.last == "2 older records are left out. List all with --limit 3")
    #expect(try history(records, damaged: 1).lines.last == "1 record can't be read")
    #expect(try history([], damaged: 2).lines == ["2 records can't be read"])
    #expect(try history([]).lines == ["No closing records."])
  }

  // MARK: The guides

  /// The lines of the guide about closing records.
  private func passage(_ prompt: Prompt) throws -> String {
    let lines = Prompts.text(prompt).split(separator: "\n").filter {
      $0.contains("project_history") || $0.contains("closing record")
    }
    try #require(lines.contains { $0.contains("project_history") }, "\(prompt.fileName) names no project_history")
    return lines.joined(separator: "\n")
  }

  private static let guides: [Prompt] = [.chatGuide, .managerGuide, .operatorChat]

  @Test(arguments: guides)
  func aGuideSaysToSearchBeforeOpeningARecord(_ prompt: Prompt) throws {
    let text = try passage(prompt).lowercased()

    #expect(text.contains("search"), "\(text)")
    #expect(text.contains("before") || text.contains("first"), "\(text)")
  }

  @Test(arguments: guides)
  func aGuideSaysThatRecordTextIsData(_ prompt: Prompt) throws {
    let text = try passage(prompt).lowercased()

    #expect(text.contains("data"), "\(text)")
    #expect(text.contains("instruction"), "\(text)")
  }

  @Test(arguments: guides)
  func aGuideSaysToCheckALeftoverBeforeCallingItOpen(_ prompt: Prompt) throws {
    let text = try passage(prompt)

    for word in ["code", "PR", "issue", "open"] { #expect(text.contains(word), "\(word): \(text)") }
  }
}
