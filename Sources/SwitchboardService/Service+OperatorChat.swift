import Foundation
import SwitchboardCore

/// The Operator chat: the one conversation that the user always has, for asking Switchboard to start and manage
/// sessions. `plans/operator-chat.md` in the notes repo describes it.
extension Service {
  /// config.json's `operatorChat`, as `currentConfig` reads it, so that a change reaches the chat's next start.
  var operatorChatSettings: OperatorChatSettings { currentConfig?.operatorChat ?? config.operatorChat }

  /// Gives the operator its new name once. An operator that an older sbd named Operator becomes Follow-through, so
  /// that the Operator chat can take the name. Its id addresses its waits, schedules, reports, and events, so they
  /// stay. It runs at start, before any request can create the chat.
  func migrateOperatorName() {
    for e in entries.values where e.session.kind == .operator && e.session.name == Manager.operatorChatName {
      let id = e.session.id
      if let other = entries.values.first(where: { $0.session.id != id && $0.session.name == Manager.operatorName }) {
        logLine(
          "renaming the operator \(id) to \(Manager.operatorName), which \(other.session.id) also has. "
            + "Rename \(other.session.id) so that `sb get \(Manager.operatorName)` finds the operator")
      }
      do {
        try update(id) { $0.name = Manager.operatorName }
        record(id, "renamed", ["name": .string(Manager.operatorName), "from": .string(Manager.operatorChatName)])
      } catch {
        logLine("can't rename the operator \(id) to \(Manager.operatorName): \(error)")
      }
    }
  }

  /// The session that a message in `args` goes to. A reserved name always means its kind's session, which the send
  /// creates when none exists, as `sb schedule` does. The Manager guide and the Operator chat hand standing work to
  /// the operator by name. A host's request names an id by now, so it never creates a session here. Only the user
  /// writes to the Operator chat, so a Claude's message to it is refused before sbd creates or wakes the chat. It runs
  /// on the state queue.
  func messageTarget(_ args: JSON, by author: MessageAuthor) throws -> String {
    if let ref = args["session"]?.string, let kind = Manager.reservedKind(named: ref) {
      if kind == .operatorChat, author == .claude { throw APIError(Self.operatorChatSendRefusal) }
      return try ensureKept(kind)
    }
    let id = try lookup(args)
    if author == .claude { try refuseOnOperatorChat(id, Self.operatorChatSendRefusal) }
    return id
  }

  /// Refuses a request on the Operator chat with `refusal`, which names what to do instead. It runs on the state
  /// queue.
  func refuseOnOperatorChat(_ id: String, _ refusal: @autoclosure () -> String) throws {
    guard entries[id]?.session.kind == .operatorChat else { return }
    throw APIError(refusal())
  }

  // MARK: Tasks

  /// The sessions that the chat started since its last `conversation-reset`, oldest first. It runs on the state queue.
  func sessionsSinceClear(_ id: String) throws -> [(t: Int64, session: TaskSession)] {
    let events = try store.events(session: id, kinds: ["child", ConversationReset.event])
    let lastClear = events.lastIndex { $0.kind == ConversationReset.event }.map { $0 + 1 } ?? 0
    return events[lastClear...].compactMap { event in
      guard let child = event.data["child"]?.string else { return nil }
      return (event.t, TaskSession(id: child, name: entries[child]?.session.name ?? child))
    }
  }

  /// Records `task-done` on the chat with `summary` and the sessions that it started since its last clear. It runs on
  /// the state queue.
  @discardableResult
  func recordTaskDone(_ id: String, summary: String) throws -> TaskDone {
    let sessions = try sessionsSinceClear(id).map(\.session)
    let event = try recordStored(id, TaskDone.event, TaskDone.data(summary: summary, sessions: sessions))
    return TaskDone(t: event.t, summary: summary, sessions: sessions)
  }

  /// The `finish-task` request, which the chat's `finish_task` tool sends when its task is complete. Only the chat
  /// sends it, as `caller` names it. It runs on the state queue.
  func finishTask(_ args: JSON) throws -> JSON {
    guard let caller = args["caller"]?.string, entries[caller]?.session.kind == .operatorChat else {
      throw APIError("finish_task works only in the Operator chat")
    }
    guard let summary = OperatorChat.summary(args["summary"]?.string ?? "") else {
      throw APIError("finish_task needs a summary of the task in one line")
    }
    return try JSON(encoding: recordTaskDone(caller, summary: summary))
  }

  /// Ends the chat's task after a turn that started a session, when no card is open and the model did not call
  /// `finish_task` in the turn. `turnStarted` is the time that the turn started. sbd writes the summary from the
  /// sessions that the turn started. It runs on the state queue.
  func endTaskAfterTurn(_ id: String, turnStarted: Int64) {
    guard let facts = entries[id]?.facts, !facts.promptOpen, (facts.taskDone?.t ?? 0) < turnStarted,
      facts.spawned.contains(where: { (entries[$0]?.session.created ?? 0) >= turnStarted })
    else { return }
    logFailure("can't end the Operator chat's task") {
      let started = try sessionsSinceClear(id).filter { $0.t >= turnStarted }
      guard !started.isEmpty else { return }
      try recordTaskDone(id, summary: OperatorChat.startedSummary(started.map(\.session.name)))
    }
  }

  /// The `operator-clear` request, which starts a new task in the chat: a fresh conversation, now or once claude has
  /// exited. Only the user sends it. It answers the chat's summary and whether the conversation is fresh yet. It runs
  /// on the state queue.
  func operatorClear(_ args: JSON) throws -> JSON {
    try requireUser(
      args, "only you can start a new task in the Operator chat, with sb operator clear outside Claude Code")
    guard let id = keptSessionID(.operatorChat) else {
      throw APIError("there is no Operator chat yet. Open it with: sb operator")
    }
    let before = entries[id]?.session.claudeSessionId
    try requestFreshConversation(id, now: nowMs())
    let after = summary(id)
    return ["session": try JSON(encoding: after), "cleared": .bool(after.claudeSessionId != before)]
  }

  /// The `operator-tasks` request: the chat's tasks, newest first, at most `limit` of them, each with the state of
  /// its sessions now. It runs on the state queue.
  func operatorTasks(_ args: JSON) throws -> JSON {
    try JSON(encoding: recentTasks(limit: args["limit"]?.int ?? Int.max))
  }

  func recentTasks(limit: Int) throws -> [OperatorTask] {
    guard limit > 0, let id = keptSessionID(.operatorChat, quiet: true) else { return [] }
    return try store.events(session: id, kinds: [TaskDone.event], limit: limit, newest: true).reversed()
      .compactMap(TaskDone.init).map { task in
        OperatorTask(
          t: task.t, summary: task.summary,
          sessions: task.sessions.map { s in
            let entry = entries[s.id]
            return OperatorTask.Started(
              id: s.id, name: entry?.session.name ?? s.name, state: entry.map { $0.facts.lastState ?? .notStarted })
          })
      }
  }

  /// Clears the chat's context when the user asked for it, or when its task has sat without a message for long
  /// enough, as `OperatorChat.clearDue` decides. Nothing clears while `OperatorChat.clearBlocker` names a reason. A
  /// terminal that shows the chat keeps its claude running for an automatic clear. It runs on the state queue.
  func clearOperatorChatIfDue(now: Int64) {
    guard let id = keptSessionID(.operatorChat, quiet: true), let e = entries[id] else { return }
    if e.clearRequestTurns != nil { return continueRequestedReset(id, now: now) }
    guard OperatorChat.clearBlocker(e.facts, messageOnItsWay: e.hasMessageOnItsWay) == nil,
      let reason = OperatorChat.clearDue(e.facts, now: now, settings: operatorChatSettings)
    else { return }
    resetConversation(id, now: now, viewBlocks: true, reason: reason)
  }

  /// The digest that a new conversation of the chat starts with, as `OperatorChat.startText` writes it. It runs on
  /// the state queue.
  func operatorChatStartDigest(_ id: String, _ session: Session) -> String {
    let all = summaries(for: RequestOrigin(site: session.siteKey)).filter { !$0.kind.runsInManagerFolder }
    let settings = currentConfig ?? config
    var digest = OperatorChat.StartDigest()
    for s in all { digest.counts[s.state, default: 0] += 1 }
    digest.inbox = all.count { $0.triage != nil }
    do {
      digest.tasks = try recentTasks(limit: operatorChatSettings.recentTasks)
    } catch {
      logLine("can't read the Operator chat's tasks for its start digest: \(error)")
    }
    var seen = Set<String>()
    digest.repositories = all.sorted { ($0.created ?? 0) > ($1.created ?? 0) }
      .compactMap { $0.repository ?? $0.gitlabProject }.filter { seen.insert($0).inserted }
    let accounts = accountList()
    let accountNames = Dictionary(accounts.map { ($0.folder, $0.name) }) { first, _ in first }
    digest.projects = groups.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
      .map { .init(name: $0.name, account: $0.account.map { accountNames[$0] ?? $0 }) }
    digest.accounts = accounts
    digest.model = settings.model
    digest.branchPrefix = settings.branchPrefix
    digest.autoMode = settings.autoMode
    return OperatorChat.startText(digest)
  }

  static let operatorChatStays = "because it stays for your next request"

  static var operatorChatPauseRefusal: String {
    "the Operator chat can't be paused, because it holds no standing work. To hold the follow-through, pause "
      + "\(Manager.operatorName) with: sb pause \(Manager.operatorName)"
  }

  static var operatorChatDoneRefusal: String {
    "the Operator chat can't be marked done, \(operatorChatStays). Mark the sessions that it started done instead"
  }

  static var operatorChatRemovalRefusal: String {
    "the Operator chat can't be removed or ended, \(operatorChatStays). To stop its claude, run: "
      + "sb stop \(Manager.operatorChatName)"
  }

  static var operatorChatScheduleRefusal: String {
    "the Operator chat holds no schedules, because it holds no standing work. Add the schedule on "
      + "\(Manager.operatorName) instead, such as: sb schedule \(Manager.operatorName) --every 30m \"<prompt>\""
  }

  static var operatorChatWaitRefusal: String {
    "this wait would stay on the Operator chat, which holds no standing work. sbd hands a wait to "
      + "\(Manager.operatorName) when it resumes without --here or runs a --then action, such as --then report "
      + "--needs-you, and when it reads nothing of the chat. Name a PR with its repository, such as owner/repo#42, "
      + "not #42. Or set the wait on \(Manager.operatorName) itself: sb wait \(Manager.operatorName) <options>"
  }

  static var operatorChatSendRefusal: String {
    "only the user writes to the Operator chat, from the Switchboard app. To hand standing work to the background "
      + "session, send it to \(Manager.operatorName): sb send \(Manager.operatorName) \"<text>\""
  }
}
