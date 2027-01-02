import Foundation
import SwitchboardCore

extension Service {
  /// The line that a dead Claude pane shows while the session isn't paused.
  static let stoppedPaneMessage =
    "Claude stopped. Switchboard resumes it when you open the session or send it a message."

  /// The line of a pane that sbd made while the session's start was queued. tmux doesn't rewrite the line when a pause
  /// drops the start or the start fails, so the line has to stay true then.
  static func queuedPaneMessage(_ agent: Agent) -> String {
    "\(agent.displayName) isn't running yet. It shows here once it starts."
  }

  /// The tick stops a paused session's claude at most this often.
  static let pauseStopMs: Int64 = 5_000

  /// How long the pause's stop waits after a tool call ends. Claude saves the call's result only after sbd answers the
  /// PostToolUse hook. A stop before that loses the result, and the resumed claude can run the command again. In 599
  /// calls, the result came at most 108 ms after the event.
  static let toolResultMs: Int64 = 500

  /// The line that a dead Claude pane shows while the session is paused.
  static func pausedPaneMessage(_ pause: Pause) -> String {
    "\(pause.line). Resume the session to start claude again."
  }

  /// Pauses the session or each session of the group that the request names. One session returns its summary.
  /// A group returns a `PauseReport`. It reads the condition once, before it pauses anything. `remindAfter` and a
  /// Slack condition work on one session only, because each member of a group would raise its own reminder or
  /// answer. `probed` is the Slack thread that `route` read for a Slack condition.
  func pauseRequest(_ args: JSON, probed: SlackThreadRef? = nil) throws -> JSON {
    let target = try pauseTargetToKeep(args)
    let (by, from) = try asker(args)
    let reason = try Pause.cleanReason(args["reason"]?.string)
    let message = args["message"]?.string.flatMap(nonBlank)
    let remindAfter = args["remindAfter"]?.string
    let now = nowMs()
    let condition = try args["until"]?.string.map { try Pause.parseUntil($0, now: now) }
    if let condition { try requireConditionInScope(condition, args) }
    let until = condition.map { condition in
      { try condition.makeWait(id: $0, waiter: $1, now: now, findSession: self.waitTarget) }
    }
    let pauseOne = { (id: String) throws -> PauseRow.Result in
      let pause = try self.buildPause(
        id, by: by, from: from, reason: reason, message: message, until: until, remindAfter: remindAfter,
        probed: probed, now: now)
      guard pause.itself == true else {
        try self.applyPause(id, pause)
        return .paused
      }
      try self.setAtTurnEnd(id, .pause(pause, requested: now))
      return .atTurnEnd
    }
    switch target {
    case .session(let id):
      try refuseOnOperatorChat(id, Self.operatorChatPauseRefusal)
      guard try pauseOne(id) == .atTurnEnd else { return try JSON(encoding: summary(id)) }
      var answer = try JSON(encoding: summary(id)).object ?? [:]
      answer["note"] = .string(Self.pauseAtTurnEndNote(id))
      return .object(answer)
    case .group(let group):
      if remindAfter != nil { throw APIError("--remind-after works on one session, not a project") }
      if condition?.surfacesAnswer == true { throw APIError("a Slack --until works on one session, not a project") }
      return try JSON(encoding: pauseGroup(group, condition: condition, now: now, pauseOne))
    }
  }

  /// The `pause-reminder` request, which sets the reminder of a paused session to `at`, a time that
  /// `Wait.parseTime` reads, or clears it with `clear`. It changes nothing else about the pause.
  func pauseReminderRequest(_ args: JSON) throws -> JSON {
    let at = args["at"]?.string
    let clear = args["clear"]?.bool == true
    return try editPause(args, event: "pause-reminder") { pause, _ in
      guard (at == nil) == clear else { throw APIError("pause-reminder takes at or clear, and not both") }
      guard let at else {
        (pause.remindAt, pause.remindAfter) = (nil, nil)
        return ["clear": true]
      }
      let reminder = try Pause.parseReminder(at, flag: "--remind-again", until: pause.until, now: nowMs())
      (pause.remindAt, pause.remindAfter) = (reminder.at, reminder.after)
      return ["at": .number(Double(reminder.at))]
    }
  }

  /// The `pause-keep-waiting` request, which drops the answer that sbd found for the Slack condition of a paused
  /// session. The condition's cursor stays at that answer, so only a later reply sets a new one. It changes nothing
  /// else about the pause.
  func pauseKeepWaitingRequest(_ args: JSON) throws -> JSON {
    try editPause(args, event: "pause-keep-waiting") { pause, name in
      guard let answer = pause.answer else { throw APIError("\(name) has no answer from Slack to keep waiting past") }
      pause.answer = nil
      return ["ts": .string(answer.ts)]
    }
  }

  /// Changes the pause of the session that the request names with `change`, which gets the pause and the session's
  /// name and returns the event's data. It stores the pause, sets the Claude pane's line from it, records `event`
  /// with the request's `by` and that data, and returns the session's summary. It refuses a session that isn't
  /// paused.
  private func editPause(
    _ args: JSON, event: String, _ change: (inout Pause, String) throws -> [String: JSON]
  ) throws -> JSON {
    let id = try lookup(args)
    let name = entries[id]!.session.name
    guard var pause = entries[id]!.session.pause else { throw APIError("\(name) isn't paused") }
    let by = try Author(parsing: args["by"]?.string)
    var data = try change(&pause, name)
    data["by"] = .string(by.rawValue)
    try update(id) { $0.pause = pause }
    setClaudeDeadMessage(id, Service.pausedPaneMessage(pause))
    record(id, event, .object(data))
    return try JSON(encoding: summary(id))
  }

  /// The number of judge calls on one candidate reply before sbd surfaces the reply without a judgment.
  static let slackJudgeTries = 3

  /// Judges the newest reply in the thread of the session's Slack condition that is neither yours nor a bot's and
  /// came after sbd set the condition and after its cursor. It runs at most one judge per session, and after a
  /// failed judgment it judges the same reply again at most once per `slack.pollSeconds`. It runs on the state queue.
  func considerSlackAnswer(_ id: String, _ condition: Wait, now: Int64) {
    guard let pause = entries[id]?.session.pause, pause.answer == nil, entries[id]?.slackJudge?.running != true,
      let reply = condition.newReply(thread: { slackThreads[$0] }),
      let thread = condition.replyThread.flatMap(SlackThreadRef.init(target:))
    else { return }
    var state =
      entries[id]?.slackJudge.flatMap { $0.condition == condition.id && $0.candidate == reply.header.ts ? $0 : nil }
      ?? SlackJudgeState(condition: condition.id, candidate: reply.header.ts)
    if let last = state.lastTry, now - last < Int64(config.slack.pollSeconds * 1000) { return }
    let ask = SlackJudge.Ask(
      channel: thread.channel, thread: thread.thread, after: condition.replyFloor, question: pause.reason)
    // Without usage left, no judge starts, and `lastTry` spaces the next attempt.
    state.running = startSlackJudge(id, condition: condition.id, candidate: reply.header, ask: ask, now: now)
    state.lastTry = now
    entries[id]?.slackJudge = state
  }

  /// Applies a judgment while the session still has the same Slack condition and no answer. An answer becomes the
  /// pause's answer. "Not an answer" moves the cursor past the candidate and every reply that the judge read, and
  /// records `pause-judged`. A failure records `pause-judged` too, and the `slackJudgeTries`th failure on the
  /// candidate makes it the answer with `judged` false. It runs on the state queue.
  func applySlackJudgment(
    _ id: String, condition: String, candidate: SlackPoll.Header, ask: SlackJudge.Ask,
    _ result: Result<SlackJudge.Judgment, SlackPoll.ReadError>
  ) {
    entries[id]?.slackJudge?.running = false
    guard var pause = entries[id]?.session.pause, pause.answer == nil, var until = pause.until,
      until.id == condition, let workspace = until.replyThread?.workspace
    else { return }
    func answer(_ header: SlackPoll.Header, judged: Bool, note: String) {
      let link = LinkTarget.slackReplyURL(workspace: workspace, channel: ask.channel, thread: ask.thread, ts: header.ts)
      setSlackAnswer(
        id,
        Pause.Answer(
          ts: header.ts, user: header.user, name: header.name ?? header.user, link: link, judged: judged, note: note))
    }
    switch result {
    case .success(let judgment):
      entries[id]?.slackJudge = nil
      if let header = judgment.answer {
        answer(header, judged: true, note: judgment.reason)
        return
      }
      until.moveJudged(to: [candidate.ts] + (judgment.newest.map { [$0] } ?? []))
      pause.until = until
      do {
        try update(id, keepUnsaved: true) { $0.pause = pause }
        record(id, "pause-judged", ["ts": .string(until.judged ?? candidate.ts), "reason": .string(judgment.reason)])
      } catch {
        logLine("can't store the Slack judgment of \(id): \(error)")
      }
    case .failure(let error):
      let failures = (entries[id]?.slackJudge?.failures ?? 0) + 1
      entries[id]?.slackJudge?.failures = failures
      logLine("can't judge the Slack reply \(candidate.ts) of \(id): \(error.reason)")
      record(
        id, "pause-judged",
        ["ts": .string(candidate.ts), "error": .string(error.reason), "failures": .number(Double(failures))])
      if failures >= Self.slackJudgeTries { answer(candidate, judged: false, note: oneLine(error.reason, max: 200)) }
    }
  }

  /// Sets the answer of the session's Slack condition, moves the condition's cursor to it, and records
  /// `pause-answer`. The session stays paused, and a pause that has an answer keeps it until Keep Waiting or a
  /// resume. It runs on the state queue.
  private func setSlackAnswer(_ id: String, _ answer: Pause.Answer) {
    guard var pause = entries[id]?.session.pause else { return }
    pause.answer = answer
    pause.until?.moveJudged(to: [answer.ts])
    do {
      try update(id, keepUnsaved: true) { $0.pause = pause }
      record(id, "pause-answer", try JSON(encoding: answer))
    } catch {
      logLine("can't store the Slack answer of \(id): \(error)")
    }
  }

  /// Pauses each work session of the group that has started, isn't marked done, and isn't paused. It refuses a
  /// condition that names a session of the group, because that session would be paused too and never reach
  /// the state.
  private func pauseGroup(
    _ group: String, condition: WaitRequest?, now: Int64, _ pauseOne: (String) throws -> PauseRow.Result
  ) throws -> PauseReport {
    if let condition {
      // The group's id is never a session's, so this checks the condition without the waiter's own refusal.
      let check = try condition.makeWait(id: "w", waiter: group, now: now, findSession: waitTarget)
      if let other = check.session, members(group).workMembers.contains(where: { $0.id == other.id }) {
        throw APIError(
          "--until names \(other.name) (\(other.id)), which is in project \(groups[group]!.name). The project pause would pause it too, so it would never reach the state"
        )
      }
    }
    return groupReport(group, skip: \.groupPauseSkip, pauseOne)
  }

  /// One row for each work session of the group. `skip` gives a member's row without acting on it. `act` runs on
  /// each other member and returns its row's result. The row is `failed` with the error when `act` throws.
  private func groupReport(
    _ group: String, skip: (Session) -> PauseRow.Result?, _ act: (String) throws -> PauseRow.Result
  ) -> PauseReport {
    let rows = members(group).workMembers.map { s -> PauseRow in
      if let result = skip(s) { return PauseRow(session: s.id, name: s.name, result: result) }
      do {
        return PauseRow(session: s.id, name: s.name, result: try act(s.id))
      } catch {
        return PauseRow(session: s.id, name: s.name, result: .failed, error: "\(error)")
      }
    }
    return PauseReport(group: group, name: groups[group]!.name, sessions: rows)
  }

  /// The request's `by`, and `from`, the session whose Claude sent it. A sender that sbd no longer knows goes
  /// unrecorded.
  private func asker(_ args: JSON) throws -> (by: Author, from: String?) {
    (try Author(parsing: args["by"]?.string), try? lookup(["session": args["from"] ?? .null]))
  }

  /// Builds the pause of one session and changes nothing. It refuses a session that is being deleted, a session that
  /// hasn't started, a paused session that pauses itself, a session that pauses itself while sbd can't see its turns,
  /// Claude pausing a Manager conversation or a group chat, a session on a host that sbd can't read, a reminder that
  /// `Pause.parseReminder` refuses, and a Slack condition whose thread isn't `probed`. A second pause replaces who
  /// paused, the reason, the condition, the message, and the reminder, and keeps `since`. `until` builds the condition
  /// from its id and the session's.
  private func buildPause(
    _ id: String, by: Author, from: String? = nil, reason: String?, message: String? = nil,
    until: ((String, String) throws -> Wait)?, remindAfter: String? = nil, probed: SlackThreadRef? = nil, now: Int64
  ) throws -> Pause {
    let session = entries[id]!.session
    // The removal job would delete the paused session with the messages it holds.
    if let refusal = beingDeletedRefusal(id) { throw refusal }
    try refuseNotStarted(session)
    if from == id, let pause = session.pause {
      throw APIError("\(id) is already paused, and it can't replace that pause itself. \(pause.line)")
    }
    if by == .claude, let label = session.kind.label { throw APIError("only the user can pause \(label)") }
    if from == id, let refusal = unseenTurnRefusal(id) { throw refusal }
    try requireRead(id)
    let until = try until?(shortId("w", taken: waitIds(id)), id)
    if let until, until.kind.surfacesAnswer { try requireProbed(until, probed) }
    let reminder = try remindAfter.map { try Pause.parseReminder($0, flag: "--remind-after", until: until, now: now) }
    return Pause(
      by: by, from: from.map(pauser), itself: from == id ? true : nil, reason: reason,
      since: session.pause?.since ?? now, until: until,
      message: message, remindAt: reminder?.at, remindAfter: reminder?.after)
  }

  /// Pauses the session with a pause that `buildPause` built, and stops its running claude at its next stopping
  /// point. It ends what the session asked for at the end of its turn. It changes nothing when the store can't save the pause.
  func applyPause(_ id: String, _ pause: Pause) throws {
    if pause.itself != true { dropSelfRemoval(id, because: "paused by \(pause.byText)") }
    let replaced = pause.itself == true ? nil : entries[id]?.session.atTurnEnd?.value
    try update(id) {
      $0.pause = pause
      $0.atTurnEnd = nil
    }
    if let replaced { recordTurnEndCancelled(id, replaced, because: "paused by \(pause.byText)") }
    dropQueuedStart(id)
    entries[id]?.mcpRelaunch = nil
    entries[id]?.resumeLaunch = nil
    // tmux writes the dead message when claude exits, so it is set before the stop.
    setClaudeDeadMessage(id, Service.pausedPaneMessage(pause))
    record(id, "paused", try JSON(encoding: pause))
    // A starting claude has no pid to stop yet. The tick stops it once it has one.
    if case .running = claudeState(id) { enforcePause(id, now: nowMs()) }
  }

  /// Pauses each work session of `ids` whose snooze from an older sbd still runs, until the time that the snooze
  /// would have ended. A pause that sbd refuses, such as on a host that it can't read yet, stays in `pendingSnoozes`
  /// for the next tick, and the log names it once. The `paused` event of the pause ends the snooze, so a session
  /// migrates once. It runs on the state queue.
  func migrateSnoozes(_ ids: Set<String>, now: Int64) {
    for id in ids {
      do {
        try migrateSnooze(id, now: now)
        pendingSnoozes.remove(id)
      } catch {
        if pendingSnoozes.insert(id).inserted { logLine("can't pause the snoozed \(id) yet: \(error)") }
      }
    }
  }

  /// Pauses the session when its snooze still runs, and throws when sbd can't pause it yet.
  private func migrateSnooze(_ id: String, now: Int64) throws {
    guard let session = entries[id]?.session, session.kind == .work, !session.done, session.pause == nil,
      SnoozeMigration.runningEnd(try store.events(session: id, kinds: SnoozeMigration.kinds), at: now) != nil
    else { return }
    // `buildPause` refuses these too. A log can hold thousands of events, so a pending session is refused before the read.
    if let refusal = beingDeletedRefusal(id) { throw refusal }
    try refuseNotStarted(session)
    try requireRead(id)
    guard let end = SnoozeMigration.runningEnd(try store.events(session: id), at: now) else { return }
    let pause = try buildPause(
      id, by: .you, reason: "snoozed", until: { wait, _ in Wait(id: wait, kind: .date, until: end, created: now) },
      now: now)
    try applyPause(id, pause)
  }

  /// What a `pause` or `resume` request names.
  enum PauseTarget {
    case session(String)
    case group(String)
  }

  /// The session or group that the request names, checked against the request's `scope`. `group` names a group.
  /// `session` names a session, and names a group only when no session matches it. sbd refuses a ref
  /// that matches a session and also names a group, unless it is the session's whole id.
  func pauseTarget(_ args: JSON) throws -> PauseTarget {
    let target: PauseTarget
    if args["group"] != nil {
      guard args["session"] == nil else { throw APIError("name a session or a project, not both") }
      target = .group(try lookupGroup(args))
    } else if let ref = args["session"]?.string, entries[ref] == nil, !ref.isEmpty {
      let namesSession = entries.values.contains { refMatches(ref, ($0.session.id, $0.session.name)) }
      let namesGroup = groups.values.contains { refMatches(ref, ($0.id, $0.name)) }
      if namesSession && namesGroup {
        throw APIError("\(ref) names a session and a project. Use the session's id, or --project")
      }
      target = namesGroup ? .group(try lookupGroup(["group": .string(ref)])) : .session(try lookup(args))
    } else {
      target = .session(try lookup(args))
    }
    try requireInScope(target, args)
    return target
  }

  /// The target of a `pause` request. It first ends each removal that a session it names asked for, because a pause
  /// that sbd then refuses or skips still shows that someone wants the session.
  @discardableResult
  func pauseTargetToKeep(_ args: JSON) throws -> PauseTarget {
    let target = try pauseTarget(args)
    for id in sessions(in: target) { dropSelfRemoval(id, because: "a pause was requested") }
    return target
  }

  /// The session that the target names, or each work session of its group.
  func sessions(in target: PauseTarget) -> [String] {
    switch target {
    case .session(let id): [id]
    case .group(let group): members(group).workMembers.map(\.id)
    }
  }

  /// A scoped MCP server sends `scope`, its group, and `caller`, its own session. Such a request may act only on
  /// a session in that group, on the caller itself, or on that group.
  func requireInScope(_ target: PauseTarget, _ args: JSON) throws {
    guard let scope = try scope(args) else { return }
    let name = groups[scope]?.name ?? scope
    switch target {
    case .session(let id):
      guard inScope(id, scope, args) else { throw APIError("\(id) is not in project \(name)") }
    case .group(let id):
      guard id == scope else { throw APIError("\(groups[id]!.name) is not project \(name)") }
    }
  }

  private func scope(_ args: JSON) throws -> String? {
    guard let value = args["scope"], value != .null else { return nil }
    guard let scope = value.string else { throw APIError("scope is a project id") }
    return scope
  }

  private func inScope(_ id: String, _ scope: String, _ args: JSON) -> Bool {
    entries[id]?.session.group == scope || id == args["caller"]?.string
  }

  /// A scoped request's condition may name only a session in the scope's group, or the caller. A ref that
  /// matches no session gets the same refusal, so a group chat can't learn which names exist outside its group.
  private func requireConditionInScope(_ condition: WaitRequest, _ args: JSON) throws {
    guard condition.kind == Wait.Kind.session.rawValue, let ref = condition.target, let scope = try scope(args)
    else { return }
    guard let other = try? lookup(["session": .string(ref)]), inScope(other, scope, args) else {
      throw APIError("--until \(ref) is not in project \(groups[scope]?.name ?? scope)")
    }
  }

  /// The ids of the session's open waits and of its pause condition, which a new wait or condition doesn't reuse.
  func waitIds(_ id: String) -> [String] {
    entries[id]?.session.trackedWaits.map(\.id) ?? []
  }

  /// The session that a `session` wait or a pause condition names, by id, prefix, or name.
  func waitTarget(_ ref: String) throws -> Wait.SessionTarget {
    let other = try lookup(["session": .string(ref)])
    return Wait.SessionTarget(id: other, name: entries[other]!.session.name)
  }

  /// The session's pause condition when `waitId` names it.
  func pauseCondition(_ id: String, _ waitId: String?) -> Wait? {
    guard let waitId, let until = entries[id]?.session.pause?.until, until.id == waitId else { return nil }
    return until
  }

  /// Resumes the session when `wait` is its pause condition, and returns whether it was. A met condition records
  /// no `wait-resolved`, because the condition isn't one of the session's waits. It refuses a Slack condition, which
  /// only sets the pause's answer.
  func resumeOnCondition(_ id: String, _ wait: Wait, outcome: String) throws -> Bool {
    guard let until = pauseCondition(id, wait.id) else { return false }
    if until.kind.surfacesAnswer {
      throw APIError(
        "\(until.id) is the Slack condition of \(id), which never resumes it. Resume it with: sb resume \(id)")
    }
    try unpause(id, outcome: outcome, message: nil, trigger: .wait, by: nil, from: nil)
    return true
  }

  /// Refuses a request that names the pause condition as a wait to clear. Only a resume or the condition ends it.
  func refuseCondition(_ id: String, _ waitId: String) throws {
    guard let until = pauseCondition(id, waitId) else { return }
    let what = until.kind.surfacesAnswer ? "the Slack condition of \(id)" : "the condition that resumes \(id)"
    throw APIError(
      "\(waitId) is \(what), not a wait. Resume it with: sb resume \(id), or pause it again without --until")
  }

  /// Stops the paused session's running claude once `StopPolicy.pauseStopDue` finds it at a stopping point and
  /// `toolResultMs` have passed since its last call ended. Once a stop was issued for the pause, it stops a claude that
  /// outlasts that stop without another check. A stop that failed doesn't count as issued. It tries the next stop at
  /// least `pauseStopMs` after the last try ended. A claude that reported SessionEnd is already exiting, so it gets no
  /// second stop. A claude that has sent no hook since its launch never read its launch prompt, so the prompt goes to
  /// the front of the held messages before the stop. The prompt of a launch whose startup screen sbd can't read stays
  /// out.
  func enforcePause(_ id: String, now: Int64) {
    guard let e = entries[id], !e.facts.exiting else { return }
    if let tried = e.pauseStopTriedAt, now - tried < Service.pauseStopMs { return }
    if !e.pauseStopIssued {
      if let end = e.lastCallEnd, now - end < Service.toolResultMs { return }
      let gate = PauseStopGate(host: e.session.host, agent: e.session.agent)
      guard
        StopPolicy.pauseStopDue(
          e.facts, gate: gate, confirmed: e.callsConfirmed, sinceStart: startedAt, lastHook: e.lastHook, now: now)
      else { return }
    }
    holdUnreadLaunchPrompt(id, e)
    do {
      try stop(id, reason: "paused")
      entries[id]?.pauseStopIssued = true
    } catch { logLine("can't stop paused \(id): \(error)") }
    // The tick reads `now` before its other work, so the stop can come long after it.
    entries[id]?.pauseStopTriedAt = nowMs()
  }

  /// The deny of a PreToolUse of a paused session whose claude waits on sbd's answer, or nil for any other. It
  /// records `pause-denied` with the call's id, which closes the call in the facts, because claude sends no
  /// PostToolUse for a denied call.
  func pauseToolGate(_ id: String, _ event: Event) -> JSON? {
    guard let session = entries[id]?.session, session.pause != nil,
      PauseStopGate(host: session.host, agent: session.agent) == .toolBoundary
    else { return nil }
    record(id, "pause-denied", ["tool_use_id": event.data["tool_use_id"] ?? .null])
    return Self.toolDenial(Pause.toolDenial)
  }

  func holdUnreadLaunchPrompt(_ id: String, _ e: Entry) {
    guard !e.facts.hookSinceLaunch,
      // `closeStartupDialog` puts the prompt back when a startup dialog's card is open.
      e.facts.startupDialogCard == nil,
      // sbd can't tell whether a claude at a startup screen that it can't read took the prompt.
      e.facts.startupScreen == nil,
      let prompt = e.facts.lastLaunchPrompt, !prompt.isEmpty, !e.facts.putBackPrompts.contains(prompt)
    else { return }
    // The held message keeps the author, `from`, `runHere`, and the answered card of the prompt's own `sent` event. A
    // new session's first prompt has no `sent` event, so its launch event records the author and `from`.
    let sent = sentEvent(id, eventId: e.launchSent, text: prompt)
    let launch = sent == nil ? (try? store.events(session: id, kinds: ["started", "resumed"]))?.last : nil
    var extra: [String: JSON] = ["held": true]
    if sent?.data["runHere"]?.bool == true { extra["runHere"] = true }
    extra[Triage.answersKey] = sent?.data[Triage.answersKey]
    if let sent { extra["resends"] = .number(Double(sent.id)) }
    let by = (sent?.data["by"] ?? launch?.data["promptBy"])?.string.flatMap(MessageAuthor.init(rawValue:)) ?? .you
    let from = (sent?.data["from"] ?? launch?.data["promptFrom"])?.string
    logFailure("can't hold the launch prompt of paused \(id)") {
      try queueFirst(id, prompt, by: by, from: from, extra: extra)
    }
  }

  /// Puts the message at the front of the session's queue and records a `first` `sent` event, so a restart of
  /// sbd rebuilds the same order.
  private func queueFirst(_ id: String, _ text: String, by: MessageAuthor, from: String?, extra: [String: JSON] = [:])
    throws
  {
    let sent = try recordSent(id, text, .queued, by: by, from: from, extra: extra.merging(["first": true]) { $1 })
    entries[id]?.pending.insert(QueuedMessage(text: text, sent: sent), at: 0)
  }

  /// What a `resume` request asks for. It throws for a request that sbd refuses whatever the session's state is. It
  /// runs on the state queue.
  func resumeArguments(_ args: JSON) throws -> (target: PauseTarget, text: String?, by: Author, from: String?) {
    let target = try pauseTarget(args)
    let message = args["message"]?.string
    let prompt = args["prompt"]?.string
    if message != nil && prompt != nil { throw APIError("resume takes a message or a prompt, not both") }
    let (by, from) = try asker(args)
    return (target, (message ?? prompt).flatMap(nonBlank), by, from)
  }

  /// Resumes the session or each paused session of the group that the request names, with the request's message, else
  /// each pause's own. A session that isn't paused launches with the message as its prompt, or queues the message
  /// behind the messages that already wait. A session that asked for a pause or a removal at the end of its turn, or
  /// whose own removal the job hasn't started, keeps working instead, and gets the message only when the request has
  /// one. A group skips a session that neither is paused nor asked for a pause. Its sessions share one host limit, and the
  /// row of a session that stays paused because its host wasn't read says so. `gone` says why `recreateWorktree`
  /// couldn't put the named session's folder back.
  func resumeRequest(_ args: JSON, origin: RequestOrigin, gone: FolderGone?) throws -> JSON {
    let (target, text, by, from) = try resumeArguments(args)
    // A request that names its sending session in `from` comes from a Claude Code, as `Service.author` reads it.
    let author = Self.author(args) == .claude ? MessageAuthor.claude : MessageAuthor(by)
    let resumedBy = { (id: String) in "resumed by \(from == id ? "itself" : by.rawValue)" }
    let resumeOne = { (id: String) throws -> PauseRow.Result in
      let other = from == id ? nil : from
      self.entries[id]?.selfRemovalDropped = resumedBy(id)
      if self.entries[id]?.session.pause == nil {
        let pausePended = self.entries[id]?.session.pendingPause != nil
        try self.cancelAtTurnEnd(id, because: resumedBy(id))
        if pausePended, self.claudeState(id) == .stopped {
          if let gone { throw gone }
          // The pending pause cleared any queued start, so nothing else starts claude.
          try self.launch(id, prompt: text, by: author, from: other, trigger: .resume)
        } else if let text {
          _ = try self.deliver(id, text, by: author, trigger: .resume, from: other)
        }
        return .resumed
      }
      try self.unpause(
        id, outcome: nil, message: text, trigger: other == nil ? .resume : .session, by: by, from: other, gone: gone)
      return .resumed
    }
    switch target {
    case .session(let id):
      let session = entries[id]!.session
      let removalQueued = selfRemovalQueued(id)
      if session.pause != nil || session.atTurnEnd != nil || removalQueued {
        // The pause or the session's own request was made on this Mac, so a host can't end it.
        if case .remote(let key) = origin {
          let state =
            session.atTurnEnd.map { "\($0.value.line) when its turn ends" }
            ?? (session.pause == nil ? "is being deleted" : "is paused")
          throw APIError("\(session.name) \(state), and \(key.host) can't resume it")
        }
        if removalQueued {
          try cancelQueuedSelfRemoval(id, because: resumedBy(id))
        }
        _ = try resumeOne(id)
      } else {
        // A removal that the job runs, or whose checks still run, has nothing stored to cancel, so it reads this.
        entries[id]?.selfRemovalDropped = resumedBy(id)
        if let refusal = removalRefusal(id) { throw refusal }
        if let gone { throw gone }
        // A session whose claude runs can't launch, so no `resumed` event cancels the removal of its worktree.
        if session.doneWorktree?.value.state == .waiting, claudeState(id) != .stopped {
          // The removal can be stopping claude already, and a message would then reach a claude that exits.
          if let refusal = doneWorktreeRefusal(id) { throw refusal }
          try update(id) { $0.doneWorktree = nil }
          if let text { _ = try deliver(id, text, by: author, trigger: .resume, from: from == id ? nil : from) }
        } else {
          try launch(id, prompt: text, by: author, trigger: .resume)
        }
      }
      return try JSON(encoding: summary(id, for: origin))
    case .group(let group):
      let resumeMember = { (id: String) throws -> PauseRow.Result in
        do {
          return try resumeOne(id)
        } catch let error as HostUnread where self.entries[id]?.session.pause != nil {
          let (missed, flag) =
            text == nil ? ("", "") : (" and didn't get this request's message", " --message \"…\"")
          throw APIError(
            "\(error). The session stays paused\(missed), so resume it again with: sb resume \(id)\(flag)")
        }
      }
      return try JSON(
        encoding: withSharedHostLimit { groupReport(group, skip: \.groupResumeSkip, resumeMember) })
    }
  }

  /// Whether `holdsOwnStart` holds the start that ending the session's pause would make.
  func holdsResume(_ id: String, trigger: LaunchTrigger) -> Bool {
    claudeState(id) == .stopped && holdsOwnStart(id, trigger: trigger, now: nowMs())
  }

  /// Ends the session's pause and sends the resume message ahead of the held messages. `outcome` says why it
  /// resumes, and `message` replaces the pause's text. `by` is nil when sbd resumes the session on its own. A host
  /// that sbd can't read keeps the pause, and so does a start that `holdsResume` holds. A start that fails, such as in
  /// a folder that is gone, still ends the pause.
  /// The message then waits first in the queue for the next start, and this throws the start's error. Only a message
  /// that the store can't keep puts the pause back. A session that is being deleted keeps its pause,
  /// so a met condition resumes it after an Undo. When no stop was issued for the pause and claude still runs, the
  /// message goes to it after its turn. The default text goes only to a claude that had a call denied by the pause or that paused itself.
  /// `gone` is the folder's error when the caller already knows it.
  func unpause(
    _ id: String, outcome: String?, message: String?, trigger: LaunchTrigger, by: Author?, from: String?,
    gone: FolderGone? = nil
  ) throws {
    guard let session = entries[id]?.session, let pause = session.pause else { throw APIError("\(id) isn't paused") }
    if let refusal = beingDeletedRefusal(id) { throw refusal }
    if by == .claude { try refuseOnOperatorChat(id, Self.operatorChatSendRefusal) }
    try requireRead(id)
    // Each command below can hold the state queue until its deadline.
    if let host = session.host, holdsResume(id, trigger: trigger) {
      throw HostUnread(
        hostName: host, why: "sbd could not send its last start, so it waits before the next one", unsent: true)
    }
    var failure: (any Error)? = gone
    do {
      if gone == nil { try requireFolder(session) }
    } catch  where error is FolderGone || error is HostCommandInvalid {
      failure = error
    }
    let ended = try endPause(id, pause, outcome: outcome, by: by, from: from)
    try sendResume(
      id, ended, outcome: outcome, message: message, trigger: trigger, by: MessageAuthor(by), from: from,
      failure: failure)
  }

  /// A pause that `endPause` cleared, with what `sendResume` needs to resume the session and what `putBack` needs to
  /// restore the pause.
  private struct EndedPause {
    var pause: Pause
    /// Claude's state just before the pause ended. Ending the pause can send the host a command, and the host can
    /// become unread then.
    var claudeWas: ClaudeState
    var stopIssued: Bool
    var stopTriedAt: Int64?
    var watch: Box<PauseWatch>?
  }

  /// Clears the session's pause and records `unpaused`. The caller has checked the session's folder. It changes
  /// nothing when the host became unread since, or when the store can't save the session.
  private func endPause(_ id: String, _ pause: Pause, outcome: String?, by: Author?, from: String?) throws -> EndedPause
  {
    let claudeWas = try claudeStateAfterFolderCheck(id)
    let encoded = try JSON(encoding: pause)
    let now = nowMs()
    try update(id) { s in
      s.pause = nil
      // A date wait and a manual wait carry their own times.
      s.waits = s.waits?.map { w in
        guard w.kind != .date, w.kind != .manual else { return w }
        var fresh = w
        fresh.recheck = nil
        return config.recheck.stamped(fresh, from: now)
      }
    }
    let ended = EndedPause(
      pause: pause, claudeWas: claudeWas, stopIssued: entries[id]?.pauseStopIssued == true,
      stopTriedAt: entries[id]?.pauseStopTriedAt, watch: entries[id]?.facts.pauseWatch)
    entries[id]?.pauseStopIssued = false
    entries[id]?.pauseStopTriedAt = nil
    var data: [String: JSON] = ["pause": encoded, "by": .string(by?.rawValue ?? "sbd")]
    if let outcome { data["outcome"] = .string(outcome) }
    if let from { data["from"] = .string(from) }
    record(id, "unpaused", .object(data))
    // A launch prompt that claude never read goes back to the queue now, so the resume message goes ahead of it.
    // The link can close at any time off the state queue, so this takes the state that was read above.
    settleExitedLaunch(id, claude: claudeWas)
    refreshClaudeDeadMessage(id)
    return ended
  }

  /// Puts back a pause that `endPause` cleared, because the store can't keep its message. It drops a start that
  /// `deliver` queued before the store refused the message.
  private func putBack(_ id: String, _ ended: EndedPause) {
    logFailure("can't save the pause of \(id) again") {
      try update(id, keepUnsaved: true) { $0.pause = ended.pause }
    }
    dropQueuedStart(id)
    entries[id]?.resumeLaunch = nil
    entries[id]?.pauseStopIssued = ended.stopIssued
    entries[id]?.pauseStopTriedAt = ended.stopTriedAt
    if let data = try? JSON(encoding: ended.pause) { record(id, "paused", data) }
    // The `unpaused` event cleared the watch, which knows whether the pause denied a call.
    entries[id]?.facts.pauseWatch = ended.watch
    refreshClaudeDeadMessage(id)
  }

  /// Sends the resume message of a pause that `endPause` cleared, and starts a stopped claude. With
  /// `failure`, it only queues the message, then throws that error.
  /// When the start fails, the message waits first in the queue, and this throws the start's error. In a request with
  /// a `HostReadLimit.request`, it returns instead when that start got no answer from the host. When the
  /// store can't keep the message, this puts the pause back and throws. A message that can't be claude's prompt goes
  /// into the queue before the start, so claude doesn't run when the pause comes back.
  /// A stopped claude whose host became unread since the pause ended starts on a later tick.
  private func sendResume(
    _ id: String, _ ended: EndedPause, outcome: String?, message: String?, trigger: LaunchTrigger,
    by author: MessageAuthor, from: String?, failure: (any Error)?
  ) throws {
    let text = ended.pause.resumeText(outcome: outcome, override: message)
    var failure = failure
    var extra: [String: JSON] = [:]
    func queueText() throws {
      do {
        try queueFirst(id, text, by: author, from: from, extra: extra)
      } catch {
        putBack(id, ended)
        guard let failure else { throw error }
        logLine("can't keep the resume message of \(id), so it stays paused: \(error)")
        throw failure
      }
    }
    // The live cap can queue the start, which can still fail.
    func keepTriggerWhileStopped() {
      if claudeState(id) == .stopped { entries[id]?.resumeLaunch = trigger }
    }
    // A claude that the pause never stopped needs no launch. It ends its turn after a denied call, so it needs the
    // default text to continue. Without a denied call it goes on with its work, so it gets only a message that the
    // resume or the pause gives. A session's own pause starts after its turn ended, so that claude has no work to go on
    // with, and it needs the default text too. A claude that `sb stop` or `/exit` ended is still exiting, so it takes the path that
    // launches claude again.
    if !ended.stopIssued, ended.claudeWas != .stopped, entries[id]?.facts.exiting != true {
      if ended.watch?.deniedCall == true || ended.pause.itself == true || (message ?? ended.pause.message) != nil {
        try queueText()
      }
      deliverPending(id, after: 0)
      if let failure { throw failure }
      return
    }
    if failure == nil, claudeState(id) == .stopped, launchTakesPrompt(id, trigger: trigger) {
      do {
        _ = try deliver(
          id, text, by: author, trigger: trigger, from: from,
          onLaunchSent: { extra["resends"] = .number(Double($0.id)) })
        keepTriggerWhileStopped()
        return
      } catch { failure = error }
    }
    try queueText()
    if failure == nil, claudeState(id) == .stopped {
      do {
        try launch(id, prompt: nil, trigger: trigger)
        keepTriggerWhileStopped()
        return
      } catch let error as HostUnread where HostReadLimit.request != nil {
        // As in `deliver`, the request succeeds, because a second resume would queue the message again.
        logLine("the start of \(id) got no answer within the request's limit, so its message waits: \(error)")
      } catch { failure = error }
    }
    // The tick starts claude again for the message, even when the last claude never reported its SessionStart.
    entries[id]?.resumeLaunch = trigger
    // The stop's event cleared `live`, so a claude that the pause stopped takes no paste.
    deliverPending(id, after: 0)
    if let failure { throw failure }
  }

  /// The session that paused another. A chat goes by its group's name and its own name, as the Inbox names it.
  private func pauser(_ id: String) -> Pause.Pauser {
    let s = entries[id]!.session
    let group = s.chat.flatMap { groups[$0]?.name }
    return Pause.Pauser(
      id: id, name: group ?? s.name, kind: s.kind,
      conversation: group.flatMap { s.name == Chat.name(group: $0) ? nil : s.name })
  }

  /// Sets the line that the session's Claude pane shows once claude exits. A session with no Claude pane has
  /// none to set.
  func setClaudeDeadMessage(_ id: String, _ message: String) {
    guard paneRow(id, .claude) != nil else { return }
    logFailure("can't set the dead message of \(id)") {
      try site(of: id).terminals().setDeadMessage(paneName(id, .claude), message)
    }
  }
}

private func nonBlank(_ text: String) -> String? {
  text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
}

/// The judge of a paused session's Slack condition in this run of sbd: the condition, the candidate reply that it
/// judges, whether a call runs, the failed calls on the candidate, and when the last call started.
struct SlackJudgeState {
  var condition: String
  var candidate: String
  var running = false
  var failures = 0
  var lastTry: Int64?
}
