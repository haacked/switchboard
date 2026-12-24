import Foundation
import SwitchboardCore

/// What sbd records when it starts to stop a session's panes before it deletes the session's folder.
struct PaneStop {
  /// The claude that got SIGTERM, when one ran.
  var claudePid: Int?
  /// The panes' processes and every process below them, each with its start time in microseconds since the epoch. A
  /// start time that sbd couldn't read is 0.
  var processes: [Int: Int64]
  /// sbd itself, every pane's process on this Mac, each of their ancestors, and sbd's tmux servers. A stop of
  /// leftovers never signals them, because their exit ends sessions.
  var spared: Set<Int> = []
  /// The process that sent the request and each of its parents. A stop of leftovers never signals them.
  var caller: Set<Int> = []
  /// The pids in `processes` that ran at or below the Claude pane.
  var inClaudePane: Set<Int> = []

  /// The pids in `table` that belong to the session: each process in `processes` that still runs, and every process
  /// below one that ran in the Claude pane. claude starts processes all the time, so `table` lists some that started
  /// after the record. Such a process below the shell pane is left out, because the user may have started it.
  func ownPids(in table: ProcessTable) -> Set<Int> {
    let running = Self.running(processes, in: table)
    return running.union(table.descendants(of: Array(running.intersection(inClaudePane))))
  }

  /// The holders of the folder that still run and that are neither the session's own nor spared. `sorted` holds the
  /// own processes that `SessionProcesses.classify` found, some of which run below no pane. `table` is one that sbd
  /// read after `holders`, so a holder that it doesn't list has exited. A failed read gives an empty table, and then
  /// every holder is foreign.
  func foreign(_ holders: [FolderUser], sorted: [Int: Int64], in table: ProcessTable) -> [FolderUser] {
    guard !table.all.isEmpty else { return holders }
    let own = table.descendants(of: Array(Self.running(sorted, in: table)))
    let known = spared.union(ownPids(in: table)).union(own)
    return holders.filter { holder in
      guard let row = table.row(holder.pid), !row.isZombie else { return false }
      return !known.contains(holder.pid)
    }
  }

  /// The pids that still name the process with the start time given. A start time of 0 matches nothing.
  private static func running(_ starts: [Int: Int64], in table: ProcessTable) -> Set<Int> {
    Set(starts.filter { $0.value != 0 && table.row($0.key)?.startTime == $0.value }.keys)
  }
}

/// Who sent a request.
public enum Caller: Sendable {
  /// sbd itself, or a test that calls `handle` directly.
  case inProcess
  /// A client on sbd's socket, with the pid and the audit token that the kernel recorded at connect. Each is nil when
  /// sbd couldn't read it.
  case client(pid: Int?, auditToken: audit_token_t? = nil)
  /// The phone page, for the enrolled device that signed the request. Only sbd's web handler builds it, after it
  /// verifies the device's passkey assertion. The handler sets `chosen` to false. `triageRequest` sets it to true for
  /// the `send` or `answer` that it makes from the page's `choose`. No socket client can produce this case.
  case web(device: String, chosen: Bool = false)

  /// The client's pid, or nil for `.inProcess` or a pid that sbd couldn't read.
  var pid: Int? { if case .client(let pid, _) = self { pid } else { nil } }

  var isWeb: Bool { if case .web = self { true } else { false } }

  /// The client's pid and each of its parents, read live, or nil for `.inProcess`. A client
  /// whose pid sbd can't read throws, because sbd then can't show that the client runs
  /// outside the session that `command` would stop.
  func ancestry(command: String) throws -> Set<Int>? {
    guard case .client(let pid, _) = self else { return nil }
    guard let pid, let ancestry = Processes.ancestors(of: pid) else {
      throw APIError("sbd can't tell which process sent `\(command)`. Run it from a terminal outside the session.")
    }
    return ancestry
  }

  /// The processes that a sweep must spare because they sent the request: the client's pid and each of its parents,
  /// or none when no client on this Mac sent it. It is nil when sbd can't read them, and then no sweep may run.
  func sweepAncestry() -> Set<Int>? {
    guard case .client(let pid, _) = self else { return [] }
    return pid.flatMap(Processes.ancestors(of:))
  }

  /// The caller's processes for a removal: `ancestry`, which throws for an unreadable client, when the worktree goes,
  /// and `sweepAncestry` when it stays.
  func removalAncestry(worktree: Bool) throws -> Set<Int>? {
    worktree ? try ancestry(command: Service.removalCommand) ?? [] : sweepAncestry()
  }
}

extension Service {
  /// The pids of the session's `panes` that still run. It runs on the state queue.
  func livePanePids(_ id: String, panes: [Pane] = [.claude, .shell]) -> [Int] {
    panes.compactMap { paneRow(id, $0) }.flatMap(\.livePids).filter(Processes.isValidPid)
  }

  /// Whether `ancestry` holds the pid of a live pane of `panes` of a session on this Mac. A session on a host never
  /// holds a local caller, because its pane pids belong to the host. It runs on the state queue.
  func isInside(_ id: String, _ ancestry: Set<Int>, panes: [Pane] = [.claude, .shell]) -> Bool {
    entries[id]?.session.host == nil && !ancestry.isDisjoint(with: livePanePids(id, panes: panes))
  }

  /// Where a client with `ancestry` runs: the sessions on this Mac whose panes or headless and script runs it runs
  /// below, in id order, and whether it runs below sbd's tmux server. A program that a session starts with
  /// `tmux new-session` or `tmux new-window` runs below the server and outside every pane. A run's pid counts only
  /// while its start time matches the one that sbd recorded, so a reused pid places no client. It runs on the state
  /// queue, after `install` of a fresh snapshot.
  func callerPlace(_ ancestry: Set<Int>) -> (inside: [String], inServer: Bool) {
    let servers = Set(mac.snapshot.panes.values.map(\.server).filter(Processes.isValidPid))
    // A run outlives its schedule and its session by up to its kill grace, so its session needn't be in `entries`.
    // A run whose start time sbd couldn't read counts by its pid alone, so the check fails closed.
    let runs = runsInFlight.values.filter {
      ancestry.contains($0.pid) && ($0.start == 0 || Processes.startTime(of: $0.pid) == $0.start)
    }
    let inside = Set(entries.keys.filter { isInside($0, ancestry) }).union(runs.map(\.session))
    return (inside.sorted(), !ancestry.isDisjoint(with: servers))
  }

  /// The refusal for a caller that runs below the session's Claude or shell pane, or nil.
  /// A stop would wait on such a caller, which waits on sbd, so the stop could never
  /// finish. It returns nil for a nil `ancestry`. It runs on the state queue. A client's ancestry holds pids
  /// of this Mac. A request from a host's socket never reaches this, because `HostScope` refuses `rm`, `cleanup`,
  /// and `rm-done` from a host. So a client is never inside a session on a host. The pids of such a session's
  /// panes belong to the host, so it returns nil for it.
  func insideRefusal(_ id: String, _ ancestry: Set<Int>?, command: String) -> APIError? {
    guard let ancestry, isInside(id, ancestry) else { return nil }
    return APIError(
      "`\(command)` runs inside \(mention(id)), so it would stop itself. Run it from a terminal outside the session.")
  }

  /// Stops the session's panes before its worktree goes: runs `beginStop` with `beginPaneStop`, then
  /// `finishPaneStop`. `beginPaneStop` refuses a caller inside the session. With `cancelRunsFirst`, that refused
  /// request has already cancelled the session's runs, and without it the runs go on. `onStop` runs once
  /// `beginPaneStop` has told a running claude to exit. It runs off the state queue.
  func stopPanes(
    of session: Session, in scope: SiteScope, ancestry: Set<Int>?, queuedBy: Set<Int> = [], command: String,
    again: String, stoppingOrphans: Bool = true, cancelRunsFirst: Bool, beforeInstall: () throws -> Void,
    afterInstall: () throws -> Void = {}, onStop: () -> Void = {}
  ) throws {
    let stop = try beginStop(of: session, in: scope, beforeInstall: beforeInstall, afterInstall: afterInstall) {
      // A run sbd started is below no pane, so no pane stop reaches it.
      if cancelRunsFirst { cancelRuns(of: session.id) }
      let stop = try beginPaneStop(session.id, ancestry: ancestry, queuedBy: queuedBy, command: command)
      if stop.claudePid != nil { onStop() }
      if !cancelRunsFirst { cancelRuns(of: session.id) }
      return stop
    }
    try finishPaneStop(session, stop, again: again, stoppingOrphans: stoppingOrphans)
  }

  /// Takes a fresh snapshot of the session's site, then runs these in one block of the state queue: `beforeInstall`,
  /// the install of the snapshot, `afterInstall`, the refusals for a failed scope and for an orphaned restore, and
  /// `stop`. It returns what `stop` returns. It runs off the state queue.
  func beginStop<Stop>(
    of session: Session, in scope: SiteScope, beforeInstall: () throws -> Void, afterInstall: () throws -> Void,
    stop: () throws -> Stop
  ) throws -> Stop {
    let fresh = try freshSnapshot(of: session)
    return try queue.sync {
      try beforeInstall()
      install(fresh, of: session)
      try afterInstall()
      try scope.require()
      if let refusal = orphanedRestoreRefusal(session.id) { throw refusal }
      return try stop()
    }
  }

  /// Records every process below the session's panes, closes the shell pane,
  /// and sends SIGTERM to claude. It runs on the state queue, after `install`
  /// of a fresh snapshot, because it reads the panes' processes from it. It throws for a session on a host
  /// whose snapshot sbd can't read, because it would then find no process to wait for.
  /// It first throws `insideRefusal` for a caller inside the session, so a refusal stops nothing. `queuedBy` holds the
  /// processes that queued a removal, which the removal job passes instead of `ancestry`.
  func beginPaneStop(_ id: String, ancestry: Set<Int>?, queuedBy: Set<Int> = [], command: String) throws -> PaneStop {
    try requireRead(id)
    if let refusal = insideRefusal(id, ancestry, command: command) { throw refusal }
    var stop = recordPanes(id, caller: queuedBy.union(ancestry ?? []))
    try closePane(id, .shell, at: site(of: id))
    if case .running(let pid) = claudeState(id) {
      try stopClaude(id, pid)
      stop.claudePid = pid
    }
    return stop
  }

  /// The record of every process at or below the session's live panes, before anything stops. It runs on the state
  /// queue, after `install` of a fresh snapshot.
  func recordPanes(_ id: String, caller: Set<Int>) -> PaneStop {
    let table = processes(of: id)
    let processes = Dictionary(
      uniqueKeysWithValues: table.descendants(of: livePanePids(id)).map { ($0, table.row($0)?.startTime ?? 0) })
    return PaneStop(
      claudePid: nil, processes: processes, spared: paneAncestry(), caller: caller,
      inClaudePane: table.descendants(of: livePanePids(id, panes: [.claude])))
  }

  /// Returns once claude has exited, the Claude pane is closed, every process
  /// that `stop` recorded has exited, and no process uses the session's folder
  /// as `Processes.using` defines it. It runs off the state queue. A claude
  /// that has not exited `stopWaitSeconds` after SIGTERM throws, and its pane stays open, so
  /// that a later call finds it. For a session on this Mac, it sorts the processes that still run as
  /// `SessionProcesses.classify` describes. With `stoppingOrphans`, it counts the orphan trees that `OrphanTrees` finds
  /// stoppable as the session's own. Without it, a process that nothing attributes to the session is foreign, as
  /// `attributedOnly` of `sessionProcesses` describes. Once none of them is foreign, sbd stops the session's own as
  /// `stopLeftovers` describes. A foreign process that still runs `stopWaitSeconds` after the pane closes throws a
  /// refusal that names it and its reason.
  /// sbd then signals none of the processes, because the user may want to keep them. A process that still runs after
  /// the stop throws. A session on a host keeps every process, as `finishRemotePaneStop` describes.
  /// `again` is the clause, in lower case, that tells the user how to try again.
  func finishPaneStop(_ session: Session, _ stop: PaneStop, again: String, stoppingOrphans: Bool = true) throws {
    // A process can write to the folder until it exits. `worktree remove` deletes ignored files.
    let site = self.site(for: session)
    if let pid = stop.claudePid, try !waitForExit([pid], seconds: config.stopWaitSeconds, at: site).isEmpty {
      throw APIError(
        "\(session.mention)'s claude had not exited when sbd stopped waiting for it. Once it has, \(again).")
    }
    try closePane(session.id, .claude, at: site)
    guard site.hostName == nil else { return try finishRemotePaneStop(session, stop, again: again, at: site) }
    // `checkRemoval` refuses a folder that another session runs in only while the folder exists.
    let countsUsers = try !site.folderGone(session.cwd) || folderIsTheSessionsAlone(session, at: site)
    let found = try settledProcesses(
      session, stop, countingUsers: countsUsers, stoppingOrphans: stoppingOrphans,
      attributedOnly: !stoppingOrphans, at: site
    ) { !$0.foreign.isEmpty }
    guard found.sorted.foreign.isEmpty else {
      throw APIError(
        SessionProcesses.refusal(
          found.sorted.foreign, in: found.table, cwd: session.cwd, mention: session.mention, again: again))
    }
    guard !found.sorted.own.isEmpty else { return }
    try stopLeftovers(found.sorted.own, of: session, at: site)
    let after = try sessionProcesses(
      session, stop, countingUsers: countsUsers, stoppingOrphans: stoppingOrphans,
      attributedOnly: !stoppingOrphans, at: site)
    guard !after.sorted.isEmpty else { return }
    throw APIError(after.sorted.failedStop(in: after.table, mention: session.mention, again: again))
  }

  /// A read of the site's processes, and the processes that use the session's folder sorted as
  /// `SessionProcesses.classify` describes. sbd reads the processes before and after the folder's users, so the
  /// second table lists each user that still runs. Once the folder is gone, a process is foreign only when `stop`
  /// recorded it, because no file is left for another process to lose. Without `countingUsers`, only the processes
  /// that `stop` recorded count. With `stoppingOrphans`, the trees that `OrphanTrees` finds stoppable count as the
  /// session's own while `orphanRule` allows it. With `attributedOnly`, a process whose environment the kernel hides
  /// is foreign unless `stop` recorded it, because nothing shows that the session started it.
  private func sessionProcesses(
    _ session: Session, _ stop: PaneStop, countingUsers: Bool, stoppingOrphans: Bool = false,
    attributedOnly: Bool = false, at site: any SessionSite
  ) throws -> (sorted: SessionProcesses, table: ProcessTable) {
    let rule = stoppingOrphans ? try orphanRule(for: session, at: site) : nil
    let before = countingUsers ? try site.processes() : nil
    let users = countingUsers ? try site.folderUsers(session.cwd) : []
    let table = try site.processes()
    var sorted = SessionProcesses.classify(
      users: users, before: before, table: table, recorded: stop.processes, sessionId: session.id,
      startedSince: session.created, sparing: stop.spared, caller: stop.caller, orphans: rule,
      environment: { pid in
        let environment = ProcessTable.environment(of: pid_t(pid))
        if attributedOnly, case .hidden = environment { return .unreadable }
        return environment
      })
    if try site.folderGone(session.cwd) {
      sorted.foreign.removeAll { stop.processes[$0.pid] == nil }
    }
    return (sorted, table)
  }

  /// `sessionProcesses`, read again every 0.25 s for up to `stopWaitSeconds` while `waits` holds for the result.
  func settledProcesses(
    _ session: Session, _ stop: PaneStop, countingUsers: Bool, stoppingOrphans: Bool = false,
    attributedOnly: Bool = false, at site: any SessionSite, while waits: (SessionProcesses) -> Bool
  ) throws -> (sorted: SessionProcesses, table: ProcessTable) {
    let deadline = Date().addingTimeInterval(config.stopWaitSeconds)
    var found = try sessionProcesses(
      session, stop, countingUsers: countingUsers, stoppingOrphans: stoppingOrphans,
      attributedOnly: attributedOnly, at: site)
    while waits(found.sorted), Date() < deadline {
      Thread.sleep(forTimeInterval: 0.25)
      found = try sessionProcesses(
        session, stop, countingUsers: countingUsers, stoppingOrphans: stoppingOrphans,
        attributedOnly: attributedOnly, at: site)
    }
    return found
  }

  /// What `OrphanTrees` needs for a delete of the session's folder, or nil unless the folder exists, is a linked git
  /// worktree, and no other session runs in it. It runs off the state queue.
  private func orphanRule(for session: Session, at site: any SessionSite) throws -> OrphanTrees.Rule? {
    guard try !site.folderGone(session.cwd), try folderIsTheSessionsAlone(session, at: site) else { return nil }
    return OrphanTrees.Rule(
      otherSessions: queue.sync { Set(entries.keys).subtracting([session.id]) },
      servers: Set(try site.terminals().checkedPanes().values.map(\.server)))
  }

  /// Stops the session's own processes when its folder stays, as after `done` or an `rm` that keeps the worktree. It
  /// signals only the processes that `SessionProcesses.detached` returns and that started by `limit`, in microseconds
  /// since the epoch, and only while `wanted` holds. A foreign process refuses nothing here. A failure is logged. A
  /// session on a host keeps its processes, because a host's process list holds no start times. It runs off the state
  /// queue.
  func sweepLeftovers(
    of session: Session, _ stop: PaneStop, startedBy limit: Int64 = .max, while wanted: () -> Bool = { true }
  ) {
    guard session.host == nil else { return }
    logFailure("can't stop the leftover processes of \(session.id)") {
      let site = self.site(for: session)
      if let pid = stop.claudePid { _ = try waitForExit([pid], seconds: config.stopWaitSeconds, at: site) }
      // A job of the shell pane has the pane's terminal until the pane's shell exits.
      _ = try settledProcesses(session, stop, countingUsers: false, at: site) {
        $0.foreign.contains { $0.reason == .terminal }
      }
      let found = try sessionProcesses(
        session, stop, countingUsers: try folderIsTheSessionsAlone(session, at: site), at: site)
      let own = found.sorted.detached(in: found.table, recorded: stop.processes).filter { $0.value <= limit }
      guard !own.isEmpty, wanted() else { return }
      try stopLeftovers(own, of: session, at: site)
    }
  }

  /// Whether a use of the session's folder can show that a process is the session's: no other session runs in the
  /// folder or below it, and the folder is a linked git worktree or is gone. A main checkout also holds processes
  /// that serve the whole Mac, such as `hogli watch`, which inherits the `SB_SESSION_ID` of the session that
  /// happened to start it. It runs off the state queue.
  private func folderIsTheSessionsAlone(_ session: Session, at site: any SessionSite) throws -> Bool {
    if try !site.folderGone(session.cwd) {
      guard let git = GitStalls.gitFile(in: session.cwd, on: site.machine), git.common != git.folder else {
        return false
      }
    }
    return queue.sync { sessionInFolder(of: session) == nil }
  }

  /// Stops the session's own processes after the user marked it done, on `sweepQueue`. A reopened session resumes its
  /// conversation, so claude, both panes, and every process below them keep running, and so does each run that sbd
  /// started. A process that started after `since`, in milliseconds since the epoch, belongs to work that came after the
  /// mark. The sweep signals nothing once the session is no longer done, or after claude launched in it.
  func sweepAfterDone(_ id: String, caller: Caller, since: Int64) {
    // The client can exit before the sweep runs, so its ancestry is read now.
    guard let ancestry = caller.sweepAncestry() else {
      return logLine("kept the leftover processes of \(id): sbd can't tell which process marked it done")
    }
    sweepQueue.async { [self] in
      waitAtGate("hold-sweep")
      guard let session = queue.sync(execute: { entries[id]?.session }), session.host == nil else { return }
      // `stop` records no process here, so only a use of the folder can find one.
      guard (try? folderIsTheSessionsAlone(session, at: site(for: session))) == true else { return }
      // An older snapshot can lack a job that started below a pane since, and the sweep would stop that job.
      guard let snapshot = buildSnapshot() else {
        return logLine("kept the leftover processes of \(id): sbd can't read the panes and their processes")
      }
      let staysDone = { [self] in
        guard let e = entries[id], e.session.done, beingDeletedRefusal(id) == nil else { return false }
        return (e.facts.lastLaunch ?? 0) < since
      }
      let stop: PaneStop? = queue.sync {
        install(snapshot)
        let table = processes(of: id)
        guard staysDone(), !table.all.isEmpty else { return nil }
        let kept = table.descendants(of: livePanePids(id) + [Int(getpid())])
        return PaneStop(claudePid: nil, processes: [:], spared: paneAncestry().union(kept), caller: ancestry)
      }
      guard let stop else { return }
      sweepLeftovers(of: session, stop, startedBy: since * 1000) {
        queue.sync(execute: staysDone)
      }
    }
  }

  /// Returns once every process that `stop` recorded has exited and no process uses the session's folder on the
  /// host. A host's process list holds no start times, so sbd can't show that a pid still names the process it
  /// recorded, and it signals none of them. A process that still runs `stopWaitSeconds` after the pane closes
  /// throws.
  private func finishRemotePaneStop(_ session: Session, _ stop: PaneStop, again: String, at site: any SessionSite)
    throws
  {
    let deadline = Date().addingTimeInterval(config.stopWaitSeconds)
    let running = try waitForExit(Set(stop.processes.keys), seconds: deadline.timeIntervalSinceNow, at: site)
    var users = try site.folderUsers(session.cwd).filter { !running.contains($0.pid) }
    while running.isEmpty, !users.isEmpty, Date() < deadline {
      Thread.sleep(forTimeInterval: 0.25)
      users = try site.folderUsers(session.cwd).filter { !running.contains($0.pid) }
    }
    guard !running.isEmpty || !users.isEmpty else { return }
    let processes = (try? site.processes()) ?? ProcessTable()
    let named =
      running.sorted().map { "\($0) (\(processes.command(of: $0) ?? "?"), started by the session)" }
      + users.map { "\($0.pid) (\(processes.command(of: $0.pid) ?? "?"), \($0.use.rawValue) \($0.path))" }
    throw APIError(
      "Processes from \(session.mention) or in \(session.cwd) still run: \(named.joined(separator: ", ")). Stop them, then \(again)."
    )
  }

  /// Closes the session's pane at the site. On a host, it throws unless the host answered that the pane is
  /// gone, because `TerminalHost.kill` reads a close that got no answer as done.
  func closePane(_ id: String, _ pane: Pane, at site: any SessionSite) throws {
    let name = paneName(id, pane)
    let terminals = try site.terminals()
    guard site.hostName != nil else { return terminals.kill(name) }
    try site.confirmed("the close of \(name)") { _ in try terminals.close(name) }
  }

  /// sbd itself, every pane's process on this Mac and each of its ancestors, and the tmux server of every pane, read
  /// from the snapshot. It runs on the state queue.
  func paneAncestry() -> Set<Int> {
    let table = mac.snapshot.processes
    var found: Set<Int> = [Int(getpid())]
    for pane in mac.snapshot.panes.values {
      found.insert(pane.server)
      table.insertAncestry(of: pane.pid, into: &found)
    }
    return found
  }

  /// Sends SIGTERM to each leftover on this Mac, waits up to `stopWaitSeconds` for them to exit, then sends
  /// SIGKILL to each that still runs. A pid whose start time differs from the recorded one names another
  /// process, so it gets no signal.
  func stopLeftovers(_ leftovers: [Int: Int64], of session: Session, at site: any SessionSite) throws {
    let signal = { (sig: Int32) throws in
      let table = try site.processes()
      for (pid, start) in leftovers where table.row(pid)?.startTime == start {
        logLine("sending signal \(sig) to leftover \(pid) (\(table.command(of: pid) ?? "?")) of \(session.id)")
        site.machine.signal(pid, sig)
      }
    }
    try signal(SIGTERM)
    let pids = Set(leftovers.keys)
    guard try !waitForExit(pids, seconds: config.stopWaitSeconds, at: site).isEmpty else { return }
    try signal(SIGKILL)
    _ = try waitForExit(pids, seconds: 1, at: site)
  }

  /// Waits up to `seconds` for every pid to exit at the site. Returns the pids that still run.
  private func waitForExit(_ pids: Set<Int>, seconds: TimeInterval, at site: any SessionSite) throws -> Set<Int> {
    let deadline = Date().addingTimeInterval(seconds)
    var alive = try site.alive(pids)
    while !alive.isEmpty, Date() < deadline {
      Thread.sleep(forTimeInterval: 0.05)
      alive = try site.alive(alive)
    }
    return alive
  }
}
