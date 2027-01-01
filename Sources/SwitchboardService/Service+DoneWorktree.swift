import Foundation
import SwitchboardCore

extension Service {
  /// config.json's `doneWorktrees`, or nil when sbd can't read or decode the file, or when a key in it repeats.
  /// A missing file gives the defaults only when this sbd never saw the file, because a program that saves the file
  /// can remove it for a moment. Any queue may call this.
  ///
  /// The default removes worktrees, so the defaults must never stand for a file that sbd couldn't read. `readConfig`
  /// returns them for such a file, and `currentConfig` caches them until the file's modification date changes, which
  /// a change of its permissions doesn't do. So this reads the file on each call.
  func doneWorktreeSettings() -> DoneWorktreeSettings? { doneWorktreeConfig()?.doneWorktrees }

  /// The whole config.json as `doneWorktreeSettings` reads it, or nil when that returns nil.
  func doneWorktreeConfig() -> Config? {
    let found: Data?
    do {
      found = try settingsData()
    } catch {
      logLine("can't read the doneWorktrees setting: \(error)")
      return nil
    }
    guard let data = found else { return Config() }
    do {
      var config = try JSONCoding.decoder.decode(Config.self, from: data)
      let text = String(decoding: data, as: UTF8.self)
      guard let json = JSON.parse(text), json.holdsEveryKey(of: text) else {
        logLine(
          "can't use \(home.config) for the doneWorktrees setting: it repeats a key, so one of the values is lost")
        return nil
      }
      config.doneWorktrees.skipMisspelledSections(of: json)
      return config
    } catch {
      logLine("can't decode \(home.config) for the doneWorktrees setting: \(error)")
      return nil
    }
  }

  /// The `done-worktree` request. With `remove`, it saves `doneWorktrees.remove` in config.json and keeps the
  /// overrides. The answer is the setting that config.json holds then.
  func doneWorktreeRequest(_ args: JSON) throws -> JSON {
    func read() throws -> DoneWorktreeSettings {
      guard let settings = doneWorktreeSettings() else {
        throw APIError(
          "sbd can't read \(home.config), so it keeps every session's worktree. \(home.log) says why. Fix the file, then try again"
        )
      }
      return settings
    }
    var settings = try read()
    if let value = args["remove"] {
      guard let remove = value.bool else { throw APIError("done-worktree's remove is true or false") }
      try saveSetting(section: "doneWorktrees", "remove", .bool(remove))
      settings = try read()
      logLine("doneWorktrees.remove is \(remove)")
    }
    return try JSON(encoding: DoneWorktreeStatus(settings))
  }
}

// MARK: The record

/// Why a removal stops without a failed check.
private enum DoneWorktreeStop: Error {
  /// The user no longer wants the removal.
  case cleared
  /// Something in the session runs, for the reason given.
  case held(String)
  /// The record is no longer the one that the removal started from.
  case replaced
}

/// A check that keeps the worktree for a reason that the user or a resume can end.
struct DoneWorktreeKept: Error, CustomStringConvertible {
  var cause: DoneWorktree.Cause
  var description: String
}

extension Service {
  static let doneWorktreeRetryMs: Int64 = 60_000

  /// The record that a session gets when a `done` request marks it, or its record as it is when the request starts
  /// nothing. A session that was Done before starts again only after sbd kept or returned its worktree. A record
  /// whose folder may be set aside stays, because it holds the only path to that folder. A worktree whose resume is
  /// unfinished stays too, and the record says why. It runs on the state queue.
  func doneWorktreeRecord(for session: Session) -> Box<DoneWorktree>? {
    let old = session.doneWorktree
    guard session.kind == .work, session.host == nil, session.repo != nil else { return old }
    let folder = linkStatus(session.cwd)
    switch old?.state {
    case .waiting, .movingAside, .releasing: return old
    case .removed where folder == nil: return old
    case .kept where doneWorktreeAside(session.id) != nil: return old
    case _ where resumeIsUnfinished(session):
      guard doneWorktreeSettings()?.decision(repository: nil) != .off else { return old }
      var record = old?.value ?? DoneWorktree(marked: nowMs(), notBefore: nowMs())
      // A finished state also says that a folder that is still set aside is safe to delete.
      if !record.isFinished { record.state = .kept }
      record.reason = unfinishedResumeReason(session)
      record.cause = .unfinishedResume
      // An earlier removal stopped claude, and this reason is not about that one.
      record.claudeStopped = nil
      return Box(record)
    case nil where session.done: return nil
    default: break
    }
    guard folder != nil, doneWorktreeSettings()?.decision(repository: nil) != .off else { return nil }
    let now = nowMs()
    return Box(DoneWorktree(marked: now, notBefore: now + removalDelayMs))
  }

  /// Where the folder of the session's worktree is set aside, or nil when nothing is there.
  func doneWorktreeAside(_ id: String) -> String? {
    let folder = home.doneWorktreeFolder(id)
    return linkStatus(folder) == nil ? nil : folder
  }

  /// Where the only folder of the session's worktree is while sbd neither deleted it nor could put it back, or nil. A
  /// folder at `cwd` can be the worktree itself, and what is at the other path is then not sbd's.
  func worktreeSetAside(_ session: Session) -> String? {
    worktreeSetAside(session, aside: doneWorktreeAside(session.id))
  }

  /// `aside` is what `doneWorktreeAside` returned.
  private func worktreeSetAside(_ session: Session, aside: String?) -> String? {
    guard let aside, session.host == nil, let record = session.doneWorktree?.value, !record.holdsFolder,
      !record.isFinished, linkStatus(session.cwd) == nil
    else { return nil }
    return aside
  }

  /// Fills in what the summary says about the worktree of a session that was marked Done. sbd makes a summary of every
  /// session often, so this looks for each folder once. It runs on the state queue.
  func showDoneWorktree(_ session: Session, in summary: inout SessionSummary) {
    let hasFiles = session.host == nil && hasSavedFiles(session.id)
    if session.doneWorktree != nil {
      let aside = doneWorktreeAside(session.id)
      summary.doneWorktree = currentDoneWorktree(session, hasFiles: hasFiles, aside: aside)
      summary.worktreeSetAside = worktreeSetAside(session, aside: aside)
    }
    if hasFiles { summary.savedFilesFolder = home.savedWorktree(session.id) }
    if !summary.live,
      waitsToFinishResume(session, hasFiles: hasFiles, isSetAside: summary.worktreeSetAside != nil)
    {
      summary.resumeUnfinished = true
    }
  }

  /// The session's record for its summary, whose reason also says what `cause` and `claudeStopped` stand for. The user,
  /// a resume, or an `open` can end what a kept record's reason describes, and then the summary has no reason. That is
  /// so once the state that `cause` names is over, and once nothing is at the worktree's path that the reason names.
  /// `hasFiles` is what `hasSavedFiles` says, and `aside` is what `doneWorktreeAside` returned. It runs on the state
  /// queue.
  private func currentDoneWorktree(_ session: Session, hasFiles: Bool, aside: String?) -> Box<DoneWorktree>? {
    guard var record = session.doneWorktree?.value, record.state == .kept, let reason = record.reason else {
      return session.doneWorktree
    }
    let isOver =
      switch record.cause {
      case .setAside: aside == nil
      case .savedFiles: !hasFiles
      case .unfinishedResume: !waitsForResume(session, hasFiles: hasFiles)
      case .movedOut, nil: false
      }
    if isOver || aside == nil && linkStatus(session.cwd) == nil && DoneWorktree.names(session.cwd, in: reason) {
      record.reason = nil
      record.cause = nil
      return Box(record)
    }
    var more: [String] = []
    if record.cause == .setAside {
      more.append(
        "The folder's place is \(session.cwd), and sbd set it aside at \(home.doneWorktreeFolder(session.id)).")
    }
    if hasFiles, record.cause == .setAside || record.cause == .movedOut {
      more.append("Files that sbd moved out of it are in \(home.savedWorktree(session.id)).")
    }
    if record.claudeStopped == true { more.append("sbd stopped the session's claude for the removal.") }
    if !more.isEmpty { record.reason = ([Wait.sentence(reason)] + more).joined(separator: " ") }
    return Box(record)
  }

  /// The refusal while sbd removes the worktree of a session that was marked Done, or nil. It runs on the state queue.
  func doneWorktreeRefusal(_ id: String) -> APIError? {
    doneWorktreeHeld.contains(id) ? doneWorktreeRunsError(id) : nil
  }

  private func doneWorktreeRunsError(_ id: String) -> APIError {
    APIError(
      "sbd is removing the worktree of \(mention(id)), because the session was marked Done. Try again in a moment")
  }

  /// The refusal for a new session in a folder on this Mac that sbd may have set aside, or inside such a folder, or
  /// nil. A power loss can lose the state, so a folder that is set aside counts in every state. It runs on the
  /// state queue.
  func doneWorktreeRefusal(folder: String) -> APIError? {
    for e in entries.values where e.session.host == nil {
      let id = e.session.id
      let aside = doneWorktreeAside(id)
      let removing = e.session.doneWorktree?.holdsFolder == true
      guard removing || aside != nil, isFolderPath(folder, atOrInside: e.session.cwd) else { continue }
      if let aside, !removing {
        return APIError(
          "sbd set the worktree of \(mention(id)) aside at \(aside), and its place is \(e.session.cwd). Move that folder to another place, because it can hold the only copy of your work, and then resume the session"
        )
      }
      return doneWorktreeRunsError(id)
    }
    return nil
  }

  /// Holds a session whose folder an earlier sbd may have set aside, until `resumeDoneWorktrees` handles it. A resume
  /// before that could recreate the worktree while its own folder is still set aside. A power loss can keep the rename
  /// and lose the state that sbd stored before it, so a folder that is set aside counts in every state. `load` calls
  /// it.
  func holdUnfinishedDoneWorktree(_ session: Session) {
    if session.doneWorktree?.holdsFolder == true || doneWorktreeAside(session.id) != nil {
      holdDoneWorktree(session.id)
    }
  }

  /// Keeps every start, `rm`, and `cleanup` of the session away from its folder. It runs on the state queue.
  private func holdDoneWorktree(_ id: String) {
    doneWorktreeHeld.insert(id)
  }

  private func releaseDoneWorktree(_ id: String) {
    guard doneWorktreeHeld.remove(id) != nil else { return }
    deliverPending(id, after: 0)
  }

  private func updateDoneWorktree(
    _ id: String, keepUnsaved: Bool = false, _ change: (inout DoneWorktree?) -> Void
  ) throws {
    guard var record = entries[id].map({ $0.session.doneWorktree?.value }) else { return }
    let before = record
    change(&record)
    guard record != before else { return }
    try update(id, keepUnsaved: keepUnsaved) { $0.doneWorktree = record.map(Box.init) }
  }

  /// Applies an event that shows that the user wants the session. Once the folder may be set aside, only the removal
  /// changes the state, so this only stores that a prompt came. `fold` calls it for each new event, and a
  /// replay at the start of sbd does not. It runs on the state queue.
  func followDoneWorktree(_ id: String, _ event: Event) {
    guard let record = entries[id]?.session.doneWorktree?.value else { return }
    let change: ((inout DoneWorktree?) -> Void)? =
      switch (event.kind, record.state) {
      case ("undone", .waiting), ("started", .waiting), ("resumed", .waiting), ("paused", .waiting),
        ("pause-requested", .waiting), ("removal-requested", .waiting):
        { $0 = nil }
      case ("undone", .kept) where doneWorktreeAside(id) == nil: { $0 = nil }
      case ("UserPromptSubmit", .waiting) where !event.fromSubagent, ("sent", .waiting):
        { $0.keep(DoneWorktree.promptReason, now: nowMs()) }
      case ("UserPromptSubmit", .movingAside) where !event.fromSubagent, ("sent", .movingAside):
        { $0?.promptedWhileAside = true }
      default: nil
      }
    guard let change else { return }
    // The old value in memory would let the removal go on.
    logFailure("can't store the change of \(id)'s worktree record after \(event.kind)") {
      try updateDoneWorktree(id, keepUnsaved: true, change)
    }
  }

  /// What the removal does next. `stopped` says that the removal stopped the session's panes, so how claude looks no
  /// longer matters. It runs on the state queue.
  private func nextDoneWorktreeStep(
    _ e: Entry, _ record: DoneWorktree, stopped: Bool = false
  ) -> DoneWorktree.Next {
    let id = e.session.id
    let now = nowMs()
    var facts = DoneWorktree.Facts()
    facts.done = e.session.done
    facts.launchedSinceMark = (e.facts.lastLaunch ?? 0) > record.marked
    facts.removalQueued = e.session.removal != nil || e.session.atTurnEnd?.value.removal != nil
    facts.paused = e.session.pause != nil || e.session.pendingPause != nil
    facts.promptedSinceMark = record.promptedWhileAside == true
    facts.turnRunning = e.facts.turnRunning
    facts.subagentRunning =
      e.facts.subagentsRunning(now: now) || e.facts.openCalls.values.contains { $0.agent != nil }
    facts.messageWaits = messageWaits(e) || promptInFlight(e, now: now)
    facts.scheduleRunning = runsInFlight.values.contains { $0.session == id }
    facts.restoring =
      restoresInFlight.contains(id) || orphanedRestores.contains(id) || restoreQueue.contains(id)
      || [.restoring, .reclaiming].contains(e.session.reclaim?.state)
    facts.busy = busyRefusal(id)?.description
    if e.queuedSince != nil { facts.busy = "\(mention(id)) is queued to start" }
    if removing.contains(id) {
      facts.busy = "another request removes the files of \(mention(id))"
    }
    if !stopped {
      switch claudeState(id) {
      case .running, .stopped: break
      default: facts.busy = "the claude of \(mention(id)) is starting or exiting"
      }
      if let refusal = unseenTurnRefusal(id) { facts.busy = refusal.description }
    }
    return DoneWorktree.next(facts)
  }

  /// The session, when its record is still the one marked at `marked` in one of `states` and nothing cancels or holds
  /// the removal. It throws otherwise. It runs on the state queue.
  @discardableResult
  private func requireDoneWorktree(
    _ id: String, marked: Int64, _ state: DoneWorktree.State, stopped: Bool = false
  ) throws -> Session {
    guard let e = entries[id], let record = e.session.doneWorktree?.value, record.marked == marked,
      record.state == state
    else { throw DoneWorktreeStop.replaced }
    switch nextDoneWorktreeStep(e, record, stopped: stopped) {
    case .go: return e.session
    case .clear: throw DoneWorktreeStop.cleared
    case .hold(let reason): throw DoneWorktreeStop.held(reason)
    case .keep(let reason): throw APIError(reason)
    }
  }
}

// MARK: The queue

extension Service {
  /// Recovers each worktree that an earlier sbd left in the middle of a removal or set aside, and then starts the due
  /// removals. `load` calls it on the state queue.
  func resumeDoneWorktrees() {
    doneWorktreesRun = true
    work.async(on: doneWorktreeQueue) { [self] in
      waitAtGate("hold-done-worktree-recovery")
      for id in queue.sync(execute: { doneWorktreeHeld.sorted() }) { recoverDoneWorktree(id) }
      takeDoneWorktrees()
    }
  }

  /// Starts a pass over the due records unless one runs. `done`, the tick, and the wake timer call it on the state
  /// queue.
  func runDoneWorktrees() {
    guard !doneWorktreesRun, entries.values.contains(where: { $0.session.doneWorktree?.value.isOpen == true }) else {
      return
    }
    doneWorktreesRun = true
    work.async(on: doneWorktreeQueue) { [self] in takeDoneWorktrees() }
  }

  /// Handles each due record once, oldest mark first. A record that can't be stored would otherwise be due forever.
  private func takeDoneWorktrees() {
    var taken: Set<String> = []
    while let (id, recovers) = queue.sync(execute: { takeNextDoneWorktree(besides: taken) }) {
      taken.insert(id)
      if recovers { recoverDoneWorktree(id) } else { removeDoneWorktree(id) }
    }
  }

  /// The first due session that nothing holds, and whether its folder may be set aside. It stores what holds the
  /// others. When none is left, it ends the pass and sets the wake timer. It runs on the state queue.
  private func takeNextDoneWorktree(besides taken: Set<String>) -> (id: String, recovers: Bool)? {
    let now = nowMs()
    let open = entries.values.compactMap { e in
      e.session.doneWorktree?.value.isOpen == true ? (id: e.session.id, record: e.session.doneWorktree!.value) : nil
    }.sorted { ($0.record.marked, $0.id) < ($1.record.marked, $1.id) }
    for (id, record) in open where !taken.contains(id) && record.notBefore <= now {
      if record.holdsFolder { return (id, true) }
      do {
        try requireDoneWorktree(id, marked: record.marked, .waiting)
        return (id, false)
      } catch {
        settleInPlace(id, marked: record.marked, error)
      }
    }
    doneWorktreesRun = false
    doneWorktreeWake?.cancel()
    doneWorktreeWake = nil
    if let earliest = open.map(\.record.notBefore).filter({ $0 > now }).min() {
      let wake = DispatchWorkItem { [self] in runDoneWorktrees() }
      doneWorktreeWake = wake
      queue.asyncAfter(wallDeadline: .now() + .milliseconds(Int(clamping: earliest - now)), execute: wake)
    }
    return nil
  }
}

// MARK: The removal

extension Service {
  /// Removes the worktree of one due session. It checks everything while claude runs, stops the session, checks again,
  /// renames the folder to a private path, and checks a third time there, where no program that knows the old path
  /// writes. It moves the files that no tool makes again to the saved folder and, when it moved any, checks what is left
  /// once more. Then git drops its record of the worktree. The branch stays. An error before that puts the files and
  /// the folder back. It runs on `doneWorktreeQueue`.
  private func removeDoneWorktree(_ id: String) {
    waitAtGate("hold-done-worktree")
    guard let marked = queue.sync(execute: { entries[id]?.session.doneWorktree?.value.marked }) else { return }
    do {
      let session = try queue.sync { try requireDoneWorktree(id, marked: marked, .waiting) }
      if linkStatus(session.cwd) == nil {
        // Without a folder that is set aside, the user removed the worktree during the delay.
        guard doneWorktreeAside(id) == nil else { return recoverDoneWorktree(id) }
        throw DoneWorktreeStop.cleared
      }
      try requireDoneWorktreeSetting(session)
      try requireNoUnseenTurn(session, marked: marked)
      try requireNoSavedFiles(session)
      try requireFinishedResume(session)
      let gitFolder = try checkDoneWorktree(session, in: session.cwd).gitFolder
      try requireOnlyOwnProcesses(session, gitFolder: gitFolder)
      try stopDoneSession(session, marked: marked)
      let checked = try checkDoneWorktree(session, in: session.cwd, searching: false)
      try requireNoUnseenTurn(session, marked: marked)
      try queue.sync { try store.durably { try storeWorktreeHead(id, checked.head) } }
      waitAtGate("hold-done-worktree-rename")
      try requireDoneWorktreeSetting(session)
      try setDoneWorktreeAside(session, marked: marked, checked)
      waitAtGate("hold-done-worktree-aside")
      let aside = home.doneWorktreeFolder(id)
      // A process that still has a file or a folder open there could write after the check. A process
      // that read the old path before the rename can open the folder while the check runs, so sbd looks again after it.
      try requireNoFolderUsers(of: session, in: aside)
      let last = try saveDoneFiles(session, checkDoneWorktree(session, in: aside, last: checked.head))
      try requireNoFolderUsers(of: session, in: aside)
      try requireDoneBranch(session, last)
      try queue.sync {
        try requireDoneWorktree(id, marked: marked, .movingAside, stopped: true)
        try requireAlone(session)
        try store.durably {
          try updateDoneWorktree(id) {
            $0?.state = .releasing
            $0?.deleted = last.deleted.isEmpty ? nil : last.deleted
            $0?.reason = "sbd waits for git to drop its record of the worktree"
          }
        }
      }
      waitAtGate("hold-done-worktree-releasing")
      try requireDoneBranch(session, last)
      try dropDoneWorktree(session, repo: last.repo)
      waitAtGate("hold-done-worktree-dropped")
      try finishDoneWorktree(id)
    } catch {
      if queue.sync(execute: { entries[id]?.session.doneWorktree?.holdsFolder == true }) {
        recoverDoneWorktree(id, after: error)
      } else {
        queue.sync { settleInPlace(id, marked: marked, error) }
      }
    }
  }

  /// Throws unless config.json says now that the worktree goes. git names the repository. An origin that git can't
  /// read keeps the worktree, because the setting of that repository may differ.
  private func requireDoneWorktreeSetting(_ session: Session) throws {
    let fix = "Fix \(home.config), then mark the session Done again."
    guard let settings = doneWorktreeSettings() else {
      throw APIError("sbd can't read the doneWorktrees setting. \(fix)")
    }
    switch settings.decision(repository: try doneRepository(session.cwd)) {
    case .remove: return
    case .off: throw DoneWorktreeStop.cleared
    case .keep(let reason): throw APIError("\(reason). \(fix)")
    }
  }

  /// Throws while a process uses the folder that neither `SessionProcesses.classify` nor `PaneStop.ownPids` finds to
  /// be the session's own, or while the shell pane runs a command. A login shell still runs commands while it starts,
  /// and sbd's own git commands run in the folder, so it looks again for up to `stopWaitSeconds`. It signals nothing.
  private func requireOnlyOwnProcesses(_ session: Session, gitFolder: String) throws {
    let deadline = Date().addingTimeInterval(config.stopWaitSeconds)
    var stoppedWatcher = false
    while true {
      do {
        guard let fresh = try freshSnapshot(of: session) else {
          throw GitUnanswered(description: "sbd can't read the panes and their processes")
        }
        let panes = try queue.sync {
          install(fresh, of: session)
          try requireIdleShell(session)
          return recordPanes(session.id, caller: [])
        }
        slowDoneLook()
        let (sorted, table) = try sessionProcesses(
          session, panes, countingUsers: true, unrecorded: .foreign, at: mac)
        let own = panes.ownPids(in: table)
        let foreign = sorted.foreign.filter { !own.contains($0.pid) }
        guard foreign.isEmpty else {
          throw APIError(
            SessionProcesses.refusal(
              foreign, in: table, cwd: session.cwd, mention: session.mention, again: "mark the session Done again"))
        }
        slowDoneLook()
        let users = try mac.folderHolders(session.cwd)
        let now = mac.processes()
        let holders = panes.foreign(users, sorted: sorted.own, in: now)
        guard holders.isEmpty else {
          if stopGitsFileWatcher(of: session, gitFolder: gitFolder, among: holders, in: now), !stoppedWatcher {
            // The deadline can be over, and only another look shows that the folder is free.
            stoppedWatcher = true
            continue
          }
          throw folderUseError(session, holders)
        }
        return try requireProcessList(for: session.cwd)
      } catch let error as APIError {
        guard Date() < deadline else { throw error }
        Thread.sleep(forTimeInterval: 0.25)
      }
    }
  }

  /// Asks git to stop its own file watcher of the worktree when only watchers hold the folder open. `holders` leaves
  /// out the one that claude runs for itself. git starts another when it needs one, so this loses nothing when the
  /// worktree stays. It returns whether git stopped one.
  private func stopGitsFileWatcher(
    of session: Session, gitFolder: String, among holders: [FolderUser], in table: ProcessTable
  ) -> Bool {
    let areWatchers = holders.allSatisfy {
      $0.use == .openFolder && table.command(of: $0.pid)?.contains("fsmonitor--daemon run") == true
    }
    guard areWatchers, let socket = linkStatus("\(gitFolder)/fsmonitor--daemon.ipc"),
      socket.st_mode & S_IFMT == S_IFSOCK
    else { return false }
    return (try? gitOutput(session.cwd, ["fsmonitor--daemon", "stop"], at: mac)) != nil
  }

  /// Makes a look at the processes slow in a test, so that claude starts a process during each look.
  private func slowDoneLook() {
    if gateIsClosed("slow-done-worktree-look") { usleep(300_000) }
  }

  /// Throws while the session's shell pane runs a command. It runs on the state queue, after `install` of a fresh
  /// snapshot.
  func requireIdleShell(_ session: Session) throws {
    guard let row = paneRow(session.id, .shell), !row.dead, idleShell(session.id) == nil else { return }
    guard Self.namesPaneProcess(row.pid) else {
      throw GitUnanswered(description: "tmux doesn't say which process the shell pane of \(session.mention) runs")
    }
    let table = processes(of: session.id)
    let running = table.descendants(of: [row.pid]).sorted().map { "\($0) (\(table.command(of: $0) ?? "?"))" }
    throw APIError(
      "the shell pane of \(session.mention) runs a command: \(running.joined(separator: ", ")). End it, then mark the session Done again."
    )
  }

  /// Throws unless sbd can list the processes and resolve the folder's path. A failed read of either gives no users, as
  /// a folder that nobody uses does.
  private func requireProcessList(for folder: String) throws {
    guard Processes.allPids().contains(getpid()), mac.processes().row(Int(getpid())) != nil,
      try mac.realPath(folder) != nil
    else { throw GitUnanswered(description: "sbd can't list the processes that use \(folder)") }
  }

  /// Throws when a prompt or a message came after the mark and sbd missed it, because sbd was down. It also throws
  /// while claude may run a turn that sbd didn't see. The transcript shows the first. Until claude's calls are
  /// confirmed, only claude itself shows the second. It runs off the state queue.
  private func requireNoUnseenTurn(_ session: Session, marked: Int64) throws {
    let id = session.id
    let (transcript, prompted) = try queue.sync {
      (
        try transcriptFile(session, named: entries[id]?.facts.transcriptPath, on: mac.machine),
        try !store.events(session: id, kinds: ["UserPromptSubmit"], limit: 1, newest: true).isEmpty
      )
    }
    guard transcript != nil || !prompted else {
      throw APIError(
        "sbd can't find the transcript of \(session.mention), so it can't tell whether a prompt came after the session was marked Done"
      )
    }
    if try transcript?.hasPrompt(since: marked) == true { throw APIError(DoneWorktree.promptReason) }
    let unconfirmed: (pid: Int, due: Bool)? = queue.sync {
      guard let e = entries[id], !e.callsConfirmed, case .running(let pid) = claudeState(id) else { return nil }
      let due = StopPolicy.pauseStopDue(
        e.facts, gate: .turnEnd, confirmed: false, sinceStart: startedAt, lastHook: e.lastHook, now: nowMs())
      return (pid, due)
    }
    guard let unconfirmed else { return }
    guard supports(.idleProbe, session) else {
      guard unconfirmed.due else {
        throw GitUnanswered(description: "sbd restarted and can't tell yet whether \(session.mention) runs a turn")
      }
      return
    }
    try requireIdleClaude(session, unconfirmed.pid)
  }

  /// Throws unless `claude agents` lists the claude `pid` as idle in the session's conversation.
  private func requireIdleClaude(_ session: Session, _ pid: Int) throws {
    let rows: [ClaudeSession]
    do {
      guard let claude = findExecutable(config.claude) else { throw APIError("can't find \(config.claude)") }
      guard case .local(let account) = queue.sync(execute: { claudeAccount(of: session.id) }) else {
        throw APIError("the account of \(session.mention) is not on this Mac")
      }
      rows = try agentRows(claude, account: account, seen: nowMs(), timeout: Self.turnCheckTimeout, on: mac.machine)
    } catch {
      throw GitUnanswered(description: "claude doesn't say whether \(session.mention) runs a turn: \(error)")
    }
    let own = rows.filter { $0.pid == pid }
    let problem: String? =
      if own.isEmpty {
        "claude doesn't list \(session.mention)"
      } else if own.contains(where: { $0.id != session.claudeSessionId }) {
        "claude runs another conversation in \(session.mention)"
      } else if let status = own.map(\.status).first(where: { $0 != "idle" }) {
        "claude reports \(session.mention) as \(status ?? "unknown")"
      } else {
        nil
      }
    if let problem { throw GitUnanswered(description: problem) }
  }

  /// Holds the session and stops its panes and its own processes. It sets `claudeStopped` once claude was told to exit.
  private func stopDoneSession(_ session: Session, marked: Int64) throws {
    try stopPanes(
      of: session, in: SiteScope(site: mac, require: {}), ancestry: nil, command: "sb done",
      again: "mark the session Done again", unrecorded: .foreign, cancelRunsFirst: false, beforeInstall: {},
      afterInstall: {
        try requireDoneWorktree(session.id, marked: marked, .waiting)
        try requireIdleShell(session)
        holdDoneWorktree(session.id)
      },
      onStop: {
        logFailure("can't store that sbd stopped \(session.id) for the removal") {
          try updateDoneWorktree(session.id, keepUnsaved: true) { $0?.claudeStopped = true }
        }
      })
  }

  /// Records the commit and the branch, and reads them back from the store. A resume checks the branch against the
  /// stored commit. Memory can hold a commit that the store refused, so only the store shows what a resume finds after
  /// a restart. It runs on the state queue.
  private func storeWorktreeHead(_ id: String, _ head: WorktreeHead) throws {
    let stored = { [self] in
      try store.events(session: id, kinds: [WorktreeHead.event], limit: 1, newest: true).last.flatMap {
        try? JSONCoding.convert($0.data, to: WorktreeHead.self)
      }
    }
    do {
      if try stored() != head || entries[id]?.facts.worktreeHead?.value != head {
        try recordStored(id, WorktreeHead.event, try JSON(encoding: head))
      }
      guard try stored() == head, entries[id]?.facts.worktreeHead?.value == head else {
        throw APIError("the store holds another commit")
      }
    } catch {
      throw APIError("sbd can't store the last commit of the worktree, which a resume needs: \(error)")
    }
  }

  /// Stores `movingAside`, then renames the folder. The checks and the rename run in one block of the state queue, so
  /// no session starts in the folder and nothing cancels the removal between them.
  private func setDoneWorktreeAside(_ session: Session, marked: Int64, _ checked: DoneWorktreeCheck) throws {
    let id = session.id
    let aside = home.doneWorktreeFolder(id)
    _ = try openSavedWorktree(id)
    try queue.sync {
      try requireDoneWorktree(id, marked: marked, .waiting, stopped: true)
      try requireAlone(session)
      try requireStillRemovable(session, withFolder: false)
      guard entries[id]?.facts.worktreeHead?.value == checked.head else {
        throw APIError("the last commit that sbd stored for the worktree changed while sbd checked it.")
      }
      guard linkStatus(aside) == nil else {
        throw APIError("sbd couldn't set \(session.cwd) aside, because \(aside) existed.")
      }
      try store.durably {
        try updateDoneWorktree(id) {
          $0?.state = .movingAside
          $0?.reason = nil
          $0?.commit = checked.head.commit
          $0?.branch = checked.branch
          $0?.remote = checked.remote
        }
      }
      let failure = rename(session.cwd, to: aside)
      guard failure == 0 else {
        throw APIError("sbd couldn't move \(session.cwd) to \(aside): \(UnixSocket.errnoText(failure)).")
      }
    }
  }

  /// Throws while a process uses the folder that sbd set aside. Every pane and every process of the session has ended,
  /// so whatever still uses it can write there. It looks again for up to `stopWaitSeconds`, also after a failed look.
  private func requireNoFolderUsers(of session: Session, in aside: String) throws {
    let deadline = Date().addingTimeInterval(config.stopWaitSeconds)
    while true {
      do {
        let users = try mac.folderHolders(aside)
        guard users.isEmpty else { throw folderUseError(session, users) }
        return try requireProcessList(for: aside)
      } catch let error as APIError {
        guard Date() < deadline else { throw error }
        Thread.sleep(forTimeInterval: 0.25)
      }
    }
  }

  private func folderUseError(_ session: Session, _ users: [FolderUser]) -> APIError {
    let named = users.map { "\($0.pid) (\($0.use.rawValue) \($0.path))" }.joined(separator: ", ")
    return APIError("processes still use the folder of \(session.cwd): \(named).")
  }

  /// Throws unless the branch is still at the commit that sbd checked, and nothing is at `cwd`, where git's record of
  /// the worktree points.
  private func requireDoneBranch(_ session: Session, _ checked: DoneWorktreeCheck) throws {
    let tip = try gitOutput(checked.repo, ["rev-parse", "--verify", "refs/heads/\(checked.branch)"], at: mac)
    guard tip == checked.head.commit else {
      throw APIError(
        "the branch \(checked.branch) moved to the commit \(tip.prefix(7)) while sbd removed the worktree.")
    }
    guard linkStatus(session.cwd) == nil else { throw APIError("something new was at \(session.cwd).") }
  }

  /// Drops git's record of the worktree whose folder is set aside. `releaseWorktree` would ask Supacode to delete a
  /// worktree that Supacode locked after the check. `git worktree remove` refuses every lock.
  private func dropDoneWorktree(_ session: Session, repo: String) throws {
    let entry = try linkedWorktreeEntry(repo, of: session, at: mac)
    _ = try gitOutput(repo, ["worktree", "remove", entry.path], at: mac, limit: .unlimited)
  }

  /// Records that the worktree is gone, then deletes the folder that sbd set aside. The state changes after the events,
  /// so a stop of sbd in between makes the recovery finish again and log them twice, and it never loses them.
  private func finishDoneWorktree(_ id: String) throws {
    try queue.sync {
      guard let session = entries[id]?.session, let record = session.doneWorktree?.value else { return }
      try recordStored(id, "worktree", ["dirty": .null, "gone": true])
      try recordStored(
        id, Self.doneWorktreeRemovedEvent, try Self.doneRemovalRecord(worktree: session.cwd, record))
      try updateDoneWorktree(id) {
        $0?.state = .removed
        $0?.reason = nil
        $0?.promptedWhileAside = nil
      }
    }
    discardDoneWorktree(id)
  }

  /// The data of a `done-worktree-removed` event. `removedBranch` reads `worktree`, `branch`, and `remote`, and a resume
  /// reads the rest. Without a stored remote the event has no `remote` key, so a later delete reads the config of the
  /// branch, which stays.
  static func doneRemovalRecord(worktree: String, _ record: DoneWorktree) throws -> JSON {
    var data: [String: JSON] = [
      "worktree": .string(worktree), "commit": record.commit.map(JSON.string) ?? .null,
      "branch": record.branch.map(JSON.string) ?? .null, "deleted": .array((record.deleted ?? []).map(JSON.string)),
      "folderAccess": try JSON(encoding: record.folderAccess),
      "gitFolderAccess": try JSON(encoding: record.gitFolderAccess),
    ]
    data["remote"] = record.remote.map(JSON.string)
    return .object(data)
  }

  /// Moves the folder that sbd set aside into the trash, deletes it there, and ends the hold on the session. Only a
  /// record whose removal finished shows that the folder is safe to delete, so it leaves the folder in every other
  /// state.
  private func discardDoneWorktree(_ id: String) {
    defer { queue.sync { releaseDoneWorktree(id) } }
    guard queue.sync(execute: { entries[id]?.session.doneWorktree?.value.isFinished == true }),
      let aside = doneWorktreeAside(id), let folder = linkStatus(aside)
    else { return }
    guard trashShares(volumeOf: folder) else {
      return logLine("can't delete \(aside): the trash at \(home.trash) is on another volume")
    }
    let failure = trashDoneFolder(aside, of: id)
    guard failure == 0 else {
      return logLine("can't move \(aside) to the trash: \(UnixSocket.errnoText(failure))")
    }
    removeEmptySavedFolders(id)
  }

  /// Moves a folder of the session below `done-worktrees` into the trash and deletes it there. It returns 0, or the
  /// errno of the move that failed. The caller runs `trashShares` first, which makes the trash.
  func trashDoneFolder(_ folder: String, of id: String) -> Int32 {
    let trash = "\(home.trash)/done-\(id)-\(UUID().uuidString)"
    let failure = rename(folder, to: trash)
    if failure == 0 { purge(trash) }
    return failure
  }
}

// MARK: The recovery

extension Service {
  /// Ends a removal whose folder may be set aside, after `error` or after a restart of sbd. The disk and git decide,
  /// and not the state alone. sbd can stop between a stored state and its rename, and a power loss can lose the state:
  ///
  /// - The folder is at `cwd` only: it stays there, and the tools' files go back into git's folder.
  /// - It is set aside only, and git still lists the worktree or the state is `movingAside`: the ignored files go back
  ///   into it, then it goes back to `cwd`, and then the tools' files go back into git's folder. When an ignored file
  ///   can't go back, the folder stays set aside.
  /// - It is set aside only, git dropped the worktree, the state is `releasing` or finished, and the branch has the
  ///   commit: the removal finishes once no process uses the folder, unless a file that sbd saved is back in it. The
  ///   other saved files stay saved.
  /// - Something is at both paths, or nothing shows that the branch has the commit: nothing moves, and the reason
  ///   names both paths.
  ///
  /// While git doesn't answer, nothing changes and sbd tries again. It runs on `doneWorktreeQueue`.
  private func recoverDoneWorktree(_ id: String, after error: (any Error)? = nil) {
    guard let session = queue.sync(execute: { entries[id]?.session }) else { return }
    let record = session.doneWorktree?.value
    let aside = home.doneWorktreeFolder(id)
    guard record?.holdsFolder == true || linkStatus(aside) != nil else {
      return queue.sync { releaseDoneWorktree(id) }
    }
    let keep = { [self] (reason: String) in
      let cause: DoneWorktree.Cause? = linkStatus(aside) != nil ? .setAside : hasSavedFiles(id) ? .movedOut : nil
      queue.sync { settle(id) { $0.keep(Wait.sentence(reason), cause, now: nowMs()) } }
    }
    let keepSaved = { (failure: any Error) in
      let first = error.flatMap { $0 is DoneWorktreeStop ? nil : Wait.sentence("\($0)") + " " } ?? ""
      keep("\(first)sbd couldn't move every saved file back: \(failure)")
    }
    var left: String?
    do {
      switch (linkStatus(session.cwd) != nil, linkStatus(aside) != nil) {
      case (true, true):
        // An earlier recovery said why.
        if record?.state == .kept { return queue.sync { releaseDoneWorktree(id) } }
        return keep("something was at both paths, so sbd changed neither")
      case (true, false): break
      case (false, true):
        if record?.state != .movingAside, try !gitListsDoneWorktree(session) {
          // An earlier recovery kept the folder there and said why.
          if record?.state == .kept { return queue.sync { releaseDoneWorktree(id) } }
          guard let record, record.state == .releasing || record.isFinished else {
            return keep("git no longer lists the worktree, and sbd has no record that it checked the folder")
          }
          guard try branchHoldsDoneCommit(session, record) else {
            return keep("the branch \(record.branch ?? "") no longer has the commit \(record.commit ?? "")")
          }
          if let path = record.saved?.first(where: { linkStatus("\(aside)/\($0)") != nil }) {
            return keep("git no longer lists the worktree, and \(path) is in the folder")
          }
          return try finishUnusedDoneWorktree(session, record, aside)
        }
        do {
          try returnFilesToAside(session)
        } catch let failure {
          return keepSaved(failure)
        }
        try FileManager.default.createDirectory(
          atPath: (session.cwd as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let failure = rename(aside, to: session.cwd)
        guard failure == 0 else {
          return keep("sbd couldn't move the folder back: \(UnixSocket.errnoText(failure))")
        }
      case (false, false):
        guard let record, record.state == .releasing, try !gitListsDoneWorktree(session),
          try branchHoldsDoneCommit(session, record)
        else { return keep("sbd found the worktree's folder at neither of its two paths") }
        return try finishDoneWorktree(id)
      }
      do {
        left = try returnGitFiles(session)
      } catch let unanswered as GitUnanswered {
        throw unanswered
      } catch let failure {
        return keepSaved(failure)
      }
      removeEmptySavedFolders(id)
      // The user can move the folder back while sbd is down.
      if left == nil, hasSavedFiles(id) { return keep("sbd found the folder at its place without every saved file") }
    } catch let unanswered as GitUnanswered {
      guard let record, record.state != .kept else { return keep("\(unanswered)") }
      queue.sync { retryDoneWorktree(id, "\(unanswered)", state: record.isFinished ? .releasing : nil) }
      return
    } catch {
      return keep("sbd couldn't tell whether the folder was safe to delete: \(error)")
    }
    queue.sync {
      if let left {
        let first = error.flatMap { $0 is DoneWorktreeStop ? nil : "\($0)" } ?? "sbd put the worktree's folder back"
        return settle(id) {
          $0.keep("\(Wait.sentence(first)) \(left)", (error as? DoneWorktreeKept)?.cause, now: nowMs())
        }
      }
      guard let record, !record.isOpen else {
        return settleInPlace(id, marked: record?.marked, error)
      }
      settle(id) {
        $0.keep(
          "sbd found the worktree's folder set aside and put it back. Mark the session Done again to remove it.",
          now: nowMs())
      }
    }
  }

  /// Finishes a removal whose folder is set aside and whose worktree git dropped, unless a process uses the folder.
  /// The state goes back to `releasing` in that case, so that sbd tries again.
  private func finishUnusedDoneWorktree(_ session: Session, _ record: DoneWorktree, _ aside: String) throws {
    do {
      try requireNoFolderUsers(of: session, in: aside)
    } catch {
      return queue.sync { retryDoneWorktree(session.id, "\(error)", state: .releasing) }
    }
    if record.isFinished { discardDoneWorktree(session.id) } else { try finishDoneWorktree(session.id) }
  }

  /// Whether git still lists the session's worktree. It throws when git can't say.
  func gitListsDoneWorktree(_ session: Session) throws -> Bool {
    guard let repo = session.repo else { throw APIError("sbd doesn't know the repository of \(session.cwd).") }
    return try worktreeEntry(repo, holding: session.cwd, at: mac) != nil
  }

  /// Whether the branch that the worktree had still contains its commit. It throws when git can't say.
  private func branchHoldsDoneCommit(_ session: Session, _ record: DoneWorktree) throws -> Bool {
    guard let repo = session.repo, let commit = record.commit, let branch = record.branch else { return false }
    guard try branchExists(repo, branch, at: mac) else { return false }
    return try isAncestor(commit, of: "refs/heads/\(branch)", in: repo, at: mac)
  }

  /// Leaves the record as it is and tries again later. It runs on the state queue.
  private func retryDoneWorktree(_ id: String, _ reason: String, state: DoneWorktree.State? = nil) {
    logFailure("can't store when sbd looks at the worktree of \(id) again") {
      try updateDoneWorktree(id, keepUnsaved: true) {
        $0?.notBefore = nowMs() + Self.doneWorktreeRetryMs
        $0?.reason = reason
        $0?.cause = nil
        if let state { $0?.state = state }
      }
    }
  }

  /// Settles a removal whose folder is at `cwd`, for the error that ended it, or for none after a restart of sbd.
  /// It runs on the state queue.
  private func settleInPlace(_ id: String, marked: Int64?, _ error: (any Error)?) {
    guard let e = entries[id], let record = e.session.doneWorktree?.value, record.marked == marked,
      record.state == .waiting || record.holdsFolder
    else { return releaseDoneWorktree(id) }
    settle(id) {
      // `undone` clears the record, whatever ended the removal.
      guard e.session.done else {
        $0 = nil
        return
      }
      if case DoneWorktreeStop.cleared? = error { $0 = nil }
      if $0 != nil {
        var fresh = DoneWorktree(marked: record.marked, notBefore: record.notBefore)
        fresh.reason = record.reason
        fresh.promptedWhileAside = record.promptedWhileAside
        fresh.claudeStopped = record.claudeStopped
        $0 = fresh
      }
      if record.promptedWhileAside == true {
        $0.keep(DoneWorktree.promptReason, now: nowMs())
        return
      }
      switch error {
      case nil: $0?.reason = nil
      case let unanswered as GitUnanswered:
        $0?.notBefore = nowMs() + Self.doneWorktreeRetryMs
        $0?.reason = "\(unanswered)"
      case DoneWorktreeStop.held(let reason)?: $0?.reason = reason
      case DoneWorktreeStop.cleared?, DoneWorktreeStop.replaced?: break
      case let error?: $0.keep(Wait.sentence("\(error)"), (error as? DoneWorktreeKept)?.cause, now: nowMs())
      }
    }
  }

  /// Stores the change that ends a removal, and ends its hold on the session. It runs on the state queue.
  private func settle(_ id: String, _ change: (inout DoneWorktree?) -> Void) {
    logFailure("can't store how the removal of \(id)'s worktree ended") {
      try updateDoneWorktree(id, keepUnsaved: true, change)
    }
    releaseDoneWorktree(id)
  }
}

extension DoneWorktree? {
  /// Keeps the worktree for the reason and the cause given. A session whose folder is set aside can lack a record, and
  /// it gets one.
  fileprivate mutating func keep(_ reason: String, _ cause: DoneWorktree.Cause? = nil, now: Int64) {
    var record = self ?? DoneWorktree(marked: now, notBefore: now)
    record.state = .kept
    record.reason = reason
    record.cause = cause
    self = record
  }
}
