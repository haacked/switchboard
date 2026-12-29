import Foundation

@testable import SwitchboardCore
@testable import SwitchboardService

/// The failures of sbd that have an issue and that the random runs found, by how each happens. A record names the steps
/// that lead to the failure and not only its symptom, so another cause of the same symptom matches none.
///
/// The violation's property, whether claude reported its start, who ended it, and the last event that says whether
/// claude runs tell the records apart. The order matters twice. `lost` looks for a paste that sbd never settled before
/// it looks at claude's end, because sbd can stop that claude later. `twice` looks for the event that sent the message
/// again before it looks for the user's Enter, because the user can press Enter in the same run.
///
/// The times and the kinds of hooks here are literals. A constant of sbd would change together with sbd, and the record
/// would then match the loss that the change causes. What a record reads of sbd's own state only takes a match away.
enum LifecycleKnownFailure: String, CaseIterable, Sendable {
  case lostStart = "#1248: sbd never pastes into a claude whose SessionStart it missed"
  case lostStartAfterPaste = "#1248: such a claude stopped after a paste, and nothing starts it again"
  case localPause = "#1249: a pause stops a claude on this Mac that has not submitted its message"
  case hostPauseBehindAnother = "#1249: a pause on a host sees only that claude submitted another message"
  case hostPauseBehindFailedPaste = "#1249: a pause on a host sees only that the paste of another message failed"
  case hostPauseAfterRestart = "#1249: a pause on a host stops a claude 5 minutes after a restart of sbd"
  case leftInBox = "#1250: sbd's own text stays in the prompt box and blocks the queue"
  case enteredByUser = "#1250: the user presses Enter on sbd's text, and sbd pastes it again"
  case heldReadPrompt = "#1251: a pause queues a prompt that claude read while sbd missed its hooks"
  case trustReadPrompt = "#1251: the end of a trust card queues a prompt that claude read"
  case unrecordedLaunch = "#1252: sbd died before it recorded a launch, and never finds that claude"
  case refusedLaunch = "#1252: the store refused a launch's event, and a restart never finds that claude"
  case unrecordedLaunchPaste = "#1252: sbd never settles a paste into such a claude on a host"
  case resumeBeforeStart = "#1253: sbd died between a resume's message and the start"
  case userStop = "#1254: the user's stop drops a message that claude has not submitted"
  case ownExit = "#1254: claude exits with a message that it has not submitted"
  case idleStop = "#1254: the idle stop drops a message that claude has held for over 10 seconds"
  case capStop = "#1254: the live cap drops a message that claude has held for over 10 seconds"
  case unrecordedStop = "#1254: sbd stopped claude and could not record why"
  case lateEnd = "#1206: the SessionEnd of a host's earlier claude hides the one that runs"
  case lateHookBeforePause = "#1206: a late hook makes a pause take the launch's prompt for read"
  case lateStart = "#1206: a late SessionStart lets sbd paste before claude's own start"
  case waitSaveRefused = "#1145: the store refused to close a wait, so it resolves again after a restart"
  case waitSaveCrash = "#1145: sbd died before it closed a wait, so it resolves again"
  case pauseAtLeftTrustDialog = "#1256: a pause stops claude after the trust dialog, while the dialog's card is open"
  case lostStartAnswer = "#1257: a host's answer to a start got lost, and sbd sends the launch's prompt again"
  case trustAgain = "#955: claude exits at a trust dialog that showed again before sbd read it"
}

/// What the world, the faults, and sbd's log say at the check that found a violation.
struct LifecycleEvidence: Sendable {
  struct SessionState: Sendable {
    var isHosted = false
    var history = SimHistory()
    var log: [Event] = []
    var queued: [String] = []
    /// What struck the session's own writes and commands, sbd, or, for a session on the host, the link.
    var strikes: [SimStrike] = []
    /// The screen and the prompt box of the claude that runs, or nil when none does.
    var screen: SimScreen?
    var box = ""
    /// Whether sbd takes claude for live, and whether it has the SessionStart of the last launch.
    var isLive = false
    var hasStart = false
    /// Whether sbd counts the session toward the live cap.
    var holdsSlot = false
  }

  var sessions: [String: SessionState]
  var liveCap: Int?
  /// When each sbd after the first one started.
  var restarts: [Int64]
  /// The id of the log's newest event at each restart, by the time of the restart.
  var newestEvents: [Int64: Int64]

  func known(_ v: LifecycleViolation) -> LifecycleKnownFailure? {
    guard let s = sessions[v.session] else { return nil }
    if v.property == .stuck { return stuck(v.session, s) }
    guard let token = v.token ?? MessageToken.all(in: v.detail).first else { return nil }
    switch v.property {
    case .stuck: return nil
    case .lost: return lost(token, s)
    case .twice: return twice(token, s)
    case .restart:
      return v.detail.hasPrefix(LifecycleViolation.openPaste) && hasUnsettledPaste(token, s)
        ? .unrecordedLaunchPaste : nil
    }
  }

  // MARK: A queue that nothing moves

  private func stuck(_ id: String, _ s: SessionState) -> LifecycleKnownFailure? {
    if s.screen != nil || s.holdsSlot { return blocked(s) }
    if isLostStartAfterPaste(s) { return .lostStartAfterPaste }
    // The session waits for a slot of its computer. Each claude that holds one must have a cause, because any other
    // gives its slot up. Only the user can move a claude at another screen.
    guard let liveCap else { return nil }
    let holders = sessions.sorted { $0.key < $1.key }.map(\.value).filter { $0.holdsSlot && $0.isHosted == s.isHosted }
    let causes = holders.filter { $0.screen ?? .box == .box }.map(blocked)
    return holders.count >= liveCap && !causes.contains(nil) ? causes.first ?? nil : nil
  }

  /// Why sbd neither pastes into the session's last claude nor starts another one.
  private func blocked(_ s: SessionState) -> LifecycleKnownFailure? {
    guard let launch = s.history.launches.last, launch.reported else { return nil }
    let missing = unrecorded(launch, s)
    guard launch.ended == nil else { return s.isHosted && missing == .unrecordedLaunch ? missing : nil }
    guard s.screen == .box else { return nil }
    if !s.box.isEmpty {
      return !s.queued.isEmpty && s.box == launch.pastes.filter { isLeft($0, s) }.map(\.text).joined()
        ? .leftInBox : nil
    }
    let events = log(of: launch, s)
    if s.isLive {
      guard !s.hasStart, !s.queued.isEmpty, let missed = missedStart(s, events) else { return nil }
      return events.contains { $0.kind == "pasting" && $0.t >= missed } ? nil : .lostStart
    }
    if let end = events.last(where: { $0.kind == "SessionEnd" }) { return isLate(end, s) ? .lateEnd : nil }
    return missedStart(s, events) == nil ? nil : missing
  }

  /// `Service.noteEarlyExit` starts no claude again "once sbd began a paste during the launch".
  private func isLostStartAfterPaste(_ s: SessionState) -> Bool {
    guard let launch = s.history.launches.last, let ended = launch.ended, launch.reported, !s.hasStart else {
      return false
    }
    let events = log(of: launch, s)
    return missedStart(s, events) != nil && events.contains { $0.kind == "pasting" }
      && !events.contains { $0.kind == "sent" && $0.t > ended }
  }

  /// From when on sbd has not known that the last launch's claude started, or nil when it knows. A hook that the store
  /// of this Mac refused stays in memory until the restart.
  private func missedStart(_ s: SessionState, _ events: ArraySlice<Event>) -> Int64? {
    guard !events.contains(where: { $0.kind == "SessionStart" && !isLate($0, s) }),
      let hook = s.history.hooks.last(where: { $0.name == "SessionStart" && $0.launch == s.history.launches.count })
    else { return nil }
    // The hook of a host can wait in the spool before sbd reads it.
    let isRefused = s.isHosted && s.strikes.contains { Self.refusesHook.contains($0.effect) && $0.t >= hook.t }
    return hook.isLost || isRefused ? restarts.first { $0 >= hook.t } ?? hook.t : nil
  }

  private static let refusesHook = ["refused SessionStart", "refused INSERT INTO host_events", "refused COMMIT"]

  // MARK: A message that is gone

  private func lost(_ token: String, _ s: SessionState) -> LifecycleKnownFailure? {
    if hasUnsettledPaste(token, s) { return .unrecordedLaunchPaste }
    guard let i = s.history.launches.lastIndex(where: { $0.unsubmitted.contains(token) }) else {
      return isResumeBeforeStart(token, s) ? .resumeBeforeStart : nil
    }
    let launch = s.history.launches[i]
    let events = log(of: launch, s)
    let stop = events.first { $0.kind == "stopped" && $0.data["pid"]?.int == launch.pid }
    let reason = stop?.data["reason"]?.string
    let paste = launch.pastes.last { $0.text.contains(token) }
    guard paste.map({ allowsPaste($0, of: token, launch, s) }) ?? allowsLaunch(launch, with: token, s),
      stop.map({ allowsStop($0, of: launch, with: token, s) }) ?? true
    else { return nil }
    guard launch.reported else { return lostBeforeStart(token, launch, s, events, stop: stop) }

    let had: Int64
    if let paste {
      let isDelivered =
        s.log.contains { $0.kind == "delivered" && $0.t >= paste.t && $0.data.text.contains(token) }
        || refuses("delivered", after: paste.t, s)
      guard isDelivered, paste.entered != nil || paste.enteredTooLate else { return nil }
      had = paste.t
    } else {
      // sbd counts from the SessionStart that it has when it stops claude.
      had = events.first { $0.kind == "SessionStart" && $0.id < stop?.id ?? .max && !isLate($0, s) }?.t ?? launch.began
    }
    guard let stopped = launch.stoppedAt else { return .ownExit }
    guard let stop, let reason else {
      let isAnswerLost = s.strikes.contains {
        $0.effect == "lost answer of kill that ran" && $0.t >= stopped && $0.t <= stopped + 1000
      }
      return crashes(after: stopped, s) || refuses("stopped", after: stopped, s) || isAnswerLost ? .unrecordedStop : nil
    }
    // sbd counts a message as on its way for 10 seconds. For a paste they start again when a turn ends or sbd restarts.
    let turnEnds = events.filter { $0.id < stop.id && ["Stop", "idle"].contains($0.kind) }.map(\.t)
    let since = paste == nil ? had : (turnEnds + restarts.filter { $0 <= stopped }).reduce(had, max)
    let heldLong = stopped - since > 10_000
    switch reason {
    case "paused": return pause(launch, s, events, had: had, stop: stop)
    case "asked": return .userStop
    case _ where reason.hasPrefix("idle for "):
      let activity = events.last { $0.id < stop.id && (Self.hookKinds + ["sent"]).contains($0.kind) }?.t
      return heldLong && stop.t - (activity ?? launch.began) >= 900_000 ? .idleStop : nil
    case _ where reason.hasPrefix("the live cap of "): return heldLong && isCapFull(at: stopped, s) ? .capStop : nil
    default: return nil
    }
  }

  /// `StopPolicy.pauseStopDue` has one rule for this Mac, one for a host's claude that sbd confirmed, and one for a
  /// claude that sent no hook since sbd's start.
  private func pause(
    _ launch: SimHistory.Launch, _ s: SessionState, _ events: ArraySlice<Event>, had: Int64, stop: Event
  ) -> LifecycleKnownFailure? {
    let hooks = events.filter { $0.id < stop.id && Self.hookKinds.contains($0.kind) }
    // sbd can read a hook of a host from the spool after the restart, and the hook then keeps its older time.
    if let restart = restarts.last(where: { $0 >= launch.began && $0 <= stop.t }),
      !hooks.contains(where: {
        $0.id > newestEvents[restart] ?? .max && $0.kind == "SessionStart" && $0.data["source"]?.string == "startup"
      })
    {
      let quiet = stop.t - max(restart, hooks.last?.t ?? restart)
      guard quiet >= 300_000 else { return nil }
      return s.isHosted ? .hostPauseAfterRestart : .localPause
    }
    guard s.isHosted else { return .localPause }
    // sbd keeps one mark for all messages on their way. `pasting` sets it, and the other two clear it.
    let last = events.last { $0.id < stop.id && ["pasting", "UserPromptSubmit", "requeued"].contains($0.kind) }
    switch last?.kind {
    case "UserPromptSubmit":
      return launch.submits.contains { $0.t >= had && $0.t <= stop.t } ? .hostPauseBehindAnother : nil
    case "requeued":
      let text = last?.data["text"]
      let failed = events.last {
        $0.id < last?.id ?? 0 && $0.kind == "pasting" && $0.t >= had && $0.data["text"] == text
      }
      guard let failed, !isPaused(before: failed, s), failsPaste(at: failed.t, s) else { return nil }
      return .hostPauseBehindFailedPaste
    default: return nil
    }
  }

  /// Whether the claudes on the session's computer filled the live cap.
  private func isCapFull(at t: Int64, _ s: SessionState) -> Bool {
    let running = sessions.values.filter { other in
      other.isHosted == s.isHosted
        && other.history.launches.contains { $0.began <= t && $0.ended ?? .max >= t }
    }
    return liveCap.map { running.count >= $0 } ?? false
  }

  /// Whether the last pause before the event had not ended. `Service.endPause` saves the session without the pause and
  /// then records `unpaused`, so a pause whose `unpaused` event is missing has ended too when a fault struck that write.
  private func isPaused(before event: Event, _ s: SessionState) -> Bool {
    guard let last = s.log.last(where: { $0.id < event.id && ["paused", "unpaused"].contains($0.kind) }),
      last.kind == "paused"
    else { return false }
    return !s.strikes.contains {
      last.t...event.t ~= $0.t && ["crash at the write of unpaused", "refused unpaused"].contains($0.effect)
    }
  }

  private func lostBeforeStart(
    _ token: String, _ launch: SimHistory.Launch, _ s: SessionState, _ events: ArraySlice<Event>, stop: Event?
  ) -> LifecycleKnownFailure? {
    if let stop {
      guard stop.data["reason"]?.string == "paused", launch.prompt.contains(token) else { return nil }
      if events.contains(where: { $0.id < stop.id && isLate($0, s) }) { return .lateHookBeforePause }
      let card = events.filter { ["trust_dialog", "trust_closed"].contains($0.kind) }
      guard launch.trustRead, launch.endScreen == .box, let opened = card.last(where: { $0.id < stop.id }),
        opened.kind == "trust_dialog", let closed = card.first(where: { $0.id > stop.id })
      else { return nil }
      return closed.data["left"]?.bool == true ? .pauseAtLeftTrustDialog : nil
    }
    if let pasting = events.firstIndex(where: { $0.kind == "pasting" && $0.data.text.contains(token) }) {
      return events[..<pasting].contains { $0.kind == "SessionStart" && isLate($0, s) } ? .lateStart : nil
    }
    return launch.prompt.contains(token) && !launch.stopped && launch.trustRead && launch.endScreen == .trust
      && events.last { ["trust_dialog", "trust_closed"].contains($0.kind) }?.data["left"]?.bool == true
      ? .trustAgain : nil
  }

  private func isResumeBeforeStart(_ token: String, _ s: SessionState) -> Bool {
    guard !s.history.launches.contains(where: { $0.prompt.contains(token) || $0.pasted.contains(token) }),
      let i = s.log.lastIndex(where: { $0.kind == "sent" && $0.data.text.contains(token) }), i > 0,
      s.log[i].data["delivery"]?.string == "resumed", s.log[..<i].last?.kind == "unpaused"
    else { return false }
    return crashes(after: s.log[i].t, s)
  }

  // MARK: A message that arrives twice

  private func twice(_ token: String, _ s: SessionState) -> LifecycleKnownFailure? {
    waitAgain(token, s) ?? readPrompt(token, s) ?? (isStartAnswerLost(token, s) ? .lostStartAnswer : nil)
      ?? (isEnteredByUser(token, s) ? .enteredByUser : nil)
  }

  /// sbd takes a start whose answer it missed as failed, so it records no launch and queues the prompt again.
  private func isStartAnswerLost(_ token: String, _ s: SessionState) -> Bool {
    s.isHosted
      && s.history.launches.contains { launch in
        launch.prompt.contains(token) && !log(of: launch, s).contains(where: isLaunch)
          && s.strikes.contains { $0.t == launch.began && Self.losesStart.contains($0.effect) }
      }
  }

  /// The one command that starts claude in a pane that exists begins with `set-option`.
  private static let losesStart = ["lost answer of new-session that ran", "lost answer of set-option that ran"]

  /// Each `sent` event of a wait after the first one comes after a restart, because the store still had the wait. sbd
  /// saves the session without the wait in the same turn as the `sent` event.
  private func waitAgain(_ token: String, _ s: SessionState) -> LifecycleKnownFailure? {
    let sent = s.log.filter { $0.kind == "sent" && $0.data["resends"] == nil && $0.data.text.contains(token) }
    let noted = s.log.filter { $0.data["wait"]?["note"]?.string == token }
    let closed = noted.filter { $0.kind == "wait-resolved" }
    // sbd can die between the save of a wait and its `wait` event.
    guard sent.count > 1, noted.contains(where: { ["wait", "wait-resolved"].contains($0.kind) }) else { return nil }
    var isRefused = false
    for (before, after) in zip(sent, sent.dropFirst()) {
      guard let restart = restarts.first(where: { $0 >= before.t }), restart <= after.t else { return nil }
      if s.strikes.contains(where: {
        before.t...before.t + Self.turnMs ~= $0.t && Self.refusesSave.contains($0.effect)
      }) {
        isRefused = true
      } else if closed.contains(where: { $0.id > before.id && $0.id < after.id }) || !crashes(after: before.t, s) {
        return nil
      }
    }
    return isRefused ? .waitSaveRefused : .waitSaveCrash
  }

  private static let refusesSave = ["refused INSERT OR REPLACE INTO sessions", "refused COMMIT"]

  /// sbd puts a launch's prompt back because it saw no hook since the launch, although claude submitted that prompt.
  private func readPrompt(_ token: String, _ s: SessionState) -> LifecycleKnownFailure? {
    for launch in s.history.launches where launch.prompt.contains(token) {
      guard let read = launch.submits.first(where: { $0.text.contains(token) })?.t,
        let recorded = log(of: launch, s).firstIndex(where: isLaunch)
      else { continue }
      // The prompt stays the latest that sbd knows of until the log has another launch.
      let events = s.log[(recorded + 1)...].prefix { !isLaunch($0) }
      let isPutBack = { (event: Event) in event.t >= read && event.data.text.contains(token) }
      // Only a SessionStart closes the card.
      if events.prefix(while: { $0.kind != "SessionStart" }).contains(where: {
        $0.kind == "trust_closed" && $0.data["left"] == nil && isPutBack($0)
      }) {
        return .trustReadPrompt
      }
      let unseen = events.prefix { !Self.hookKinds.contains($0.kind) }
      if let held = unseen.first(where: {
        $0.kind == "sent" && $0.data["held"]?.bool == true && $0.data["first"]?.bool == true && isPutBack($0)
      }),
        unseen.contains(where: {
          $0.id > held.id && $0.kind == "stopped" && $0.data["reason"]?.string == "paused"
        })
      {
        return .heldReadPrompt
      }
    }
    return nil
  }

  private func isEnteredByUser(_ token: String, _ s: SessionState) -> Bool {
    s.history.launches.flatMap(\.pastes).contains { paste in
      guard paste.text.contains(token), paste.entered?.byUser == true, isCutOff(paste, s),
        let requeued = s.log.first(where: {
          $0.kind == "requeued" && $0.t >= paste.t && $0.data.text.contains(token)
        }), let sent = requeued.data["sent"]?.int
      else { return false }
      return s.queued.contains(paste.text)
        || s.log.contains { $0.kind == "pasting" && $0.id > requeued.id && $0.data["sent"]?.int == sent }
    }
  }

  // MARK: What sbd decides without another bug

  // Each rule is a check that sbd makes before it hands claude a message or stops claude. A loss that breaks one comes
  // from another bug, however the claude ended. A rule judges by what sbd knew then: its log in the order of the ids,
  // and the events that the store refused.

  /// The checks of `Service.readyForPaste` and `Service.startPaste`, and the read of the prompt box in `Service.paste`.
  private func allowsPaste(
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
  private func allowsLaunch(_ launch: SimHistory.Launch, with token: String, _ s: SessionState) -> Bool {
    guard launch.prompt.contains(token) else { return false }
    let events = log(of: launch, s)
    guard let start = events.first(where: isLaunch) ?? events.first else { return true }
    return !isPaused(before: start, s) && !hasQueue(before: start, without: token, s)
  }

  /// The checks of `Service.enforcePause`, `StopPolicy.isQuiet`, and `StopPolicy.capOrder`.
  private func allowsStop(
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
    return !isOnlyInMemory(Self.turnEnds, from: last.t, to: t, s)
  }

  /// Whether claude runs, and reported its start 1.5 seconds before `t` or earlier.
  private func isSettled(
    _ launch: SimHistory.Launch, _ events: [Event], at t: Int64, _ s: SessionState
  ) -> Bool {
    if isOnlyInMemory(["SessionStart", "running"], from: launch.began, to: t, s) { return true }
    let folded = events.filter { $0.t <= t }
    guard let start = folded.last(where: { $0.kind == "SessionStart" }), t - start.t >= 1500 else { return false }
    return folded.last { ["SessionStart", "running", "SessionEnd", "stopped", "exited"].contains($0.kind) }
      .map { ["SessionStart", "running"].contains($0.kind) } ?? false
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

  /// Whether the store refused an event of these kinds, and sbd still knew it at `end`. sbd forgets it at a restart. A
  /// refused hook of a host stays in the spool, and sbd doesn't take it in.
  private func isOnlyInMemory(_ kinds: [String], from start: Int64, to end: Int64, _ s: SessionState) -> Bool {
    let effects = kinds.filter { !s.isHosted || !Self.hookKinds.contains($0) }.map { "refused \($0)" }
    return s.strikes.contains { strike in
      strike.t >= start && strike.t <= end && effects.contains(strike.effect)
        && !restarts.contains { $0 >= strike.t && $0 <= end }
    }
  }

  // MARK: The parts of the records

  /// The session's events from the launch until the next one.
  private func log(of launch: SimHistory.Launch, _ s: SessionState) -> ArraySlice<Event> {
    let next = s.history.launches.first { $0.began > launch.began }?.began ?? .max
    return s.log.drop { $0.t < launch.began }.prefix { $0.t < next }
  }

  /// The hooks that the simulated claude runs.
  private static let hookKinds = ["SessionStart", "UserPromptSubmit", "Stop", "Notification", "SessionEnd"]

  private func isLaunch(_ event: Event) -> Bool { event.kind == "started" || event.kind == "resumed" }

  /// Why the store has no event of the launch. `Service.startClaude` records the launch in the same turn of the state
  /// queue as tmux's start, so only a crash or a refused write can come between them. sbd keeps a refused event in
  /// memory until it restarts.
  private func unrecorded(_ launch: SimHistory.Launch, _ s: SessionState) -> LifecycleKnownFailure? {
    guard !log(of: launch, s).contains(where: isLaunch) else { return nil }
    let isRefused = refuses("started", after: launch.began, s) || refuses("resumed", after: launch.began, s)
    guard crashes(after: launch.began, s) else {
      return isRefused && restarts.contains { $0 > launch.began } ? .refusedLaunch : nil
    }
    return isRefused ? nil : .unrecordedLaunch
  }

  /// The longest work of one turn of sbd's state queue. Each command and each write takes a few milliseconds.
  private static let turnMs: Int64 = 20

  /// Whether sbd died in the work that it did at `t`.
  private func crashes(after t: Int64, within ms: Int64 = Self.turnMs, _ s: SessionState) -> Bool {
    s.strikes.contains { $0.t >= t && $0.t <= t + ms && $0.effect.hasPrefix("crash ") }
  }

  /// Whether the store refused an event of the kind that follows `t` within a second.
  private func refuses(_ kind: String, after t: Int64, _ s: SessionState) -> Bool {
    s.strikes.contains { $0.t >= t && $0.t <= t + 1000 && $0.effect == "refused \(kind)" }
  }

  private func hasUnsettledPaste(_ token: String, _ s: SessionState) -> Bool {
    guard s.isHosted, let launch = s.history.launches.last(where: { $0.pasted.contains(token) }),
      unrecorded(launch, s) == .unrecordedLaunch,
      let last = s.log.last(where: {
        ["pasting", "requeued", "delivered", "delivery_unknown"].contains($0.kind) && $0.data.text.contains(token)
      })
    else { return false }
    return last.kind == "pasting" && crashes(after: last.t, within: Self.enterMs, s)
  }

  /// Whether the paste's text still waits for an Enter that sbd did not get to press.
  private func isLeft(_ paste: SimHistory.Paste, _ s: SessionState) -> Bool {
    paste.entered == nil && isCutOff(paste, s)
  }

  /// Whether sbd ended before it pressed Enter, or a fault took that Enter or the answer of the paste.
  private func isCutOff(_ paste: SimHistory.Paste, _ s: SessionState) -> Bool {
    failsPaste(at: paste.t, s)
      || s.strikes.contains { strike in
        paste.t...paste.t + Self.enterMs ~= strike.t
          && ["crash ", "restart", "link lost"].contains(where: strike.effect.hasPrefix)
      }
  }

  /// Whether a fault took a command of the paste, or its answer.
  private func failsPaste(at t: Int64, _ s: SessionState) -> Bool {
    s.strikes.contains { strike in
      t - 1...t + 1000 ~= strike.t && ["send-keys", "paste-buffer"].contains { strike.effect.contains($0) }
    }
  }

  /// `TerminalHost.paste` waits 300 ms before it presses Enter.
  private static let enterMs: Int64 = 310

  /// Whether a host's claude of an earlier launch ran the hook that the event records. sbd measures the host's clock
  /// again at each connection, so its times can be a few milliseconds off.
  private func isLate(_ event: Event, _ s: SessionState) -> Bool {
    guard s.isHosted, let hook = s.history.hooks.first(where: { $0.name == event.kind && abs($0.t - event.ranAt) <= 5 })
    else { return false }
    return s.history.launches.dropFirst(hook.launch).contains { $0.began <= event.t }
  }
}

extension LifecycleViolation {
  static let openPaste = "sbd never finds out whether claude got"
}

extension LifecycleEvidence {
  init(_ run: LifecycleRun) {
    sessions = Dictionary(uniqueKeysWithValues: run.sessions.map { ($0, SessionState($0, run)) })
    (liveCap, restarts, newestEvents) = (run.liveCap, run.restartTimes, run.newestEvents)
  }
}

extension LifecycleEvidence.SessionState {
  init(_ id: String, _ run: LifecycleRun) {
    isHosted = run.world.hosted.contains(id)
    history = run.world.history[id] ?? SimHistory()
    log = run.events(id)
    queued = run.queued(id)
    let isOnHost = isHosted
    strikes = run.world.faults.strikes.filter { ($0.session ?? id) == id && (isOnHost || $0.effect != "link lost") }
    if let claude = run.world.claude(id) { (screen, box) = (claude.screen, claude.box) }
    guard let service = run.service else { return }
    service.queue.sync {
      guard let entry = service.entries[id] else { return }
      (isLive, hasStart) = (entry.facts.live, entry.facts.startedSinceLaunch)
      holdsSlot = service.liveEntries(onHost: entry.session.host).contains { $0.session.id == id }
    }
  }
}
