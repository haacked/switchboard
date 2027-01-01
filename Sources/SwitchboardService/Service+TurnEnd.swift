import Foundation
import SwitchboardCore

/// What a session asks sbd to do to it once its turn ends. Each function runs on the state queue.
extension Service {
  static func pauseAtTurnEndNote(_ id: String) -> String {
    "The pause applies when this turn ends. End the turn now, and don't poll for it. To cancel, run: sb resume \(id)"
  }

  /// Stores what sbd does when the session's turn ends, in place of an earlier request.
  func setAtTurnEnd(_ id: String, _ action: TurnEndAction) throws {
    let heldMessages = entries[id]?.session.pendingPause != nil
    try update(id) { $0.atTurnEnd = Box(action) }
    // A start that the live cap queued would launch claude ahead of the pause.
    if action.pause != nil { dropQueuedStart(id) }
    record(id, action.pause == nil ? "removal-requested" : "pause-requested", try JSON(encoding: action))
    if heldMessages, action.pause == nil { releaseHeldMessages(id) }
  }

  /// Drops what the session asked for at the end of its turn, and delivers the messages that a pending pause held.
  /// Its callers set `selfRemovalDropped` first, so a removal whose drop the store refuses can't start.
  func cancelAtTurnEnd(_ id: String, because reason: String) throws {
    guard let action = entries[id]?.session.atTurnEnd?.value else { return }
    try update(id) { $0.atTurnEnd = nil }
    recordTurnEndCancelled(id, action, because: reason)
    releaseHeldMessages(id)
  }

  /// Delivers the messages that a pending pause held, once the pause is gone. A reclaimed session starts its restore
  /// for them, because the pause kept `deliver` from starting it and the tick launches nothing for a reclaimed session.
  private func releaseHeldMessages(_ id: String) {
    deliverPending(id, after: 0)
    restoreIfAsked(id)
  }

  func recordTurnEndCancelled(_ id: String, _ action: TurnEndAction, because reason: String) {
    record(id, "turn-end-cancelled", ["action": .string(action.line), "reason": .string(reason)])
  }

  /// Whether nothing of the session's turn runs or is about to: no main turn, no prompt on its way to claude, and no
  /// subagent. Messages in sbd's queue don't count, because a pending pause holds them there.
  func mainTurnEnded(_ e: Entry, now: Int64) -> Bool {
    !e.facts.turnRunning && !promptInFlight(e, now: now) && !e.facts.subagentsRunning(now: now)
  }

  /// The refusal for a session that asks sbd to act when its turn ends while sbd can't see its turns, or nil. sbd
  /// learns of a turn's start and end only from the agent's hooks. A stopped agent runs no turn.
  func unseenTurnRefusal(_ id: String) -> APIError? {
    guard let e = entries[id], claudeState(id) != .stopped, e.facts.hidesTurns
    else { return nil }
    return APIError(
      "\(e.session.mention) has sent sbd no hook since its agent started, so sbd can't tell when its turn ends")
  }

  /// Does what the session asked for once its turn has ended. The tick calls it and not the Stop hook, so the log
  /// holds the turn's last reply before claude stops. When the store can't save the change, it stops nothing, and the
  /// next tick tries again.
  func applyAtTurnEnd(_ id: String, now: Int64) {
    guard let e = entries[id], let action = e.session.atTurnEnd?.value, mainTurnEnded(e, now: now) else { return }
    if var pause = action.pause {
      pause.since = now
      logFailure("can't pause \(id) at the end of its turn") { try applyPause(id, pause) }
    } else if let removal = action.removal {
      queueSelfRemoval(id, e, removal, now: now)
    }
  }
}

/// A session's removal of itself. sbd can't remove it while the command that asked still runs, because the stop
/// waits for that command. So sbd runs `rm`'s checks at the request, and the removal job runs them again before and
/// after the stop. `Entry.selfRemovalDropped` refuses the removal unless sbd can show that nothing happened to the
/// session since the request. Until the folder goes, each prompt, message, launch, resume, and interrupted turn sets
/// it, and so does a turn that sbd can't match to the request.
extension Service {
  static func removalAtTurnEndNote(_ id: String) -> String {
    "The worktree passes the checks, and sbd removes this session when this turn ends. End the turn now, and don't "
      + "change any file. Until the removal starts, a new prompt or message cancels it, and so does: sb resume \(id)"
  }

  /// Checks and stores the removal when the caller runs inside the session, and returns the answer. It returns nil
  /// when the caller runs elsewhere or the session isn't a work session. `removal.prompts` is the count from before
  /// the checks, so a prompt that arrives while they run refuses the request, and so does any other event that would
  /// drop a stored request. It runs off the state queue.
  func handOffRemoval(
    _ id: String, _ removal: TurnEndAction.SelfRemoval, resolving: Set<String>, ancestry: Set<Int>
  ) throws -> JSON? {
    guard let session = queue.sync(execute: { entries[id]?.session }), session.kind == .work, session.host == nil
    else { return nil }
    let fresh = try freshSnapshot(of: session)
    let inside = queue.sync {
      install(fresh, of: session)
      let inside = isInside(id, ancestry)
      // This request deletes nothing, and a message cancels it.
      if inside { forgetting.remove(id) }
      return inside
    }
    guard inside else { return nil }
    let entry = try removalEntry(id, resolving: resolving, for: .rm)
    let site = self.site(for: entry.session)
    try withSiteUse(site) {
      try awaitSite(site)
      try site.scoped("the removal check of \(session.mention)") { scope in
        _ = try checkBeforeRemoval(
          entry, worktree: true, branch: removal.branch, remoteBranch: removal.remoteBranch, at: scope.site)
      }
    }
    return try queue.sync {
      guard let e = entries[id], e.session.cwd == entry.session.cwd else {
        throw APIError("\(session.mention) changed while sbd checked it")
      }
      try storeSelfRemoval(id, removal)
      return ["removes_at_turn_end": .string(id), "note": .string(Self.removalAtTurnEndNote(id))]
    }
  }

  /// Clears `selfRemovalDropped` for a request to remove the session that starts now, and returns the session's
  /// `outsidePrompts`. `remove` calls it before the request's checks. The reason stays while the turn-end slot still
  /// holds a removal, because a dropped one is there only when its save failed, and that one must not start.
  func beginRemovalRequest(_ id: String) -> Int {
    if entries[id]?.session.atTurnEnd?.value.removal == nil { entries[id]?.selfRemovalDropped = nil }
    return entries[id]?.facts.outsidePrompts ?? 0
  }

  /// Stores the removal that passed the request's checks. It refuses a session that starts, merges, is paused, or
  /// whose turns sbd can't see, a request that something has cancelled since `beginRemovalRequest`, and a session
  /// that a message waits for.
  func storeSelfRemoval(_ id: String, _ removal: TurnEndAction.SelfRemoval) throws {
    guard let e = entries[id] else { throw APIError("no session \(id)") }
    let mention = e.session.mention
    if let refusal = busyRefusal(id) ?? unseenTurnRefusal(id) { throw refusal }
    if let pause = e.session.pause { throw APIError("\(mention) is paused. \(pause.line)") }
    if let reason = selfRemovalCancelled(e, prompts: removal.prompts) {
      throw APIError("\(reason) while sbd checked \(mention), so sbd doesn't remove it")
    }
    if messageWaits(e) {
      throw APIError("a message waits for \(mention), so sbd doesn't remove it")
    }
    try setAtTurnEnd(id, .removal(removal, requested: nowMs()))
  }

  /// Whether no prompt from the user or another session reached the session since its count was `prompts`. A prompt
  /// that the store refused counts as one.
  private func promptsMatch(_ e: Entry, _ prompts: Int) -> Bool {
    e.facts.outsidePrompts == prompts && !e.promptUnstored
  }

  /// Why a removal that the session asked for at the prompt count `prompts` must not start, or nil.
  private func selfRemovalCancelled(_ e: Entry, prompts: Int) -> String? {
    e.selfRemovalDropped ?? (promptsMatch(e, prompts) ? nil : "a new prompt arrived")
  }

  /// Whether sbd holds a message for the session: one in its queue, one whose paste has not ended, or one that
  /// starts a turn and that claude has not confirmed. The job would drop it with the session. A built-in command such
  /// as `/compact` starts no turn, and a launch with one is never confirmed, so it counts only while its paste runs.
  /// `Entry.unconfirmedPastes` is left out. claude can submit a message with other text in the prompt, and that prompt
  /// does not confirm the paste. If the message asked the session to remove itself, sbd would then refuse the request.
  func messageWaits(_ e: Entry) -> Bool {
    !e.pending.isEmpty || e.pastesOpen > 0 || e.inFlight?.startsTurn == true
  }

  static let restartDropReason = "sbd restarted and can't tell whether a new prompt arrived"

  /// Hands the removal to the job once nothing would stop it or be lost with it. It waits while a message waits.
  private func queueSelfRemoval(_ id: String, _ e: Entry, _ removal: TurnEndAction.SelfRemoval, now: Int64) {
    if let reason = selfRemovalCancelled(e, prompts: removal.prompts) { return dropSelfRemoval(id, because: reason) }
    guard e.facts.subagents.isEmpty, !messageWaits(e), e.queuedSince == nil, busyRefusal(id) == nil,
      beingDeletedRefusal(id) == nil, trashRefusal(id) == nil
    else { return }
    logFailure("can't queue the removal that \(id) asked for") {
      try update(id) {
        $0.removal = Removal(
          requested: now, notBefore: now, worktree: true, branch: removal.branch, remoteBranch: removal.remoteBranch,
          resolve: [], prompts: removal.prompts)
        $0.atTurnEnd = nil
      }
      removalCallers[id] = nil
      removalOrder.append(id)
      runRemovals()
    }
  }

  /// Whether the job may stop the session now for a removal that the session asked for. A subagent can outlast the turn
  /// that started it, so `turnRuns` doesn't cover this. A subagent counts until it stops, however long it is quiet,
  /// and a message counts as `messageWaits` says.
  func selfRemovalMayStop(_ e: Entry, prompts: Int) -> Bool {
    selfRemovalCancelled(e, prompts: prompts) == nil && mainTurnEnded(e, now: nowMs()) && e.facts.subagents.isEmpty
      && !messageWaits(e)
  }

  /// Whether the two hook events belong to one turn. Claude Code names the turn in `prompt_id` and Codex in
  /// `turn_id`. The raw JSON values must agree. A key that both events lack agrees, as older Claude versions send
  /// none. A value that isn't a non-empty string never agrees.
  static func sameTurn(_ a: Event, _ b: Event) -> Bool {
    ["prompt_id", "turn_id"].allSatisfy { key in
      guard let turn = a.data[key] else { return b.data[key] == nil }
      return turn == b.data[key] && turn.string?.isEmpty == false
    }
  }

  /// The main session's prompt that the log got last, or nil when it holds none.
  func newestMainPrompt(_ id: String) throws -> Event? {
    let latest = { (limit: Int) in
      try self.store.events(session: id, kinds: ["UserPromptSubmit"], limit: limit, newest: true)
        .last { !$0.fromSubagent }
    }
    // The full read parses every prompt of the session, so it runs only when the newest one is a subagent's.
    return try latest(1) ?? latest(.max)
  }

  /// Why the event sets `selfRemovalDropped`, or nil. Every main prompt, message, and launch counts, whoever wrote it
  /// and whether or not a request is stored, because a text can't prove its author. So does an interrupted turn. A
  /// Stop of another turn than the latest prompt in the log ends a turn whose prompt never reached sbd. That read
  /// runs only while a request is stored or its checks run, which is while `isRemovingFiles` holds.
  func selfRemovalDropReason(_ id: String, _ event: Event) -> String? {
    guard let e = entries[id] else { return nil }
    let asked = e.session.atTurnEnd?.value.removal?.prompts ?? e.session.removal?.prompts
    if let asked, !promptsMatch(e, asked) { return "a new prompt arrived" }
    guard !event.fromSubagent else { return nil }
    switch event.kind {
    case "idle", "Interrupt": return "the turn was interrupted"
    case "UserPromptSubmit": return "a new prompt arrived"
    case "sent": return "a new message arrived"
    case "started", "resumed": return "its agent started again"
    // `/clear` and `/resume` in the terminal start another conversation. sbd's own launch reports `resume` too, and
    // that launch has set the reason already.
    case "SessionStart" where ["clear", "resume"].contains(event.data["source"]?.string):
      return "the conversation changed"
    case "Stop" where asked != nil || isRemovingFiles(id):
      guard let prompt = try? newestMainPrompt(id), Self.sameTurn(prompt, event) else {
        return "a prompt that sbd did not see arrived"
      }
      return nil
    default: return nil
    }
  }

  /// Whether the job's queue holds a removal that the session asked for and that the job hasn't started.
  func selfRemovalQueued(_ id: String) -> Bool { selfRemoval(id)?.state == .queued }

  /// The session's removal of itself, or nil when it has none or a run of the job moved its folder or deletes it.
  func selfRemoval(_ id: String) -> Removal? {
    entries[id]?.session.removal.flatMap {
      $0.selfRequest != nil && folderInPlace(id, $0) && deletingInPlace != id ? $0 : nil
    }
  }

  /// Cancels a queued removal that the session asked for. It throws when the store can't save the change.
  func cancelQueuedSelfRemoval(_ id: String, because reason: String) throws {
    dropSelfRemoval(id, because: reason)
    if let removal = entries[id]?.session.removal {
      throw APIError("sbd can't cancel the removal of \(id): \(removal.error ?? "it is still queued")")
    }
  }

  /// Drops the removal that the session asked for, whether it waits for the turn's end or in the job's queue. A
  /// pending pause stays. It keeps the reason in memory first. So a removal that the job runs, one whose checks still
  /// run, and one that a failed save left in the store can't start, and `queueSelfRemoval` tries the save again.
  func dropSelfRemoval(_ id: String, because reason: String) {
    entries[id]?.selfRemovalDropped = reason
    if entries[id]?.session.atTurnEnd?.value.removal != nil {
      logFailure("can't cancel the removal that \(id) asked for") { try cancelAtTurnEnd(id, because: reason) }
    }
    if let removal = selfRemoval(id), removal.state == .queued { clearSelfRemoval(id, removal, because: reason) }
  }

  /// Ends every removal that a session asked for itself. `handle` calls it when it can't read who sent a request. Only
  /// the app gets that refusal, and the request's fields don't always name each session that it would reach.
  func dropEverySelfRemoval() {
    for id in entries.keys { dropSelfRemoval(id, because: "sbd couldn't read who sent a request") }
  }

  /// Ends the removal that a session asked for itself when the refused request shows that someone wants that session.
  /// A handler can refuse before it reaches its own `dropSelfRemoval`. A request that names a session outside its
  /// scope or its host ends nothing.
  func dropSelfRemovals(refused request: Request, origin: RequestOrigin) {
    let args = request.args
    let ids: [String]
    if request.op == "send-group" {
      guard args["confirmed"]?.bool == true, args["from"] == nil, Self.isUser(args) else { return }
      ids = args["targets"]?.array?.compactMap(\.string) ?? []
    } else {
      let wants = Self.cancelsSelfRemoval.union(["choose", "decision-ask", "decision-submit", "decision-resend"])
      // The app opens a session with its terminals to show it.
      let shows = request.op == "open" && args["terminals"]?.bool == true
      guard wants.contains(request.op), !shows, (try? requireOnHost(request, origin: origin)) != nil,
        let id = refusedTarget(request)
      else { return }
      // A host can't end what the session asked for on this Mac, as `resumeRequest` says.
      if case .remote = origin, request.op == "resume" { return }
      ids = [id] + (request.op == "answer" ? approvedTargets(args) : [])
    }
    for id in ids { dropSelfRemoval(id, because: "a request for the session arrived") }
  }

  /// The session that a refused request names. Only `pause` and `resume` also take a project or a scope.
  private func refusedTarget(_ request: Request) -> String? {
    guard ["pause", "resume"].contains(request.op) else { return try? lookup(request.args) }
    guard case .session(let id) = try? pauseTarget(request.args) else { return nil }
    return id
  }

  /// The sessions of the project message whose card the user approved. The card can be closed already.
  private func approvedTargets(_ args: JSON) -> [String] {
    guard args["behavior"]?.string == "allow", Self.isUser(args) else { return [] }
    if let message = (try? chosenCard(args))?.send { return message.targets.map(\.id) }
    return (try? groupMessageStatus(args))?.targets.map(\.id) ?? []
  }

  /// Records that someone acted on the session, which ends a removal that the session asked for unless the job
  /// already moves or deletes its folder. It throws while the job holds the session. `removalRefusal` says when the
  /// job ends the removal at its next check.
  func requireReachable(_ id: String, because reason: String) throws {
    dropSelfRemoval(id, because: reason)
    if let refusal = removalRefusal(id) { throw refusal }
  }

  /// Throws when the job must not go on: another session runs in the folder that it would move or delete, a `resume`
  /// is recreating that folder, or something cancelled the removal that the session asked for. The job calls it while the folder is in place, so
  /// symlinks still resolve. `withFolder` is false for a removal that leaves the folder, or whose folder is gone, and
  /// for a caller that just looked for another session in the folder itself.
  func requireStillRemovable(_ session: Session, withFolder: Bool = true) throws {
    if withFolder, let refusal = sharedRefusal(session) { throw refusal }
    if let refusal = recreatingRefusal(session.id) { throw refusal }
    if let e = entries[session.id], let asked = selfRemoval(session.id)?.selfRequest,
      let reason = selfRemovalCancelled(e, prompts: asked.prompts)
    {
      throw APIError("\(reason), so sbd keeps \(session.mention)")
    }
  }

  /// Drops a removal that the job could not finish when something cancelled it while the job held the session, and
  /// returns whether it did. The job then records no failure, because the user came back to the session.
  func dropCancelledSelfRemoval(_ id: String) -> Bool {
    guard let e = entries[id], let removal = selfRemoval(id), let asked = removal.selfRequest,
      let reason = selfRemovalCancelled(e, prompts: asked.prompts)
    else { return false }
    clearSelfRemoval(id, removal, because: reason)
    return true
  }

  private func clearSelfRemoval(_ id: String, _ removal: Removal, because reason: String) {
    guard let asked = removal.selfRequest else { return }
    dropRemoval(id) {
      recordTurnEndCancelled(id, .removal(asked, requested: removal.requested), because: reason)
    }
  }

  /// Settles a removal that the job didn't stop the session for. A new prompt or a `selfRemovalDropped` reason drops
  /// the removal. Otherwise a subagent runs or a message waits, and the removal waits again in the turn-end slot.
  func settleSelfRemoval(_ id: String, _ removal: Removal) {
    guard let e = entries[id], let asked = removal.selfRequest else { return }
    if let reason = selfRemovalCancelled(e, prompts: asked.prompts) {
      return clearSelfRemoval(id, removal, because: reason)
    }
    do {
      try update(id) {
        $0.removal = nil
        $0.atTurnEnd = Box(.removal(asked, requested: removal.requested))
      }
    } catch {
      return failRemoval(id, error)
    }
    deliverPending(id, after: 0)
  }

  /// Ends each removal that a session asked for and whose folder a run of the job has not moved, as the initial
  /// `selfRemovalDropped` says. It drops one in the turn-end slot or in the job's queue. One that the job ran may
  /// have deleted part of the worktree in place, so it fails, and the user decides with Retry or Keep. `load` calls
  /// it before the job starts.
  func dropSelfRemovalsAfterRestart() {
    for id in entries.keys {
      if selfRemoval(id)?.state == .running {
        failRemoval(id, APIError("sbd restarted while it removed \(mention(id)), and can't tell how far it got."))
      }
      dropSelfRemoval(id, because: Self.restartDropReason)
    }
  }
}

extension Removal {
  /// The request that the session made for its own removal, or nil for every other removal.
  var selfRequest: TurnEndAction.SelfRemoval? {
    prompts.map { .init(branch: branch, remoteBranch: remoteBranch, prompts: $0) }
  }
}
