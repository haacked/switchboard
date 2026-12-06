import Foundation
import SwitchboardCore

/// A resume that claude refuses because the conversation started in Code Mode and Code Mode is off now.
extension Service {
  /// Reads the dead Claude pane of each resume whose claude exited before SessionStart, once per launch, and records
  /// the Code Mode refusal that it finds. It captures the panes off the state queue. The tick launches the retry.
  func noteCodeModeRefusals() {
    let now = nowMs()
    let reads: [(id: String, pane: String, launch: Int64, site: any SessionSite)] = queue.sync {
      // The retry launches claude, which the tick does not do while a shared MCP server starts. The window outlasts
      // that start, so a later tick still reads the pane.
      guard !mcpStarting(now: now) else { return [] }
      return entries.keys.sorted().compactMap { id in
        guard let launch = codeModeReadDue(id, now: now), let site = try? site(of: id) else { return nil }
        return (id, paneName(id, .claude), launch, site)
      }
    }
    guard !reads.isEmpty else { return }
    let screens = reads.map { s in (s, Result { try s.site.deadScreen(s.pane) }) }
    queue.sync {
      for (s, screen) in screens where codeModeReadDue(s.id, now: now) == s.launch {
        noteDeadScreen(s.id, launch: s.launch, screen)
      }
    }
  }

  /// Reads the dead Claude pane of the session's last launch and records the refusal that it finds. A send or a
  /// start calls it before it launches claude, because the launch replaces the dead pane before the tick reads it.
  /// It reads on the state queue, unlike `noteCodeModeRefusals`, because the caller needs the result before it
  /// launches. The caller's launch is the retry. A host that doesn't answer the read leaves the pane unread.
  func noteCodeModeRefusalBeforeLaunch(_ id: String) {
    guard let launch = codeModeReadDue(id, now: nowMs(), window: false), let site = try? site(of: id) else { return }
    noteDeadScreen(id, launch: launch, Result { try site.deadScreen(paneName(id, .claude)) })
  }

  /// The last launch of the session when sbd reads its dead Claude pane for a Code Mode refusal, or nil.
  private func codeModeReadDue(_ id: String, now: Int64, window: Bool = true) -> Int64? {
    guard let e = entries[id],
      CodeModeRefusal.shouldRead(e.facts, session: e.session, checked: e.codeModeChecked, now: now, window: window),
      claudeState(id) == .stopped
    else { return nil }
    return e.facts.lastLaunch
  }

  /// Records the Code Mode refusal that the read of the launch's dead Claude pane found. A host that didn't answer
  /// may answer a later read. Any other failure counts as a read.
  func noteDeadScreen(_ id: String, launch: Int64, _ screen: Result<String, any Error>) {
    if case .failure(let error) = screen, error is HostUnread { return }
    entries[id]?.codeModeChecked = launch
    guard let text = try? screen.get(),
      let cause = CodeModeRefusal(screen: text, deadMessage: Service.stoppedPaneMessage)
    else { return }
    recordCodeModeRefusal(id, cause, launchedAt: launch)
  }

  /// Puts the refused launch's prompt back at the front of the queue and records `code_mode_refused`. A launch that
  /// had Code Mode off makes later launches turn it on, and `relaunchTrigger` then has the tick resume again. A launch
  /// that had it on already, or a refusal that Code Mode on can't fix, leaves the session in Needs you with the reason.
  func recordCodeModeRefusal(_ id: String, _ cause: CodeModeRefusal, launchedAt: Int64) {
    guard let e = entries[id] else { return }
    let first = e.session.codeMode != true
    var retry = first && cause.retryCanHelp
    let prompt = requeueLaunchPrompt(id, e.facts.lastLaunchPrompt, sent: e.launchSent)
    // The conversation needs Code Mode on whatever the cause, so a resume after the organization allows it succeeds.
    if first {
      do {
        try update(id) { $0.codeMode = true }
      } catch {
        logLine("\(id): can't turn Code Mode on for its resumes: \(error)")
        retry = false
      }
    }
    record(
      id, "code_mode_refused",
      .object([
        "cause": .string(cause.rawValue), "launch": .number(Double(launchedAt)), "retry": .bool(retry),
        "prompt": prompt.map(JSON.string) ?? .null,
      ]))
  }
}
