import Foundation
import SwitchboardCore

/// What sbd keeps about the sweep of `removeDoneAfterDays`. It lives on the state queue and starts over when sbd
/// restarts.
struct AutoRemoval {
  /// When the sweep that runs started, from the tick that starts it until it records its run. A tick starts no second
  /// sweep while it is set.
  var runningSince: Int64?
  /// True once sbd logged that the running sweep takes longer than `Service.autoRemoveEveryMs`.
  var loggedSlow = false
  /// The earliest time at which a tick starts the next sweep.
  var nextRun: Int64 = 0
  var lastRun: AutoRemoveRun?
  /// The reason that sbd last logged for each skipped session. A sweep logs a skip only when its reason changed.
  var logged: [String: String] = [:]
}

/// The sweep that removes each work session that has been Done for `removeDoneAfterDays`. The age counts from the
/// session's `doneSince`, which `recordDoneSince` clears when the session leaves Done, so a session that leaves Done
/// starts over. The sweep hands the sessions to the removal job with the arguments and checks of
/// `sb rm --done --worktree`, so the Removing row's Undo works for them too.
extension Service {
  /// How long after one sweep starts the next one may start.
  static let autoRemoveEveryMs: Int64 = 3_600_000

  /// The `auto-remove` request. With `days`, it saves `removeDoneAfterDays` in config.json, and the next tick
  /// starts a sweep. The answer is the setting and the last sweep since sbd started.
  func autoRemoveRequest(_ args: JSON) throws -> JSON {
    if let value = args["days"] {
      let max = Config.maxRemoveDoneAfterDays
      guard let days = value.int, (0...max).contains(days) else {
        throw APIError("auto-remove takes a whole number of days from 0 to \(max), and 0 turns it off")
      }
      try saveSetting("removeDoneAfterDays", .number(Double(days)))
      removeDoneAfterDays = days
      autoRemoval.nextRun = 0
      logLine(AutoRemoveStatus.sentence(days))
    }
    return try JSON(encoding: AutoRemoveStatus(days: removeDoneAfterDays, lastRun: autoRemoval.lastRun))
  }

  /// Starts a sweep on `autoRemovalQueue` when `removeDoneAfterDays` is on, no sweep runs, and `nextRun` passed. It
  /// runs on the state queue, from the tick.
  func sweepDoneIfDue(now: Int64) {
    guard removeDoneAfterDays > 0 else { return }
    if let since = autoRemoval.runningSince {
      // A git command that hangs keeps the sweep running. A second sweep would wait on the same worktree.
      if now - since > Self.autoRemoveEveryMs, !autoRemoval.loggedSlow {
        logLine("the auto-remove sweep that started \(ago(since, now: now)) still runs, so no new sweep starts")
        autoRemoval.loggedSlow = true
      }
      return
    }
    guard now >= autoRemoval.nextRun else { return }
    autoRemoval.runningSince = now
    autoRemoval.nextRun = now + Self.autoRemoveEveryMs
    let (due, skipped) = autoRemovalCandidates(now: now)
    autoRemovalQueue.async { [self] in sweepDone(due, skipped: skipped, at: now) }
  }

  /// Runs `rm`'s checks on `due`, which read git, then checks the age and `RemovalGuard` again on the state queue
  /// and queues each session that still passes as `rm-queue` does. It runs on `autoRemovalQueue`.
  private func sweepDone(_ due: [String], skipped: [RemovalPlan.Skip], at: Int64) {
    let options = RemovalOptions(worktree: true, remoteBranch: false)
    let plan = planRemoval(due, scope: .done, options)
    let queued: RemovalQueued = queue.sync {
      let again = autoRemovalCandidates(of: plan.remove.map(\.id), now: nowMs())
      var result = enqueueRemovals(again.due, scope: .done, options, auto: true)
      result.skipped = skipped + plan.skip + again.skipped + result.skipped
      finishAutoRemoval(result, at: at)
      return result
    }
    if !queued.queued.isEmpty { runRemovals() }
  }

  /// Sorts `ids`, or every session when nil, into the work sessions that have been Done for `removeDoneAfterDays`
  /// and that `RemovalGuard` lets sbd remove, and the ones past the age that it holds, with the reason. A session
  /// whose delete the user undid while it stayed in the same Done state, so that its `keptDoneSince` equals its
  /// `doneSince`, is skipped too. A session that is not Done, not Done for that long, or that the
  /// removal job holds is in neither list. It runs on the state queue.
  private func autoRemovalCandidates(of ids: [String]? = nil, now: Int64) -> (
    due: [String], skipped: [RemovalPlan.Skip]
  ) {
    guard removeDoneAfterDays > 0 else { return ([], []) }
    let ageMs = Int64(removeDoneAfterDays) * Attention.dayMs
    var due: [String] = []
    var skipped: [RemovalPlan.Skip] = []
    for id in ids ?? entries.keys.sorted() {
      guard let e = entries[id], e.session.removal == nil, let since = e.session.doneSince,
        now - since >= ageMs, summary(id).isRemovableDone
      else { continue }
      let name = e.session.name
      if e.session.keptDoneSince == since {
        skipped.append(
          .init(id: id, name: name, reason: "\(name)'s delete was undone, so it stays until it is Done again"))
        continue
      }
      // `planRemoval` runs `rm`'s own worktree checks, so the guard checks only the turn, the host, and a busy session.
      switch RemovalGuard.check(removalGuardInput(id, name: name, worktree: false)) {
      case .remove: due.append(id)
      case .hold(let reason), .judgment(let reason): skipped.append(.init(id: id, name: name, reason: reason))
      case .gone: continue
      }
    }
    return (due, skipped)
  }

  /// Records when the session entered Done in `doneSince`. When the session leaves Done, it clears `doneSince` and drops
  /// a sweep's removal that the job has not started. The time is
  /// `stateSince`. A `stateSince` from before sbd started came from the replay, which evaluated every event under the
  /// current session, so sbd's start time stands in for it. That covers a session that was Done before sbd recorded
  /// `doneSince`. It runs on the state queue.
  func recordDoneSince(_ id: String, _ verdict: Verdict) {
    guard let e = entries[id] else { return }
    let since = verdict.state == .done ? e.session.doneSince ?? max(e.facts.stateSince, startedAt) : nil
    guard since != e.session.doneSince else { return }
    // A `doneSince` that outlived its Done would make the next Done look old enough for the sweep.
    logFailure("can't record when \(id) entered Done") {
      try update(id, keepUnsaved: true) { $0.doneSince = since }
    }
    // A session that comes back to Done before the job reaches it would otherwise go before its new age passed.
    if since == nil { dropUnstartedAutoRemoval(id) }
  }

  /// Records the sweep as the last run and logs each queued session and each skip whose reason changed. It runs on
  /// the state queue.
  private func finishAutoRemoval(_ result: RemovalQueued, at: Int64) {
    autoRemoval.runningSince = nil
    autoRemoval.loggedSlow = false
    autoRemoval.lastRun = AutoRemoveRun(at: at, queued: result.queued, skipped: result.skipped)
    for id in result.queued { logLine("auto-remove queued \(id), Done for \(removeDoneAfterDays) days or longer") }
    var logged: [String: String] = [:]
    for skip in result.skipped {
      if autoRemoval.logged[skip.id] != skip.reason { logLine("auto-remove skipped \(skip.id): \(skip.reason)") }
      logged[skip.id] = skip.reason
    }
    autoRemoval.logged = logged
  }
}
