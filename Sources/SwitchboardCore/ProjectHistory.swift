import Foundation

/// A row of `session_records` that still has its record.
public struct SessionRecordRow: Sendable {
  public var id: String
  public var project: String?
  public var projectName: String?
  public var removed: Int64
  /// The record without the fields that the other columns hold.
  var json: String
}

extension SessionRecordRow {
  /// The keys of a `SessionRecord` that only the columns hold, so a merge of two projects is one UPDATE.
  private static let columnKeys = ["id", "project", "projectName", "removed"]

  init(_ record: SessionRecord) throws {
    var fields = try JSON(encoding: record).object ?? [:]
    for key in Self.columnKeys { fields[key] = nil }
    self.init(
      id: record.id, project: record.project, projectName: record.projectName, removed: record.removed,
      json: try JSONCoding.encode(fields))
  }

  /// The record, with the columns filled in. It throws when the JSON doesn't decode.
  public func record() throws -> SessionRecord {
    var fields = try JSONCoding.decode([String: JSON].self, from: json)
    fields["id"] = .string(id)
    fields["project"] = project.map(JSON.string)
    fields["projectName"] = projectName.map(JSON.string)
    fields["removed"] = .number(Double(removed))
    return try JSONCoding.convert(fields, to: SessionRecord.self)
  }
}

extension SessionRecord {
  /// The record's line in the index of its project.
  public struct Entry: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var removed: Int64
    public var pr: PR?
    /// The card's title, or without a card the first line of the last reply.
    public var title: String?
    public var neverStarted: Bool
  }

  /// The longest first line of a reply that an entry shows, in characters.
  static let replyLineLimit = 120

  public var entry: Entry {
    let line = replies.last.flatMap { firstLine($0.text) }.map { truncated($0, max: Self.replyLineLimit) }
    return Entry(id: id, name: name, removed: removed, pr: pr, title: card?.title ?? line, neverStarted: neverStarted)
  }

  /// Whether each word is in one of the texts that a search reads, in any case.
  func matches(_ words: [String]) -> Bool {
    let texts =
      [name, prompt, card?.title, card?.summary, branch, pr?.title].compactMap { $0 } + replies.map(\.text)
      + notes.map(\.text)
    return words.allSatisfy { word in texts.contains { $0.range(of: word, options: .caseInsensitive) != nil } }
  }

  /// The record of a session that sbd removed before it kept records, from a summary that the Inbox audit saved.
  /// The summary has only the last reply, and `lastActivity` stands in for the time of that reply.
  public init(_ summary: SessionSummary, removed: Int64) {
    self.init(
      id: summary.id, name: summary.name, project: summary.group, projectName: summary.groupName, removed: removed)
    prompt = summary.followup?.prompt.nonBlank
    replies = summary.lastReply?.nonBlank.map { [Reply(t: summary.lastActivity, text: $0)] } ?? []
    // The other sources are rules and dialogs, which leave no card in a record that a removal writes either.
    card = summary.triage.flatMap {
      [.session, .summary].contains($0.source) && !$0.title.isBlank ? Card(title: $0.title, summary: $0.summary) : nil
    }
    notes = summary.notes
    links = summary.links ?? []
    repo = summary.repo
    branch = summary.branch
    pr = summary.pr.map(PR.init)
    issue = summary.issues?.first { $0.via == .set }.map { IssueRef(repo: $0.repo, number: $0.number, host: $0.host) }
    parent = summary.parent
    created = summary.created
    account = summary.account
    claudeSessionId = summary.claudeSessionId
    host = summary.host
    backfilled = true
  }

  /// Marks each open to-do that `rows` resolves as resolved. `rows` are the session's rows of `resolved_todos`.
  public mutating func resolve(_ rows: [ResolvedTodo]) {
    for i in notes.indices where notes[i].isOpenTodo {
      guard let row = rows.first(where: { $0.note == notes[i].id && $0.added == notes[i].t }) else { continue }
      notes[i].resolved = Note.Resolution(t: row.resolved, by: .you, how: row.how)
    }
  }
}

/// The index of the closing records of one project, or of no project.
public struct ProjectHistory: Codable, Equatable, Sendable {
  public static let defaultLimit = 50

  /// The newest first.
  public var records: [SessionRecord.Entry]
  /// How many more records match than the limit lists.
  public var omitted: Int
  /// How many records don't decode. A search counts them too, because it can't tell whether they match.
  public var unreadable: Int

  /// `rows` are the newest first. `search` finds the records that hold each of its words.
  public init(_ rows: [SessionRecordRow], search: String, limit: Int) {
    let words = search.split(whereSeparator: \.isWhitespace).map(String.init)
    var found: [SessionRecord.Entry] = []
    unreadable = 0
    for row in rows {
      guard let record = try? row.record() else {
        unreadable += 1
        continue
      }
      if record.matches(words) { found.append(record.entry) }
    }
    records = Array(found.prefix(limit))
    omitted = found.count - records.count
  }

  /// What `sb project history` prints: one line for each record, then a line for each count that isn't zero.
  public var lines: [String] {
    var lines = records.map { entry in
      [
        entry.id, String(Wait.formatTime(entry.removed).prefix(10)), oneLine(entry.name, max: .max),
        entry.pr.map { "#\($0.number) \($0.state.rawValue.lowercased())" }, entry.neverStarted ? "never started" : nil,
        entry.title.map { oneLine($0, max: .max) },
      ].compactMap { $0 }.joined(separator: "  ").printable
    }
    if lines.isEmpty, unreadable == 0 { lines.append("No closing records.") }
    if omitted > 0 {
      lines.append(
        "\(omitted == 1 ? "1 older record is" : "\(omitted) older records are") left out. "
          + "List all with --limit \(records.count + omitted)")
    }
    if unreadable > 0 {
      lines.append(unreadable == 1 ? "1 record can't be read" : "\(unreadable) records can't be read")
    }
    return lines
  }
}
