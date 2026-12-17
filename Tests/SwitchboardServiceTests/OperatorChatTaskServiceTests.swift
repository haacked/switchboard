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
  @discardableResult
  fileprivate func chatEvent(_ kind: String, at seconds: Int64, _ data: JSON = [:]) throws -> Event {
    let event = try store.append(Event(session: chat, t: t0 + seconds * 1000, kind: kind, data: data))
    queue.sync { entries[chat]?.facts.apply(event) }
    return event
  }

  /// Sends the chat's hook `kind` with `fields` through `hook`, as claude's own hook arrives.
  fileprivate func chatHook(_ kind: String, _ fields: [String: JSON] = [:]) throws {
    let payload = fields.merging(["hook_event_name": .string(kind)]) { $1 }
    _ = try queue.sync { try hook(["session": .string(chat), "payload": .object(payload)]) }
  }

  /// Waits for the context read that a `Stop` hook starts, and for what it queues.
  fileprivate func settleContextReads() {
    Service.contextReads.sync {}
    queue.sync {}
  }

  /// Sends the chat's `SessionStart` for the Claude session id through `hook`, at `seconds` after `t0`. It carries a
  /// host's stamp, as `ContextReadRaceTests` does, so the hook starts no skill scan of this Mac's account. A nil
  /// `conversation` sends no `session_id`, so the chat keeps its Claude session id.
  fileprivate func chatStart(_ source: String, conversation: String?, at seconds: Int64) throws {
    let t = t0 + seconds * 1000
    let stamp = try #require(HostEventID(String(format: "%020lld", t) + "-\(seconds)-abcd"))
    var payload: [String: JSON] = ["hook_event_name": "SessionStart", "source": .string(source)]
    if let conversation { payload["session_id"] = .string(conversation) }
    let recorded = try queue.sync {
      try hook(
        ["session": .string(chat), "payload": .object(payload)],
        stamp: HostEventStamp(id: stamp, site: .host("mini"), t: t))
    }
    try #require(recorded != nil)
  }

  /// Makes the user's request for a fresh conversation wait, as it does while claude exits.
  fileprivate func requestClear() {
    queue.sync {
      let mark = entries[chat]?.conversationMark
      entries[chat]?.clearRequest = mark
    }
  }

  fileprivate var chatConversation: String? { queue.sync { entries[chat]?.session.claudeSessionId } }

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
    case child, finishTask, followUp, unlink, remove
    /// A question that the user deferred, whose card the turn's Stop keeps.
    case deferredQuestion
    /// The Stop of a subagent, which does not end the Operator's turn.
    case subagentStop
    /// A tool call of the Operator's own. After a subagent's Stop, the fold starts the turn again at it.
    case toolCall
    /// The prompt of a subagent, which starts no turn of the Operator's.
    case subagentPrompt
    /// A prompt that the user types in the pane while the turn runs. Claude sends its `UserPromptSubmit` at once
    /// and ends the turn with one Stop.
    case typedPrompt
    /// The user's Escape, as `TurnEnd.interrupt` records it.
    case interrupt
  }

  enum TurnEnd: Sendable {
    case stop
    /// The user's Escape. Claude sends no hook for it, and sbd records `idle` once it sees that the turn ended.
    case interrupt
    /// A Stop whose insert the store refuses. The hook folds it and still runs.
    case refusedStop
  }

  struct TurnRow: Sendable, CustomTestStringConvertible {
    let testDescription: String
    /// The steps of an earlier turn, or nil for no earlier turn.
    var before: [Step]? = nil
    var beforeEnd: TurnEnd = .stop
    /// What happens between the earlier turn's end and the turn's prompt.
    var between: [Step] = []
    /// Whether the store refuses the insert of the turn's prompt. The hook folds it and the turn still runs.
    var promptRefused = false
    /// The `prompt_id` of the turn's prompt, or nil for a prompt without one.
    var promptID: String? = nil
    /// The `prompt_id` of the turn's Stop, or nil for a Stop without one.
    var stopPromptID: String? = nil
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
    TurnRow(
      testDescription: "a session started in an earlier turn", before: [.child], turn: [], summaries: ["Started kid"]),
    TurnRow(
      testDescription: "a session started and a deferred question that the Stop keeps",
      turn: [.child, .deferredQuestion], summaries: []),
    TurnRow(
      testDescription: "a session started, then a subagent's Stop", turn: [.child, .subagentStop],
      summaries: ["Started kid"]),
    TurnRow(
      testDescription: "a session started, a subagent's Stop, then a tool call",
      turn: [.child, .subagentStop, .toolCall], summaries: ["Started kid"]),
    TurnRow(
      testDescription: "a session started, finish_task, a subagent's Stop, a tool call, then a second session",
      turn: [.child, .finishTask, .subagentStop, .toolCall, .child], summaries: ["Custom"]),
    TurnRow(
      testDescription: "finish_task, a subagent's Stop, then a session started",
      turn: [.finishTask, .subagentStop, .child], summaries: ["Custom"]),
    TurnRow(
      testDescription: "a session started and moved, a subagent's Stop, then finish_task",
      turn: [.child, .unlink, .subagentStop, .finishTask], summaries: ["Custom"]),
    TurnRow(
      testDescription: "a session started, a subagent's Stop, then finish_task",
      turn: [.child, .subagentStop, .finishTask], summaries: ["Custom"]),
    TurnRow(
      testDescription: "an earlier task's finish_task, then a session started", before: [.finishTask], turn: [.child],
      summaries: ["Custom", "Started kid"]),
    TurnRow(testDescription: "finish_task and no session", turn: [.finishTask], summaries: ["Custom"]),
    TurnRow(
      testDescription: "a session started in an earlier turn, then a session started", before: [.child],
      turn: [.child], summaries: ["Started kid", "Started kid"]),
    TurnRow(
      testDescription: "a session started in an earlier turn, then finish_task and a session started",
      before: [.child], turn: [.finishTask, .child], summaries: ["Started kid", "Custom"]),
    TurnRow(
      testDescription: "a session started in a turn that the user interrupted, then a question", before: [.child],
      beforeEnd: .interrupt, turn: [], summaries: []),
    TurnRow(
      testDescription: "a session started between two turns, then a question", before: [], between: [.child],
      turn: [], summaries: []),
    TurnRow(
      testDescription: "a session started in a turn whose Stop the store refused, then a question",
      before: [.child], beforeEnd: .refusedStop, turn: [], summaries: ["Started kid"]),
    TurnRow(
      testDescription: "a session started in a turn whose Stop the store refused, then a session started",
      before: [.child], beforeEnd: .refusedStop, turn: [.child], summaries: ["Started kid", "Started kid"]),
    TurnRow(
      testDescription: "a session started between two turns, then a session started", before: [], between: [.child],
      turn: [.child], summaries: ["Started kid"]),
    TurnRow(
      testDescription: "a session started, then a subagent's prompt", turn: [.child, .subagentPrompt],
      summaries: ["Started kid"]),
    TurnRow(
      testDescription: "a session started, then a prompt typed in the pane", turn: [.child, .typedPrompt],
      summaries: []),
    TurnRow(
      testDescription: "a prompt typed in the pane, then a session started", turn: [.typedPrompt, .child],
      summaries: ["Started kid"]),
    TurnRow(
      testDescription: "a session started in an interrupted turn, then a question whose prompt the store refused",
      before: [.child], beforeEnd: .interrupt, promptRefused: true, turn: [], summaries: []),
    TurnRow(
      testDescription: "a session started in an earlier turn, then a session after a prompt that the store refused",
      before: [.child], promptRefused: true, turn: [.child], summaries: ["Started kid"]),
    TurnRow(
      testDescription: "a session started after a prompt that the store refused", promptRefused: true,
      turn: [.child], summaries: []),
    TurnRow(
      testDescription: "finish_task between two turns, then a session started", before: [], between: [.finishTask],
      turn: [.child], summaries: ["Custom", "Started kid"]),
    TurnRow(
      testDescription: "a session started, then the Stop of the same prompt_id", promptID: "p1", stopPromptID: "p1",
      turn: [.child], summaries: ["Started kid"]),
    TurnRow(
      testDescription: "a session started in an interrupted turn, then the Stop of a prompt that never reached sbd",
      promptID: "p1", stopPromptID: "p2", turn: [.child, .interrupt], summaries: []),
    TurnRow(
      testDescription: "a session started, then a Stop without the prompt's prompt_id", promptID: "p1",
      turn: [.child], summaries: []),
    TurnRow(
      testDescription: "a session started after a prompt without the Stop's prompt_id", stopPromptID: "p1",
      turn: [.child], summaries: []),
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
    case .deferredQuestion:
      let asked = try service.chatEvent("PermissionRequest", at: seconds, ["tool_name": "AskUserQuestion"])
      try service.chatEvent("deferred", at: seconds, ["card": .number(Double(asked.id))])
    case .subagentStop:
      try service.chatHook("Stop", ["agent_id": "a1"])
    case .toolCall:
      try service.chatEvent("PreToolUse", at: seconds, ["tool_name": "Bash"])
    case .subagentPrompt:
      try service.chatEvent("UserPromptSubmit", at: seconds, ["prompt": "sub", "agent_id": "a1"])
    case .typedPrompt:
      try service.chatEvent("UserPromptSubmit", at: seconds, ["prompt": "more"])
    case .interrupt:
      try service.chatEvent("idle", at: seconds)
    }
  }

  private func end(_ end: TurnEnd, at seconds: Int64, of service: Service, _ home: Home) throws {
    switch end {
    case .stop: try service.chatHook("Stop")
    case .interrupt: try service.chatEvent("idle", at: seconds)
    case .refusedStop:
      try refuseEvents("Stop", home)
      try service.chatHook("Stop")
      try sqlite(home, "DROP TRIGGER refuse_event;")
      #expect(try service.store.events(session: chat, kinds: ["Stop"]).isEmpty)
    }
  }

  /// sbd reads the `child` and `task-done` events since the Operator's own latest prompt, so a follow-up that
  /// reopened the task, a session that left the chat, a subagent's Stop or prompt, a session of an earlier turn or
  /// of the time between two turns, and an earlier Stop that the store lost change nothing. sbd writes nothing
  /// after a prompt that the store lost. The turn ends with the
  /// `Stop` hook of the Operator's own turn, so each row has the facts and the events that a real turn's end leaves.
  @Test(arguments: turnRows) func sbdWritesATurnsSummaryExactlyWhenTheTurnStartedASessionAndEndedNoTask(
    _ row: TurnRow
  ) throws {
    try withChat { service, home in
      service.addSession(kid, name: "kid", at: turnStart + 10)
      if let before = row.before {
        try service.chatEvent("UserPromptSubmit", at: 40, ["prompt": "earlier"])
        for (i, step) in before.enumerated() { try apply(step, at: 50 + Int64(i), to: service) }
        try end(row.beforeEnd, at: 70, of: service, home)
      }
      for (i, step) in row.between.enumerated() { try apply(step, at: 80 + Int64(i), to: service) }
      if row.promptRefused {
        try refuseEvents("UserPromptSubmit", home)
        try service.chatHook("UserPromptSubmit", ["prompt": "go"])
        try sqlite(home, "DROP TRIGGER refuse_event;")
      } else {
        var prompt: [String: JSON] = ["prompt": "go"]
        if let id = row.promptID { prompt["prompt_id"] = .string(id) }
        try service.chatEvent("UserPromptSubmit", at: turnStart, .object(prompt))
      }
      for (i, step) in row.turn.enumerated() { try apply(step, at: turnStart + 10 + Int64(i), to: service) }

      try service.chatHook("Stop", row.stopPromptID.map { ["prompt_id": .string($0)] } ?? [:])

      #expect(try service.taskSummaries() == row.summaries)
      service.settleContextReads()
    }
  }

  /// A prompt that the store keeps ends the effect of an earlier prompt that the store refused.
  @Test func sbdWritesASummaryForAStoredPromptAfterAPromptThatTheStoreRefused() throws {
    try withChat { service, home in
      service.addSession(kid, name: "kid", at: turnStart + 10)
      try refuseEvents("UserPromptSubmit", home)
      try service.chatHook("UserPromptSubmit", ["prompt": "lost"])
      try sqlite(home, "DROP TRIGGER refuse_event;")
      try service.chatHook("Stop")
      try service.chatHook("UserPromptSubmit", ["prompt": "go"])
      #expect(try service.store.events(session: chat, kinds: ["UserPromptSubmit"]).count == 1)
      try service.chatEvent("child", at: turnStart + 10, ["child": .string(kid)])

      try service.chatHook("Stop")

      #expect(try service.taskSummaries() == ["Started kid"])
      service.settleContextReads()
    }
  }

  // MARK: The sessions of a task

  enum Mark: Sendable {
    case child(String)
    /// sbd's reset, which moves the chat to the Claude session id.
    case reset(String)
    /// A `SessionStart` with its source and the Claude session id that it names, or nil for an event without one.
    case start(String, String?)
  }

  struct BoundaryRow: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let marks: [Mark]
    let sessions: [String]
  }

  static let boundaryRows: [BoundaryRow] = [
    BoundaryRow(testDescription: "no clear", marks: [.child("a")], sessions: ["a"]),
    BoundaryRow(testDescription: "sbd's reset", marks: [.child("a"), .reset("c2"), .child("b")], sessions: ["b"]),
    BoundaryRow(
      testDescription: "the user's /clear",
      marks: [.start("startup", "c1"), .child("a"), .start("clear", "c2"), .child("b")], sessions: ["b"]),
    BoundaryRow(
      testDescription: "the user's /clear and no session since",
      marks: [.start("startup", "c1"), .child("a"), .start("clear", "c2")], sessions: []),
    BoundaryRow(
      testDescription: "a /clear that names no Claude session id", marks: [.child("a"), .start("clear", nil)],
      sessions: []),
    BoundaryRow(
      testDescription: "a /clear after a reset",
      marks: [.child("a"), .reset("c2"), .start("startup", "c2"), .child("b"), .start("clear", "c3"), .child("c")],
      sessions: ["c"]),
    BoundaryRow(
      testDescription: "a reset after a /clear",
      marks: [.start("startup", "c1"), .child("a"), .start("clear", "c2"), .child("b"), .reset("c3")],
      sessions: []),
    BoundaryRow(
      testDescription: "the chat's first start", marks: [.child("a"), .start("startup", "c1"), .child("b")],
      sessions: ["a", "b"]),
    BoundaryRow(
      testDescription: "a resume of the same conversation",
      marks: [.start("startup", "c1"), .child("a"), .start("resume", "c1")], sessions: ["a"]),
    BoundaryRow(
      testDescription: "a compaction", marks: [.start("startup", "c1"), .child("a"), .start("compact", "c1")],
      sessions: ["a"]),
    BoundaryRow(
      testDescription: "a start that names no Claude session id",
      marks: [.start("startup", "c1"), .child("a"), .start("resume", nil)], sessions: ["a"]),
    BoundaryRow(
      testDescription: "the start after a reset, then a resume of it",
      marks: [.child("a"), .reset("c2"), .start("startup", "c2"), .child("b"), .start("resume", "c2")],
      sessions: ["b"]),
    BoundaryRow(
      testDescription: "the user's /resume into another conversation",
      marks: [.start("startup", "c1"), .child("a"), .start("resume", "c0")], sessions: []),
    BoundaryRow(
      testDescription: "a /clear, a session, then a /resume back into the first conversation",
      marks: [.start("startup", "c1"), .start("clear", "c2"), .child("kid"), .start("resume", "c1")], sessions: []),
    BoundaryRow(
      testDescription: "a /resume into another conversation, then a session",
      marks: [.start("startup", "c1"), .child("a"), .start("resume", "c0"), .child("b")], sessions: ["b"]),
    BoundaryRow(
      testDescription: "a /resume into another conversation after a reset",
      marks: [.child("a"), .reset("c2"), .child("b"), .start("resume", "c1")], sessions: []),
  ]

  /// A task's sessions are those since the chat's Claude conversation last changed: sbd's reset, the user's `/clear`,
  /// and the user's `/resume` into another conversation each change it.
  @Test(arguments: boundaryRows) func aTaskListsTheSessionsOfTheCurrentConversation(_ row: BoundaryRow) throws {
    try withChat { service, _ in
      for (i, mark) in row.marks.enumerated() {
        switch mark {
        case .child(let id): try service.chatEvent("child", at: Int64(i), ["child": .string(id)])
        case .reset(let to):
          try service.chatEvent(ConversationReset.event, at: Int64(i), ["from": "x", "to": .string(to), "turns": 1])
        case .start(let source, let conversation):
          var data: [String: JSON] = ["source": .string(source)]
          if let conversation { data["session_id"] = .string(conversation) }
          try service.chatEvent("SessionStart", at: Int64(i), .object(data))
        }
      }

      let sessions = try service.queue.sync { try service.sessionsSinceClear(chat) }

      #expect(sessions.map(\.id) == row.sessions)
    }
  }

  @Test(arguments: [("live", "kid"), ("removed", "gone-kid"), ("unknown", "unknown")])
  func aTaskNamesALiveAndARemovedSession(_ id: String, _ name: String) throws {
    try withChat { service, _ in
      service.addSession("live", name: "kid")
      service.queue.sync { service.removedNames["removed"] = "gone-kid" }
      try service.chatEvent("child", at: 1, ["child": .string(id)])

      let sessions = try service.queue.sync { try service.sessionsSinceClear(chat) }

      #expect(sessions == [TaskSession(id: id, name: name)])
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
    /// The user's message that launches claude with its text while the request waits.
    case message
    /// A message that sbd sends on its own and that launches claude with its text while the request waits, as the
    /// continue after a failed login does. Its sender logs an error and answers no request.
    case sbdMessage
    /// The user's message that launches claude without a prompt while the request waits, as a message with an image
    /// does. The live cap is full here, so the launch queues and the test starts no claude.
    case promptlessMessage
    /// The user's open of the stopped chat while the request waits, with the live cap full.
    case open
    /// A launch that answers no request, such as a queued start, while the request waits.
    case queuedStart
    /// The tick while the user's request waits.
    case tick
    /// The tick's relaunch of a stopped claude while the request waits. The launch is the Code Mode retry of the
    /// user's open, so it has the open's trigger. The live cap is full here, so the launch queues.
    case tickRelaunch

    /// Whether the clearer launches claude without a prompt, which queues the start here.
    var queuesAStart: Bool { [.promptlessMessage, .open, .tickRelaunch].contains(self) }

    /// Whether a request of the user's waits for the answer, so a failed clear fails that request.
    var answersTheUser: Bool { [.request, .message, .promptlessMessage, .open].contains(self) }
    /// Whether the clear still waits after the store refused it.
    var keepsARefusedRequest: Bool { [.message, .promptlessMessage, .open, .tick].contains(self) }
    var sendsAMessage: Bool { [.message, .sbdMessage, .promptlessMessage].contains(self) }
  }

  /// Makes the store refuse each event of `kind` and keep every other write.
  private func refuseEvents(_ kind: String, _ home: Home) throws {
    try sqlite(
      home,
      "CREATE TRIGGER refuse_event BEFORE INSERT ON events WHEN NEW.kind = '\(kind)' "
        + "BEGIN SELECT RAISE(ABORT, 'refused'); END;")
  }

  private func sqlite(_ home: Home, _ sql: String) throws {
    let made = try runCommand("/usr/bin/sqlite3", [home.database, sql])
    try #require(made.status == 0, "sqlite3 failed: \(made.stderr)")
  }

  /// A clear either stores the new conversation or leaves the old one. A request of the user's that clears or
  /// launches reports the store's error and stores no message, so no caller takes a failed clear for a fresh
  /// conversation. The tick logs it and tries again. A launch that answers no request logs it and drops the request,
  /// so the launch delivers the messages that wait. The tick's relaunch answers no request, whatever trigger it has. A message that launches claude with its text names the fresh
  /// conversation in its `sent` event.
  @Test(arguments: Clearer.allCases, [false, true])
  func aClearStoresTheNewConversationOrReportsTheStoresError(_ clearer: Clearer, _ storeFails: Bool) throws {
    try withChat { service, home in
      if storeFails { try refuseEvents(ConversationReset.event, home) }
      let old = try #require(service.chatConversation)
      if clearer == .tickRelaunch {
        let refused = try service.chatEvent("resumed", at: 1, ["trigger": "open"])
        try service.chatEvent("code_mode_refused", at: 2, ["launch": .number(Double(refused.t))])
        #expect(service.queue.sync { service.entries[chat]?.facts.codeModeRetry } == .open)
      }
      if clearer != .request { service.requestClear() }
      let request = service.queue.sync { service.entries[chat]?.clearRequest }
      var thrown: String?

      service.queue.sync {
        service.liveCap = 0
        do {
          switch clearer {
          case .request: try service.requestFreshConversation(chat, now: nowMs())
          case .message: _ = try service.recordLaunchSent(chat, "hello", by: .you, from: nil, trigger: .send)
          case .sbdMessage:
            _ = try service.recordLaunchSent(chat, "hello", by: .sbd, from: nil, trigger: .autoContinue)
          case .promptlessMessage: _ = try service.deliver(chat, "hello", by: .you, trigger: .send)
          case .open: try service.launch(chat, prompt: nil, trigger: .open)
          case .queuedStart: service.applyRequestedResetOrDrop(chat)
          case .tick: service.clearOperatorChatIfDue(now: nowMs())
          case .tickRelaunch: service.relaunchIfDue(chat, now: nowMs())
          }
        } catch {
          thrown = "\(error)"
        }
      }

      let after = try #require(service.queue.sync { service.entries[chat] })
      let stored = try service.store.events(session: chat, kinds: [ConversationReset.event])
      let sent = try service.store.events(session: chat, kinds: ["sent"])
      #expect((after.session.claudeSessionId == old) == storeFails)
      #expect(stored.map { $0.data["reason"]?.string } == (storeFails ? [] : ["user"]))
      #expect((thrown != nil) == (storeFails && clearer.answersTheUser), "\(thrown ?? "no error")")
      #expect(after.clearRequest == (storeFails && clearer.keepsARefusedRequest ? request : nil))
      #expect(sent.count == (clearer.sendsAMessage && !(storeFails && clearer.answersTheUser) ? 1 : 0))
      #expect((after.queuedSince != nil) == (clearer.queuesAStart && !(storeFails && clearer.answersTheUser)))
      if [.message, .sbdMessage].contains(clearer), let event = sent.first {
        #expect(event.data["conversation"]?.string == after.session.claudeSessionId)
        #expect(event.data["transcript_bytes"]?.int == 0)
      }
      if storeFails {
        #expect(try service.store.sessions().first { $0.id == chat }?.claudeSessionId == old)
      }
    }
  }

  // MARK: A clear that waits while the conversation changes

  enum Change: Sendable {
    /// A turn of the conversation: the prompt and its Stop.
    case turn
    /// The user's `/clear` in the pane, which starts the Claude session id. A nil id sends no `session_id`, so the
    /// chat keeps its Claude session id and only the conversation's start changes.
    case nativeClear(String?)
    /// The user's `/resume` in the pane into the Claude session id.
    case nativeResume(String)
    /// A `SessionStart` of the chat's own conversation, as a relaunch sends.
    case restart
  }

  struct PendingRow: Sendable, CustomTestStringConvertible {
    let testDescription: String
    /// What happens between the user's request and the tick that finds claude stopped.
    let changes: [Change]
    /// Whether the tick clears the conversation.
    let clears: Bool
  }

  static let pendingRows: [PendingRow] = [
    PendingRow(testDescription: "nothing", changes: [], clears: true),
    PendingRow(testDescription: "a start of the same conversation", changes: [.restart], clears: true),
    PendingRow(testDescription: "a turn", changes: [.turn], clears: false),
    PendingRow(testDescription: "the user's /clear", changes: [.nativeClear("n1")], clears: false),
    PendingRow(testDescription: "the user's /clear, then a turn", changes: [.nativeClear("n1"), .turn], clears: false),
    PendingRow(
      testDescription: "a /clear that names no Claude session id, then a turn", changes: [.nativeClear(nil), .turn],
      clears: false),
    PendingRow(
      testDescription: "the user's /resume into another conversation", changes: [.nativeResume("n1")], clears: false),
    PendingRow(
      testDescription: "the user's /resume into another conversation and back",
      changes: [.nativeResume("n1"), .nativeResume("c-\(chat)")], clears: true),
  ]

  /// The user's clear names the conversation as it was at the request. A turn there, the user's `/clear`, and the
  /// user's `/resume` into another conversation each end the request, so the tick keeps the conversation that the
  /// pane shows. The request was made after five turns, so a turn count that starts again stays under it.
  @Test(arguments: pendingRows) func aWaitingClearLapsesWhenTheConversationChanges(_ row: PendingRow) throws {
    try withChat { service, _ in
      var seconds: Int64 = 0
      func turn() throws {
        try service.chatEvent("UserPromptSubmit", at: seconds + 1, ["prompt": "go"])
        try service.chatEvent("Stop", at: seconds + 2)
        seconds += 2
      }
      func start(_ source: String, _ conversation: String?) throws {
        seconds += 1
        try service.chatStart(source, conversation: conversation, at: seconds)
      }
      try start("startup", "c-\(chat)")
      for _ in 0..<5 { try turn() }
      service.requestClear()

      for change in row.changes {
        switch change {
        case .turn: try turn()
        case .nativeClear(let id): try start("clear", id)
        case .nativeResume(let id): try start("resume", id)
        case .restart: try start("resume", "c-\(chat)")
        }
      }
      let shown = try #require(service.chatConversation)
      // One second on, neither the idle limit nor the stale limit has passed, so only the user's request can clear.
      let now = t0 + (seconds + 1) * 1000
      service.queue.sync { service.clearOperatorChatIfDue(now: now) }

      let resets = try service.store.events(session: chat, kinds: [ConversationReset.event])
      #expect(resets.count == (row.clears ? 1 : 0))
      #expect((service.chatConversation == shown) == !row.clears)
      #expect(service.queue.sync { service.entries[chat]?.clearRequest } == nil)
    }
  }

  // MARK: Who can clear

  enum ClearSender: Sendable, CaseIterable {
    case app, unverified, host
  }

  /// sbd takes the clear only from the app or its own code. Every other client, a terminal included, reaches sbd
  /// with the fields that `attributed` sets on an unverified request, and a host's client reaches `HostScope`. sbd
  /// refuses both and keeps the conversation. Each refusal names the app, which is the one place that clears, and
  /// no terminal command, because a terminal on this Mac gets the same refusal.
  @Test(arguments: ClearSender.allCases)
  func onlyTheAppClearsTheChat(_ sender: ClearSender) throws {
    try withChat { service, _ in
      let old = try #require(service.chatConversation)
      let request = Request(op: "operator-clear", args: [:])

      let refusal: String?
      switch sender {
      case .app: refusal = service.handle(request).error
      case .unverified: refusal = service.handle(try service.attributed(request, by: .unverified)).error
      case .host:
        let error = #expect(throws: APIError.self) {
          try HostScope.authorize(request, site: .host("mini"), sessions: [])
        }
        refusal = error?.description
      }

      #expect((service.chatConversation == old) == (sender != .app))
      guard sender != .app else {
        #expect(refusal == nil)
        return
      }
      let text = try #require(refusal)
      #expect(text.hasSuffix("only you can start a new task in the Operator chat, from the Switchboard app"), "\(text)")
      for advice in ["sb operator clear", "terminal", "outside Claude Code", "this Mac", "Run it"] {
        #expect(!text.localizedCaseInsensitiveContains(advice), "\(text)")
      }
    }
  }
}
