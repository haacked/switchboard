import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// The ops of the project history in one place for every suite that sends them.
enum HistoryOp {
  static let read = "project-history"
  static let forget = "project-history-forget"
  static let backfill = "project-history-backfill"
}

extension ProjectHistory {
  var ids: [String] { records.map(\.id) }
}

let historyFlags = SessionGroup(id: "gflag", name: "Flags", created: 1)
let historyBilling = SessionGroup(id: "gbill", name: "Billing", created: 2)

/// A record of a session in `project`, or in none.
func historyRecord(
  _ id: String, in project: SessionGroup? = historyFlags, removed: Int64 = 1_000,
  _ change: (inout SessionRecord) -> Void = { _ in }
) -> SessionRecord {
  var record = SessionRecord(
    id: id, name: "work \(id)", project: project?.id, projectName: project?.name, removed: removed)
  change(&record)
  return record
}

extension Service {
  func seedHistory(groups added: [SessionGroup] = [], _ records: [SessionRecord] = []) throws {
    try queue.sync {
      for group in added {
        try store.save(group: group)
        groups[group.id] = group
      }
      for record in records {
        try store.delete(session: SessionRemoval(id: record.id, name: record.name, record: record))
      }
    }
  }

  /// The result of a request that sbd must accept.
  @discardableResult
  func accepted(_ op: String, _ args: JSON = [:], sourceLocation: SourceLocation = #_sourceLocation) throws -> JSON {
    let answer = handleOnLargeStack(Request(op: op, args: args))
    try #require(answer.ok, "\(op): \(answer.error ?? "")", sourceLocation: sourceLocation)
    return answer.result ?? .null
  }

  /// The error of a request that sbd must know and refuse.
  func refusal(
    _ op: String, _ args: JSON, origin: RequestOrigin = .mac, sourceLocation: SourceLocation = #_sourceLocation
  ) throws -> String {
    let answer = handleOnLargeStack(Request(op: op, args: args), origin: origin)
    try #require(!answer.ok, "\(op) answered \(answer.result?.text ?? "")", sourceLocation: sourceLocation)
    let error = answer.error ?? ""
    try #require(!error.contains("unknown request"), "\(error)", sourceLocation: sourceLocation)
    return error
  }

  func history(_ args: JSON, sourceLocation: SourceLocation = #_sourceLocation) throws -> ProjectHistory {
    try JSONCoding.convert(
      accepted(HistoryOp.read, args, sourceLocation: sourceLocation), to: ProjectHistory.self)
  }

  func shownRecord(_ id: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> SessionRecord {
    let result = try accepted(HistoryOp.read, ["session": .string(id)], sourceLocation: sourceLocation)
    return try JSONCoding.convert(result, to: SessionRecord.self)
  }
}

/// Every column of the session's row in `session_records`, with the stored JSON as text.
func recordRow(_ home: Home, _ id: String) throws -> JSON {
  let sql = "SELECT json_array(id, project, project_name, removed, json) FROM session_records WHERE id = '\(id)'"
  let r = try runCommand("/usr/bin/sqlite3", ["-cmd", ".timeout 5000", home.database, sql])
  try #require(r.status == 0, "sqlite3 failed: \(r.stderr)")
  return try #require(JSON.parse(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)), "no row for \(id)")
}

/// Replaces the stored JSON of the session's record with `text`.
func damageRecord(_ home: Home, _ id: String, _ text: String = "{\"name\": \"cut o") throws {
  try changeSchema(home, "UPDATE session_records SET json = '\(text)' WHERE id = '\(id)'")
}
