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

  /// The chat's events of `kinds` since its Claude conversation last changed, oldest first, among the events that
  /// mark a change. The conversation changes at a `conversation-reset`, at the user's `/clear` in the pane, and at a
  /// `SessionStart` that names another Claude session id than the one before it, as a `/resume` in the pane does. It
  /// runs on the state queue.
  private func eventsSinceConversationChanged(_ id: String, kinds: [String]) throws -> ArraySlice<Event> {
    let events = try store.events(session: id, kinds: kinds + [ConversationReset.event, "SessionStart"])
    var conversation: String?
    var first = 0
    for (index, event) in events.enumerated() {
      switch event.kind {
      case ConversationReset.event:
        first = index + 1
        conversation = event.data["to"]?.string
      case "SessionStart":
        let started = event.data["session_id"]?.string
        let moved = started != nil && conversation != nil && started != conversation
        if moved || event.data["source"]?.string == "clear" { first = index + 1 }
        conversation = started ?? conversation
      default:
        break
      }
    }
    return events[first...]
  }

  /// The session that a `child` event of the chat names, or nil for another event. A removed session keeps its name.
  private func taskSession(_ event: Event) -> TaskSession? {
    guard event.kind == "child", let child = event.data["child"]?.string else { return nil }
    return TaskSession(id: child, name: entries[child]?.session.name ?? removedNames[child] ?? child)
  }

  /// The sessions that the chat started since its Claude conversation last changed, oldest first. It runs on the
  /// state queue.
  func sessionsSinceClear(_ id: String) throws -> [TaskSession] {
    try eventsSinceConversationChanged(id, kinds: ["child"]).compactMap(taskSession)
  }

  /// Records `task-done` on the chat with `summary` and the sessions that it started since its last clear. It runs
  /// on the state queue.
  @discardableResult
  func recordTaskDone(_ id: String, summary: String) throws -> TaskDone {
    let sessions = try sessionsSinceClear(id)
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

  /// Writes the chat's `task-done` at the Stop of the Operator's own turn, when the chat started a session since
  /// the Operator's latest prompt, the log holds no `task-done` since that prompt, and no card is open. The caller
  /// passes no subagent's Stop. The latest prompt is the Operator's last `UserPromptSubmit` in the log since the
  /// conversation last changed. A subagent's prompt does not count. sbd writes nothing when the log holds no such
  /// prompt or the store refused the latest one. `promptID` is the Stop's `prompt_id`, which Claude Code also sends on
  /// the `UserPromptSubmit` of the same turn. sbd writes nothing unless the latest prompt has the same `prompt_id`,
  /// so a Stop whose prompt never reached sbd ends no task. Two events without a `prompt_id` match, as older Claude
  /// versions send none. A session that started before the latest prompt gets no summary:
  /// one that started between two turns, in a turn that the user interrupted, or before a prompt that the user
  /// typed in the pane while the turn ran. A `task-done` since the prompt is the chat's `finish_task` or the summary
  /// that sbd wrote at an earlier Stop, so sbd writes at most one summary for a prompt. The summary names the
  /// sessions that started since the prompt. sbd reads the log, because the facts forget when a turn started at a
  /// subagent's Stop, a task that the user's next message reopened, and a session that left the chat. It runs on
  /// the state queue.
  func endTaskAfterTurn(_ id: String, promptID: String?) {
    guard let e = entries[id], !e.facts.promptOpen, !e.promptUnstored else { return }
    logFailure("can't end the Operator chat's task") {
      let events = try eventsSinceConversationChanged(id, kinds: ["child", TaskDone.event, "UserPromptSubmit"])
      guard let prompt = events.lastIndex(where: { $0.kind == "UserPromptSubmit" && !$0.fromSubagent }),
        events[prompt].data["prompt_id"]?.string == promptID
      else { return }
      let turn = events[(prompt + 1)...]
      let started = turn.compactMap(taskSession)
      guard !started.isEmpty, !turn.contains(where: { $0.kind == TaskDone.event }) else { return }
      try recordTaskDone(id, summary: OperatorChat.startedSummary(started.map(\.name)))
    }
  }

  static let operatorClearRefusal = "only you can start a new task in the Operator chat, from the Switchboard app"

  /// The `operator-clear` request, which starts a new task in the chat: a fresh conversation, now or once claude has
  /// exited. Only the user sends it. It answers the chat's summary and whether the conversation is fresh yet. It runs
  /// on the state queue.
  func operatorClear(_ args: JSON) throws -> JSON {
    try requireUser(args, Self.operatorClearRefusal)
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

  /// The state that `sb get` shows for the session `id`, or nil once sbd no longer holds it. It runs on the state
  /// queue.
  func shownState(_ id: String, now: Int64) -> AttentionState? {
    entries[id].map { shown(id, evaluate($0.session, $0.facts, now: now), now: now).state }
  }

  func recentTasks(limit: Int) throws -> [OperatorTask] {
    guard limit > 0, let id = keptSessionID(.operatorChat, quiet: true) else { return [] }
    let now = nowMs()
    return try store.events(session: id, kinds: [TaskDone.event], limit: limit, newest: true).reversed()
      .compactMap(TaskDone.init).map { task in
        OperatorTask(
          t: task.t, summary: task.summary,
          sessions: task.sessions.map { s in
            OperatorTask.Started(
              id: s.id, name: entries[s.id]?.session.name ?? s.name, state: shownState(s.id, now: now))
          })
      }
  }

  /// Clears the chat's context when the user asked for it, or when its task has sat without a message for long
  /// enough, as `OperatorChat.clearDue` decides. Nothing clears while `OperatorChat.clearBlocker` names a reason. A
  /// terminal that shows the chat keeps its claude running for an automatic clear. It runs on the state queue.
  func clearOperatorChatIfDue(now: Int64) {
    guard let id = keptSessionID(.operatorChat, quiet: true), let e = entries[id] else { return }
    logFailure("can't start a fresh conversation for \(id)") {
      if e.clearRequest != nil { return try continueRequestedReset(id, now: now) }
      guard OperatorChat.clearBlocker(e.facts, messageOnItsWay: e.hasMessageOnItsWay) == nil,
        let reason = OperatorChat.clearDue(e.facts, now: now, settings: operatorChatSettings)
      else { return }
      try resetConversation(id, now: now, viewBlocks: true, reason: reason)
    }
  }

  /// The digest that a new conversation of the chat starts with, as `OperatorChat.startText` writes it. Its Inbox
  /// count is the number of items that `sb triage` lists. Its defaults are the values that `spawn` gives a new
  /// session, which sbd read when it started. It runs on the state queue.
  func operatorChatStartDigest(_ id: String, _ session: Session) -> String {
    let everything = summaries(for: RequestOrigin(site: session.siteKey))
    let all = everything.filter { !$0.kind.runsInManagerFolder }
    var digest = OperatorChat.StartDigest()
    for s in all { digest.counts[s.state, default: 0] += 1 }
    digest.inbox = Triage.order(everything).count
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
    digest.model = config.model
    digest.branchPrefix = config.branchPrefix
    digest.autoMode = defaultAutoMode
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
