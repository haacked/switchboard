import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let chat = "oc1"
private let conversation = "c1"
private let kid = "k1"
private let t0: Int64 = 1_700_000_000_000
/// The second after `t0` at which each test's turn starts.
private let turnStart: Int64 = 100

/// A service whose entries and store hold the Operator chat. The service never loads, so it starts no tmux server and
/// no claude, and the chat's claude reads as stopped.
private func withChat(_ body: (Service, Home) throws -> Void) throws {
  try withService { service, home in
    let s = session(chat, .operatorChat)
    try service.store.save(s)
    service.queue.sync { service.entries[chat] = Service.Entry(session: s) }
    try body(service, home)
  }
}

extension Service {
  /// Stores an event of the chat at `seconds` after `t0` and folds it into the chat's facts.
  fileprivate func chatEvent(_ kind: String, at seconds: Int64, _ data: JSON = [:]) throws {
    let event = try store.append(Event(session: chat, t: t0 + seconds * 1000, kind: kind, data: data))
    queue.sync { entries[chat]?.facts.apply(event) }
  }

  /// Adds a session that started at `seconds` after `t0`.
  fileprivate func addSession(_ id: String, name: String, at seconds: Int64 = 0) {
    let s = Session(id: id, name: name, cwd: "/tmp", claudeSessionId: "c-\(id)", created: t0 + seconds * 1000)
    queue.sync { entries[id] = Entry(session: s) }
  }

  fileprivate func taskSummaries() throws -> [String] {
    try store.events(session: chat, kinds: [TaskDone.event]).compactMap { $0.data["summary"]?.string }
  }
}

/// What sbd records for the Operator chat's tasks: the summary that it writes at the end of a turn, the sessions and
/// names of a `task-done`, the start digest's source and defaults, and a clear that the store can't keep.
@Suite struct OperatorChatTaskServiceTests {
  // MARK: The summary that sbd writes at a turn's end

  enum Step: Sendable {
    case child, finishTask, followUp, unlink, remove, permission
  }

  struct TurnRow: Sendable, CustomTestStringConvertible {
    let testDescription: String
    var before: [Step] = []
    let turn: [Step]
    /// The summaries of the chat's `task-done` events after the turn's Stop.
    let summaries: [String]
  }

  static let turnRows: [TurnRow] = [
    TurnRow(testDescription: "a session started", turn: [.child], summaries: ["Started kid"]),
    TurnRow(testDescription: "a session started and finish_task", turn: [.child, .finishTask], summaries: ["Custom"]),
    TurnRow(
      testDescription: "a session started, finish_task, then the user's follow-up before the Stop",
      turn: [.child, .finishTask, .followUp], summaries: ["Custom"]),
    TurnRow(
      testDescription: "a session started, then the user's follow-up before the Stop", turn: [.child, .followUp],
      summaries: ["Started kid"]),
    TurnRow(
      testDescription: "a session started and moved to another parent", turn: [.child, .unlink],
      summaries: ["Started kid"]),
    TurnRow(
      testDescription: "a session started and removed", turn: [.child, .remove], summaries: ["Started kid"]),
    TurnRow(testDescription: "a session started in an earlier turn", before: [.child], turn: [], summaries: []),
    TurnRow(testDescription: "a session started and a prompt open", turn: [.child, .permission], summaries: []),
    TurnRow(
      testDescription: "an earlier task's finish_task, then a session started", before: [.finishTask], turn: [.child],
      summaries: ["Custom", "Started kid"]),
    TurnRow(testDescription: "finish_task and no session", turn: [.finishTask], summaries: ["Custom"]),
  ]

  private func apply(_ step: Step, at seconds: Int64, to service: Service) throws {
    switch step {
    case .child:
      try service.chatEvent("child", at: seconds, ["child": .string(kid)])
    case .finishTask:
      try service.chatEvent(TaskDone.event, at: seconds, TaskDone.data(summary: "Custom", sessions: []))
    case .followUp:
      try service.chatEvent("sent", at: seconds, ["text": "more", "by": "you", "delivery": "queued"])
    case .unlink:
      try service.chatEvent("unlinked", at: seconds, ["child": .string(kid), "by": "you"])
    case .remove:
      service.queue.sync {
        service.entries[kid] = nil
        service.removedNames[kid] = "kid"
      }
    case .permission:
      try service.chatEvent(
        "Notification", at: seconds, ["notification_type": "permission_prompt", "message": "Allow?"])
    }
  }

  /// sbd reads the turn's `child` and `task-done` events, so a follow-up that reopened the task and a session that
  /// left the chat change nothing.
  @Test(arguments: turnRows) func sbdWritesATurnsSummaryExactlyWhenTheTurnStartedASessionAndEndedNoTask(
    _ row: TurnRow
  ) throws {
    try withChat { service, _ in
      service.addSession(kid, name: "kid", at: turnStart + 10)
      for (i, step) in row.before.enumerated() { try apply(step, at: 50 + Int64(i), to: service) }
      try service.chatEvent("UserPromptSubmit", at: turnStart, ["prompt": "go"])
      for (i, step) in row.turn.enumerated() { try apply(step, at: turnStart + 10 + Int64(i), to: service) }

      service.queue.sync { service.endTaskAfterTurn(chat, turnStarted: t0 + turnStart * 1000) }

      #expect(try service.taskSummaries() == row.summaries)
    }
  }

  // MARK: The sessions of a task

  enum Mark: Sendable {
    case child(String)
    case reset
    case start(String)
  }

  struct BoundaryRow: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let marks: [Mark]
    let sessions: [String]
  }

  static let boundaryRows: [BoundaryRow] = [
    BoundaryRow(testDescription: "no clear", marks: [.child("a")], sessions: ["a"]),
    BoundaryRow(testDescription: "sbd's reset", marks: [.child("a"), .reset, .child("b")], sessions: ["b"]),
    BoundaryRow(
      testDescription: "the user's /clear", marks: [.child("a"), .start("clear"), .child("b")], sessions: ["b"]),
    BoundaryRow(
      testDescription: "the user's /clear and no session since", marks: [.child("a"), .start("clear")], sessions: []),
    BoundaryRow(
      testDescription: "a /clear after a reset",
      marks: [.child("a"), .reset, .child("b"), .start("clear"), .child("c")],
      sessions: ["c"]),
    BoundaryRow(
      testDescription: "a reset after a /clear", marks: [.child("a"), .start("clear"), .child("b"), .reset],
      sessions: []),
    BoundaryRow(
      testDescription: "a start", marks: [.child("a"), .start("startup"), .child("b")], sessions: ["a", "b"]),
    BoundaryRow(testDescription: "a resume", marks: [.child("a"), .start("resume")], sessions: ["a"]),
    BoundaryRow(testDescription: "a compaction", marks: [.child("a"), .start("compact")], sessions: ["a"]),
  ]

  /// A task's sessions are those of the chat's current conversation, which sbd's reset and the user's `/clear` both
  /// start.
  @Test(arguments: boundaryRows) func aTaskListsTheSessionsOfTheCurrentConversation(_ row: BoundaryRow) throws {
    try withChat { service, _ in
      for (i, mark) in row.marks.enumerated() {
        switch mark {
        case .child(let id): try service.chatEvent("child", at: Int64(i), ["child": .string(id)])
        case .reset: try service.chatEvent(ConversationReset.event, at: Int64(i), ["from": "x", "to": "y", "turns": 1])
        case .start(let source): try service.chatEvent("SessionStart", at: Int64(i), ["source": .string(source)])
        }
      }

      let sessions = try service.queue.sync { try service.sessionsSinceClear(chat) }

      #expect(sessions.map(\.session.id) == row.sessions)
    }
  }

  @Test(arguments: [("live", "kid"), ("removed", "gone-kid"), ("unknown", "unknown")])
  func aTaskNamesALiveAndARemovedSession(_ id: String, _ name: String) throws {
    try withChat { service, _ in
      service.addSession("live", name: "kid")
      service.queue.sync { service.removedNames["removed"] = "gone-kid" }
      try service.chatEvent("child", at: 1, ["child": .string(id)])

      let sessions = try service.queue.sync { try service.sessionsSinceClear(chat) }

      #expect(sessions.map(\.session) == [TaskSession(id: id, name: name)])
    }
  }

  // MARK: The start digest

  /// The chat's conversation starts from the digest after a start and after the user's `/clear`. A Manager
  /// conversation gets its digest only at a start.
  @Test(arguments: [
    (chat, "startup", true), (chat, "clear", true), (chat, "resume", false), (chat, "compact", false),
    (conversation, "startup", true), (conversation, "clear", false), (conversation, "resume", false),
  ])
  func theChatGetsItsDigestAtAStartAndAfterAClear(_ id: String, _ source: String, _ expected: Bool) throws {
    try withChat { service, _ in
      service.queue.sync { service.entries[conversation] = Service.Entry(session: session(conversation, .manager)) }

      let digest = service.queue.sync { service.startDigest(id, source: source) }

      #expect((digest != nil) == expected)
      if id == chat, expected { #expect(digest?.hasPrefix("Switchboard: the state as this task starts.") == true) }
    }
  }

  struct DefaultsRow: Sendable, CustomTestStringConvertible {
    let testDescription: String
    /// config.json as the user edited it after sbd started, or nil for no edit.
    var edit: String? = nil
    /// The auto mode that a request set after sbd started, or nil for none.
    var autoMode: Bool? = nil
    let line: String
  }

  static let defaultsRows: [DefaultsRow] = [
    DefaultsRow(testDescription: "no edit", line: "Defaults: model opus, branchPrefix none, autoMode on."),
    DefaultsRow(
      testDescription: "model edited", edit: #"{"model": "haiku"}"#,
      line: "Defaults: model opus, branchPrefix none, autoMode on."),
    DefaultsRow(
      testDescription: "branchPrefix edited", edit: #"{"branchPrefix": "me/"}"#,
      line: "Defaults: model opus, branchPrefix none, autoMode on."),
    DefaultsRow(
      testDescription: "autoMode edited", edit: #"{"autoMode": false}"#,
      line: "Defaults: model opus, branchPrefix none, autoMode on."),
    DefaultsRow(
      testDescription: "autoMode set by a request", autoMode: false,
      line: "Defaults: model opus, branchPrefix none, autoMode off."),
  ]

  /// `spawn` reads the model and the branch prefix that sbd started with, and the auto mode that a request set last.
  /// The digest states those, not a later edit of config.json.
  @Test(arguments: defaultsRows) func theDigestStatesTheDefaultsThatSpawnUses(_ row: DefaultsRow) throws {
    try withChat { service, home in
      if let edit = row.edit { try edit.write(toFile: home.config, atomically: true, encoding: .utf8) }
      if let autoMode = row.autoMode { service.defaultAutoMode = autoMode }

      let digest = try #require(service.queue.sync { service.startDigest(chat, source: "startup") })

      #expect(digest.split(separator: "\n").last.map(String.init) == row.line)
    }
  }

  // MARK: A clear that the store can't keep

  enum Clearer: String, Sendable, CaseIterable {
    /// The user's `operator-clear` request on a stopped claude.
    case request
    /// The user's message that launches claude while the request waits.
    case message
    /// A launch that answers no request, such as a queued start, while the request waits.
    case queuedStart
    /// The tick while the user's request waits.
    case tick
  }

  /// Makes the store refuse each `conversation-reset` and keep every other write.
  private func refuseResets(_ home: Home) throws {
    let sql =
      "CREATE TRIGGER refuse_reset BEFORE INSERT ON events WHEN NEW.kind = '\(ConversationReset.event)' "
      + "BEGIN SELECT RAISE(ABORT, 'refused'); END;"
    let made = try runCommand("/usr/bin/sqlite3", [home.database, sql])
    try #require(made.status == 0, "sqlite3 failed: \(made.stderr)")
  }

  /// A clear either stores the new conversation or leaves the old one. The request and the user's message report the
  /// store's error, so no caller takes a failed clear for a fresh conversation. The tick logs it and tries again. A
  /// launch that answers no request logs it and drops the request, so the launch delivers the messages that wait.
  @Test(arguments: Clearer.allCases, [false, true])
  func aClearStoresTheNewConversationOrReportsTheStoresError(_ clearer: Clearer, _ storeFails: Bool) throws {
    try withChat { service, home in
      if storeFails { try refuseResets(home) }
      let old = try #require(service.queue.sync { service.entries[chat]?.session.claudeSessionId })
      var thrown: String?

      service.queue.sync {
        if clearer != .request { service.entries[chat]?.clearRequestTurns = 0 }
        do {
          switch clearer {
          case .request: try service.requestFreshConversation(chat, now: nowMs())
          case .message: try service.applyRequestedResetBeforeLaunch(chat)
          case .queuedStart: service.applyRequestedResetOrDrop(chat)
          case .tick: service.clearOperatorChatIfDue(now: nowMs())
          }
        } catch {
          thrown = "\(error)"
        }
      }

      let after = try #require(service.queue.sync { service.entries[chat] })
      let stored = try service.store.events(session: chat, kinds: [ConversationReset.event])
      #expect((after.session.claudeSessionId == old) == storeFails)
      #expect(stored.map { $0.data["reason"]?.string } == (storeFails ? [] : ["user"]))
      #expect((thrown != nil) == (storeFails && [.request, .message].contains(clearer)), "\(thrown ?? "no error")")
      #expect(after.clearRequestTurns == (storeFails && [.message, .tick].contains(clearer) ? 0 : nil))
      if storeFails {
        #expect(try service.store.sessions().first { $0.id == chat }?.claudeSessionId == old)
      }
    }
  }

  // MARK: Who can clear

  /// sbd takes the clear only from the app or its own code. Every other client, a terminal included, reaches sbd
  /// with the fields that `attributed` sets on an unverified request, so sbd refuses it and keeps the conversation.
  @Test(arguments: [false, true])
  func onlyTheAppClearsTheChat(_ unverified: Bool) throws {
    try withChat { service, _ in
      let old = try #require(service.queue.sync { service.entries[chat]?.session.claudeSessionId })
      let request = Request(op: "operator-clear", args: [:])
      let sent = unverified ? try service.attributed(request, by: .unverified) : request

      let answer = service.handle(sent)

      let after = try #require(service.queue.sync { service.entries[chat]?.session.claudeSessionId })
      #expect((answer.error == Service.operatorClearRefusal) == unverified, "\(String(describing: answer.error))")
      #expect((after == old) == unverified)
    }
  }
}
