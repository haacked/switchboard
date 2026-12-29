import Foundation

@testable import SwitchboardCore
@testable import SwitchboardService

// MARK: What sbd decides without another bug

extension LifecycleEvidence {
  // Each rule is a check that sbd makes before it hands claude a message or stops claude. A loss that breaks one comes
  // from another bug, however the claude ended. A rule judges by what sbd knew then: its log in the order of the ids,
  // and the events that the store refused.

  /// The checks of `Service.readyForPaste` and `Service.startPaste`, and the read of the prompt box in `Service.paste`.
  func allowsPaste(
    _ paste: SimHistory.Paste, of token: String, _ launch: SimHistory.Launch, _ s: SessionState
  ) -> Bool {
    let t = paste.decided
    guard
      let pasting = s.log.last(where: { $0.kind == "pasting" && $0.t <= paste.t && $0.data.text.contains(token) })
    else { return false }
    let events = log(of: launch, s).filter { $0.id < pasting.id }
    return paste.readEmpty && !isPaused(before: pasting, s) && !turnRuns(before: pasting, at: t, s)
      && isSettled(launch, events, at: t, s) && !hasFlight(launch, events, at: t, s)
  }

  /// The checks of `Service.deliver` and `Service.launch`. The message of a resume goes through `deliver` too.
  func allowsLaunch(_ launch: SimHistory.Launch, with token: String, _ s: SessionState) -> Bool {
    guard launch.prompt.contains(token) else { return false }
    let events = log(of: launch, s)
    guard let start = events.first(where: isLaunch) ?? events.first else { return true }
    return !isPaused(before: start, s) && !hasQueue(before: start, without: token, s)
  }

  /// The checks of `Service.enforcePause`, `StopPolicy.isQuiet`, and `StopPolicy.capOrder`.
  func allowsStop(
    _ stop: Event, of launch: SimHistory.Launch, with token: String, _ s: SessionState
  ) -> Bool {
    switch stop.data["reason"]?.string {
    case "asked": return true
    case "paused":
      let resumed = s.log.last { $0.id < stop.id && $0.kind == "unpaused" }?.t ?? 0
      let isUnrecorded = s.strikes.contains {
        $0.t >= resumed && $0.t <= stop.t && Self.hidesPause.contains($0.effect)
      }
      guard isPaused(before: stop, s) || isUnrecorded else { return false }
      // sbd knows each turn of a claude that it launched itself. On this Mac a pause also stops claude in a turn.
      let isConfirmed = !restarts.contains { $0 >= launch.began && $0 <= stop.t }
      return !(s.isHosted && isConfirmed && turnRuns(before: stop, at: stop.t, s))
    default: return !isPaused(before: stop, s) && !hasQueue(before: stop, without: token, s)
    }
  }

  /// `Service.applyPause` saves the pause, sets an option of the pane, and then records `paused`.
  private static let hidesPause = [
    "refused paused", "crash at the write of paused", "crash before set-option", "crash after set-option",
  ]

  private static let turnEnds = ["Stop", "idle", "Notification", "SessionEnd", "stopped", "exited"]

  private func turnRuns(before event: Event, at t: Int64, _ s: SessionState) -> Bool {
    let last = s.log.last {
      guard $0.id < event.id, $0.t <= t else { return false }
      return $0.kind == "Notification"
        ? $0.data["notification_type"]?.string == "idle_prompt"
        : $0.kind == "UserPromptSubmit" || Self.turnEnds.contains($0.kind)
    }
    guard let last, last.kind == "UserPromptSubmit" else { return false }
    // sbd tries to store a refused `Stop` of an earlier turn again just before it stores the prompt.
    return !isOnlyInMemory(Self.turnEnds, from: last.t + 1, to: t, s)
  }

  /// Whether sbd took claude for running, and had its start from 1.5 seconds before `t` or earlier. sbd counts from the
  /// newest SessionStart that it knows, and a `running` event only says that claude runs. An event that the store
  /// refused counts like a stored one while sbd has it in memory.
  private func isSettled(
    _ launch: SimHistory.Launch, _ events: [Event], at t: Int64, _ s: SessionState
  ) -> Bool {
    let folded = events.filter { $0.t <= t }
    let starts = [
      folded.last { $0.kind == "SessionStart" }?.t, memoryTime(["SessionStart"], from: launch.began, to: t, s),
    ].compactMap { $0 }
    guard let start = starts.max(), t - start >= 1500 else { return false }
    let last = folded.last { ["SessionStart", "running", "SessionEnd", "stopped", "exited"].contains($0.kind) }
    if let refused = memoryTime(["SessionStart", "running"], from: launch.began, to: t, s),
      last.map({ $0.t <= refused }) ?? true
    {
      return true
    }
    return last.map { ["SessionStart", "running"].contains($0.kind) } ?? false
  }

  /// Whether another message was on its way to claude for less than 10 seconds.
  private func hasFlight(
    _ launch: SimHistory.Launch, _ events: [Event], at t: Int64, _ s: SessionState
  ) -> Bool {
    var since: Int64?
    for event in events where event.t <= t || event.kind == "pasting" {
      switch event.kind {
      case "started", "resumed": since = event.data["prompt"]?.string?.isEmpty == false ? event.t : nil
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
    guard let since, t - since < 10_000 else { return false }
    return !isOnlyInMemory(["UserPromptSubmit", "requeued"], from: since, to: t, s)
  }

  /// Whether a message other than the token's waited in the session's queue.
  private func hasQueue(before event: Event, without token: String, _ s: SessionState) -> Bool {
    var queue: Set<Int> = []
    for earlier in s.log where earlier.id < event.id {
      let isOther = !earlier.data.text.contains(token)
      switch earlier.kind {
      case "sent" where isOther && ["queued", "pasted"].contains(earlier.data["delivery"]?.string):
        queue.insert(Int(earlier.id))
      case "requeued" where isOther: if let sent = earlier.data["sent"]?.int { queue.insert(sent) }
      case "pasting", "delivered", "delivery_unknown": if let sent = earlier.data["sent"]?.int { queue.remove(sent) }
      default: break
      }
    }
    return !queue.isEmpty
  }

  /// Whether the store refused an event of these kinds, and sbd still knew it at `end`.
  private func isOnlyInMemory(_ kinds: [String], from start: Int64, to end: Int64, _ s: SessionState) -> Bool {
    memoryTime(kinds, from: start, to: end, s) != nil
  }

  /// When the store last refused an event of these kinds that sbd still knew at `end`. sbd forgets it at a restart. A
  /// refused hook of a host stays in the spool, and sbd doesn't take it in.
  private func memoryTime(_ kinds: [String], from start: Int64, to end: Int64, _ s: SessionState) -> Int64? {
    let effects = kinds.filter { !s.isHosted || !Self.hookKinds.contains($0) }.map { "refused \($0)" }
    return s.strikes.last { strike in
      strike.t >= start && strike.t <= end && effects.contains(strike.effect)
        && !restarts.contains { $0 >= strike.t && $0 <= end }
    }?.t
  }
}
