import Foundation

@testable import SwitchboardCore
@testable import SwitchboardService

// MARK: What sbd decides without another bug

extension LifecycleEvidence {
  // Each rule is a check that sbd makes before it hands claude a message or stops claude. A loss that breaks one comes
  // from another bug, however the claude ended. A rule judges by sbd's log in the order of the ids, and only while the
  // log is what sbd knew. sbd keeps an event that the store refused in memory until it restarts.
  //
  // After the store refused a write of a session, a match for that session no longer checks whether sbd was allowed to
  // paste, launch or stop, until sbd restarts. For a pause, the check comes back only with the next stored pause or
  // resume.
  //
  // sbd takes a message out of its queue for a paste before the log says so. So a launch is not checked against the
  // queue when a paste of the session was open at the moment that tmux started claude. A paste that puts its message
  // back also clears sbd's mark of a message on its way, and no event says so. So the prompt of such a launch does not
  // count as on its way.
  //
  // A refused write is the session's when it, or a write before it in the transaction that the store then rolls back,
  // names the session. Only a write that the store refused before sbd decided counts. sbd has decided when it takes a
  // message for a paste, when tmux starts claude, and when it ends claude. A restart is the start of the load that the
  // running sbd finished, so what the store refused during a load that threw came before it.
  //
  // What the simulated world says, such as whether sbd found the prompt box empty, is checked always.

  /// The checks of `Service.readyForPaste` and `Service.startPaste`, and the read of the prompt box in `Service.paste`.
  func allowsPaste(
    _ paste: SimHistory.Paste, of token: String, _ launch: SimHistory.Launch, _ s: SessionState
  ) -> Bool {
    let t = paste.decided
    guard paste.readEmpty,
      let pasting = s.log.last(where: { $0.kind == "pasting" && $0.t <= paste.t && $0.data.text.contains(token) }),
      isPaused(log(before: pasting, s), at: pasting.t, s) != true
    else { return false }
    if lacksEvents(at: t, s) { return true }
    let events = log(of: launch, s).filter { $0.id < pasting.id }
    return !turnRuns(log(before: pasting, s), at: t) && isSettled(events, at: t) && !hasFlight(launch, events, at: t)
  }

  /// The checks of `Service.deliver` and `Service.launch`. The message of a resume goes through `deliver` too. sbd had
  /// decided when tmux started claude, so the launch is judged then, also when the log has its event. What the store
  /// refused after that, such as the save of the start, took nothing from what sbd knew.
  func allowsLaunch(_ launch: SimHistory.Launch, with token: String, _ s: SessionState) -> Bool {
    guard launch.prompt.contains(token) else { return false }
    let start = log(of: launch, s).first(where: isLaunch)
    let before = start.map { log(before: $0, s) } ?? s.log.filter { $0.t < launch.began }
    let t = launch.began
    let isBehind = lacksEvents(at: t, s) || launch.pasteOpen == true
    return isPaused(before, at: t, s) != true && (isBehind || !hasQueue(before, without: token))
  }

  /// The checks of `Service.enforcePause`, `StopPolicy.isQuiet`, and `StopPolicy.capOrder`.
  func allowsStop(
    _ stop: Event, of launch: SimHistory.Launch, with token: String, _ s: SessionState
  ) -> Bool {
    let before = log(before: stop, s)
    // sbd had decided when it ended claude, which is before it recorded the stop.
    let t = launch.stops.last { $0 <= stop.t } ?? stop.t
    let paused = isPaused(before, at: t, s)
    let isBehind = lacksEvents(at: t, s)
    switch stop.data["reason"]?.string {
    case "asked": return true
    case "paused":
      guard paused != false else { return false }
      // sbd knows each turn of a claude that it launched itself. On this Mac a pause also stops claude in a turn.
      let isConfirmed = !restarts.contains { $0 >= launch.began && $0 <= stop.t }
      return !(s.isHosted && isConfirmed && !isBehind && turnRuns(before, at: stop.t))
    default: return paused != true && (isBehind || !hasQueue(before, without: token))
    }
  }

  private func log(before event: Event, _ s: SessionState) -> [Event] { s.log.filter { $0.id < event.id } }

  /// Whether the store refused a write of the session since sbd last started. The log then lacks what sbd knew at `t`.
  private func lacksEvents(at t: Int64, _ s: SessionState) -> Bool {
    let started = restarts.last { $0 <= t } ?? 0
    return s.strikes.contains { $0.t >= started && $0.t <= t && $0.effect.hasPrefix("refused ") }
  }

  /// Whether the last pause before `t` had not ended, or nil when the log can't say. `Service.applyPause`,
  /// `Service.putBack` and `Service.endPause` save the session's row and record the event in separate writes. After a
  /// crash, or after the store refused one of those writes, the row can say another thing than the log. A restart
  /// loads the row, so only the next stored `paused` or `unpaused` event ends the doubt.
  func isPaused(_ before: [Event], at t: Int64, _ s: SessionState) -> Bool? {
    let last = before.last { ["paused", "unpaused"].contains($0.kind) }
    let isInDoubt = s.strikes.contains {
      $0.t >= last?.t ?? 0 && $0.t <= t && ($0.effect.hasPrefix("crash ") || Self.pauseWrites.contains($0.effect))
    }
    return isInDoubt ? nil : last?.kind == "paused"
  }

  private static let pauseWrites = [
    "refused paused", "refused unpaused", "refused INSERT OR REPLACE INTO sessions", "refused COMMIT",
  ]

  private static let turnEnds = ["Stop", "idle", "Notification", "SessionEnd", "stopped", "exited"]

  private func turnRuns(_ before: [Event], at t: Int64) -> Bool {
    let last = before.last {
      guard $0.t <= t else { return false }
      return $0.kind == "Notification"
        ? $0.data["notification_type"]?.string == "idle_prompt"
        : $0.kind == "UserPromptSubmit" || Self.turnEnds.contains($0.kind)
    }
    return last?.kind == "UserPromptSubmit"
  }

  private static let claudeRuns = ["SessionStart", "running"]
  private static let claudeEnds = ["SessionEnd", "stopped", "exited"]

  /// Whether sbd took claude for running, and had its start from 1.5 seconds before `t` or earlier. A `running` event
  /// only says that claude runs.
  private func isSettled(_ events: [Event], at t: Int64) -> Bool {
    let folded = events.filter { $0.t <= t }
    guard let start = folded.last(where: { $0.kind == "SessionStart" })?.t, t - start >= 1500 else { return false }
    let last = folded.last { (Self.claudeRuns + Self.claudeEnds).contains($0.kind) }
    return Self.claudeRuns.contains(last?.kind ?? "")
  }

  /// Whether another message was on its way to claude for less than 10 seconds. sbd keeps one mark for all of them.
  private func hasFlight(_ launch: SimHistory.Launch, _ events: [Event], at t: Int64) -> Bool {
    var since: Int64?
    for event in events where event.t <= t || event.kind == "pasting" {
      switch event.kind {
      case "started", "resumed":
        let marks = event.data["prompt"]?.string?.isEmpty == false && launch.pasteOpen != true
        since = marks ? event.t : nil
      case "SessionStart": since = since.map { _ in event.t }
      case "UserPromptSubmit", "requeued": since = nil
      case "pasting":
        // A new sbd counts from the event, because the time of the decision is lost.
        since =
          restarts.contains { $0 >= event.t && $0 <= t }
          ? event.t : launch.pastes.first { $0.t >= event.t && $0.text == event.data["text"]?.string }?.decided
      default: break
      }
    }
    return since.map { t - $0 < 10_000 } ?? false
  }

  /// Whether a message other than the token's waited in the queue that sbd rebuilds from the log. `SessionReplay`
  /// decides which events put a message in the queue and which take one out. The queue does not depend on the session
  /// that the replay evaluates.
  private func hasQueue(_ before: [Event], without token: String) -> Bool {
    let session = Session(id: "", name: "", cwd: "", claudeSessionId: "", created: 0)
    return SessionReplay.replaying(before, session: session).pending.contains { !$0.text.contains(token) }
  }
}
