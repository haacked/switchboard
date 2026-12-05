import Foundation
import SwitchboardCore

extension Service {
  /// Starts a fresh operator conversation when `ConversationReset.due` says so for the `operator` settings. It runs
  /// on the state queue.
  func rotateOperatorIfDue(now: Int64) {
    guard let id = operatorID(quiet: true) else { return }
    resetConversation(id, now: now, viewBlocks: true) { e in
      let settings = tickOperatorSettings()
      return ConversationReset.due(
        e.facts, created: e.session.created, now: now, maxTurns: settings.maxTurns,
        resetEverySeconds: settings.resetEverySeconds)
    }
  }

  /// Starts a fresh conversation for the session `id` when `due` says so and nothing in flight needs the current
  /// one. A running claude must be quiet, and sbd stops it. When `viewBlocks` is true, a terminal that shows the
  /// session keeps claude running. Once claude has exited, sbd gives the session a new Claude session id and launches
  /// nothing. The next message then starts claude with `--session-id` on the new id. A message that arrives first
  /// keeps the old conversation until the next quiet tick. It runs on the state queue.
  func resetConversation(_ id: String, now: Int64, viewBlocks: Bool, due: (Entry) -> Bool) {
    guard let e = entries[id], e.session.host == nil, e.facts.turnsSinceReset > 0,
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
      // The new id and the event that keeps the old id owned are stored together, or neither changes.
      var session = e.session
      session.claudeSessionId = UUID().uuidString.lowercased()
      do {
        try store.save(session)
        do {
          try recordStored(
            id, ConversationReset.event,
            [
              "from": .string(e.session.claudeSessionId), "to": .string(session.claudeSessionId),
              "turns": .number(Double(e.facts.turnsSinceReset)),
            ])
        } catch {
          try? store.save(e.session)
          throw error
        }
      } catch {
        logLine("can't start a fresh conversation for \(id): \(error)")
        return
      }
      entries[id]?.session = session
    case .starting, .unknown:
      return
    }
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
