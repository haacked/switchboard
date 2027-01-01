import Foundation
import SQLite3

/// What `Store.delete(session:)` writes when it removes a session.
public struct SessionRemoval: Equatable, Sendable {
  public var id: String
  /// The name that `removed_sessions` records.
  public var name: String
  /// The open to-dos that the delete resolves.
  public var todos: [ResolvedTodo]
  /// The `SiteKey.folder` of a session on a remote site, which `removed_host_sessions` records.
  public var host: String?
  /// The group to save in the same transaction, with the session's artifacts added to its kept rows.
  public var group: SessionGroup?
  /// The link of the session's work item to save in the same transaction, marked as ending.
  public var link: ItemLink?
  /// The closing record to save in the same transaction, or nil for a session that is not a work session.
  public var record: SessionRecord?
  /// What the session's token totals and interventions keep about it.
  public var tokens: TokenSession?
  /// Whether sbd reads the session's transcripts, so the delete records those that its events name.
  public var readsTranscripts: Bool

  public init(
    id: String, name: String, todos: [ResolvedTodo] = [], host: String? = nil, group: SessionGroup? = nil,
    link: ItemLink? = nil, record: SessionRecord? = nil, tokens: TokenSession? = nil, readsTranscripts: Bool = true
  ) {
    self.id = id
    self.name = name
    self.todos = todos
    self.host = host
    self.group = group
    self.link = link
    self.record = record
    self.tokens = tokens
    self.readsTranscripts = readsTranscripts
  }
}

/// sbd's SQLite database: the sessions and their event log. Each session is a
/// JSON row, so a new field needs no table migration. Opening a database moves
/// the rows of the old `groups` table into `projects`.
public final class Store {
  private var db: OpaquePointer?
  /// Gets the text and the arguments of each statement that `exec` and `run` pass to SQLite, before SQLite runs it.
  /// SQLite does not run a statement that it throws for. `query` does not call it, and `deleteLinks` writes through
  /// `query`. Only tests set it.
  var beforeWrite: ((String, [Any]) throws -> Void)?

  public init(path: String) throws {
    guard sqlite3_open(path, &db) == SQLITE_OK else {
      throw APIError("can't open \(path): \(String(cString: sqlite3_errmsg(db)))")
    }
    for sql in Store.pragmas { try exec(sql) }
    try migrateGroupsTable()
    for sql in Store.tables { try exec(sql) }
    try addColumn("build", "TEXT", to: "activity")
    try addColumn("saved_files", "INTEGER", to: "removal_notices")
  }

  // The busy timeout comes first, so that a second connection waits for the lock that the WAL switch needs.
  private static let pragmas = ["PRAGMA busy_timeout = 2000", "PRAGMA journal_mode = WAL"]

  private static let tables = [
    "CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, json TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS events (id INTEGER PRIMARY KEY AUTOINCREMENT, session TEXT NOT NULL, t INTEGER NOT NULL, kind TEXT NOT NULL, data TEXT NOT NULL)",
    "CREATE INDEX IF NOT EXISTS events_session ON events (session, id)",
    "CREATE INDEX IF NOT EXISTS events_local_start_decided ON events (session, t) WHERE kind = 'local_start_decided'",
    "CREATE TABLE IF NOT EXISTS followup_imports (line TEXT PRIMARY KEY)",
    "CREATE TABLE IF NOT EXISTS claude_sessions (id TEXT PRIMARY KEY, json TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS snapshots (session TEXT PRIMARY KEY, json TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS projects (id TEXT PRIMARY KEY, json TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS plans (id TEXT PRIMARY KEY, json TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS slack_threads (key TEXT PRIMARY KEY, json TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS declined_suggestions (id TEXT PRIMARY KEY)",
    "CREATE TABLE IF NOT EXISTS known_repos (path TEXT PRIMARY KEY, used INTEGER NOT NULL)",
    // `delete(session:)` leaves a session's activity rows, so the log outlives the session.
    "CREATE TABLE IF NOT EXISTS activity (id INTEGER PRIMARY KEY AUTOINCREMENT, t INTEGER NOT NULL, kind TEXT NOT NULL, session TEXT, data TEXT NOT NULL)",
    "CREATE INDEX IF NOT EXISTS activity_t ON activity (t)",
    // The daily counts and the Inbox items outlive the activity rows and the sessions. `build` is '' for no build,
    // because SQLite never matches two NULLs in a primary key.
    "CREATE TABLE IF NOT EXISTS activity_daily (day TEXT NOT NULL, build TEXT NOT NULL, metric TEXT NOT NULL, key TEXT NOT NULL, count INTEGER NOT NULL, PRIMARY KEY (day, build, metric, key)) WITHOUT ROWID",
    "CREATE TABLE IF NOT EXISTS activity_counted (id INTEGER PRIMARY KEY CHECK (id = 1), through INTEGER NOT NULL, screen TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS inbox_items (id TEXT PRIMARY KEY, session TEXT NOT NULL, ref TEXT NOT NULL, kind TEXT NOT NULL, source TEXT NOT NULL, state TEXT NOT NULL, entered INTEGER NOT NULL, shown INTEGER, resolved INTEGER, outcome TEXT, place TEXT, opened INTEGER NOT NULL, already_there INTEGER, build TEXT)",
    // `delete(session:)` leaves a session's headless calls, so the counts outlive the session.
    "CREATE TABLE IF NOT EXISTS headless_calls (id INTEGER PRIMARY KEY AUTOINCREMENT, t INTEGER NOT NULL, kind TEXT NOT NULL, session TEXT, model TEXT, input INTEGER, output INTEGER, cache_read INTEGER, cache_write INTEGER, error TEXT)",
    "CREATE INDEX IF NOT EXISTS headless_calls_t ON headless_calls (t)",
    // `delete(session:)` leaves the four token tables, so the totals outlive the session, and sbd can still read what
    // the session's transcripts gained before the removal.
    "CREATE TABLE IF NOT EXISTS token_transcripts (path TEXT PRIMARY KEY, session TEXT NOT NULL)",
    "CREATE INDEX IF NOT EXISTS token_transcripts_session ON token_transcripts (session)",
    "CREATE TABLE IF NOT EXISTS token_files (path TEXT PRIMARY KEY, bytes INTEGER NOT NULL)",
    "CREATE TABLE IF NOT EXISTS token_requests (key TEXT PRIMARY KEY, session TEXT NOT NULL, t INTEGER NOT NULL, model TEXT NOT NULL, subagent INTEGER NOT NULL, advisor INTEGER NOT NULL, input INTEGER NOT NULL, output INTEGER NOT NULL, cache_read INTEGER NOT NULL, cache_write INTEGER NOT NULL) WITHOUT ROWID",
    "CREATE INDEX IF NOT EXISTS token_requests_t ON token_requests (t)",
    "CREATE INDEX IF NOT EXISTS token_requests_session ON token_requests (session, t, input, output, cache_read, cache_write)",
    "CREATE TABLE IF NOT EXISTS token_sessions (id TEXT PRIMARY KEY, json TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS resolved_todos (id INTEGER PRIMARY KEY, session TEXT, name TEXT, repo TEXT, branch TEXT, pr INTEGER, note TEXT, text TEXT, by TEXT, added INTEGER, resolved INTEGER, how TEXT)",
    "CREATE TABLE IF NOT EXISTS host_events (id TEXT PRIMARY KEY, host TEXT, session TEXT)",
    "CREATE TABLE IF NOT EXISTS removed_host_sessions (id TEXT NOT NULL, host TEXT NOT NULL, PRIMARY KEY (id, host))",
    "CREATE TABLE IF NOT EXISTS removal_notices (id INTEGER PRIMARY KEY, session TEXT NOT NULL, name TEXT NOT NULL, message TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS removed_sessions (id TEXT PRIMARY KEY, name TEXT NOT NULL, removed INTEGER NOT NULL)",
    // The links of Self-driving, under the names that an older sbd reads. `item_links` holds every other source's.
    "CREATE TABLE IF NOT EXISTS selfdriving_claims (report TEXT PRIMARY KEY, json TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS item_links (source TEXT NOT NULL, item TEXT NOT NULL, json TEXT NOT NULL, PRIMARY KEY (source, item))",
    // A row with a null json is a record that the user deleted. Its project_name is null too.
    "CREATE TABLE IF NOT EXISTS session_records (id TEXT PRIMARY KEY, project TEXT, project_name TEXT, removed INTEGER NOT NULL, json TEXT)",
    // `delete(session:)` leaves a session's start, so the You panel's counts outlive the session.
    "CREATE TABLE IF NOT EXISTS session_starts (id TEXT PRIMARY KEY, t INTEGER NOT NULL, kind TEXT NOT NULL)",
    "CREATE INDEX IF NOT EXISTS session_starts_t ON session_starts (t)",
  ]

  deinit { sqlite3_close(db) }

  /// Moves into `projects` the rows that builds from before the rename wrote to `groups`, and removes
  /// `groups`. When both tables hold an id with different json, the `projects` row stays. `groups` is dropped
  /// only when `projects` then holds each of its rows unchanged. Otherwise it is renamed to
  /// `groups_backup_<ms>`. A failure rolls the whole move back and throws.
  private func migrateGroupsTable() throws {
    // The check before the transaction spares every later open a write lock.
    guard try groupTables().contains("groups") else { return }
    try transaction {
      // A second Store may have moved the rows while this one waited for the lock.
      let tables = try groupTables()
      guard tables.contains("groups") else { return }
      guard tables.contains("projects") else { return try exec("ALTER TABLE groups RENAME TO projects") }
      try exec("INSERT OR IGNORE INTO projects (id, json) SELECT id, json FROM groups WHERE id IS NOT NULL")
      // A row with a NULL id stays out of projects, because a delete by id can't remove it. INSERT OR IGNORE also
      // skips a row that breaks a NOT NULL constraint. The query compares every groups row, so the backup keeps both.
      // COLLATE BINARY overrides a NOCASE that an old json column may declare.
      let missing = try query(
        "SELECT g.id FROM groups g LEFT JOIN projects p ON p.id = g.id WHERE p.id IS NULL OR g.json IS NOT p.json COLLATE BINARY ORDER BY g.id",
        []
      ) { $0.optionalText(0) ?? "NULL" }
      if missing.isEmpty { return try exec("DROP TABLE groups") }
      let backup = "groups_backup_\(nowMs())"
      try exec("ALTER TABLE groups RENAME TO \(backup)")
      logLine("projects lacks the groups rows of \(missing.joined(separator: ", ")) as they were; \(backup) keeps them")
    }
  }

  /// Adds the column to a database from before sbd had it.
  private func addColumn(_ column: String, _ type: String, to table: String) throws {
    func missing() throws -> Bool {
      try query("SELECT 1 FROM pragma_table_info('\(table)') WHERE name = '\(column)'", []) { _ in true }.isEmpty
    }
    // The check before the transaction spares every later open a write lock.
    guard try missing() else { return }
    try transaction {
      // A second Store may have added the column while this one waited for the lock.
      if try missing() { try exec("ALTER TABLE \(table) ADD COLUMN \(column) \(type)") }
    }
  }

  private func groupTables() throws -> Set<String> {
    Set(
      // SQLite resolves `groups` to a table declared in any case, such as `Groups`.
      try query(
        "SELECT lower(name) FROM sqlite_master WHERE type = 'table' AND lower(name) IN ('groups', 'projects')", []
      ) {
        $0.text(0)
      })
  }

  public func save(_ session: Session) throws {
    try run("INSERT OR REPLACE INTO sessions (id, json) VALUES (?, ?)", [session.id, try JSONCoding.encode(session)])
  }

  /// Deletes the session's record, events, and snapshot, records the resolved
  /// to-dos, and records the session's `name` and the time in
  /// `removed_sessions`, in one transaction. A failure leaves all of it as it
  /// was. For a session on `host`, the same transaction records it in
  /// `removed_host_sessions`. The same transaction saves `group` when the
  /// removal has one, and saves `record` when it has one. It refuses, and
  /// changes nothing, when the stored session has an open to-do that
  /// `removal.todos` does not resolve.
  public func delete(session removal: SessionRemoval) throws {
    try transaction { try deleteRows(removal) }
  }

  /// Throws when `delete(session:)` refuses an open to-do or hits an abort or
  /// a constraint, a read-only connection, or a write lock held past the busy
  /// timeout. It runs the same statements in a transaction that it rolls back.
  /// It does not see a failure that only the commit causes.
  public func checkDeletable(session removal: SessionRemoval) throws {
    try exec("BEGIN IMMEDIATE")
    defer { try? exec("ROLLBACK") }
    try deleteRows(removal)
  }

  private func deleteRows(_ removal: SessionRemoval) throws {
    try refuseUnresolvedTodos(removal)
    if let group = removal.group { try save(group: group) }
    if let link = removal.link { try save(link: link) }
    if let record = removal.record { try save(record: record) }
    for todo in removal.todos { try insert(todo) }
    if let tokens = removal.tokens {
      // The event log names the transcripts, so this runs before the delete of the events.
      if removal.readsTranscripts {
        try insert(transcripts: unrecordedTranscripts(session: removal.id), session: removal.id)
      }
      try run(
        "INSERT OR REPLACE INTO token_sessions (id, json) VALUES (?, ?)", [removal.id, try JSONCoding.encode(tokens)])
    }
    try run("DELETE FROM sessions WHERE id = ?", [removal.id])
    try run("DELETE FROM events WHERE session = ?", [removal.id])
    try run("DELETE FROM snapshots WHERE session = ?", [removal.id])
    try run(
      "INSERT OR REPLACE INTO removed_sessions (id, name, removed) VALUES (?, ?, ?)",
      [removal.id, removal.name, nowMs()])
    if let host = removal.host { try recordRemovedHostSession(removal.id, host: host) }
  }

  /// It reads the session's row inside the caller's transaction. No write can
  /// land between the check and the delete. A row that does not decode throws.
  private func refuseUnresolvedTodos(_ removal: SessionRemoval) throws {
    let rows: [Session] = try jsonRows("SELECT json FROM sessions WHERE id = ?", [removal.id])
    let resolved = Set(removal.todos.map(\.note))
    let unresolved = rows.flatMap { $0.unresolvedTodos(resolving: resolved) }
    guard unresolved.isEmpty else {
      throw APIError(
        "\(removal.id) has an open to-do that the delete does not resolve: \(unresolved.map(\.id).joined(separator: ", "))."
      )
    }
  }

  /// The sessions that sbd removed, newest first. A second removal of an id replaces its row.
  public func removedSessions() throws -> [RemovedSession] {
    // REPLACE gives the row a new rowid, so the rowid orders removals within one millisecond.
    try query("SELECT id, name, removed FROM removed_sessions ORDER BY removed DESC, rowid DESC", []) {
      RemovedSession(id: $0.text(0), name: $0.text(1), removed: $0.int(2))
    }
  }

  /// Saves the record under its session's id. It replaces the row that the id has.
  private func save(record: SessionRecord) throws { try insert(record, "INSERT OR REPLACE") }

  private func insert(_ record: SessionRecord, _ verb: String) throws {
    let row = try SessionRecordRow(record)
    try run(
      "\(verb) INTO session_records (id, project, project_name, removed, json) VALUES (?, ?, ?, ?, ?)",
      [row.id, row.project as Any, row.projectName as Any, row.removed, row.json])
  }

  /// The rows of the closing records of `project`, or of no project for nil, newest first. It leaves out the records
  /// that the user deleted.
  public func recordRows(project: String?) throws -> [SessionRecordRow] {
    try recordRows("project IS ? ORDER BY removed DESC, rowid DESC", project as Any)
  }

  /// The row of the session's closing record, or nil without one and for one that the user deleted.
  public func recordRow(session id: String) throws -> SessionRecordRow? {
    try recordRows("id = ?", id).first
  }

  private func recordRows(_ condition: String, _ value: Any) throws -> [SessionRecordRow] {
    try query(
      "SELECT id, project, project_name, removed, json FROM session_records WHERE json IS NOT NULL AND \(condition)",
      [value]
    ) {
      SessionRecordRow(
        id: $0.text(0), project: $0.optionalText(1), projectName: $0.optionalText(2), removed: $0.int(3),
        json: $0.text(4))
    }
  }

  /// Deletes the text of the session's closing record and keeps its row, so `add(backfilled:)` never restores it and
  /// `recordedProjects` still counts its project. It returns false when the session has no record to delete.
  public func forgetRecord(session id: String) throws -> Bool {
    try run(
      "UPDATE session_records SET json = NULL, project_name = NULL WHERE id = ? AND json IS NOT NULL", [id])
    return sqlite3_changes(db) > 0
  }

  /// Adds each record whose session has no row, in one transaction, and returns how many it added.
  public func add(backfilled records: [SessionRecord]) throws -> Int {
    try transaction {
      try records.reduce(0) { added, record in
        try insert(record, "INSERT OR IGNORE")
        return added + Int(sqlite3_changes(db))
      }
    }
  }

  /// The sessions that have a row in `session_records`, the ones whose record the user deleted included.
  public func recordedSessions() throws -> Set<String> {
    Set(try query("SELECT id FROM session_records", []) { $0.text(0) })
  }

  /// The id of each project that has a closing record, with each name that its records carry.
  public func recordedProjectNames() throws -> [(id: String, name: String)] {
    try query(
      "SELECT DISTINCT project, project_name FROM session_records WHERE project IS NOT NULL AND project_name IS NOT NULL ORDER BY project",
      []
    ) { ($0.text(0), $0.text(1)) }
  }

  /// The ids of the projects that have a closing record, and of the ones whose records the user deleted.
  public func recordedProjects() throws -> Set<String> {
    Set(
      try query("SELECT DISTINCT project FROM session_records WHERE project IS NOT NULL", []) { $0.text(0) })
  }

  /// Moves the closing records of the project `old` to `group`. A record that the user deleted gets no name.
  public func moveRecords(from old: String, to group: SessionGroup) throws {
    try run(
      "UPDATE session_records SET project = ?, project_name = CASE WHEN json IS NULL THEN NULL ELSE ? END WHERE project = ?",
      [group.id, group.name, old])
  }

  /// Saves the session and records the resolved to-do, in one transaction.
  public func save(_ session: Session, resolving todo: ResolvedTodo) throws {
    try transaction {
      try insert(todo)
      try save(session)
    }
  }

  private func insert(_ todo: ResolvedTodo) throws {
    try run(
      "INSERT INTO resolved_todos (session, name, repo, branch, pr, note, text, by, added, resolved, how) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
      [
        todo.session, todo.name, todo.repo as Any, todo.branch as Any, todo.pr as Any, todo.note, todo.text,
        todo.by.rawValue, todo.added, todo.resolved, todo.how,
      ])
  }

  /// The resolved to-dos, newest first.
  public func resolvedTodos(limit: Int) throws -> [ResolvedTodo] {
    try resolvedTodos("ORDER BY id DESC LIMIT ?", limit)
  }

  /// The resolved to-dos of the session, newest first.
  public func resolvedTodos(session id: String) throws -> [ResolvedTodo] {
    try resolvedTodos("WHERE session = ? ORDER BY id DESC", id)
  }

  private func resolvedTodos(_ rows: String, _ value: Any) throws -> [ResolvedTodo] {
    try query(
      "SELECT id, session, name, repo, branch, pr, note, text, by, added, resolved, how FROM resolved_todos \(rows)",
      [value]
    ) { row in
      ResolvedTodo(
        id: row.int(0), session: row.text(1), name: row.text(2), repo: row.optionalText(3),
        branch: row.optionalText(4), pr: row.optionalInt(5), note: row.text(6), text: row.text(7),
        by: Author(rawValue: row.text(8)) ?? .you, added: row.int(9), resolved: row.int(10), how: row.text(11))
    }
  }

  @discardableResult
  public func addRemovalNotice(
    session: String, name: String, message: String, savedFiles: Bool = false
  ) throws -> RemovalNotice {
    try run(
      "INSERT INTO removal_notices (session, name, message, saved_files) VALUES (?, ?, ?, ?)",
      [session, name, message, savedFiles ? 1 : 0])
    return RemovalNotice(
      id: sqlite3_last_insert_rowid(db), session: session, name: name, message: message,
      savedFiles: savedFiles ? true : nil)
  }

  /// The removal notices, oldest first.
  public func removalNotices() throws -> [RemovalNotice] {
    try query("SELECT id, session, name, message, saved_files FROM removal_notices ORDER BY id", []) { row in
      RemovalNotice(
        id: row.int(0), session: row.text(1), name: row.text(2), message: row.text(3),
        savedFiles: row.optionalInt(4) == 1 ? true : nil)
    }
  }

  public func deleteRemovalNotice(id: Int64) throws {
    try run("DELETE FROM removal_notices WHERE id = ?", [id])
  }

  /// Saves the link under its source and its item's id. It replaces the item's earlier record.
  public func save(link: ItemLink) throws {
    guard link.source == SelfDriving.sourceId else {
      return try run(
        "INSERT OR REPLACE INTO item_links (source, item, json) VALUES (?, ?, ?)",
        [link.source, link.itemId, try JSONCoding.encode(link)])
    }
    let claim = try SelfDrivingClaim(link)
    try run(
      "INSERT OR REPLACE INTO selfdriving_claims (report, json) VALUES (?, ?)",
      [claim.reportId, try JSONCoding.encode(claim)])
  }

  /// The source's links, by item id.
  public func links(source: String) throws -> [ItemLink] {
    guard source == SelfDriving.sourceId else { return try linkRows("WHERE source = ? ORDER BY item", [source]) }
    return try claimRows("ORDER BY report")
  }

  public func link(source: String, item: String) throws -> ItemLink? {
    guard source == SelfDriving.sourceId else {
      return try linkRows("WHERE source = ? AND item = ?", [source, item]).first
    }
    return try claimRows("WHERE report = ?", [item]).first
  }

  /// The link that the session works under, whatever its source.
  public func link(session: String) throws -> ItemLink? {
    let clause = "WHERE json_extract(json, '$.session') = ? LIMIT 1"
    return try claimRows(clause, [session]).first ?? linkRows(clause, [session]).first
  }

  public func deleteLink(source: String, item: String) throws {
    guard source == SelfDriving.sourceId else {
      return try run("DELETE FROM item_links WHERE source = ? AND item = ?", [source, item])
    }
    try run("DELETE FROM selfdriving_claims WHERE report = ?", [item])
  }

  /// Deletes every link of a source other than Self-driving, and returns how many there were.
  public func deleteLinks(source: String) throws -> Int {
    try query("DELETE FROM item_links WHERE source = ? RETURNING item", [source]) { $0.text(0) }.count
  }

  /// The sources other than Self-driving that have a link.
  public func linkSources() throws -> [String] {
    try query("SELECT DISTINCT source FROM item_links ORDER BY source", []) { $0.text(0) }
  }

  private func claimRows(_ clause: String, _ args: [String] = []) throws -> [ItemLink] {
    let claims: [SelfDrivingClaim] = try jsonRows("SELECT json FROM selfdriving_claims \(clause)", args)
    return claims.map { ItemLink($0) }
  }

  private func linkRows(_ clause: String, _ args: [String]) throws -> [ItemLink] {
    try jsonRows("SELECT json FROM item_links \(clause)", args)
  }

  /// The snapshot that `Snapshots` saved for the session, as JSON text.
  public func snapshot(session id: String) throws -> String? {
    try query("SELECT json FROM snapshots WHERE session = ?", [id]) { $0.text(0) }.first
  }

  public func save(snapshot json: String, session id: String) throws {
    // A saver that finishes after the session's removal must not leave a row.
    try run(
      "INSERT OR REPLACE INTO snapshots (session, json) SELECT ?, ? WHERE EXISTS (SELECT 1 FROM sessions WHERE id = ?)",
      [id, json, id])
  }

  /// Removes the snapshots of sessions that no longer exist.
  public func pruneSnapshots() throws {
    try exec("DELETE FROM snapshots WHERE session NOT IN (SELECT id FROM sessions)")
  }

  public func hasEvent(_ id: Int64, session: String) throws -> Bool {
    !(try query("SELECT 1 FROM events WHERE id = ? AND session = ?", [id, session]) { $0.int(0) }).isEmpty
  }

  public func sessions() throws -> [Session] {
    try jsonRows("SELECT json FROM sessions ORDER BY id")
  }

  public func save(group: SessionGroup) throws {
    try run("INSERT OR REPLACE INTO projects (id, json) VALUES (?, ?)", [group.id, try JSONCoding.encode(group)])
  }

  public func delete(group id: String) throws {
    try run("DELETE FROM projects WHERE id = ?", [id])
  }

  public func groups() throws -> [SessionGroup] {
    try jsonRows("SELECT json FROM projects ORDER BY id")
  }

  public func save(plan: PlanDocument) throws {
    try run("INSERT OR REPLACE INTO plans (id, json) VALUES (?, ?)", [plan.id, try JSONCoding.encode(plan)])
  }

  public func delete(plan id: String) throws {
    try run("DELETE FROM plans WHERE id = ?", [id])
  }

  public func plans() throws -> [PlanDocument] {
    try jsonRows("SELECT json FROM plans ORDER BY id")
  }

  /// The stored Slack threads by key. It skips and logs a row that fails to decode. That thread's next read then
  /// reads the whole thread.
  public func slackThreads() throws -> [String: SlackThread] {
    let rows = try query("SELECT key, json FROM slack_threads", []) { row in (row.text(0), row.text(1)) }
    var threads: [String: SlackThread] = [:]
    for (key, json) in rows {
      do { threads[key] = try JSONCoding.decode(SlackThread.self, from: json) } catch {
        logLine("skipping the stored Slack thread \(key): \(error)")
      }
    }
    return threads
  }

  /// Saves the threads and deletes the keys in one transaction.
  public func save(slackThreads: [String: SlackThread], deleting: [String]) throws {
    try transaction {
      for (key, thread) in slackThreads {
        try run("INSERT OR REPLACE INTO slack_threads (key, json) VALUES (?, ?)", [key, try JSONCoding.encode(thread)])
      }
      for key in deleting { try run("DELETE FROM slack_threads WHERE key = ?", [key]) }
    }
  }

  public func decline(suggestion id: String) throws {
    try run("INSERT OR IGNORE INTO declined_suggestions (id) VALUES (?)", [id])
  }

  /// Deletes the rows in one statement, so it needs no transaction of its own.
  public func removeDeclined(_ ids: Set<String>) throws {
    guard !ids.isEmpty else { return }
    let marks = Array(repeating: "?", count: ids.count).joined(separator: ", ")
    try run("DELETE FROM declined_suggestions WHERE id IN (\(marks))", Array(ids))
  }

  /// The ids of the group suggestions and the plan row suggestions that the
  /// user declined. A group suggestion's id starts with its kind, such as
  /// `merge:`. A plan row's id starts with its plan's id.
  public func declinedSuggestions() throws -> Set<String> {
    Set(try query("SELECT id FROM declined_suggestions", []) { $0.text(0) })
  }

  /// Saves the Claude sessions that sbd offers to import, in one transaction.
  public func save(claudeSessions: [ClaudeSession]) throws {
    try exec("BEGIN")
    do {
      for s in claudeSessions {
        try run("INSERT OR REPLACE INTO claude_sessions (id, json) VALUES (?, ?)", [s.id, try JSONCoding.encode(s)])
      }
      try exec("COMMIT")
    } catch {
      try? exec("ROLLBACK")
      throw error
    }
  }

  public func claudeSessions() throws -> [ClaudeSession] {
    try jsonRows("SELECT json FROM claude_sessions ORDER BY id")
  }

  public func delete(claudeSession id: String) throws {
    try run("DELETE FROM claude_sessions WHERE id = ?", [id])
  }

  @discardableResult
  public func append(_ event: Event) throws -> Event {
    try run(
      "INSERT INTO events (session, t, kind, data) VALUES (?, ?, ?, ?)",
      [event.session, event.t, event.kind, event.data.text])
    var stored = event
    stored.id = sqlite3_last_insert_rowid(db)
    return stored
  }

  /// Appends a hook event that a host's shim made, and records its id for the host, in one transaction. It
  /// returns nil, and stores nothing, when the id is already recorded, whatever host or session recorded it. Every
  /// `host` of the host-event tables is a site's `SiteKey.folder`: a host's name, or `<host>/<session>` for a box.
  public func append(_ event: Event, hostEvent id: HostEventID, host: String) throws -> Event? {
    try transaction {
      guard try !hasHostEvent(id) else { return nil }
      try run("INSERT INTO host_events (id, host, session) VALUES (?, ?, ?)", [id.text, host, event.session])
      return try append(event)
    }
  }

  public func hasHostEvent(_ id: HostEventID) throws -> Bool {
    !(try query("SELECT 1 FROM host_events WHERE id = ?", [id.text]) { $0.int(0) }).isEmpty
  }

  /// Whether the id is recorded for exactly this host and this session. The spool cut asks this, so a line
  /// that carries an id recorded for another host or another session is not one that sbd recorded.
  public func hasHostEvent(_ id: HostEventID, host: String, session: String) throws -> Bool {
    !(try query(
      "SELECT 1 FROM host_events WHERE id = ? AND host = ? AND session = ?", [id.text, host, session]
    ) { $0.int(0) }).isEmpty
  }

  /// Records that sbd removed the session `id` of `host`, so the spool cut may remove its leftover lines.
  public func recordRemovedHostSession(_ id: String, host: String) throws {
    try run("INSERT OR IGNORE INTO removed_host_sessions (id, host) VALUES (?, ?)", [id, host])
  }

  /// Whether sbd removed the session `id` of `host`.
  public func isRemovedHostSession(_ id: String, host: String) throws -> Bool {
    !(try query("SELECT 1 FROM removed_host_sessions WHERE id = ? AND host = ?", [id, host]) { $0.int(0) }).isEmpty
  }

  /// Deletes the recorded ids and the removed sessions of `host`, in one transaction. sbd calls it once nothing
  /// reads the site's spool again.
  public func forgetHostSite(_ host: String) throws {
    try transaction {
      try run("DELETE FROM host_events WHERE host = ?", [host])
      try run("DELETE FROM removed_host_sessions WHERE host = ?", [host])
    }
  }

  /// How far behind a host's newest id a recorded id is kept. It is far past the longest time an event can be
  /// in flight after its spool line is cut.
  public static let hostEventKeepNs: UInt64 = 24 * 3_600 * 1_000_000_000

  /// Removes the host's recorded ids whose clock is more than `hostEventKeepNs` behind the host's newest id.
  /// It also keeps every id whose clock is within that time of `nowNs`, so one id with a clock far ahead
  /// removes nothing that is recent. It removes no id at or above `floor`, the lowest recorded id whose line may
  /// still be in the host's spool: a line that stays in the spool is read again on each reconnect, and only its
  /// recorded id stops sbd from recording it twice.
  public func pruneHostEvents(host: String, nowNs: UInt64, keeping floor: HostEventID? = nil) throws {
    let newest = try query("SELECT id FROM host_events WHERE host = ? ORDER BY id DESC LIMIT 1", [host]) {
      HostEventID($0.text(0))?.ns
    }.first
    guard let newest = newest ?? nil else { return }
    let end = min(newest, nowNs)
    guard end > Store.hostEventKeepNs else { return }
    // Ids start with their clock as 20 digits, so ids below this text are the ids with an earlier clock.
    let cutoff = String(format: "%020llu", end - Store.hostEventKeepNs)
    try run("DELETE FROM host_events WHERE host = ? AND id < ?", [host, floor.map { min($0.text, cutoff) } ?? cutoff])
  }

  /// The time of the session's last event, or nil for a session with none.
  public func lastEventTime(session: String) throws -> Int64? {
    try query("SELECT t FROM events WHERE session = ? ORDER BY id DESC LIMIT 1", [session]) { $0.int(0) }.first
  }

  /// Events with an id above `since`, oldest first, for one session or for
  /// all. It returns at most `limit` events: the oldest ones, or with
  /// `newest`, the newest ones.
  /// `sessions` limits the events to those sessions. `session` limits them to one. `kinds` limits them to those kinds.
  /// An empty `sessions` or `kinds` matches no events.
  public func events(
    since: Int64 = 0, session: String? = nil, sessions: [String]? = nil, kinds: [String]? = nil, limit: Int = Int.max,
    newest: Bool = false
  ) throws -> [Event] {
    let ids = sessions ?? session.map { [$0] }
    if ids?.isEmpty == true || kinds?.isEmpty == true { return [] }
    func among(_ column: String, _ values: [String]) -> String {
      " AND \(column) IN (\(Array(repeating: "?", count: values.count).joined(separator: ",")))"
    }
    var filter = ids.map { among("session", $0) } ?? ""
    var args: [Any] = [since]
    args += ids ?? []
    if let kinds {
      filter += among("kind", kinds)
      args += kinds
    }
    args.append(limit)
    let order = newest ? "DESC" : "ASC"
    let rows = try query(
      "\(Store.eventColumns) WHERE id > ?\(filter) ORDER BY id \(order) LIMIT ?", args, Store.event)
    return newest ? rows.reversed() : rows
  }

  private static let eventColumns = "SELECT id, session, t, kind, data FROM events"

  private static func event(_ row: Row) -> Event {
    Event(
      id: row.int(0), session: row.text(1), t: row.int(2), kind: row.text(3), data: JSON.parse(row.text(4)) ?? .null)
  }

  public func event(id: Int64) throws -> Event? {
    try query("\(Store.eventColumns) WHERE id = ?", [id], Store.event).first
  }

  /// The event of `kind`, such as `send_decided`, that closed the session's card with this id.
  public func decision(card: Int64, session: String, kind: String) throws -> Event? {
    try query(
      "\(Store.eventColumns) WHERE session = ? AND id > ? AND kind = ? AND json_extract(data, '$.card') = ? LIMIT 1",
      [session, card, kind, card], Store.event
    ).first
  }

  /// Whether the user denied a start on this Mac that one of the sessions asked for, or let it expire, after `since`.
  /// The kind is a literal, because SQLite doesn't use the partial index for a bound one.
  public func refusedLocalStart(sessions: [String], since: Int64) throws -> Bool {
    guard !sessions.isEmpty else { return false }
    let marks = Array(repeating: "?", count: sessions.count).joined(separator: ",")
    let found = try query(
      "SELECT 1 FROM events WHERE kind = 'local_start_decided' AND session IN (\(marks)) AND t > ? AND json_extract(data, '$.decision') IN ('denied', 'expired') LIMIT 1",
      sessions as [Any] + [since]
    ) { _ in true }
    return !found.isEmpty
  }

  /// The operator report on the session that the action of the wait with this id recorded, or nil.
  public func operatorReport(wait: String, session: String) throws -> Event? {
    try query(
      "\(Store.eventColumns) WHERE session = ? AND kind = ? AND json_extract(data, '$.wait') = ? LIMIT 1",
      [session, OperatorReport.event, wait], Store.event
    ).first
  }

  /// Records that an import read this line of Followups.md. Removing the
  /// follow-up keeps the row, so a later import still skips the line.
  public func recordImport(_ line: String) throws {
    try run("INSERT OR IGNORE INTO followup_imports (line) VALUES (?)", [line])
  }

  public func importedLines() throws -> Set<String> {
    Set(try query("SELECT line FROM followup_imports", []) { $0.text(0) })
  }

  /// Records that the repository whose main checkout is at `path` was used at `used`. An earlier time
  /// than the stored one changes nothing.
  public func remember(repo path: String, used: Int64) throws {
    try run(
      "INSERT INTO known_repos (path, used) VALUES (?, ?) ON CONFLICT(path) DO UPDATE SET used = max(used, excluded.used)",
      [path, used])
  }

  public func knownRepos() throws -> [(path: String, used: Int64)] {
    try query("SELECT path, used FROM known_repos", []) { ($0.text(0), $0.int(1)) }
  }

  // MARK: Headless calls

  @discardableResult
  public func append(headlessCall call: HeadlessCall) throws -> HeadlessCall {
    try run(
      "INSERT INTO headless_calls (t, kind, session, model, input, output, cache_read, cache_write, error) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
      [
        call.t, call.kind, call.session as Any, call.model as Any, call.usage?.input as Any, call.usage?.output as Any,
        call.usage?.cacheRead as Any, call.usage?.cacheWrite as Any, call.error as Any,
      ])
    var stored = call
    stored.id = sqlite3_last_insert_rowid(db)
    return stored
  }

  /// The headless calls at or after `since`, oldest first.
  public func headlessCalls(since: Int64 = 0) throws -> [HeadlessCall] {
    try query(
      "SELECT id, t, kind, session, model, input, output, cache_read, cache_write, error FROM headless_calls WHERE t >= ? ORDER BY id",
      [since]
    ) { row in
      HeadlessCall(
        id: row.int(0), t: row.int(1), kind: row.text(2), session: row.optionalText(3), model: row.optionalText(4),
        usage: row.optionalInt(5).map {
          TokenCounts(
            input: $0, output: row.optionalInt(6) ?? 0, cacheRead: row.optionalInt(7) ?? 0,
            cacheWrite: row.optionalInt(8) ?? 0)
        }, error: row.optionalText(9))
    }
  }

  // MARK: Session tokens

  /// Records the transcripts that the session's SessionStart events name, unless the session already has one. With
  /// `path`, it then records that transcript as the session's, even when another session had it.
  public func recordTranscripts(session: String, path: String? = nil) throws {
    // The end of each turn names a path again, so this check spares it a write lock.
    if let path,
      try !query(
        "SELECT 1 FROM token_transcripts WHERE path = ? AND session = ?", [path, session], { _ in true }
      ).isEmpty
    {
      return
    }
    // The scan of a long event log can outlast the busy timeout of another connection, so it runs before the
    // transaction takes the write lock.
    let paths = try unrecordedTranscripts(session: session)
    guard path != nil || !paths.isEmpty else { return }
    try transaction {
      try insert(transcripts: paths, session: session)
      guard let path else { return }
      try run(
        "INSERT INTO token_transcripts (path, session) VALUES (?, ?) ON CONFLICT(path) DO UPDATE SET session = excluded.session",
        [path, session])
    }
  }

  /// The transcripts that the session's SessionStart events name, in order, or none when the session already has a
  /// recorded transcript.
  private func unrecordedTranscripts(session: String) throws -> [String] {
    let known = try query("SELECT 1 FROM token_transcripts WHERE session = ? LIMIT 1", [session]) { _ in true }
    guard known.isEmpty else { return [] }
    return try query(
      "SELECT json_extract(data, '$.transcript_path') AS path FROM events WHERE session = ? AND kind = 'SessionStart' AND path IS NOT NULL GROUP BY path ORDER BY min(id)",
      [session]
    ) { $0.text(0) }
  }

  private func insert(transcripts: [String], session: String) throws {
    for path in transcripts {
      try run("INSERT OR IGNORE INTO token_transcripts (path, session) VALUES (?, ?)", [path, session])
    }
  }

  /// The recorded transcripts in the order that sbd recorded them, for one session or for all.
  public func transcripts(session: String? = nil) throws -> [(path: String, session: String)] {
    try query(
      "SELECT path, session FROM token_transcripts\(session == nil ? "" : " WHERE session = ?") ORDER BY rowid",
      session.map { [$0] } ?? []
    ) { ($0.text(0), $0.text(1)) }
  }

  /// How many bytes of the transcript file sbd has read.
  public func tokenBytes(_ path: String) throws -> UInt64 {
    try query("SELECT bytes FROM token_files WHERE path = ?", [path]) { UInt64($0.int(0)) }.first ?? 0
  }

  /// Saves the requests that the file's bytes up to `bytes` hold, in one transaction, so a crash reads them again or
  /// not at all. A request that another line, file, or session already recorded keeps its owner and its time. It takes
  /// the counts of the line with more output tokens.
  public func save(tokenRequests: [TokenRequest], session: String, path: String, bytes: UInt64) throws {
    try transaction {
      for r in tokenRequests {
        try run(
          "INSERT INTO token_requests (key, session, t, model, subagent, advisor, input, output, cache_read, cache_write) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(key) DO UPDATE SET input = excluded.input, output = excluded.output, cache_read = excluded.cache_read, cache_write = excluded.cache_write WHERE excluded.output > output",
          [
            r.key, session, r.t, r.model, r.subagent ? 1 : 0, r.advisor ? 1 : 0, r.usage.input, r.usage.output,
            r.usage.cacheRead, r.usage.cacheWrite,
          ])
      }
      try run("INSERT OR REPLACE INTO token_files (path, bytes) VALUES (?, ?)", [path, Int64(bytes)])
    }
  }

  /// The sums of the requests at or after `since`, by session, and then by local day, model, and kind of caller.
  public func tokenRows(since: Int64 = 0) throws -> [String: [TokenRow]] {
    let rows = try query(
      "SELECT session, strftime('%Y-%m-%d', t / 1000, 'unixepoch', 'localtime') AS day, model, subagent, advisor, \(Self.tokenSums) FROM token_requests WHERE t >= ? GROUP BY session, day, model, subagent, advisor ORDER BY session, day, model, subagent, advisor",
      [since]
    ) { row in
      let total = Self.tokenTotal(row, from: 5)
      return (
        row.text(0),
        TokenRow(
          day: row.text(1), model: row.text(2), subagent: row.int(3) != 0, advisor: row.int(4) != 0,
          requests: total.requests, usage: total.usage)
      )
    }
    return Dictionary(grouping: rows, by: \.0).mapValues { $0.map(\.1) }
  }

  /// The session's total over its requests from `from` through `through`, both included.
  public func tokenTotal(session: String, from: Int64, through: Int64) throws -> TokenTotal {
    try query(
      "SELECT \(Self.tokenSums) FROM token_requests WHERE session = ? AND t BETWEEN ? AND ?", [session, from, through]
    ) { Self.tokenTotal($0, from: 0) }.first ?? TokenTotal()
  }

  /// Without rows, each sum is null, which `Row.int` reads as 0.
  private static let tokenSums = "count(*), sum(input), sum(output), sum(cache_read), sum(cache_write)"

  private static func tokenTotal(_ row: Row, from i: Int32) -> TokenTotal {
    TokenTotal(
      requests: Int(row.int(i)),
      usage: TokenCounts(
        input: Int(row.int(i + 1)), output: Int(row.int(i + 2)), cacheRead: Int(row.int(i + 3)),
        cacheWrite: Int(row.int(i + 4))))
  }

  /// What sbd keeps about the removed sessions, by session id.
  public func removedTokenSessions() throws -> [String: TokenSession] {
    let rows: [TokenSession] = try jsonRows("SELECT json FROM token_sessions")
    return Dictionary(uniqueKeysWithValues: rows.map { ($0.session, $0) })
  }

  // MARK: Activity log

  @discardableResult
  public func append(activity: ActivityEvent) throws -> ActivityEvent {
    try run(
      "INSERT INTO activity (t, kind, session, data, build) VALUES (?, ?, ?, ?, ?)",
      [activity.t, activity.kind, activity.session as Any, activity.data.text, activity.build as Any])
    var stored = activity
    stored.id = sqlite3_last_insert_rowid(db)
    return stored
  }

  /// The activity rows at or after `since`, oldest first.
  public func activity(since: Int64 = 0) throws -> [ActivityEvent] {
    try query("SELECT id, t, kind, session, data, build FROM activity WHERE t >= ? ORDER BY id", [since]) { row in
      ActivityEvent(
        id: row.int(0), t: row.int(1), kind: row.text(2), session: row.optionalText(3),
        data: JSON.parse(row.text(4)) ?? .null, build: row.optionalText(5))
    }
  }

  /// The number of activity rows and the time of the oldest one.
  public func activitySummary() throws -> (count: Int, oldest: Int64?) {
    try query("SELECT count(*), min(t) FROM activity", []) { (Int($0.int(0)), $0.optionalInt(1).map(Int64.init)) }
      .first ?? (0, nil)
  }

  /// Where the log starts: sbd deleted every event before `through`, and `screen` is what those events left on the
  /// app's screen. nil while sbd has deleted none.
  func activityCounted() throws -> (through: Int64, screen: Screen)? {
    try query("SELECT through, screen FROM activity_counted", []) { row in
      (row.int(0), (try? JSONCoding.convert(JSON.parse(row.text(1)) ?? .null, to: Screen.self)) ?? Screen())
    }.first
  }

  /// Adds `counts`, which count the events before `through`, and deletes those events. `screen` is what they left
  /// on the app's screen. The caller runs it in the transaction that read the events, so an event is in the log or
  /// in the counts, and never in both or in neither.
  func moveToDaily(_ counts: [DailyCount], before through: Int64, screen: Screen) throws {
    for c in counts {
      // Two counts share a day when the time zone changed between them.
      try run(
        "INSERT INTO activity_daily (day, build, metric, key, count) VALUES (?, ?, ?, ?, ?) ON CONFLICT (day, build, metric, key) DO UPDATE SET count = count + excluded.count",
        [c.day, c.build ?? "", c.metric, c.key, c.count])
    }
    try run(
      "INSERT OR REPLACE INTO activity_counted (id, through, screen) VALUES (1, ?, ?)",
      [through, try JSON(encoding: screen).text])
    try run("DELETE FROM activity WHERE t < ?", [through])
  }

  /// Saves what `InboxItem.join` found for each item.
  func save(joined items: [InboxItem]) throws {
    for i in items {
      try run(
        "UPDATE inbox_items SET shown = ?, place = ?, opened = ?, already_there = ? WHERE id = ?",
        [
          i.shown as Any, i.place?.rawValue as Any, i.opened ? 1 : 0, i.alreadyThere.map { $0 ? 1 : 0 } as Any, i.id,
        ])
    }
  }

  public func activityDaily() throws -> [DailyCount] {
    try query("SELECT day, build, metric, key, count FROM activity_daily ORDER BY day, build, metric, key", []) { row in
      DailyCount(
        day: row.text(0), build: row.text(1).isEmpty ? nil : row.text(1), metric: row.text(2), key: row.text(3),
        count: Int(row.int(4)))
    }
  }

  /// Saves the fields that `InboxTracker` sets. It leaves `shown`, `opened`, and `already_there`, which only
  /// `save(joined:)` writes.
  public func save(inboxItem i: InboxItem) throws {
    try run(
      "INSERT INTO inbox_items (id, session, ref, kind, source, state, entered, resolved, outcome, place, build, opened) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0) ON CONFLICT (id) DO UPDATE SET ref = excluded.ref, kind = excluded.kind, source = excluded.source, state = excluded.state, resolved = excluded.resolved, outcome = excluded.outcome, place = excluded.place, build = excluded.build",
      [
        i.id, i.session, i.ref, i.kind, i.source, i.state, i.entered, i.resolved as Any, i.outcome?.rawValue as Any,
        i.place?.rawValue as Any, i.build as Any,
      ])
  }

  /// The open Inbox items and those that ended at or after `since`, in the order in which sbd made them. The clock
  /// can step back, so `entered` does not give that order. A session's open item is its newest.
  public func inboxItems(since: Int64 = 0) throws -> [InboxItem] {
    try query(
      "SELECT id, session, ref, kind, source, state, entered, shown, resolved, outcome, place, opened, already_there, build FROM inbox_items WHERE resolved IS NULL OR resolved >= ? ORDER BY rowid",
      [since]
    ) { row in
      var i = InboxItem(
        id: row.text(0), session: row.text(1), ref: row.text(2), kind: row.text(3), source: row.text(4),
        state: row.text(5), entered: row.int(6), build: row.optionalText(13))
      i.shown = row.optionalInt(7).map(Int64.init)
      i.resolved = row.optionalInt(8).map(Int64.init)
      i.outcome = row.optionalText(9).flatMap(InboxOutcome.init)
      i.place = row.optionalText(10).flatMap(ActionPlace.init)
      i.opened = row.int(11) != 0
      i.alreadyThere = row.optionalInt(12).map { $0 != 0 }
      return i
    }
  }

  /// Deletes the activity rows, the daily counts, and the Inbox items.
  public func clearActivity() throws {
    try transaction {
      for table in ["activity", "activity_daily", "activity_counted", "inbox_items"] {
        try run("DELETE FROM \(table)", [])
      }
    }
  }

  // MARK: Session starts

  /// Records the first time sbd started claude in the session. A later call for the same session keeps the first time.
  public func recordSessionStart(id: String, t: Int64, kind: SessionKind) throws {
    try run("INSERT OR IGNORE INTO session_starts (id, t, kind) VALUES (?, ?, ?)", [id, t, kind.rawValue])
  }

  /// Records a start for each started session that has none, at the time the session was made. It covers the
  /// sessions that started before sbd recorded starts. A session with an `imported` event started outside
  /// Switchboard, so it never gets a row.
  public func backfillSessionStarts(_ sessions: [Session]) throws {
    try transaction {
      let recorded = Set(try query("SELECT id FROM session_starts", []) { $0.text(0) })
      for s in sessions where s.started && !recorded.contains(s.id) {
        let imported = try query(
          "SELECT 1 FROM events WHERE session = ? AND kind = 'imported' LIMIT 1", [s.id], { _ in true })
        if imported.isEmpty { try recordSessionStart(id: s.id, t: s.created, kind: s.kind) }
      }
    }
  }

  /// The start times of the sessions of `kind` at or after `since`, oldest first.
  public func sessionStarts(since: Int64, kind: SessionKind) throws -> [Int64] {
    try query("SELECT t FROM session_starts WHERE kind = ? AND t >= ? ORDER BY t", [kind.rawValue, since]) { $0.int(0) }
  }

  public func oldestSessionStart(kind: SessionKind) throws -> Int64? {
    try query("SELECT min(t) FROM session_starts WHERE kind = ?", [kind.rawValue]) { $0.optionalInt(0).map(Int64.init) }
      .first ?? nil
  }

  // MARK: SQLite

  struct Row {
    let statement: OpaquePointer?
    func text(_ i: Int32) -> String { String(cString: sqlite3_column_text(statement, i)) }
    func int(_ i: Int32) -> Int64 { sqlite3_column_int64(statement, i) }
    func optionalText(_ i: Int32) -> String? { sqlite3_column_type(statement, i) == SQLITE_NULL ? nil : text(i) }
    func optionalInt(_ i: Int32) -> Int? { sqlite3_column_type(statement, i) == SQLITE_NULL ? nil : Int(int(i)) }
  }

  /// Runs `body` in one transaction, so that a crash keeps all of its
  /// writes or none. It rolls them back and throws when `body` throws or the
  /// commit fails. It throws before `body` runs when the transaction can't
  /// start.
  public func transaction<T>(_ body: () throws -> T) throws -> T {
    try exec("BEGIN IMMEDIATE")
    do {
      let result = try body()
      try exec("COMMIT")
      return result
    } catch {
      try? exec("ROLLBACK")
      throw error
    }
  }

  /// Runs `body` so that each of its writes is on the disk before any later write of this Mac. By default SQLite
  /// syncs the log only at a checkpoint, so a power loss can lose a row and keep a rename that came after it. `body`
  /// can't run in a transaction, because SQLite doesn't change `synchronous` in one.
  public func durably<T>(_ body: () throws -> T) throws -> T {
    let old = try ["fullfsync", "synchronous"].map { ($0, try setting($0)) }
    defer { for (name, value) in old { try? exec("PRAGMA \(name) = \(value)") } }
    try exec("PRAGMA fullfsync = 1")
    try exec("PRAGMA synchronous = FULL")
    return try body()
  }

  /// The value of a pragma of this connection that holds a number.
  func setting(_ name: String) throws -> Int64 {
    guard let value = try query("PRAGMA \(name)", [], { $0.int(0) }).first else {
      throw APIError("SQLite has no value for \(name)")
    }
    return value
  }

  private func exec(_ sql: String) throws {
    try beforeWrite?(sql, [])
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error(sql) }
  }

  private func run(_ sql: String, _ args: [Any]) throws {
    try beforeWrite?(sql, args)
    let statement = try prepare(sql, args)
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_DONE else { throw error(sql) }
  }

  private func query<T>(_ sql: String, _ args: [Any], _ map: (Row) throws -> T) throws -> [T] {
    let statement = try prepare(sql, args)
    defer { sqlite3_finalize(statement) }
    var out: [T] = []
    while true {
      let rc = sqlite3_step(statement)
      if rc == SQLITE_DONE { return out }
      guard rc == SQLITE_ROW else { throw error(sql) }
      out.append(try map(Row(statement: statement)))
    }
  }

  private func jsonRows<T: Decodable>(_ sql: String, _ args: [Any] = []) throws -> [T] {
    try query(sql, args) { try JSONCoding.decode(T.self, from: $0.text(0)) }
  }

  // SQLITE_TRANSIENT makes SQLite copy each bound string.
  private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  private func prepare(_ sql: String, _ args: [Any]) throws -> OpaquePointer? {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw error(sql) }
    for (i, arg) in args.enumerated() {
      let index = Int32(i + 1)
      switch arg {
      case let s as String: sqlite3_bind_text(statement, index, s, -1, Store.transient)
      case let n as Int64: sqlite3_bind_int64(statement, index, n)
      case let n as Int: sqlite3_bind_int64(statement, index, Int64(n))
      default: sqlite3_bind_null(statement, index)
      }
    }
    return statement
  }

  private func error(_ sql: String) -> APIError {
    APIError("\(String(cString: sqlite3_errmsg(db))) in: \(sql)")
  }
}
