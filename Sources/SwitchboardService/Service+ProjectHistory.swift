import Foundation
import SwitchboardCore

/// The closing records of removed sessions. `HostScope` refuses each of these requests from a host.
extension Service {
  /// It runs off the state queue and takes the queue itself for the store.
  func projectHistoryRequest(_ op: String, _ args: JSON) throws -> JSON {
    switch op {
    case "project-history":
      if Self.names("session", in: args) { return try JSON(encoding: shownRecord(args)) }
      return try JSON(encoding: projectHistory(args))
    case "project-history-forget":
      // `rm` takes a work session from the user and from Claude, and only work sessions have records. So no caller on
      // this Mac is refused.
      let id = try Self.recordID(args)
      guard try queue.sync(execute: { try store.forgetRecord(session: id) }) else { throw Self.noRecord(id) }
      return ["forgotten": .string(id)]
    case "project-history-backfill":
      return ["added": .number(Double(try backfillRecords()))]
    default:
      throw APIError("unknown request \(op)")
    }
  }

  private enum HistoryScope {
    case project(String)
    case ungrouped

    var project: String? { if case .project(let id) = self { id } else { nil } }
  }

  private static func names(_ key: String, in args: JSON) -> Bool { args[key] != nil && args[key] != .null }

  /// The text of `key`, or nil when the request leaves it out. A value of another type throws, because a list that
  /// ignored it would hold more than the request asks for.
  private static func text(_ key: String, in args: JSON, _ expected: String) throws -> String? {
    guard names(key, in: args) else { return nil }
    guard let text = args[key]?.string else { throw APIError("\(key) is \(expected)") }
    return text
  }

  private static func recordID(_ args: JSON) throws -> String {
    guard let id = args["session"]?.string, !id.isEmpty else { throw APIError("name a removed session by its id") }
    return id
  }

  private static func noRecord(_ id: String) -> APIError {
    APIError("no closing record of \(id). Name a removed session by its exact id")
  }

  private func projectHistory(_ args: JSON) throws -> ProjectHistory {
    let limit = try Self.limitArgument(args, default: ProjectHistory.defaultLimit)
    let search = try Self.text("search", in: args, "the words to find") ?? ""
    let sinceForm = "a date, a time, or a duration such as 7d"
    let since = try Self.text("since", in: args, sinceForm).map { text in
      guard let time = Wait.parseSince(text, now: nowMs()) else {
        throw APIError("can't read \(text) as since. It is \(sinceForm)")
      }
      return time
    }
    let rows = try queue.sync {
      try store.recordRows(project: try (historyScope(args) ?? callerScope(args)).project)
    }
    return ProjectHistory(rows.filter { $0.removed >= since ?? .min }, search: search, limit: limit)
  }

  /// The record that `session` names. When the request also names a project, or none with `ungrouped`, a record from
  /// anywhere else is refused: a project chat's tools rely on this to stay in their project.
  private func shownRecord(_ args: JSON) throws -> SessionRecord {
    let id = try Self.recordID(args)
    let row = try queue.sync {
      let scope = try historyScope(args)
      guard let row = try store.recordRow(session: id) else { throw Self.noRecord(id) }
      if let scope, scope.project != row.project {
        throw APIError("the closing record of \(id) is not in \(scope.project.map { "project \($0)" } ?? "no project")")
      }
      return row
    }
    guard let record = try? row.record() else {
      throw APIError("the closing record of \(id) is damaged, so sbd can't read it")
    }
    return record
  }

  /// The scope that the request names, or nil when it names none.
  private func historyScope(_ args: JSON) throws -> HistoryScope? {
    let ref = try Self.text("group", in: args, "a project's id or name")
    guard args["ungrouped"]?.bool == true else { return try ref.map { .project(try recordedProject($0)) } }
    guard ref == nil else { throw APIError("name a project or pass --no-project, not both") }
    return .ungrouped
  }

  /// The project of the session in `caller`.
  private func callerScope(_ args: JSON) throws -> HistoryScope {
    let hint = "Name a project, or pass --no-project (`no_project` in the MCP tool)"
    guard let caller = args["caller"]?.string else { throw APIError("sbd can't tell which project to read. \(hint)") }
    guard let group = groupOf(caller) else { throw APIError("\(caller) is in no project. \(hint)") }
    return .project(group)
  }

  /// The id of the project that `ref` names: the exact id of a live project or of one in the records, then a live
  /// project as `lookupGroup` finds it, then a name in the records. A renamed project's records can carry several
  /// names.
  private func recordedProject(_ ref: String) throws -> String {
    if try groups[ref] == nil && store.recordedProjects().contains(ref) { return ref }
    if groups.values.contains(where: { refMatches(ref, ($0.id, $0.name)) }) {
      return try lookupGroup(["group": .string(ref)])
    }
    let ids = Set(try store.recordedProjectNames().filter { $0.name == ref }.map(\.id)).sorted()
    guard let id = ids.first else { throw APIError("no project \(ref)") }
    guard ids.count == 1 else {
      throw APIError("\(ref) names \(ids.count) removed projects: \(ids.joined(separator: ", ")). Name one by its id")
    }
    return id
  }

  // MARK: Backfill

  /// Adds a record for each removed work session that has no row and that the Inbox audit saved a summary of. Returns
  /// how many it added.
  private func backfillRecords() throws -> Int {
    let missing = try queue.sync {
      let recorded = try store.recordedSessions()
      return try store.removedSessions().filter { !recorded.contains($0.id) }
    }
    let files = try auditFiles()
    var records = missing.compactMap { session in
      // An id can name a new session after a removal. A later file is about that one.
      let saved = files[session.id, default: []].filter { $0.t <= session.removed }.sorted { $0.t > $1.t }
      return saved.lazy.compactMap { Self.auditedSummary($0.path, of: session.id) }.first
        .flatMap { $0.kind == .work ? SessionRecord($0, removed: session.removed) : nil }
    }
    return try queue.sync {
      for i in records.indices { records[i].resolve(try store.resolvedTodos(session: records[i].id)) }
      return try store.add(backfilled: records)
    }
  }

  /// The files that `saveAudit` wrote, by session id, each with the time in its name.
  private func auditFiles() throws -> [String: [(t: Int64, path: String)]] {
    guard FileManager.default.fileExists(atPath: home.audit) else { return [:] }
    var files: [String: [(t: Int64, path: String)]] = [:]
    for name in try FileManager.default.contentsOfDirectory(atPath: home.audit) {
      guard let (id, t) = Self.parseAuditName(name) else { continue }
      files[id, default: []].append((t, "\(home.audit)/\(name)"))
    }
    return files
  }
}
