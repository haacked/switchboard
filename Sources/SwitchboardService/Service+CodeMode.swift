import Foundation
import SwitchboardCore

/// A resume that claude refuses because the conversation started in Code Mode and Code Mode is off now.
extension Service {
  /// Reads the dead Claude pane of each resume whose claude exited before SessionStart, once per launch, and records
  /// the Code Mode refusal that it finds. It captures the panes off the state queue.
  func noteCodeModeRefusals() {
    let now = nowMs()
    func due(_ id: String) -> Entry? {
      guard let e = entries[id],
        CodeModeRefusal.shouldRead(e.facts, session: e.session, checked: e.codeModeChecked, now: now),
        claudeState(id) == .stopped
      else { return nil }
      return e
    }
    let reads: [(id: String, pane: String, launch: Int64, site: any SessionSite)] = queue.sync {
      // The retry launches claude, which the tick does not do while a shared MCP server starts. The window outlasts
      // that start, so a later tick still reads the pane.
      guard !mcpStarting(now: now) else { return [] }
      return entries.keys.sorted().compactMap { id in
        guard let launch = due(id)?.facts.lastLaunch, let site = try? site(of: id) else { return nil }
        return (id, paneName(id, .claude), launch, site)
      }
    }
    guard !reads.isEmpty else { return }
    let screens = reads.map { s in (s, Result { try s.site.deadScreen(s.pane) }) }
    queue.sync {
      for (s, screen) in screens {
        guard due(s.id)?.facts.lastLaunch == s.launch else { continue }
        // A host that didn't answer may answer the next tick's read. Any other failure counts as a read.
        if case .failure(let error) = screen, error is HostUnread { continue }
        entries[s.id]?.codeModeChecked = s.launch
        if let text = try? screen.get(),
          let cause = CodeModeRefusal(screen: text, deadMessage: Service.stoppedPaneMessage)
        {
          recordCodeModeRefusal(s.id, cause, launchedAt: s.launch)
        }
      }
    }
  }

  /// Puts the refused launch's prompt back at the front of the queue and records `code_mode_refused`. A launch that
  /// had Code Mode off makes later launches turn it on and resumes again. A launch that had it on already, or a
  /// refusal that Code Mode on can't fix, leaves the session in Needs you with the reason.
  func recordCodeModeRefusal(_ id: String, _ cause: CodeModeRefusal, launchedAt: Int64) {
    guard let e = entries[id] else { return }
    let first = e.session.codeMode != true
    var retry = first && cause.retryCanHelp
    let prompt = requeueLaunchPrompt(id, e.facts.lastLaunchPrompt)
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
    guard retry else { return }
    let trigger = e.facts.lastResumeTrigger ?? .pending
    do {
      try launch(id, prompt: nil, trigger: trigger)
    } catch {
      logLine("\(id): can't resume with Code Mode on: \(error)")
      // The tick launches claude again for the queued message, although the refused claude never started.
      entries[id]?.resumeLaunch = trigger
    }
  }
}
