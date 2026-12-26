import Foundation
import SwitchboardCore

/// sbd's removal job. `rm-queue` records a queued `Removal` on each session
/// and starts the job, which runs `rm`'s phases on one session at a time on
/// `removalQueue`, off the state queue.
extension Service {
  /// The refusal for a request that would start or reach a session that the
  /// removal job holds, or nil. It runs on the state queue.
  func removalRefusal(_ id: String) -> APIError? {
    guard let e = entries[id], e.session.removal?.holdsSession == true else { return nil }
    // The job reads the reason before it stops the session and before it moves or deletes the folder.
    if selfRemoval(id) != nil, e.selfRemovalDropped != nil {
      return APIError("\(id) was being deleted, and sbd cancelled that. Try again in a moment")
    }
    return APIError("\(id) is being deleted")
  }

  /// Whether `rm`, `cleanup`, or `done` is removing the session's files. It runs on the state queue.
  func isRemovingFiles(_ id: String) -> Bool { removing.contains(id) || doneWorktreeHeld.contains(id) }

  /// The refusal for a request that would change a session whose files `rm`, `cleanup`, or `done` is removing, or nil.
  /// It runs on the state queue.
  func removingRefusal(_ id: String) -> APIError? {
    if let refusal = doneWorktreeRefusal(id) { return refusal }
    return removing.contains(id) ? APIError("\(id) is being deleted") : nil
  }

  /// The refusal for a request that would start or change a session that the removal job holds or that `rm` or
  /// `cleanup` is removing, or nil. It runs on the state queue.
  func beingDeletedRefusal(_ id: String) -> APIError? { removalRefusal(id) ?? removingRefusal(id) }

  /// The refusal for a removal of a session that `followup start` is starting, `merge` is merging, or `resume` is
  /// recreating the worktree of, or nil. It runs on the state queue.
  func busyRefusal(_ id: String) -> APIError? {
    if let refusal = recreatingRefusal(id) { return refusal }
    if starting.contains(id) { return APIError("\(mention(id)) is starting") }
    if merging.contains(id) { return APIError("\(mention(id)) is merging its PR") }
    return nil
  }

  /// Who runs `rm`'s phases on a session: a synchronous `rm`, or the removal job.
  enum RemovalRunner {
    case rm
    case job

    /// The clause, in lower case, that tells the user how to try the removal again.
    var again: String {
      switch self {
      case .rm: "run `\(Service.removalCommand)` again"
      case .job: "retry the delete"
      }
    }
  }

  /// The ids in `resolving` that a removal phase passes to `checkTodos`. For
  /// the job, it drops the ids whose to-dos are no longer open, so a to-do
  /// that the user resolved by hand does not fail the removal. For `rm`, it
  /// returns `resolving`, and `checkTodos` refuses an id that names no open
  /// to-do. It runs on the state queue.
  func removalResolving(_ id: String, _ resolving: Set<String>, for runner: RemovalRunner) -> Set<String> {
    guard runner == .job, let session = entries[id]?.session else { return resolving }
    return resolving.intersection(session.openTodos.map(\.id))
  }

  /// Runs `change` on each session in `ids` in one store transaction. When the store refuses a later session or the
  /// commit, this puts each entry's session back as it was and throws. It runs on the state queue.
  func updateOrRestore(_ ids: [String], _ change: (String, inout Session) -> Void) throws {
    guard !ids.isEmpty else { return }
    let before = ids.map { entries[$0]?.session }
    do {
      try store.transaction {
        for id in ids { try update(id) { change(id, &$0) } }
      }
    } catch {
      for case (let id, let session?) in zip(ids, before) { entries[id]?.session = session }
      throw error
    }
  }

  /// How long after `rm-queue` the job starts a session, from `removalDelaySeconds`.
  var removalDelayMs: Int64 { Int64(config.removalDelaySeconds) * 1000 }

  /// `rm-retry` queues a failed removal again with no delay, and refuses a session that is
  /// starting, merging, or that `rm` or `cleanup` is removing. `rm-keep`
  /// moves the worktree's folder back from the trash, then clears the
  /// removal, and the session goes back to the state its events give it. A
  /// folder that can't move back keeps the removal, and so does one whose
  /// worktree record git already dropped.
  /// Both drop a removal that the session asked for and that hasn't stopped the session, before any refusal.
  /// `rm-retry` makes the removal the user's, so the job runs it as it runs one that the user queued.
  /// Both refuse a session with no failed removal. `removal-notices` lists the notices,
  /// oldest first. `removal-notice-dismiss` deletes the notice `id`.
  func removalRequest(_ op: String, _ args: JSON) throws -> JSON {
    switch op {
    case "rm-retry":
      dropSelfRemoval(try lookup(args), because: "the user retried the delete")
      let id = try failedRemoval(args)
      if let refusal = removingRefusal(id) ?? busyRefusal(id) { throw refusal }
      try update(id) {
        $0.removal?.state = .queued
        $0.removal?.notBefore = nowMs()
        $0.removal?.error = nil
        // The user asks for this delete. So a prompt since the session's own request doesn't drop it, and neither do
        // the checks of a removal that the sweep queued.
        $0.removal?.prompts = nil
        $0.removal?.auto = false
      }
      removalOrder.append(id)
      runRemovals()
      return try JSON(encoding: summary(id))
    case "rm-keep":
      dropSelfRemoval(try lookup(args), because: "the user kept the session")
      let id = try failedRemoval(args)
      try restoreFromTrash(id)
      try clearRemoval(id)
      return try JSON(encoding: summary(id))
    case "rm-cancel":
      return try JSON(encoding: cancelRemovals(args))
    case "removal-notices":
      return try JSON(encoding: store.removalNotices())
    case "removal-notice-dismiss":
      guard let id = args["id"]?.int else { throw APIError("removal-notice-dismiss needs the notice's id") }
      try store.deleteRemovalNotice(id: Int64(id))
      return [:]
    default:
      throw APIError("unknown request \(op)")
    }
  }

  /// Clears the session's removal, so its state comes from its events again. It runs on the state queue.
  func clearRemoval(_ id: String) throws {
    try update(id) { $0.removal = nil }
  }

  /// Clears a failed removal after a main-session prompt, a launch, a resume, `undone`, or `unpaused`. It clears
  /// the removal only when the session runs on this Mac, a folder is at `cwd`, nothing is at the trash path, the
  /// removal has not recorded `released`, and `rm`, `cleanup`, or `done` is not removing the session's files.
  /// `released` and the folder at `cwd` stand in for git still listing the worktree. Otherwise it keeps the removal
  /// and logs why. It never moves a folder, because moving one back from the trash is Keep's job. `fold` calls it for
  /// each new event, and replay at startup does not. It runs on the state queue.
  func dropStaleFailedRemoval(_ id: String, event: Event) {
    let comesBack =
      switch event.kind {
      case "UserPromptSubmit": !event.fromSubagent
      case "started", "resumed", "undone", "unpaused": true
      default: false
      }
    guard comesBack, let session = entries[id]?.session, let removal = session.removal, removal.state == .failed
    else { return }
    let kept: String? =
      if isRemovingFiles(id) {
        "`rm`, `cleanup`, or `done` is removing its files"
      } else if let host = session.host {
        "it runs on \(host), where sbd can't check its folder"
      } else if let trash = trashedFolder(id) {
        "its folder is in the trash at \(trash)"
      } else if removal.released {
        "git no longer lists \(session.cwd) as a worktree"
      } else if !folderExists(session.cwd) {
        "\(session.cwd) is not a folder"
      } else {
        nil
      }
    if let kept {
      logLine("kept the failed removal of \(id) after \(event.kind): \(kept)")
      return
    }
    logFailure("can't clear the failed removal of \(id) after \(event.kind)") { try clearRemoval(id) }
  }

  /// The session that `args` names, or throws unless it has a failed removal. It runs on the state queue.
  private func failedRemoval(_ args: JSON) throws -> String {
    let id = try lookup(args)
    if let refusal = removalRefusal(id) { throw refusal }
    guard entries[id]?.session.removal != nil else { throw APIError("\(id) has no failed removal") }
    return id
  }

  /// Clears the queued removal of each session in `sessions`. The job stopped nothing yet, so the session is as
  /// it was before `rm-queue`. It clears a queued removal whose `notBefore` passed too. It records the session's
  /// `doneSince` as `keptDoneSince`, so the `removeDoneAfterDays` sweep doesn't queue it again in the same state. It
  /// refuses each id that names no session, no removal, a running or failed removal, or a queued removal whose
  /// folder is in the trash. A refusal does not stop the other ids. It runs on the state queue.
  private func cancelRemovals(_ args: JSON) throws -> RemovalCancelled {
    var result = RemovalCancelled(cancelled: [], refused: [])
    for id in try idList(args, key: "sessions", op: "rm-cancel") {
      guard let session = entries[id]?.session else {
        result.refused.append(.init(id: id, name: id, reason: "no session \(id)"))
        continue
      }
      let refusal: String? =
        switch session.removal?.state {
        case nil: "\(id) is not being deleted"
        case .running: "\(id) is already being deleted"
        case .failed: "the delete of \(id) failed, and Keep brings it back"
        // A retried removal can be queued with its folder still in the trash, and clearing it would leave the
        // folder for the purge.
        case .queued: trashedFolder(id).map { "\(id) is already being deleted: its folder is in the trash at \($0)" }
        }
      if let refusal {
        result.refused.append(.init(id: id, name: session.name, reason: refusal))
        continue
      }
      do {
        try update(id) {
          $0.removal = nil
          $0.keptDoneSince = $0.doneSince
        }
      } catch {
        result.refused.append(.init(id: id, name: session.name, reason: "\(error)"))
        continue
      }
      removalOrder.removeAll { $0 == id }
      deliverPending(id, after: 0)
      result.cancelled.append(id)
    }
    if !result.cancelled.isEmpty { runRemovals() }
    return result
  }

  /// Rebuilds the job's order from the stored removals after a restart, the
  /// running removal first, and starts the job. A running removal starts
  /// over from `rm`'s checks, or continues from the trash as `runRemoval`
  /// says. A failed removal waits for `rm-retry`. It runs on the state queue.
  func resumeRemovals() {
    let held = entries.values.compactMap { e in e.session.removal.map { (id: e.session.id, removal: $0) } }
      .filter(\.removal.holdsSession)
    removalOrder = held.sorted {
      ($0.removal.state == .running ? 0 : 1, $0.removal.requested, $0.id)
        < ($1.removal.state == .running ? 0 : 1, $1.removal.requested, $1.id)
    }.map(\.id)
    if !removalOrder.isEmpty { runRemovals() }
  }

  /// Runs the queued removals on `removalQueue`, one at a time, in the order
  /// that `removalOrder` gives, until none is due. A call while the job
  /// runs adds a pass that finds nothing to do. Every change to the queue
  /// calls it, and so does `removalWake`, so each pass sees the current
  /// queue and clock.
  func runRemovals() {
    removalQueue.async { [self] in
      while let next = queue.sync(execute: { takeNextRemoval() }) {
        waitAtGate("hold-removal")
        runRemoval(next.id, next.removal)
      }
    }
  }

  /// Takes the first session in `removalOrder` whose removal is running, or
  /// queued with its `notBefore` passed, and records it as running. It drops
  /// the sessions that the job no longer holds. When the rest all wait for
  /// their `notBefore`, it sets `removalWake` for the earliest one and
  /// returns nil. It runs on the state queue.
  private func takeNextRemoval() -> (id: String, removal: Removal)? {
    removalWake?.cancel()
    removalWake = nil
    let now = nowMs()
    while true {
      removalOrder.removeAll { entries[$0]?.session.removal?.holdsSession != true }
      guard let index = removalOrder.firstIndex(where: { entries[$0]?.session.removal?.startsAfter(now) == false })
      else {
        wakeRemovals(now: now)
        return nil
      }
      let id = removalOrder.remove(at: index)
      guard var removal = entries[id]?.session.removal else { continue }
      // `rm-queue` and `rm-retry` refuse a session that `rm` or `cleanup` is removing. This check covers any other path.
      if let refusal = removingRefusal(id) {
        failRemoval(id, refusal)
        continue
      }
      removal.state = .running
      do {
        try update(id) { $0.removal = removal }
      } catch {
        // If the job went on, memory would still show the removal as queued, and `rm-cancel` could clear it while the
        // job deletes the files.
        failRemoval(id, APIError("sbd couldn't record that the delete runs: \(error)"))
        continue
      }
      return (id, removal)
    }
  }

  /// Sets `removalWake` to start a pass at the earliest `notBefore` in `removalOrder`. The timer counts wall time,
  /// so it keeps counting while the Mac sleeps. A `clock` advance in a test starts its own pass. It runs on the
  /// state queue.
  private func wakeRemovals(now: Int64) {
    guard let earliest = removalOrder.compactMap({ entries[$0]?.session.removal?.notBefore }).min() else { return }
    let wake = DispatchWorkItem { [self] in runRemovals() }
    removalWake = wake
    queue.asyncAfter(wallDeadline: .now() + .milliseconds(Int(clamping: max(earliest - now, 0))), execute: wake)
  }

  /// Runs `rm`'s phases on the session with the removal's arguments, at the
  /// session's site, as `removeAtSite` says. On this Mac, the worktree goes
  /// through the trash as `releaseThroughTrash` says, and the trash folder is
  /// purged once the session is forgotten. A removal whose folder an earlier
  /// run moved to the trash continues from there, as `folderInTrash` says.
  /// It resolves the to-dos in the removal's `resolve` that are still open,
  /// and a to-do that is open and not in `resolve` fails the removal. A
  /// failure before the session is forgotten records the removal as failed
  /// with `rm`'s message, and the session stays. A branch or remote branch
  /// that stayed becomes a removal notice, stored as the session is forgotten.
  /// A turn that runs, or a message that waits, when the job would stop a removal that the
  /// `removeDoneAfterDays` sweep queued drops the removal instead, unless an
  /// earlier run moved the folder to the trash. A removal that the session asked for goes to `settleSelfRemoval` then.
  /// When such a removal fails after something cancelled it, and its folder is in place, the job drops it instead.
  /// It runs on `removalQueue`.
  private func runRemoval(_ id: String, _ removal: Removal) {
    do {
      let inTrash = try folderInTrash(id, removal)
      var trash: String?
      _ = try removeAtSite(
        id, worktree: removal.worktree, branch: removal.branch, remoteBranch: removal.remoteBranch,
        resolving: Set(removal.resolve), caller: queue.sync { removalCallers[id] },
        stopRefusal: inTrash == nil && !removal.released ? stopRefusal(for: removal) : nil, by: .job
      ) { check, checked, site in
        trash = try releaseThroughTrash(check, checked, removal, inTrash: inTrash)
        if trash == nil {
          waitAtGate("hold-removal-delete")
          try queue.sync {
            // The checks ran before the stop, and nothing checked a folder that came back since.
            if checked.repo != nil, check.folderGone, site.hostName == nil, site.machine.exists(check.session.cwd) {
              throw APIError("\(check.session.cwd) came back during the removal, so sbd kept it. Try again")
            }
            try requireStillRemovable(check.session, withFolder: checked.repo != nil && !check.folderGone)
            deletingInPlace = id
          }
          if let repo = checked.repo {
            try releaseWorktree(
              check.session, repo: repo, branchName: checked.branchName, tracked: check.tracked,
              folderGone: check.folderGone, at: site)
          }
        }
        return releaseBranches(
          check.session, repo: checked.repo, branch: checked.branch, supacode: checked.supacode, pr: checked.pr,
          remoteBranch: check.remoteTarget, at: site)
      }
      if let trash { purge(trash) }
      queue.sync { removalCallers[id] = nil }
    } catch let error as NotIdleError where removal.auto {
      queue.sync { dropAutoRemoval(id, because: error.description) }
    } catch is NotIdleError where removal.selfRequest != nil {
      queue.sync { settleSelfRemoval(id, removal) }
    } catch {
      queue.sync { if !dropCancelledSelfRemoval(id) { failRemoval(id, error) } }
    }
    queue.sync { deletingInPlace = nil }
  }

  /// Clears a removal that the `removeDoneAfterDays` sweep queued and that the job has not started, when the session
  /// left Done. A removal whose folder already moved goes on, so the folder doesn't stay in the trash. It runs on the
  /// state queue.
  func dropUnstartedAutoRemoval(_ id: String) {
    guard let e = entries[id], let removal = e.session.removal, removal.auto, removal.state == .queued,
      folderInPlace(id, removal)
    else { return }
    dropAutoRemoval(id, because: "\(e.session.name) is no longer in Done")
  }

  /// Clears a removal that the `removeDoneAfterDays` sweep queued, so the session stays where it was, and pastes the
  /// messages that waited while the job held it. It runs on the state queue.
  private func dropAutoRemoval(_ id: String, because reason: String) {
    dropRemoval(id) { logLine("auto-remove dropped \(id): \(reason)") }
  }

  /// Clears a removal that stopped nothing, runs `log`, and pastes the messages that waited while the job held the
  /// session. When the store can't save the change, the removal fails instead. It runs on the state queue.
  func dropRemoval(_ id: String, log: () -> Void) {
    do {
      try clearRemoval(id)
    } catch {
      return failRemoval(id, error)
    }
    removalOrder.removeAll { $0 == id }
    log()
    deliverPending(id, after: 0)
  }

  /// Whether no run of the job moved the session's folder.
  func folderInPlace(_ id: String, _ removal: Removal) -> Bool {
    !removal.released && trashedFolder(id) == nil
  }

  /// The check that refuses a removal that the user didn't queue when its stop would begin. The user's own removal
  /// gives nil, because it stops a turn that runs.
  private func stopRefusal(for removal: Removal) -> ((Entry) -> NotIdleError?)? {
    if let prompts = removal.prompts {
      return { e in
        self.selfRemovalMayStop(e, prompts: prompts)
          ? nil : NotIdleError(description: "\(e.session.name) isn't idle")
      }
    }
    return removal.auto ? notIdle : nil
  }

  /// Records the removal as failed, and pastes the messages that waited
  /// while the job held the session. It runs on the state queue.
  func failRemoval(_ id: String, _ error: any Error) {
    guard entries[id]?.session.removal != nil else {
      logLine("the removal of \(id) failed after the session went: \(error)")
      return
    }
    logFailure("can't record that the removal of \(id) failed") {
      try update(id, keepUnsaved: true) {
        $0.removal?.state = .failed
        $0.removal?.error = "\(error)"
      }
    }
    deliverPending(id, after: 0)
  }
}
