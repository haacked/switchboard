import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private func summary(_ id: String, reply: String? = "I compared both.\n\nWhich one should I use?") -> SessionSummary {
  SessionSummary(
    id: id, name: "work \(id)", cwd: "/tmp", repo: nil, branch: nil, claudeSessionId: "c-\(id)", state: .waiting,
    reason: "", since: 0, lastActivity: 0, live: false, claudePid: nil, attached: false, lastReply: reply, waits: [],
    notes: [])
}

/// Writes text as the audit file that `Service.saveAudit` names for the session, the check, and the time.
private func writeAudit(_ home: Home, _ id: String, _ check: InboxAudit.Check, at t: Int64, text: String) throws {
  try FileManager.default.createDirectory(atPath: home.audit, withIntermediateDirectories: true)
  try Data(text.utf8).write(to: URL(fileURLWithPath: "\(home.audit)/\(Service.auditName(id, check, at: t))"))
}

private func writeAudit(
  _ home: Home, _ summary: SessionSummary, _ check: InboxAudit.Check = .unansweredQuestion, at t: Int64 = 1_000
) throws {
  let file: JSON = [
    "finding": try JSON(encoding: InboxAudit.Finding(check, "a finding")), "summary": try JSON(encoding: summary),
  ]
  try writeAudit(home, summary.id, check, at: t, text: file.text)
}

extension Service {
  /// Removes sessions as an sbd that wrote no closing records did.
  fileprivate func removeWithoutRecord(_ ids: String...) throws {
    try queue.sync { for id in ids { try store.delete(session: SessionRemoval(id: id, name: "work \(id)")) } }
  }

  /// How many records the backfill says it added.
  fileprivate func backfill() throws -> Int {
    let result = try accepted(HistoryOp.backfill)
    return try #require(result["added"]?.int, "\(result.text)")
  }
}

/// `project-history-backfill` rebuilds the records of sessions that sbd removed before it kept any, from the
/// summaries that the Inbox audit saved.
@Suite struct ProjectHistoryBackfillTests {
  /// The audit itself writes this file, so the backfill reads the shape that sbd stores.
  @Test func aFileThatTheAuditWroteGivesARecord() throws {
    try withService { service, home in
      service.runAudit([summary("s1")], now: 1_000)
      try #require(try FileManager.default.contentsOfDirectory(atPath: home.audit).count == 1)
      try service.removeWithoutRecord("s1")

      #expect(try service.backfill() == 1)

      let record = try service.shownRecord("s1")
      #expect(record.name == "work s1")
      #expect(record.backfilled)
      #expect(record.replies.map(\.text) == ["I compared both.\n\nWhich one should I use?"])
    }
  }

  @Test func theRecordHoldsWhatTheSummaryHeld() throws {
    try withService { service, home in
      var s = summary("s1")
      s.repo = "/src/widgets"
      s.branch = "haacked/flag-cache"
      s.lastActivity = 42
      s.followup = Followup(prompt: "Tidy up the cache.")
      s.issues = [
        SessionIssue(repo: "acme/widgets", number: 8, via: .body),
        SessionIssue(repo: "acme/widgets", number: 9, via: .set),
      ]
      s.parent = "sparent"
      s.created = 7
      s.account = "/accounts/work"
      s.host = "mini"
      s.group = "gflag"
      s.groupName = "Flags"
      s.notes = [Note(id: "n1", text: "It expires after an hour.", by: .claude, t: 10)]
      s.links = [ExternalLink(id: "l1", title: "Design", url: "https://example.com/design", by: .you, t: 11)]
      s.triage = TriageItem(title: "Pick one", kind: .question, summary: "Two choices.", source: .session)
      s.pr = PRSummary(
        PullRequest(
          id: "PR_1", number: 12, url: "https://github.com/acme/widgets/pull/12", repo: "acme/widgets",
          title: "Cache the flags", state: .merged))
      try writeAudit(home, s)
      try service.removeWithoutRecord("s1")
      let removed = try #require(try service.queue.sync { try service.store.removedSessions() }.first?.removed)

      #expect(try service.backfill() == 1)

      let record = try service.shownRecord("s1")
      #expect(record.removed == removed)
      #expect(record.project == "gflag")
      #expect(record.projectName == "Flags")
      #expect(record.repo == "/src/widgets")
      #expect(record.branch == "haacked/flag-cache")
      #expect(record.prompt == "Tidy up the cache.")
      #expect(record.replies.map(\.t) == [42])
      #expect(record.issue == IssueRef(repo: "acme/widgets", number: 9))
      #expect(record.parent == "sparent")
      #expect(record.created == 7)
      #expect(record.account == "/accounts/work")
      #expect(record.host == "mini")
      #expect(record.claudeSessionId == "c-s1")
      #expect(record.notes == s.notes)
      #expect(record.links == s.links)
      #expect(record.card == SessionRecord.Card(title: "Pick one", summary: "Two choices."))
      #expect(
        record.pr
          == SessionRecord.PR(
            repo: "acme/widgets", number: 12, title: "Cache the flags",
            url: "https://github.com/acme/widgets/pull/12", state: .merged))
      #expect(try service.history(["group": "Flags"]).ids == ["s1"])
    }
  }

  /// The audit saved the summaries while the to-dos were open, and the removal of `s1` resolved its to-do later.
  /// Nothing resolved the to-do of `s2`, which has the same note id. The removal of `s3` resolved a to-do with that
  /// note id that was added at another time.
  @Test func aTodoThatTheRemovalResolvedIsStoredAsResolved() throws {
    try withService { service, home in
      let todo = Note(id: "n1", text: "Turn the flag on.", by: .claude, t: 5, kind: .todo)
      let resolution = Note.Resolution(t: 9, by: .you, how: "resolved and deleted the session")
      var later = todo
      later.t = 6
      for (id, note) in [("s1", todo), ("s2", todo), ("s3", later)] {
        var s = summary(id)
        s.notes = [note]
        try writeAudit(home, s)
      }
      for id in ["s1", "s3"] {
        let row = ResolvedTodo(session: session(id, .work), branch: nil, note: todo, pr: nil, resolution: resolution)
        try service.queue.sync {
          try service.store.delete(session: SessionRemoval(id: id, name: "work \(id)", todos: [row]))
        }
      }
      try service.removeWithoutRecord("s2")

      #expect(try service.backfill() == 3)

      let stored = try service.queue.sync { try service.store.recordRow(session: "s1")?.record() }
      #expect(stored?.notes.map(\.resolved) == [resolution])
      #expect(try service.shownRecord("s2").notes == [todo])
      #expect(try service.shownRecord("s3").notes == [later])
    }
  }

  /// The newest file sorts first by name and by the text of its time, and the older file is written last.
  @Test func theNewestFileOfASessionWins() throws {
    try withService { service, home in
      try writeAudit(home, summary("s1", reply: "newest"), .boardLine, at: 1_000)
      try writeAudit(home, summary("s1", reply: "older"), .unansweredQuestion, at: 999)
      try service.removeWithoutRecord("s1")

      #expect(try service.backfill() == 1)

      #expect(try service.shownRecord("s1").replies.map(\.text) == ["newest"])
    }
  }

  @Test func aSessionThatWasNotRemovedGetsNoRecord() throws {
    try withService { service, home in
      try service.addLive("live", name: "work live")
      for id in ["live", "unheard", "gone"] { try writeAudit(home, summary(id)) }
      try service.removeWithoutRecord("gone")

      #expect(try service.backfill() == 1)

      #expect(try service.history(["ungrouped": true]).ids == ["gone"])
    }
  }

  /// sbd keeps records of work sessions only, and the audit saves summaries of the other kinds too.
  @Test(arguments: [SessionKind.manager, .chat, .operator, .operatorChat])
  func aSessionThatIsNotWorkGetsNoRecord(_ kind: SessionKind) throws {
    try withService { service, home in
      var chat = summary("schat")
      chat.kind = kind
      try writeAudit(home, chat)
      try writeAudit(home, summary("s1"))
      try service.removeWithoutRecord("schat", "s1")

      #expect(try service.backfill() == 1)

      #expect(try service.history(["ungrouped": true]).ids == ["s1"])
    }
  }

  private enum Row: String, CaseIterable, CustomTestStringConvertible {
    case saved, forgotten, damaged
  }

  /// Each run also adds the record of `s2`, so the backfill did read the files.
  @Test(arguments: Row.allCases)
  private func aSessionWithARowKeepsIt(_ row: Row) throws {
    try withService { service, home in
      try service.seedHistory([historyRecord("s1") { $0.prompt = "Cache the flags." }])
      switch row {
      case .saved: break
      case .forgotten: try service.accepted(HistoryOp.forget, ["session": "s1"])
      case .damaged: try damageRecord(home, "s1")
      }
      let before = try recordRow(home, "s1")
      for id in ["s1", "s2"] { try writeAudit(home, summary(id, reply: "from the audit")) }
      try service.removeWithoutRecord("s2")

      #expect(try service.backfill() == 1)

      #expect(try recordRow(home, "s1") == before)
      #expect(try service.shownRecord("s2").backfilled)
    }
  }

  @Test(arguments: ["{\"summary\": {\"id\": \"s1\"", "", "[]", "{\"finding\": {}}", "{\"summary\": {\"id\": \"s1\"}}"])
  func aFileThatDoesNotDecodeIsSkipped(_ text: String) throws {
    try withService { service, home in
      try writeAudit(home, "broken", .boardLine, at: 1_000, text: text)
      try writeAudit(home, summary("s1", reply: "older"), at: 500)
      try writeAudit(home, "s1", .boardLine, at: 1_000, text: text)
      try service.removeWithoutRecord("broken", "s1")

      #expect(try service.backfill() == 1)

      #expect(try service.shownRecord("s1").replies.map(\.text) == ["older"])
      #expect(try service.refusal(HistoryOp.read, ["session": "broken"]).contains("broken"))
    }
  }

  /// A file that names one session and holds the summary of another gives neither a record.
  @Test func aFileAboutAnotherSessionIsSkipped() throws {
    try withService { service, home in
      let other = JSON.object(["summary": try JSON(encoding: summary("s2"))]).text
      try writeAudit(home, "s1", .boardLine, at: 1_000, text: other)
      try service.removeWithoutRecord("s1", "s2")

      #expect(try service.backfill() == 0)
    }
  }

  /// A new session can get a removed session's id, and the audit then saves its summaries under that id.
  @Test func aFileFromAfterTheRemovalIsSkipped() throws {
    try withService { service, home in
      try writeAudit(home, summary("s1", reply: "before"), at: 1_000)
      try writeAudit(home, summary("s1", reply: "a later session"), at: nowMs() + 60_000)
      try service.removeWithoutRecord("s1")

      #expect(try service.backfill() == 1)

      #expect(try service.shownRecord("s1").replies.map(\.text) == ["before"])
    }
  }

  /// A rule's item, such as "Merge the PR", is not a card that the session or the summarizer wrote.
  @Test(arguments: [(TriageSource.rule, false), (.session, true), (.summary, true)])
  func onlyACardOfTheSessionOrTheSummarizerStays(_ source: TriageSource, isCard: Bool) throws {
    try withService { service, home in
      var s = summary("s1")
      s.triage = TriageItem(title: "Merge the PR", kind: .question, summary: "", source: source)
      try writeAudit(home, s)
      try service.removeWithoutRecord("s1")

      #expect(try service.backfill() == 1)

      let card = SessionRecord.Card(title: "Merge the PR", summary: "")
      #expect(try service.shownRecord("s1").card == (isCard ? card : nil))
    }
  }

  @Test func aSecondRunAddsNothing() throws {
    try withService { service, home in
      for id in ["s1", "s2"] { try writeAudit(home, summary(id)) }
      try service.removeWithoutRecord("s1", "s2")
      try #require(try service.backfill() == 2)
      let before = try recordRow(home, "s1")
      try writeAudit(home, summary("s1", reply: "a later file"), at: 2_000)

      #expect(try service.backfill() == 0)

      #expect(try recordRow(home, "s1") == before)
    }
  }

  @Test func withoutAnAuditFolderItAddsNothing() throws {
    try withService { service, _ in
      try service.removeWithoutRecord("s1")

      #expect(try service.backfill() == 0)
    }
  }
}
