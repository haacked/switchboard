import Foundation
import SwitchboardCore

extension Service {
  /// Starts a fresh operator conversation when `ConversationReset.due` says so for the `operator` settings. It runs
  /// on the state queue.
  func rotateOperatorIfDue(now: Int64) {
    guard let id = operatorID(quiet: true) else { return }
    logFailure("can't start a fresh conversation for \(id)") {
      try resetConversation(id, now: now, viewBlocks: true) { e in
        let settings = tickOperatorSettings()
        return ConversationReset.due(
          e.facts, created: e.session.created, now: now, maxTurns: settings.maxTurns,
          resetEverySeconds: settings.resetEverySeconds)
      }
    }
  }

  /// Starts a fresh conversation for the session `id` when `due` says so and nothing in flight needs the current
  /// one. A running claude must be quiet, and sbd stops it. When `viewBlocks` is true, a terminal that shows the
  /// session keeps claude running. Once claude has exited, sbd gives the session a new Claude session id and launches
  /// nothing. The next message then starts claude with `--session-id` on the new id. A message that arrives first
  /// keeps the old conversation until the next quiet tick. A conversation without a turn since its last reset is
  /// already fresh, unless the user asked. `reason` goes on the `conversation-reset` event. It throws when the store
  /// can't keep the new conversation. It runs on the state queue.
  func resetConversation(
    _ id: String, now: Int64, viewBlocks: Bool, reason: OperatorChat.ClearReason? = nil,
    due: (Entry) -> Bool = { _ in true }
  ) throws {
    guard let e = entries[id], e.session.host == nil, reason == .user || e.facts.turnsSinceReset > 0,
      ConversationReset.blocker(waits: e.session.waits ?? [], facts: e.facts) == nil,
      canTakeNotice(e, now: now), e.pending.isEmpty, e.mcpRelaunch == nil, e.resumeLaunch == nil,
      e.facts.codeModeRetry == nil
    else { return }
    guard due(e) else { return }
    switch claudeState(id) {
    case .running(let pid):
      let jobs = backgroundJobs(pid, in: processes(of: id))
      var input = stopInput(e, jobs: jobs, now: now)
      if !viewBlocks { input.attached = false }
      // A job's process exits shortly before claude starts the turn that reports it.
      guard stopPolicy.isQuiet(input), e.facts.subagents.isEmpty, !e.facts.exiting,
        now - e.lastJobSeen >= StopPolicy.capJobGraceMs
      else { return }
      logFailure("can't stop \(id) for a fresh conversation") {
        try stop(id, reason: "its conversation restarts")
      }
    case .stopped:
      try newConversation(id, reason: reason)
    case .starting, .unknown:
      return
    }
  }

  /// Gives the stopped session `id` a new Claude session id and records `conversation-reset`. The new id and the event
  /// that keeps the old id owned are stored together, or neither changes and it throws the store's error. It clears
  /// the session's `clearRequest`, and empties the session's stopped Claude pane. It runs on the state queue.
  private func newConversation(_ id: String, reason: OperatorChat.ClearReason?) throws {
    guard let e = entries[id] else { return }
    var session = e.session
    session.claudeSessionId = UUID().uuidString.lowercased()
    var data: [String: JSON] = [
      "from": .string(e.session.claudeSessionId), "to": .string(session.claudeSessionId),
      "turns": .number(Double(e.facts.turnsSinceReset)),
    ]
    if let reason { data["reason"] = .string(reason.rawValue) }
    try store.save(session)
    do {
      try recordStored(id, ConversationReset.event, .object(data))
    } catch {
      try? store.save(e.session)
      throw error
    }
    entries[id]?.session = session
    entries[id]?.clearRequest = nil
    // The session's view shows the stopped pane until claude starts again. Without this, the view would show the
    // conversation that the reset ended.
    logFailure("can't empty \(session.name)'s pane after its reset") {
      let terminals = try site(of: id).terminals()
      let pane = paneName(id, .claude)
      if terminals.isDead(pane) == true { try terminals.clearScreen(pane) }
    }
  }

  /// Starts a fresh conversation for the session `id` because the user asked, now when claude is stopped and once it
  /// has exited otherwise. The request keeps until then, and the tick and the next launch carry it out. It throws the
  /// reason when something in flight needs the current conversation. It throws, and keeps no request, when the store
  /// can't keep the new conversation. It runs on the state queue.
  func requestFreshConversation(_ id: String, now: Int64) throws {
    guard let e = entries[id] else { throw APIError("no session \(id)") }
    if let blocker = clearBlocker(e) { throw APIError("can't start a new task while \(blocker)") }
    entries[id]?.clearRequest = e.conversationMark
    do {
      try continueRequestedReset(id, now: now)
    } catch {
      entries[id]?.clearRequest = nil
      throw APIError("can't start a new task: \(error)")
    }
  }

  /// What keeps the user from starting a fresh conversation in `e` now, or nil when nothing does. The Operator
  /// chat's summary shows it beside New Task. It runs on the state queue.
  func clearBlocker(_ e: Entry) -> String? {
    OperatorChat.clearBlocker(e.facts, messageOnItsWay: e.hasMessageOnItsWay)
      ?? ConversationReset.blocker(waits: e.session.waits ?? [], facts: e.facts)
  }

  /// Carries out the user's request for a fresh conversation. The user clears from the chat's own view, so a view
  /// that shows the session does not keep claude running. It throws as `resetConversation` does. It runs on the
  /// state queue.
  func continueRequestedReset(_ id: String, now: Int64) throws {
    guard clearRequested(id) else { return }
    try resetConversation(id, now: now, viewBlocks: false, reason: .user)
  }

  /// Carries out the user's request for a fresh conversation before a launch, so the message that starts claude
  /// starts the fresh conversation. A launch runs only while claude is stopped. It throws, and keeps the request,
  /// when the store can't keep the new conversation, so the user's message fails instead of resuming the
  /// conversation that the user cleared. It runs on the state queue.
  func applyRequestedResetBeforeLaunch(_ id: String) throws {
    guard clearRequested(id) else { return }
    do {
      try newConversation(id, reason: .user)
    } catch {
      throw APIError("can't start the fresh conversation that you asked for in \(mention(id)): \(error)")
    }
  }

  /// Carries out the user's request for a fresh conversation before a launch that answers no request, such as a
  /// queued start. When the store can't keep the new conversation, it drops the request and logs the error, so the
  /// launch resumes the current conversation and delivers the messages that wait for it. It runs on the state queue.
  func applyRequestedResetOrDrop(_ id: String) {
    let applied = logFailure("dropped the fresh conversation that the user asked for in \(id)") {
      try applyRequestedResetBeforeLaunch(id)
    }
    if !applied { entries[id]?.clearRequest = nil }
  }

  /// Whether the user's request for a fresh conversation still holds. The request names the conversation as it was.
  /// A turn that started since ran in that conversation, and a `/clear` or a `/resume` in the pane left it, so the
  /// request lapses and the current conversation stays. It runs on the state queue.
  private func clearRequested(_ id: String) -> Bool {
    guard let e = entries[id], let request = e.clearRequest else { return false }
    guard request.stillHolds(at: e.conversationMark) else {
      entries[id]?.clearRequest = nil
      logLine(
        "dropped the fresh conversation that the user asked for in \(id), because a turn started there since or "
          + "the pane moved to another conversation")
      return false
    }
    return true
  }

  /// config.json's `operator` settings for the tick. sbd reads the file again only when its modification time
  /// changes, because the tick asks every second. A config.json that doesn't decode leaves the settings that sbd
  /// started with, and logs nothing, so a broken file does not log a line per tick.
  func tickOperatorSettings() -> OperatorSettings {
    let modified = (try? FileManager.default.attributesOfItem(atPath: home.config))?[.modificationDate] as? Date
    if let cached = cachedOperatorSettings, cached.modified == modified { return cached.settings }
    let settings = (try? home.readConfig().operator) ?? config.operator
    cachedOperatorSettings = (modified, settings)
    return settings
  }
}
